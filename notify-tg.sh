#!/bin/bash
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"
TG_PROXY="${TG_PROXY:-}"

if [ -z "$TG_BOT_TOKEN" ] || [ -z "$TG_CHAT_ID" ]; then
    echo "[TG] 未配置 TG_BOT_TOKEN 或 TG_CHAT_ID，跳过通知。"
    exit 0
fi

MSG="${1:-}"
if [ "$MSG" = "--test" ]; then
    MSG="✅ <b>CF-3Net-Finder 通知通道自检成功</b>
时间：$(date '+%F %T')
软路由三网优选框架已接管定时任务，后续将自动推送：
• 本地 IP 库新增量
• 三网 IP 库入库明细
• 三网精品 IP 库入库明细"
elif [ -z "$MSG" ]; then
    MSG=$(cat)
fi

CURL_ARGS=(-s --max-time 15 -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage")
[ -n "$TG_PROXY" ] && CURL_ARGS+=(-x "$TG_PROXY")

RESP=$(curl "${CURL_ARGS[@]}" \
    --data-urlencode "chat_id=${TG_CHAT_ID}" \
    --data-urlencode "text=${MSG}" \
    -d "parse_mode=HTML" \
    -d "disable_web_page_preview=true" || true)

if echo "$RESP" | jq -e '.ok == true' >/dev/null 2>&1; then
    echo "[TG] 通知发送成功。"
else
    echo "[TG] 通知发送失败: $(echo "$RESP" | head -c 160)"
fi
