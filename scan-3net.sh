#!/bin/bash
set -eu

BASE="/usr/share/cf3net"
CACHE="$BASE/cache"
LOCK_FILE="$BASE/scan-3net.lock"
mkdir -p "$CACHE"

# 防风控 1：flock 独占锁，防止重入并发打爆出口
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[$(date '+%F %T')] 已有扫描任务在运行，跳过本次触发。"
    exit 0
fi

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

CRON_JITTER_MAX="${CRON_JITTER_MAX:-300}"
NET24_PER_RUN="${NET24_PER_RUN:-35}"
IPS_PER_24="${IPS_PER_24:-8}"
CFDATA_THREADS="${CFDATA_THREADS:-50}"
CFDATA_SPEED_MIN="${CFDATA_SPEED_MIN:-1}"
CFDATA_SPEED_LIMIT="${CFDATA_SPEED_LIMIT:-8}"
GLOBALPING_TOP="${GLOBALPING_TOP:-6}"
GLOBALPING_DELAY="${GLOBALPING_DELAY:-3}"
GLOBALPING_TOKEN="${GLOBALPING_TOKEN:-}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"
TG_NOTIFY_ON_EMPTY="${TG_NOTIFY_ON_EMPTY:-0}"
THREENET_MAX_SCORE="${THREENET_MAX_SCORE:-450}"
BEST_MAX_SCORE="${BEST_MAX_SCORE:-150}"
BEST_MIN_SPEED="${BEST_MIN_SPEED:-3}"

SCANNED_24="$BASE/scanned-24.txt"
touch "$SCANNED_24"

# 三层 IP 库
POOL_CSV="$BASE/ip-pool.csv"
ALL3_CSV="$BASE/ip-3net-all.csv"
ALL3_TXT="$BASE/ip-3net-all.txt"
BEST_CSV="$BASE/ip-3net-best.csv"
BEST_TXT="$BASE/ip-3net-best.txt"

CAND_FILE="$BASE/candidates-new.txt"
CFDATA_OUT="$BASE/cfdata-out"
INPUT_CSV=""
IS_CRON=0

while [ $# -gt 0 ]; do
    case "$1" in
        --cron)
            IS_CRON=1
            shift
            ;;
        --from-csv)
            INPUT_CSV="${2:-}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

# 初始化三层表头
[ ! -s "$POOL_CSV" ] && echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,更新时间" > "$POOL_CSV"
[ ! -s "$ALL3_CSV" ] && echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,电信延迟ms,电信丢包%,联通延迟ms,联通丢包%,移动延迟ms,移动丢包%,综合分,更新时间" > "$ALL3_CSV"
[ ! -s "$BEST_CSV" ] && echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,电信延迟ms,电信丢包%,联通延迟ms,联通丢包%,移动延迟ms,移动丢包%,综合分,更新时间" > "$BEST_CSV"

# 防风控 2：定时任务随机抖动延时
if [ "$IS_CRON" -eq 1 ] && [ "$CRON_JITTER_MAX" -gt 0 ]; then
    JITTER=$(awk -v m="$CRON_JITTER_MAX" -v s="$(date +%s)" 'BEGIN{srand(s); print int(rand()*m)}')
    echo "[$(date '+%F %T')] 定时模式防风控随机抖动等待 ${JITTER}s..."
    sleep "$JITTER"
fi

echo "============================================================"
echo "[$(date '+%F %T')] 启动新段扫描 + cfdata 电信直连测速 + 三网复筛"
echo "============================================================"

PICKED_NET_CNT=0
CAND_CNT=0

