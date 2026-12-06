#!/usr/bin/env bash
#
# vpn53 - One-shot OpenVPN server deployer for UDP/53 tunneling
#
# Deploys a working OpenVPN server on a fresh VPS, tuned for networks that
# only allow DNS (UDP/53) egress:
#   - OpenVPN with DCO kernel data plane when the kernel supports it
#   - UDP listener on port 53, with automatic port fallback if 53 is taken
#   - PKI bootstrap via easy-rsa, inline client .ovpn generated for you
#   - BBR + fq + MTU/MSS clamping, iptables NAT, systemd autostart
#   - Idempotent: safe to re-run
#
# Supports Debian/Ubuntu (apt) and RHEL family (dnf/yum). Auto-detects the
# public IP on Aliyun, Tencent Cloud, AWS, GCP, Azure, DigitalOcean and falls
# back to public IP services.
#
# Usage: bash vpn53.sh [options]      (see --help)
# License: MIT
#

set -uo pipefail

VERSION="1.2.0"

# ---------------------------------------------------------------- defaults --
VPN_PORT="${VPN_PORT:-53}"
VPN_NET="${VPN_NET:-10.8.0.0/24}"
CLIENT_NAME="${CLIENT_NAME:-yg}"
TUN_MTU="${TUN_MTU:-1400}"
FORCE="${FORCE:-0}"
TUNE="${TUNE:-1}"
PUBIP_OVERRIDE="${PUBIP:-}"
PORT_AUTO="${PORT_AUTO:-1}"
INSTANCE="yg"
ACTION="install"

# ---------------------------------------------------------------- colors ---
if [ -t 1 ]; then
    C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_B=$'\e[36m'; C_D=$'\e[2m'; C_N=$'\e[0m'
else
    C_G=""; C_Y=""; C_R=""; C_B=""; C_D=""; C_N=""
fi

ok()   { echo "${C_G}[ ok ]${C_N} $*"; }
warn() { echo "${C_Y}[ !! ]${C_N} $*"; }
info() { echo "${C_B}[info]${C_N} $*"; }
die()  { echo "${C_R}[fail]${C_N} $*" >&2; exit 1; }
step() { echo; echo "${C_B}==>${C_N} $*"; }

have() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------------ usage --
usage() {
    cat <<EOF
vpn53 v${VERSION} - One-shot OpenVPN UDP/53 deployer

Usage: bash vpn53.sh [options]

Options:
  -p, --port PORT          UDP listen port              (default: 53)
  -n, --net CIDR           Tunnel network, /24 only     (default: 10.8.0.0/24)
  -c, --client NAME        Client certificate CN        (default: yg)
  -m, --mtu MTU            Tunnel MTU                   (default: 1400)
      --ip IP              Override public IP detection
  -f, --force              Overwrite existing server config
      --no-tune            Skip kernel/sysctl tuning
      --no-port-fallback   Fail instead of switching port if 53 is busy
      --check              Run preflight checks only, change nothing
      --uninstall          Remove service, config and firewall rules
  -h, --help               Show this help
  -v, --version            Show version

Environment variables with the same meaning are also accepted:
  VPN_PORT VPN_NET CLIENT_NAME TUN_MTU FORCE TUNE PUBIP

Supported systems: Debian 11+, Ubuntu 20.04+, RHEL/Rocky/Alma 8+, Fedora.
TCP relay / DNAT passthrough is a separate tool: reality-relay.sh.

Examples:
  bash vpn53.sh                 # zero-config, everything auto-detected
  bash vpn53.sh --check         # dry run: report what would happen
  bash vpn53.sh -p 5353 -c phone
EOF
}

# ------------------------------------------------------------------ parse --
while [ $# -gt 0 ]; do
    case "$1" in
        -p|--port)            VPN_PORT="$2"; shift 2 ;;
        -n|--net)             VPN_NET="$2"; shift 2 ;;
        -c|--client)          CLIENT_NAME="$2"; shift 2 ;;
        -m|--mtu)             TUN_MTU="$2"; shift 2 ;;
        --ip)                 PUBIP_OVERRIDE="$2"; shift 2 ;;
        -f|--force)           FORCE=1; shift ;;
        --no-tune)            TUNE=0; shift ;;
        --no-port-fallback)   PORT_AUTO=0; shift ;;
        --check)              ACTION="check"; shift ;;
        --uninstall)          ACTION="uninstall"; shift ;;
        -h|--help)            usage; exit 0 ;;
        -v|--version)         echo "vpn53 $VERSION"; exit 0 ;;
        *)                    die "unknown option: $1 (try --help)" ;;
    esac
