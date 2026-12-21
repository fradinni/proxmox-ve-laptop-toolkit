# =============================================================================
# FEATURE: VM bridge & NAT (vmbr0) — dnsmasq DHCP/DNS, sysctl, NAT config
# =============================================================================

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
        # DHCP mode: follow the DNS servers that the DHCP client writes to /etc/resolv.conf.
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
      if systemctl restart dnsmasq >/dev/null 2>&1; then
        ok "dnsmasq enabled and restarted (VM DHCP/DNS on vmbr0)."
      else
        err "dnsmasq failed to start:"
        systemctl status dnsmasq --no-pager -l 2>&1 | tail -n 20 || true
        journalctl -u dnsmasq -n 20 --no-pager 2>/dev/null || true
        return 1
      fi
    elif have service; then
      if service dnsmasq restart >/dev/null 2>&1; then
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

# -----------------------------------------------------------------------------
# vmbr0 settings wizard (prefilled with builder defaults and current values)
# -----------------------------------------------------------------------------
prompt_vmbr_settings() {
  local wifi_iface="${1:-$WIFI_IFACE}"
  echo
  ui_panel_begin "VM BRIDGE / NAT SETTINGS"
  ui_line "Wi-Fi cannot be bridged directly (802.11 limitation). VMs attach to" "$C_DIM"
  ui_line "vmbr0, which routes + NATs their traffic through ${wifi_iface:-the Wi-Fi uplink}." "$C_DIM"
  ui_panel_end

  local default_addr="${VMBR_ADDR:-}"
  if [[ "$VMBR_ENABLED" != "yes" || -z "$default_addr" ]]; then
    if [[ -n "${PROFILE_VMBR_ADDR:-}" ]] && valid_cidr "$PROFILE_VMBR_ADDR"; then
      default_addr="$PROFILE_VMBR_ADDR"
    else
      default_addr="10.10.10.1/24"
    fi
  fi
  local addr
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

  local def_start="" def_end="" start="" end=""
  read -r def_start def_end < <(py_ip suggest_dhcp "$VMBR_ADDR" 2>/dev/null) || true
  if [[ -z "$def_start" || -z "$def_end" ]]; then
    warn "The subnet $VMBR_ADDR is too small to allocate a DHCP range (a /30 has no spare addresses)."
    info "DHCP/DNS for VMs will be disabled; configure VM addresses statically."
    VMBR_DHCP_ENABLED="no"
    VMBR_DHCP_START=""
    VMBR_DHCP_END=""
    return 0
  fi
  local prof_start="${PROFILE_VMBR_DHCP_START:-}" prof_end="${PROFILE_VMBR_DHCP_END:-}"
  if [[ "$VMBR_ENABLED" == "yes" && -n "$VMBR_DHCP_START" && -n "$VMBR_DHCP_END" ]] \
     && py_ip valid_dhcp_range "$VMBR_ADDR" "$VMBR_DHCP_START" "$VMBR_DHCP_END" 2>/dev/null; then
    start="$VMBR_DHCP_START"; end="$VMBR_DHCP_END"
  elif [[ -n "$prof_start" && -n "$prof_end" ]] \
       && py_ip valid_dhcp_range "$VMBR_ADDR" "$prof_start" "$prof_end" 2>/dev/null; then
    start="$prof_start"; end="$prof_end"
  elif [[ -n "$VMBR_DHCP_START" && -n "$VMBR_DHCP_END" ]] \
       && py_ip valid_dhcp_range "$VMBR_ADDR" "$VMBR_DHCP_START" "$VMBR_DHCP_END" 2>/dev/null; then
    start="$VMBR_DHCP_START"; end="$VMBR_DHCP_END"
  else
    start="$def_start"; end="$def_end"
  fi

  local dhcp_default="y"
  if [[ "$VMBR_ENABLED" == "yes" && "${VMBR_DHCP_ENABLED:-no}" != "yes" ]]; then
    dhcp_default="n"
  elif [[ "$VMBR_ENABLED" != "yes" && "${PROFILE_VMBR_DHCP:-yes}" != "yes" ]]; then
    dhcp_default="n"
  fi
  if confirm "Enable DHCP + DNS server for VMs on vmbr0 (dnsmasq)?" "$dhcp_default"; then
    VMBR_DHCP_ENABLED="yes"
    while true; do
      prompt_ipv4 "DHCP range start" "$start" || return 1
      local s="$PROMPT_RESULT"
      prompt_ipv4 "DHCP range end" "$end" || return 1
      local e="$PROMPT_RESULT"
      if ! py_ip valid_dhcp_range "$VMBR_ADDR" "$s" "$e" 2>/dev/null; then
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

configure_vmbr_wizard() {
  BACKUP_DIR=""
  ui_section "VM bridge & NAT setup (vmbr0)"
  if ! ensure_vmbr_tools; then return 1; fi
  load_config
  if [[ -z "$WIFI_IFACE" ]]; then
    warn "No Wi-Fi interface is configured yet. Run the Wi-Fi setup wizard first."
    return 1
  fi
  local uplink_ip
  uplink_ip="$(get_ipv4_of "$WIFI_IFACE")"
  ui_panel_begin "CURRENT STATE"
  ui_kv "Wi-Fi uplink" "$WIFI_IFACE ($WIFI_MODE) · IP ${uplink_ip:-not assigned}" "$C_WHITE"
  ui_kv "vmbr0 state" "${VMBR_ENABLED} · ${VMBR_ADDR:-none} · VM DHCP ${VMBR_DHCP_ENABLED:-no}" "$C_WHITE"
  ui_panel_end
  echo
  dim "Wi-Fi (802.11 infrastructure mode) cannot be bridged like Ethernet, so vmbr0 is an"
  dim "internal bridge (no physical port) and the host routes + NATs VM traffic over Wi-Fi."

  if [[ "$VMBR_ENABLED" == "yes" ]]; then
    echo
    echo "  1) Reconfigure vmbr0 / NAT / VM DHCP"
    echo "  2) Disable vmbr0 / NAT (remove bridge and VM DHCP/DNS config)"
    echo "  0) Cancel"
    local c
    ask "Choice" "" c || return 1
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
      echo "  Attach a VM NIC to bridge 'vmbr0' (Proxmox UI: VM -> Hardware -> Network Device)."
      if [[ "$VMBR_DHCP_ENABLED" == "yes" ]]; then
        echo "  VMs get DHCP in $VMBR_DHCP_START - $VMBR_DHCP_END, gateway/DNS $(py_ip ip "$VMBR_ADDR")."
      else
        echo "  Configure VMs statically in $(py_ip network "$VMBR_ADDR") with gateway $(py_ip ip "$VMBR_ADDR")."
      fi
    fi
  else
    info "Configuration saved. Use 'Reload networking' from the menu or reboot to apply."
  fi
  return 0
}

quick_apply_vm_bridge() {
  ui_section "VM bridge & NAT (preconfigured defaults)"
  ensure_vmbr_tools || return 1
  if [[ -z "$WIFI_IFACE" ]]; then
    warn "No Wi-Fi uplink is configured yet; skipping vmbr0 for now. Run the Wi-Fi step first."
    return 1
  fi
  local addr="${PROFILE_VMBR_ADDR:-10.10.10.1/24}"
  local start="${PROFILE_VMBR_DHCP_START:-10.10.10.100}"
  local end="${PROFILE_VMBR_DHCP_END:-10.10.10.200}"
  if ! valid_cidr "$addr"; then
    err "Default vmbr0 address '$addr' is not a valid CIDR."
    return 1
  fi
  if [[ "$WIFI_MODE" == "static" && -n "$WIFI_ADDR" ]]; then
    if py_ip overlap "$WIFI_ADDR" "$addr"; then
      err "vmbr0 subnet ($addr) overlaps the Wi-Fi subnet ($WIFI_ADDR). Adjust the defaults and rebuild."
      return 1
    fi
  fi
  VMBR_ADDR="$addr"
  if [[ "${PROFILE_VMBR_DHCP:-yes}" == "yes" ]]; then
    local ok_range=no
    if [[ -n "$start" && -n "$end" ]] && py_ip valid_dhcp_range "$addr" "$start" "$end" 2>/dev/null; then
      ok_range=yes
    else
      read -r start end < <(py_ip suggest_dhcp "$addr" 2>/dev/null) || true
      if [[ -n "$start" && -n "$end" ]] && py_ip valid_dhcp_range "$addr" "$start" "$end" 2>/dev/null; then
        ok_range=yes
      fi
    fi
    if [[ "$ok_range" == "yes" ]]; then
      VMBR_DHCP_ENABLED="yes"; VMBR_DHCP_START="$start"; VMBR_DHCP_END="$end"
    else
      warn "Subnet $addr is too small for a DHCP range; continuing without VM DHCP/DNS."
      VMBR_DHCP_ENABLED="no"; VMBR_DHCP_START=""; VMBR_DHCP_END=""
    fi
  else
    VMBR_DHCP_ENABLED="no"; VMBR_DHCP_START=""; VMBR_DHCP_END=""
  fi
  VMBR_ENABLED="yes"
  BACKUP_DIR=""
  apply_config_files || return 1
  sync_dnsmasq_service
  ok "vmbr0 = ${VMBR_ADDR} · VM DHCP/DNS: ${VMBR_DHCP_ENABLED}${VMBR_DHCP_START:+ ($VMBR_DHCP_START - $VMBR_DHCP_END)}"
  return 0
}

menu_add "Virtual machines" 10 "VM bridge & NAT (vmbr0)" "Routed NAT bridge + VM DHCP/DNS" configure_vmbr_wizard
quick_add "VM bridge & NAT (vmbr0)" quick_apply_vm_bridge
guided_add "VM bridge & NAT (vmbr0) — routed internal bridge for VMs" configure_vmbr_wizard
