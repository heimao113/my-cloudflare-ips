#!/bin/bash
# 腾讯云 DNSPod 三网分线路自动优选替换脚本（TC3-HMAC-SHA256，纯 Bash + OpenSSL）
# 自动同步：
#   1. dx.517678.xyz (默认线路) -> 电信延迟/丢包最优前 8 个活 IP
#   2. lt.517678.xyz (默认线路) -> 联通延迟/丢包最优前 8 个活 IP
#   3. yd.517678.xyz (默认线路) -> 移动延迟/丢包最优前 8 个活 IP
#   4. cf.517678.xyz (单域名智能分线路) -> 电信线路/联通线路/移动线路/默认线路自动分流
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/sync-dnspod.lock"
exec 5>"$LOCK_FILE"
flock -n 5 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

SECRET_ID="${DNSPOD_SECRET_ID:-}"
SECRET_KEY="${DNSPOD_SECRET_KEY:-}"
DOMAIN="${DNSPOD_DOMAIN:-517678.xyz}"
MAX_IPS="${DNSPOD_MAX_IPS:-2}"

BEST_CSV="$BASE/ip-3net-best.csv"
ALL3_CSV="$BASE/ip-3net-all.csv"

if [ -z "$SECRET_ID" ] || [ -z "$SECRET_KEY" ] || [ -z "$DOMAIN" ]; then
    echo "[DNSPod] 未配置 DNSPOD_SECRET_ID / DNSPOD_SECRET_KEY / DNSPOD_DOMAIN，跳过。"
    exit 0
fi

TC_HOST="dnspod.tencentcloudapi.com"
TC_SERVICE="dnspod"
TC_VERSION="2021-03-23"

sha256_hex() {
    printf '%s' "$1" | openssl dgst -sha256 -hex 2>/dev/null | awk '{print $NF}'
}

hmac_sha256_hex_keystr() {
    local key="$1"
    local msg="$2"
    printf '%s' "$msg" | openssl dgst -sha256 -hmac "$key" -hex 2>/dev/null | awk '{print $NF}'
}

hmac_sha256_hex_keyhex() {
    local keyhex="$1"
    local msg="$2"
    printf '%s' "$msg" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:${keyhex}" -hex 2>/dev/null | awk '{print $NF}'
}

tc_api() {
    local action="$1"
    local payload="$2"
    local ts date hashed_payload canonical cred_scope s2s k_date k_svc k_sign sig auth

    ts=$(date -u +%s)
    date=$(date -u -d "@$ts" +%Y-%m-%d 2>/dev/null || date -u +%Y-%m-%d)
    hashed_payload=$(sha256_hex "$payload")
    canonical=$(printf 'POST\n/\n\ncontent-type:application/json; charset=utf-8\nhost:%s\n\ncontent-type;host\n%s' "$TC_HOST" "$hashed_payload")
    cred_scope="${date}/${TC_SERVICE}/tc3_request"
    s2s=$(printf 'TC3-HMAC-SHA256\n%s\n%s\n%s' "$ts" "$cred_scope" "$(sha256_hex "$canonical")")

    k_date=$(hmac_sha256_hex_keystr "TC3${SECRET_KEY}" "$date")
    k_svc=$(hmac_sha256_hex_keyhex "$k_date" "$TC_SERVICE")
    k_sign=$(hmac_sha256_hex_keyhex "$k_svc" "tc3_request")
    sig=$(hmac_sha256_hex_keyhex "$k_sign" "$s2s")

    auth="TC3-HMAC-SHA256 Credential=${SECRET_ID}/${cred_scope}, SignedHeaders=content-type;host, Signature=${sig}"

    curl -s --max-time 15 -X POST "https://${TC_HOST}/" \
        -H "Authorization: ${auth}" \
        -H "Content-Type: application/json; charset=utf-8" \
        -H "Host: ${TC_HOST}" \
        -H "X-TC-Action: ${action}" \
        -H "X-TC-Timestamp: ${ts}" \
        -H "X-TC-Version: ${TC_VERSION}" \
        -d "$payload" 2>/dev/null || true
}

