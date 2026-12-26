#!/bin/sh
# 在 OpenWrt / iStoreOS (OpenBox + FakeIP 环境) 部署物理级直连绕过通道
# 原理：给专用用户 cfscan (uid 6500) 的出站流量打 fwmark 0x02000024，直出 pppoe-wan
set -e

mkdir -p /usr/local/bin

cat > /etc/init.d/cfscan-bypass <<'EOF'
#!/bin/sh /etc/rc.common
START=98
start() {
    grep -q '^cfscan:' /etc/group || echo 'cfscan:x:6500:' >> /etc/group
    grep -q '^cfscan:' /etc/passwd || echo 'cfscan:x:6500:6500:CF Direct Scanner:/tmp:/bin/sh' >> /etc/passwd
    nft -f - <<'NFTEOF'
table inet cfscan_bypass
delete table inet cfscan_bypass
table inet cfscan_bypass {
    chain output_mark {
        type route hook output priority mangle - 20; policy accept;
        meta skuid 6500 meta mark set 0x02000024 ct mark set 0x02000024
    }
}
NFTEOF
}
stop() {
    nft delete table inet cfscan_bypass 2>/dev/null || true
}
EOF

chmod +x /etc/init.d/cfscan-bypass
/etc/init.d/cfscan-bypass enable
/etc/init.d/cfscan-bypass start

cat > /usr/local/bin/cfdirect <<'EOF'
#!/bin/sh
exec su -s /bin/sh cfscan -c "$*"
EOF
chmod +x /usr/local/bin/cfdirect

echo "cfscan-bypass 与 cfdirect 已部署完成。"
