#!/bin/bash
# 单网环境远程三网 Traceroute (Globalping MTR) 精品线路段筛选器
# 用法:
#   /usr/share/cf3net/trace-3net.sh <IP或CIDR文件> [最多测几个,默认6]
#   /usr/share/cf3net/trace-3net.sh --ip 154.17.29.71
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

GLOBALPING_TOKEN="${GLOBALPING_TOKEN:-}"
TRACE_DELAY="${TRACE_DELAY:-3}"
PREMIUM_FILE="$BASE/premium-cidrs.txt"
TRACE_CSV="$BASE/trace-results.csv"

[ ! -s "$TRACE_CSV" ] && echo "网段/24,测试IP,电信线路,电信延迟ms,联通线路,联通延迟ms,移动线路,移动延迟ms,评级,检测时间" > "$TRACE_CSV"
[ ! -s "$PREMIUM_FILE" ] && echo "# 经三网 Traceroute (MTR) 实测验证的精品线路网段 (CN2/9929/CMIN2/三网低延迟)" > "$PREMIUM_FILE"

AUTH_HEADER=""
[ -n "$GLOBALPING_TOKEN" ] && AUTH_HEADER="Authorization: Bearer $GLOBALPING_TOKEN"
LOC_JSON='[{"country":"CN","asn":4134,"limit":1},{"country":"CN","asn":4837,"limit":1},{"country":"CN","asn":9808,"limit":1}]'
FALLBACK_LOC='[{"country":"CN","limit":3}]'

TARGETS=()
if [ "${1:-}" = "--ip" ] && [ -n "${2:-}" ]; then
    TARGETS+=("$2")