done

# ------------------------------------------------------------- validation --
[ "$(id -u)" -eq 0 ] || die "must run as root (try: sudo bash $0)"

case "$VPN_PORT" in
    ''|*[!0-9]*) die "port must be numeric: $VPN_PORT" ;;
esac
[ "$VPN_PORT" -ge 1 ] && [ "$VPN_PORT" -le 65535 ] || die "port out of range"

NET_BASE="${VPN_NET%/*}"
NET_PREFIX="${VPN_NET#*/}"
[ "$NET_BASE" != "$VPN_NET" ] || die "net must be CIDR, e.g. 10.8.0.0/24"
[ "$NET_PREFIX" = "24" ] || die "only /24 is supported, got /$NET_PREFIX"
case "$NET_BASE" in
    *.*.*.*) ;;
    *) die "invalid network address: $NET_BASE" ;;
esac
TUN_IP="${NET_BASE%.*}.1"
VPN_TUN_BASE="${TUN_IP%.*}"     # e.g. 10.8.0

# ================================================================ helpers ==

valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local o
    IFS='.' read -r -a o <<< "$ip"
    local i
    for i in "${o[@]}"; do
        [ "$i" -le 255 ] || return 1
    done
    return 0
}

http_get() {  # http_get URL [timeout]
    local url="$1" t="${2:-4}"
    if have curl; then
        curl -fsS -m "$t" "$url" 2>/dev/null
    elif have wget; then
        wget -q -T "$t" -O - "$url" 2>/dev/null
    else
        return 1
    fi
}

detect_public_ip() {
    local url out
    # Cloud metadata services first: they are authoritative and never lie
    # behind NAT. Order matters only for speed.
    local urls=(
        "http://100.100.100.200/latest/meta-data/eipv4"                                      # Aliyun
        "http://metadata.tencentyun.com/latest/meta-data/public-ipv4"                        # Tencent Cloud
        "http://169.254.169.254/latest/meta-data/public-ipv4"                                 # AWS / OpenStack
        "http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address"                # DigitalOcean
        "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" # GCP
        "http://169.254.169.254/metadata/instance/network/interface/0/ipv4/ipAddress/0/publicIpAddress?api-version=2017-12-01&format=text" # Azure
        "https://api.ipify.org"
        "https://ifconfig.me/ip"
        "https://ip.sb"
    )
    for url in "${urls[@]}"; do
        out="$(http_get "$url" 4 | tr -d '[:space:]')"
        # GCP requires a header; the plain GET returns 403, so it silently fails
        if valid_ipv4 "$out"; then
            printf '%s' "$out"
            return 0
        fi
    done
    # GCP needs Metadata-Flavor header
    if have curl; then
        out="$(curl -fsS -m 4 -H 'Metadata-Flavor: Google' \
            'http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip' 2>/dev/null | tr -d '[:space:]')"
        if valid_ipv4 "$out"; then printf '%s' "$out"; return 0; fi
    fi
    return 1
}

detect_nic() {
    local nic=""
    if have ip; then
        nic=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
        [ -n "$nic" ] || nic=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    fi
    printf '%s' "$nic"
}

udp_holder() {  # udp_holder PORT -> "pid/proc" or empty
    local port="$1"
    if have ss; then
        ss -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" | head -1
    elif have netstat; then
        netstat -ulnp 2>/dev/null | grep -E ":${port}[[:space:]]" | head -1
    fi
}

port_free_udp() {
    [ -z "$(udp_holder "$1")" ]
}

detect_pkg() {
    if have apt-get; then echo apt
    elif have dnf; then echo dnf
    elif have yum; then echo yum
    elif have pacman; then echo pacman
    elif have apk; then echo apk
    else echo none
    fi
}

pkg_install() {
    local pkgs=("$@")
    case "$PKG" in
        apt)
            apt-get update -qq || true
            apt-get -y -qq -o DPkg::Lock::Timeout=600 install "${pkgs[@]}" >/dev/null
            ;;
        dnf|yum)
            "$PKG" -y -q install "${pkgs[@]}" >/dev/null
            ;;
        pacman)
            pacman -Sy --noconfirm --needed "${pkgs[@]}" >/dev/null
            ;;
        apk)
            apk add --no-cache "${pkgs[@]}" >/dev/null
            ;;
        *)
            return 1
            ;;
    esac
}

