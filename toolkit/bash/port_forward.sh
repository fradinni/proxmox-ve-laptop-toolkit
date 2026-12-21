# =============================================================================
# FEATURE: Port forwarding to VMs (DNAT rules in /etc/pve-wifi-forwards.conf)
# =============================================================================

ensure_forwards_file() {
  if [[ ! -f "$FORWARDS_FILE" ]]; then
    mkdir -p "$(dirname "$FORWARDS_FILE")"
    printf '# proto|external_port|vm_ip|internal_port|comment\n' > "$FORWARDS_FILE"
  fi
}

port_forward_menu() {
  BACKUP_DIR=""
  ui_section "Port forwarding (DNAT) to VMs"
  load_config
  if [[ "$VMBR_ENABLED" != "yes" || -z "$WIFI_IFACE" ]]; then
    warn "Configure the Wi-Fi uplink and vmbr0 NAT bridge first."
    return 1
  fi
  local had_forwards_file=no
  [[ -f "$FORWARDS_FILE" ]] && had_forwards_file=yes
  ensure_forwards_file
  if [[ "$had_forwards_file" == "no" && -n "${PROFILE_FORWARDS:-}" ]]; then
    BACKUP_DIR=""
    backup_file "$FORWARDS_FILE"
    import_profile_forwards
    if (( PROFILE_FORWARDS_ADDED > 0 )); then
      log_action "Added $PROFILE_FORWARDS_ADDED preconfigured port forward(s)"
      if [[ ! -x /usr/local/sbin/pve-wifi-nat ]] || /usr/local/sbin/pve-wifi-nat apply >/dev/null 2>&1; then
        info "Preconfigured port forwards added: $PROFILE_FORWARDS_ADDED"
      else
        warn "Preconfigured port forwards added, but applying NAT rules reported errors."
      fi
    fi
  fi

  while true; do
    ui_banner
    show_status_brief
    local wifi_ip bridge_ip
    wifi_ip="$(get_ipv4_of "$WIFI_IFACE")"
    bridge_ip="$(py_ip ip "$VMBR_ADDR" 2>/dev/null || echo "$VMBR_ADDR")"
    ui_section "Port forwards"
    ui_panel_begin "PUBLISHED SERVICES"
    ui_kv "Wi-Fi IP" "${wifi_ip:-not assigned}" "$C_WHITE"
    ui_kv "vmbr0 gateway" "${bridge_ip:-?}" "$C_WHITE"
    ui_panel_end
    echo

    local -a lines=()
    local line n=1
    mapfile -t lines < <(grep -vE '^[[:space:]]*(#|$)' "$FORWARDS_FILE" 2>/dev/null || true)
    if [[ ${#lines[@]} -eq 0 ]]; then
      echo "   ${C_DIM}(no port forwards defined yet)${C_RESET}"
    else
      printf '   %-3s %-5s %-7s -> %-15s %-6s %s\n' "#" "PROTO" "EXT" "VM IP" "INT" "COMMENT"
      for line in "${lines[@]}"; do
        IFS='|' read -r proto extport destip intport comment <<< "$line"
        printf '   %-3d %-5s %-7s -> %-15s %-6s %s\n' "$n" "${proto// /}" "${extport// /}" "${destip// /}" "${intport// /}" "${comment:-}"
        ((n++))
      done
    fi
    echo
    echo "   1) Add port forward"
    echo "   2) Delete port forward"
    echo "   3) Show active iptables NAT/forward rules"
    echo "   0) Back"
    local choice
    ask "Choice" "" choice || return 0
    case "$choice" in
      1)
        if [[ -r /var/lib/misc/dnsmasq.leases ]]; then
          echo
          echo "   Current dnsmasq leases (MAC, IP, hostname):"
          awk '{printf "     %s  %-15s  %s\n", $2, $3, $4}' /var/lib/misc/dnsmasq.leases 2>/dev/null || true
        fi
        local proto="" extport="" destip="" intport="" comment=""
        while true; do
          ask "Protocol [tcp/udp]" "tcp" proto || return 0
          proto="${proto,,}"
          [[ "$proto" == "tcp" || "$proto" == "udp" ]] && break
          err "Protocol must be tcp or udp."
        done
        while true; do
          ask "External port on the Wi-Fi IP (1-65535)" "" extport || return 0
          if [[ "$extport" =~ ^[0-9]+$ ]] && (( extport >= 1 && extport <= 65535 )); then break; fi
          err "Invalid port."
        done
        if grep -qE "^[[:space:]]*${proto}[[:space:]]*\|[[:space:]]*${extport}[[:space:]]*\|" "$FORWARDS_FILE" 2>/dev/null; then
          err "A $proto forward for external port $extport already exists."
          continue
        fi
        while true; do
          prompt_ipv4 "Destination VM IPv4 address" "" || return 0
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
        ask "Internal port on $destip" "$extport" intport || return 0
        if ! [[ "$intport" =~ ^[0-9]+$ ]] || (( intport < 1 || intport > 65535 )); then
          err "Invalid internal port."
          continue
        fi
        ask "Comment (optional)" "" comment || true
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
        pause
        ;;
      2)
        if [[ ${#lines[@]} -eq 0 ]]; then info "No forwards to delete."; pause; continue; fi
        local del
        ask "Delete which number? (0 to cancel)" "" del || continue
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
        pause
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

import_profile_forwards() {
  PROFILE_FORWARDS_ADDED=0
  PROFILE_FORWARDS_SKIPPED=0
  ensure_forwards_file
  local proto extport vmip intport comment bridge_ip
  bridge_ip="$(py_ip ip "$VMBR_ADDR" 2>/dev/null || true)"
  while IFS='|' read -r proto extport vmip intport comment; do
    [[ -z "${proto//[[:space:]]/}" ]] && continue
    [[ "${proto:0:1}" == "#" ]] && continue
    proto="${proto//[[:space:]]/}"; proto="${proto,,}"
    extport="${extport//[[:space:]]/}"
    vmip="${vmip//[[:space:]]/}"
    intport="${intport//[[:space:]]/}"
    if [[ "$proto" != "tcp" && "$proto" != "udp" ]]; then
      warn "Skipping forward with invalid protocol: $proto"; PROFILE_FORWARDS_SKIPPED=$((PROFILE_FORWARDS_SKIPPED+1)); continue
    fi
    if ! [[ "$extport" =~ ^[0-9]+$ ]] || (( extport < 1 || extport > 65535 )) \
       || ! [[ "$intport" =~ ^[0-9]+$ ]] || (( intport < 1 || intport > 65535 )); then
      warn "Skipping forward with invalid ports: $proto $extport -> $vmip:$intport"; PROFILE_FORWARDS_SKIPPED=$((PROFILE_FORWARDS_SKIPPED+1)); continue
    fi
    if ! valid_ipv4 "$vmip" || ! py_ip contains "$VMBR_ADDR" "$vmip" 2>/dev/null || [[ "$vmip" == "$bridge_ip" ]]; then
      warn "Skipping forward to $vmip (not a usable VM address inside $VMBR_ADDR)"; PROFILE_FORWARDS_SKIPPED=$((PROFILE_FORWARDS_SKIPPED+1)); continue
    fi
    if grep -qE "^[[:space:]]*${proto}[[:space:]]*\|[[:space:]]*${extport}[[:space:]]*\|" "$FORWARDS_FILE" 2>/dev/null; then
      PROFILE_FORWARDS_SKIPPED=$((PROFILE_FORWARDS_SKIPPED+1)); continue
    fi
    comment="${comment//|/}"; comment="${comment//#/}"
    printf '%s|%s|%s|%s|%s\n' "$proto" "$extport" "$vmip" "$intport" "$comment" >> "$FORWARDS_FILE"
    PROFILE_FORWARDS_ADDED=$((PROFILE_FORWARDS_ADDED+1))
  done <<< "${PROFILE_FORWARDS:-}"
  return 0
}

quick_apply_port_forwards() {
  ui_section "Port forwarding (preconfigured defaults)"
  if [[ "$VMBR_ENABLED" != "yes" || -z "$WIFI_IFACE" ]]; then
    warn "Wi-Fi + vmbr0 NAT are not configured; skipping preconfigured port forwards."
    return 1
  fi
  if [[ -z "${PROFILE_FORWARDS:-}" ]]; then
    info "No preconfigured port forwards in the defaults."
    return 0
  fi
  ensure_forwards_file
  BACKUP_DIR=""
  backup_file "$FORWARDS_FILE"
  import_profile_forwards
  log_action "Applied $PROFILE_FORWARDS_ADDED preconfigured port forward(s)"
  if [[ -x /usr/local/sbin/pve-wifi-nat ]]; then
    /usr/local/sbin/pve-wifi-nat apply 2>/dev/null || warn "NAT rules will be applied on the next network reload."
  fi
  ok "Port forwards: ${PROFILE_FORWARDS_ADDED} added, ${PROFILE_FORWARDS_SKIPPED} already present or skipped."
  return 0
}

guided_port_forwards() {
  ui_section "Port forwarding to VMs (guided)"
  load_config
  if [[ "$VMBR_ENABLED" != "yes" || -z "$WIFI_IFACE" ]]; then
    warn "Configure the Wi-Fi uplink and vmbr0 NAT bridge first; skipping port forwarding."
    return 1
  fi
  if [[ -n "${PROFILE_FORWARDS:-}" ]]; then
    if confirm "Apply the preconfigured port forwards from the defaults now?" y; then
      quick_apply_port_forwards || true
    fi
  fi
  port_forward_menu
}

menu_add "Virtual machines" 20 "Port forwarding to VMs" "Publish VM services on the Wi-Fi IP" port_forward_menu
quick_add "Port forwarding to VMs" quick_apply_port_forwards
guided_add "Port forwarding to VMs — publish VM services on the Wi-Fi IP" guided_port_forwards
