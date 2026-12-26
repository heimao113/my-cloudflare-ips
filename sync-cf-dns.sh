#!/bin/bash
# 自动将三网精品库 (ip-3net-best.csv) 前 N 个（默认 20）存活 IP 同步到 Cloudflare 优选域名 A 记录（灰云仅 DNS）
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

CF_DNS_API_TOKEN="${CF_DNS_API_TOKEN:-}"
CF_DNS_ZONE_NAME="${CF_DNS_ZONE_NAME:-}"         # 如 99999996.xyz
CF_DNS_RECORD_NAME="${CF_DNS_RECORD_NAME:-}"     # 如 tg.99999996.xyz
CF_DNS_MAX_IPS="${CF_DNS_MAX_IPS:-20}"           # 最多同步前 20 个精品 IP
BEST_CSV="$BASE/ip-3net-best.csv"

if [ -z "$CF_DNS_API_TOKEN" ] || [ -z "$CF_DNS_ZONE_NAME" ] || [ -z "$CF_DNS_RECORD_NAME" ]; then
    echo "[DNS] 未配置 CF_DNS_API_TOKEN / CF_DNS_ZONE_NAME / CF_DNS_RECORD_NAME，跳过自动推送优选域名。"
    exit 0
fi

if [ ! -s "$BEST_CSV" ]; then
    echo "[DNS] 精品库为空，跳过。"
    exit 0
fi

# 1. 提取前 CF_DNS_MAX_IPS 个精品 IPv4
DESIRED=$(tail -n +2 "$BEST_CSV" | awk -F',' '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $1}' | head -n "$CF_DNS_MAX_IPS" | sort -u)
DESIRED_CNT=$(echo "$DESIRED" | grep -c '.' || true)
if [ "$DESIRED_CNT" -eq 0 ]; then
    echo "[DNS] 无有效 IPv4，跳过。"
    exit 0
fi

# 2. 查询 Zone ID
ZONE_ID=$(curl -s --max-time 15 \
    -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones?name=${CF_DNS_ZONE_NAME}" \
    | jq -r '.result[0].id // empty')

if [ -z "$ZONE_ID" ]; then
    echo "[DNS] 无法获取区域 ${CF_DNS_ZONE_NAME} 的 Zone ID，请检查 CF_DNS_API_TOKEN 权限。"
    exit 1
fi

# 3. 查询现有 A 记录
EXISTING_JSON=$(curl -s --max-time 15 \
    -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${CF_DNS_RECORD_NAME}&per_page=100")

EXISTING_IPS=$(echo "$EXISTING_JSON" | jq -r '.result[]?.content // empty' | sort -u)

if [ "$DESIRED" = "$EXISTING_IPS" ]; then
    echo "[DNS] ${CF_DNS_RECORD_NAME} 的 ${DESIRED_CNT} 条优选 A 记录已是最新，无需更新。"
    exit 0
fi

echo "[DNS] 正在同步前 ${DESIRED_CNT} 个三网精品 IP 到 ${CF_DNS_RECORD_NAME} (灰云仅 DNS)..."

# 4. 添加新晋前 20 的 IP
ADDED=0
for ip in $DESIRED; do
    if ! echo "$EXISTING_IPS" | grep -qx "$ip"; then
        RESP=$(curl -s --max-time 15 -X POST \
            -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
            -d "{\"type\":\"A\",\"name\":\"${CF_DNS_RECORD_NAME}\",\"content\":\"${ip}\",\"ttl\":60,\"proxied\":false}")
        if echo "$RESP" | jq -e '.success == true' >/dev/null 2>&1; then
            echo "  + 添加 A 记录: ${ip}"
            ADDED=$((ADDED + 1))
        else
            echo "  ! 添加失败 ${ip}: $(echo "$RESP" | jq -c '.errors')"
        fi
    fi
done

# 5. 删除已掉出前 20 或失效的旧 IP
DELETED=0
echo "$EXISTING_JSON" | jq -r '.result[]? | "\(.id)|\(.content)"' | while IFS='|' read -r rid rip; do
    [ -z "$rid" ] && continue
    if ! echo "$DESIRED" | grep -qx "$rip"; then
        curl -s --max-time 15 -X DELETE \
            -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${rid}" >/dev/null
        echo "  - 删除旧 A 记录: ${rip}"
        DELETED=$((DELETED + 1))
    fi
done

echo "[DNS] ${CF_DNS_RECORD_NAME} 优选域名同步完成（当前共 ${DESIRED_CNT} 条精品 A 记录）。"
