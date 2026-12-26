#!/bin/bash
# 自动将三网精品库 (ip-3net-best.csv) 中通过实时 200 {"ok":true} 校验的前 N 个（默认 5）精品 IP
# 同步到 Cloudflare 优选池域名 A 记录（灰云仅 DNS，先补新再删旧零中断替换，杜绝 1034/坏IP 混入）
set -eu

BASE="/usr/share/cf3net"
[ -f "$BASE/config.env" ] && source "$BASE/config.env"

CF_DNS_API_TOKEN="${CF_DNS_API_TOKEN:-}"
CF_DNS_ZONE_NAME="${CF_DNS_ZONE_NAME:-}"         # 如 99999996.xyz
CF_DNS_RECORD_NAME="${CF_DNS_RECORD_NAME:-}"     # 如 tg.99999996.xyz (作为纯优选 IP 池域名)
CF_HEALTH_HOST="${CF_HEALTH_HOST:-tg.heimaoby.cc.cd}"
CF_DNS_MAX_IPS="${CF_DNS_MAX_IPS:-5}"            # 默认挂最稳前 5 个，其余留精品库做替补席
BEST_CSV="$BASE/ip-3net-best.csv"

if [ -z "$CF_DNS_API_TOKEN" ] || [ -z "$CF_DNS_ZONE_NAME" ] || [ -z "$CF_DNS_RECORD_NAME" ]; then
    echo "[DNS] 未配置 CF_DNS_API_TOKEN / CF_DNS_ZONE_NAME / CF_DNS_RECORD_NAME，跳过自动推送优选域名。"
    exit 0
fi

if [ ! -s "$BEST_CSV" ]; then
    echo "[DNS] 精品库为空，跳过。"
    exit 0
fi

# 1. 写入前强校验：逐个直连校验 CF_HEALTH_HOST/health 返回 200 且含 {"ok":true}，凑齐前 CF_DNS_MAX_IPS 个
echo "[DNS] 正在对精品库执行入库前防 1034 强校验 (目标: https://${CF_HEALTH_HOST}/health，上限前 ${CF_DNS_MAX_IPS} 个)..."
TMP_OK="$BASE/.dns-ok.tmp"
: > "$TMP_OK"
OK_CNT=0

while IFS=',' read -r ip rest; do
    [ -z "$ip" ] && continue
    [ "$ip" = "IP" ] && continue
    echo "$ip" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || continue

    RES=$(cfdirect "curl -s --max-time 5 --resolve ${CF_HEALTH_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CF_HEALTH_HOST}/health 2>/dev/null" || echo "|000|9.999")
    CODE=$(echo "$RES" | awk -F'|' '{print $(NF-1)}')
    CONN=$(echo "$RES" | awk -F'|' '{print $NF}')

    if [ "$CODE" = "200" ] && echo "$RES" | grep -q '"ok":true'; then
        MS=$(awk -v c="$CONN" 'BEGIN{printf "%dms", c*1000}')
        echo "  [通过] ${ip} (200 ok, 握手 ${MS})"
        echo "$ip" >> "$TMP_OK"
        OK_CNT=$((OK_CNT + 1))
        [ "$OK_CNT" -ge "$CF_DNS_MAX_IPS" ] && break
    else
        echo "  [拦截] ${ip} 校验未通过 (code=${CODE})，禁止写入 DNS"
    fi
done < "$BEST_CSV"

DESIRED=$(sort -u "$TMP_OK")
rm -f "$TMP_OK"
DESIRED_CNT=$(echo "$DESIRED" | grep -c '.' || true)

if [ "$DESIRED_CNT" -eq 0 ]; then
    echo "[DNS] 无通过强校验的 IP，保留现有 DNS 记录不变。"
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

echo "[DNS] 正在同步前 ${DESIRED_CNT} 个纯净精品 IP 到 ${CF_DNS_RECORD_NAME} (灰云仅 DNS，先补新再删旧)..."

for ip in $DESIRED; do
    if ! echo "$EXISTING_IPS" | grep -qx "$ip"; then
        RESP=$(curl -s --max-time 15 -X POST \
            -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
            -d "{\"type\":\"A\",\"name\":\"${CF_DNS_RECORD_NAME}\",\"content\":\"${ip}\",\"ttl\":60,\"proxied\":false}")
        if echo "$RESP" | jq -e '.success == true' >/dev/null 2>&1; then
            echo "  + 添加 A 记录: ${ip}"
        else
            echo "  ! 添加失败 ${ip}: $(echo "$RESP" | jq -c '.errors')"
        fi
    fi
done

echo "$EXISTING_JSON" | jq -r '.result[]? | "\(.id)|\(.content)"' | while IFS='|' read -r rid rip; do
    [ -z "$rid" ] && continue
    if ! echo "$DESIRED" | grep -qx "$rip"; then
        curl -s --max-time 15 -X DELETE \
            -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${rid}" >/dev/null
        echo "  - 删除旧 A 记录: ${rip}"
    fi
done

echo "[DNS] ${CF_DNS_RECORD_NAME} 优选池同步完成（当前共 ${DESIRED_CNT} 条纯净精品 A 记录）。"