if [ -z "$INPUT_CSV" ]; then
    CUSTOM_CIDRS="$BASE/.custom-cidrs.tmp"
    ASN_CIDRS="$BASE/.asn-cidrs.tmp"
    : > "$CUSTOM_CIDRS"
    : > "$ASN_CIDRS"

    # 扫描前先从 GitHub 拉取飞牛 NAS 新发现的精品 CIDR
    if [ -d "$BASE/.git" ] && [ -n "${GITHUB_REPO_SSH:-}" ]; then
        echo "[GitHub] 同步最新仓库数据（拉取飞牛新发现的精品 CIDR）..."
        GIT_SSH_COMMAND="ssh -y -i /root/.ssh/id_dropbear_cf3net" \
            git -C "$BASE" pull --rebase --autostash origin "${GITHUB_BRANCH:-main}" 2>&1 || true
    fi
    # 优先纳入经三网 Tracer 实锤验证的 premium-cidrs.txt，再纳入 custom-cidrs.txt
    if [ -f "$BASE/premium-cidrs.txt" ]; then
        grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' "$BASE/premium-cidrs.txt" >> "$CUSTOM_CIDRS" || true
    fi
    if [ -f "$BASE/custom-cidrs.txt" ]; then
        grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}' "$BASE/custom-cidrs.txt" >> "$CUSTOM_CIDRS" || true
    fi

    if [ -f "$BASE/asns.txt" ]; then
        while read -r line; do
            asn=$(echo "$line" | sed 's/#.*//' | awk '{print $1}')
            [ -z "$asn" ] && continue
            cfile="$CACHE/${asn}.cidrs"
            need_fetch=0
            if [ ! -s "$cfile" ]; then
                need_fetch=1
            elif [ -n "$(find "$cfile" -mtime +7 2>/dev/null)" ]; then
                need_fetch=1
            fi
            if [ "$need_fetch" -eq 1 ]; then
                echo "  拉取 $asn 前缀列表 (RIPEstat, 7天缓存)..."
                curl -s --max-time 15 "https://stat.ripe.net/data/announced-prefixes/data.json?resource=${asn}" \
                    | jq -r '.data.prefixes[]?.prefix // empty' \
                    | grep -v ':' > "${cfile}.tmp" || true
                if [ -s "${cfile}.tmp" ]; then
                    mv "${cfile}.tmp" "$cfile"
                else
                    rm -f "${cfile}.tmp"
                fi
                sleep 1
            fi
            [ -s "$cfile" ] && cat "$cfile" >> "$ASN_CIDRS"
        done < "$BASE/asns.txt"
    fi

    expand_cidrs() {
        awk -v scanned="$SCANNED_24" '
        BEGIN {
            while ((getline s < scanned) > 0) seen[s] = 1
            close(scanned)
        }
        /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ {
            split($0, a, "/")
            mask = a[2] + 0
            if (mask > 24 || mask < 14) next
            split(a[1], o, ".")
            base = ((o[1]*256 + o[2])*256 + o[3])
            cnt = 1
            for (i = mask; i < 24; i++) cnt *= 2
            step = 1
            if (cnt > 32) { step = int(cnt / 32); if (step < 1) step = 1 }
            taken = 0
            for (k = 0; k < cnt && taken < 32; k += step) {
                val = base + k
                b3 = val % 256
                b2 = int(val / 256) % 256
                b1 = int(val / 65536) % 256
                net = b1 "." b2 "." b3
                if (!(net in seen) && !(net in dup)) {
                    dup[net] = 1
                    print net
                    taken++
                }
            }
        }
        ' "$1"
    }

    CUSTOM_24="$BASE/.custom-24.tmp"
    ASN_24="$BASE/.asn-24.tmp"
    PICKED_24="$BASE/.picked-24.tmp"
    expand_cidrs "$CUSTOM_CIDRS" > "$CUSTOM_24"
    expand_cidrs "$ASN_CIDRS" > "$ASN_24"

    CUST_CNT=$(wc -l < "$CUSTOM_24" | tr -d ' ')
    ASN_CNT=$(wc -l < "$ASN_24" | tr -d ' ')

    if [ $((CUST_CNT + ASN_CNT)) -eq 0 ]; then
        echo "[提示] 所有 /24 网段已扫完一轮，重置 scanned-24.txt 开启新一轮。"
        : > "$SCANNED_24"
        expand_cidrs "$CUSTOM_CIDRS" > "$CUSTOM_24"
        expand_cidrs "$ASN_CIDRS" > "$ASN_24"
        CUST_CNT=$(wc -l < "$CUSTOM_24" | tr -d ' ')
        ASN_CNT=$(wc -l < "$ASN_24" | tr -d ' ')
    fi

    # 若有未扫的精品/自定义段，每次取 3 个 /24 做全段 1~254 精扫（约 762 IP，温和防风控且绝不漏反代）
    if [ "$CUST_CNT" -gt 0 ]; then
        head -n "${CUSTOM_NETS_PER_RUN:-15}" "$CUSTOM_24" > "$PICKED_24"
        awk '{ for (h = 1; h <= 254; h++) print $0 "." h ":443" }' "$PICKED_24" > "$CAND_FILE"
    else
        awk -v seed="$(date +%s)" 'BEGIN{srand(seed)} {printf "%.8f\t%s\n", rand(), $0}' "$ASN_24" \
            | sort -n > "$BASE/.asn-24-shuf.tmp"
        head -n "$NET24_PER_RUN" "$BASE/.asn-24-shuf.tmp" | cut -f2 > "$PICKED_24"
        awk -v n="$IPS_PER_24" -v seed="$(date +%s)" '
        BEGIN { srand(seed) }
        {
            for (i = 1; i <= n; i++) {
                host = 1 + int(rand() * 253)
                print $0 "." host ":443"
            }
        }
        ' "$PICKED_24" | sort -u > "$CAND_FILE"
    fi

    PICKED_NET_CNT=$(wc -l < "$PICKED_24" | tr -d ' ')
    CAND_CNT=$(wc -l < "$CAND_FILE" | tr -d ' ')
    echo "[阶段 1/3] 抽取 ${PICKED_NET_CNT} 个新 /24 网段（含自定义优先段 ${CUST_CNT} 个），生成 ${CAND_CNT} 个候选 IP。"

    cat "$PICKED_24" >> "$SCANNED_24"
    chown -R cfscan:cfscan "$BASE"
    rm -f "${CFDATA_OUT}.csv" "${CFDATA_OUT}.txt"

    echo "[阶段 2/3] 正在直连电信出口 (绕过 OpenBox & FakeIP) 运行 cfdata 扫描与测速..."
    cfdirect "cd /usr/share/cf3net && /usr/share/cfdataweb/cfdata -cli -config='/usr/share/cf3net/cfdata-3net.json' -mode=nsb -scanmode=tcping \
        -nsbfile='$CAND_FILE' -nsbfallbackport=443 -nsbtls=true \
        -nsbthreads=$CFDATA_THREADS -nsbspeedtest=1 \
        -nsbspeedmin=$CFDATA_SPEED_MIN -nsbspeedlimit=$CFDATA_SPEED_LIMIT \
        -dns=223.5.5.5,8.8.8.8 -skipgeo -nocolor -progress=false \
        -outformat=csv -outfields=compact -out='$CFDATA_OUT'" || true

    INPUT_CSV="${CFDATA_OUT}.csv"
