#!/usr/bin/env bash
# =============================================================================
# proxmox-laptop-setup.sh
#
# Offline Wi-Fi, networking and laptop toolkit for Proxmox VE 9.3 (Debian 13).
#
# What it does:
#   - Installs the bundled offline .deb packages (wpasupplicant, iw, rfkill,
#     dnsmasq, TLP, thermald, lm-sensors, powertop, cpupower, etc.)
#   - Configures a Wi-Fi uplink (wpa_supplicant + ifupdown2) with static IP or
#     DHCP, DNS, regulatory country and rfkill handling
#   - Configures vmbr0 as a routed/NAT bridge for VMs (Wi-Fi cannot be bridged
#     directly in 802.11 infrastructure mode) with optional dnsmasq DHCP/DNS
#   - Adds port forwarding (DNAT) from the Wi-Fi IP to VMs
#   - Prevents the laptop from sleeping when the lid is closed
#   - Provides diagnostics, laptop power/thermal helpers, logs and backups
#
# Run as root on the Proxmox host:
#   bash /path/to/proxmox-laptop-setup.sh
# =============================================================================
set -uo pipefail

SCRIPT_VERSION="1.0.0"
SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"

# Paths
PVE_WIFI_CONF="/etc/default/pve-wifi"
INTERFACES_FILE="/etc/network/interfaces"
INTERFACES_D="/etc/network/interfaces.d"
FORWARDS_FILE="/etc/pve-wifi-forwards.conf"
WPA_DIR="/etc/wpa_supplicant"
BACKUP_ROOT="/var/backups/pve-wifi-setup"
LOG_FILE="/var/log/proxmox-laptop-setup.log"
HELPERS_DIR="/usr/local/sbin"
SYSCTL_FILE="/etc/sysctl.d/99-pve-wifi-nat.conf"
DNSMASQ_CONF="/etc/dnsmasq.d/pve-wifi-vmbr0.conf"
LOGIND_DROPIN_DIR="/etc/systemd/logind.conf.d"
LOGIND_DROPIN="$LOGIND_DROPIN_DIR/99-pve-laptop-lid.conf"
SLEEP_TARGETS=(sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target)
TOOLKIT_SHARE_DIR="/usr/local/share/proxmox-laptop-setup"

# Runtime globals
IS_PVE="no"
PVE_VERSION=""
BACKUP_DIR=""
FORCE_YES="${FORCE_YES:-0}"
PKG_DIR="${PKG_DIR:-}"

# Config defaults (loaded from $PVE_WIFI_CONF)
WIFI_IFACE=""
WIFI_MODE=""          # static | dhcp
WIFI_ADDR=""          # e.g. 192.168.1.50/24 (static)
WIFI_GW=""            # e.g. 192.168.1.1 (static)
WIFI_DNS=""           # space separated DNS servers (static / optional override)
WIFI_COUNTRY=""       # 2-letter regulatory domain, optional
VMBR_ENABLED="no"     # yes | no
VMBR_ADDR="10.10.10.1/24"
VMBR_DHCP_ENABLED="no"
VMBR_DHCP_START="10.10.10.100"
VMBR_DHCP_END="10.10.10.200"

# Colors
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
  C_BLUE=$'\e[34m'; C_CYAN=$'\e[36m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""
fi

