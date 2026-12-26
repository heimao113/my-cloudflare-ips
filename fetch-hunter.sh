#!/bin/bash
# 使用 Hunter (鹰图) 免费 OpenAPI 拉取三网精品机房 Cloudflare 443 反代 IP
# 自动写入 /usr/share/cf3net/inbox/ 并调用 scan-inbox.sh 测速 + 三网复筛 + 推 GitHub + 发 TG 通知
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

HUNTER_API_KEY="${HUNTER_API_KEY:-}"
HUNTER_PAGE_SIZE="${HUNTER_PAGE_SIZE:-50}"
HUNTER_QUERY="${HUNTER_QUERY:-(as.number=\"139341\" || as.number=\"906\" || as.number=\"25820\" || as.number=\"209554\" || as.number=\"45102\") && ip.port=\"443\" && header=\"cloudflare\"}"

if [ -z "$HUNTER_API_KEY" ]; then
    echo "[Hunter] 未配置 HUNTER_API_KEY，退出。"
    exit 1
fi

# 定时模式防风控随机抖动
if [ "${1:-}" = "--cron" ]; then
    JITTER=$(awk -v s="$(date +%s)" 'BEGIN{srand(s); print int(rand()*180)}')
    echo "[Hunter] 定时模式随机等待 ${JITTER}s..."
    sleep "$JITTER"
fi

# Base64 URL-safe 编码查询语法
SEARCH_B64=$(printf '%s' "$HUNTER_QUERY" | jq -sRr @base64 | tr -d '\n' | tr '+/' '-_')
END_TIME=$(date '+%Y-%m-%d')
START_TIME=$(date -d "@$(($(date +%s) - 30*86400))" '+%Y-%m-%d' 2>/dev/null || echo "2026-11-26")

echo "[$(date '+%F %T')] 正在调用 Hunter API 拉取精品 ASN 反代 IP (page_size=${HUNTER_PAGE_SIZE})..."
RESP=$(curl -s --max-time 20 -G "https://hunter.qianxin.com/openApi/search" \
    --data-urlencode "api-key=${HUNTER_API_KEY}" \
    --data-urlencode "search=${SEARCH_B64}" \
    --data-urlencode "page=1" \
    --data-urlencode "page_size=${HUNTER_PAGE_SIZE}" \
    --data-urlencode "is_web=3" \
    --data-urlencode "start_time=${START_TIME}" \
    --data-urlencode "end_time=${END_TIME}" || true)

CODE=$(echo "$RESP" | jq -r '.code // 0' 2>/dev/null || echo 0)
if [ "$CODE" != "200" ]; then
    MSG=$(echo "$RESP" | jq -r '.message // "unknown"' 2>/dev/null || echo "$RESP")
    echo "[Hunter] API 返回异常 (code=${CODE}): ${MSG}"
    exit 1
fi

REST_QUOTA=$(echo "$RESP" | jq -r '.data.rest_quota // "未知"')
TOTAL=$(echo "$RESP" | jq -r '.data.total // 0')
OUT_FILE="$BASE/inbox/hunter-$(date '+%Y%m%d-%H%M%S').txt"
mkdir -p "$BASE/inbox"

echo "$RESP" | jq -r '.data.arr[]? | "\(.ip):\(.port)"' | sort -u > "$OUT_FILE"
CNT=$(wc -l < "$OUT_FILE" | tr -d ' ')
echo "[Hunter] 成功拉取 ${CNT} 个唯一 IP:端口（命中总数 ${TOTAL}，今日剩余积分: ${REST_QUOTA}）"

if [ "$CNT" -gt 0 ]; then
    "$BASE/scan-inbox.sh"
else
    rm -f "$OUT_FILE"
    echo "[Hunter] 本次未拉取到新 IP。"
fi