detect_easyrsa() {
    local p
    for p in /usr/share/easy-rsa /usr/share/easy-rsa/3 /usr/share/easy-rsa/3.1 /usr/share/easy-rsa/3.0.8; do
        if [ -x "$p/easyrsa" ]; then printf '%s' "$p"; return 0; fi
    done
    return 1
}

detect_openvpn_layout() {
    # Debian/Ubuntu ship openvpn-server@.service reading /etc/openvpn/server
    # RHEL family ships openvpn@.service reading /etc/openvpn
    if have systemctl && systemctl list-unit-files 2>/dev/null | grep -q '^openvpn-server@'; then
        OVPN_UNIT="openvpn-server@${INSTANCE}"
        OVPN_CONF_DIR="/etc/openvpn/server"
        OVPN_LAYOUT="debian"
    elif have systemctl && systemctl list-unit-files 2>/dev/null | grep -q '^openvpn@'; then
        OVPN_UNIT="openvpn@${INSTANCE}"
        OVPN_CONF_DIR="/etc/openvpn"
        OVPN_LAYOUT="rhel"
    else
        OVPN_UNIT=""
        OVPN_CONF_DIR="/etc/openvpn/server"
        OVPN_LAYOUT="unknown"
    fi
}

# ========================================================= explicit targets ==

if [ "$ACTION" = "uninstall" ]; then
    step "Uninstalling"
    detect_openvpn_layout
    [ -n "$OVPN_UNIT" ] && systemctl disable --now "$OVPN_UNIT" >/dev/null 2>&1 || true
    rm -f "${OVPN_CONF_DIR:-/etc/openvpn/server}/${INSTANCE}.conf"
    if [ -f /etc/iptables/rules.v4 ]; then
        cp -a /etc/iptables/rules.v4 "/etc/iptables/rules.v4.bak.$(date +%s)"
        _netre=$(printf '%s' "$VPN_NET" | sed 's/[.[\*^$]/\\&/g')
        sed -i -E "/^-A .*(${_netre}|tun0)/d" /etc/iptables/rules.v4
        have netfilter-persistent && netfilter-persistent start >/dev/null 2>&1 || true
    fi
    systemctl disable --now fq-qdisc >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/fq-qdisc.service
    systemctl daemon-reload 2>/dev/null || true
    ok "service, config and firewall rules removed"
    info "PKI kept at /root/vpn-pki (delete manually if unwanted)"
    exit 0
fi

# ============================================================== preflight ==

step "Preflight"
DISTRO="unknown"; DISTRO_VER=""
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    DISTRO="${ID:-unknown}"
    DISTRO_VER="${VERSION_ID:-}"
    info "system: ${PRETTY_NAME:-$DISTRO $DISTRO_VER}"
else
    warn "cannot read /etc/os-release"
fi

PKG="$(detect_pkg)"
[ "$PKG" = "none" ] && die "no supported package manager found (need apt, dnf, yum, pacman or apk)"
ok "package manager: $PKG"

have systemctl || warn "systemd not detected; services will not autostart"
have ip || warn "iproute2 missing; will install"
have iptables || warn "iptables missing; will install"

NIC="$(detect_nic)"
[ -n "$NIC" ] || die "cannot detect the default network interface"
ok "interface: $NIC"

if [ -n "$PUBIP_OVERRIDE" ]; then
    PUBIP="$PUBIP_OVERRIDE"
    ok "public ip: $PUBIP (manual)"
else
    PUBIP="$(detect_public_ip || true)"
    if [ -n "$PUBIP" ]; then
        ok "public ip: $PUBIP (auto)"
    else
        warn "public ip detection failed"
        warn "set it manually with: --ip 1.2.3.4"
        PUBIP=""
    fi
fi

info "kernel: $(uname -r)  arch: $(uname -m)"

# --- port availability -----------------------------------------------------
step "Port $VPN_PORT/udp"
holder="$(udp_holder "$VPN_PORT")"
if [ -n "$holder" ]; then
    if echo "$holder" | grep -q 'systemd-resolve'; then
        warn "held by systemd-resolved (DNS stub) - will be disabled"
        RESOLVED_CONFLICT=1
    elif echo "$holder" | grep -q 'openvpn'; then
        ok "already served by openvpn (existing deployment, will be restarted)"
        OVPN_ALREADY=1
    else
        warn "held by: $holder"
        if [ "$PORT_AUTO" = "1" ]; then
            _orig="$VPN_PORT"
            for cand in 5353 5533 1053 4433 8443; do
                if port_free_udp "$cand"; then
                    VPN_PORT="$cand"
                    break
                fi
            done
            if [ "$VPN_PORT" = "$_orig" ]; then
                die "no free fallback port found; free $_orig or pass -p"
            fi
            warn "port $_orig busy, falling back to udp/$VPN_PORT (use -p to pin)"
        else
            die "port $VPN_PORT is busy; free it or pass -p"
        fi
    fi