# -----------------------------------------------------------------------------
# Output helpers
# -----------------------------------------------------------------------------
hr()    { printf '%s\n' "${C_DIM}──────────────────────────────────────────────────────────────────────${C_RESET}"; }
title() { printf '\n%s%s== %s ==%s\n' "$C_BOLD" "$C_CYAN" "$*" "$C_RESET"; }
info()  { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()    { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()   { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
log_action() {
  local msg="$*"
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}
pause() { read -r -p "Press Enter to continue..." _ || true; }

confirm() {
  local prompt="${1:-Continue?}" default="${2:-y}" hint ans
  if [[ "$FORCE_YES" == "1" ]]; then return 0; fi
  if [[ "$default" == "y" ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
  while true; do
    read -r -p "$prompt $hint " ans || return 1
    ans="${ans:-$default}"
    case "${ans,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *) echo "Please answer y or n." ;;
    esac
  done
}

read_secret() {
  local prompt="$1" __var="$2" val
  while true; do
    read -r -s -p "$prompt" val || return 1
    echo
    if [[ -n "$val" ]]; then
      printf -v "$__var" '%s' "$val"
      return 0
    fi
    err "Value cannot be empty."
  done
}

# -----------------------------------------------------------------------------
# Small utilities
# -----------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

py_ip() {
  # Wrapper around Python ipaddress for validation/calculation.
  local op="$1"; shift
  python3 - "$op" "$@" <<'PY'
import sys, ipaddress
op = sys.argv[1]
args = sys.argv[2:]
def bad(): sys.exit(1)
try:
    if op == "valid_cidr":
        i = ipaddress.IPv4Interface(args[0])
        if (i.ip.is_loopback or i.ip.is_multicast or i.ip.is_unspecified
                or i.network.prefixlen < 1 or i.network.prefixlen > 30
                or i.ip == i.network.network_address
                or i.ip == i.network.broadcast_address):
            bad()
        print(i); sys.exit(0)
    elif op == "valid_ipv4":
        i = ipaddress.IPv4Address(args[0])
        if i.is_loopback or i.is_multicast or i.is_unspecified:
            bad()
        print(i); sys.exit(0)
    elif op == "valid_ip_any":
        print(ipaddress.ip_address(args[0])); sys.exit(0)
    elif op == "network":
        print(ipaddress.IPv4Interface(args[0]).network); sys.exit(0)
    elif op == "ip":
        print(ipaddress.IPv4Interface(args[0]).ip); sys.exit(0)
    elif op == "contains":
        net = ipaddress.IPv4Interface(args[0]).network
        ip = ipaddress.IPv4Address(args[1])
        sys.exit(0 if ip in net else 1)
    elif op == "overlap":
        a = ipaddress.IPv4Interface(args[0]).network
        b = ipaddress.IPv4Interface(args[1]).network
        sys.exit(0 if a.overlaps(b) else 1)
    elif op == "suggest_gw":
        i = ipaddress.IPv4Interface(args[0])
        net = i.network
        first = int(net.network_address) + 1
        cand = ipaddress.IPv4Address(first)
        if cand == i.ip:
            cand = ipaddress.IPv4Address(first + 1)
        print(cand); sys.exit(0)
    elif op == "suggest_dhcp":
        net = ipaddress.IPv4Interface(args[0]).network
        base = int(net.network_address)
        if net.prefixlen == 24:
            start, end = base + 100, base + 200
        else:
            first = base + 1
            last = int(net.broadcast_address) - 1
            count = last - first + 1
            if count < 4:
                bad()
            start = base + max(1, count // 4)
            end = base + min(count - 1, max((count * 3) // 4, count // 4 + 1))
        print(ipaddress.IPv4Address(start), ipaddress.IPv4Address(end)); sys.exit(0)
    elif op == "valid_dhcp_range":
        i = ipaddress.IPv4Interface(args[0])
        net = i.network
        s = ipaddress.IPv4Address(args[1]); e = ipaddress.IPv4Address(args[2])
        okrange = (s in net and e in net
                   and s != net.network_address and e != net.broadcast_address
                   and s != i.ip and e != i.ip
                   and int(s) <= int(e))
        sys.exit(0 if okrange else 1)
    else:
        bad()
except SystemExit:
    raise
except Exception:
    bad()
PY
}

valid_cidr()  { py_ip valid_cidr "$1" >/dev/null 2>&1; }
valid_ipv4()  { py_ip valid_ipv4 "$1" >/dev/null 2>&1; }
valid_ip_any(){ py_ip valid_ip_any "$1" >/dev/null 2>&1; }

prompt_cidr() {
  local prompt="$1" default="${2:-}" input
  while true; do
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " input || return 1
      input="${input:-$default}"
    else
      read -r -p "$prompt (e.g. 192.168.1.50/24): " input || return 1
    fi
    if valid_cidr "$input"; then PROMPT_RESULT="$input"; return 0; fi
    err "Invalid IPv4 address/CIDR: '$input'"
  done
}

prompt_ipv4() {
  local prompt="$1" default="${2:-}" input
  while true; do
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " input || return 1
      input="${input:-$default}"
    else
      read -r -p "$prompt (e.g. 192.168.1.1): " input || return 1
    fi
    if valid_ipv4 "$input"; then PROMPT_RESULT="$input"; return 0; fi
    err "Invalid IPv4 address: '$input'"
  done
}

normalize_dns_list() {
  # Validate and normalize space/comma separated DNS servers.
  local input="$1" out=() item
  input="${input//,/ }"
  for item in $input; do
    if ! valid_ip_any "$item"; then
      return 1
    fi
    out+=("$item")
  done
  [[ ${#out[@]} -gt 0 ]] || return 1
  printf '%s\n' "${out[*]}"
}

current_nameservers() {
  awk '/^[[:space:]]*nameserver[[:space:]]+/ {print $2}' /etc/resolv.conf 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

get_ipv4_of() {
  local iface="$1"
  [[ -n "$iface" ]] || return 0
  ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1
}

get_cidr_of() {
  local iface="$1"
  [[ -n "$iface" ]] || return 0
  ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4}' | head -n1
}

# -----------------------------------------------------------------------------
# Backups and config load/save
# -----------------------------------------------------------------------------
ensure_backup_dir() {
  if [[ -z "$BACKUP_DIR" ]]; then
    mkdir -p "$BACKUP_ROOT" 2>/dev/null || true
    BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-XXXX" 2>/dev/null)" || {
      BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$$"
      mkdir -p "$BACKUP_DIR"
    }
    : > "$BACKUP_DIR/FILES"
    : > "$BACKUP_DIR/CREATED"
  fi
}

backup_file() {
  local f="$1" rel
  ensure_backup_dir
  rel="${f#/}"
  if grep -qxF "$f" "$BACKUP_DIR/FILES" 2>/dev/null || grep -qxF "$f" "$BACKUP_DIR/CREATED" 2>/dev/null; then
    return 0
  fi
  if [[ ! -e "$f" ]]; then
    echo "$f" >> "$BACKUP_DIR/CREATED"
    return 0
  fi
  mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
  cp -a "$f" "$BACKUP_DIR/$rel"
  echo "$f" >> "$BACKUP_DIR/FILES"
}

rollback_session_backup() {
  [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || return 0
  local f rel
  if [[ -f "$BACKUP_DIR/FILES" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      rel="${f#/}"
      if [[ -e "$BACKUP_DIR/$rel" ]]; then
        mkdir -p "$(dirname "$f")"
        cp -a "$BACKUP_DIR/$rel" "$f"
      fi
    done < "$BACKUP_DIR/FILES"
  fi
  if [[ -f "$BACKUP_DIR/CREATED" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      rm -f "$f"
    done < "$BACKUP_DIR/CREATED"
  fi
  log_action "Rolled back session backup $BACKUP_DIR"
}

load_config() {
  WIFI_IFACE=""; WIFI_MODE=""; WIFI_ADDR=""; WIFI_GW=""; WIFI_DNS=""; WIFI_COUNTRY=""
  VMBR_ENABLED="no"; VMBR_ADDR="10.10.10.1/24"; VMBR_DHCP_ENABLED="no"
  VMBR_DHCP_START="10.10.10.100"; VMBR_DHCP_END="10.10.10.200"
  if [[ -r "$PVE_WIFI_CONF" ]]; then
    # shellcheck disable=SC1090
    . "$PVE_WIFI_CONF" 2>/dev/null || true
  fi
  : "${VMBR_ENABLED:=no}"
  : "${VMBR_ADDR:=10.10.10.1/24}"
  : "${VMBR_DHCP_ENABLED:=no}"
  : "${VMBR_DHCP_START:=10.10.10.100}"
  : "${VMBR_DHCP_END:=10.10.10.200}"
}

write_pve_wifi_conf() {
  local tmp
  tmp="$(mktemp)" || return 1
  {
    echo "# Managed by proxmox-laptop-setup"
    printf 'WIFI_IFACE=%q\n' "$WIFI_IFACE"
    printf 'WIFI_MODE=%q\n' "$WIFI_MODE"
    printf 'WIFI_ADDR=%q\n' "$WIFI_ADDR"
    printf 'WIFI_GW=%q\n' "$WIFI_GW"
    printf 'WIFI_DNS=%q\n' "$WIFI_DNS"
    printf 'WIFI_COUNTRY=%q\n' "$WIFI_COUNTRY"
    printf 'VMBR_ENABLED=%q\n' "$VMBR_ENABLED"
    printf 'VMBR_ADDR=%q\n' "$VMBR_ADDR"
    printf 'VMBR_DHCP_ENABLED=%q\n' "$VMBR_DHCP_ENABLED"
    printf 'VMBR_DHCP_START=%q\n' "$VMBR_DHCP_START"
    printf 'VMBR_DHCP_END=%q\n' "$VMBR_DHCP_END"
  } > "$tmp"
  backup_file "$PVE_WIFI_CONF"
  install -m 644 -o root -g root "$tmp" "$PVE_WIFI_CONF"
  rm -f "$tmp"
  log_action "Wrote $PVE_WIFI_CONF"
}

# -----------------------------------------------------------------------------
# Helper scripts installed on the Proxmox host
# -----------------------------------------------------------------------------
ensure_helpers() {
  mkdir -p "$HELPERS_DIR"

  cat > "$HELPERS_DIR/pve-wifi-wait.sh" <<'HELPER_EOF'
#!/bin/bash
# Wait for wpa_supplicant to associate on a Wi-Fi interface (managed by proxmox-laptop-setup).
IFACE="${1:-}"
TIMEOUT="${2:-45}"
[ -n "$IFACE" ] || { echo "usage: $0 <iface> [timeout]" >&2; exit 2; }
PIDFILE="/run/wpa_supplicant.${IFACE}.pid"
LOG="/var/log/wpa_supplicant-${IFACE}.log"
start=$(date +%s)
while :; do
    status="$(wpa_cli -i "$IFACE" status 2>/dev/null || true)"
    if grep -q '^wpa_state=COMPLETED' <<<"$status"; then
        echo "Wi-Fi $IFACE associated."
        exit 0
    fi
    if [ -f "$PIDFILE" ]; then
        pid="$(cat "$PIDFILE" 2>/dev/null || true)"
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            echo "wpa_supplicant for $IFACE exited unexpectedly." >&2
            [ -f "$LOG" ] && tail -n 15 "$LOG" >&2
            exit 1
        fi
    fi
    now=$(date +%s)
    if [ $((now - start)) -ge "$TIMEOUT" ]; then
        echo "Timed out waiting for Wi-Fi $IFACE to associate after ${TIMEOUT}s." >&2
        echo "wpa_cli status:" >&2
        echo "$status" >&2
        [ -f "$LOG" ] && { echo "--- $LOG (tail) ---" >&2; tail -n 20 "$LOG" >&2; }
        exit 1
    fi
    sleep 1
done
HELPER_EOF

  cat > "$HELPERS_DIR/pve-wifi-apply-host.sh" <<'HELPER_EOF'
#!/bin/bash
# Update /etc/hosts hostname mapping and /etc/resolv.conf (managed by proxmox-laptop-setup).
set -u
IFACE="${1:-}"
[ -n "$IFACE" ] || exit 0
CONF="/etc/default/pve-wifi"
[ -r "$CONF" ] && . "$CONF"
IP_BIN="$(command -v ip 2>/dev/null || echo /sbin/ip)"
IP="$("$IP_BIN" -4 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
[ -n "$IP" ] || exit 0
SHORT="$(hostname -s 2>/dev/null || hostname)"
FQDN="$(hostname -f 2>/dev/null || hostname)"
HOSTS="/etc/hosts"
if [ -w "$HOSTS" ]; then
    tmp="$(mktemp)"
    awk -v ip="$IP" -v short="$SHORT" -v fqdn="$FQDN" '
        BEGIN { done=0 }
        /^[[:space:]]*#/ { print; next }
        NF >= 2 {
            found = 0
            for (i = 2; i <= NF; i++) {
                if ($i == short || $i == fqdn) { found = 1; break }
            }
            if (found) {
                if (!done) {
                    print ip "\t" fqdn (fqdn != short ? " " short : "")
                    done=1
                }
                next
            }
        }
        { print }
        END {
            if (!done) print ip "\t" fqdn (fqdn != short ? " " short : "")
        }
    ' "$HOSTS" > "$tmp" && cat "$tmp" > "$HOSTS"
    rm -f "$tmp"
fi
if [ -n "${WIFI_DNS:-}" ]; then
    tmp="$(mktemp)"
    {
        echo "# Generated by proxmox-laptop-setup"
        for ns in $WIFI_DNS; do echo "nameserver $ns"; done
    } > "$tmp"
    cat "$tmp" > /etc/resolv.conf
    rm -f "$tmp"
fi
exit 0
HELPER_EOF

  cat > "$HELPERS_DIR/pve-wifi-nat" <<'HELPER_EOF'
#!/bin/bash
# Apply/remove NAT and port-forwarding rules for the Proxmox Wi-Fi uplink.
# Managed by proxmox-laptop-setup.
set -u
CONF="/etc/default/pve-wifi"
FORWARDS="/etc/pve-wifi-forwards.conf"
[ -r "$CONF" ] && . "$CONF"
UPLINK="${WIFI_IFACE:-}"
BRIDGE="vmbr0"
IPT="$(command -v iptables 2>/dev/null || true)"
[ -n "$IPT" ] || IPT="/usr/sbin/iptables"
SYSCTL="$(command -v sysctl 2>/dev/null || true)"
[ -n "$SYSCTL" ] || SYSCTL="/usr/sbin/sysctl"

log() { echo "pve-wifi-nat: $*" >&2; }

subnet_of() {
    python3 - "$1" <<'PY'
import sys, ipaddress
try:
    print(ipaddress.ip_interface(sys.argv[1]).network)
except Exception:
    pass
PY
}

ensure_chain() { "$IPT" -t "$1" -N "$2" 2>/dev/null || true; }

del_jump() {
    while "$IPT" -t "$1" -C "$2" -j "$3" >/dev/null 2>&1; do
        "$IPT" -t "$1" -D "$2" -j "$3" >/dev/null 2>&1 || break
    done
}

add_jump() {
    if ! "$IPT" -t "$1" -C "$2" -j "$3" >/dev/null 2>&1; then
        "$IPT" -t "$1" -I "$2" 1 -j "$3" >/dev/null 2>&1 || \
            "$IPT" -t "$1" -A "$2" -j "$3" >/dev/null 2>&1
    fi
}

do_remove() {
    [ -x "$IPT" ] || return 0
    del_jump nat POSTROUTING PVE-WIFI-NAT
    del_jump nat PREROUTING PVE-WIFI-PF
    del_jump filter FORWARD PVE-WIFI-FWD
    "$IPT" -t nat -F PVE-WIFI-NAT 2>/dev/null || true
    "$IPT" -t nat -X PVE-WIFI-NAT 2>/dev/null || true
    "$IPT" -t nat -F PVE-WIFI-PF 2>/dev/null || true
    "$IPT" -t nat -X PVE-WIFI-PF 2>/dev/null || true
    "$IPT" -F PVE-WIFI-FWD 2>/dev/null || true
    "$IPT" -X PVE-WIFI-FWD 2>/dev/null || true
    return 0
}

do_apply() {
    [ -n "$UPLINK" ] || { log "no WIFI_IFACE configured in $CONF"; exit 1; }
    if [ "${VMBR_ENABLED:-no}" != "yes" ]; then
        do_remove
        exit 0
    fi
    [ -x "$IPT" ] || { log "iptables not found"; exit 1; }
    local SUBNET
    SUBNET="$(subnet_of "${VMBR_ADDR:-}")"
    [ -n "$SUBNET" ] || { log "invalid VMBR_ADDR '${VMBR_ADDR:-}'"; exit 1; }
    "$SYSCTL" -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || log "warning: could not set net.ipv4.ip_forward=1"

    ensure_chain nat PVE-WIFI-NAT
    "$IPT" -t nat -F PVE-WIFI-NAT || { log "failed to flush PVE-WIFI-NAT"; exit 1; }
    "$IPT" -t nat -A PVE-WIFI-NAT -s "$SUBNET" -o "$UPLINK" -j MASQUERADE || {
        log "failed to add MASQUERADE rule"; exit 1; }
    add_jump nat POSTROUTING PVE-WIFI-NAT || true

    ensure_chain nat PVE-WIFI-PF
    "$IPT" -t nat -F PVE-WIFI-PF 2>/dev/null || true
    ensure_chain filter PVE-WIFI-FWD
    "$IPT" -F PVE-WIFI-FWD 2>/dev/null || true
    "$IPT" -A PVE-WIFI-FWD -i "$BRIDGE" -o "$UPLINK" -j ACCEPT 2>/dev/null || true
    "$IPT" -A PVE-WIFI-FWD -i "$UPLINK" -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true

    if [ -r "$FORWARDS" ]; then
        local line proto extport destip intport comment
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            [ -z "${line//[[:space:]]/}" ] && continue
            IFS='|' read -r proto extport destip intport comment <<< "$line"
            proto="$(echo "${proto:-}" | tr -d '[:space:]')"
            extport="$(echo "${extport:-}" | tr -d '[:space:]')"
            destip="$(echo "${destip:-}" | tr -d '[:space:]')"
            intport="$(echo "${intport:-}" | tr -d '[:space:]')"
            case "$proto" in tcp|udp) ;; *) log "skipping invalid forward: $line"; continue ;; esac
            [[ "$extport" =~ ^[0-9]+$ && "$intport" =~ ^[0-9]+$ ]] || {
                log "skipping invalid ports: $line"; continue; }
            "$IPT" -t nat -A PVE-WIFI-PF -i "$UPLINK" -p "$proto" --dport "$extport" \
                -j DNAT --to-destination "${destip}:${intport}" 2>/dev/null || log "failed DNAT: $line"
            "$IPT" -A PVE-WIFI-FWD -i "$UPLINK" -o "$BRIDGE" -p "$proto" -d "$destip" \
                --dport "$intport" -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT 2>/dev/null || \
                log "failed forward accept: $line"
        done < "$FORWARDS"
    fi
    add_jump nat PREROUTING PVE-WIFI-PF || true
    add_jump filter FORWARD PVE-WIFI-FWD || true
    return 0
}

case "${1:-apply}" in
    apply)  do_apply ;;
    remove) do_remove ;;
    status)
        [ -x "$IPT" ] || { echo "pve-wifi-nat: iptables not found" >&2; exit 1; }
        echo "== nat table PVE-WIFI-NAT"
        "$IPT" -t nat -S PVE-WIFI-NAT 2>/dev/null || true
        echo "== nat table PVE-WIFI-PF"
        "$IPT" -t nat -S PVE-WIFI-PF 2>/dev/null || true
        echo "== filter table PVE-WIFI-FWD"
        "$IPT" -S PVE-WIFI-FWD 2>/dev/null || true
        echo "== jumps"
        "$IPT" -t nat -S POSTROUTING 2>/dev/null | grep PVE-WIFI || true
        "$IPT" -t nat -S PREROUTING 2>/dev/null | grep PVE-WIFI || true
        "$IPT" -S FORWARD 2>/dev/null | grep PVE-WIFI || true
        ;;
    *)
        echo "usage: $0 apply|remove|status" >&2
        exit 2
        ;;
esac
HELPER_EOF

  chmod 755 "$HELPERS_DIR/pve-wifi-wait.sh" "$HELPERS_DIR/pve-wifi-apply-host.sh" "$HELPERS_DIR/pve-wifi-nat"
  chown root:root "$HELPERS_DIR/pve-wifi-wait.sh" "$HELPERS_DIR/pve-wifi-apply-host.sh" "$HELPERS_DIR/pve-wifi-nat" 2>/dev/null || true
  log_action "Installed helper scripts in $HELPERS_DIR"
}

# -----------------------------------------------------------------------------
# Wi-Fi detection / scanning
# -----------------------------------------------------------------------------
detect_wifi_ifaces() {
  local d
  {
    for d in /sys/class/net/*; do
      [[ -e "$d/wireless" || -e "$d/phy80211" ]] || continue
      basename "$d"
    done
    if have iw; then
      iw dev 2>/dev/null | awk '/^[[:space:]]*Interface /{print $2}'
    fi
  } | awk 'NF && !seen[$0]++'
}

wifi_iface_info() {
  local iface="$1" drv mac state
  drv="$(basename "$(readlink -f "/sys/class/net/$iface/device/driver" 2>/dev/null)" 2>/dev/null || true)"
  [[ -n "$drv" && "$drv" != "." ]] || drv="unknown"
  mac="$(cat "/sys/class/net/$iface/address" 2>/dev/null || echo "?")"
  state="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || echo "?")"
  printf '  %-12s driver=%-16s mac=%-17s state=%s\n' "$iface" "$drv" "$mac" "$state"
}

scan_wifi() {
  # Print: SSID|signal_dBm|channel|security|BSSID (strongest first, unique SSID)
  local iface="$1" raw=""
  raw="$(timeout 20 iw dev "$iface" scan 2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
    # Associated interfaces may refuse a direct scan; use trigger + dump instead.
    iw dev "$iface" scan trigger >/dev/null 2>&1 || true
    sleep 3
    raw="$(iw dev "$iface" scan dump 2>/dev/null || true)"
  fi
  printf '%s\n' "$raw" | awk '
    function flush() {
      if (bss != "" && ssid != "") {
        if (rsn) sec = "WPA2/WPA3"
        else if (wpa) sec = "WPA"
        else if (priv) sec = "WEP/Encrypted"
        else sec = "Open"
        gsub(/\|/, "/", ssid)
        printf "%s|%s|%s|%s|%s\n", ssid, (sig == "" ? "?" : sig), (chan == "" ? "?" : chan), sec, bss
      }
    }
    /^BSS / {
      flush()
      bss = $2; sub(/\(.*/, "", bss)
      ssid = ""; sig = ""; chan = ""; rsn = 0; wpa = 0; priv = 0
    }
    /^\tSSID: / { ssid = substr($0, index($0, ": ") + 2) }
    /^\tsignal: / { sig = $2 }
    /^\tDS Parameter set: channel / { chan = $5 }
    /^\tRSN:/ { rsn = 1 }
    /^\tWPA:/ { wpa = 1 }
    /^\tcapability: / { if ($0 ~ /Privacy/) priv = 1 }
    END { flush() }
  ' | sort -t'|' -k2,2nr | awk -F'|' '!seen[$1]++'
}

show_wifi_hardware_hints() {
  echo "Wireless hardware and driver hints:"
  if have lspci; then
    lspci -nnk 2>/dev/null | grep -iA3 -E 'network|wireless' | sed 's/^/  /' || true
  fi
  if have lsusb; then
    lsusb 2>/dev/null | grep -iE 'wireless|wlan|802|bluetooth' | sed 's/^/  /' || true
  fi
  if have rfkill; then
    echo "  rfkill:"
    rfkill list 2>/dev/null | sed 's/^/    /' || true
  fi
  echo "  Recent firmware/kernel messages:"
  dmesg 2>/dev/null | grep -iE 'firmware|iwlwifi|rtw|ath|brcm|mt76|cfg80211' | tail -n 12 | sed 's/^/    /' || true
}

# -----------------------------------------------------------------------------
# Interfaces / wpa / dnsmasq / sysctl generation
# -----------------------------------------------------------------------------
wpa_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

write_wpa_config() {
  local iface="$1" ssid="$2" security="$3" password="$4" country="$5" hidden="$6"
  local dir="$WPA_DIR" file="$WPA_DIR/wpa_supplicant-$iface.conf" tmp hash
  mkdir -p "$dir"
  backup_file "$file"
  tmp="$(mktemp)" || return 1
  {
    echo "# Managed by proxmox-laptop-setup"
    echo "ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev"
    echo "update_config=0"
    [[ -n "$country" ]] && echo "country=$country"
    echo ""
    echo "network={"
    printf '    ssid="%s"\n' "$(wpa_escape "$ssid")"
    if [[ "$security" == "open" ]]; then
      echo "    key_mgmt=NONE"
    elif [[ "$security" == "sae" ]]; then
      printf '    psk="%s"\n' "$(wpa_escape "$password")"
      echo "    key_mgmt=SAE"
      echo "    ieee80211w=2"
    else
      hash=""
      if have wpa_passphrase; then
        hash="$(wpa_passphrase "$ssid" "$password" 2>/dev/null | awk -F= '/^[[:space:]]*psk=/{gsub(/[[:space:]]/,"",$2); print $2; exit}')"
      fi
      if [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf '    psk=%s\n' "$hash"
      else
        printf '    psk="%s"\n' "$(wpa_escape "$password")"
      fi
      echo "    key_mgmt=WPA-PSK"
    fi
    [[ "$hidden" == "yes" ]] && echo "    scan_ssid=1"
    echo "}"
  } > "$tmp"
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file"
  chmod 600 "$file"
  log_action "Wrote $file (SSID=$ssid security=$security)"
}

generate_interfaces_block() {
  local out="$1"
  {
    echo "# >>> PROXMOX-WIFI-MANAGED (managed by proxmox-laptop-setup; do not edit manually) >>>"
    if [[ -n "$WIFI_IFACE" ]]; then
      echo "auto $WIFI_IFACE"
      if [[ "$WIFI_MODE" == "dhcp" ]]; then
        echo "iface $WIFI_IFACE inet dhcp"
      else
        echo "iface $WIFI_IFACE inet static"
        echo "    address $WIFI_ADDR"
        [[ -n "$WIFI_GW" ]] && echo "    gateway $WIFI_GW"
      fi
      echo "    pre-up rfkill unblock wifi || true"
      [[ -n "$WIFI_COUNTRY" ]] && echo "    pre-up iw reg set $WIFI_COUNTRY || true"
      echo "    pre-up ip link set dev $WIFI_IFACE up"
      echo "    pre-up mkdir -p /run/wpa_supplicant"
      echo "    pre-up sh -c 'wpa_cli -i $WIFI_IFACE terminate >/dev/null 2>&1 && sleep 1; rm -f /run/wpa_supplicant/$WIFI_IFACE'"
      echo "    pre-up wpa_supplicant -B -D nl80211 -i $WIFI_IFACE -c /etc/wpa_supplicant/wpa_supplicant-$WIFI_IFACE.conf -P /run/wpa_supplicant.$WIFI_IFACE.pid -f /var/log/wpa_supplicant-$WIFI_IFACE.log"
      echo "    pre-up /usr/local/sbin/pve-wifi-wait.sh $WIFI_IFACE 45"
      echo "    post-up /usr/local/sbin/pve-wifi-apply-host.sh $WIFI_IFACE"
      echo "    post-up iw dev $WIFI_IFACE set power_save off || true"
      echo "    post-up /usr/local/sbin/pve-wifi-nat apply || true"
      echo "    post-down wpa_cli -i $WIFI_IFACE terminate >/dev/null 2>&1 || true"
      echo "    post-down rm -f /run/wpa_supplicant.$WIFI_IFACE.pid"
      echo ""
    fi
    if [[ "$VMBR_ENABLED" == "yes" ]]; then
      echo "auto vmbr0"
      echo "iface vmbr0 inet static"
      echo "    address $VMBR_ADDR"
      echo "    bridge-ports none"
      echo "    bridge-stp off"
      echo "    post-up /usr/local/sbin/pve-wifi-nat apply"
      echo "    post-down /usr/local/sbin/pve-wifi-nat remove || true"
      echo ""
    fi
    echo "# <<< PROXMOX-WIFI-MANAGED <<<"
  } > "$out"
}

rewrite_interfaces() {
  local block_file="$1"
  backup_file "$INTERFACES_FILE"
  python3 - "$INTERFACES_FILE" "$block_file" "$WIFI_IFACE" <<'PY'
import os, re, sys, tempfile
path, block_path, wifi_iface = sys.argv[1:4]
managed_start = "# >>> PROXMOX-WIFI-MANAGED"
managed_end = "# <<< PROXMOX-WIFI-MANAGED"
try:
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        lines = f.read().splitlines()
except FileNotFoundError:
    lines = ["auto lo", "iface lo inet loopback", ""]

# Strip previous managed block
out = []
skip = False
for line in lines:
    if line.startswith(managed_start):
        skip = True
        continue
    if skip:
        if line.startswith(managed_end):
            skip = False
        continue
    out.append(line)

remove_ifaces = {"vmbr0"}
if wifi_iface:
    remove_ifaces.add(wifi_iface)

result = []
i = 0
n = len(out)
while i < n:
    line = out[i]
    m = re.match(r'^\s*iface\s+(\S+)\s+', line)
    if m and m.group(1) in remove_ifaces:
        # Drop the iface stanza and all following indented/continuation lines.
        i += 1
        while i < n:
            nxt = out[i]
            if nxt.strip() == "":
                i += 1
                break
            if re.match(r'^\s', nxt):
                i += 1
                continue
            break
        continue
    m = re.match(r'^(\s*)(auto|allow-hotplug|allow-auto)\s+([^#]*?)(\s*#.*)?$', line)
    if m:
        indent, keyword, names, comment = m.group(1), m.group(2), m.group(3).split(), m.group(4) or ""
        kept = [name for name in names if name not in remove_ifaces]
        if kept:
            result.append(f"{indent}{keyword} {' '.join(kept)}{comment}")
        i += 1
        continue
    result.append(line)
    i += 1

while result and result[-1].strip() == "":
    result.pop()

with open(block_path, "r", encoding="utf-8") as f:
    block = f.read().rstrip("\n")

content = ("\n".join(result) + "\n\n" + block + "\n") if result else (block + "\n")

d = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(prefix=".interfaces.", dir=d)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
  log_action "Rewrote $INTERFACES_FILE"
}

check_interfaces_d_conflicts() {
  local dir="$INTERFACES_D" f conflicts=() pattern
  [[ -d "$dir" ]] || return 0
  if [[ -n "$WIFI_IFACE" ]]; then
    pattern="^[[:space:]]*iface[[:space:]]+($WIFI_IFACE|vmbr0)([[:space:]]|$)"
  else
    pattern="^[[:space:]]*iface[[:space:]]+vmbr0([[:space:]]|$)"
  fi
  for f in "$dir"/*; do
    [[ -f "$f" ]] || continue
    if grep -qE "$pattern" "$f" 2>/dev/null; then
      conflicts+=("$f")
    fi
  done
  if [[ ${#conflicts[@]} -gt 0 ]]; then
    warn "Conflicting interface definitions found in $dir:"
    printf '  - %s\n' "${conflicts[@]}"
    if confirm "Disable these files (move them into the backup directory) so Proxmox uses the managed config?" n; then
      ensure_backup_dir
      mkdir -p "$BACKUP_DIR/disabled"
      local b
      for f in "${conflicts[@]}"; do
        backup_file "$f"
        b="$(basename "$f")"
        mv "$f" "$BACKUP_DIR/disabled/$b"
      done
      log_action "Disabled conflicting interface files: ${conflicts[*]}"
      return 0
    fi
    return 1
  fi
  return 0
}

dnsmasq_has_other_config() {
  if [[ -r /etc/dnsmasq.conf ]] && grep -qE '^[[:space:]]*[^#[:space:]]' /etc/dnsmasq.conf 2>/dev/null; then
    return 0
  fi
  local f
  for f in /etc/dnsmasq.d/*.conf; do
    [[ -e "$f" ]] || continue
    [[ "$f" == "$DNSMASQ_CONF" ]] && continue
    if grep -qE '^[[:space:]]*[^#[:space:]]' "$f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

write_dnsmasq_config() {
  local file="$DNSMASQ_CONF"
  if [[ "$VMBR_ENABLED" == "yes" && "${VMBR_DHCP_ENABLED:-no}" == "yes" ]]; then
    mkdir -p /etc/dnsmasq.d
    backup_file "$file"
    local bridge_ip
    bridge_ip="$(py_ip ip "$VMBR_ADDR")"
    local -a upstream=()
    local ns
    for ns in ${WIFI_DNS:-}; do upstream+=("$ns"); done
    local tmp; tmp="$(mktemp)" || return 1
    {
      echo "# Managed by proxmox-laptop-setup"
      echo "interface=vmbr0"
      echo "bind-dynamic"
      if [[ ${#upstream[@]} -gt 0 ]]; then
        echo "no-resolv"
        for ns in "${upstream[@]}"; do echo "server=$ns"; done
      else
        # DHCP mode: follow the DNS servers that dhclient writes to /etc/resolv.conf.
        echo "resolv-file=/etc/resolv.conf"
      fi
      echo "dhcp-authoritative"
      echo "dhcp-range=$VMBR_DHCP_START,$VMBR_DHCP_END,12h"
      echo "dhcp-option=option:router,$bridge_ip"
      echo "dhcp-option=option:dns-server,$bridge_ip"
      echo "domain-needed"
      echo "bogus-priv"
      echo "cache-size=1000"
    } > "$tmp"
    install -m 644 -o root -g root "$tmp" "$file"
    rm -f "$tmp"
    log_action "Wrote $file"
  else
    if [[ -e "$file" ]]; then
      backup_file "$file"
      rm -f "$file"
      log_action "Removed $file"
    fi
  fi
  return 0
}

sync_dnsmasq_service() {
  have dnsmasq || return 0
  if [[ "$VMBR_ENABLED" == "yes" && "${VMBR_DHCP_ENABLED:-no}" == "yes" && -f "$DNSMASQ_CONF" ]]; then
    if have systemctl; then
      systemctl enable dnsmasq >/dev/null 2>&1 || true
      if systemctl restart dnsmasq; then
        ok "dnsmasq enabled and restarted (VM DHCP/DNS on vmbr0)."
      else
        err "dnsmasq failed to start:"
        systemctl status dnsmasq --no-pager -l 2>&1 | tail -n 20 || true
        journalctl -u dnsmasq -n 20 --no-pager 2>/dev/null || true
        return 1
      fi
    elif have service; then
      if service dnsmasq restart; then
        ok "dnsmasq restarted (VM DHCP/DNS on vmbr0)."
      else
        err "dnsmasq failed to start."
        return 1
      fi
    else
      warn "No service manager found; start dnsmasq manually to enable VM DHCP/DNS."
    fi
  else
    if [[ ! -f "$DNSMASQ_CONF" ]] && ! dnsmasq_has_other_config; then
      if have systemctl; then
        systemctl disable --now dnsmasq >/dev/null 2>&1 || true
      elif have service; then
        service dnsmasq stop >/dev/null 2>&1 || true
      fi
    fi
  fi
  return 0
}

sync_sysctl_config() {
  if [[ "$VMBR_ENABLED" == "yes" ]]; then
    mkdir -p "$(dirname "$SYSCTL_FILE")" || return 1
    backup_file "$SYSCTL_FILE"
    printf '# Managed by proxmox-laptop-setup\nnet.ipv4.ip_forward=1\n' > "$SYSCTL_FILE" || return 1
    chmod 644 "$SYSCTL_FILE" || true
    if have sysctl; then
      sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    elif [[ -w /proc/sys/net/ipv4/ip_forward ]]; then
      echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
    fi
  else
    if [[ -f "$SYSCTL_FILE" ]] && grep -q 'Managed by proxmox-laptop-setup' "$SYSCTL_FILE" 2>/dev/null; then
      backup_file "$SYSCTL_FILE"
      rm -f "$SYSCTL_FILE"
    fi
  fi
  return 0
}

ifreload_syntax_check() {
  # Validate /etc/network/interfaces with ifupdown2.
  # Stock Proxmox configs often contain "bridge-fd 0" on existing bridges, which
  # ifupdown2 3.3 flags as an out-of-range warning (exit 1) although it works.
  # Ignore that specific benign warning; treat any other problem as fatal.
  local out rc filtered
  out="$(ifreload -s -a 2>&1)"; rc=$?
  if [[ $rc -eq 0 ]]; then return 0; fi
  filtered="$(printf '%s\n' "$out" | grep -vE '^warning: [^:]+: bridge-fd: value of out range "0"' || true)"
  if [[ -z "${filtered//[[:space:]]/}" ]]; then
    return 0
  fi
  printf '%s\n' "$out" >&2
  return 1
}

apply_config_files() {
  ensure_helpers
  write_pve_wifi_conf || { err "Could not write $PVE_WIFI_CONF"; return 1; }
  local block tmp_out
  block="$(mktemp)" || return 1
  generate_interfaces_block "$block"
  if ! check_interfaces_d_conflicts; then
    rm -f "$block"
    return 1
  fi
  rewrite_interfaces "$block" || { rm -f "$block"; err "Failed to rewrite $INTERFACES_FILE"; return 1; }
  rm -f "$block"
  sync_sysctl_config
  write_dnsmasq_config

  # Syntax check before touching the live network
  if have ifreload; then
    tmp_out="$(mktemp)"
    if ! ifreload_syntax_check >"$tmp_out" 2>&1; then
      err "Generated $INTERFACES_FILE failed the ifupdown2 syntax check:"
      cat "$tmp_out"
      rm -f "$tmp_out"
      rollback_session_backup
      BACKUP_DIR=""
      return 1
    fi
    rm -f "$tmp_out"
  fi
  if have dnsmasq && [[ -f "$DNSMASQ_CONF" ]]; then
    tmp_out="$(mktemp)"
    if ! dnsmasq --test -C "$DNSMASQ_CONF" >"$tmp_out" 2>&1; then
      err "dnsmasq configuration test failed:"
      cat "$tmp_out"
      rm -f "$tmp_out"
      rollback_session_backup
      BACKUP_DIR=""
      return 1
    fi
    rm -f "$tmp_out"
  fi
  ok "Configuration files updated."
  BACKUP_DIR=""
  return 0
}

reload_network() {
  echo "Reloading network configuration..."
  if have ifreload; then
    if ifreload -a; then
      ok "Network reloaded with ifreload -a."
    else
      err "ifreload -a failed. Check 'journalctl -u networking' and /etc/network/interfaces."
      return 1
    fi
  elif have systemctl; then
    if systemctl restart networking; then
      ok "networking.service restarted."
    else
      err "Failed to restart networking.service."
      return 1
    fi
  else
    err "Neither ifreload nor systemctl is available."
    return 1
  fi
  # ifreload does not always remove interfaces that were deleted from the config.
  if [[ "${VMBR_ENABLED:-no}" != "yes" ]] && have ip && ip link show vmbr0 >/dev/null 2>&1; then
    if ! grep -qE '^[[:space:]]*iface[[:space:]]+vmbr0([[:space:]]|$)' "$INTERFACES_FILE" 2>/dev/null; then
      ifdown vmbr0 >/dev/null 2>&1 || true
      ip link del vmbr0 >/dev/null 2>&1 || true
    fi
  fi
  sleep 2
  return 0
}

# -----------------------------------------------------------------------------
# Environment / package installation
# -----------------------------------------------------------------------------
detect_environment() {
  IS_PVE="no"
  if have pveversion || [[ -d /etc/pve ]] || [[ -x /usr/bin/pveversion ]]; then
    IS_PVE="yes"
  fi
  PVE_VERSION="$(pveversion 2>/dev/null || true)"
}

resolve_pkg_dir() {
  local d
  for d in "$PKG_DIR" "$SCRIPT_DIR/packages" "$TOOLKIT_SHARE_DIR/packages"; do
    [[ -n "$d" && -d "$d" ]] && { printf '%s\n' "$d"; return 0; }
  done
  return 1
}

install_packages() {
  title "Install offline packages for Proxmox VE 9.3"
  local dir
  if ! dir="$(resolve_pkg_dir)"; then
    warn "Packages directory not found next to this script."
    read -r -p "Enter path to the 'packages' directory: " dir || return 1
    [[ -d "$dir" ]] || { err "Directory not found: $dir"; return 1; }
  fi
  local -a debs=()
  shopt -s nullglob
  debs=("$dir"/*.deb)
  shopt -u nullglob
  if [[ ${#debs[@]} -eq 0 ]]; then
    err "No .deb files found in $dir"
    return 1
  fi
  if ! have dpkg || ! have dpkg-deb; then
    err "dpkg/dpkg-deb not found - is this a Debian/Proxmox system?"
    return 1
  fi
  if [[ -f "$dir/SHA256SUMS" ]] && have sha256sum; then
    info "Verifying package checksums..."
    if (cd "$dir" && sha256sum -c SHA256SUMS --quiet); then
      ok "Checksums verified."
    else
      warn "Checksum verification failed for one or more packages."
      confirm "Continue anyway?" n || return 1
    fi
  fi
  local host_arch; host_arch="$(dpkg --print-architecture)"
  if [[ "$host_arch" != "amd64" ]]; then
    warn "This bundle is built for amd64; detected architecture: $host_arch"
    confirm "Continue anyway?" n || return 1
  fi
  local -a install_list=() skip_list=() bad_arch=()
  local deb pkg ver arch status_line installed_ver
  for deb in "${debs[@]}"; do
    pkg="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    ver="$(dpkg-deb -f "$deb" Version 2>/dev/null || true)"
    arch="$(dpkg-deb -f "$deb" Architecture 2>/dev/null || true)"
    if [[ -z "$pkg" || -z "$ver" ]]; then
      warn "Skipping invalid deb: $(basename "$deb")"
      continue
    fi
    if [[ "$arch" != "all" && "$arch" != "$host_arch" ]]; then
      bad_arch+=("$pkg ($arch)")
      continue
    fi
    status_line="$(dpkg-query -W -f='${Status}\t${Version}' "$pkg" 2>/dev/null || true)"
    if [[ "$status_line" == *"install ok installed"* ]]; then
      installed_ver="${status_line##*$'\t'}"
      if dpkg --compare-versions "$installed_ver" ge "$ver" 2>/dev/null; then
        skip_list+=("$pkg $installed_ver")
        continue
      fi
    fi
    install_list+=("$deb")
  done
  echo "Package directory: $dir"
  echo "Already installed (same or newer): ${#skip_list[@]}"
  if [[ ${#bad_arch[@]} -gt 0 ]]; then
    warn "Skipping wrong-architecture packages: ${bad_arch[*]}"
  fi
  if [[ ${#install_list[@]} -eq 0 ]]; then
    ok "All packages from the bundle are already installed."
    return 0
  fi
  echo "Packages to install/upgrade (${#install_list[@]}):"
  local total=0 sz
  for deb in "${install_list[@]}"; do
    pkg="$(dpkg-deb -f "$deb" Package)"; ver="$(dpkg-deb -f "$deb" Version)"
    sz=$(stat -c%s "$deb" 2>/dev/null || echo 0)
    total=$((total + sz))
    printf '  - %-24s %s\n' "$pkg" "$ver"
  done
  awk -v b="$total" 'BEGIN{printf "Total package size: %.1f MiB\n", b/1048576}'
  confirm "Install these packages now?" y || return 1
  if pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1; then
    warn "Another apt/dpkg process appears to be running."
    confirm "Continue anyway?" n || return 1
  fi
  log_action "Installing ${#install_list[@]} packages from $dir"
  local dpkg_rc=0 result=0
  if ! DEBIAN_FRONTEND=noninteractive dpkg -i --force-confdef --force-confold "${install_list[@]}" 2>&1 | tee -a "$LOG_FILE"; then
    dpkg_rc=1
    err "dpkg reported errors. Trying 'dpkg --configure -a'..."
  fi
  DEBIAN_FRONTEND=noninteractive dpkg --configure -a 2>&1 | tee -a "$LOG_FILE" || true
  local audit
  audit="$(dpkg --audit 2>&1 || true)"
  if [[ -n "$audit" ]]; then
    warn "dpkg --audit reports:"
    echo "$audit"
    warn "Some dependencies may be missing. Verify the package bundle is complete."
    result=1
  else
    ok "Package installation completed; dpkg audit is clean."
  fi
  if [[ $dpkg_rc -ne 0 ]]; then result=1; fi
  echo "Tool check:"
  local c
  for c in wpa_supplicant wpa_cli wpa_passphrase iw rfkill dnsmasq tlp thermald sensors powertop cpupower hwinfo lshw inxi acpi lsusb ifconfig iwconfig wavemon; do
    if have "$c"; then printf '  [OK] %s\n' "$c"; else printf '  [--] %s (not installed)\n' "$c"; fi
  done
  # Do not leave the default dnsmasq configuration running as an open resolver.
  if have dnsmasq && [[ ! -f "$DNSMASQ_CONF" ]]; then
    if have systemctl && systemctl is-active --quiet dnsmasq 2>/dev/null; then
      info "Stopping dnsmasq until VM DHCP/DNS is configured."
      systemctl disable --now dnsmasq >/dev/null 2>&1 || true
    elif have service && service dnsmasq status >/dev/null 2>&1; then
      info "Stopping dnsmasq until VM DHCP/DNS is configured."
      service dnsmasq stop >/dev/null 2>&1 || true
    fi
  fi
  return $result
}

ensure_wifi_tools() {
  local missing=() c
  for c in wpa_supplicant wpa_cli wpa_passphrase iw rfkill; do
    have "$c" || missing+=("$c")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing required Wi-Fi tools: ${missing[*]}"
    if confirm "Install the offline packages now?" y; then
      install_packages || return 1
    else
      return 1
    fi
  fi
  for c in wpa_supplicant wpa_cli iw rfkill; do
    have "$c" || { err "Still missing required tool: $c"; return 1; }
  done
  if ! have python3; then
    err "python3 is required (it should be installed with ifupdown2 on Proxmox)."
    return 1
  fi
  return 0
}

ensure_vmbr_tools() {
  local missing=() c
  for c in dnsmasq iptables python3; do
    have "$c" || missing+=("$c")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing tools for VM bridge/NAT: ${missing[*]}"
    if confirm "Install the offline packages now?" y; then
      install_packages || return 1
    else
      return 1
    fi
  fi
  have iptables || { err "iptables is required for NAT (normally installed by pve-firewall)."; return 1; }
  return 0
}

# -----------------------------------------------------------------------------
# Wi-Fi wizard
# -----------------------------------------------------------------------------
prompt_vmbr_settings() {
  local wifi_iface="$1"
  echo
  echo "${C_BOLD}VM bridge/NAT settings${C_RESET}"
  echo "Wi-Fi cannot be bridged directly (802.11 limitation). VMs will be attached to"
  echo "vmbr0, which routes/NATs their traffic through $wifi_iface."
  local default_addr="${VMBR_ADDR:-10.10.10.1/24}" addr
  while true; do
    prompt_cidr "vmbr0 IPv4 address/CIDR" "$default_addr" || return 1
    addr="$PROMPT_RESULT"
    if [[ "${WIFI_MODE:-}" == "static" && -n "${WIFI_ADDR:-}" ]]; then
      if py_ip overlap "$WIFI_ADDR" "$addr"; then
        err "vmbr0 subnet overlaps the Wi-Fi subnet ($WIFI_ADDR). Use a different private subnet (e.g. 10.10.10.1/24)."
        continue
      fi
    fi
    break
  done
  VMBR_ADDR="$addr"

  local def_start="" def_end="" start end
  read -r def_start def_end < <(py_ip suggest_dhcp "$VMBR_ADDR" 2>/dev/null) || true
  if [[ -z "$def_start" || -z "$def_end" ]]; then
    warn "The subnet $VMBR_ADDR is too small to allocate a DHCP range (a /30 has no spare addresses)."
    info "DHCP/DNS for VMs will be disabled; configure VM addresses statically."
    VMBR_DHCP_ENABLED="no"
    VMBR_DHCP_START=""
    VMBR_DHCP_END=""
    return 0
  fi
  start="${VMBR_DHCP_START:-$def_start}"
  end="${VMBR_DHCP_END:-$def_end}"
  if ! py_ip contains "$VMBR_ADDR" "$start" 2>/dev/null || ! py_ip contains "$VMBR_ADDR" "$end" 2>/dev/null; then
    start="$def_start"; end="$def_end"
  fi
  if confirm "Enable DHCP + DNS server for VMs on vmbr0 (dnsmasq)?" y; then
    VMBR_DHCP_ENABLED="yes"
    while true; do
      prompt_ipv4 "DHCP range start" "$start" || return 1
      local s="$PROMPT_RESULT"
      prompt_ipv4 "DHCP range end" "$end" || return 1
      local e="$PROMPT_RESULT"
      if ! py_ip valid_dhcp_range "$VMBR_ADDR" "$s" "$e"; then
        err "Invalid DHCP range: both addresses must be inside $VMBR_ADDR, not the bridge IP/network/broadcast, and start <= end."
        continue
      fi
      VMBR_DHCP_START="$s"; VMBR_DHCP_END="$e"
      break
    done
  else
    VMBR_DHCP_ENABLED="no"
    VMBR_DHCP_START=""
    VMBR_DHCP_END=""
  fi
  return 0
}

configure_wifi_wizard() {
  title "Wi-Fi setup wizard"
  BACKUP_DIR=""
  if ! ensure_wifi_tools; then
    err "Wi-Fi tools are not available."
    return 1
  fi
  load_config
  local -a ifaces=()
  mapfile -t ifaces < <(detect_wifi_ifaces)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    err "No wireless interface detected."
    show_wifi_hardware_hints
    if have rfkill && confirm "Try 'rfkill unblock all' and rescan?" y; then
      rfkill unblock all 2>/dev/null || true
      sleep 1
      mapfile -t ifaces < <(detect_wifi_ifaces)
    fi
    if [[ ${#ifaces[@]} -eq 0 ]]; then
      warn "Still no wireless interface. Check that the driver and firmware are loaded (see diagnostics)."
      return 1
    fi
  fi

  local iface="" i d sel
  if [[ ${#ifaces[@]} -eq 1 ]]; then
    iface="${ifaces[0]}"
    echo "Detected wireless interface:"
    wifi_iface_info "$iface"
    if ! confirm "Use interface $iface?" y; then
      iface=""
    fi
  fi
  while [[ -z "$iface" ]]; do
    echo "Select a wireless interface:"
    i=1
    for d in "${ifaces[@]}"; do
      echo "  $i) $d"
      wifi_iface_info "$d"
      ((i++))
    done
    read -r -p "Choice [1-${#ifaces[@]}] (or 0 to cancel): " sel || return 1
    if [[ "$sel" == "0" ]]; then return 1; fi
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#ifaces[@]} )); then
      iface="${ifaces[$((sel-1))]}"
    else
      err "Invalid choice."
    fi
  done
  echo "Using Wi-Fi interface: $iface"

  # rfkill handling
  if have rfkill; then
    if rfkill list wifi 2>/dev/null | grep -q 'Soft blocked: yes'; then
      warn "Wi-Fi is soft-blocked by rfkill. Unblocking..."
      rfkill unblock wifi 2>/dev/null || rfkill unblock all 2>/dev/null || true
      sleep 1
    fi
    if rfkill list wifi 2>/dev/null | grep -q 'Hard blocked: yes'; then
      warn "Wi-Fi is hard-blocked (BIOS/UEFI switch or laptop key). Enable it in firmware and retry."
      confirm "Continue anyway?" n || return 1
    fi
  fi

  # Bring interface up for scanning (ignore errors, e.g. rfkill still blocked)
  ip link set dev "$iface" up 2>/dev/null || true

  local ssid="" detected_sec="" hidden="no"
  local -a scan_lines=()
  while true; do
    info "Scanning for Wi-Fi networks on $iface..."
    mapfile -t scan_lines < <(scan_wifi "$iface")
    if [[ ${#scan_lines[@]} -gt 0 ]]; then
      echo "Available networks:"
      printf '  %-3s %-32s %-10s %-4s %s\n' "#" "SSID" "Signal" "Ch" "Security"
      i=1
      local line s sig ch sec bss
      for line in "${scan_lines[@]}"; do
        IFS='|' read -r s sig ch sec bss <<< "$line"
        printf '  %-3d %-32s %-10s %-4s %s\n' "$i" "${s:0:32}" "${sig}dBm" "$ch" "$sec"
        ((i++))
      done
    else
      warn "Scan returned no networks (interface may be busy or not associated). You can enter an SSID manually."
    fi
    echo "  M) Enter SSID manually"
    echo "  R) Rescan"
    echo "  B) Back"
    read -r -p "Select network: " sel || return 1
    case "${sel,,}" in
      b|back) return 1 ;;
      r|rescan) continue ;;
      m|manual)
        read -r -p "SSID: " ssid || return 1
        if [[ -z "$ssid" ]]; then err "SSID cannot be empty."; continue; fi
        local h=""
        read -r -p "Hidden SSID? [y/N]: " h || true
        [[ "${h,,}" == y* ]] && hidden="yes"
        detected_sec=""
        break
        ;;
      *)
        if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#scan_lines[@]} )); then
          local sig2 ch2 bss2
          IFS='|' read -r ssid sig2 ch2 detected_sec bss2 <<< "${scan_lines[$((sel-1))]}"
          hidden="no"
          break
        else
          err "Invalid choice."
        fi
        ;;
    esac
  done

  # Security type
  local security="" sec_default=1 sec_sel
  if [[ "$detected_sec" == "Open" ]]; then sec_default=3; fi
  if [[ "$detected_sec" == "WEP/Encrypted" ]]; then
    warn "This network appears to use WEP or an unsupported security mode; WPA2/WPA3 is strongly recommended."
  fi
  echo
  echo "Network: ${C_BOLD}$ssid${C_RESET}  (detected security: ${detected_sec:-unknown})"
  echo "Security type:"
  echo "  1) WPA2 / WPA3-Personal (password) [recommended]"
  echo "  2) WPA3-SAE only (password)"
  echo "  3) Open network (no password)"
  while true; do
    read -r -p "Choice [1-3] (default $sec_default): " sec_sel || return 1
    sec_sel="${sec_sel:-$sec_default}"
    case "$sec_sel" in
      1) security="psk"; break ;;
      2) security="sae"; break ;;
      3) security="open"; break ;;
      *) err "Invalid choice." ;;
    esac
  done

  local password="" password2
  if [[ "$security" != "open" ]]; then
    while true; do
      read_secret "Wi-Fi password (8-63 characters): " password || return 1
      read_secret "Confirm password: " password2 || return 1
      if [[ "$password" != "$password2" ]]; then
        err "Passwords do not match. Try again."
        continue
      fi
      if (( ${#password} < 8 || ${#password} > 63 )); then
        err "WPA passphrase must be 8-63 characters."
        continue
      fi
      break
    done
  fi

  # Country code
  local cur_country="" country_in country
  if have iw; then
    cur_country="$(iw reg get 2>/dev/null | awk -F'country ' '/^country /{print $2; exit}' | cut -d: -f1 | tr -d '[:space:]')"
  fi
  local def_country="${WIFI_COUNTRY:-$cur_country}"
  while true; do
    if [[ -n "$def_country" ]]; then
      read -r -p "Wi-Fi country code (2 letters, e.g. FR; blank to skip) [$def_country]: " country_in || return 1
      country_in="${country_in:-$def_country}"
    else
      read -r -p "Wi-Fi country code (2 letters, e.g. FR; blank to skip): " country_in || return 1
    fi
    country_in="${country_in^^}"
    if [[ -z "$country_in" || "$country_in" =~ ^[A-Z]{2}$ ]]; then
      country="$country_in"
      break
    fi
    err "Country code must be two letters (e.g. FR) or blank."
  done

  # IP configuration
  local old_iface="$WIFI_IFACE" old_mode="$WIFI_MODE" old_addr="$WIFI_ADDR" old_gw="$WIFI_GW" old_dns="$WIFI_DNS"
  echo
  echo "IP configuration for $iface:"
  echo "  1) Static IPv4 (recommended for a Proxmox host)"
  echo "  2) DHCP (IP may change; not ideal for the web UI)"
  local ip_choice ip_default=1
  [[ "$old_mode" == "dhcp" ]] && ip_default=2
  while true; do
    read -r -p "Choice [1-2] (default $ip_default): " ip_choice || return 1
    ip_choice="${ip_choice:-$ip_default}"
    case "$ip_choice" in
      1|2) break ;;
      *) err "Invalid choice." ;;
    esac
  done

  WIFI_MODE=""
  WIFI_ADDR=""; WIFI_GW=""; WIFI_DNS=""
  if [[ "$ip_choice" == "2" ]]; then
    WIFI_MODE="dhcp"
    echo "DHCP selected: $iface will obtain IPv4 address, gateway and DNS from the router."
  else
    WIFI_MODE="static"
    local def_addr="" def_gw="" def_dns="" input="" dns_norm=""
    if [[ "$old_iface" == "$iface" && "$old_mode" == "static" ]]; then
      def_addr="$old_addr"; def_gw="$old_gw"; def_dns="$old_dns"
    fi
    if [[ -z "$def_addr" ]]; then
      local cur_cidr; cur_cidr="$(get_cidr_of "$iface")"
      [[ -n "$cur_cidr" ]] && def_addr="$cur_cidr"
    fi
    prompt_cidr "Static IPv4 address/CIDR" "$def_addr" || return 1
    WIFI_ADDR="$PROMPT_RESULT"
    if [[ -z "$def_gw" ]]; then
      def_gw="$(py_ip suggest_gw "$WIFI_ADDR" 2>/dev/null || true)"
    fi
    while true; do
      prompt_ipv4 "Default gateway" "$def_gw" || return 1
      WIFI_GW="$PROMPT_RESULT"
      if ! py_ip contains "$WIFI_ADDR" "$WIFI_GW" 2>/dev/null; then
        warn "Gateway $WIFI_GW is not inside the subnet of $WIFI_ADDR."
        confirm "Use it anyway?" n || continue
      fi
      break
    done
    if [[ -z "$def_dns" ]]; then
      def_dns="$(current_nameservers)"
      [[ -n "$def_dns" ]] || def_dns="1.1.1.1 9.9.9.9"
    fi
    while true; do
      read -r -p "DNS servers (space separated) [$def_dns]: " input || return 1
      input="${input:-$def_dns}"
      if dns_norm="$(normalize_dns_list "$input")"; then
        WIFI_DNS="$dns_norm"
        break
      fi
      err "Invalid DNS server list. Example: 1.1.1.1 9.9.9.9"
    done
  fi

  # VM bridge question (keep existing settings unless changed)
  local configure_vmbr="no"
  if [[ "${VMBR_ENABLED:-no}" == "yes" ]]; then
    echo
    echo "VM bridge vmbr0/NAT is currently enabled: $VMBR_ADDR (DHCP: $VMBR_DHCP_ENABLED)."
    if confirm "Keep current VM bridge/NAT settings?" y; then
      configure_vmbr="no"
    else
      if confirm "Reconfigure vmbr0/NAT settings now?" y; then
        configure_vmbr="yes"
      else
        VMBR_ENABLED="no"; VMBR_DHCP_ENABLED="no"; VMBR_DHCP_START=""; VMBR_DHCP_END=""
      fi
    fi
  else
    echo
    if confirm "Configure VM bridge vmbr0 with NAT for VMs now?" y; then
      configure_vmbr="yes"
    fi
  fi
  if [[ "$configure_vmbr" == "yes" ]]; then
    if ! prompt_vmbr_settings "$iface"; then return 1; fi
    VMBR_ENABLED="yes"
  fi

  # Check static Wi-Fi vs vmbr subnet overlap (if keeping existing vmbr)
  if [[ "$VMBR_ENABLED" == "yes" && "$WIFI_MODE" == "static" && -n "$WIFI_ADDR" ]]; then
    if py_ip overlap "$WIFI_ADDR" "$VMBR_ADDR"; then
      err "Wi-Fi subnet ($WIFI_ADDR) overlaps vmbr0 subnet ($VMBR_ADDR). Reconfigure vmbr0 with a different subnet."
      return 1
    fi
  fi

  echo
  hr
  echo "${C_BOLD}Summary${C_RESET}"
  echo "  Interface : $iface"
  echo "  SSID      : $ssid"
  echo "  Security  : $security"
  if [[ "$security" != "open" ]]; then echo "  Password  : ********"; fi
  echo "  Country   : ${country:-<unchanged>}"
  echo "  IP mode   : $WIFI_MODE"
  if [[ "$WIFI_MODE" == "static" ]]; then
    echo "  Address   : $WIFI_ADDR"
    echo "  Gateway   : $WIFI_GW"
    echo "  DNS       : $WIFI_DNS"
  fi
  if [[ "$VMBR_ENABLED" == "yes" ]]; then
    echo "  vmbr0     : $VMBR_ADDR (DHCP for VMs: $VMBR_DHCP_ENABLED${VMBR_DHCP_START:+, $VMBR_DHCP_START-$VMBR_DHCP_END})"
  else
    echo "  vmbr0     : disabled"
  fi
  hr
  confirm "Apply this Wi-Fi configuration?" y || return 1

  WIFI_IFACE="$iface"
  WIFI_COUNTRY="$country"
  write_wpa_config "$iface" "$ssid" "$security" "$password" "$country" "$hidden" || { err "Failed to write wpa_supplicant config."; return 1; }
  if ! apply_config_files; then
    err "Failed to apply configuration; previous files were restored."
    return 1
  fi
  sync_dnsmasq_service

  if confirm "Reload networking now to bring up Wi-Fi?" y; then
    warn "If you are connected over SSH through this interface, the connection will drop. Prefer the Proxmox console."
    reload_network
    echo
    echo "Wi-Fi status:"
    ip -br addr show dev "$iface" 2>/dev/null | sed 's/^/  /' || true
    if have wpa_cli; then
      wpa_cli -i "$iface" status 2>/dev/null | sed 's/^/  /' || true
    fi
    echo
    show_connectivity_tests
    local new_ip; new_ip="$(get_ipv4_of "$iface")"
    if [[ -n "$new_ip" ]]; then
      ok "Proxmox web UI should now be reachable at: https://$new_ip:8006"
    fi
  else
    info "Configuration saved. Use 'Reload networking' from the menu (or reboot) to apply it."
  fi
  return 0
}

# -----------------------------------------------------------------------------
# VM bridge & NAT wizard
# -----------------------------------------------------------------------------
configure_vmbr_wizard() {
  title "VM bridge & NAT setup (vmbr0)"
  BACKUP_DIR=""
  if ! ensure_vmbr_tools; then return 1; fi
  load_config
  if [[ -z "$WIFI_IFACE" ]]; then
    warn "No Wi-Fi interface is configured yet. Run the Wi-Fi setup wizard first."
    return 1
  fi
  local uplink_ip; uplink_ip="$(get_ipv4_of "$WIFI_IFACE")"
  echo "Wi-Fi uplink : $WIFI_IFACE ($WIFI_MODE)  IP: ${uplink_ip:-not assigned}"
  echo "vmbr0 state  : $VMBR_ENABLED  Address: ${VMBR_ADDR:-none}  VM DHCP: ${VMBR_DHCP_ENABLED:-no}"
  echo
  echo "Because Wi-Fi (802.11 infrastructure mode) cannot be bridged like Ethernet,"
  echo "vmbr0 is created as an internal bridge (no physical port) and the host"
  echo "routes + NATs VM traffic through the Wi-Fi uplink."
  echo

  if [[ "$VMBR_ENABLED" == "yes" ]]; then
    echo "  1) Reconfigure vmbr0 / NAT / VM DHCP"
    echo "  2) Disable vmbr0 / NAT (remove bridge and VM DHCP/DNS config)"
    echo "  0) Cancel"
    local c
    read -r -p "Choice [1-2/0]: " c || return 1
    case "$c" in
      1)
        prompt_vmbr_settings "$WIFI_IFACE" || return 1
        VMBR_ENABLED="yes"
        ;;
      2)
        confirm "Disable vmbr0 NAT bridge and VM DHCP/DNS?" n || return 1
        VMBR_ENABLED="no"; VMBR_DHCP_ENABLED="no"; VMBR_DHCP_START=""; VMBR_DHCP_END=""
        ;;
      *) return 0 ;;
    esac
  else
    confirm "Enable vmbr0 NAT bridge for VMs?" y || return 0
    prompt_vmbr_settings "$WIFI_IFACE" || return 1
    VMBR_ENABLED="yes"
  fi

  if ! apply_config_files; then
    err "Failed to apply configuration; previous files were restored."
    return 1
  fi
  sync_dnsmasq_service
  if [[ "$VMBR_ENABLED" != "yes" ]]; then
    /usr/local/sbin/pve-wifi-nat remove 2>/dev/null || true
    info "vmbr0/NAT disabled."
  fi
  if confirm "Reload networking now to apply vmbr0/NAT changes?" y; then
    warn "Networking will reload; SSH may drop briefly."
    reload_network
    if [[ "$VMBR_ENABLED" == "yes" ]]; then
      /usr/local/sbin/pve-wifi-nat apply 2>/dev/null || true
      ok "NAT rules applied."
      echo "Attach a VM NIC to bridge 'vmbr0' (Proxmox UI: VM -> Hardware -> Network Device)."
      if [[ "$VMBR_DHCP_ENABLED" == "yes" ]]; then
        echo "VMs will get DHCP addresses in $VMBR_DHCP_START - $VMBR_DHCP_END, gateway/DNS $(py_ip ip "$VMBR_ADDR")."
      else
        echo "Configure VMs statically in the $(py_ip network "$VMBR_ADDR") subnet with gateway $(py_ip ip "$VMBR_ADDR")."
      fi
    fi
  else
    info "Configuration saved. Use 'Reload networking' from the menu or reboot to apply."
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Port forwarding
# -----------------------------------------------------------------------------
port_forward_menu() {
  title "Port forwarding (DNAT) to VMs"
  load_config
  if [[ "$VMBR_ENABLED" != "yes" || -z "$WIFI_IFACE" ]]; then
    warn "Configure the Wi-Fi uplink and vmbr0 NAT bridge first."
    return 1
  fi
  [[ -f "$FORWARDS_FILE" ]] || printf '# proto|external_port|vm_ip|internal_port|comment\n' > "$FORWARDS_FILE"
  while true; do
    echo "Wi-Fi IP: $(get_ipv4_of "$WIFI_IFACE")  ->  vmbr0: $(py_ip ip "$VMBR_ADDR")"
    echo "Current port forwards:"
    local -a lines=()
    local line n=1
    mapfile -t lines < <(grep -vE '^[[:space:]]*(#|$)' "$FORWARDS_FILE" 2>/dev/null || true)
    if [[ ${#lines[@]} -eq 0 ]]; then
      echo "  (none)"
    else
      for line in "${lines[@]}"; do
        IFS='|' read -r proto extport destip intport comment <<< "$line"
        printf '  %d) %-3s  %-5s -> %-15s:%-5s  %s\n' "$n" "${proto// /}" "${extport// /}" "${destip// /}" "${intport// /}" "${comment:-}"
        ((n++))
      done
    fi
    echo
    echo "  1) Add port forward"
    echo "  2) Delete port forward"
    echo "  3) Show iptables NAT/forward rules"
    echo "  0) Back"
    local choice
    read -r -p "Choice: " choice || return 0
    case "$choice" in
      1)
        if [[ -r /var/lib/misc/dnsmasq.leases ]]; then
          echo "Current dnsmasq leases (MAC IP hostname):"
          awk '{printf "  %s  %-15s  %s\n", $2, $3, $4}' /var/lib/misc/dnsmasq.leases 2>/dev/null | sed 's/^/ /' || true
        fi
        local proto="" extport="" destip="" intport="" comment=""
        while true; do
          read -r -p "Protocol [tcp/udp] (default tcp): " proto || return 1
          proto="${proto:-tcp}"; proto="${proto,,}"
          [[ "$proto" == "tcp" || "$proto" == "udp" ]] && break
          err "Protocol must be tcp or udp."
        done
        while true; do
          read -r -p "External port on Wi-Fi IP (1-65535): " extport || return 1
          [[ "$extport" =~ ^[0-9]+$ ]] && (( extport >= 1 && extport <= 65535 )) && break
          err "Invalid port."
        done
        if grep -qE "^[[:space:]]*${proto}[[:space:]]*\|[[:space:]]*${extport}[[:space:]]*\|" "$FORWARDS_FILE" 2>/dev/null; then
          err "A $proto forward for external port $extport already exists."
          continue
        fi
        while true; do
          prompt_ipv4 "Destination VM IPv4 address" "" || return 1
          destip="$PROMPT_RESULT"
          if ! py_ip contains "$VMBR_ADDR" "$destip" 2>/dev/null; then
            err "$destip is not inside the vmbr0 subnet $(py_ip network "$VMBR_ADDR")."
            continue
          fi
          if [[ "$destip" == "$(py_ip ip "$VMBR_ADDR")" ]]; then
            err "Destination cannot be the vmbr0 host IP."
            continue
          fi
          break
        done
        read -r -p "Internal port on $destip [$extport]: " intport || true
        intport="${intport:-$extport}"
        if ! [[ "$intport" =~ ^[0-9]+$ ]] || (( intport < 1 || intport > 65535 )); then
          err "Invalid internal port."; continue
        fi
        read -r -p "Comment (optional): " comment || true
        comment="${comment//|/}"; comment="${comment//#/}"
        BACKUP_DIR=""
        backup_file "$FORWARDS_FILE"
        printf '%s|%s|%s|%s|%s\n' "$proto" "$extport" "$destip" "$intport" "$comment" >> "$FORWARDS_FILE"
        log_action "Added port forward: $proto $extport -> $destip:$intport"
        if /usr/local/sbin/pve-wifi-nat apply 2>&1; then
          ok "Port forward added and applied."
        else
          warn "Port forward saved, but applying NAT rules reported errors."
        fi
        ;;
      2)
        if [[ ${#lines[@]} -eq 0 ]]; then info "No forwards to delete."; continue; fi
        local del
        read -r -p "Delete which number? (0 to cancel): " del || continue
        if [[ "$del" =~ ^[0-9]+$ ]] && (( del >= 1 && del <= ${#lines[@]} )); then
          local target="${lines[$((del-1))]}"
          BACKUP_DIR=""
          backup_file "$FORWARDS_FILE"
          local tmp; tmp="$(mktemp)"
          grep -vxF "$target" "$FORWARDS_FILE" > "$tmp" || true
          cat "$tmp" > "$FORWARDS_FILE"; rm -f "$tmp"
          log_action "Deleted port forward: $target"
          /usr/local/sbin/pve-wifi-nat apply 2>/dev/null || true
          ok "Port forward deleted."
        fi
        ;;
      3)
        /usr/local/sbin/pve-wifi-nat status 2>&1 || true
        pause
        ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# DNS & hosts
# -----------------------------------------------------------------------------
update_hosts_ip() {
  local ip="$1"
  local short fqdn tmp
  short="$(hostname -s 2>/dev/null || hostname)"
  fqdn="$(hostname -f 2>/dev/null || hostname)"
  backup_file /etc/hosts
  tmp="$(mktemp)"
  awk -v ip="$ip" -v short="$short" -v fqdn="$fqdn" '
    BEGIN { done=0 }
    /^[[:space:]]*#/ { print; next }
    NF >= 2 {
      found = 0
      for (i = 2; i <= NF; i++) {
        if ($i == short || $i == fqdn) { found = 1; break }
      }
      if (found) {
        if (!done) { print ip "\t" fqdn (fqdn != short ? " " short : ""); done=1 }
        next
      }
    }
    { print }
    END { if (!done) print ip "\t" fqdn (fqdn != short ? " " short : "") }
  ' /etc/hosts > "$tmp" && cat "$tmp" > /etc/hosts
  rm -f "$tmp"
  log_action "Updated /etc/hosts mapping for $short -> $ip"
}

dns_hosts_menu() {
  load_config
  while true; do
    title "DNS and /etc/hosts settings"
    echo "Hostname : $(hostname -f 2>/dev/null || hostname)"
    echo "/etc/resolv.conf:"
    sed 's/^/  /' /etc/resolv.conf 2>/dev/null || true
    echo "/etc/hosts:"
    sed 's/^/  /' /etc/hosts 2>/dev/null || true
    echo
    echo "  1) Set DNS servers"
    echo "  2) Update hostname -> IP mapping in /etc/hosts"
    echo "  3) Test name resolution"
    echo "  0) Back"
    local c
    read -r -p "Choice: " c || return 0
    case "$c" in
      1)
        local def input dns_norm
        def="${WIFI_DNS:-$(current_nameservers)}"
        [[ -n "$def" ]] || def="1.1.1.1 9.9.9.9"
        while true; do
          read -r -p "DNS servers (space separated) [$def]: " input || break
          input="${input:-$def}"
          if dns_norm="$(normalize_dns_list "$input")"; then break; fi
          err "Invalid DNS server list. Example: 1.1.1.1 9.9.9.9"
        done
        [[ -n "${dns_norm:-}" ]] || continue
        BACKUP_DIR=""
        backup_file /etc/resolv.conf
        {
          echo "# Generated by proxmox-laptop-setup"
          for ns in $dns_norm; do echo "nameserver $ns"; done
        } > /etc/resolv.conf
        WIFI_DNS="$dns_norm"
        if [[ -n "$WIFI_IFACE" || -f "$PVE_WIFI_CONF" ]]; then
          write_pve_wifi_conf
          write_dnsmasq_config
          sync_dnsmasq_service
          info "WIFI_DNS saved to $PVE_WIFI_CONF (applied on next network reload)."
          if [[ "$WIFI_MODE" == "dhcp" ]]; then
            warn "In DHCP mode the DHCP client may overwrite /etc/resolv.conf on lease renewal; use static IP for a permanent DNS setting."
          fi
        fi
        ok "DNS servers updated."
        pause
        ;;
      2)
        local def_ip ip
        def_ip="$(get_ipv4_of "$WIFI_IFACE")"
        prompt_ipv4 "IPv4 address to map to $(hostname -s)" "$def_ip" || continue
        ip="$PROMPT_RESULT"
        BACKUP_DIR=""
        update_hosts_ip "$ip"
        ok "/etc/hosts updated."
        pause
        ;;
      3)
        echo "Resolving hostname $(hostname -f 2>/dev/null || hostname):"
        getent hosts "$(hostname -s)" || warn "Hostname did not resolve via /etc/hosts."
        echo "Resolving deb.debian.org:"
        getent hosts deb.debian.org || warn "DNS resolution failed."
        pause
        ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Status and diagnostics
# -----------------------------------------------------------------------------
show_connectivity_tests() {
  echo "${C_BOLD}Connectivity tests${C_RESET}"
  local gw
  gw="$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')"
  echo "  Default route: $(ip route show default 2>/dev/null | head -n1 || echo none)"
  if [[ -n "$gw" ]]; then
    if ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then
      ok "Gateway $gw is reachable"
    else
      warn "Gateway $gw did not respond to ping"
    fi
  else
    warn "No default gateway configured"
  fi
  if ping -c 2 -W 2 1.1.1.1 >/dev/null 2>&1; then
    ok "Internet IP 1.1.1.1 is reachable"
  else
    warn "Could not ping 1.1.1.1 (ICMP may be blocked, or no internet)"
  fi
  if getent hosts deb.debian.org >/dev/null 2>&1; then
    ok "DNS resolution works (deb.debian.org)"
  else
    warn "DNS resolution failed (deb.debian.org)"
  fi
  if have wget; then
    if wget -q --spider --timeout=8 --tries=1 http://deb.debian.org/debian/ >/dev/null 2>&1; then
      ok "HTTP connectivity works (deb.debian.org)"
    else
      warn "HTTP check to deb.debian.org failed"
    fi
  fi
}

show_firewall_hint() {
  local enabled=no
  if [[ -f /etc/pve/firewall/cluster.fw ]] && grep -qE '^[[:space:]]*enable:[[:space:]]*1' /etc/pve/firewall/cluster.fw 2>/dev/null; then
    enabled=yes
  fi
  if have pve-firewall; then
    local st; st="$(pve-firewall status 2>/dev/null | head -n 1 || true)"
    [[ -n "$st" ]] && echo "  pve-firewall: $st"
  fi
  if [[ "$enabled" == "yes" ]]; then
    warn "Proxmox firewall appears enabled in /etc/pve/firewall/cluster.fw."
    warn "If VMs have no internet, allow forwarding between vmbr0 and your Wi-Fi interface in the Proxmox firewall, or disable the firewall."
  fi
}

show_status_brief() {
  local ip="" vmbr="${VMBR_ENABLED:-no}"
  [[ -n "$WIFI_IFACE" ]] && ip="$(get_ipv4_of "$WIFI_IFACE")"
  if [[ "$vmbr" == "yes" ]]; then vmbr="yes (${VMBR_ADDR:-?})"; fi
  printf 'Host: %s | Proxmox: %s | Wi-Fi: %s%s | vmbr0/NAT: %s\n' \
    "$(hostname -s 2>/dev/null || hostname)" \
    "${PVE_VERSION:-unknown}" \
    "${WIFI_IFACE:-none}" \
    "${ip:+ ($ip)}" \
    "$vmbr"
}

show_status() {
  load_config
  title "System status"
  echo "Hostname     : $(hostname -f 2>/dev/null || hostname)"
  echo "Kernel       : $(uname -r)"
  echo "Proxmox      : ${PVE_VERSION:-not detected (not running on Proxmox VE?)}"
  echo "Script       : $SCRIPT_PATH (v$SCRIPT_VERSION)"
  echo
  echo "${C_BOLD}IPv4 addresses${C_RESET}"
  ip -br -4 addr show 2>/dev/null | sed 's/^/  /' || true
  echo
  echo "${C_BOLD}Routes${C_RESET}"
  ip route show 2>/dev/null | sed 's/^/  /' || true
  echo
  echo "${C_BOLD}DNS${C_RESET}"
  grep -E '^[[:space:]]*nameserver' /etc/resolv.conf 2>/dev/null | sed 's/^/  /' || echo "  (none)"
  echo
  echo "${C_BOLD}Wi-Fi configuration${C_RESET}"
  if [[ -f "$PVE_WIFI_CONF" ]]; then
    echo "  Interface : ${WIFI_IFACE:-none}  mode=${WIFI_MODE:-none}"
    if [[ "$WIFI_MODE" == "static" ]]; then
      echo "  Address   : $WIFI_ADDR  gateway=$WIFI_GW  dns=$WIFI_DNS"
    fi
    echo "  Country   : ${WIFI_COUNTRY:-unset}"
    echo "  vmbr0     : $VMBR_ENABLED  address=$VMBR_ADDR  VM DHCP=$VMBR_DHCP_ENABLED"
  else
    echo "  Not configured yet (run the Wi-Fi setup wizard)."
  fi
  echo
  echo "${C_BOLD}Wireless interfaces${C_RESET}"
  local -a ifaces=()
  mapfile -t ifaces < <(detect_wifi_ifaces)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    echo "  (none detected)"
  else
    local d
    for d in "${ifaces[@]}"; do
      wifi_iface_info "$d"
    done
  fi
  if have rfkill; then
    echo "  rfkill:"
    rfkill list 2>/dev/null | sed 's/^/    /' || true
  fi
  if [[ -n "$WIFI_IFACE" ]] && have iw; then
    echo "  iw link $WIFI_IFACE:"
    iw dev "$WIFI_IFACE" link 2>/dev/null | sed 's/^/    /' || true
  fi
  if [[ -n "$WIFI_IFACE" ]] && have wpa_cli; then
    echo "  wpa_cli status:"
    wpa_cli -i "$WIFI_IFACE" status 2>/dev/null | grep -E '^(wpa_state|ssid|ip_address|key_mgmt|freq)=' | sed 's/^/    /' || true
  fi
  echo
  echo "${C_BOLD}Services${C_RESET}"
  local svc st
  for svc in networking pveproxy pvedaemon pve-cluster dnsmasq tlp thermald; do
    if have systemctl; then
      st="$(systemctl is-active "$svc" 2>/dev/null || true)"
      printf '  %-12s %s\n' "$svc" "${st:-unknown}"
    fi
  done
  echo
  if [[ -f "$LOGIND_DROPIN" ]] && grep -q '^HandleLidSwitch=ignore' "$LOGIND_DROPIN" 2>/dev/null; then
    echo "  Lid close : ignored (laptop stays awake when lid is closed)"
  else
    echo "  Lid close : systemd-logind default (closes lid -> suspend)"
  fi
  show_firewall_hint
  local ip; ip="$(get_ipv4_of "$WIFI_IFACE")"
  if [[ -n "$ip" ]]; then
    echo "  Proxmox web UI: ${C_BOLD}https://$ip:8006${C_RESET}"
  fi
}

show_network_details() {
  echo "== ip -br addr"; ip -br addr 2>/dev/null || true
  echo "== ip route"; ip route 2>/dev/null || true
  echo "== ip rule"; ip rule 2>/dev/null || true
  if have iw; then
    echo "== iw dev"; iw dev 2>/dev/null || true
    echo "== iw reg get"; iw reg get 2>/dev/null || true
  fi
  if [[ -n "$WIFI_IFACE" ]]; then
    if have wpa_cli; then
      echo "== wpa_cli status"; wpa_cli -i "$WIFI_IFACE" status 2>/dev/null || true
      echo "== wpa_cli scan_results (top)"; wpa_cli -i "$WIFI_IFACE" scan_results 2>/dev/null | head -n 15 || true
    fi
    if have iwconfig; then echo "== iwconfig"; iwconfig "$WIFI_IFACE" 2>/dev/null || true; fi
    if have iw; then echo "== iw dev $WIFI_IFACE get power_save"; iw dev "$WIFI_IFACE" get power_save 2>/dev/null || true; fi
  fi
  if have rfkill; then echo "== rfkill list"; rfkill list 2>/dev/null || true; fi
}

show_bridge_nat_state() {
  echo "== links"
  ip -br link show vmbr0 2>/dev/null || echo "vmbr0 not present"
  ip -br -4 addr show vmbr0 2>/dev/null || true
  if have bridge; then
    echo "== bridge link"; bridge link show master vmbr0 2>/dev/null || true
  fi
  echo "== IPv4 forwarding: $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)"
  if have iptables; then
    echo "== NAT / forward rules"
    /usr/local/sbin/pve-wifi-nat status 2>&1 || true
  fi
  if have dnsmasq && [[ -f "$DNSMASQ_CONF" ]]; then
    echo "== dnsmasq config ($DNSMASQ_CONF)"
    sed 's/^/  /' "$DNSMASQ_CONF"
    echo "== dnsmasq status"
    if have systemctl; then
      systemctl status dnsmasq --no-pager -l 2>&1 | head -n 12 || true
    fi
  fi
  if [[ -r /var/lib/misc/dnsmasq.leases ]]; then
    echo "== dnsmasq leases"
    sed 's/^/  /' /var/lib/misc/dnsmasq.leases 2>/dev/null || true
  fi
  echo "== Proxmox firewall"
  show_firewall_hint
}

diagnostics_menu() {
  load_config
  while true; do
    title "Network diagnostics"
    echo "  1) Connectivity tests (gateway, internet, DNS, HTTP)"
    echo "  2) Full network state (ip, iw, wpa_cli, rfkill, regulatory)"
    echo "  3) Wi-Fi driver & firmware messages"
    echo "  4) Bridge / NAT / dnsmasq / firewall state"
    echo "  5) Proxmox services & web UI check"
    echo "  0) Back"
    local c
    read -r -p "Choice: " c || return 0
    case "$c" in
      1) show_connectivity_tests; pause ;;
      2) show_network_details; pause ;;
      3) show_wifi_hardware_hints; pause ;;
      4) show_bridge_nat_state; pause ;;
      5)
        echo "== pveversion"; pveversion 2>/dev/null || echo "pveversion not found"
        echo "== services"
        if have systemctl; then
          systemctl is-active pveproxy pvedaemon pve-cluster pve-firewall 2>/dev/null || true
        fi
        echo "== port 8006"
        (ss -ltnp 2>/dev/null || netstat -ltnp 2>/dev/null) | grep ':8006' || echo "port 8006 not listening"
        local ip; ip="$(get_ipv4_of "$WIFI_IFACE")"
        [[ -n "$ip" ]] && echo "Web UI: https://$ip:8006"
        pause
        ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Lid close & sleep behavior
# -----------------------------------------------------------------------------
lid_sleep_status() {
  echo "Lid switch and sleep settings:"
  local f line key found=0
  for f in /etc/systemd/logind.conf "$LOGIND_DROPIN_DIR"/*.conf; do
    [[ -f "$f" ]] || continue
    while IFS= read -r line; do
      [[ "$line" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
      if [[ "$line" =~ ^[[:space:]]*(HandleLidSwitch|HandleLidSwitchExternalPower|HandleLidSwitchDocked|IdleAction)[[:space:]]*= ]]; then
        key="${line%%=*}"
        key="${key#"${key%%[![:space:]]*}"}"
        printf '  %-52s %s\n' "$(basename "$f"): $key" "${line#*=}"
        found=1
      fi
    done < "$f"
  done
  if [[ $found -eq 0 ]]; then
    echo "  (no explicit lid/idle settings; systemd-logind defaults apply: lid close suspends)"
  fi
  if [[ -f "$LOGIND_DROPIN" ]]; then
    echo "  Managed drop-in : $LOGIND_DROPIN (present)"
  else
    echo "  Managed drop-in : $LOGIND_DROPIN (not present)"
  fi
  if have systemctl; then
    local t st
    echo "Sleep targets:"
    for t in "${SLEEP_TARGETS[@]}"; do
      st="$(systemctl is-enabled "$t" 2>/dev/null || true)"
      printf '  %-28s %s\n' "$t" "${st:-unknown}"
    done
  fi
  local l
  for l in /proc/acpi/button/lid/*/state; do
    [[ -r "$l" ]] || continue
    echo "  Lid state: $(cat "$l" 2>/dev/null || echo unknown)"
  done
}

enable_lid_ignore() {
  BACKUP_DIR=""
  mkdir -p "$LOGIND_DROPIN_DIR" || { err "Cannot create $LOGIND_DROPIN_DIR"; return 1; }
  backup_file "$LOGIND_DROPIN"
  local tmp; tmp="$(mktemp)" || return 1
  {
    echo "# Managed by proxmox-laptop-setup"
    echo "# Keep the Proxmox laptop awake when the lid is closed."
    echo "[Login]"
    echo "HandleLidSwitch=ignore"
    echo "HandleLidSwitchExternalPower=ignore"
    echo "HandleLidSwitchDocked=ignore"
  } > "$tmp"
  if ! install -m 644 -o root -g root "$tmp" "$LOGIND_DROPIN"; then
    rm -f "$tmp"
    err "Failed to write $LOGIND_DROPIN"
    return 1
  fi
  rm -f "$tmp"
  log_action "Wrote $LOGIND_DROPIN (ignore lid switch)"
  echo "Wrote $LOGIND_DROPIN"
  if have systemctl; then
    local t st failed=0
    for t in "${SLEEP_TARGETS[@]}"; do
      st="$(systemctl is-enabled "$t" 2>/dev/null || true)"
      if [[ "$st" != "masked" ]]; then
        systemctl mask "$t" >/dev/null 2>&1 || failed=$((failed+1))
      fi
    done
    if [[ $failed -eq 0 ]]; then
      ok "Sleep/suspend targets are masked."
    else
      warn "Could not mask $failed sleep target(s); lid-close handling via systemd-logind is still configured."
    fi
    if systemctl kill -s HUP --kill-whom=main systemd-logind >/dev/null 2>&1 || systemctl restart systemd-logind >/dev/null 2>&1; then
      ok "systemd-logind reloaded; the new lid setting is active."
    else
      warn "Could not reload systemd-logind; the setting will apply after a reboot."
    fi
  else
    warn "systemd/systemctl not available; the lid setting will apply on next boot."
  fi
  BACKUP_DIR=""
  ok "Lid-close sleep is disabled: closing the lid will no longer suspend the laptop."
  return 0
}

disable_lid_ignore() {
  BACKUP_DIR=""
  if [[ -f "$LOGIND_DROPIN" ]]; then
    backup_file "$LOGIND_DROPIN"
    rm -f "$LOGIND_DROPIN"
    log_action "Removed $LOGIND_DROPIN"
    echo "Removed $LOGIND_DROPIN"
  else
    info "$LOGIND_DROPIN is not present."
  fi
  if have systemctl; then
    local t st
    for t in "${SLEEP_TARGETS[@]}"; do
      st="$(systemctl is-enabled "$t" 2>/dev/null || true)"
      if [[ "$st" == "masked" ]]; then
        systemctl unmask "$t" >/dev/null 2>&1 || true
      fi
    done
    if systemctl kill -s HUP --kill-whom=main systemd-logind >/dev/null 2>&1 || systemctl restart systemd-logind >/dev/null 2>&1; then
      ok "systemd-logind reloaded."
    else
      warn "Could not reload systemd-logind; the change will apply after a reboot."
    fi
  fi
  BACKUP_DIR=""
  ok "Default lid/sleep behavior restored (sleep targets unmasked, logind defaults apply)."
  log_action "Restored default lid/sleep behavior"
  return 0
}

lid_sleep_menu() {
  while true; do
    title "Lid close & sleep settings"
    lid_sleep_status
    echo
    echo "  1) Prevent sleep when the lid is closed (recommended for a Proxmox laptop)"
    echo "  2) Restore default lid/sleep behavior"
    echo "  0) Back"
    local c
    read -r -p "Choice: " c || return 0
    case "$c" in
      1)
        confirm "Keep the laptop awake when the lid is closed (ignore lid switch + mask sleep targets)?" y || continue
        enable_lid_ignore
        pause
        ;;
      2)
        confirm "Restore default lid/sleep behavior (closing the lid will suspend again)?" n || continue
        disable_lid_ignore
        pause
        ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Laptop tools
# -----------------------------------------------------------------------------
show_battery() {
  if have acpi; then acpi -b 2>/dev/null | sed 's/^/  /' || true; fi
  local b
  for b in /sys/class/power_supply/BAT*; do
    [[ -d "$b" ]] || continue
    local name capacity status
    name="$(basename "$b")"
    capacity="$(cat "$b/capacity" 2>/dev/null || echo "?")"
    status="$(cat "$b/status" 2>/dev/null || echo "?")"
    echo "  $name: ${capacity}% ($status)"
  done
}

laptop_menu() {
  load_config
  while true; do
    title "Laptop tools (battery, thermal, power, hardware)"
    echo "  1) Laptop overview (inxi, battery, sensors, TLP, cpupower)"
    echo "  2) Enable/start TLP power management"
    echo "  3) Disable/stop TLP"
    echo "  4) Enable/start thermald"
    echo "  5) Disable/stop thermald"
    echo "  6) Show sensors / run sensors-detect"
    echo "  7) CPU frequency / governor info"
    echo "  8) Run powertop report (5 seconds)"
    echo "  9) Hardware info (network, USB, lspci, lshw, hwinfo)"
    echo " 10) Wi-Fi power save status / disable power save"
    echo " 11) Lid close & sleep settings (stay awake with lid closed)"
    echo "  0) Back"
    local c
    read -r -p "Choice: " c || return 0
    case "$c" in
      1)
        echo "${C_BOLD}== Battery${C_RESET}"; show_battery
        echo "${C_BOLD}== Temperatures${C_RESET}"
        if have sensors; then sensors 2>/dev/null | sed 's/^/  /' || true; else echo "  lm-sensors not installed"; fi
        echo "${C_BOLD}== Services${C_RESET}"
        local s
        for s in tlp thermald; do
          if have systemctl; then
            printf '  %-10s %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || echo unknown)"
          else
            printf '  %-10s %s\n' "$s" "unknown"
          fi
        done
        if have tlp-stat; then echo "${C_BOLD}== TLP status${C_RESET}"; tlp-stat -s 2>/dev/null | sed 's/^/  /' | head -n 30 || true; fi
        if have cpupower; then echo "${C_BOLD}== cpupower${C_RESET}"; cpupower frequency-info 2>/dev/null | sed 's/^/  /' | head -n 25 || true; fi
        if have inxi; then echo "${C_BOLD}== inxi -Fxxxz${C_RESET}"; inxi -Fxxxz -c0 2>/dev/null | sed 's/^/  /' || true; fi
        pause
        ;;
      2)
        have systemctl || continue
        if systemctl list-unit-files tlp.service >/dev/null 2>&1 && systemctl cat tlp.service >/dev/null 2>&1; then
          systemctl enable --now tlp && ok "TLP enabled and started." || err "Failed to enable/start TLP."
          systemctl --no-pager status tlp 2>&1 | head -n 12 || true
        else
          warn "tlp.service not found. Install the offline packages first."
        fi
        pause
        ;;
      3)
        if have systemctl; then
          systemctl disable --now tlp 2>/dev/null && ok "TLP disabled and stopped." || warn "TLP was not running or not installed."
        else
          warn "systemctl not available."
        fi
        pause
        ;;
      4)
        if have systemctl && systemctl cat thermald.service >/dev/null 2>&1; then
          systemctl enable --now thermald && ok "thermald enabled and started." || err "Failed to enable/start thermald."
          systemctl --no-pager status thermald 2>&1 | head -n 12 || true
        else
          warn "thermald.service not found. Install the offline packages first."
        fi
        pause
        ;;
      5)
        if have systemctl; then
          systemctl disable --now thermald 2>/dev/null && ok "thermald disabled and stopped." || warn "thermald was not running or not installed."
        else
          warn "systemctl not available."
        fi
        pause
        ;;
      6)
        if have sensors; then
          sensors 2>/dev/null | sed 's/^/  /' || true
          if have sensors-detect && confirm "Run sensors-detect now (interactive)?" n; then
            sensors-detect || true
          fi
        else
          warn "lm-sensors is not installed."
        fi
        pause
        ;;
      7)
        if have cpupower; then
          cpupower frequency-info 2>/dev/null | sed 's/^/  /' || true
          echo "Current governors:"
          cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null | sort | uniq -c | sed 's/^/  /' || true
        else
          warn "cpupower is not installed."
        fi
        pause
        ;;
      8)
        if have powertop; then
          info "Running powertop measurement for 5 seconds..."
          if powertop --time=5 --html=/var/log/powertop.html >/dev/null 2>&1; then
            ok "Report saved to /var/log/powertop.html"
          else
            warn "powertop report failed (some systems restrict MSR access)."
          fi
        else
          warn "powertop is not installed."
        fi
        pause
        ;;
      9)
        echo "== PCI network devices"
        if have lspci; then lspci -nnk 2>/dev/null | grep -iA3 -E 'network|wireless' | sed 's/^/  /' || true; fi
        echo "== USB devices"
        if have lsusb; then lsusb 2>/dev/null | sed 's/^/  /' || true; fi
        if have hwinfo; then echo "== hwinfo (network)"; hwinfo --wlan --netcard 2>/dev/null | head -n 80 | sed 's/^/  /' || true; fi
        if have lshw; then echo "== lshw -short"; lshw -short 2>/dev/null | head -n 60 | sed 's/^/  /' || true; fi
        pause
        ;;
      10)
        if [[ -z "$WIFI_IFACE" ]]; then warn "No Wi-Fi interface configured."; pause; continue; fi
        if have iw; then
          echo "Current power save: $(iw dev "$WIFI_IFACE" get power_save 2>/dev/null || echo unknown)"
          if confirm "Disable Wi-Fi power saving on $WIFI_IFACE now? (the managed network config already applies this on every reload)" y; then
            iw dev "$WIFI_IFACE" set power_save off 2>/dev/null && ok "Power save disabled." || warn "Could not change power save."
          fi
        fi
        pause
        ;;
      11) lid_sleep_menu ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Logs and backups
