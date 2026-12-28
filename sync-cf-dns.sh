#!/bin/bash
# 多场景优选域名 Cloudflare DNS 自动同步（灰云仅 DNS，先补新再删旧零中断替换）
# 支持：
#   1. tg.99999996.xyz   -> 三网精品库第 1 名（强校验 tg.heimaoby.cc.cd/health，专供 TG）
#   2. sub.99999996.xyz  -> 三网精品库前 10 名（通用三网主力优选）
#   3. hk.99999996.xyz   -> 亚太低延迟三网优选前 8 名（HKG/SIN/ICN/NRT/TPE）
#   4. us.99999996.xyz   -> 美西三网优选前 8 名（LAX/SJC/SEA/SFO，不足时从高速池美西 443 补齐）
#   5. fast.99999996.xyz -> 本地高速池 443 端口前 15 名（按最新实测延迟排序）
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/sync-cf-dns.lock"
exec 7>"$LOCK_FILE"
flock -w 30 7 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

CF_DNS_API_TOKEN="${CF_DNS_API_TOKEN:-}"
CF_DNS_ZONE_NAME="${CF_DNS_ZONE_NAME:-99999996.xyz}"
CF_HEALTH_HOST="${CF_HEALTH_HOST:-tg.heimaoby.cc.cd}"

BEST_CSV="$BASE/ip-3net-best.csv"
ALL3_CSV="$BASE/ip-3net-all.csv"
POOL_CSV="$BASE/ip-pool.csv"

if [ -z "$CF_DNS_API_TOKEN" ] || [ -z "$CF_DNS_ZONE_NAME" ]; then
    echo "[DNS] 未配置 CF_DNS_API_TOKEN / CF_DNS_ZONE_NAME，跳过同步。"
    exit 0
fi