# 校验 IP 为真实存活 CF 反代且非不支持 WS 的半残网关
verify_cf_ip() {
    local ip="$1"
    local res meta code colo out_ip
    res=$(cfdirect "curl -s -k --connect-timeout 2 --max-time 4 --resolve speed.cloudflare.com:443:${ip} -w '\n__META__|%{http_code}' https://speed.cloudflare.com/cdn-cgi/trace 2>/dev/null" || printf '\n__META__|000')
    meta=$(printf '%s\n' "$res" | grep '^__META__|' | tail -n 1 || echo "__META__|000")
    code=$(echo "$meta" | awk -F'|' '{print $2}')
    colo=$(printf '%s\n' "$res" | sed -n 's/^colo=\([A-Z]\{3\}\).*/\1/p' | head -n 1)
    out_ip=$(printf '%s\n' "$res" | sed -n 's/^ip=\(.*\)/\1/p' | head -n 1)
    [ "$code" = "200" ] && [ -n "$colo" ] || return 1
    case "$out_ip" in
        2001:df1:7880:*) return 1 ;;
    esac
    return 0
}

# 从精品库 + 三网可用库按指定运营商（ct / cu / cm / def）挑选并实时校验前 MAX_IPS 个 IP
pick_isp_ips() {
    local isp="$1"
    local out_file="$2"
    local raw_file="$BASE/.dnspod-raw-${isp}.tmp"
    : > "$raw_file"
    : > "$out_file"

    {
        [ -s "$BEST_CSV" ] && tail -n +2 "$BEST_CSV"
        [ -s "$ALL3_CSV" ] && tail -n +2 "$ALL3_CSV"
    } | awk -F',' -v isp="$isp" '
    $2 == 443 && !seen[$1]++ {
        if (isp == "ct") {
            if ($8 == "" || $8+0 <= 0) next
            key = $8 + ($9+0) * 15
        } else if (isp == "cu") {
            if ($10 == "" || $10+0 <= 0) next
            key = $10 + ($11+0) * 15
        } else if (isp == "cm") {
            if ($12 == "" || $12+0 <= 0) next
            key = $12 + ($13+0) * 15
        } else {
            key = ($14 == "" ? 9999 : $14+0)
        }
        printf "%010.2f|%s\n", key, $1
    }' | sort | cut -d'|' -f2 | head -n 20 > "$raw_file"

    local cnt=0
    while read -r ip; do
        [ -z "$ip" ] && continue
        if verify_cf_ip "$ip"; then
            echo "$ip" >> "$out_file"
            cnt=$((cnt + 1))
            [ "$cnt" -ge "$MAX_IPS" ] && break
        fi
    done < "$raw_file"
    rm -f "$raw_file"
}

