#!/bin/bash
# 每 30 分钟对本地高速池 (ip-pool.csv / ip-pool.txt) 执行电信直连测延迟与测活 (绕过 OpenBox & FakeIP)
# 并发校验 /cdn-cgi/trace：1 次失败或命中已知不支持 WebSocket 的半残网关 (2001:df1:7880:*) 直接淘汰
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/check-pool.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

POOL_CSV="$BASE/ip-pool.csv"
POOL_TXT="$BASE/ip-pool.txt"
CONCURRENCY="${POOL_CHECK_THREADS:-10}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"

[ ! -s "$POOL_CSV" ] && exit 0

NOW_STR=$(date '+%F %T')
TOTAL_CNT=$(tail -n +2 "$POOL_CSV" | grep -cvE '^[[:space:]]*$' || echo 0)
echo "[$NOW_STR] 开始对本地高速池执行测延迟/测活（共 ${TOTAL_CNT} 个，并发 ${CONCURRENCY}，1次失败直接淘汰）..."

WORK_DIR="$BASE/.pool-check-tmp"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"

IDX=0
RUNNING=0
while IFS=',' read -r ip port spd lat dc loc org upd; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue
    port="${port:-443}"
    IDX=$((IDX + 1))

    (
        RES=$(cfdirect "curl -s -k --connect-timeout 2 --max-time 4 --resolve speed.cloudflare.com:${port}:${ip} -w '\n__META__|%{http_code}|%{time_connect}' https://speed.cloudflare.com:${port}/cdn-cgi/trace 2>/dev/null" || printf '\n__META__|000|9.999')
        META=$(printf '%s\n' "$RES" | grep '^__META__|' | tail -n 1 || echo "__META__|000|9.999")
        CODE=$(echo "$META" | awk -F'|' '{print $2}')
        CONN=$(echo "$META" | awk -F'|' '{print $3}')
        COLO=$(printf '%s\n' "$RES" | sed -n 's/^colo=\([A-Z]\{3\}\).*/\1/p' | head -n 1)
        OUT_IP=$(printf '%s\n' "$RES" | sed -n 's/^ip=\(.*\)/\1/p' | head -n 1)

        BAD_GW=0
        case "$OUT_IP" in
            2001:df1:7880:*) BAD_GW=1 ;;
        esac

        if [ "$CODE" = "200" ] && [ -n "$COLO" ] && [ "$BAD_GW" -eq 0 ]; then
            MS_NUM=$(awk -v c="$CONN" 'BEGIN{printf "%d", c*1000}')
            if [ "$MS_NUM" -gt 0 ] && [ "$MS_NUM" -le 1500 ]; then
                MS_KEY=$(printf '%06d' "$MS_NUM")
                printf 'OK|%s|%s|%s|%s|%s|%s|%s|%s\n' "$ip" "$port" "$spd" "${MS_NUM}ms" "$COLO" "$loc" "$org" "$MS_KEY" > "$WORK_DIR/${IDX}.res"
            else
                printf 'FAIL|%s|%s|%s|%s|%s|%s|%s|slow:%sms\n' "$ip" "$port" "$spd" "$lat" "$dc" "$loc" "$org" "$MS_NUM" > "$WORK_DIR/${IDX}.res"
            fi
        elif [ "$BAD_GW" -eq 1 ]; then
            printf 'FAIL|%s|%s|%s|%s|%s|%s|%s|non-ws-gw\n' "$ip" "$port" "$spd" "$lat" "$dc" "$loc" "$org" > "$WORK_DIR/${IDX}.res"
        else
            printf 'FAIL|%s|%s|%s|%s|%s|%s|%s|code=%s\n' "$ip" "$port" "$spd" "$lat" "$dc" "$loc" "$org" "${CODE:-000}" > "$WORK_DIR/${IDX}.res"
        fi
    ) &

    RUNNING=$((RUNNING + 1))
    if [ "$RUNNING" -ge "$CONCURRENCY" ]; then
        wait -n 2>/dev/null || wait
        RUNNING=$((RUNNING - 1))
    fi
done < "$POOL_CSV"
wait

TMP_OUT="$BASE/.pool-alive.tmp"
: > "$TMP_OUT"

ALIVE_CNT=0
REMOVED_CNT=0
FINISH_TIME=$(date '+%F %T')

for f in "$WORK_DIR"/*.res; do
    [ -f "$f" ] || continue
    IFS='|' read -r st ip port spd lat dc loc org extra < "$f"
    if [ "$st" = "OK" ]; then
        echo "${extra}|${ip},${port},${spd},${lat},${dc},${loc},${org},${FINISH_TIME}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        echo "  [高速池淘汰] ${ip}:${port} (${dc} ${spd}) ${extra} -> 直接移出高速池"
        REMOVED_CNT=$((REMOVED_CNT + 1))
    fi
done

{
    echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,更新时间"
    sort "$TMP_OUT" | cut -d'|' -f2-
} > "$POOL_CSV"

tail -n +2 "$POOL_CSV" | awk -F',' '$2!=80 && $2!=8080 && $2!=8880 && $2!=2052 && $2!=2082 && $2!=2086 && $2!=2095 {print $1":"$2"#"$5"-"$3"-"$4}' > "$POOL_TXT"

rm -rf "$WORK_DIR" "$TMP_OUT" "$BASE/.pool-fails.db"

echo "[$FINISH_TIME] 高速池测活完成：存活 ${ALIVE_CNT} 个，直接淘汰 ${REMOVED_CNT} 个。"

if [ "$REMOVED_CNT" -gt 0 ] && [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ]; then
    "$BASE/push-github.sh" || true
fi
