#!/bin/bash
# 每 30 分钟对三网精品库 (ip-3net-best.csv) 进行真实电信直连压测 (绕过 OpenBox & FakeIP)
# 连续 3 次短超时 TCP/TLS 探测：任意 1 次超时/非 200，或握手 > 500ms（触发 TCP 丢包重传），或三网缺延迟(-1)，直接淘汰
# 测活完毕自动同步 5 个优选域名 DNS；有淘汰变化时推送 GitHub + 发 TG 通知
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/check-alive.lock"
exec 8>"$LOCK_FILE"
flock -n 8 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

BEST_CSV="$BASE/ip-3net-best.csv"
BEST_TXT="$BASE/ip-3net-best.txt"
ALL3_CSV="$BASE/ip-3net-all.csv"
ALL3_TXT="$BASE/ip-3net-all.txt"
CHECK_HOST="${CF_HEALTH_HOST:-tg.heimaoby.cc.cd}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"
AUTO_SYNC_DNS="${AUTO_SYNC_DNS:-1}"
MAX_HANDSHAKE_MS="${BEST_MAX_HANDSHAKE_MS:-500}"

[ ! -s "$BEST_CSV" ] && exit 0

# 日志自动截断，防止长期运行占满软路由空间
for lf in "$BASE/cron-scan.log" "$BASE/check-alive.log" "$BASE/check-pool.log"; do
    if [ -f "$lf" ]; then
        lc=$(wc -l < "$lf" 2>/dev/null | tr -d ' ')
        if [ "${lc:-0}" -gt 2500 ]; then
            tail -n 1500 "$lf" > "${lf}.tmp" && mv "${lf}.tmp" "$lf"
        fi
    fi
done

echo "[$(date '+%F %T')] 开始对精品库执行 30 分钟防丢包压测 (连续 3 次探测，单次握手上限 ${MAX_HANDSHAKE_MS}ms)..."

TMP_OUT="$BASE/.best-alive.tmp"
: > "$TMP_OUT"

REMOVED_LIST=""
REMOVED_CNT=0
ALIVE_CNT=0

while IFS=',' read -r ip port spd lat dc loc org ct_a ct_l cu_a cu_l cm_a cm_l score upd; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue

    # 若三网任意一网测不到延迟 (-1)，直接淘汰
    if [ "$ct_a" = "-1" ] || [ "$cu_a" = "-1" ] || [ "$cm_a" = "-1" ]; then
        echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 存在未测出延迟的三网项 -> 直接移出精品库"
        REMOVED_CNT=$((REMOVED_CNT + 1))
        REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, 三网缺延迟)"
        continue
    fi

    # 检查是否命中不支持 WebSocket 的半残网关 (2001:df1:7880:*)
    TOUT_IP=$(cfdirect "curl -s -k --connect-timeout 1.5 --max-time 3 --resolve speed.cloudflare.com:443:${ip} https://speed.cloudflare.com/cdn-cgi/trace 2>/dev/null" | sed -n 's/^ip=\(.*\)/\1/p' | head -n 1 || true)
    case "$TOUT_IP" in
        2001:df1:7880:*)
            echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 命中不支持WS的半残网关(${TOUT_IP}) -> 直接移出精品库"
            REMOVED_CNT=$((REMOVED_CNT + 1))
            REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, 半残非WS网关)"
            continue
            ;;
    esac

    # 连续 3 次直连电信探测，抓出晚高峰 SYN 丢包重传（握手 > 500ms）或超时
    FAIL_REASON=""
    SUM_MS=0
    TRACE_MS=""
    for k in 1 2 3; do
        RES=$(cfdirect "curl -s --connect-timeout 1.5 --max-time 2.5 --resolve ${CHECK_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CHECK_HOST}/health 2>/dev/null" || echo "|000|9.999")
        CODE=$(echo "$RES" | awk -F'|' '{print $(NF-1)}')
        CONN=$(echo "$RES" | awk -F'|' '{print $NF}')
        MS_INT=$(awk -v c="$CONN" 'BEGIN{printf "%d", c*1000}')
        if [ "$CODE" != "200" ] || [ "$MS_INT" -le 0 ]; then
            FAIL_REASON="第${k}次失败(code=${CODE})"
            break
        fi
        if [ "$MS_INT" -gt "$MAX_HANDSHAKE_MS" ]; then
            FAIL_REASON="第${k}次丢包重传(握手${MS_INT}ms>${MAX_HANDSHAKE_MS}ms)"
            break
        fi
        SUM_MS=$((SUM_MS + MS_INT))
        TRACE_MS="${TRACE_MS}${MS_INT}ms/"
    done

    if [ -z "$FAIL_REASON" ]; then
        AVG_MS=$((SUM_MS / 3))
        SCORE_KEY=$(awk -v s="${score:-9999}" 'BEGIN{printf "%010.2f", s+0}')
        echo "  [存活] ${ip}:${port} (${dc} ${spd}) 综合分=${score} 3次握手=${TRACE_MS%/} (均${AVG_MS}ms)"
        echo "${SCORE_KEY}|${ip},${port},${spd},${AVG_MS}ms,${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) ${FAIL_REASON} -> 直接移出精品库"
        REMOVED_CNT=$((REMOVED_CNT + 1))
        REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, ${FAIL_REASON})"
    fi