else
    ok "free"
fi

if [ "$ACTION" = "check" ]; then
    echo
    echo "${C_G}Preflight complete - nothing was changed.${C_N}"
    echo "  system   : ${PRETTY_NAME:-$DISTRO} (pkg: $PKG)"
    echo "  iface    : $NIC"
    echo "  public ip: ${PUBIP:-<unknown, pass --ip>}"
    echo "  listen   : udp/$VPN_PORT"
    echo "  tunnel   : $TUN_IP/24  mtu $TUN_MTU"
    echo
    echo "Run without --check to deploy."
    exit 0
fi

# ================================================================= banner ==

cat <<EOF
${C_B}
  vpn53 v${VERSION}
  ${PRETTY_NAME:-$DISTRO}
  tunnel  ${TUN_IP}/24  mtu ${TUN_MTU}  listen udp/${VPN_PORT}
  client  "${CLIENT_NAME}"   public ip ${PUBIP:-<unknown>}
${C_N}
EOF

# ============================================================ dependencies ==

step "Dependencies"
DEPS=(openvpn easy-rsa iptables curl)
[ "$PKG" = "apt" ] && DEPS+=(iptables-persistent iproute2)
[ "$PKG" != "apt" ] && DEPS+=(iptables-services iproute)

pkg_install "${DEPS[@]}" || warn "some packages failed to install, continuing"

have openvpn || die "openvpn binary missing after install"
ok "openvpn $(openvpn --version 2>/dev/null | head -1 | awk '{print $2}')"

# netfilter persistence: apt ships iptables-persistent, RHEL ships iptables-services
if have netfilter-persistent; then
    SAVE_CMD="netfilter-persistent save"
    LOAD_CMD="netfilter-persistent start"
elif have service && systemctl list-unit-files 2>/dev/null | grep -q '^iptables\.service'; then
    SAVE_CMD="iptables-save > /etc/sysconfig/iptables"
    LOAD_CMD="systemctl restart iptables"
else
    SAVE_CMD="iptables-save > /etc/iptables.rules"
    LOAD_CMD="true"
    warn "no persistence backend found; rules may not survive reboot"
fi

# Disable background updaters that steal the dpkg lock and bandwidth
if [ "$PKG" = "apt" ]; then
    systemctl disable --now unattended-upgrades >/dev/null 2>&1 || true
    systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
    ok "background auto-updates disabled"
elif [ "$PKG" = "dnf" ] || [ "$PKG" = "yum" ]; then
    systemctl disable --now dnf-makecache.timer >/dev/null 2>&1 || true
    ok "dnf cache timer disabled"
fi

# ========================================================== port 53 release =

if [ "${RESOLVED_CONFLICT:-0}" = "1" ] || have systemctl; then
    step "Releasing udp/$VPN_PORT"
    if have systemctl && systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved'; then
        mkdir -p /etc/systemd/resolved.conf.d
        if ! grep -qs 'DNSStubListener=no' /etc/systemd/resolved.conf.d/no-stub.conf; then
            printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/no-stub.conf
            systemctl restart systemd-resolved
            sleep 1
            ok "systemd-resolved DNS stub disabled"
        else
            ok "systemd-resolved stub already disabled"
        fi
    fi
    if [ -f /run/systemd/resolve/resolv.conf ]; then
        ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
    fi
    if ! getent hosts one.one.one.one >/dev/null 2>&1; then
        warn "dns broken after stub removal, writing public resolvers"
        printf 'nameserver 1.1.1.1\nnameserver 223.5.5.5\n' > /etc/resolv.conf
    fi
    if ! port_free_udp "$VPN_PORT" && [ "${OVPN_ALREADY:-0}" != "1" ]; then
        die "udp/$VPN_PORT is still in use: $(udp_holder "$VPN_PORT")"
    fi
    if [ "${OVPN_ALREADY:-0}" = "1" ]; then
        ok "udp/$VPN_PORT owned by openvpn (existing deployment)"
    else
        ok "port udp/$VPN_PORT available"
    fi
fi