# -----------------------------------------------------------------------------
restore_backup_menu() {
  local -a dirs=()
  mapfile -t dirs < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r)
  if [[ ${#dirs[@]} -eq 0 ]]; then
    info "No backups found in $BACKUP_ROOT."
    return 0
  fi
  echo "Available backups:"
  local i=1 d
  for d in "${dirs[@]}"; do
    echo "  $i) $(basename "$d")  ($(wc -l < "$d/FILES" 2>/dev/null || echo 0) files)"
    ((i++))
  done
  local sel
  read -r -p "Restore which backup? (0 to cancel): " sel || return 0
  if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#dirs[@]} )); then return 0; fi
  local dir="${dirs[$((sel-1))]}"
  echo "Files in backup:"
  cat "$dir/FILES" 2>/dev/null | sed 's/^/  /'
  confirm "Restore these files to their original locations?" n || return 0
  local f rel
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    rel="${f#/}"
    if [[ -e "$dir/$rel" ]]; then
      mkdir -p "$(dirname "$f")"
      cp -a "$dir/$rel" "$f"
      echo "  restored $f"
    fi
  done < "$dir/FILES"
  ok "Backup restored. Reload networking or reboot to apply."
  log_action "Restored backup $dir"
  if confirm "Reload networking now?" n; then
    reload_network
  fi
}

logs_backups_menu() {
  load_config
  while true; do
    title "Logs, configuration and backups"
    echo "  1) Show Wi-Fi / wpa_supplicant log"
    echo "  2) Show networking service logs"
    echo "  3) Show dnsmasq logs"
    echo "  4) Show recent kernel messages"
    echo "  5) Show setup log"
    echo "  6) Show current configuration files"
    echo "  7) List backups"
    echo "  8) Restore a backup"
    echo "  0) Back"
    local c
    read -r -p "Choice: " c || return 0
    case "$c" in
      1)
        if [[ -n "$WIFI_IFACE" && -f "/var/log/wpa_supplicant-$WIFI_IFACE.log" ]]; then
          tail -n 80 "/var/log/wpa_supplicant-$WIFI_IFACE.log" | sed 's/^/  /'
        else
          info "No wpa_supplicant log found (${WIFI_IFACE:-no interface})."
        fi
        pause
        ;;
      2) journalctl -u networking -n 80 --no-pager 2>/dev/null || true; pause ;;
      3) journalctl -u dnsmasq -n 80 --no-pager 2>/dev/null || true; pause ;;
      4) dmesg 2>/dev/null | tail -n 80 || true; pause ;;
      5) tail -n 120 "$LOG_FILE" 2>/dev/null || echo "No setup log yet."; pause ;;
      6)
        echo "== $PVE_WIFI_CONF"; sed 's/^/  /' "$PVE_WIFI_CONF" 2>/dev/null || true
        echo "== $INTERFACES_FILE"; sed 's/^/  /' "$INTERFACES_FILE" 2>/dev/null || true
        if [[ -n "$WIFI_IFACE" && -f "$WPA_DIR/wpa_supplicant-$WIFI_IFACE.conf" ]]; then
          echo "== $WPA_DIR/wpa_supplicant-$WIFI_IFACE.conf (PSK masked)"
          sed -E 's/(psk=")[^"]*/\1***/; s/(psk=)[0-9a-fA-F]{64}/\1***/' "$WPA_DIR/wpa_supplicant-$WIFI_IFACE.conf" | sed 's/^/  /'
        fi
        echo "== $FORWARDS_FILE"; sed 's/^/  /' "$FORWARDS_FILE" 2>/dev/null || true
        pause
        ;;
      7)
        find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r | sed 's/^/  /' || true
        pause
        ;;
      8) restore_backup_menu; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# Reload network menu / toolkit install / reboot
