#!/bin/bash
# ============================================================================
# repair-all.sh — one-shot repair for the VPN stack on Ubuntu EC2
# stanlley-locke/vpn_script (patched)
#
#   bash repair-all.sh              repair everything, then self-test
#   bash repair-all.sh --check      diagnose only, change nothing
#   bash repair-all.sh --apt        also repair dpkg/apt and run apt-get update (slow, off by default)
#   bash repair-all.sh --domain vpn.example.com
#
# Safe to run any number of times. Chain it repairs and tests:
#   client -> HAProxy :80/:443 -> Nginx :1010 -> ws :10015 -> Dropbear :143
# ============================================================================
set -u
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

REPO="${VPN_REPO:-https://raw.githubusercontent.com/stanlley-locke/vpn_script/main/}"
CHECK_ONLY=0
APT_FIX=0
OVPN=0
DOMAIN_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) CHECK_ONLY=1 ;;
        --apt) APT_FIX=1 ;;
        --openvpn) OVPN=1 ;;
        --domain) DOMAIN_ARG="${2:-}"; shift ;;
        -h|--help) sed -n 2,12p "$0"; exit 0 ;;
    esac
    shift
done

R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; C=$'\033[0;36m'; B=$'\033[1m'; N=$'\033[0m'
PASS=0; WARN=0; FAIL=0
ok()   { echo "  ${G}✔${N} $*"; PASS=$((PASS+1)); }
warn() { echo "  ${Y}!${N} $*"; WARN=$((WARN+1)); }
bad()  { echo "  ${R}✘${N} $*"; FAIL=$((FAIL+1)); }
info() { echo "  ${C}→${N} $*"; }
STEP=0; TOTAL=12
bar() { local p=$1 w=20 i s="" f=$(( $1 * 20 / 100 )); for ((i=0;i<w;i++)); do if ((i<f)); then s+="█"; else s+="░"; fi; done; printf '[%s] %3d%%' "$s" "$p"; }
hdr() { STEP=$((STEP+1)); echo; echo "${B}${Y}━━━ $* ━━━${N}"; echo "  ${C}$(bar $((STEP*100/TOTAL)))  step ${STEP}/${TOTAL}${N}"; }
# spin "message" command...  -> shows a spinner + elapsed seconds while the command runs; output in $SPIN_LOG
spin() {
    local msg="$1"; shift
    SPIN_LOG=$(mktemp)
    "$@" >"$SPIN_LOG" 2>&1 &
    local pid=$! t0=$SECONDS i=0 sp='|/-\'
    while kill -0 "$pid" 2>/dev/null; do
        printf '\r  %s %s  (%ss) ' "${sp:$((i++ % 4)):1}" "$msg" "$((SECONDS-t0))"
        sleep 0.3
    done
    wait "$pid"; local rc=$?
    printf '\r\033[K'
    return $rc
}

