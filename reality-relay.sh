#!/usr/bin/env bash
#
# reality-relay - TCP/UDP DNAT passthrough for a relay hop
#
# Turns this host into a transparent forwarding hop:
#
#   client --> this host :LOCAL_PORT --> TARGET_HOST:TARGET_PORT
#
# Useful when a client cannot reach the real endpoint directly (corporate or
# campus egress filtering) but can reach this host. The relay only forwards
# packets; it holds no keys and never inspects the payload. End-to-end TLS
# (REALITY, XTLS-Vision, plain HTTPS) is preserved.
#
# The DNAT rule is scoped to the WAN interface on purpose: a bare
# `-p tcp --dport 443 -j DNAT` would also capture traffic arriving over a VPN
# tunnel and hijack every HTTPS site the tunnel user visits, producing
# ERR_CERT_COMMON_NAME_INVALID in the browser.
#
# Usage: bash reality-relay.sh -t HOST:PORT [-l PORT] [options]
# License: MIT
#

set -uo pipefail

VERSION="1.0.0"

TARGETS=()
LISTEN_PORT="${LISTEN_PORT:-443}"
PROTO="${PROTO:-tcp}"
ACTION="add"
DO_CHECK=1

if [ -t 1 ]; then
    C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_B=$'\e[36m'; C_N=$'\e[0m'
else
    C_G=""; C_Y=""; C_R=""; C_B=""; C_N=""
fi

ok()   { echo "${C_G}[ ok ]${C_N} $*"; }
warn() { echo "${C_Y}[ !! ]${C_N} $*"; }
info() { echo "${C_B}[info]${C_N} $*"; }
die()  { echo "${C_R}[fail]${C_N} $*" >&2; exit 1; }
step() { echo; echo "${C_B}==>${C_N} $*"; }

usage() {
    cat <<EOF
reality-relay v${VERSION} - transparent TCP/UDP DNAT relay

Usage: bash reality-relay.sh -t HOST:PORT[,HOST:PORT...] [options]

Options:
  -t, --target HOST:PORT   Upstream endpoint (repeatable, comma separated ok)
  -l, --listen PORT        Local port to expose            (default: 443)
  -P, --proto PROTO        tcp | udp | both                (default: tcp)
  -i, --iface IFACE        Force the WAN interface         (auto-detected)
      --no-check           Skip the upstream reachability probe
      --list               Show existing DNAT rules and exit
      --remove             Remove rules for TARGET/LISTEN_PORT
  -h, --help               Show this help
  -v, --version            Show version

Environment variables: TARGETS LISTEN_PORT PROTO IFACE

Examples:
  bash reality-relay.sh -t 45.192.200.241:13816
  bash reality-relay.sh -t 45.192.200.241:8443 -l 443
  bash reality-relay.sh -l 443 --list
  bash reality-relay.sh -t 45.192.200.241:13816 --remove

After adding, point the client at THIS host and port; keep every other
parameter (SNI, publicKey, shortId, fingerprint) unchanged.
EOF
}

# ------------------------------------------------------------------- parse --
while [ $# -gt 0 ]; do
    case "$1" in
        -t|--target)
            [ $# -ge 2 ] || die "-t needs HOST:PORT"
            IFS=',' read -r -a _t <<< "$2"
            TARGETS+=("${_t[@]}")
            shift 2 ;;
        -l|--listen)   LISTEN_PORT="$2"; shift 2 ;;
        -P|--proto)    PROTO="$2"; shift 2 ;;
        -i|--iface)    IFACE_OVERRIDE="$2"; shift 2 ;;
        --no-check)    DO_CHECK=0; shift ;;
        --list)        ACTION="list"; shift ;;
        --remove)      ACTION="remove"; shift ;;
        -h|--help)     usage; exit 0 ;;
        -v|--version)  echo "reality-relay $VERSION"; exit 0 ;;
        *)             die "unknown option: $1 (try --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "must run as root"

case "$LISTEN_PORT" in
    ''|*[!0-9]*) die "listen port must be numeric" ;;
esac
[ "$LISTEN_PORT" -ge 1 ] && [ "$LISTEN_PORT" -le 65535 ] || die "listen port out of range"

case "$PROTO" in
    tcp|udp|both) ;;
    *) die "proto must be tcp, udp or both" ;;
esac

PROTOS=()
case "$PROTO" in
    tcp)  PROTOS=(tcp) ;;
    udp)  PROTOS=(udp) ;;
    both) PROTOS=(tcp udp) ;;