# -----------------------------------------------------------------------------
reload_network_menu() {
  title "Restart / reload networking"
  load_config
  show_status_brief
  echo
  warn "Reloading networking applies /etc/network/interfaces changes and restarts Wi-Fi."
  warn "If you are connected over SSH on this Wi-Fi interface, your session will disconnect."
  if confirm "Reload networking now?" y; then
    reload_network
    if [[ -n "$WIFI_IFACE" ]]; then
      echo
      ip -br addr show dev "$WIFI_IFACE" 2>/dev/null | sed 's/^/  /' || true
    fi
    show_connectivity_tests
  fi
}

install_toolkit() {
  title "Install this toolkit on the system"
  install -d -m 755 "$TOOLKIT_SHARE_DIR"
  if [[ "$SCRIPT_PATH" != "/usr/local/sbin/proxmox-laptop-setup" ]]; then
    install -m 755 "$SCRIPT_PATH" /usr/local/sbin/proxmox-laptop-setup && ok "Installed /usr/local/sbin/proxmox-laptop-setup"
  else
    info "Script is already running from /usr/local/sbin/proxmox-laptop-setup"
  fi
  local pdir
  if pdir="$(resolve_pkg_dir)"; then
    if [[ "$(readlink -f "$pdir")" != "$(readlink -f "$TOOLKIT_SHARE_DIR/packages" 2>/dev/null || echo x)" ]]; then
      rm -rf "$TOOLKIT_SHARE_DIR/packages"
      cp -a "$pdir" "$TOOLKIT_SHARE_DIR/packages" && ok "Copied offline packages to $TOOLKIT_SHARE_DIR/packages"
    else
      info "Packages already stored in $TOOLKIT_SHARE_DIR/packages"
    fi
  fi
  info "You can now run 'proxmox-laptop-setup' as root on this Proxmox host without the USB drive."
}

