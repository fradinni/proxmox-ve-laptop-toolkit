# =============================================================================
# FEATURE: Wi-Fi diagnostics tools (wavemon, wireless-tools, net-tools)
# =============================================================================

wifi_tools_show_status() {
  load_config
  echo "== Interfaces"
  ip -br addr 2>/dev/null | sed 's/^/  /' || ifconfig 2>/dev/null | sed 's/^/  /' || true
  if [[ -n "$WIFI_IFACE" ]]; then
    echo "== iw dev $WIFI_IFACE link"
    if have iw; then iw dev "$WIFI_IFACE" link 2>/dev/null | sed 's/^/  /' || true; fi
    echo "== iwconfig $WIFI_IFACE"
    if have iwconfig; then iwconfig "$WIFI_IFACE" 2>/dev/null | sed 's/^/  /' || true; fi
  fi
  if have rfkill; then
    echo "== rfkill list"
    rfkill list 2>/dev/null | sed 's/^/  /' || true
  fi
}

wifi_tools_power_save() {
  load_config
  if [[ -z "$WIFI_IFACE" ]]; then
    warn "No Wi-Fi interface configured."
    return 1
  fi
  if ! have iw; then
    warn "iw is not installed."
    return 1
  fi
  echo "Current power save on $WIFI_IFACE: $(iw dev "$WIFI_IFACE" get power_save 2>/dev/null || echo unknown)"
  if confirm "Disable Wi-Fi power saving on $WIFI_IFACE now? (the managed network config already applies this on every reload)" y; then
    iw dev "$WIFI_IFACE" set power_save off 2>/dev/null && ok "Power save disabled." || warn "Could not change power save."
  fi
}

wifi_tools_menu() {
  while true; do
    ui_banner
    load_config
    show_status_brief
    ui_section "Wi-Fi diagnostics tools"
    ui_panel_begin "TOOLS IN THIS BUILD"
    ui_kv "Wireless" "iw, iwconfig, iwlist, rfkill, wavemon" "$C_WHITE"
    ui_kv "Classic network" "ifconfig, netstat (net-tools)" "$C_WHITE"
    ui_panel_end
    echo
    echo "  1) Show wireless link and interface addresses"
    echo "  2) Wi-Fi power saving status / disable"
    echo "  3) Wi-Fi driver & firmware hints"
    echo "  0) Back   ${C_DIM}(wavemon can be started directly from the shell)${C_RESET}"
    local c
    ask "Choice" "" c || return 0
    case "$c" in
      1) wifi_tools_show_status; pause ;;
      2) wifi_tools_power_save; pause ;;
      3) show_wifi_hardware_hints; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

menu_add "Hardware & diagnostics" 20 "Wi-Fi diagnostics tools" "iw, iwconfig, rfkill, wavemon, net-tools" wifi_tools_menu
