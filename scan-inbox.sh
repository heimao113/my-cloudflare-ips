#!/bin/bash
# 一键消费 /usr/share/cf3net/inbox/ 中手动放入的 FOFA/Hunter/TG 导出文件 (csv/txt)
# 自动提取 IP:443 -> 按 /24 去重 -> cfdata 电信直连测速 -> Globalping 三网复筛 -> 推 GitHub + 发 TG 通知 -> 归档
set -eu

BASE="/usr/share/cf3net"
INBOX="$BASE/inbox"
DONE="$INBOX/done"
mkdir -p "$DONE"

shopt -s nullglob
FILES=("$INBOX"/*.csv "$INBOX"/*.txt)
if [ ${#FILES[@]} -eq 0 ]; then
    echo "[Inbox] $INBOX 中暂无待处理文件。"
    exit 0
fi

TMP_RAW="$BASE/.inbox-raw.tmp"
: > "$TMP_RAW"
for f in "${FILES[@]}"; do
    echo "[Inbox] 读取文件: $(basename "$f")"
    grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]{2,5})?' "$f" >> "$TMP_RAW" || true
done

# 补全默认端口 443 并去重
CAND_FILE="$BASE/candidates-inbox.txt"
awk '
{
    if ($0 !~ /:/) $0 = $0 ":443"
    if (!seen[$0]++) print $0
}
' "$TMP_RAW" > "$CAND_FILE"
rm -f "$TMP_RAW"

CNT=$(wc -l < "$CAND_FILE" | tr -d ' ')
echo "[Inbox] 共提取 $CNT 个唯一 IP:端口，开始直连电信 cfdata 测速 + 三网复筛..."

[ -f "$BASE/config.env" ] && source "$BASE/config.env"
CFDATA_THREADS="${CFDATA_THREADS:-50}"
CFDATA_SPEED_MIN="${CFDATA_SPEED_MIN:-5}"
CFDATA_SPEED_LIMIT="${CFDATA_SPEED_LIMIT:-15}"
OUT_PREFIX="$BASE/cfdata-inbox"
rm -f "${OUT_PREFIX}.csv" "${OUT_PREFIX}.txt"
chown -R cfscan:cfscan "$BASE"

cfdirect "cd /usr/share/cf3net && /usr/share/cfdataweb/cfdata -cli -config='/usr/share/cf3net/cfdata-3net.json' -mode=nsb -scanmode=tcping \
    -nsbfile='$CAND_FILE' -nsbfallbackport=443 -nsbtls=true \
    -nsbthreads=$CFDATA_THREADS -nsbspeedtest=1 \
    -nsbspeedmin=$CFDATA_SPEED_MIN -nsbspeedlimit=$CFDATA_SPEED_LIMIT \
    -dns=223.5.5.5,8.8.8.8 -skipgeo -nocolor -progress=false \
    -outformat=csv -outfields=compact -out='$OUT_PREFIX'" || true

if [ -s "${OUT_PREFIX}.csv" ]; then
    "$BASE/scan-3net.sh" --from-csv "${OUT_PREFIX}.csv"
else
    echo "[Inbox] 本批文件中未测出达到 >=${CFDATA_SPEED_MIN}MB/s 的可用反代 IP。"
fi

# 归档已处理文件
STAMP=$(date '+%Y%m%d-%H%M%S')
for f in "${FILES[@]}"; do
    mv "$f" "$DONE/${STAMP}-$(basename "$f")"
done
echo "[Inbox] 已全部归档至 $DONE/"