reboot_menu() {
  warn "The system will reboot. Make sure your Wi-Fi configuration is applied/reloaded first."
  if confirm "Reboot now?" n; then
    log_action "User requested reboot"
    reboot
  fi
}

guided_setup() {
  title "Guided setup"
  echo "This guided flow will:"
  echo "  1) Install the offline packages from the USB bundle"
  echo "  2) Run the Wi-Fi setup wizard"
  echo "  3) Optionally configure vmbr0 with NAT for VMs"
  echo "  4) Prevent sleep when the lid is closed (recommended)"
  echo "  5) Test connectivity"
  echo
  confirm "Start guided setup?" y || return 0
  install_packages || warn "Package installation did not complete; continuing anyway."
  configure_wifi_wizard || { warn "Wi-Fi setup was cancelled or failed."; return 1; }
  if [[ "$VMBR_ENABLED" != "yes" ]]; then
    if confirm "Configure VM bridge vmbr0 with NAT for VMs now?" y; then
      configure_vmbr_wizard || warn "VM bridge setup failed or was cancelled."
    fi
  fi
  echo
  if confirm "Prevent the laptop from sleeping when the lid is closed (recommended)?" y; then
    enable_lid_ignore
  fi
  echo
  show_connectivity_tests
  local ip; ip="$(get_ipv4_of "$WIFI_IFACE")"
  if [[ -n "$ip" ]]; then
    echo
    ok "Proxmox web UI: https://$ip:8006"
  fi
}

