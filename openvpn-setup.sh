#!/bin/bash
# ============================================================================
# openvpn-setup.sh — OpenVPN server with YOUR OWN CA (no third-party keys)
#
#   bash openvpn-setup.sh            install / re-run safely
#   bash openvpn-setup.sh --status   show state only
#   bash openvpn-setup.sh --reset    wipe CA/config and rebuild
#
# What it builds
#   UDP 1194  and  TCP 1194  (OpenVPN Connect on Android / iOS / PC)
#   Login     = the SSH accounts made by  menu -> 01  (PAM, no client certs)
#   Profiles  = /root/openvpn-profiles/{udp,tcp}.ovpn  + a private download URL
#
# AWS Security Group: allow UDP 1194 and TCP 1194 (inbound).
# ============================================================================
set -u
export DEBIAN_FRONTEND=noninteractive

R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; C=$'\033[0;36m'; B=$'\033[1m'; N=$'\033[0m'
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
bad()  { echo "  ${R}✘${N} $*"; }
info() { echo "  ${C}→${N} $*"; }
STEP=0; TOTAL=7
hdr()  { STEP=$((STEP+1)); echo; echo "${B}${Y}━━━ $* ━━━${N}  ${C}[${STEP}/${TOTAL}  $((STEP*100/TOTAL))%]${N}"; }
die()  { bad "$*"; exit 1; }

MODE=install
case "${1:-}" in --status) MODE=status ;; --reset) MODE=reset ;; -h|--help) sed -n 2,16p "$0"; exit 0 ;; esac

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "Run as root:  sudo bash $0"; exit 1; }

PKI=/etc/openvpn/pki
SRV=/etc/openvpn/server
OUT=/root/openvpn-profiles
PORT=1194
UDP_NET="10.8.0.0 255.255.255.0"; UDP_CIDR="10.8.0.0/24"
TCP_NET="10.9.0.0 255.255.255.0"; TCP_CIDR="10.9.0.0/24"
EASYRSA=/usr/share/easy-rsa/easyrsa

status() {
    for u in server-udp server-tcp; do
        if systemctl is-active --quiet "openvpn-server@$u"; then ok "openvpn-server@$u running"
        else bad "openvpn-server@$u not running"; fi
    done
    ss -lun 2>/dev/null | grep -q ":$PORT " && ok "UDP $PORT listening" || bad "UDP $PORT not listening"
    ss -ltn 2>/dev/null | grep -q ":$PORT " && ok "TCP $PORT listening" || bad "TCP $PORT not listening"
    [[ -s $OUT/udp.ovpn ]] && ok "profiles in $OUT" || warn "no profiles yet"
    [[ -s /root/openvpn-profile-url.txt ]] && info "download: $(cat /root/openvpn-profile-url.txt)"
}
if [[ $MODE == status ]]; then status; exit 0; fi

if [[ $MODE == reset ]]; then
    read -rp "This DELETES the OpenVPN CA and configs. Type yes: " yn
    [[ "$yn" == yes ]] || exit 1
    systemctl disable --now openvpn-server@server-udp openvpn-server@server-tcp 2>/dev/null
    rm -rf "$PKI" "$SRV/server-udp.conf" "$SRV/server-tcp.conf" "$OUT" /root/openvpn-profile-url.txt
fi

# ── 1. packages ────────────────────────────────────────────────────────────
hdr "Packages"
for pkg in openvpn easy-rsa iptables openssl; do
    if dpkg -s "$pkg" >/dev/null 2>&1; then ok "$pkg already installed"
    else
        info "installing $pkg ..."
        apt-get install -y "$pkg" >/dev/null 2>&1 && ok "$pkg installed" || die "cannot install $pkg (try: apt-get update)"
    fi
done
[[ -x $EASYRSA ]] || die "easy-rsa not found at $EASYRSA"
PAMLIB=$(find /usr/lib -name openvpn-plugin-auth-pam.so 2>/dev/null | head -1)
[[ -n "$PAMLIB" ]] || die "openvpn-plugin-auth-pam.so not found (reinstall: apt-get install --reinstall openvpn)"
ok "PAM plugin: $PAMLIB"

# ── 2. host name / IP for the profiles ─────────────────────────────────────
hdr "Server address"
HOST=""
[[ -s /etc/xray/domain ]] && HOST=$(head -1 /etc/xray/domain | tr -d '[:space:]')
[[ -n "$HOST" ]] || HOST=$(wget -qO- --timeout=8 ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]')
[[ -n "$HOST" ]] || die "cannot detect domain/IP"
ok "profiles will use: $HOST"

# ── 3. PKI (own CA) ────────────────────────────────────────────────────────
hdr "Certificates (your own CA)"
mkdir -p "$SRV" "$PKI.work"
export EASYRSA_PKI="$PKI" EASYRSA_BATCH=1 EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1 \
       EASYRSA_CA_EXPIRE=3650 EASYRSA_CERT_EXPIRE=1825 EASYRSA_REQ_CN="vpn-ca-$(hostname)"
if [[ -s $PKI/ca.crt && -s $PKI/issued/server.crt && -s $PKI/private/server.key ]]; then
    ok "CA + server cert already exist (kept)"
else
    rm -rf "$PKI"
    "$EASYRSA" init-pki >/dev/null 2>&1                      || die "easyrsa init-pki failed"
    "$EASYRSA" build-ca nopass >/dev/null 2>&1               || die "easyrsa build-ca failed"
    "$EASYRSA" build-server-full server nopass >/dev/null 2>&1 || die "easyrsa server cert failed"
    ok "CA and server certificate created"
