#!/bin/bash
# 每 30 分钟对三网精品库 (ip-3net-best.csv) 进行真实电信直连测活 (绕过 OpenBox & FakeIP)
# 测不到延迟（连接失败/非 200 或三网存在 -1 无延迟）直接淘汰
# 使用补零数字键严格按综合分升序排列（修复 BusyBox sort 排序失效问题）
# 测活完毕自动同步多优选域名 DNS；有淘汰变化时推送 GitHub + 发 TG 通知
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

# 日志自动截断，防止长期运行占满软路由空间
for lf in "$BASE/cron-scan.log" "$BASE/check-alive.log" "$BASE/check-pool.log"; do
    if [ -f "$lf" ]; then
        lc=$(wc -l < "$lf" 2>/dev/null | tr -d ' ')
        if [ "${lc:-0}" -gt 2500 ]; then
            tail -n 1500 "$lf" > "${lf}.tmp" && mv "${lf}.tmp" "$lf"
        fi
    fi
done

echo "[$(date '+%F %T')] 开始对精品库执行 30 分钟测活 (目标校验: ${CHECK_HOST}/health，测不到延迟直接淘汰)..."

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
        SCORE_KEY=$(awk -v s="${score:-9999}" 'BEGIN{printf "%010.2f", s+0}')
        echo "  [存活] ${ip}:${port} (${dc} ${spd}) 综合分=${score} 握手=${MS}"
        echo "${SCORE_KEY}|${ip},${port},${spd},${MS},${dc},${loc},${org},${ct_a},${ct_l},${cu_a},${cu_l},${cm_a},${cm_l},${score},${upd}" >> "$TMP_OUT"
        ALIVE_CNT=$((ALIVE_CNT + 1))
    else
        echo "  [淘汰] ${ip}:${port} (${dc} ${spd}) 测不到延迟/测活失败 (code=${CODE}) -> 直接移出精品库"
        REMOVED_CNT=$((REMOVED_CNT + 1))
        REMOVED_LIST="${REMOVED_LIST}
❌ <code>${ip}:${port}</code> (${dc} ${spd}, code=${CODE})"
    fi
done < "$BEST_CSV"

# 严格按补零综合分升序写回 BEST_CSV（修复 BusyBox sort -k14,14n 失效问题）
{
    echo "IP,端口,电信实测速度,电信本地延迟,数据中心,地区,ASN组织,电信延迟ms,电信丢包%,联通延迟ms,联通丢包%,移动延迟ms,移动丢包%,综合分,更新时间"
    sort "$TMP_OUT" | cut -d'|' -f2-
} > "$BEST_CSV"
rm -f "$TMP_OUT"
tail -n +2 "$BEST_CSV" | awk -F',' '{print $1":"$2"#"$5"-"$3}' > "$BEST_TXT"

echo "[$(date '+%F %T')] 测活完成：存活 ${ALIVE_CNT} 个，直接淘汰 ${REMOVED_CNT} 个。"

# 每 30 分钟测活完自动检查并同步 5 个优选域名 DNS（无变化则自动跳过不消耗 API）
if [ "$AUTO_SYNC_DNS" -eq 1 ] && [ -x "$BASE/sync-cf-dns.sh" ]; then
    "$BASE/sync-cf-dns.sh" || true
fi

if [ "$REMOVED_CNT" -gt 0 ]; then
    [ "$AUTO_PUSH_GITHUB" -eq 1 ] && [ -x "$BASE/push-github.sh" ] && "$BASE/push-github.sh" || true
    if [ -x "$BASE/notify-tg.sh" ]; then
        "$BASE/notify-tg.sh" "🩺 <b>精品库 30 分钟测活报告</b>
🕒 时间：$(date '+%F %T')
✅ 当前存活：<b>${ALIVE_CNT}</b> 个
🗑️ 测不到延迟直接淘汰：<b>${REMOVED_CNT}</b> 个${REMOVED_LIST}
已自动同步多优选域名 DNS 与 GitHub。" || true
    fi
fi