# -----------------------------------------------------------------------------
# Main menu
# -----------------------------------------------------------------------------
print_banner() {
  printf '%s%s\n' "$C_CYAN" "╔══════════════════════════════════════════════════════════════════════╗"
  printf '║        Proxmox VE 9.3 — Laptop, Wi-Fi & Offline Setup Toolkit        ║\n'
  printf '╚══════════════════════════════════════════════════════════════════════╝%s\n' "$C_RESET"
}

main_menu() {
  while true; do
    clear 2>/dev/null || true
    print_banner
    load_config
    show_status_brief
    hr
    echo "  1) Guided setup (packages -> Wi-Fi -> VM bridge/NAT -> lid/sleep -> test)"
    echo "  2) System status dashboard"
    echo "  3) Install offline packages (from USB bundle)"
    echo "  4) Wi-Fi setup wizard (interface, SSID, IP, DNS)"
    echo "  5) VM bridge & NAT wizard (vmbr0, DHCP/DNS for VMs)"
    echo "  6) Port forwarding (DNAT) to VMs"
    echo "  7) DNS & /etc/hosts settings"
    echo "  8) Restart / reload networking"
    echo "  9) Network diagnostics & connectivity tests"
    echo " 10) Laptop tools (battery, thermal, power, hardware info)"
    echo " 11) Lid close & sleep settings (stay awake with lid closed)"
    echo " 12) Logs, configuration & backups"
    echo " 13) Install this toolkit on the system (/usr/local/sbin)"
    echo " 14) Reboot"
    echo "  0) Exit"
    hr
    local choice
    read -r -p "Select an option: " choice || exit 0
    case "$choice" in
      1) guided_setup; pause ;;
      2) show_status; pause ;;
      3) install_packages; pause ;;
      4) configure_wifi_wizard; pause ;;
      5) configure_vmbr_wizard; pause ;;
      6) port_forward_menu ;;
      7) dns_hosts_menu ;;
      8) reload_network_menu; pause ;;
      9) diagnostics_menu ;;
      10) laptop_menu ;;
      11) lid_sleep_menu ;;
      12) logs_backups_menu ;;
      13) install_toolkit; pause ;;
      14) reboot_menu ;;
      0|q|Q) echo "Bye."; exit 0 ;;
      *) err "Invalid option."; sleep 1 ;;
    esac
  done
}

