# =============================================================================
# CORE — UI toolkit, backups, config, installer, status, diagnostics, menus
# =============================================================================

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
AUTO_INSTALL_PACKAGES="${AUTO_INSTALL_PACKAGES:-0}"
IN_QUICK_SETUP="${IN_QUICK_SETUP:-no}"

# Runtime config (loaded from $PVE_WIFI_CONF)
WIFI_IFACE=""
WIFI_MODE=""
WIFI_ADDR=""
WIFI_GW=""
WIFI_DNS=""
WIFI_COUNTRY=""
WIFI_SSID=""
WIFI_SECURITY=""
WIFI_HIDDEN=""
VMBR_ENABLED="no"
VMBR_ADDR="10.10.10.1/24"
VMBR_DHCP_ENABLED="no"
VMBR_DHCP_START="10.10.10.100"
VMBR_DHCP_END="10.10.10.200"

# -----------------------------------------------------------------------------
# UI — colours, symbols, layout
# -----------------------------------------------------------------------------
UI_W=74
UI_INNER=72

ui_init() {
  local charmap=""
  charmap="$(locale charmap 2>/dev/null || true)"
  if [[ "$charmap" == *UTF* || "$charmap" == *utf* ]]; then UI_UTF8=1; else UI_UTF8=0; fi
  if [[ "$UI_UTF8" == "1" ]]; then
    S_H="─"; S_V="│"; S_TL="╭"; S_TR="╮"; S_BL="╰"; S_BR="╯"
    S_BULLET="◆"; S_ARROW="❯"; S_OK="✔"; S_ERR="✖"; S_WARN="▲"; S_INFO="›"
    S_CHECK="✓"; S_CROSS="✗"; S_STEP="▸"; S_DOT="●"
  else
    S_H="-"; S_V="|"; S_TL="+"; S_TR="+"; S_BL="+"; S_BR="+"
    S_BULLET="*"; S_ARROW=">"; S_OK="+"; S_ERR="x"; S_WARN="!"; S_INFO=">"
    S_CHECK="x"; S_CROSS=" "; S_STEP=">"; S_DOT="*"
  fi

  if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    if [[ "${COLORTERM:-}" == *truecolor* || "${COLORTERM:-}" == *24bit* || "${TERM:-}" == *256color* ]]; then
      C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[38;5;244m'
      C_ORANGE=$'\e[38;5;208m'; C_AMBER=$'\e[38;5;214m'; C_CYAN=$'\e[38;5;80m'
      C_GREEN=$'\e[38;5;114m'; C_RED=$'\e[38;5;203m'; C_BLUE=$'\e[38;5;75m'
      C_MAGENTA=$'\e[38;5;177m'; C_WHITE=$'\e[1;38;5;255m'
    else
      C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'
      C_ORANGE=$'\e[33m'; C_AMBER=$'\e[33m'; C_CYAN=$'\e[36m'
      C_GREEN=$'\e[32m'; C_RED=$'\e[31m'; C_BLUE=$'\e[34m'
      C_MAGENTA=$'\e[35m'; C_WHITE=$'\e[1m'
    fi
  else
    C_RESET=""; C_BOLD=""; C_DIM=""; C_ORANGE=""; C_AMBER=""; C_CYAN=""
    C_GREEN=""; C_RED=""; C_BLUE=""; C_MAGENTA=""; C_WHITE=""
  fi
}

ui_repeat() {
  local ch="$1" n="$2" s
  (( n < 0 )) && n=0
  printf -v s '%*s' "$n" ''
  printf '%s' "${s// /$ch}"
}

ui_top()    { printf '%s%s%s%s%s\n' "$C_ORANGE" "$S_TL" "$(ui_repeat "$S_H" "$UI_INNER")" "$S_TR" "$C_RESET"; }
ui_bottom() { printf '%s%s%s%s%s\n' "$C_ORANGE" "$S_BL" "$(ui_repeat "$S_H" "$UI_INNER")" "$S_BR" "$C_RESET"; }
ui_top_label() {
  local title=" $1 " n
  n=$(( UI_INNER - ${#title} - 1 ))
  (( n < 0 )) && n=0
  printf '%s%s%s%s%s%s%s%s%s%s\n' "$C_ORANGE" "$S_TL" "$S_H" "$C_BOLD" "$title" "$C_RESET" "$C_ORANGE" "$(ui_repeat "$S_H" "$n")" "$S_TR" "$C_RESET"
}

# One padded row inside a box. $1 = text, $2 = right text, $3 = colour for text
ui_row() {
  local text="$1" right="${2:-}" color="${3:-}" pad
  if (( ${#text} + ${#right} > UI_INNER - 4 )); then
    local avail=$(( UI_INNER - 4 - ${#right} ))
    if (( avail > 1 )); then
      text="${text:0:$((avail - 1))}…"
    else
      text=""
      right="${right:0:$(( UI_INNER - 4 ))}"
    fi
  fi
  pad=$(( UI_INNER - 4 - ${#text} - ${#right} ))
  (( pad < 1 )) && pad=1
  printf '%s%s%s  %s%s%s%*s%s%s%s  %s%s%s\n' \
    "$C_ORANGE" "$S_V" "$C_RESET" "$color" "$text" "$C_RESET" "$pad" "" \
    "$C_DIM" "$right" "$C_RESET" "$C_ORANGE" "$S_V" "$C_RESET"
}

# Key/value row inside a box: $1 key, $2 value, $3 value colour
ui_kv() {
  local key="$1" val="${2:-}" color="${3:-}" pad v
  v="${val//$'\n'/ }"
  v="${v:0:51}"
  pad=$(( UI_INNER - 21 - ${#v} ))
  (( pad < 0 )) && pad=0
  printf '%s%s%s  %s%-16s%s %s%s%s%*s  %s%s%s\n' \
    "$C_ORANGE" "$S_V" "$C_RESET" "$C_DIM" "$key" "$C_RESET" "$color" "$v" "$C_RESET" \
    "$pad" "" "$C_ORANGE" "$S_V" "$C_RESET"
}

# Plain text row inside a box: $1 text, $2 colour
ui_line() {
  local text="${1:-}" color="${2:-}" pad
  pad=$(( UI_INNER - 4 - ${#text} ))
  (( pad < 0 )) && pad=0
  printf '%s%s%s  %s%s%s%*s  %s%s%s\n' \
    "$C_ORANGE" "$S_V" "$C_RESET" "$color" "$text" "$C_RESET" "$pad" "" "$C_ORANGE" "$S_V" "$C_RESET"
}

ui_banner() {
  ui_top
  ui_row "PVE LAPTOP TOOLKIT" "v${SCRIPT_VERSION}" "$C_WHITE"
  ui_row "${TARGET_PVE_NAME} | ${TARGET_DEBIAN_NAME} | ${TARGET_PVE_ARCH}" "${BUILD_LABEL:-core only}" "$C_CYAN"
  ui_bottom
}

ui_section() {
  local title="$1" pad
  pad=$(( UI_W - ${#title} - 5 ))
  printf '\n%s%s %s%s%s %s%s%s\n' "$C_ORANGE" "$S_BULLET" "$C_BOLD" "$title" "$C_RESET" "$C_DIM" "$(ui_repeat "$S_H" "$pad")$C_RESET"
}

ui_panel_begin() { ui_top_label "$1"; }
ui_panel_end()   { ui_bottom; }

ui_step() {
  printf '\n%s%s STEP %s/%s %s %s%s%s\n' "$C_ORANGE" "$S_STEP" "$1" "$2" "$S_H" "$C_BOLD" "$3" "$C_RESET"
}

ui_rule() {
  printf '%s%s%s\n' "$C_DIM" "$(ui_repeat "$S_H" "$UI_W")" "$C_RESET"
}

# -----------------------------------------------------------------------------
# Hardware discovery helpers (work with zero extra packages)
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

show_battery() {
  if have acpi; then acpi -b 2>/dev/null | sed 's/^/  /' || true; fi
  local b name capacity status
  for b in /sys/class/power_supply/BAT*; do
    [[ -d "$b" ]] || continue
    name="$(basename "$b")"
    capacity="$(cat "$b/capacity" 2>/dev/null || echo "?")"
    status="$(cat "$b/status" 2>/dev/null || echo "?")"
    echo "  $name: ${capacity}% ($status)"
  done
}

# Output helpers
info() { printf '%s%s%s %s\n' "$C_CYAN" "$S_INFO" "$C_RESET" "$*"; }
ok()   { printf '%s%s%s %s\n' "$C_GREEN" "$S_OK" "$C_RESET" "$*"; }
warn() { printf '%s%s%s %s\n' "$C_AMBER" "$S_WARN" "$C_RESET" "$*" >&2; }
err()  { printf '%s%s%s %s\n' "$C_RED" "$S_ERR" "$C_RESET" "$*" >&2; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_RESET"; }

log_action() {
  local msg="$*"
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

pause() {
  printf '%sPress Enter to continue...%s' "$C_DIM" "$C_RESET"
  read -r _ || true
  echo
}

confirm() {
  local prompt="${1:-Continue?}" default="${2:-y}" hint ans
  if [[ "$FORCE_YES" == "1" ]]; then return 0; fi
  if [[ "$default" == "y" ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
  while true; do
    printf '%s%s%s %s %s' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM$hint$C_RESET"
    printf ' '
    read -r ans || return 1
    ans="${ans:-$default}"
    case "${ans,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *) printf 'Please answer y or n.\n' ;;
    esac
  done
}

# ask "Prompt" "default" VARNAME
ask() {
  local prompt="$1" default="${2:-}" __var="$3" input hint=""
  [[ -n "$default" ]] && hint=" [$default]"
  while true; do
    printf '%s%s%s %s%s%s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM" "$hint$C_RESET"
    IFS= read -r input || return 1
    [[ -z "$input" && -n "$default" ]] && input="$default"
    printf -v "$__var" '%s' "$input"
    return 0
  done
}

read_secret() {
  local prompt="$1" __var="$2" val
  while true; do
    printf '%s%s%s %s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt"
    read -r -s val || return 1
    echo
    if [[ -n "$val" ]]; then
      printf -v "$__var" '%s' "$val"
      return 0
    fi
    err "Value cannot be empty."
  done
}

# -----------------------------------------------------------------------------
# Small utilities and validation
# -----------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

py_ip() {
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
      printf '%s%s%s %s %s[%s]%s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM" "$default" "$C_RESET"
    else
      printf '%s%s%s %s %s(e.g. 192.168.1.50/24)%s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM" "$C_RESET"
    fi
    IFS= read -r input || return 1
    [[ -z "$input" ]] && input="$default"
    if valid_cidr "$input"; then PROMPT_RESULT="$input"; return 0; fi
    err "Invalid IPv4 address/CIDR: '$input'"
  done
}

prompt_ipv4() {
  local prompt="$1" default="${2:-}" input
  while true; do
    if [[ -n "$default" ]]; then
      printf '%s%s%s %s %s[%s]%s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM" "$default" "$C_RESET"
    else
      printf '%s%s%s %s %s(e.g. 192.168.1.1)%s: ' "$C_ORANGE" "$S_ARROW" "$C_RESET" "$prompt" "$C_DIM" "$C_RESET"
    fi
    IFS= read -r input || return 1
    [[ -z "$input" ]] && input="$default"
    if valid_ipv4 "$input"; then PROMPT_RESULT="$input"; return 0; fi
    err "Invalid IPv4 address: '$input'"
  done
}

normalize_dns_list() {
  local input="$1" out=() item
  input="${input//,/ }"
  for item in $input; do
    if ! valid_ip_any "$item"; then return 1; fi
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
# Backups and configuration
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
  WIFI_SSID=""; WIFI_SECURITY=""; WIFI_HIDDEN=""
  VMBR_ENABLED="no"; VMBR_ADDR="10.10.10.1/24"; VMBR_DHCP_ENABLED="no"
  VMBR_DHCP_START="10.10.10.100"; VMBR_DHCP_END="10.10.10.200"
  if [[ -r "$PVE_WIFI_CONF" ]]; then
    # shellcheck disable=SC1090
    . "$PVE_WIFI_CONF" 2>/dev/null || true
  fi
  : "${WIFI_IFACE:=}"; : "${WIFI_MODE:=}"; : "${WIFI_ADDR:=}"; : "${WIFI_GW:=}"
  : "${WIFI_DNS:=}"; : "${WIFI_COUNTRY:=}"
  : "${VMBR_ENABLED:=no}"; : "${VMBR_ADDR:=10.10.10.1/24}"; : "${VMBR_DHCP_ENABLED:=no}"
  : "${VMBR_DHCP_START:=10.10.10.100}"; : "${VMBR_DHCP_END:=10.10.10.200}"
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
  mkdir -p "$(dirname "$PVE_WIFI_CONF")"
  install -m 644 -o root -g root "$tmp" "$PVE_WIFI_CONF"
  rm -f "$tmp"
  log_action "Wrote $PVE_WIFI_CONF"
}

# Profiles may be overridden by feature modules (no-op stubs by default).
write_dnsmasq_config() { return 0; }
sync_dnsmasq_service() { return 0; }
sync_sysctl_config() { return 0; }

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
  return 0
}

# -----------------------------------------------------------------------------
# Environment and offline package installation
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
  ui_section "Offline packages for ${TARGET_PVE_NAME}"
  local dir
  if ! dir="$(resolve_pkg_dir)"; then
    info "No packages/ directory is bundled with this script."
    info "Nothing to install here — this build did not need extra packages."
    return 0
  fi
  local -a debs=()
  shopt -s nullglob
  debs=("$dir"/*.deb)
  shopt -u nullglob
  if [[ ${#debs[@]} -eq 0 ]]; then
    info "No .deb files found in $dir — nothing to install."
    return 0
  fi
  if ! have dpkg || ! have dpkg-deb; then
    err "dpkg/dpkg-deb not found — is this a Debian/Proxmox system?"
    return 1
  fi
  info "Bundle directory: $dir"
  if [[ -f "$dir/SHA256SUMS" ]] && have sha256sum; then
    if (cd "$dir" && sha256sum -c SHA256SUMS --quiet); then
      ok "Package checksums verified."
    else
      warn "Checksum verification failed for one or more packages."
      confirm "Continue anyway?" n || return 1
    fi
  else
    warn "SHA256SUMS not found in $dir — skipping checksum verification."
  fi
  local host_arch; host_arch="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
  if [[ "$host_arch" != "amd64" && "$host_arch" != "all" ]]; then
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
  ui_panel_begin "PACKAGE PLAN"
  ui_kv "To install / upgrade" "${#install_list[@]} package(s)" "$C_WHITE"
  ui_kv "Already up to date" "${#skip_list[@]} package(s)" "$C_GREEN"
  if [[ ${#bad_arch[@]} -gt 0 ]]; then
    ui_kv "Wrong architecture" "${bad_arch[*]}" "$C_RED"
  fi
  ui_panel_end
  if [[ ${#install_list[@]} -eq 0 ]]; then
    ok "All bundled packages are already installed."
    return 0
  fi
  local total=0 sz
  for deb in "${install_list[@]}"; do
    sz=$(stat -c%s "$deb" 2>/dev/null || echo 0)
    total=$((total + sz))
    pkg="$(dpkg-deb -f "$deb" Package 2>/dev/null || basename "$deb")"
    ver="$(dpkg-deb -f "$deb" Version 2>/dev/null || echo '?')"
    printf '   %s%-26s%s %s\n' "$C_CYAN" "$pkg" "$C_RESET" "$ver"
  done
  awk -v b="$total" 'BEGIN{printf "   Total package size: %.1f MiB\n", b/1048576}'
  if [[ "$AUTO_INSTALL_PACKAGES" != "1" ]]; then
    confirm "Install these packages now?" y || return 1
  fi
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
  echo
  printf '%sTool check%s\n' "$C_BOLD" "$C_RESET"
  local c
  for c in wpa_supplicant wpa_cli iw rfkill dnsmasq tlp thermald sensors powertop cpupower hwinfo lshw inxi acpi lsusb ifconfig iwconfig wavemon; do
    if have "$c"; then
      printf '   %s%s%s %s\n' "$C_GREEN" "$S_CHECK" "$C_RESET" "$c"
    else
      printf '   %s%s%s %s %s(not installed)%s\n' "$C_DIM" "$S_CROSS" "$C_RESET" "$c" "$C_DIM" "$C_RESET"
    fi
  done
  # Never leave the stock dnsmasq configuration running as an open resolver.
  if [[ -f "$DNSMASQ_CONF" ]]; then :; elif have dnsmasq; then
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

# -----------------------------------------------------------------------------
# Networking reload, status, diagnostics
# -----------------------------------------------------------------------------
reload_network() {
  info "Reloading network configuration…"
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
  if [[ "${VMBR_ENABLED:-no}" != "yes" ]] && have ip && ip link show vmbr0 >/dev/null 2>&1; then
    if ! grep -qE '^[[:space:]]*iface[[:space:]]+vmbr0([[:space:]]|$)' "$INTERFACES_FILE" 2>/dev/null; then
      ifdown vmbr0 >/dev/null 2>&1 || true
      ip link del vmbr0 >/dev/null 2>&1 || true
    fi
  fi
  sleep 2
  return 0
}

show_connectivity_tests() {
  ui_section "Connectivity tests"
  local gw
  gw="$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')"
  printf '   Route   : %s\n' "$(ip route show default 2>/dev/null | head -n1 || echo none)"
  if [[ -n "$gw" ]]; then
    if ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then ok "Gateway $gw is reachable"; else warn "Gateway $gw did not respond to ping"; fi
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
    [[ -n "$st" ]] && printf '   pve-firewall: %s\n' "$st"
  fi
  if [[ "$enabled" == "yes" ]]; then
    warn "Proxmox firewall appears enabled in /etc/pve/firewall/cluster.fw."
    warn "If VMs have no internet, allow forwarding between vmbr0 and Wi-Fi in the Proxmox firewall, or disable it."
  fi
}

show_status_brief() {
  local ip="" wifi_disp="none" vmbr_disp="disabled" pve_disp
  [[ -n "$WIFI_IFACE" ]] && ip="$(get_ipv4_of "$WIFI_IFACE")"
  if [[ -n "$WIFI_IFACE" ]]; then wifi_disp="$WIFI_IFACE${ip:+ ($ip)}"; fi
  if [[ "${VMBR_ENABLED:-no}" == "yes" ]]; then vmbr_disp="enabled ${VMBR_ADDR:-}"; fi
  pve_disp="${PVE_VERSION:-not detected}"
  printf '%sHost%s %s  %s·%s  %sPVE%s %s  %s·%s  %sWi-Fi%s %s  %s·%s  %svmbr0%s %s\n' \
    "$C_DIM" "$C_RESET" "$(hostname -s 2>/dev/null || hostname)" \
    "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$pve_disp" \
    "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$wifi_disp" \
    "$C_DIM" "$C_RESET" "$C_DIM" "$C_RESET" "$vmbr_disp"
}

show_status() {
  load_config
  ui_section "Host"
  ui_panel_begin "SYSTEM STATUS"
  ui_kv "Hostname" "$(hostname -f 2>/dev/null || hostname)" "$C_WHITE"
  ui_kv "Kernel" "$(uname -r)" "$C_WHITE"
  ui_kv "Proxmox VE" "${PVE_VERSION:-not detected (not running on Proxmox VE?)}" "$C_CYAN"
  ui_kv "Toolkit" "v${SCRIPT_VERSION} — target ${TARGET_PVE_NAME}" "$C_DIM"
  ui_panel_end

  ui_section "Addresses and routes"
  ip -br -4 addr show 2>/dev/null | sed 's/^/   /' || true
  printf '%s   routes:%s %s\n' "$C_DIM" "$C_RESET" "$(ip route show 2>/dev/null | tr '\n' ';' | sed 's/; /  |  /g')"
  printf '%s   DNS:%s %s\n' "$C_DIM" "$C_RESET" "$(grep -E '^[[:space:]]*nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ')"

  ui_section "Saved configuration"
  ui_panel_begin "PVE-WIFI PROFILE"
  if [[ -f "$PVE_WIFI_CONF" ]]; then
    ui_kv "Wi-Fi interface" "${WIFI_IFACE:-none} (${WIFI_MODE:-unset})" "$C_WHITE"
    if [[ "$WIFI_MODE" == "static" ]]; then
      ui_kv "Address" "${WIFI_ADDR:-?}  gw ${WIFI_GW:-?}" "$C_WHITE"
    fi
    ui_kv "DNS" "${WIFI_DNS:-<auto>}" "$C_WHITE"
    ui_kv "Country" "${WIFI_COUNTRY:-unset}" "$C_WHITE"
    ui_kv "vmbr0 / NAT" "${VMBR_ENABLED}  ${VMBR_ADDR}" "$C_WHITE"
    ui_kv "VM DHCP / DNS" "${VMBR_DHCP_ENABLED}${VMBR_DHCP_START:+  $VMBR_DHCP_START-$VMBR_DHCP_END}" "$C_WHITE"
  else
    ui_line "Not configured yet — run the Wi-Fi wizard or Quick setup." "$C_DIM"
  fi
  ui_panel_end

  ui_section "Wireless"
  local -a ifaces=()
  mapfile -t ifaces < <(detect_wifi_ifaces 2>/dev/null || true)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    dim "   (none detected)"
  else
    local d
    for d in "${ifaces[@]}"; do
      wifi_iface_info "$d" 2>/dev/null || printf '   %s\n' "$d"
    done
  fi
  if have rfkill; then
    rfkill list 2>/dev/null | sed 's/^/   /' || true
  fi
  if [[ -n "$WIFI_IFACE" ]]; then
    if have iw; then
      printf '%s   iw link %s:%s\n' "$C_DIM" "$WIFI_IFACE" "$C_RESET"
      iw dev "$WIFI_IFACE" link 2>/dev/null | sed 's/^/     /' || true
    fi
    if have wpa_cli; then
      printf '%s   wpa_cli status:%s\n' "$C_DIM" "$C_RESET"
      wpa_cli -i "$WIFI_IFACE" status 2>/dev/null | grep -E '^(wpa_state|ssid|ip_address|key_mgmt|freq)=' | sed 's/^/     /' || true
    fi
  fi

  ui_section "Services"
  local svc st
  for svc in networking pveproxy pvedaemon pve-cluster pve-firewall dnsmasq tlp thermald; do
    if have systemctl; then
      st="$(systemctl is-active "$svc" 2>/dev/null || true)"
      printf '   %-14s %s\n' "$svc" "${st:-unknown}"
    fi
  done
  if [[ -f "$LOGIND_DROPIN" ]] && grep -q '^HandleLidSwitch=ignore' "$LOGIND_DROPIN" 2>/dev/null; then
    printf '   %-14s %s\n' "Lid close" "ignored — laptop stays awake"
  else
    printf '   %-14s %s\n' "Lid close" "logind default (suspend)"
  fi
  show_firewall_hint
  local ip; ip="$(get_ipv4_of "$WIFI_IFACE")"
  if [[ -n "$ip" ]]; then
    printf '\n   %sProxmox web UI:%s %shttps://%s:8006%s\n' "$C_BOLD" "$C_RESET" "$C_GREEN" "$ip" "$C_RESET"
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
  if have bridge; then echo "== bridge link"; bridge link show master vmbr0 2>/dev/null || true; fi
  echo "== IPv4 forwarding: $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)"
  if have iptables; then
    echo "== NAT / forward rules"
    if [[ -x /usr/local/sbin/pve-wifi-nat ]]; then /usr/local/sbin/pve-wifi-nat status 2>&1 || true; fi
  fi
  if have dnsmasq && [[ -f "$DNSMASQ_CONF" ]]; then
    echo "== dnsmasq config ($DNSMASQ_CONF)"
    sed 's/^/  /' "$DNSMASQ_CONF"
    echo "== dnsmasq status"
    if have systemctl; then systemctl status dnsmasq --no-pager -l 2>&1 | head -n 12 || true; fi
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
    ui_banner
    show_status_brief
    ui_section "Network diagnostics"
    printf '   1) Connectivity tests (gateway, internet, DNS, HTTP)\n'
    printf '   2) Full network state (ip, iw, wpa_cli, rfkill, regulatory)\n'
    printf '   3) Wi-Fi driver & firmware messages\n'
    printf '   4) Bridge / NAT / dnsmasq / firewall state\n'
    printf '   5) Proxmox services & web UI check\n'
    printf '   0) Back\n\n'
    local c
    ask "Choice" "" c || return 0
    case "$c" in
      1) show_connectivity_tests; pause ;;
      2) show_network_details; pause ;;
      3) show_wifi_hardware_hints; pause ;;
      4) show_bridge_nat_state; pause ;;
      5)
        echo "== pveversion"; pveversion 2>/dev/null || echo "pveversion not found"
        echo "== services"
        if have systemctl; then systemctl is-active pveproxy pvedaemon pve-cluster pve-firewall 2>/dev/null || true; fi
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
# Backups & logs, reload, toolkit install, reboot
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
  ask "Restore which backup? (0 to cancel)" "" sel || return 0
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
  if confirm "Reload networking now?" n; then reload_network; fi
}

logs_backups_menu() {
  load_config
  while true; do
    ui_banner
    show_status_brief
    ui_section "Logs, configuration and backups"
    printf '   1) Show Wi-Fi / wpa_supplicant log\n'
    printf '   2) Show networking service logs\n'
    printf '   3) Show dnsmasq logs\n'
    printf '   4) Show recent kernel messages\n'
    printf '   5) Show setup log\n'
    printf '   6) Show current configuration files\n'
    printf '   7) List backups\n'
    printf '   8) Restore a backup\n'
    printf '   0) Back\n\n'
    local c
    ask "Choice" "" c || return 0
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
      7) find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r | sed 's/^/  /' || true; pause ;;
      8) restore_backup_menu; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

reload_network_menu() {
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
  ui_section "Install this toolkit on the system"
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

# -----------------------------------------------------------------------------
# Quick setup / Guided setup hooks
# -----------------------------------------------------------------------------
QUICK_LABELS=(); QUICK_FUNCS=()
GUIDED_LABELS=(); GUIDED_FUNCS=()
quick_add()  { QUICK_LABELS+=("$1"); QUICK_FUNCS+=("$2"); }
guided_add() { GUIDED_LABELS+=("$1"); GUIDED_FUNCS+=("$2"); }

quick_setup() {
  ui_section "Quick setup — apply preconfigured defaults"
    ui_panel_begin "PRECONFIGURED PROFILE"
  if declare -F quick_apply_wifi >/dev/null 2>&1; then
    ui_kv "Wi-Fi" "${PROFILE_WIFI_SSID:-<ask on host>} · ${PROFILE_WIFI_SECURITY:-psk} · ${PROFILE_WIFI_MODE:-static}${PROFILE_WIFI_COUNTRY:+ · ${PROFILE_WIFI_COUNTRY}}" "$C_WHITE"
  fi
  if declare -F quick_apply_vm_bridge >/dev/null 2>&1; then
    ui_kv "vmbr0 / NAT" "${PROFILE_VMBR_ADDR:-10.10.10.1/24} · DHCP ${PROFILE_VMBR_DHCP:-yes}" "$C_WHITE"
  fi
  if declare -F quick_apply_port_forwards >/dev/null 2>&1; then
    ui_kv "Port forwards" "${PROFILE_FORWARDS_COUNT:-0} preconfigured rule(s)" "$C_WHITE"
  fi
  if declare -F quick_apply_lid >/dev/null 2>&1; then
    ui_kv "Lid & sleep" "keep awake: ${PROFILE_LID_KEEP_AWAKE:-yes}" "$C_WHITE"
  fi
  if declare -F quick_apply_power >/dev/null 2>&1; then
    ui_kv "Power mgmt" "TLP ${PROFILE_POWER_TLP:-yes} · thermald ${PROFILE_POWER_THERMALD:-yes}" "$C_WHITE"
  fi
  ui_panel_end
  if [[ ${#QUICK_FUNCS[@]} -eq 0 ]]; then
    info "No quick-setup actions are included in this build."
    return 0
  fi
  dim "Steps: ${#QUICK_FUNCS[@]} feature action(s). The Wi-Fi password is asked on this host and never stored in the script."
  confirm "Apply this preconfigured profile now?" y || return 1
  AUTO_INSTALL_PACKAGES=1
  install_packages || warn "Package installation reported problems; continuing with the remaining steps."
  AUTO_INSTALL_PACKAGES=0
  local fn
  IN_QUICK_SETUP=yes
  for fn in "${QUICK_FUNCS[@]}"; do
    if ! "$fn"; then
      warn "Quick setup step '$fn' reported a problem."
    fi
  done
  IN_QUICK_SETUP=no
  echo
  if declare -F quick_apply_wifi >/dev/null 2>&1; then
    if confirm "Reload networking now to apply all settings?" y; then
      warn "If you are connected over SSH through Wi-Fi, the connection will drop."
      reload_network
    else
      info "Configuration saved. Use 'Reload networking' from the menu, or reboot, to apply it."
    fi
  fi
  show_connectivity_tests
  local ip; ip="$(get_ipv4_of "${WIFI_IFACE:-}")"
  if [[ -n "$ip" ]]; then
    echo
    ok "Proxmox web UI: https://$ip:8006"
  fi
  return 0
}

guided_setup() {
  ui_section "Guided setup"
  ui_panel_begin "THIS GUIDED FLOW WILL"
  local i=1 label
  for label in "${GUIDED_LABELS[@]}"; do
    ui_kv "$i." "$label" "$C_WHITE"
    ((i++))
  done
  ui_panel_end
  dim "Every wizard is prefilled with the defaults embedded by the toolkit builder."
  confirm "Start guided setup?" y || return 0
  AUTO_INSTALL_PACKAGES=1
  local fn
  for fn in "${GUIDED_FUNCS[@]}"; do
    if ! "$fn"; then
      warn "Guided step '$fn' was cancelled or reported a problem."
    fi
  done
  AUTO_INSTALL_PACKAGES=0
  local ip; ip="$(get_ipv4_of "${WIFI_IFACE:-}")"
  if [[ -n "$ip" ]]; then
    echo
    ok "Proxmox web UI: https://$ip:8006"
  fi
  return 0
}

# -----------------------------------------------------------------------------
# Menu registry and main menu
# -----------------------------------------------------------------------------
MENU_CATS=("Getting started" "Connectivity" "Virtual machines" "Laptop" "Hardware & diagnostics" "Maintenance")
MENU_CATS_ARR=(); MENU_ORDERS=(); MENU_LABELS=(); MENU_DESCS=(); MENU_FUNCS=()

menu_add() {
  MENU_CATS_ARR+=("$1")
  MENU_ORDERS+=("$2")
  MENU_LABELS+=("$3")
  MENU_DESCS+=("$4")
  MENU_FUNCS+=("$5")
}

# Core entries (feature modules register their own items as they are loaded).
status_menu() {
  load_config
  show_status
}

menu_add "Getting started" 10 "Quick setup (defaults)" "Apply the embedded profile in one pass" quick_setup
menu_add "Getting started" 20 "Guided setup" "Step-by-step wizards for each feature" guided_setup
menu_add "Getting started" 30 "System status" "Host, addresses, saved profile, services" status_menu
menu_add "Maintenance" 10 "Network diagnostics" "Connectivity, drivers, bridge/NAT, services" diagnostics_menu
menu_add "Maintenance" 20 "Reload networking" "Apply interfaces changes and restart Wi-Fi" reload_network_menu
menu_add "Maintenance" 30 "Logs, backups & restore" "Inspect logs/config and restore backups" logs_backups_menu
menu_add "Maintenance" 40 "Install toolkit" "Copy script and packages to /usr/local" install_toolkit
menu_add "Maintenance" 50 "Reboot" "Reboot the Proxmox host" reboot_menu

# Collect indices for a category sorted by order -> RENDER_IDX
menu_render_entries() {
  local cat="$1" i j tmp n
  RENDER_IDX=()
  n=${#MENU_FUNCS[@]}
  for ((i=0; i<n; i++)); do
    [[ "${MENU_CATS_ARR[$i]}" == "$cat" ]] && RENDER_IDX+=("$i")
  done
  for ((i=1; i<${#RENDER_IDX[@]}; i++)); do
    tmp=${RENDER_IDX[$i]}; j=$((i-1))
    while (( j >= 0 )) && (( MENU_ORDERS[${RENDER_IDX[$j]}] > MENU_ORDERS[$tmp] )); do
      RENDER_IDX[$((j+1))]=${RENDER_IDX[$j]}; j=$((j-1))
    done
    RENDER_IDX[$((j+1))]=$tmp
  done
}

main_menu() {
  local -a run_funcs=()
  while true; do
    clear 2>/dev/null || true
    ui_banner
    load_config
    show_status_brief
    local cat i=0 idx label desc
    run_funcs=()
    for cat in "${MENU_CATS[@]}"; do
      menu_render_entries "$cat"
      [[ ${#RENDER_IDX[@]} -eq 0 ]] && continue
      ui_top_label "$cat"
      for idx in "${RENDER_IDX[@]}"; do
        i=$((i+1))
        label="${MENU_LABELS[$idx]}"; desc="${MENU_DESCS[$idx]}"
        label="${label:0:24}"; desc="${desc:0:39}"
        printf '%s%s%s  %s%2d%s  %s%-24s%s %s%-39s%s  %s%s%s\n' \
          "$C_ORANGE" "$S_V" "$C_RESET" "$C_CYAN" "$i" "$C_RESET" "$C_WHITE" "$label" "$C_RESET" \
          "$C_DIM" "$desc" "$C_RESET" "$C_ORANGE" "$S_V" "$C_RESET"
        run_funcs+=("${MENU_FUNCS[$idx]}")
      done
      ui_bottom
    done
    echo "   0) Exit"
    local choice
    ask "Select an option" "" choice || return 0
    case "$choice" in
      0|q|Q) echo "Bye."; return 0 ;;
      *)
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#run_funcs[@]} )); then
          "${run_funcs[$((choice-1))]}"
          pause
        else
          err "Invalid option."
          sleep 1
        fi
        ;;
    esac
  done
}

# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------
usage() {
  cat <<EOF
${TARGET_PVE_NAME} Laptop & Wi-Fi Setup Toolkit v${SCRIPT_VERSION}
Built on ${BUILD_DATE} for ${TARGET_PVE_NAME} (${TARGET_DEBIAN_NAME}, ${TARGET_PVE_ARCH})
Features: ${TARGET_FEATURES}

Usage: bash $0 [options]

Options:
  --help                 Show this help
  --status               Print the system/network status and exit
  --install-packages     Install the bundled offline packages
  --pkg-dir DIR          Directory containing the .deb files (default: ./packages)
  --yes, -y              Assume yes for confirmations (use with care)
  --version              Show version

Interactive mode (default) starts the full menu. Run as root on the Proxmox VE host.
EOF
}

main() {
  ui_init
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

  if [[ "$do_status" == "yes" ]]; then
    detect_environment
    load_config
    show_status
    exit 0
  fi

  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "This script must be run as root (try: sudo bash $0)."
    exit 1
  fi
  mkdir -p "$BACKUP_ROOT" 2>/dev/null || true
  touch "$LOG_FILE" 2>/dev/null || true
  detect_environment
  load_config
  log_action "Started proxmox-laptop-setup v$SCRIPT_VERSION (PVE=$IS_PVE ${PVE_VERSION})"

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
