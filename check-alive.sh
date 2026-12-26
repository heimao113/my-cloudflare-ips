#!/bin/bash
# 每小时对三网精品库 (ip-3net-best.csv) 进行真实电信直连测活 (绕过 OpenBox & FakeIP)
# 连续失败 2 次自动淘汰失效 IP，存活的按实测握手延迟排序，有变化时同步 GitHub + 更新优选域名 DNS + 发 TG 通知
set -eu

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/check-alive.lock"
exec 8>"$LOCK_FILE"
flock -n 8 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

BEST_CSV="$BASE/ip-3net-best.csv"
BEST_TXT="$BASE/ip-3net-best.txt"
FAIL_DB="$BASE/.alive-fails.db"
CHECK_HOST="${CF_DNS_RECORD_NAME:-tg.99999996.xyz}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"
AUTO_SYNC_DNS="${AUTO_SYNC_DNS:-1}"

[ ! -s "$BEST_CSV" ] && exit 0
touch "$FAIL_DB"

echo "[$(date '+%F %T')] 开始对精品库执行每小时测活 (目标校验: ${CHECK_HOST}/health)..."

TMP_OUT="$BASE/.best-alive.tmp"
head -n 1 "$BEST_CSV" > "$TMP_OUT"
TMP_FAIL="$BASE/.alive-fails.new"
: > "$TMP_FAIL"

REMOVED_LIST=""
REMOVED_CNT=0
ALIVE_CNT=0

while IFS=',' read -r ip port spd lat dc loc org ct_a ct_l cu_a cu_l cm_a cm_l score upd; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue

    # 通过 cfdirect 物理直连电信校验 443 + TLS + /health (超时 5 秒)
    RES=$(cfdirect "curl -s --max-time 5 --resolve ${CHECK_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CHECK_HOST}/health 2>/dev/null" || echo "|000|9.999")
    CODE=$(echo "$RES" | awk -F'|' '{print $(NF-1)}')
    CONN=$(echo "$RES" | awk -F'|' '{print $NF}')

    if [ "$CODE" = "200" ]; then
        MS=$(awk -v c="$CONN" 'BEGIN{printf "%dms", c*1000}')
        echo "  [存活] ${ip}:${port} (${dc} ${spd}) 握手=${MS}"
        echo "${ip},${port},${spd},${MS},${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        prev=$(awk -v k="$ip" '$1==k{print $2}' "$FAIL_DB" | head -n 1)
        prev=${prev:-0}
        fails=$((prev + 1))
        if [ "$fails" -ge 2 ]; then
            echo "  [淘汰] ${ip}:${port} (${dc}) 连续 ${fails} 次测活失败 (code=${CODE}) -> 移出精品库"
            REMOVED_CNT=$((REMOVED_CNT + 1))
            REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd})"
        else
            echo "  [警告] ${ip}:${port} (${dc}) 第 1 次测活失败 (code=${CODE})，保留观察"
            echo "${ip} ${fails}" >> "$TMP_FAIL"
            echo "${ip},${port},${spd},${lat},${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_OUT"
            ALIVE_CNT=$((ALIVE_CNT + 1))
        fi
    fi
done < "$BEST_CSV"

mv "$TMP_FAIL" "$FAIL_DB"

# 按综合分升序重新排好序写回 BEST_CSV
head -n 1 "$TMP_OUT" > "$BEST_CSV"
tail -n +2 "$TMP_OUT" | sort -t',' -k14,14n >> "$BEST_CSV"
rm -f "$TMP_OUT"
tail -n +2 "$BEST_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$BEST_TXT"

echo "[$(date '+%F %T')] 测活完成：存活 ${ALIVE_CNT} 个，淘汰 ${REMOVED_CNT} 个。"

# 若有淘汰变化，自动同步优选域名 DNS + 推送 GitHub + 发 TG 通知
if [ "$REMOVED_CNT" -gt 0 ]; then
    [ "$AUTO_SYNC_DNS" -eq 1 ] && [ -x "$BASE/sync-cf-dns.sh" ] && "$BASE/sync-cf-dns.sh" || true
    [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ] && "$BASE/push-github.sh" || true
    if [ -x "$BASE/notify-tg.sh" ]; then
        "$BASE/notify-tg.sh" "🩺 <b>精品库每小时测活报告</b>
🕒 时间：$(date '+%F %T')
✅ 当前存活：<b>${ALIVE_CNT}</b> 个
🗑️ 连续失效淘汰：<b>${REMOVED_CNT}</b> 个${REMOVED_LIST}
已自动同步优选域名 DNS 与 GitHub。" || true
    fi
fi