usage() {
  cat <<EOF
Proxmox VE 9.3 Laptop & Wi-Fi Setup Toolkit v$SCRIPT_VERSION

Usage: $0 [options]

Options:
  --help                 Show this help
  --status               Print the system/network status and exit
  --install-packages     Install the offline packages (non-interactive prompt)
  --pkg-dir DIR          Directory containing the .deb files (default: ./packages)
  --yes                  Assume yes for confirmations (use with care)
  --version              Show version

Interactive mode (default) starts the full menu.
Run as root on the Proxmox VE host.
EOF
}

main() {
  local arg
  local do_status=no do_install=no
  while [[ $# -gt 0 ]]; do
    arg="$1"
    case "$arg" in
      --help|-h) usage; exit 0 ;;
      --version) echo "$SCRIPT_VERSION"; exit 0 ;;
      --status) do_status=yes ;;
      --install-packages) do_install=yes ;;
      --yes|-y) FORCE_YES=1 ;;
      --pkg-dir)
        shift
        [[ $# -gt 0 ]] || { err "--pkg-dir requires an argument"; exit 2; }
        PKG_DIR="$1"
        ;;
      *) err "Unknown option: $arg"; usage; exit 2 ;;
    esac
    shift
  done

  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "This script must be run as root."
    exit 1
  fi
  mkdir -p "$BACKUP_ROOT" 2>/dev/null || true
  touch "$LOG_FILE" 2>/dev/null || true
  detect_environment
  load_config
  log_action "Started proxmox-laptop-setup v$SCRIPT_VERSION (PVE=$IS_PVE ${PVE_VERSION})"

  if [[ "$do_status" == "yes" ]]; then
    show_status
    exit 0
  fi
  if [[ "$do_install" == "yes" ]]; then
    install_packages
    exit $?
  fi

  if [[ "$IS_PVE" != "yes" ]]; then
    warn "Proxmox VE was not detected on this system."
    if ! confirm "Continue anyway?" n; then exit 1; fi
  fi
  main_menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