fi

NOW=$(date '+%F %T')
POOL_NEW=0
ALL3_NEW=0
BEST3_NEW=0
ALL3_NEW_LINES=""
BEST3_NEW_LINES=""
GH_STATUS="未触发"

# 阶段 2.5：将 cfdata 达标 IP 写入第 1 层本地高速库 (ip-pool.csv)，并统计本轮新增量
TMP_QUAL="$BASE/.qual-ips.tmp"
: > "$TMP_QUAL"
if [ -s "$INPUT_CSV" ]; then
    awk -F',' -v min_spd="$CFDATA_SPEED_MIN" '
    NR==1 { next }
    {
        gsub(/^\xef\xbb\xbf/, "", $1)
        ip=$1; port=$2; lat=$4; spd=$5; dc=$9; loc=$10; org=$14
        gsub(/"/, "", org)
        spd_num = spd
        gsub(/[^0-9.]/, "", spd_num)
        if (spd_num + 0 < min_spd + 0) next
        print ip "|" port "|" spd "|" lat "|" dc "|" loc "|" org "|" spd_num
    }
    ' "$INPUT_CSV" > "$TMP_QUAL"

    while IFS='|' read -r ip port spd lat dc loc org spd_num; do
        [ -z "$ip" ] && continue
        if ! grep -q "^${ip}," "$POOL_CSV"; then
            POOL_NEW=$((POOL_NEW + 1))
        fi
        grep -v "^${ip}," "$POOL_CSV" > "${POOL_CSV}.tmp" || true
        echo "${ip},${port},${spd},${lat},${dc},${loc},${org},${NOW}" >> "${POOL_CSV}.tmp"
        mv "${POOL_CSV}.tmp" "$POOL_CSV"
    done < "$TMP_QUAL"
fi

# 按 /24 去重选取前 GLOBALPING_TOP 个送去测三网
TMP_CANDS="$BASE/.gp-cands.tmp"
awk -F'|' -v tested="$ALL3_CSV" '
BEGIN { while ((getline t < tested) > 0) { split(t, f, ","); if (f[1] != "") seen_ip[f[1]] = 1 } close(tested) }
{
    if ($1 in seen_ip) next
    seen_ip[$1] = 1
    split($1, o, ".")
    if (length(o) == 4) {
        net = o[1]"."o[2]"."o[3]
        if (net_cnt[net] >= 2) next
        net_cnt[net]++
    }
    print $0
}
' "$TMP_QUAL" | head -n "$GLOBALPING_TOP" > "$TMP_CANDS"

GP_CNT=$(wc -l < "$TMP_CANDS" | tr -d ' ')
if [ "$GP_CNT" -gt 0 ]; then
    echo "[阶段 3/3] 正在调用 Globalping 国内三网探针复测 ($GP_CNT 个达标 IP，间隔 ${GLOBALPING_DELAY}s)..."

    gp_curl() {
        local out
        out=$(curl -s --max-time 20 "$@" 2>/dev/null || true)
        if [ -z "$out" ] && [ -n "${TG_PROXY:-}" ]; then
            out=$(curl -s --max-time 20 -x "$TG_PROXY" "$@" 2>/dev/null || true)
        fi
        printf '%s' "$out"
    }
    AUTH_HEADER=""
    [ -n "$GLOBALPING_TOKEN" ] && AUTH_HEADER="Authorization: Bearer $GLOBALPING_TOKEN"

    LOC_JSON='[{"country":"CN","asn":4134,"limit":2},{"country":"CN","asn":4837,"limit":2},{"country":"CN","asn":9808,"limit":2}]'
    FALLBACK_LOC='[{"country":"CN","limit":6}]'

    while IFS='|' read -r ip port spd lat dc loc org spd_num; do
        [ -z "$ip" ] && continue
        echo -n "  测三网 $ip ($dc/$loc, 电信实测 $spd, 本地 $lat)... "
        PAYLOAD="{\"type\":\"ping\",\"target\":\"${ip}\",\"locations\":${LOC_JSON},\"measurementOptions\":{\"packets\":4}}"
        RESP=$(gp_curl -X POST "https://api.globalping.io/v1/measurements" \
            -H "Content-Type: application/json" ${AUTH_HEADER:+-H "$AUTH_HEADER"} \
            -d "$PAYLOAD" || true)
        MID=$(echo "$RESP" | jq -r '.id // empty' 2>/dev/null || true)

        if [ -z "$MID" ] && echo "$RESP" | grep -q "no_probes_found"; then
            PAYLOAD="{\"type\":\"ping\",\"target\":\"${ip}\",\"locations\":${FALLBACK_LOC},\"measurementOptions\":{\"packets\":4}}"
            RESP=$(gp_curl -X POST "https://api.globalping.io/v1/measurements" \
                -H "Content-Type: application/json" ${AUTH_HEADER:+-H "$AUTH_HEADER"} \
                -d "$PAYLOAD" || true)
            MID=$(echo "$RESP" | jq -r '.id // empty' 2>/dev/null || true)
        fi

        if [ -z "$MID" ]; then
            echo "请求失败: $(echo "$RESP" | head -c 120)"
            if echo "$RESP" | grep -qiE "429|too_many_requests|rate"; then
                echo "[防风控] 触发 Globalping 频率限制，立即熔断本轮探测。"
                break
            fi
            sleep "$GLOBALPING_DELAY"
            continue
        fi

        DATA=""
        for _ in $(seq 1 20); do
            sleep 1
            DATA=$(gp_curl ${AUTH_HEADER:+-H "$AUTH_HEADER"} "https://api.globalping.io/v1/measurements/${MID}" || true)
            ST=$(echo "$DATA" | jq -r '.status // empty' 2>/dev/null || true)
            [ "$ST" != "in-progress" ] && [ -n "$ST" ] && break
        done

        STATS=$(echo "$DATA" | jq -r '
          def isp_of($p):
            ($p.asn // 0) as $a | (($p.network // "") | ascii_downcase) as $n |
            if ($a==4134 or $a==4809 or $a==4812 or ($n|contains("telecom") or contains("chinanet"))) then "CT"
            elif ($a==4837 or $a==9929 or $a==17621 or ($n|contains("unicom"))) then "CU"
            elif ($a==9808 or $a==56040 or $a==56041 or $a==56047 or $a==58453 or ($n|contains("mobile"))) then "CM"
            else "OTHER" end;
          def stat($arr):
            if ($arr|length)==0 then {avg: -1, loss: 100}
            else
              ([$arr[] | select(.avg != null) | .avg]) as $avgs |
              {
                avg: (if ($avgs|length)>0 then (($avgs|add)/($avgs|length)*10|round/10) else -1 end),
                loss: ((($arr | map(.loss // 100) | add) / ($arr|length)) * 10 | round / 10)
              }
            end;
          (.results // []) as $res |
          stat([$res[] | select(isp_of(.probe)=="CT") | .result.stats]) as $ct |
          stat([$res[] | select(isp_of(.probe)=="CU") | .result.stats]) as $cu |
          stat([$res[] | select(isp_of(.probe)=="CM") | .result.stats]) as $cm |
          ([$ct, $cu, $cm] | map(select(.avg > 0))) as $ok |
          (if ($ok|length)==0 then 99999
           else
             ((($ok|map(.avg)|add)/($ok|length)) + (($ok|map(.loss)|add)/($ok|length))*15 + (3-($ok|length))*300) * 10 | round / 10
           end) as $score |
          "\($ct.avg)|\($ct.loss)|\($cu.avg)|\($cu.loss)|\($cm.avg)|\($cm.loss)|\($score)|\($ok|length)"
        ' 2>/dev/null || echo "-1|100|-1|100|-1|100|99999|0")

        IFS='|' read -r ct_avg ct_loss cu_avg cu_loss cm_avg cm_loss score ok_isps <<< "$STATS"
        echo "电信:${ct_avg}ms/${ct_loss}% | 联通:${cu_avg}ms/${cu_loss}% | 移动:${cm_avg}ms/${cm_loss}% (分:${score}, ${ok_isps}网通)"

        ROW="${ip},${port},${spd},${lat},${dc},${loc},${org},${ct_avg},${ct_loss},${cu_avg},${cu_loss},${cm_avg},${cm_loss},${score},${NOW}"

        # 第 2 层：三网 IP 库入库
        if awk -v s="$score" -v maxs="$THREENET_MAX_SCORE" 'BEGIN{exit !(s < maxs)}'; then
            if ! grep -q "^${ip}," "$ALL3_CSV"; then
                ALL3_NEW=$((ALL3_NEW + 1))
                ALL3_NEW_LINES="${ALL3_NEW_LINES}
• <code>${ip}:${port}</code> (${dc} ${spd}) 电信${ct_avg}ms/联通${cu_avg}ms/移动${cm_avg}ms"
            fi
            grep -v "^${ip}," "$ALL3_CSV" > "${ALL3_CSV}.tmp" || true
            echo "$ROW" >> "${ALL3_CSV}.tmp"
            head -n 1 "${ALL3_CSV}.tmp" > "$ALL3_CSV"
            tail -n +2 "${ALL3_CSV}.tmp" | awk -F',' '{printf "%010.2f|%s\n", $14+0, $0}' | sort | cut -d'|' -f2- >> "$ALL3_CSV"
            rm -f "${ALL3_CSV}.tmp"
        fi

        # 第 3 层：三网精品 IP 库入库（三网全通 + 综合分 < BEST_MAX_SCORE + 电信速度 >= BEST_MIN_SPEED）
        if [ "$ok_isps" -eq 3 ] && awk -v s="$score" -v maxb="$BEST_MAX_SCORE" -v sp="$spd_num" -v minsp="$BEST_MIN_SPEED" 'BEGIN{exit !(s < maxb && sp >= minsp)}'; then
            if ! grep -q "^${ip}," "$BEST_CSV"; then
                BEST3_NEW=$((BEST3_NEW + 1))
                BEST3_NEW_LINES="${BEST3_NEW_LINES}
⭐ <code>${ip}:${port}</code> (${dc} <b>${spd}</b>) 电信${ct_avg}ms(${ct_loss}%) / 联通${cu_avg}ms(${cu_loss}%) / 移动${cm_avg}ms(${cm_loss}%)"
            fi
            grep -v "^${ip}," "$BEST_CSV" > "${BEST_CSV}.tmp" || true
            echo "$ROW" >> "${BEST_CSV}.tmp"
            head -n 1 "${BEST_CSV}.tmp" > "$BEST_CSV"
            tail -n +2 "${BEST_CSV}.tmp" | awk -F',' '{printf "%010.2f|%s\n", $14+0, $0}' | sort | cut -d'|' -f2- >> "$BEST_CSV"
            rm -f "${BEST_CSV}.tmp"
        fi

        sleep "$GLOBALPING_DELAY"
    done < "$TMP_CANDS"
else
    echo "[结果] 本轮无达到 >=${CFDATA_SPEED_MIN}MB/s 阈值的 IP，跳过 Globalping 保护配额。"
fi

# 同步生成纯文本订阅列表
tail -n +2 "$ALL3_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$ALL3_TXT"
tail -n +2 "$BEST_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$BEST_TXT"

POOL_TOTAL=$(($(wc -l < "$POOL_CSV") - 1))
ALL3_TOTAL=$(($(wc -l < "$ALL3_CSV") - 1))
BEST3_TOTAL=$(($(wc -l < "$BEST_CSV") - 1))

# 推送 GitHub
if [ "$BEST3_NEW" -gt 0 ] && [ -x "$BASE/sync-cf-dns.sh" ]; then "$BASE/sync-cf-dns.sh" || true; fi

if [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ]; then
    if [ "$POOL_NEW" -gt 0 ] || [ "$ALL3_NEW" -gt 0 ] || [ "$BEST3_NEW" -gt 0 ]; then
        if "$BASE/push-github.sh"; then
            GH_STATUS="✅ 已推送"
        else
            GH_STATUS="⚠️ 推送失败"
        fi
    else
        GH_STATUS="无新增跳过"
    fi
fi

# 发送 Telegram 通知（有新增量 / 有入库 / 或开启空跑通知）
if [ "${TG_PER_RUN_NOTIFY:-0}" -eq 1 ] && { [ "$POOL_NEW" -gt 0 ] || [ "$ALL3_NEW" -gt 0 ] || [ "$BEST3_NEW" -gt 0 ] || [ "$TG_NOTIFY_ON_EMPTY" -eq 1 ]; }; then
    MSG="📡 <b>CF-3Net 新段扫描与三网优选报告</b>
🕒 时间：${NOW}
🔍 扫描：新 /24 网段 ${PICKED_NET_CNT} 个（候选 ${CAND_CNT} IP）

📦 <b>本地高速 IP 库</b>：新增 <b>+${POOL_NEW}</b>（总计 ${POOL_TOTAL}）
🌐 <b>三网 IP 库入库</b>：新增 <b>+${ALL3_NEW}</b>（总计 ${ALL3_TOTAL}）${ALL3_NEW_LINES}
🏆 <b>三网精品 IP 库入库</b>：新增 <b>+${BEST3_NEW}</b>（总计 ${BEST3_TOTAL}）${BEST3_NEW_LINES}

🐙 GitHub 同步：${GH_STATUS}"

    "$BASE/notify-tg.sh" "$MSG" || true
fi