done < "$BEST_CSV"

# 严格按补零综合分升序写回 BEST_CSV
{
    echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,电信延迟ms,电信丢包%,联通延迟ms,联通丢包%,移动延迟ms,移动丢包%,综合分,更新时间"
    sort "$TMP_OUT" | cut -d'|' -f2-
} > "$BEST_CSV"
rm -f "$TMP_OUT"
tail -n +2 "$BEST_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$BEST_TXT"

echo "[$(date '+%F %T')] 精品库测活完成：存活 ${ALIVE_CNT} 个，直接淘汰 ${REMOVED_CNT} 个。"

# 同时对第 2 层三网可用库 (ip-3net-all.csv / ip-3net-all.txt) 执行测活，失效 IP 直接清理
ALL3_ALIVE=0
ALL3_REMOVED=0
if [ -s "$ALL3_CSV" ]; then
    echo "[$(date '+%F %T')] 开始对三网可用库 (ip-3net-all.csv) 执行测活..."
    TMP_ALL="$BASE/.all3-alive.tmp"
    : > "$TMP_ALL"
    while IFS=',' read -r ip port spd lat dc loc org ct_a ct_l cu_a cu_l cm_a cm_l score upd; do
        [ -z "$ip" ] && continue
        [ "$ip" = "IP" ] && continue
        RES=$(cfdirect "curl -s --connect-timeout 2 --max-time 3 --resolve ${CHECK_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CHECK_HOST}/health 2>/dev/null" || echo "|000|9.999")
        CODE=$(echo "$RES" | awk -F'|' '{print $(NF-1)}')
        CONN=$(echo "$RES" | awk -F'|' '{print $NF}')
        MS_INT=$(awk -v c="$CONN" 'BEGIN{printf "%d", c*1000}')
        ATOUT_IP=$(cfdirect "curl -s -k --connect-timeout 1.5 --max-time 3 --resolve speed.cloudflare.com:443:${ip} https://speed.cloudflare.com/cdn-cgi/trace 2>/dev/null" | sed -n 's/^ip=\(.*\)/\1/p' | head -n 1 || true)
        BAD_GW=0
        case "$ATOUT_IP" in
            2001:df1:7880:*) BAD_GW=1 ;;
        esac
        if [ "$CODE" = "200" ] && [ "$MS_INT" -gt 0 ] && [ "$MS_INT" -le 1200 ] && [ "$BAD_GW" -eq 0 ]; then
            SCORE_KEY=$(awk -v s="${score:-9999}" 'BEGIN{printf "%010.2f", s+0}')
            echo "${SCORE_KEY}|${ip},${port},${spd},${MS_INT}ms,${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_ALL"
            ALL3_ALIVE=$((ALL3_ALIVE + 1))
        else
            echo "  [可用库淘汰] ${ip}:${port} (${dc} ${spd}) 测活失败/半残网关(code=${CODE}, ${MS_INT}ms, gw=${ATOUT_IP:-none}) -> 移出 ip-3net-all"
            ALL3_REMOVED=$((ALL3_REMOVED + 1))
        fi
    done < "$ALL3_CSV"

    {
        echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,电信延迟ms,电信丢包%,联通延迟ms,联通丢包%,移动延迟ms,移动丢包%,综合分,更新时间"
        sort "$TMP_ALL" | cut -d'|' -f2-
    } > "$ALL3_CSV"
    rm -f "$TMP_ALL"
    tail -n +2 "$ALL3_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$ALL3_TXT"
    echo "[$(date '+%F %T')] 三网可用库测活完成：存活 ${ALL3_ALIVE} 个，淘汰 ${ALL3_REMOVED} 个。"
fi

# 每 30 分钟测活完自动同步 5 个优选域名 DNS
if [ "$AUTO_SYNC_DNS" -eq 1 ] && [ -x "$BASE/sync-cf-dns.sh" ]; then
    "$BASE/sync-cf-dns.sh" || true
    [ -x "$BASE/sync-alidns.sh" ] && "$BASE/sync-alidns.sh" || true
fi

if [ "$REMOVED_CNT" -gt 0 ] || [ "$ALL3_REMOVED" -gt 0 ]; then
    [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ] && "$BASE/push-github.sh" || true
fi

if [ "${TG_PER_RUN_NOTIFY:-0}" -eq 1 ] && [ "$REMOVED_CNT" -gt 0 ]; then
    if [ -x "$BASE/notify-tg.sh" ]; then
        "$BASE/notify-tg.sh" "🩺 <b>精品库 30 分钟防丢包测活报告</b>
🕒 时间：$(date '+%F %T')
✅ 当前存活：<b>${ALIVE_CNT}</b> 个
🗑️ 丢包/失效淘汰：<b>${REMOVED_CNT}</b> 个${REMOVED_LIST}
已自动同步 5 个优选域名 DNS 与 GitHub。" || true
    fi
fi