# ==================================================================== pki ==

step "PKI"
PKI_DIR="/root/vpn-pki"
EASYRSA_SRC="$(detect_easyrsa || true)"
[ -n "$EASYRSA_SRC" ] || die "easy-rsa not found (package easy-rsa)"

if [ ! -f "$PKI_DIR/pki/ca.crt" ]; then
    rm -rf "$PKI_DIR"
    cp -r "$EASYRSA_SRC" "$PKI_DIR" || die "cannot copy easy-rsa template"
    cd "$PKI_DIR" || die "cannot enter $PKI_DIR"
    ./easyrsa --batch init-pki                        >/dev/null 2>&1 || die "init-pki failed"
    ./easyrsa --batch build-ca nopass                 >/dev/null 2>&1 || die "build-ca failed"
    ./easyrsa --batch build-server-full server nopass >/dev/null 2>&1 || die "server cert failed"
    ./easyrsa --batch build-client-full "$CLIENT_NAME" nopass >/dev/null 2>&1 || die "client cert failed"
    ./easyrsa gen-dh                                  >/dev/null 2>&1 || die "dh generation failed"
    ok "ca / server / $CLIENT_NAME / dh generated"
else
    ok "existing PKI reused"
    if [ ! -f "$PKI_DIR/pki/issued/$CLIENT_NAME.crt" ]; then
        cd "$PKI_DIR" || die "cannot enter $PKI_DIR"
        ./easyrsa --batch build-client-full "$CLIENT_NAME" nopass >/dev/null 2>&1 \
            || die "client cert for $CLIENT_NAME failed"
        ok "client certificate '$CLIENT_NAME' added"
    fi
fi

detect_openvpn_layout
[ "$OVPN_LAYOUT" = "unknown" ] && {
    warn "no openvpn systemd unit found, defaulting to /etc/openvpn/server"
    OVPN_UNIT=""
    OVPN_CONF_DIR="/etc/openvpn/server"
}
mkdir -p "$OVPN_CONF_DIR"

# openvpn-server@.service (Debian) runs with ProtectHome=yes: certs must live
# outside /root, so always install them next to the config.
install -m 644 "$PKI_DIR/pki/ca.crt"             "$OVPN_CONF_DIR/ca.crt"
install -m 644 "$PKI_DIR/pki/issued/server.crt"  "$OVPN_CONF_DIR/server.crt"
install -m 600 "$PKI_DIR/pki/private/server.key" "$OVPN_CONF_DIR/server.key"
install -m 644 "$PKI_DIR/pki/dh.pem"             "$OVPN_CONF_DIR/dh.pem"
ok "certificates installed to $OVPN_CONF_DIR"

# ================================================================= config ==

step "Server configuration"
CONF="$OVPN_CONF_DIR/${INSTANCE}.conf"
if [ -f "$CONF" ] && [ "$FORCE" != "1" ]; then
    warn "$CONF exists, keeping it (use --force to overwrite)"
    VPN_PORT="$(awk '/^port /{print $2; exit}' "$CONF")"
    info "existing listen port: udp/$VPN_PORT"
else
    cat > "$CONF" <<EOF
# generated by vpn53 $VERSION
port $VPN_PORT
proto udp
dev tun
tun-mtu $TUN_MTU
mssfix 1360
ca ca.crt
cert server.crt
key server.key
dh dh.pem
server $NET_BASE 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 223.5.5.5"
keepalive 10 120
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
data-ciphers-fallback AES-256-GCM
auth SHA256
persist-tun
status /var/log/openvpn-status.log
verb 3
EOF
    chmod 644 "$CONF"
    ok "written $CONF"
fi

# ============================================================ kernel tune ==

if [ "$TUNE" = "1" ]; then
    step "Kernel tuning"
    cat > /etc/sysctl.d/99-vpn53-forward.conf <<'EOF'
net.ipv4.ip_forward = 1
EOF
    cat > /etc/sysctl.d/99-vpn53-tune.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.netdev_max_backlog = 5000
net.ipv4.tcp_slow_start_after_idle = 0
net.netfilter.nf_conntrack_max = 65536
EOF
    if have sysctl; then
        sysctl --system >/dev/null 2>&1 || true
    fi
    ok "ip_forward=$(sysctl -n net.ipv4.ip_forward 2>/dev/null)  congestion=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
else
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    ok "tuning skipped, ip_forward set only"
fi

# ==================================================================== nat ==