elif [ -n "${1:-}" ] && [ -f "$1" ]; then
    LIMIT="${2:-6}"
    while read -r ip; do
        [ -n "$ip" ] && TARGETS+=("$ip")
    done < <(grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?' "$1" | awk -v traced="$TRACE_CSV" '
        BEGIN {
            while ((getline l < traced) > 0) {
                split(l, f, ",")
                if (f[1] ~ /\/24$/) {
                    sub(/\.0\/24$/, "", f[1])
                    seen[f[1]] = 1
                }
            }
            close(traced)
        }
        {
            raw = $0
            sub(/\/.*/, "", raw)
            split(raw, o, ".")
            net = o[1]"."o[2]"."o[3]
            if (net in seen) next
            seen[net] = 1
            if ($0 ~ /\/24$/ || o[4] == "0") print net ".1"
            else print raw
        }
    ' | head -n "$LIMIT")
else
    echo "用法: $0 <CIDR或IP文件> [数量]  或  $0 --ip <单个IP>"
    exit 1
fi

echo "============================================================"
echo "[$(date '+%F %T')] 启动三网 Traceroute (Globalping MTR) 精品段筛选 (共 ${#TARGETS[@]} 个)"
echo "============================================================"

NOW=$(date '+%F %T')
for idx in "${!TARGETS[@]}"; do
    ip="${TARGETS[$idx]}"
    net24="$(echo "$ip" | awk -F'.' '{print $1"."$2"."$3".0/24"}')"
    echo -n "  ($((idx+1))/${#TARGETS[@]}) 追踪 $ip ($net24)... "

    PAYLOAD="{\"type\":\"mtr\",\"target\":\"${ip}\",\"locations\":${LOC_JSON},\"measurementOptions\":{\"packets\":3}}"
    RESP=$(curl -s --max-time 20 -X POST "https://api.globalping.io/v1/measurements" \
        -H "Content-Type: application/json" ${AUTH_HEADER:+-H "$AUTH_HEADER"} \
        -d "$PAYLOAD" || true)
    MID=$(echo "$RESP" | jq -r '.id // empty' 2>/dev/null || true)

    if [ -z "$MID" ] && echo "$RESP" | grep -q "no_probes_found"; then
        PAYLOAD="{\"type\":\"mtr\",\"target\":\"${ip}\",\"locations\":${FALLBACK_LOC},\"measurementOptions\":{\"packets\":3}}"
        RESP=$(curl -s --max-time 20 -X POST "https://api.globalping.io/v1/measurements" \
            -H "Content-Type: application/json" ${AUTH_HEADER:+-H "$AUTH_HEADER"} \
            -d "$PAYLOAD" || true)
        MID=$(echo "$RESP" | jq -r '.id // empty' 2>/dev/null || true)
    fi

    if [ -z "$MID" ]; then
        echo "请求失败: $(echo "$RESP" | head -c 100)"
        if echo "$RESP" | grep -qiE "429|too_many_requests|rate"; then
            echo "[防风控] 触发 Globalping 频率限制，立即熔断。"
            break
        fi
        sleep "$TRACE_DELAY"
        continue
    fi

    DATA=""
    for _ in $(seq 1 25); do
        sleep 1
        DATA=$(curl -s --max-time 15 ${AUTH_HEADER:+-H "$AUTH_HEADER"} "https://api.globalping.io/v1/measurements/${MID}" || true)
        ST=$(echo "$DATA" | jq -r '.status // empty' 2>/dev/null || true)
        [ "$ST" != "in-progress" ] && [ -n "$ST" ] && break
    done

    # 解析每个运营商的路由特征跳 (AS4809/59.43 -> CN2, AS9929/218.105/210.51 -> 9929, AS58807/223.120 -> CMIN2)
    INFO=$(echo "$DATA" | jq -r '
      def isp_of($p):
        ($p.asn // 0) as $a | (($p.network // "") | ascii_downcase) as $n |
        if ($a==4134 or $a==4809 or $a==4812 or ($n|contains("telecom") or contains("chinanet"))) then "CT"
        elif ($a==4837 or $a==9929 or $a==17621 or ($n|contains("unicom"))) then "CU"
        elif ($a==9808 or $a==56040 or $a==56041 or $a==56047 or $a==58453 or ($n|contains("mobile"))) then "CM"
        else "OTHER" end;

      def route_info($items; $isp):
        if ($items|length)==0 then {tag:"无探针", rtt:-1, premium:0}
        else
          ($items[0].result.hops // []) as $hops |
          ([$hops[] | (.asn // [])[]] | unique) as $asns |
          ([$hops[] | (.resolvedAddress // "")] | join(" ")) as $ips |
          ([$hops[] | select(.stats.avg != null) | .stats.avg] | last // -1) as $last_rtt |
          (if $isp=="CT" then
              if (($asns|index(4809)) != null or ($ips|contains("59.43."))) then {tag:"CN2", premium:1}
              elif (($asns|index(4134)) != null or ($ips|contains("202.97."))) then {tag:"163", premium:0}
              else {tag:"直连/其他", premium:0} end
           elif $isp=="CU" then
              if (($asns|index(9929)) != null or ($ips|contains("218.105.")) or ($ips|contains("210.51."))) then {tag:"9929", premium:1}
              elif (($asns|index(4837)) != null) then {tag:"4837", premium:0}
              else {tag:"直连/其他", premium:0} end
           else
              if (($asns|index(58807)) != null or ($ips|contains("223.120."))) then {tag:"CMIN2", premium:1}
              elif (($asns|index(58453)) != null) then {tag:"CMI", premium:0}
              else {tag:"直连/其他", premium:0} end
           end) as $cls |
          {tag: $cls.tag, rtt: (if $last_rtt > 0 then ($last_rtt*10|round/10) else -1 end), premium: $cls.premium}
        end;

      (.results // []) as $res |
      route_info([$res[] | select(isp_of(.probe)=="CT")]; "CT") as $ct |
      route_info([$res[] | select(isp_of(.probe)=="CU")]; "CU") as $cu |
      route_info([$res[] | select(isp_of(.probe)=="CM")]; "CM") as $cm |
      ($ct.premium + $cu.premium + $cm.premium) as $p_cnt |
      (if $p_cnt >= 2 then "S级-多网精品"
       elif $p_cnt == 1 then "A级-单网精品"
       elif (($ct.rtt > 0 and $ct.rtt < 90) and ($cu.rtt > 0 and $cu.rtt < 90)) then "A级-低延迟直连"
       else "普通" end) as $grade |
      "\($ct.tag)|\($ct.rtt)|\($cu.tag)|\($cu.rtt)|\($cm.tag)|\($cm.rtt)|\($grade)"
    ' 2>/dev/null || echo "错误|-1|错误|-1|错误|-1|普通")

    IFS='|' read -r ct_tag ct_rtt cu_tag cu_rtt cm_tag cm_rtt grade <<< "$INFO"
    echo "电信:${ct_tag}(${ct_rtt}ms) | 联通:${cu_tag}(${cu_rtt}ms) | 移动:${cm_tag}(${cm_rtt}ms) => [${grade}]"

    grep -v "^${net24}," "$TRACE_CSV" > "${TRACE_CSV}.tmp" || true
    echo "${net24},${ip},${ct_tag},${ct_rtt},${cu_tag},${cu_rtt},${cm_tag},${cm_rtt},${grade},${NOW}" >> "${TRACE_CSV}.tmp"
    mv "${TRACE_CSV}.tmp" "$TRACE_CSV"

    if [ "$grade" != "普通" ]; then
        if ! grep -q "^${net24}" "$PREMIUM_FILE"; then
            printf "%-18s # [%s] 电信:%s(%sms) 联通:%s(%sms) 移动:%s(%sms)\n" \
                "$net24" "$grade" "$ct_tag" "$ct_rtt" "$cu_tag" "$cu_rtt" "$cm_tag" "$cm_rtt" >> "$PREMIUM_FILE"
        fi
    fi

    sleep "$TRACE_DELAY"
done

echo "============================================================"
echo "已筛出的精品网段 ($PREMIUM_FILE):"
cat "$PREMIUM_FILE"
echo "============================================================"
