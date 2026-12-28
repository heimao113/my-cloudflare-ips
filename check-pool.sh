#!/bin/bash
# 每 30 分钟对本地高速池 (ip-pool.csv) 执行电信直连测延迟与测活 (绕过 OpenBox & FakeIP)
# 并发校验 /cdn-cgi/trace，更新实时握手延迟，连续 3 次失效自动移出高速池
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/check-pool.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

POOL_CSV="$BASE/ip-pool.csv"
POOL_TXT="$BASE/ip-pool.txt"
FAIL_DB="$BASE/.pool-fails.db"
CONCURRENCY="${POOL_CHECK_THREADS:-10}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"

[ ! -s "$POOL_CSV" ] && exit 0
touch "$FAIL_DB"

NOW_STR=$(date '+%F %T')
TOTAL_CNT=$(tail -n +2 "$POOL_CSV" | grep -cvE '^[[:space:]]*$' || echo 0)
echo "[$NOW_STR] 开始对本地高速池执行测延迟/测活（共 ${TOTAL_CNT} 个，并发 ${CONCURRENCY}）..."

WORK_DIR="$BASE/.pool-check-tmp"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"

# 并发测活每个 IP
IDX=0
RUNNING=0
while IFS=',' read -r ip port spd lat dc loc org upd; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue
    port="${port:-443}"
    IDX=$((IDX + 1))

    (
        RES=$(cfdirect "curl -s -k --max-time 4 --resolve speed.cloudflare.com:${port}:${ip} -w '\n__META__|%{http_code}|%{time_connect}' https://speed.cloudflare.com:${port}/cdn-cgi/trace 2>/dev/null" || printf '\n__META__|000|9.999')
        META=$(printf '%s\n' "$RES" | grep '^__META__|' | tail -n 1 || echo "__META__|000|9.999")
        CODE=$(echo "$META" | awk -F'|' '{print $2}')
        CONN=$(echo "$META" | awk -F'|' '{print $3}')
        COLO=$(printf '%s\n' "$RES" | sed -n 's/^colo=\([A-Z]\{3\}\).*/\1/p' | head -n 1)

        if [ "$CODE" = "200" ] && [ -n "$COLO" ]; then
            MS_NUM=$(awk -v c="$CONN" 'BEGIN{printf "%d", c*1000}')
            MS_KEY=$(printf '%06d' "$MS_NUM")
            printf 'OK|%s|%s|%s|%s|%s|%s|%s|%s\n' "$ip" "$port" "$spd" "${MS_NUM}ms" "$COLO" "$loc" "$org" "$MS_KEY" > "$WORK_DIR/${IDX}.res"
        else
            printf 'FAIL|%s|%s|%s|%s|%s|%s|%s|%s\n' "$ip" "$port" "$spd" "$lat" "$dc" "$loc" "$org" "${CODE:-000}" > "$WORK_DIR/${IDX}.res"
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
TMP_FAIL="$BASE/.pool-fails.new"
: > "$TMP_OUT"
: > "$TMP_FAIL"

ALIVE_CNT=0
WARN_CNT=0
REMOVED_CNT=0
FINISH_TIME=$(date '+%F %T')

for f in "$WORK_DIR"/*.res; do
    [ -f "$f" ] || continue
    IFS='|' read -r st ip port spd lat dc loc org extra < "$f"
    if [ "$st" = "OK" ]; then
        echo "${extra}|${ip},${port},${spd},${lat},${dc},${loc},${org},${FINISH_TIME}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        prev=$(awk -v k="$ip:$port" '$1==k{print $2}' "$FAIL_DB" | head -n 1)
        prev=${prev:-0}
        fails=$((prev + 1))
        if [ "$fails" -ge 3 ]; then
            echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 连续 ${fails} 次测活失败 (code=${extra}) -> 移出高速池"
            REMOVED_CNT=$((REMOVED_CNT + 1))
        else
            echo "${ip}:${port} ${fails}" >> "$TMP_FAIL"
            echo "999999|${ip},${port},${spd},${lat},${dc},${loc},${org},${upd:-$FINISH_TIME}" >> "$TMP_OUT"
            WARN_CNT=$((WARN_CNT + 1))
        fi
    fi
done

mv "$TMP_FAIL" "$FAIL_DB"

# 写回 ip-pool.csv：按最新实测延迟升序排列（低延迟活 IP 排最前）
{
    echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,更新时间"
    sort "$TMP_OUT" | cut -d'|' -f2-
} > "$POOL_CSV"

tail -n +2 "$POOL_CSV" | awk -F',' '$2!=80 && $2!=8080 && $2!=8880 && $2!=2052 && $2!=2082 && $2!=2086 && $2!=2095 {print $1":"$2"#"$5"-"$3"-"$4}' > "$POOL_TXT"
rm -rf "$WORK_DIR" "$TMP_OUT"

echo "[$FINISH_TIME] 高速池测活完成：存活 ${ALIVE_CNT} 个，警告观察 ${WARN_CNT} 个，连续失效淘汰 ${REMOVED_CNT} 个。"

if [ "$REMOVED_CNT" -gt 0 ] && [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ]; then
    "$BASE/push-github.sh" || true
fi