step "Firewall and NAT"
iptables -t nat -C POSTROUTING -s "$VPN_NET" -o "$NIC" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -s "$VPN_NET" -o "$NIC" -j MASQUERADE
iptables -C FORWARD -i tun0 -j ACCEPT 2>/dev/null || iptables -A FORWARD -i tun0 -j ACCEPT
iptables -C FORWARD -o tun0 -j ACCEPT 2>/dev/null || iptables -A FORWARD -o tun0 -j ACCEPT
ok "masquerade + forward rules present"

if have netfilter-persistent; then
    netfilter-persistent save >/dev/null 2>&1 || warn "could not persist rules"
else
    eval "$SAVE_CMD" >/dev/null 2>&1 || warn "could not persist rules"
fi
ok "rules persisted"

# ================================================================== qdisc ==

step "Queue discipline"
cat > /etc/systemd/system/fq-qdisc.service <<EOF
[Unit]
Description=Set fq qdisc on $NIC (vpn53)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/tc qdisc replace dev $NIC root fq

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload 2>/dev/null || true
systemctl enable --now fq-qdisc >/dev/null 2>&1 || warn "fq-qdisc service failed"
ok "qdisc: $(tc qdisc show dev "$NIC" 2>/dev/null | head -1 | awk '{print $2}')"

# ================================================================ service ==

step "Starting OpenVPN"
if [ -z "$OVPN_UNIT" ]; then
    warn "no systemd unit detected; start manually: openvpn --config $CONF"
else
    systemctl enable "$OVPN_UNIT" >/dev/null 2>&1
    systemctl restart "$OVPN_UNIT"
    sleep 3
    if systemctl is-active --quiet "$OVPN_UNIT"; then
        ok "$OVPN_UNIT active (pid $(systemctl show -p MainPID --value "$OVPN_UNIT"))"
    else
        echo
        journalctl -u "$OVPN_UNIT" -n 25 --no-pager || true
        die "service failed to start (see log above)"
    fi
    if journalctl -u "$OVPN_UNIT" --no-pager 2>/dev/null | grep -qi 'DCO device.*opened'; then
        ok "DCO kernel data plane enabled"
    else
        info "userspace data plane (DCO unavailable on this kernel)"
    fi
fi

if have ss && ss -ulnp 2>/dev/null | grep -qE ":${VPN_PORT}\s.*openvpn"; then
    ok "listening on udp/$VPN_PORT"
else
    warn "no udp/$VPN_PORT listener seen"
fi

# ================================================================= client ==

step "Client profile"
OUT="/root/client-${CLIENT_NAME}.ovpn"
{
    echo "client"
    echo "dev tun"
    echo "proto udp"
    echo "remote ${PUBIP:-SERVER_PUBLIC_IP} $VPN_PORT"
    echo "resolv-retry infinite"
    echo "nobind"
    echo "persist-tun"
    echo "remote-cert-tls server"
    echo "verb 3"
    echo "<ca>"
    cat "$PKI_DIR/pki/ca.crt"
    echo "</ca>"
    echo "<cert>"
    sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' "$PKI_DIR/pki/issued/${CLIENT_NAME}.crt"
    echo "</cert>"
    echo "<key>"
    cat "$PKI_DIR/pki/private/${CLIENT_NAME}.key"
    echo "</key>"
} > "$OUT"
chmod 600 "$OUT"
ok "client profile: $OUT"

# ================================================================ summary ==

echo
echo "${C_G}=================== done ====================${C_N}"
printf '  endpoint   : %s:%s/udp\n' "${PUBIP:-<public-ip>}" "$VPN_PORT"
printf '  tunnel     : %s/24  mtu %s\n' "$TUN_IP" "$TUN_MTU"
printf '  profile    : %s\n' "$OUT"
printf '  service    : %s\n' "${OVPN_UNIT:-manual}"
echo
echo "${C_Y}Open these in your cloud firewall / security group${C_N}"
echo "       udp/$VPN_PORT"
echo "       tcp/22"
if [ -z "$PUBIP" ]; then
    echo
    echo "${C_Y}Public IP was not detected.${C_N} Re-run with:"
    echo "       bash $0 --ip <your-public-ip>"
fi
echo
echo "${C_Y}Download the profile${C_N}"
echo "       scp root@${PUBIP:-IP}:$OUT ./"
echo
echo "${C_Y}Add another device${C_N}"
echo "       cd $PKI_DIR && ./easyrsa --batch build-client-full <name> nopass"
echo
echo "${C_B}=============================================${C_N}"
