# =============================================================================
# FEATURE: Wi-Fi uplink (wpa_supplicant + ifupdown2)
# =============================================================================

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

scan_wifi() {
  local iface="$1" raw=""
  raw="$(timeout 20 iw dev "$iface" scan 2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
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
managed_end = "# <<< PROXMOX-WIFI-MANAGED <<<"
try:
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        lines = f.read().splitlines()
except FileNotFoundError:
    lines = ["auto lo", "iface lo inet loopback", ""]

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
    if confirm "Move them into the backup directory so Proxmox uses the managed config?" n; then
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

ifreload_syntax_check() {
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

# Resolve the interface to use from a value ("auto" or explicit name).
# Prints the interface name or returns 1.
wifi_pick_interface() {
  local wanted="${1:-auto}" default_iface="${2:-}" sel i d iface=""
  local -a ifaces=()
  mapfile -t ifaces < <(detect_wifi_ifaces)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    if have rfkill; then
      if rfkill list wifi 2>/dev/null | grep -q 'Soft blocked: yes'; then
        warn "Wi-Fi is soft-blocked by rfkill. Unblocking…"
        rfkill unblock wifi 2>/dev/null || rfkill unblock all 2>/dev/null || true
        sleep 1
        mapfile -t ifaces < <(detect_wifi_ifaces)
      fi
    fi
  fi
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    err "No wireless interface detected."
    show_wifi_hardware_hints
    return 1
  fi
  if [[ "$wanted" != "auto" && "$wanted" != "" ]]; then
    for d in "${ifaces[@]}"; do
      if [[ "$d" == "$wanted" ]]; then iface="$d"; break; fi
    done
    if [[ -z "$iface" ]]; then
      warn "Configured interface '$wanted' was not found; detected: ${ifaces[*]}"
    fi
  fi
  if [[ -z "$iface" && -n "$default_iface" && "$default_iface" != "auto" ]]; then
    for d in "${ifaces[@]}"; do
      if [[ "$d" == "$default_iface" ]]; then iface="$d"; break; fi
    done
  fi
  if [[ -z "$iface" && ${#ifaces[@]} -eq 1 ]]; then
    iface="${ifaces[0]}"
  fi
  if [[ -n "$iface" ]]; then
    if have rfkill && rfkill list wifi 2>/dev/null | grep -q 'Hard blocked: yes'; then
      warn "Wi-Fi is hard-blocked (BIOS/UEFI switch or laptop key). Enable it in firmware and retry."
    fi
    printf '%s\n' "$iface"
    return 0
  fi
  # Multiple interfaces and no match: choose interactively
  echo "Select a wireless interface:" >&2
  i=1
  for d in "${ifaces[@]}"; do
    printf '  %2d) %s\n' "$i" "$d" >&2
    ii=1; wifi_iface_info "$d" >&2
    ((i++))
  done
  while true; do
    ask "Choice [1-${#ifaces[@]}] (0 to cancel)" "" sel >&2 || return 1
    if [[ "$sel" == "0" ]]; then return 1; fi
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#ifaces[@]} )); then
      printf '%s\n' "${ifaces[$((sel-1))]}"
      return 0
    fi
    err "Invalid choice." >&2
  done
}

wifi_security_label() {
  case "$1" in
    psk) echo "WPA2/WPA3-Personal" ;;
    sae) echo "WPA3-SAE" ;;
    open) echo "Open (no password)" ;;
    *) echo "$1" ;;
  esac
}

configure_wifi_wizard() {
  BACKUP_DIR=""
  if ! ensure_wifi_tools; then
    err "Wi-Fi tools are not available."
    return 1
  fi
  load_config
  local def_iface def_ssid def_sec def_country def_hidden def_mode def_addr def_gw def_dns
  def_iface="${WIFI_IFACE:-${PROFILE_WIFI_IFACE:-auto}}"
  def_ssid="${PROFILE_WIFI_SSID:-}"
  def_sec="${PROFILE_WIFI_SECURITY:-psk}"
  def_mode="${WIFI_MODE:-${PROFILE_WIFI_MODE:-static}}"
  def_addr="${WIFI_ADDR:-${PROFILE_WIFI_ADDR:-}}"
  def_gw="${WIFI_GW:-${PROFILE_WIFI_GW:-}}"
  def_dns="${WIFI_DNS:-${PROFILE_WIFI_DNS:-}}"
  def_hidden="${PROFILE_WIFI_HIDDEN:-no}"
  if have iw; then
    def_country="$(iw reg get 2>/dev/null | awk -F'country ' '/^country /{print $2; exit}' | cut -d: -f1 | tr -d '[:space:]')" || true
  fi
  [[ -n "${WIFI_COUNTRY:-}" ]] && def_country="$WIFI_COUNTRY"
  [[ -n "${PROFILE_WIFI_COUNTRY:-}" ]] && def_country="$PROFILE_WIFI_COUNTRY"

  # ---- STEP 1: interface ----
  ui_step 1 4 "Select the Wi-Fi interface"
  local hinted_iface iface=""
  mapfile -t _wifi_ifaces < <(detect_wifi_ifaces)
  if [[ ${#_wifi_ifaces[@]} -eq 0 && -n "$def_iface" && "$def_iface" != "auto" ]]; then
    # Let ensure/rfkill run below; allow configured iface if it exists as netdev
    [[ -d "/sys/class/net/$def_iface" ]] && _wifi_ifaces=("$def_iface")
  fi
  if [[ ${#_wifi_ifaces[@]} -gt 0 ]]; then
    echo "Detected wireless interface(s):"
    local _d
    for _d in "${_wifi_ifaces[@]}"; do wifi_iface_info "$_d"; done
  fi
  local pick_default="${def_iface:-auto}"
  local chosen=""
  if ! chosen="$(wifi_pick_interface "$pick_default" "$def_iface")"; then
    return 1
  fi
  iface="$chosen"
  echo
  ok "Using interface: $iface ($(wifi_iface_info "$iface" | sed 's/^ *//'))"
  if have rfkill && rfkill list wifi 2>/dev/null | grep -q 'Soft blocked: yes'; then
    info "Unblocking Wi-Fi with rfkill…"
    rfkill unblock wifi 2>/dev/null || rfkill unblock all 2>/dev/null || true
    sleep 1
  fi
  ip link set dev "$iface" up 2>/dev/null || true

  # ---- STEP 2: network & security ----
  ui_step 2 4 "Choose the Wi-Fi network and security"
  local ssid="" detected_sec="" hidden="no"
  local -a scan_lines=()
  while true; do
    mapfile -t scan_lines < <(scan_wifi "$iface")
    if [[ ${#scan_lines[@]} -gt 0 ]]; then
      echo "${C_BOLD}Available networks${C_RESET}"
      printf '  %-3s %-32s %-9s %-4s %s\n' "#" "SSID" "Signal" "Ch" "Security"
      local i=1 line s sig ch sec bss
      for line in "${scan_lines[@]}"; do
        IFS='|' read -r s sig ch sec bss <<< "$line"
        printf '  %-3d %-32s %-9s %-4s %s\n' "$i" "${s:0:32}" "${sig}dBm" "$ch" "$sec"
        ((i++))
      done
    else
      warn "Scan returned no networks (interface may be busy or not associated). Enter an SSID manually."
    fi
    local sel sel_default=""
    if [[ -n "$def_ssid" ]]; then
      local _idx=1 _s
      for line in "${scan_lines[@]}"; do
        IFS='|' read -r _s _ _ _ _ <<< "$line"
        if [[ "$_s" == "$def_ssid" ]]; then sel_default="$_idx"; break; fi
        ((_idx++))
      done
      [[ -z "$sel_default" ]] && sel_default="d"
    fi
    echo "  m) Enter SSID manually"
    [[ -n "$def_ssid" ]] && echo "  d) Use preconfigured SSID: $def_ssid"
    echo "  r) Rescan"
    echo "  b) Back"
    ask "Select network" "$sel_default" sel || return 1
    case "${sel,,}" in
      b|back) return 1 ;;
      r|rescan) continue ;;
      m|manual)
        ask "SSID" "$def_ssid" ssid || return 1
        if [[ -z "$ssid" ]]; then err "SSID cannot be empty."; continue; fi
        local h=""
        ask "Hidden SSID? (yes/no)" "$def_hidden" h || true
        [[ "${h,,}" == y* ]] && hidden="yes" || hidden="no"
        detected_sec=""
        break
        ;;
      d|default)
        if [[ -n "$def_ssid" ]]; then ssid="$def_ssid"; hidden="$def_hidden"; [[ "$hidden" == "yes" ]] || hidden="no"; detected_sec=""; break; fi
        err "No preconfigured SSID."; continue
        ;;
      *)
        if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#scan_lines[@]} )); then
          local sig2 ch2 bss2
          IFS='|' read -r ssid sig2 ch2 detected_sec bss2 <<< "${scan_lines[$((sel-1))]}"
          if [[ -n "$def_ssid" && "$ssid" == "$def_ssid" && "$def_hidden" == "yes" ]]; then
            hidden="yes"
          else
            hidden="no"
          fi
          break
        else
          err "Invalid choice."
        fi
        ;;
    esac
  done

  local sec_default=1 sec_choice security=""
  [[ "$def_sec" == "sae" ]] && sec_default=2
  [[ "$def_sec" == "open" ]] && sec_default=3
  [[ "$detected_sec" == "Open" ]] && sec_default=3
  if [[ "$detected_sec" == "WEP/Encrypted" ]]; then
    warn "This network appears to use WEP or an unsupported security mode; WPA2/WPA3 is strongly recommended."
  fi
  echo
  echo "Network ${C_BOLD}${ssid}${C_RESET}  (detected: ${detected_sec:-unknown}; default: $(wifi_security_label "$def_sec"))"
  echo "  1) WPA2 / WPA3-Personal (password)   [recommended]"
  echo "  2) WPA3-SAE only (password)"
  echo "  3) Open network (no password)"
  while true; do
    ask "Security type [1-3]" "$sec_default" sec_choice || return 1
    case "$sec_choice" in
      1) security="psk"; break ;;
      2) security="sae"; break ;;
      3) security="open"; break ;;
      *) err "Invalid choice." ;;
    esac
  done

  local password="" password2
  if [[ "$security" != "open" ]]; then
    while true; do
      read_secret "Wi-Fi password (8-63 characters)" password || return 1
      read_secret "Confirm password" password2 || return 1
      if [[ "$password" != "$password2" ]]; then err "Passwords do not match. Try again."; continue; fi
      if (( ${#password} < 8 || ${#password} > 63 )); then err "WPA passphrase must be 8-63 characters."; continue; fi
      break
    done
  fi

  # ---- STEP 3: country & IPv4 ----
  ui_step 3 4 "Regulatory country and IPv4 settings"
  local country=""
  while true; do
    ask "Country code (2 letters, e.g. FR; blank to skip)" "$def_country" country || return 1
    country="${country^^}"
    if [[ -z "$country" || "$country" =~ ^[A-Z]{2}$ ]]; then break; fi
    err "Country code must be two letters (e.g. FR) or blank."
  done

  local ip_choice ip_default=1
  [[ "$def_mode" == "dhcp" ]] && ip_default=2
  echo "IPv4 mode for $iface:"
  echo "  1) Static IPv4  [recommended for a Proxmox host]"
  echo "  2) DHCP"
  while true; do
    ask "IPv4 mode [1-2]" "$ip_default" ip_choice || return 1
    case "$ip_choice" in 1|2) break ;; *) err "Invalid choice." ;; esac
  done

  WIFI_MODE=""; WIFI_ADDR=""; WIFI_GW=""; WIFI_DNS=""
  if [[ "$ip_choice" == "2" ]]; then
    WIFI_MODE="dhcp"
  else
    WIFI_MODE="static"
    local def_addr2="$def_addr" cur_cidr="" dns_in="" dns_norm=""
    if [[ -z "$def_addr2" ]]; then cur_cidr="$(get_cidr_of "$iface")"; [[ -n "$cur_cidr" ]] && def_addr2="$cur_cidr"; fi
    prompt_cidr "Static IPv4 address/CIDR" "$def_addr2" || return 1
    WIFI_ADDR="$PROMPT_RESULT"
    local def_gw2="$def_gw"
    if [[ -z "$def_gw2" ]]; then def_gw2="$(py_ip suggest_gw "$WIFI_ADDR" 2>/dev/null || true)"; fi
    while true; do
      prompt_ipv4 "Default gateway" "$def_gw2" || return 1
      WIFI_GW="$PROMPT_RESULT"
      if ! py_ip contains "$WIFI_ADDR" "$WIFI_GW" 2>/dev/null; then
        warn "Gateway $WIFI_GW is not inside the subnet of $WIFI_ADDR."
        confirm "Use it anyway?" n || continue
      fi
      break
    done
    local def_dns2="$def_dns"
    if [[ -z "$def_dns2" ]]; then
      def_dns2="$(current_nameservers)"
      [[ -n "$def_dns2" ]] || def_dns2="1.1.1.1 9.9.9.9"
    fi
    while true; do
      ask "DNS servers (space separated)" "$def_dns2" dns_in || return 1
      if dns_norm="$(normalize_dns_list "$dns_in")"; then WIFI_DNS="$dns_norm"; break; fi
      err "Invalid DNS server list. Example: 1.1.1.1 9.9.9.9"
    done
  fi

  # Keep existing VM bridge config if it exists; validate overlap
  if [[ "${VMBR_ENABLED:-no}" == "yes" && "$WIFI_MODE" == "static" && -n "$WIFI_ADDR" ]]; then
    if py_ip overlap "$WIFI_ADDR" "$VMBR_ADDR"; then
      err "Wi-Fi subnet ($WIFI_ADDR) overlaps vmbr0 subnet ($VMBR_ADDR). Reconfigure vmbr0 with a different subnet first."
      return 1
    fi
  fi

  # ---- STEP 4: review & apply ----
  ui_step 4 4 "Review and apply"
  ui_top_label "WIFI CONFIGURATION SUMMARY"
  ui_kv "Interface" "$iface" "$C_WHITE"
  ui_kv "SSID" "$ssid" "$C_WHITE"
  ui_kv "Security" "$(wifi_security_label "$security")" "$C_WHITE"
  [[ "$security" != "open" ]] && ui_kv "Password" "******** (stored root-only on this host)" "$C_DIM"
  ui_kv "Country" "${country:-<unchanged>}" "$C_WHITE"
  ui_kv "IPv4 mode" "$WIFI_MODE" "$C_WHITE"
  if [[ "$WIFI_MODE" == "static" ]]; then
    ui_kv "Address" "$WIFI_ADDR" "$C_WHITE"
    ui_kv "Gateway" "$WIFI_GW" "$C_WHITE"
    ui_kv "DNS" "$WIFI_DNS" "$C_WHITE"
  fi
  ui_kv "vmbr0 / NAT" "$VMBR_ENABLED (unchanged here)" "$C_WHITE"
  ui_bottom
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
    ip -br addr show dev "$iface" 2>/dev/null | sed 's/^/  /' || true
    if have wpa_cli; then wpa_cli -i "$iface" status 2>/dev/null | sed 's/^/  /' || true; fi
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

quick_apply_wifi() {
  ui_section "Wi-Fi uplink (preconfigured defaults)"
  ensure_wifi_tools || return 1
  local iface ssid security country hidden mode addr gw dns password password2
  iface="${PROFILE_WIFI_IFACE:-auto}"
  ssid="${PROFILE_WIFI_SSID:-}"
  security="${PROFILE_WIFI_SECURITY:-psk}"
  country="${PROFILE_WIFI_COUNTRY:-}"
  hidden="${PROFILE_WIFI_HIDDEN:-no}"
  mode="${PROFILE_WIFI_MODE:-static}"
  addr="${PROFILE_WIFI_ADDR:-}"
  gw="${PROFILE_WIFI_GW:-}"
  dns="${PROFILE_WIFI_DNS:-1.1.1.1 9.9.9.9}"
  if [[ "$hidden" != "yes" ]]; then hidden="no"; fi

  if ! iface="$(wifi_pick_interface "$iface" "$WIFI_IFACE")"; then
    return 1
  fi
  ok "Interface: $iface"
  if have rfkill; then
    rfkill unblock wifi 2>/dev/null || rfkill unblock all 2>/dev/null || true
    if rfkill list wifi 2>/dev/null | grep -q 'Hard blocked: yes'; then
      warn "Wi-Fi is hard-blocked (BIOS/UEFI switch or laptop key). Enable it in firmware and retry."
    fi
  fi
  ip link set dev "$iface" up 2>/dev/null || true

  if [[ -z "$ssid" ]]; then
    local -a scan_lines=()
    mapfile -t scan_lines < <(scan_wifi "$iface")
    if [[ ${#scan_lines[@]} -gt 0 ]]; then
      echo "Nearby networks:"
      local line s sig ch sec bss
      for line in "${scan_lines[@]}"; do
        IFS='|' read -r s sig ch sec bss <<< "$line"
        printf '   %-32s %-9s %s\n' "${s:0:32}" "${sig}dBm" "$sec"
      done
    fi
    ask "SSID (not set in defaults)" "" ssid || return 1
    if [[ -z "$ssid" ]]; then err "SSID cannot be empty."; return 1; fi
  else
    ok "SSID: $ssid ($(wifi_security_label "$security"))"
  fi

  if [[ "$security" != "open" ]]; then
    while true; do
      read_secret "Wi-Fi password for '${ssid}' (8-63 characters)" password || return 1
      read_secret "Confirm password" password2 || return 1
      if [[ "$password" != "$password2" ]]; then err "Passwords do not match. Try again."; continue; fi
      if (( ${#password} < 8 || ${#password} > 63 )); then err "WPA passphrase must be 8-63 characters."; continue; fi
      break
    done
  else
    password=""
  fi

  if [[ "$mode" == "static" ]]; then
    if ! valid_cidr "$addr"; then
      local cur_cidr=""; cur_cidr="$(get_cidr_of "$iface")"
      local addr_default="${addr:-$cur_cidr}"
      prompt_cidr "Static IPv4 address/CIDR" "$addr_default" || return 1
      addr="$PROMPT_RESULT"
    fi
    if [[ -z "$gw" ]]; then gw="$(py_ip suggest_gw "$addr" 2>/dev/null || true)"; fi
    if ! valid_ipv4 "$gw"; then prompt_ipv4 "Default gateway" "$gw" || return 1; gw="$PROMPT_RESULT"; fi
    if ! py_ip contains "$addr" "$gw" 2>/dev/null; then
      warn "Gateway $gw is not inside the subnet of $addr."
      confirm "Use it anyway?" n || return 1
    fi
    local dns_norm=""
    if ! dns_norm="$(normalize_dns_list "$dns")"; then
      ask "DNS servers (space separated)" "1.1.1.1 9.9.9.9" dns || return 1
      dns_norm="$(normalize_dns_list "$dns")" || { err "Invalid DNS list."; return 1; }
    fi
    dns="$dns_norm"
  else
    mode="dhcp"; addr=""; gw=""; dns=""
  fi

  if [[ "${VMBR_ENABLED:-no}" == "yes" && "$mode" == "static" ]]; then
    if py_ip overlap "$addr" "$VMBR_ADDR"; then
      err "Wi-Fi subnet ($addr) overlaps vmbr0 subnet ($VMBR_ADDR). Adjust defaults and rebuild."
      return 1
    fi
  fi

  WIFI_IFACE="$iface"; WIFI_MODE="$mode"; WIFI_ADDR="$addr"; WIFI_GW="$gw"
  WIFI_DNS="$dns"; WIFI_COUNTRY="$country"
  write_wpa_config "$iface" "$ssid" "$security" "$password" "$country" "$hidden" || return 1
  apply_config_files || { err "Failed to apply Wi-Fi configuration."; return 1; }
  sync_dnsmasq_service
  ok "Wi-Fi configuration written for $iface."
  if [[ "${IN_QUICK_SETUP:-no}" != "yes" ]]; then
    if confirm "Reload networking now to bring up Wi-Fi?" y; then
      reload_network && ok "Network reloaded." || warn "Network reload reported errors."
    fi
  fi
  return 0
}

menu_add "Connectivity" 10 "Wi-Fi setup wizard" "Interface, SSID, security, IPv4, DNS" configure_wifi_wizard
quick_add "Wi-Fi uplink" quick_apply_wifi
guided_add "Wi-Fi uplink — select interface, SSID, security and IPv4 settings" configure_wifi_wizard