# fix "description" command...  → runs the command unless --check
fix() {
    local d="$1"; shift
    if [[ $CHECK_ONLY -eq 1 ]]; then warn "needs fix: $d"; return 1; fi
    info "fixing: $d"
    "$@"
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then echo "Run as root:  sudo bash $0"; exit 1; fi

echo "${B}VPN stack repair  $( [[ $CHECK_ONLY -eq 1 ]] && echo '(check only)' )${N}"

# ── 0. Domain + public IP ───────────────────────────────────────────────────
hdr "0. Domain / IP"
[[ -f /root/vpn_script.env ]] && { set -a; . /root/vpn_script.env; set +a; }
DOMAIN="${DOMAIN_ARG:-$(cat /etc/xray/domain 2>/dev/null || cat /root/domain 2>/dev/null || echo "${VPN_DOMAIN:-}")}"
DOMAIN="$(echo "$DOMAIN" | tr -d '[:space:]')"
if [[ -z "$DOMAIN" ]]; then
    bad "No domain found. Re-run with:  bash $0 --domain your.domain.com"
    exit 1
fi
ok "Domain: $DOMAIN"
if [[ $CHECK_ONLY -eq 0 ]]; then
    mkdir -p /etc/xray /etc/haproxy /etc/nginx/conf.d /etc/vpn_script /var/www/html
    echo "$DOMAIN" > /etc/xray/domain; echo "$DOMAIN" > /root/domain
fi

get_ip() {
    local t ip
    t=$(curl -s -m 3 -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" http://169.254.169.254/latest/api/token 2>/dev/null)
    [[ -n "$t" ]] && ip=$(curl -s -m 3 -H "X-aws-ec2-metadata-token: $t" http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null)
    [[ -n "${ip:-}" ]] || ip=$(curl -s -m 8 ipv4.icanhazip.com 2>/dev/null)
    [[ "${ip:-}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && echo "$ip"
}
MYIP="$(get_ip)"
RESOLVED="$(dig +short A "$DOMAIN" 2>/dev/null | tail -1)"
if [[ -z "$MYIP" ]]; then warn "Could not detect public IP"
else ok "Public IP: $MYIP"; fi
if [[ -z "$RESOLVED" ]]; then bad "DNS: $DOMAIN has no A record"
elif [[ "$RESOLVED" == "$MYIP" ]]; then ok "DNS: $DOMAIN -> $RESOLVED"
else warn "DNS: $DOMAIN -> $RESOLVED but this server is $MYIP (OK only if behind Cloudflare proxy)"; fi

# ── 1. APT + packages ───────────────────────────────────────────────────────
hdr "1. Packages"
if [[ $CHECK_ONLY -eq 0 ]]; then
    rm -f /etc/apt/sources.list.d/*vbernat* /etc/apt/sources.list.d/haproxy.list 2>/dev/null
    sed -i '/vbernat\/haproxy/d' /etc/apt/sources.list 2>/dev/null
    if [[ $APT_FIX -eq 1 ]]; then
        spin "Repairing dpkg (1-3 min)" dpkg --configure -a
        spin "Fixing broken packages" apt-get -f install -y
        spin "Updating package lists" apt-get update -y || warn "apt-get update reported errors"
    else
        info "skipping apt update/repair (use --apt to enable)"
    fi
fi
PKGS=(openssh-server nginx haproxy dropbear netcat-openbsd curl wget dnsutils openssl python3 cron jq socat lsof iptables chrony ca-certificates)
NP=${#PKGS[@]}; ip=0
for pkg in "${PKGS[@]}"; do
    ip=$((ip+1))
    dpkg -s "$pkg" >/dev/null 2>&1 && continue
    if [[ $CHECK_ONLY -eq 1 ]]; then warn "package missing: $pkg"
    elif spin "$(bar $((ip*100/NP))) installing $pkg ($ip/$NP)" apt-get install -y "$pkg"; then ok "installed $pkg"
    else warn "could not install $pkg (try:  bash repair-all.sh --apt)"; fi
done
ok "Package check done"

# swap (small EC2 instances run out of RAM during nginx/xray/acme)
if ! swapon --show 2>/dev/null | grep -q .; then
    MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
    if [[ "$MEM_MB" -lt 2048 ]]; then
        if fix "create 1GB swap (RAM ${MEM_MB}MB)" bash -c \
            'rm -f /swapfile; dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile && (grep -q "^/swapfile" /etc/fstab || echo "/swapfile swap swap defaults 0 0" >> /etc/fstab)'; then
            ok "swap enabled"; fi
    fi
else ok "swap present"; fi

# ── 2. Certificate ──────────────────────────────────────────────────────────
hdr "2. TLS certificate"
CRT=/etc/xray/xray.crt; KEY=/etc/xray/xray.key
cert_state() {
    # echo: missing | wrongdomain | expiring | ok
    [[ -s $CRT && -s $KEY ]] || { echo missing; return; }
    openssl x509 -in $CRT -noout -checkend $((7*86400)) >/dev/null 2>&1 || { echo expiring; return; }
    openssl x509 -in $CRT -noout -ext subjectAltName 2>/dev/null | grep -qi "DNS:${DOMAIN}\b" \
        || openssl x509 -in $CRT -noout -subject 2>/dev/null | grep -qi "CN *= *${DOMAIN}" \
        || { echo wrongdomain; return; }
    echo ok
}
selfsigned() {
    openssl req -x509 -nodes -newkey rsa:2048 -days 365 -keyout $KEY -out $CRT \
        -subj "/CN=${DOMAIN}" -addext "subjectAltName=DNS:${DOMAIN}" >/dev/null 2>&1
}
issue_cert() {
    local ACME=/root/.acme.sh/acme.sh out
    if [[ ! -x $ACME ]]; then
        mkdir -p /root/.acme.sh
        wget -qO $ACME https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh && chmod +x $ACME
    fi
    [[ -x $ACME ]] || return 1
    $ACME --set-default-ca --server letsencrypt >/dev/null 2>&1
    systemctl stop haproxy nginx apache2 2>/dev/null     # free port 80
    spin "Requesting certificate from Let's Encrypt" $ACME --issue -d "$DOMAIN" --standalone -k ec-256; local rc=$?
    out=$(cat "$SPIN_LOG")
    # rc 2 = "domain is not due for renewal yet" -> fine, reuse the stored cert
    if [[ $rc -ne 0 && $rc -ne 2 ]]; then
        if grep -qi 'rateLimited' <<<"$out"; then
            local when; when=$(grep -oE 'retry after [0-9T:. -]+UTC' <<<"$out" | head -1)
            warn "Let's Encrypt rate limit for $DOMAIN (${when:-wait ~7 days}). Use a NEW subdomain to issue now."
        else
            warn "acme.sh failed: $(tail -3 <<<"$out" | tr '\n' ' ')"
            info "Check: A record -> $MYIP, Security Group allows TCP 80 from 0.0.0.0/0"
        fi
        return 1
    fi
    $ACME --installcert -d "$DOMAIN" --fullchainpath $CRT --keypath $KEY --ecc >/dev/null 2>&1
}
CS="$(cert_state)"
case "$CS" in
    ok) ok "Certificate valid for $DOMAIN ($(openssl x509 -in $CRT -noout -enddate | cut -d= -f2))" ;;
    *)  warn "Certificate state: $CS"
        if [[ $CHECK_ONLY -eq 0 ]]; then
            if issue_cert && [[ "$(cert_state)" == ok ]]; then ok "New Let's Encrypt certificate installed"
            elif [[ "$CS" == expiring || "$CS" == wrongdomain ]] && [[ -s $CRT ]]; then
                warn "Keeping existing certificate (clients with TLS verify may complain)"
            else
                selfsigned && warn "Installed SELF-SIGNED certificate so HAProxy can start. Port 80 tunnel works; for :443 enable 'allow insecure' in the client or fix the Let's Encrypt issue."
            fi
        fi ;;
esac
if [[ $CHECK_ONLY -eq 0 && -s $CRT && -s $KEY ]]; then
    chown root:www-data $KEY 2>/dev/null; chmod 640 $KEY
    cat $CRT $KEY > /etc/haproxy/hap.pem; chmod 600 /etc/haproxy/hap.pem
fi
[[ -s /etc/haproxy/hap.pem ]] && ok "HAProxy bundle /etc/haproxy/hap.pem" || bad "Missing /etc/haproxy/hap.pem"

# ── 3. Config files (HAProxy / Nginx) ───────────────────────────────────────
hdr "3. HAProxy + Nginx config"
getcfg() {   # getcfg <repo path> <dest>
    [[ -s "$2" ]] && return 0
    fix "download $2" wget -qO "$2" "${REPO}$1" && [[ -s "$2" ]]
}
getcfg ubuntu/haproxy.cfg      /etc/haproxy/haproxy.cfg
getcfg ubuntu/xray.conf        /etc/nginx/conf.d/xray.conf
getcfg ubuntu/decoy.conf       /etc/nginx/conf.d/decoy.conf
getcfg ubuntu/subscription.conf /etc/nginx/conf.d/subscription.conf
if [[ ! -s /etc/nginx/nginx.conf ]] || ! grep -q 'conf.d/xray.conf' /etc/nginx/nginx.conf; then
    fix "restore /etc/nginx/nginx.conf" bash -c "wget -qO /tmp/nginx.conf.new '${REPO}ubuntu/nginx.conf' && [[ -s /tmp/nginx.conf.new ]] && cp /tmp/nginx.conf.new /etc/nginx/nginx.conf"
fi
[[ -f /etc/nginx/conf.d/cloudflare-ips.conf ]] || { [[ $CHECK_ONLY -eq 0 ]] && echo 'set_real_ip_from 127.0.0.1;' > /etc/nginx/conf.d/cloudflare-ips.conf; }
# Domain currently written into the configs (placeholder 'xxx' or an old domain)
OLD=$(grep -m1 -oE 'server_name +[^; ]+' /etc/nginx/conf.d/xray.conf 2>/dev/null | awk '{print $2}')
for f in /etc/haproxy/haproxy.cfg /etc/nginx/conf.d/xray.conf /etc/nginx/conf.d/decoy.conf; do
    [[ -f "$f" ]] || continue
    if grep -q 'xxx' "$f"; then
        fix "replace placeholder 'xxx' in $f" sed -i "s/xxx/${DOMAIN}/g" "$f" && ok "$f domain set"
    elif [[ -n "$OLD" && "$OLD" != "_" && "$OLD" != "$DOMAIN" ]] && grep -q "$OLD" "$f"; then
        fix "switch $f from $OLD to $DOMAIN" sed -i "s/${OLD//./\\.}/${DOMAIN}/g" "$f" && ok "$f now uses $DOMAIN"
    fi
done
# HAProxy's own HTTP parser answers "400 Bad request" to WebSocket upgrades that a TCP
# frontend hands to an HTTP-mode backend. Nginx already does all HTTP work, so make the
# backend a plain TCP pipe (keeps send-proxy to nginx :1010).
if sed -n '/^backend backend_ws/,/^backend backend_grpc/p' /etc/haproxy/haproxy.cfg 2>/dev/null | grep -qE 'mode http|option forwardfor'; then
    if [[ $CHECK_ONLY -eq 1 ]]; then warn "needs fix: backend_ws is in HTTP mode (causes 400 on WebSocket)"
    else
        cp /etc/haproxy/haproxy.cfg "/etc/haproxy/haproxy.cfg.bak.$(date +%s)"
        sed -i '/^backend backend_ws/,/^backend backend_grpc/{s/mode http/mode tcp/;/option forwardfor/d}' /etc/haproxy/haproxy.cfg
        ok "backend_ws switched to TCP mode (fixes 400 on :80/:443 WebSocket)"
    fi
fi
mkdir -p /run/haproxy /var/lib/haproxy
if ! command -v haproxy >/dev/null; then bad "haproxy not installed"
elif haproxy -c -f /etc/haproxy/haproxy.cfg >/tmp/hap-check.log 2>&1; then ok "haproxy config valid"
else bad "haproxy config invalid:"; sed 's/^/      /' /tmp/hap-check.log | head -8; fi
if ! command -v nginx >/dev/null; then bad "nginx not installed"
elif nginx -t >/tmp/nginx-check.log 2>&1; then ok "nginx config valid"
else bad "nginx config invalid:"; sed 's/^/      /' /tmp/nginx-check.log | head -8; fi

# ── 4. SSH daemons ──────────────────────────────────────────────────────────
hdr "4. OpenSSH (22) + Dropbear (143, 109)"
touch /etc/kyt.txt 2>/dev/null
DB=/etc/default/dropbear
if [[ ! -s $DB ]] || ! grep -q '^DROPBEAR_PORT=143' $DB || ! grep -q '^NO_START=0' $DB; then
    fix "write $DB" bash -c "wget -qO $DB '${REPO}ubuntu/dropbear.conf' && [[ -s $DB ]] || printf 'NO_START=0\nDROPBEAR_PORT=143\nDROPBEAR_EXTRA_ARGS=\"-p 109\"\nDROPBEAR_BANNER=\"/etc/kyt.txt\"\nDROPBEAR_RECEIVE_WINDOW=65536\n' > $DB"
fi
# sshd: drop duplicate Banner lines, then validate before restart
if [[ $CHECK_ONLY -eq 0 ]]; then
    n=$(grep -c '^Banner /etc/kyt.txt' /etc/ssh/sshd_config 2>/dev/null || echo 0)
    if [[ "$n" -gt 1 ]]; then
        awk '!(/^Banner \/etc\/kyt.txt/ && seen++)' /etc/ssh/sshd_config > /tmp/sshd_config.new && cp /tmp/sshd_config.new /etc/ssh/sshd_config
        info "removed duplicate Banner lines"
    fi
fi
if ! command -v sshd >/dev/null; then bad "sshd not installed"
elif sshd -t 2>/tmp/sshd-check.log; then ok "sshd config valid"
else bad "sshd config invalid: $(head -2 /tmp/sshd-check.log)"; fi
if grep -rqiE '^\s*PasswordAuthentication\s+no' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null; then
    info "OpenSSH :22 is key-only (good for admin). Tunnel users log in via Dropbear :143/:109."
fi

# ── 5. ws (WebSocket -> SSH bridge) ─────────────────────────────────────────
hdr "5. ws bridge (10015 -> Dropbear 143)"
[[ -x /usr/bin/ws ]] || fix "download /usr/bin/ws" bash -c "wget -qO /usr/bin/ws '${REPO}ubuntu/ws' && chmod +x /usr/bin/ws"
[[ -s /usr/bin/tun.conf ]] || fix "download /usr/bin/tun.conf" wget -qO /usr/bin/tun.conf "${REPO}ubuntu/tun.conf"
[[ -f /etc/systemd/system/ws.service ]] || fix "install ws.service" wget -qO /etc/systemd/system/ws.service "${REPO}ubuntu/ws.service"
[[ -x /usr/bin/ws && -s /usr/bin/tun.conf ]] && ok "ws binary + tun.conf present" || bad "ws binary or tun.conf missing"
grep -q 'listen_port: 10015' /usr/bin/tun.conf 2>/dev/null && grep -q 'target_port: 143' /usr/bin/tun.conf 2>/dev/null \
    && ok "tun.conf maps 10015 -> 143" || warn "tun.conf does not map 10015 -> 143"

# ── 5b. xray binary + service unit ──────────────────────────────────────────
hdr "5b. xray"
XRAY=/usr/local/bin/xray
install_xray() {
    # 1) official installer (latest, no version pin)
    bash -c "$(wget -qO- https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install -u www-data >/dev/null 2>&1
    [[ -x $XRAY ]] && return 0
    # 2) direct release download
    local d; d=$(mktemp -d)
    wget -qO "$d/x.zip" https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip \
        && unzip -qo "$d/x.zip" -d "$d" 2>/dev/null || return 1
    install -m 755 "$d/xray" $XRAY || return 1
    mkdir -p /usr/local/share/xray
    cp -f "$d"/geoip.dat "$d"/geosite.dat /usr/local/share/xray/ 2>/dev/null
    rm -rf "$d"
}
if [[ -x $XRAY ]]; then ok "xray binary: $($XRAY version 2>/dev/null | head -1)"
else
    if [[ $CHECK_ONLY -eq 1 ]]; then bad "xray binary missing ($XRAY)"
    elif spin "Installing xray (a few MB)" install_xray; then ok "xray installed: $($XRAY version 2>/dev/null | head -1)"
    else bad "could not install xray (no internet to github.com?)"; fi
fi
# The unit written by the original installer starts without a [Unit] header (systemd ignores
# those lines), and the official installer may replace it with one pointing elsewhere.
if [[ ! -f /etc/systemd/system/xray.service ]] || ! head -1 /etc/systemd/system/xray.service | grep -q '^\[Unit\]' \
   || ! grep -q '/etc/xray/config.json' /etc/systemd/system/xray.service; then
    if [[ $CHECK_ONLY -eq 1 ]]; then warn "needs fix: xray.service unit"
    else
        rm -rf /etc/systemd/system/xray.service.d
        cat > /etc/systemd/system/xray.service <<'UNIT'
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=www-data
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
UNIT
        systemctl daemon-reload; ok "xray.service rewritten"
    fi
fi
if [[ $CHECK_ONLY -eq 0 ]]; then
    mkdir -p /var/log/xray; touch /var/log/xray/access.log /var/log/xray/error.log
    chown -R www-data:www-data /var/log/xray
fi
if [[ -x $XRAY && -s /etc/xray/config.json ]]; then
    if XT=$($XRAY run -test -config /etc/xray/config.json 2>&1); then ok "xray config valid"
    else bad "xray config invalid: $(tail -3 <<<"$XT" | tr '\n' ' ')"; fi
fi

# ── 6. Helper commands (fixes 'httpc-export-v5: command not found') ─────────
hdr "6. Helper commands"
if [[ $CHECK_ONLY -eq 0 ]]; then
    for pair in "httpcustom-export-v5:httpcustom-export-v5.sh" "httpcustom-export:httpcustom-export.sh" \
                "reload-stack:reload-stack.sh" "cert-renew:cert-renew.sh" "repair-all:repair-all.sh"; do
        dst="/usr/local/sbin/${pair%%:*}"; src="scripts/${pair##*:}"
        [[ -x "$dst" ]] || { wget -qO "$dst" "${REPO}${src}" 2>/dev/null && chmod +x "$dst"; }
    done
    [[ -x /usr/local/sbin/httpcustom-export-v5 ]] && ln -sf /usr/local/sbin/httpcustom-export-v5 /usr/local/sbin/httpc-export-v5
    [[ -x /usr/local/sbin/httpcustom-export ]] && ln -sf /usr/local/sbin/httpcustom-export /usr/local/sbin/httpc-export
    # cert-renew from older installs set key to 600, which breaks nginx/xray reading it
    sed -i 's|chmod 600 /etc/xray/xray.key|chown root:www-data /etc/xray/xray.key; chmod 640 /etc/xray/xray.key|' /usr/local/sbin/cert-renew 2>/dev/null
fi
command -v httpc-export-v5 >/dev/null && ok "httpc-export-v5 available" || warn "httpc-export-v5 not installed (use: httpcustom-export)"

# ── 6b. Restore missing files ───────────────────────────────────────────────
hdr "6b. Restore missing files"
restore() {   # restore <repo path> <dest> [mode]
    local src="$1" dst="$2" mode="${3:-644}"
    if [[ -s "$dst" ]]; then RS_OK=$((RS_OK+1)); return 0; fi
    if [[ $CHECK_ONLY -eq 1 ]]; then warn "missing: $dst"; RS_MISS=$((RS_MISS+1)); return 0; fi
    mkdir -p "$(dirname "$dst")"
    if wget -qO "$dst.tmp" "${REPO}${src}" 2>/dev/null && [[ -s "$dst.tmp" ]]; then
        mv -f "$dst.tmp" "$dst"; chmod "$mode" "$dst"; RS_FIX=$((RS_FIX+1)); info "restored $dst"
    else
        rm -f "$dst.tmp"; RS_FAIL=$((RS_FAIL+1)); warn "cannot download ${src} -> $dst"
    fi
}
RS_OK=0; RS_FIX=0; RS_MISS=0; RS_FAIL=0
restore ubuntu/ws                       /usr/bin/ws 755
restore ubuntu/tun.conf                 /usr/bin/tun.conf 644
restore ubuntu/ws.service               /etc/systemd/system/ws.service 644
restore ubuntu/ftvpn                    /usr/sbin/ftvpn 755
restore ubuntu/issue.net                /etc/kyt.txt 644
restore ubuntu/udp-mini                 /usr/local/kyt/udp-mini 755
for n in 1 2 3; do restore ubuntu/udp-mini-$n.service /etc/systemd/system/udp-mini-$n.service 644; done
restore ubuntu/runn.service             /etc/systemd/system/runn.service 644
restore ubuntu/config.json              /etc/xray/config.json 644
restore ubuntu/decoy/index.html         /var/www/html/index.html 644
restore ubuntu/subscription/sub_server.py     /usr/local/lib/vpn_script/sub_server.py 755
restore ubuntu/subscription/subscription.service /etc/systemd/system/subscription.service 644
for pr in global split adblock direct; do restore ubuntu/routing/$pr.json /etc/xray/routing/$pr.json 644; done
for f in httpcustom-export-v5 httpcustom-export reload-stack cert-renew repair-all test-connection preflight; do
    restore scripts/$f.sh /usr/local/sbin/$f 755
done
# menu commands (menu, addssh, trial, member, ...) come from ubuntu/menu.zip
MZ=$(mktemp -d); MENU_MISS=0; MENU_FIX=0
if wget -qO "$MZ/menu.zip" "${REPO}ubuntu/menu.zip" 2>/dev/null && unzip -qo "$MZ/menu.zip" -d "$MZ" 2>/dev/null; then
    for f in "$MZ"/menu/*; do
        [[ -f "$f" ]] || continue
        b=$(basename "$f")
        [[ -s "/usr/local/sbin/$b" ]] && continue
        if [[ $CHECK_ONLY -eq 1 ]]; then MENU_MISS=$((MENU_MISS+1)); warn "missing menu cmd: $b"
        else install -m 755 "$f" "/usr/local/sbin/$b"; MENU_FIX=$((MENU_FIX+1)); info "restored menu cmd: $b"; fi
    done
else
    warn "cannot download ubuntu/menu.zip (check VPN_REPO / network)"
fi
rm -rf "$MZ"
systemctl daemon-reload 2>/dev/null
if [[ $((RS_MISS+RS_FAIL+MENU_MISS)) -eq 0 ]]; then
    ok "files complete (ok ${RS_OK}, restored $((RS_FIX+MENU_FIX)))"
else
    warn "missing: $((RS_MISS+MENU_MISS)), download failed: ${RS_FAIL}"
fi
[[ -s /usr/bin/slowdns-server || -s /etc/slowdns/server.key ]] || info "SlowDNS not installed (optional; its installer is not in the repo)"

if [[ $OVPN -eq 1 && $CHECK_ONLY -eq 0 ]]; then
    info "installing OpenVPN (own CA) ..."
    if wget -qO /usr/local/sbin/openvpn-setup "${REPO}scripts/openvpn-setup.sh" && [[ -s /usr/local/sbin/openvpn-setup ]]; then
        chmod +x /usr/local/sbin/openvpn-setup; bash /usr/local/sbin/openvpn-setup && ok "OpenVPN installed" || warn "OpenVPN setup reported problems"
    else warn "cannot download scripts/openvpn-setup.sh"; fi
fi

# ── 7. Restart in the right order ───────────────────────────────────────────
hdr "7. Services"
if [[ $CHECK_ONLY -eq 0 ]]; then
    systemctl daemon-reload; systemctl reset-failed 2>/dev/null
    k=0
    for svc in ssh dropbear ws xray nginx haproxy; do
        k=$((k+1)); info "[$k/6] restarting $svc ..."
        systemctl enable "$svc" >/dev/null 2>&1
        systemctl restart "$svc" >/dev/null 2>&1
        [[ "$svc" == ws ]] && sleep 1
    done
    sleep 3
fi
for svc in ssh dropbear ws xray nginx haproxy; do
    if systemctl is-active --quiet "$svc"; then ok "$svc running"
    else
        bad "$svc NOT running"
        journalctl -u "$svc" -n 4 --no-pager 2>/dev/null | sed 's/^/      /'
    fi
done

# ── 8. Listening ports ──────────────────────────────────────────────────────
hdr "8. Listening ports"
LISTEN=$(ss -tlnH 2>/dev/null)
for spec in "22:OpenSSH" "80:HAProxy" "443:HAProxy" "143:Dropbear" "109:Dropbear" "1010:Nginx WS" "10015:ws bridge" "81:Nginx decoy"; do
    p=${spec%%:*}; n=${spec#*:}
    if grep -qE "[:.]${p}\s" <<<"$LISTEN"; then ok "port $p  ($n)"
    else bad "port $p NOT listening ($n)"; fi
done

# ── 9. End-to-end self test ─────────────────────────────────────────────────
hdr "9. End-to-end test (local)"
E2E=$(python3 -I - "$DOMAIN" <<'PY' 2>&1
import socket, sys
d = sys.argv[1]
def ws(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=6)
    s.sendall(("GET / HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n" % d).encode())
    s.settimeout(6)
    first = s.recv(4096).decode("latin-1", "replace")
    status = first.split("\r\n", 1)[0]
    banner = ""
    if " 101 " in status:
        rest = first.split("\r\n\r\n", 1)[1] if "\r\n\r\n" in first else ""
        banner = rest
        if "SSH-" not in banner:
            try: banner += s.recv(256).decode("latin-1", "replace")
            except Exception: pass
    s.close()
    return status, banner.strip()
try:
    st, bn = ws(80)
    print("PORT80|%s|%s" % (st, bn[:40]))
except Exception as e:
    print("PORT80|ERR %s|" % e)
PY
)
IFS='|' read -r _ E2E_STATUS E2E_BANNER <<<"$E2E"
if [[ "$E2E_STATUS" == *" 101 "* && "$E2E_BANNER" == SSH-* ]]; then
    ok "WebSocket :80 -> 101 and SSH banner received ($E2E_BANNER)"
elif [[ "$E2E_STATUS" == *" 101 "* ]]; then
    warn "WebSocket :80 gave 101 but no SSH banner (Dropbear :143 not answering through ws)"
else
    bad "WebSocket :80 -> ${E2E_STATUS:-no response}"
    case "$E2E_STATUS" in
        *502*) info "502 = nginx cannot reach ws on :10015 -> check: journalctl -u ws -n 20" ;;
        *400*) info "400 from HAProxy -> run:  echo \"show errors\" | socat stdio /run/haproxy/admin.sock | head -20" ;;
    esac
fi
if timeout 8 openssl s_client -connect 127.0.0.1:443 -servername "$DOMAIN" </dev/null 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; then
    ok "TLS :443 handshake works (SNI $DOMAIN)"
else bad "TLS :443 handshake failed"; fi
if [[ -n "$MYIP" ]]; then
    if timeout 6 bash -c "echo > /dev/tcp/${MYIP}/80" 2>/dev/null; then ok "Public IP $MYIP:80 reachable from the instance"
    else info "Could not self-connect to $MYIP:80 (normal on some setups) — verify from your phone"; fi
fi

# ── Summary ─────────────────────────────────────────────────────────────────
echo
echo "${B}━━━ Summary ━━━${N}  ${G}${PASS} ok${N}  ${Y}${WARN} warn${N}  ${R}${FAIL} fail${N}"
cat <<EOF

${B}AWS Security Group (Inbound)${N} must allow:  TCP 22 (your IP), 80, 443, 81, 8080, 8880, 1194
${B}HTTP Custom / client settings (your own server)${N}
  SSH Host : ${DOMAIN}        Port: 80  (or 443 + SSL, SNI ${DOMAIN})
  Payload  : GET / HTTP/1.1[crlf]Host: ${DOMAIN}[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]
  Proxy    : none         User/Pass: an account made with  menu → 01
EOF
[[ $FAIL -eq 0 ]] && echo "${G}All good.${N}" || echo "${R}Some checks failed — send me the lines marked ✘.${N}"
exit $(( FAIL > 0 ))