esac

# ------------------------------------------------------------------ iface --
NIC="${IFACE_OVERRIDE:-}"
if [ -z "$NIC" ]; then
    NIC=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
fi
[ -n "$NIC" ] || die "cannot detect WAN interface, pass -i IFACE"

# ------------------------------------------------------------------- list --
if [ "$ACTION" = "list" ]; then
    echo "${C_B}DNAT rules (nat PREROUTING)${C_N}"
    iptables -t nat -L PREROUTING -n -v --line-numbers | grep -E 'DNAT|^num' || echo "  (none)"
    echo
    echo "${C_B}Source NAT for forwarded targets (nat POSTROUTING)${C_N}"
    iptables -t nat -L POSTROUTING -n -v --line-numbers | grep -E 'MASQUERADE|^num' || echo "  (none)"
    exit 0
fi

# ---------------------------------------------------------------- helpers --
dnat_spec() {  # dnat_spec PROTO TARGET
    printf '%s' "-p $1 --dport $LISTEN_PORT -j DNAT --to-destination $2"
}

have_dnat() {
    # shellcheck disable=SC2086
    iptables -t nat -C PREROUTING -i "$NIC" $(dnat_spec "$1" "$2") 2>/dev/null
}

add_dnat() {
    # shellcheck disable=SC2086
    iptables -t nat -A PREROUTING -i "$NIC" $(dnat_spec "$1" "$2")
}

have_snat() {
    # shellcheck disable=SC2086
    iptables -t nat -C POSTROUTING -p "$1" -d "${2%:*}" --dport "${2##*:}" -j MASQUERADE 2>/dev/null
}

add_snat() {
    # shellcheck disable=SC2086
    iptables -t nat -A POSTROUTING -p "$1" -d "${2%:*}" --dport "${2##*:}" -j MASQUERADE
}

# --------------------------------------------------------------- validate --
for t in "${TARGETS[@]+"${TARGETS[@]}"}"; do
    case "$t" in
        *:*) ;;
        *) die "target must be HOST:PORT, got '$t'" ;;
    esac
    _h="${t%:*}"; _p="${t##*:}"
    [ -n "$_h" ] && [ -n "$_p" ] || die "target must be HOST:PORT, got '$t'"
    case "$_p" in
        ''|*[!0-9]*) die "target port must be numeric: '$t'" ;;
    esac
done