# 同步指定子域名 + 指定线路的 A 记录（适配腾讯云免费版每线路 2 条上限，使用 ModifyRecord 原地零中断替换）
sync_dnspod_line() {
    local sub="$1"
    local line="$2"
    local ip_file="$3"

    if [ ! -s "$ip_file" ]; then
        echo "[DNSPod] ${sub}.${DOMAIN} [${line}]: 无可用活 IP，保留原记录。"
        return 0
    fi

    # 严格保持评分/延迟最优顺序，取前 MAX_IPS 个
    local desired_list desired_sorted desired_cnt
    desired_list=$(head -n "$MAX_IPS" "$ip_file")
    desired_sorted=$(printf '%s\n' "$desired_list" | sort -u)
    desired_cnt=$(printf '%s\n' "$desired_list" | grep -c '.' || true)

    local list_payload existing_json existing_sorted
    list_payload=$(jq -nc --arg d "$DOMAIN" --arg s "$sub" --arg l "$line" \
        '{Domain:$d, Subdomain:$s, RecordType:"A", RecordLine:$l, Limit:100}')
    existing_json=$(tc_api "DescribeRecordList" "$list_payload")
    existing_sorted=$(echo "$existing_json" | jq -r '.Response.RecordList[]?.Value // empty' 2>/dev/null | sort -u)

    if [ "$desired_sorted" = "$existing_sorted" ]; then
        echo "[DNSPod] ${sub}.${DOMAIN} [${line}]: ${desired_cnt} 条最优 A 记录已是最新，无需更新。"
        return 0
    fi

    echo "[DNSPod] ${sub}.${DOMAIN} [${line}]: 原子替换为最优前 ${desired_cnt} 条 A 记录..."

    # 读取现有 RecordId 列表
    local exist_ids=()
    while read -r rid; do
        [ -n "$rid" ] && exist_ids+=("$rid")
    done <<EOF_IDS
$(echo "$existing_json" | jq -r '.Response.RecordList[]?.RecordId // empty' 2>/dev/null)
EOF_IDS

    local idx=0
    while read -r ip; do
        [ -z "$ip" ] && continue
        if [ "$idx" -lt "${#exist_ids[@]}" ]; then
            local rid="${exist_ids[$idx]}"
            local mod_payload resp ok_id
            mod_payload=$(jq -nc --arg d "$DOMAIN" --argjson id "$rid" --arg s "$sub" --arg l "$line" --arg v "$ip" \
                '{Domain:$d, RecordId:$id, SubDomain:$s, RecordType:"A", RecordLine:$l, Value:$v, TTL:600}')
            resp=$(tc_api "ModifyRecord" "$mod_payload")
            ok_id=$(echo "$resp" | jq -r '.Response.RecordId // empty' 2>/dev/null || true)
            if [ -n "$ok_id" ]; then
                echo "  ~ ${sub}.${DOMAIN} [${line}] 原地更新 -> ${ip}"
            else
                echo "  ! ${sub}.${DOMAIN} [${line}] 更新失败 ${ip}: $(echo "$resp" | jq -c '.Response.Error // .')"
            fi
        else
            local add_payload resp rid
            add_payload=$(jq -nc --arg d "$DOMAIN" --arg s "$sub" --arg l "$line" --arg v "$ip" \
                '{Domain:$d, SubDomain:$s, RecordType:"A", RecordLine:$l, Value:$v, TTL:600}')
            resp=$(tc_api "CreateRecord" "$add_payload")
            rid=$(echo "$resp" | jq -r '.Response.RecordId // empty' 2>/dev/null || true)
            if [ -n "$rid" ]; then
                echo "  + ${sub}.${DOMAIN} [${line}] 新增 -> ${ip}"
            else
                echo "  ! ${sub}.${DOMAIN} [${line}] 新增失败 ${ip}: $(echo "$resp" | jq -c '.Response.Error // .')"
            fi
        fi
        idx=$((idx + 1))
    done <<EOF_IPS
$desired_list
EOF_IPS

    # 删除多余旧记录
    while [ "$idx" -lt "${#exist_ids[@]}" ]; do
        local rid="${exist_ids[$idx]}"
        local del_payload
        del_payload=$(jq -nc --arg d "$DOMAIN" --argjson id "$rid" '{Domain:$d, RecordId:$id}')
        tc_api "DeleteRecord" "$del_payload" >/dev/null
        echo "  - ${sub}.${DOMAIN} [${line}] 移除多余记录 ID=${rid}"
        idx=$((idx + 1))
    done
}

TMP_CT="$BASE/.dnspod-ct.tmp"
TMP_CU="$BASE/.dnspod-cu.tmp"
TMP_CM="$BASE/.dnspod-cm.tmp"
TMP_DEF="$BASE/.dnspod-def.tmp"

echo "[DNSPod] 开始为 ${DOMAIN} 筛选三网实时存活优选 IP（每线路上限 ${MAX_IPS} 个）..."
pick_isp_ips "ct" "$TMP_CT"
pick_isp_ips "cu" "$TMP_CU"
pick_isp_ips "cm" "$TMP_CM"
pick_isp_ips "def" "$TMP_DEF"

# 1. 独立三网子域名：dx / lt / yd
sync_dnspod_line "dx" "默认" "$TMP_CT"
sync_dnspod_line "lt" "默认" "$TMP_CU"
sync_dnspod_line "yd" "默认" "$TMP_CM"

# 2. 单域名智能三网分线路合一：cf.517678.xyz
sync_dnspod_line "cf" "默认" "$TMP_DEF"
sync_dnspod_line "cf" "电信" "$TMP_CT"
sync_dnspod_line "cf" "联通" "$TMP_CU"
sync_dnspod_line "cf" "移动" "$TMP_CM"

rm -f "$TMP_CT" "$TMP_CU" "$TMP_CM" "$TMP_DEF"
echo "[DNSPod] ${DOMAIN} 三网分线路优选同步完成。"