# 查询一次 Zone ID 复用给全部子域名
ZONE_ID=$(curl -s --max-time 15 \
    -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones?name=${CF_DNS_ZONE_NAME}" \
    | jq -r '.result[0].id // empty')

if [ -z "$ZONE_ID" ]; then
    echo "[DNS] 无法获取区域 ${CF_DNS_ZONE_NAME} 的 Zone ID，请检查 CF_DNS_API_TOKEN 权限。"
    exit 1
fi

# 校验单个 IP（mode=tg 校验 Worker /health；mode=cf 校验 speed.cloudflare.com /cdn-cgi/trace）
verify_ip() {
    local ip="$1"
    local mode="$2"
    if [ "$mode" = "tg" ]; then
        local res code conn
        res=$(cfdirect "curl -s --max-time 5 --resolve ${CF_HEALTH_HOST}:443:${ip} -w '|%{http_code}|%{time_connect}' https://${CF_HEALTH_HOST}/health 2>/dev/null" || echo "|000|9.999")
        code=$(echo "$res" | awk -F'|' '{print $(NF-1)}')
        conn=$(echo "$res" | awk -F'|' '{print $NF}')
        if [ "$code" = "200" ] && echo "$res" | grep -q '"ok":true' && awk -v c="$conn" 'BEGIN{exit !(c+0 > 0 && c+0 < 5)}'; then
            return 0
        fi
        return 1
    else
        local res meta code colo
        res=$(cfdirect "curl -s -k --max-time 4 --resolve speed.cloudflare.com:443:${ip} -w '\n__META__|%{http_code}' https://speed.cloudflare.com/cdn-cgi/trace 2>/dev/null" || printf '\n__META__|000')
        meta=$(printf '%s\n' "$res" | grep '^__META__|' | tail -n 1 || echo "__META__|000")
        code=$(echo "$meta" | awk -F'|' '{print $2}')
        colo=$(printf '%s\n' "$res" | sed -n 's/^colo=\([A-Z]\{3\}\).*/\1/p' | head -n 1)
        if [ "$code" = "200" ] && [ -n "$colo" ]; then
            return 0
        fi
        return 1
    fi
}

# 将候选 IP 列表经过校验后，零中断同步到指定子域名 A 记录
sync_record() {
    local fqdn="$1"
    local max_ips="$2"
    local mode="$3"
    local cand_file="$4"

    if [ ! -s "$cand_file" ]; then
        echo "[DNS] ${fqdn}: 无候选 IP，跳过。"
        return 0
    fi

    local tmp_ok="$BASE/.dns-ok-${fqdn}.tmp"
    : > "$tmp_ok"
    local ok_cnt=0

    while read -r ip; do
        [ -z "$ip" ] && continue
        echo "$ip" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || continue
        if grep -qx "$ip" "$tmp_ok" 2>/dev/null; then
            continue
        fi
        if verify_ip "$ip" "$mode"; then
            echo "$ip" >> "$tmp_ok"
            ok_cnt=$((ok_cnt + 1))
            [ "$ok_cnt" -ge "$max_ips" ] && break
        fi
    done < "$cand_file"

    local desired desired_cnt
    desired=$(sort -u "$tmp_ok")
    rm -f "$tmp_ok"
    desired_cnt=$(echo "$desired" | grep -c '.' || true)

    if [ "$desired_cnt" -eq 0 ]; then
        echo "[DNS] ${fqdn}: 无通过校验的 IP，保留现有记录不变。"
        return 0
    fi

    local existing_json existing_ips
    existing_json=$(curl -s --max-time 15 \
        -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
        -H "Content-Type: application/json" \
        "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${fqdn}&per_page=100")

    existing_ips=$(echo "$existing_json" | jq -r '.result[]?.content // empty' | sort -u)

    if [ "$desired" = "$existing_ips" ]; then
        echo "[DNS] ${fqdn}: ${desired_cnt} 条 A 记录已是最新，无需更新。"
        return 0
    fi

    echo "[DNS] ${fqdn}: 同步 ${desired_cnt} 条纯净 A 记录（先补新再删旧）..."

    for ip in $desired; do
        if ! echo "$existing_ips" | grep -qx "$ip"; then
            local resp
            resp=$(curl -s --max-time 15 -X POST \
                -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
                -H "Content-Type: application/json" \
                "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records" \
                -d "{\"type\":\"A\",\"name\":\"${fqdn}\",\"content\":\"${ip}\",\"ttl\":60,\"proxied\":false}")
            if echo "$resp" | jq -e '.success == true' >/dev/null 2>&1; then
                echo "  + ${fqdn} -> ${ip}"
            else
                echo "  ! ${fqdn} 添加失败 ${ip}: $(echo "$resp" | jq -c '.errors')"
            fi
        fi
    done

    echo "$existing_json" | jq -r '.result[]? | "\(.id)|\(.content)"' | while IFS='|' read -r rid rip; do
        [ -z "$rid" ] && continue
        if ! echo "$desired" | grep -qx "$rip"; then
            curl -s --max-time 15 -X DELETE \
                -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
                -H "Content-Type: application/json" \
                "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${rid}" >/dev/null
            echo "  - ${fqdn} 移除旧 IP: ${rip}"
        fi
    done
}

# 生成各类候选 IP 列表（仅取 443 端口）
TMP_BEST="$BASE/.dns-cand-best.tmp"
TMP_HK="$BASE/.dns-cand-hk.tmp"
TMP_US="$BASE/.dns-cand-us.tmp"
TMP_FAST="$BASE/.dns-cand-fast.tmp"
: > "$TMP_BEST"; : > "$TMP_HK"; : > "$TMP_US"; : > "$TMP_FAST"

if [ -s "$BEST_CSV" ]; then
    tail -n +2 "$BEST_CSV" | awk -F',' '$2==443 {print $1}' > "$TMP_BEST"
fi

# 亚太候选：优先精品库，再补三网可用库，再补本地高速池亚太 443
{
    [ -s "$BEST_CSV" ] && tail -n +2 "$BEST_CSV" | awk -F',' '$2==443 && ($5 ~ /^(HKG|SIN|ICN|NRT|KIX|TPE|KHH|MFM)$/ || $6 ~ /^(HK|SG|KR|JP|TW)$/) {print $1}'
    [ -s "$ALL3_CSV" ] && tail -n +2 "$ALL3_CSV" | awk -F',' '$2==443 && ($5 ~ /^(HKG|SIN|ICN|NRT|KIX|TPE|KHH|MFM)$/ || $6 ~ /^(HK|SG|KR|JP|TW)$/) {print $1}'
    [ -s "$POOL_CSV" ] && tail -n +2 "$POOL_CSV" | awk -F',' '$2==443 && ($5 ~ /^(HKG|SIN|ICN|NRT|KIX|TPE|KHH|MFM)$/ || $6 ~ /^(HK|SG|KR|JP|TW)$/) {print $1}'
} | awk '!seen[$0]++' | head -n 20 > "$TMP_HK"

# 美西候选：优先精品库，再补三网可用库，再补本地高速池美西 443
{
    [ -s "$BEST_CSV" ] && tail -n +2 "$BEST_CSV" | awk -F',' '$2==443 && ($5 ~ /^(LAX|SJC|SEA|SFO|PDX|LAS|DEN)$/ || $6 == "US") {print $1}'
    [ -s "$ALL3_CSV" ] && tail -n +2 "$ALL3_CSV" | awk -F',' '$2==443 && ($5 ~ /^(LAX|SJC|SEA|SFO|PDX|LAS|DEN)$/ || $6 == "US") {print $1}'
    [ -s "$POOL_CSV" ] && tail -n +2 "$POOL_CSV" | awk -F',' '$2==443 && ($5 ~ /^(LAX|SJC|SEA|SFO|PDX|LAS|DEN)$/ || $6 == "US") {print $1}'
} | awk '!seen[$0]++' | head -n 20 > "$TMP_US"

# 本地高速池候选：取延迟最低前 30 个 443 端口 IP 做校验，挑前 15 个上线
if [ -s "$POOL_CSV" ]; then
    tail -n +2 "$POOL_CSV" | awk -F',' '$2==443 {print $1}' | head -n 30 > "$TMP_FAST"
fi

# 依次同步 5 个优选子域名
sync_record "tg.${CF_DNS_ZONE_NAME}"   1  "tg" "$TMP_BEST"
sync_record "sub.${CF_DNS_ZONE_NAME}"  10 "cf" "$TMP_BEST"
sync_record "hk.${CF_DNS_ZONE_NAME}"   8  "cf" "$TMP_HK"
sync_record "us.${CF_DNS_ZONE_NAME}"   8  "cf" "$TMP_US"
sync_record "fast.${CF_DNS_ZONE_NAME}" 15 "cf" "$TMP_FAST"

rm -f "$TMP_BEST" "$TMP_HK" "$TMP_US" "$TMP_FAST"
echo "[DNS] 全部 5 个优选域名同步检查完毕。"
