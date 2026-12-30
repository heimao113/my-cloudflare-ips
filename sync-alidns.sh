#!/bin/bash
# 阿里云云解析 DNS 三网分线路多 IP 负载均衡自动替换脚本（纯 Bash + OpenSSL HMAC-SHA1）
# 支持单线路最多 10 条 A 记录（默认每线路 8 条），先补新再删旧零中断替换：
#   1. dx.517678.xyz (default) -> 电信延迟/丢包最优前 8 个活 IP
#   2. lt.517678.xyz (default) -> 联通延迟/丢包最优前 8 个活 IP
#   3. yd.517678.xyz (default) -> 移动延迟/丢包最优前 8 个活 IP
#   4. cf.517678.xyz (default/telecom/unicom/mobile) -> 单域名三网智能分流 + 8 IP 负载均衡
set -eu
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

BASE="/usr/share/cf3net"
LOCK_FILE="$BASE/sync-alidns.lock"
exec 5>"$LOCK_FILE"
flock -n 5 || exit 0

[ -f "$BASE/config.env" ] && source "$BASE/config.env"

AK="${ALIDNS_ACCESS_KEY_ID:-}"
SK="${ALIDNS_ACCESS_KEY_SECRET:-}"
DOMAIN="${ALIDNS_DOMAIN:-517678.xyz}"
MAX_IPS="${ALIDNS_MAX_IPS:-8}"

BEST_CSV="$BASE/ip-3net-best.csv"
ALL3_CSV="$BASE/ip-3net-all.csv"

if [ -z "$AK" ] || [ -z "$SK" ] || [ -z "$DOMAIN" ]; then
    echo "[AliDNS] 未配置 ALIDNS_ACCESS_KEY_ID / ALIDNS_ACCESS_KEY_SECRET / ALIDNS_DOMAIN，跳过。"
    exit 0
fi

url_enc() {
    jq -rn --arg s "$1" '$s|@uri'
}

# 调用阿里云 DNS RPC API（参数以 "Key=Value" 形式传入）
ali_api() {
    local ts nonce qs s2s sig
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    nonce="$(date +%s)${RANDOM}$$"

    local params_sorted
    params_sorted=$({
        printf 'AccessKeyId=%s\n' "$AK"
        printf 'Format=JSON\n'
        printf 'SignatureMethod=HMAC-SHA1\n'
        printf 'SignatureNonce=%s\n' "$nonce"
        printf 'SignatureVersion=1.0\n'
        printf 'Timestamp=%s\n' "$ts"
        printf 'Version=2015-01-09\n'
        for kv in "$@"; do
            printf '%s\n' "$kv"
        done
    } | LC_ALL=C sort)

    qs=""
    while IFS='=' read -r k v; do
        [ -z "$k" ] && continue
        local ek ev
        ek=$(url_enc "$k")
        ev=$(url_enc "$v")
        if [ -z "$qs" ]; then
            qs="${ek}=${ev}"
        else
            qs="${qs}&${ek}=${ev}"
        fi
    done <<EOF_PARAMS
$params_sorted
EOF_PARAMS

    s2s="GET&%2F&$(url_enc "$qs")"
    sig=$(printf '%s' "$s2s" | openssl dgst -sha1 -hmac "${SK}&" -binary | openssl base64 -A)
    curl -s --max-time 15 "https://alidns.aliyuncs.com/?${qs}&Signature=$(url_enc "$sig")" 2>/dev/null || true
}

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

pick_isp_ips() {
    local isp="$1"
    local out_file="$2"
    local raw_file="$BASE/.alidns-raw-${isp}.tmp"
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
    }' | sort | cut -d'|' -f2 | head -n 25 > "$raw_file"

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