fi
if [[ ! -s $PKI/tls-crypt.key ]]; then
    openvpn --genkey secret "$PKI/tls-crypt.key" 2>/dev/null || openvpn --genkey --secret "$PKI/tls-crypt.key" \
        || die "cannot create tls-crypt key"
fi
chmod 600 "$PKI"/private/server.key "$PKI"/tls-crypt.key
ok "tls-crypt key ready"

# ── 4. server configs ──────────────────────────────────────────────────────
hdr "Server config (UDP + TCP $PORT)"
mkconf() {   # mkconf <name> <proto> <net> <cidr-unused>
    local name=$1 proto=$2 net=$3 f="$SRV/$1.conf"
    [[ -f $f && ! $(grep -c '^# managed by openvpn-setup' "$f") -gt 0 ]] && cp -a "$f" "$f.bak.$(date +%s)"
    cat > "$f" <<EOF
# managed by openvpn-setup.sh
port $PORT
proto $proto
dev tun
ca $PKI/ca.crt
cert $PKI/issued/server.crt
key $PKI/private/server.key
dh none
ecdh-curve prime256v1
tls-crypt $PKI/tls-crypt.key
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
auth SHA256
topology subnet
server $net
keepalive 10 60
persist-key
persist-tun
user nobody
group nogroup
# login = Linux/SSH accounts (menu -> 01); no per-client certificates
verify-client-cert none
username-as-common-name
plugin $PAMLIB login
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
status /run/openvpn-server/status-$name.log
verb 3
EOF
    [[ $proto == udp ]] && echo "explicit-exit-notify 1" >> "$f"
}
mkconf server-udp udp "$UDP_NET"
mkconf server-tcp tcp "$TCP_NET"
ok "server-udp.conf / server-tcp.conf written"

# ── 5. forwarding + NAT ────────────────────────────────────────────────────
hdr "IP forwarding + NAT"
echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-openvpn.conf
sysctl -p /etc/sysctl.d/99-openvpn.conf >/dev/null 2>&1
cat > /usr/local/sbin/ovpn-nat <<EOF
#!/bin/bash
IF=\$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i=="dev"){print \$(i+1); exit}}')
[ -n "\$IF" ] || exit 1
for net in $UDP_CIDR $TCP_CIDR; do
    iptables -t nat -C POSTROUTING -s \$net -o \$IF -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s \$net -o \$IF -j MASQUERADE
done
EOF
chmod +x /usr/local/sbin/ovpn-nat
cat > /etc/systemd/system/ovpn-nat.service <<'EOF'
[Unit]
Description=NAT for OpenVPN clients
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/ovpn-nat

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now ovpn-nat.service >/dev/null 2>&1 && ok "NAT rule active" || warn "NAT service failed (check: systemctl status ovpn-nat)"

# ── 6. start ───────────────────────────────────────────────────────────────
hdr "Start services"
if ss -lun 2>/dev/null | grep -q ":$PORT " && ! systemctl is-active --quiet openvpn-server@server-udp; then
    warn "UDP $PORT already used by another program"; ss -lunp | grep ":$PORT "
fi
if ss -ltn 2>/dev/null | grep -q ":$PORT " && ! systemctl is-active --quiet openvpn-server@server-tcp; then
    warn "TCP $PORT already used by another program"; ss -ltnp | grep ":$PORT "
fi
systemctl stop openvpn 2>/dev/null; systemctl disable openvpn 2>/dev/null
systemctl disable --now openvpn-server@server 2>/dev/null
for u in server-udp server-tcp; do
    systemctl enable "openvpn-server@$u" >/dev/null 2>&1
    systemctl restart "openvpn-server@$u"
done
sleep 2
for u in server-udp server-tcp; do
    if systemctl is-active --quiet "openvpn-server@$u"; then ok "$u running"
    else bad "$u failed"; journalctl -u "openvpn-server@$u" -n 8 --no-pager 2>/dev/null | sed 's/^/      /'; fi
done

# ── 7. client profiles ─────────────────────────────────────────────────────
hdr "Client profiles"
mkdir -p "$OUT"
mkprofile() {   # mkprofile <proto>
    local p=$1
    cat > "$OUT/$p.ovpn" <<EOF
client
dev tun
proto $p
remote $HOST $PORT
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
auth-user-pass
auth SHA256
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
verb 3
<ca>
$(cat "$PKI/ca.crt")
</ca>
<tls-crypt>
$(cat "$PKI/tls-crypt.key")
</tls-crypt>
EOF
}
mkprofile udp; mkprofile tcp
chmod 600 "$OUT"/*.ovpn
ok "created $OUT/udp.ovpn and tcp.ovpn"
# private download folder on the :81 site (random name, no passwords inside)
if [[ -d /var/www/html ]]; then
    TOKEN=$(cat /root/.ovpn-token 2>/dev/null || openssl rand -hex 8)
    echo "$TOKEN" > /root/.ovpn-token
    mkdir -p "/var/www/html/ovpn-$TOKEN"
    cp "$OUT"/udp.ovpn "$OUT"/tcp.ovpn "/var/www/html/ovpn-$TOKEN/"
    chmod 644 "/var/www/html/ovpn-$TOKEN"/*.ovpn
    echo "https://${HOST}:81/ovpn-$TOKEN/udp.ovpn" > /root/openvpn-profile-url.txt
    ok "download (keep private): $(cat /root/openvpn-profile-url.txt)"
fi

echo
echo "${B}Summary${N}"
status
echo
echo "AWS Security Group: allow  UDP 1194  and  TCP 1194  (inbound, 0.0.0.0/0)"
echo "Client: install 'OpenVPN Connect', import udp.ovpn (or tcp.ovpn)"
echo "Login : username + password of an account made with  menu -> 01"
