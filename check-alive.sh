#!/bin/bash
# 每小时对三网精品库 (ip-3net-best.csv) 进行真实电信直连测活 (绕过 OpenBox & FakeIP)
# 测不到延迟（连接失败/非 200 或三网存在 -1 无延迟）直接淘汰，有变化时同步 GitHub + 更新优选域名 DNS + 发 TG 通知
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/check-alive.lock"
exec 8>"$LOCK_FILE"
flock -n 8 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

BEST_CSV="$BASE/ip-3net-best.csv"
BEST_TXT="$BASE/ip-3net-best.txt"
CHECK_HOST="${CF_HEALTH_HOST:-tg.heimaoby.cc.cd}"
AUTO_PUSH_GITHUB="${AUTO_PUSH_GITHUB:-1}"
AUTO_SYNC_DNS="${AUTO_SYNC_DNS:-1}"

[ ! -s "$BEST_CSV" ] && exit 0

echo "[$(date '+%F %T')] 开始对精品库执行每小时测活 (目标校验: ${CHECK_HOST}/health，测不到延迟直接淘汰)..."

TMP_OUT="$BASE/.best-alive.tmp"
head -n 1 "$BEST_CSV" > "$TMP_OUT"

REMOVED_LIST=""
REMOVED_CNT=0
ALIVE_CNT=0

while IFS=',' read -r ip port spd lat dc loc org ct_a ct_l cu_a cu_l cm_a cm_l score upd; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue

    # 若三网任意一网测不到延迟 (-1)，直接淘汰
    if [ "$ct_a" = "-1" ] || [ "$cu_a" = "-1" ] || [ "$cm_a" = "-1" ]; then
        echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 存在未测出延迟的三网项 (电信=${ct_a} 联通=${cu_a} 移动=${cm_a}) -> 直接移出精品库"
        REMOVED_CNT=$((REMOVED_CNT + 1))
        REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, 三网缺延迟)"
        continue
    fi

    # 通过 cfdirect 物理直连电信校验 443 + TLS + /health (超时 5 秒)
    RES=$(cfdirect "curl -s --max-time 5 --resolve ${CHECK_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CHECK_HOST}/health 2>/dev/null" || echo "|000|9.999")
    CODE=$(echo "$RES" | awk -F'|' '{print $(NF-1)}')
    CONN=$(echo "$RES" | awk -F'|' '{print $NF}')

    if [ "$CODE" = "200" ] && awk -v c="$CONN" 'BEGIN{exit !(c+0 > 0 && c+0 < 5)}'; then
        MS=$(awk -v c="$CONN" 'BEGIN{printf "%dms", c*1000}')
        echo "  [存活] ${ip}:${port} (${dc} ${spd}) 握手=${MS}"
        echo "${ip},${port},${spd},${MS},${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 测不到延迟/测活失败 (code=${CODE}) -> 直接移出精品库"
        REMOVED_CNT=$((REMOVED_CNT + 1))
        REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, code=${CODE})"
    fi
done < "$BEST_CSV"

# 按综合分升序重新排好序写回 BEST_CSV
head -n 1 "$TMP_OUT" > "$BEST_CSV"
tail -n +2 "$TMP_OUT" | sort -t',' -k14,14n >> "$BEST_CSV"
rm -f "$TMP_OUT"
tail -n +2 "$BEST_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$BEST_TXT"

echo "[$(date '+%F %T')] 测活完成：存活 ${ALIVE_CNT} 个，直接淘汰 ${REMOVED_CNT} 个。"

if [ "$REMOVED_CNT" -gt 0 ]; then
    [ "$AUTO_SYNC_DNS" -eq 1 ] && [ -x "$BASE/sync-cf-dns.sh" ] && "$BASE/sync-cf-dns.sh" || true
    [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ] && "$BASE/push-github.sh" || true
    if [ -x "$BASE/notify-tg.sh" ]; then
        "$BASE/notify-tg.sh" "🩺 <b>精品库每小时测活报告</b>
🕒 时间：$(date '+%F %T')
✅ 当前存活：<b>${ALIVE_CNT}</b> 个
🗑️ 测不到延迟直接淘汰：<b>${REMOVED_CNT}</b> 个${REMOVED_LIST}
已自动同步优选域名 DNS 与 GitHub。" || true
    fi
fi