# 同步指定子域名 + 指定线路（default / telecom / unicom / mobile）的 A 记录（先补新再删旧）
sync_alidns_line() {
    local rr="$1"
    local line="$2"
    local ip_file="$3"

    if [ ! -s "$ip_file" ]; then
        echo "[AliDNS] ${rr}.${DOMAIN} [${line}]: 无可用活 IP，保留原记录。"
        return 0
    fi

    local desired_list desired_sorted desired_cnt
    desired_list=$(head -n "$MAX_IPS" "$ip_file")
    desired_sorted=$(printf '%s\n' "$desired_list" | sort -u)
    desired_cnt=$(printf '%s\n' "$desired_list" | grep -c '.' || true)

    local existing_json existing_sorted
    existing_json=$(ali_api \
        "Action=DescribeDomainRecords" \
        "DomainName=${DOMAIN}" \
        "RRKeyWord=${rr}" \
        "Type=A" \
        "Line=${line}" \
        "PageSize=100")

    existing_sorted=$(echo "$existing_json" | jq -r --arg rr "$rr" --arg line "$line" \
        '.DomainRecords.Record[]? | select(.RR == $rr and .Line == $line) | .Value' 2>/dev/null | sort -u)

    if [ "$desired_sorted" = "$existing_sorted" ]; then
        echo "[AliDNS] ${rr}.${DOMAIN} [${line}]: ${desired_cnt} 条 A 记录已是最新，无需更新。"
        return 0
    fi

    echo "[AliDNS] ${rr}.${DOMAIN} [${line}]: 同步 ${desired_cnt} 条负载均衡 A 记录（先补新再删旧）..."

    # 1. 先补新 IP（若总计可能超 10 条则先删旧再补新）
    local exist_cnt
    exist_cnt=$(echo "$existing_sorted" | grep -c '.' || true)
    if [ $((exist_cnt + desired_cnt)) -gt 10 ]; then
        echo "$existing_json" | jq -r --arg rr "$rr" --arg line "$line" \
            '.DomainRecords.Record[]? | select(.RR == $rr and .Line == $line) | "\(.RecordId)|\(.Value)"' 2>/dev/null | while IFS='|' read -r rid rip; do
            [ -z "$rid" ] && continue
            if ! printf '%s\n' "$desired_sorted" | grep -qx "$rip"; then
                ali_api "Action=DeleteDomainRecord" "RecordId=${rid}" >/dev/null
                echo "  - ${rr}.${DOMAIN} [${line}] 移除旧 IP: ${rip}"
            fi
        done
    fi

    while read -r ip; do
        [ -z "$ip" ] && continue
        if ! printf '%s\n' "$existing_sorted" | grep -qx "$ip"; then
            local resp rid
            resp=$(ali_api \
                "Action=AddDomainRecord" \
                "DomainName=${DOMAIN}" \
                "RR=${rr}" \
                "Type=A" \
                "Value=${ip}" \
                "Line=${line}" \
                "TTL=600")
            rid=$(echo "$resp" | jq -r '.RecordId // empty' 2>/dev/null || true)
            if [ -n "$rid" ]; then
                echo "  + ${rr}.${DOMAIN} [${line}] -> ${ip}"
            else
                echo "  ! ${rr}.${DOMAIN} [${line}] 添加失败 ${ip}: $(echo "$resp" | jq -c '{Code,Message}')"
            fi
        fi
    done <<EOF_IPS
$desired_list
EOF_IPS

    # 2. 若前面未删旧，这里补删旧 IP
    if [ $((exist_cnt + desired_cnt)) -le 10 ]; then
        echo "$existing_json" | jq -r --arg rr "$rr" --arg line "$line" \
            '.DomainRecords.Record[]? | select(.RR == $rr and .Line == $line) | "\(.RecordId)|\(.Value)"' 2>/dev/null | while IFS='|' read -r rid rip; do
            [ -z "$rid" ] && continue
            if ! printf '%s\n' "$desired_sorted" | grep -qx "$rip"; then
                ali_api "Action=DeleteDomainRecord" "RecordId=${rid}" >/dev/null
                echo "  - ${rr}.${DOMAIN} [${line}] 移除旧 IP: ${rip}"
            fi
        done
    fi
}

TMP_CT="$BASE/.alidns-ct.tmp"
TMP_CU="$BASE/.alidns-cu.tmp"
TMP_CM="$BASE/.alidns-cm.tmp"
TMP_DEF="$BASE/.alidns-def.tmp"

echo "[AliDNS] 开始为 ${DOMAIN} 筛选三网实时存活优选 IP（每线路 ${MAX_IPS} 条负载均衡）..."
pick_isp_ips "ct" "$TMP_CT"
pick_isp_ips "cu" "$TMP_CU"
pick_isp_ips "cm" "$TMP_CM"
pick_isp_ips "def" "$TMP_DEF"

# 1. 独立三网子域名：dx / lt / yd
sync_alidns_line "dx" "default" "$TMP_CT"
sync_alidns_line "lt" "default" "$TMP_CU"
sync_alidns_line "yd" "default" "$TMP_CM"

# 2. 单域名智能三网分流 + 8 IP 负载均衡：cf.517678.xyz
sync_alidns_line "cf" "default" "$TMP_DEF"
sync_alidns_line "cf" "telecom" "$TMP_CT"
sync_alidns_line "cf" "unicom"  "$TMP_CU"
sync_alidns_line "cf" "mobile"  "$TMP_CM"

rm -f "$TMP_CT" "$TMP_CU" "$TMP_CM" "$TMP_DEF"
echo "[AliDNS] ${DOMAIN} 三网分线路多 IP 负载均衡同步完成。"