# ---------------------------------------------------------------- remove --
if [ "$ACTION" = "remove" ]; then
    step "Removing relay rules"
    if [ ${#TARGETS[@]} -eq 0 ]; then
        # remove every DNAT on $NIC:$LISTEN_PORT
        mapfile -t lines < <(iptables -t nat -S PREROUTING | grep -E -- "--dport $LISTEN_PORT .*-j DNAT")
        if [ ${#lines[@]} -eq 0 ]; then
            warn "no DNAT rule found on port $LISTEN_PORT"
        fi
        for l in "${lines[@]}"; do
            # shellcheck disable=SC2086
            iptables -t nat ${l/-A/-D} && ok "removed: $l"
        done
    else
        for t in "${TARGETS[@]}"; do
            for p in "${PROTOS[@]}"; do
                if have_dnat "$p" "$t"; then
                    # shellcheck disable=SC2086
                    iptables -t nat -D PREROUTING -i "$NIC" $(dnat_spec "$p" "$t") && ok "removed dnat $p/$LISTEN_PORT -> $t"
                fi
                # Also catch legacy/scoped-loosely rules written by hand or by
                # older versions, which lack the -i interface match.
                if iptables -t nat -D PREROUTING -p "$p" --dport "$LISTEN_PORT" \
                       -j DNAT --to-destination "$t" 2>/dev/null; then
                    ok "removed unscoped dnat $p/$LISTEN_PORT -> $t"
                fi
                if have_snat "$p" "$t"; then
                    # shellcheck disable=SC2086
                    iptables -t nat -D POSTROUTING -p "$p" -d "${t%:*}" --dport "${t##*:}" -j MASQUERADE && ok "removed snat $p -> $t"
                fi
            done
        done
    fi
    netfilter-persistent save >/dev/null 2>&1 || warn "could not persist"
    [ -f /etc/reality-relay/targets.map ] && \
        sed -i "/^${LISTEN_PORT} /d" /etc/reality-relay/targets.map 2>/dev/null || true
    ok "done"
    exit 0
fi

# ------------------------------------------------------------------- add --
[ ${#TARGETS[@]} -gt 0 ] || die "no target given, use -t HOST:PORT (try --help)"

step "Dependencies"
if ! command -v netfilter-persistent >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || true
    apt-get -y -qq -o DPkg::Lock::Timeout=600 install iptables-persistent curl >/dev/null 2>&1 \
        || warn "iptables-persistent install failed; rules will not survive reboot"
fi
command -v netfilter-persistent >/dev/null 2>&1 \
    && ok "netfilter-persistent available" \
    || warn "netfilter-persistent missing, rules are runtime-only"

cat <<EOF
${C_B}
  reality-relay v${VERSION}
  $NIC:$LISTEN_PORT/$PROTO -> ${TARGETS[*]}
${C_N}
EOF

# --- upstream reachability -------------------------------------------------
if [ "$DO_CHECK" -eq 1 ]; then
    step "Probing upstream"
    for t in "${TARGETS[@]}"; do
        h="${t%:*}"; p="${t##*:}"
        # TCP handshake probe (pure bash, no extra deps)
        if timeout 5 bash -c "cat < /dev/null > /dev/tcp/$h/$p" 2>/dev/null; then
            ok "$h:$p reachable"
        else
            warn "$h:$p NOT reachable from here"
            warn "the relay will still be installed, but clients will time out"
        fi
    done
fi

# --- forwarding ------------------------------------------------------------
step "Kernel forwarding"
cur=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)
if [ "$cur" != "1" ]; then
    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    ok "ip_forward enabled"
else
    ok "ip_forward already 1"
fi
printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-vpn53-forward.conf

# --- rules -----------------------------------------------------------------
step "Installing DNAT rules on $NIC"
for t in "${TARGETS[@]}"; do
    for p in "${PROTOS[@]}"; do
        if have_dnat "$p" "$t"; then
            ok "dnat $p/$LISTEN_PORT -> $t already present"
        else
            add_dnat "$p" "$t" && ok "dnat $p/$LISTEN_PORT -> $t"
        fi
        if have_snat "$p" "$t"; then
            ok "snat $p -> $t already present"
        else
            add_snat "$p" "$t" && ok "snat $p -> $t"
        fi
    done
done

# --- local port must be free ----------------------------------------------
if ss -lntup 2>/dev/null | grep -qE ":${LISTEN_PORT}\s" ; then
    holder=$(ss -lntup 2>/dev/null | grep -E ":${LISTEN_PORT}\s" | head -1)
    warn "something already listens on :$LISTEN_PORT"
    info "$holder"
    warn "DNAT happens before local delivery, so inbound relay still works,"
    warn "but a local service on the same port can be confusing. Consider -l 8443."
fi

netfilter-persistent save >/dev/null 2>&1 || warn "could not persist rules"
ok "rules saved to /etc/iptables/rules.v4"

# --- ownership marker ------------------------------------------------------
mkdir -p /etc/reality-relay
MAP_LINE="$LISTEN_PORT $PROTO ${TARGETS[*]}"
grep -qxF "$MAP_LINE" /etc/reality-relay/targets.map 2>/dev/null || \
    echo "$MAP_LINE" >> /etc/reality-relay/targets.map

# --- egress sanity ---------------------------------------------------------
step "Egress sanity"
out_ip=$(curl -s -m 5 https://ifconfig.me 2>/dev/null || true)
[ -n "$out_ip" ] && ok "this host egress IP: $out_ip" || warn "cannot determine egress IP"

# --- summary ---------------------------------------------------------------
echo
echo "${C_G}================= done =================${C_N}"
for t in "${TARGETS[@]}"; do
    printf '  %s -> %s\n' "$NIC:$LISTEN_PORT/$PROTO" "$t"
done
echo
echo "${C_Y}Next steps${C_N}"
echo "  1. allow inbound in your cloud firewall / security group:"
for p in "${PROTOS[@]}"; do
    echo "       ${p^^}/$LISTEN_PORT"
done
echo "  2. point the client at THIS host's public IP and port $LISTEN_PORT"
echo "     keep SNI / publicKey / shortId / fingerprint unchanged"
echo
echo "  3. verify from the client:"
echo "       Test-NetConnection -ComputerName <this-host> -Port $LISTEN_PORT"
echo
echo "  list : bash reality-relay.sh --list"
echo "  undo : bash reality-relay.sh -t ${TARGETS[0]} --remove"
echo "${C_B}========================================${C_N}"
