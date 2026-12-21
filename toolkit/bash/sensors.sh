# =============================================================================
# FEATURE: Sensors & powertop
# =============================================================================

show_sensors_summary() {
  if have sensors; then
    sensors 2>/dev/null | sed 's/^/  /' || true
  else
    warn "lm-sensors is not installed."
  fi
}

run_sensors_detect() {
  if ! have sensors-detect; then
    warn "sensors-detect is not installed."
    return 1
  fi
  sensors-detect || true
}

run_powertop_report() {
  if ! have powertop; then
    warn "powertop is not installed."
    return 1
  fi
  info "Running powertop measurement for 5 seconds…"
  if powertop --time=5 --html=/var/log/powertop.html >/dev/null 2>&1; then
    ok "Report saved to /var/log/powertop.html"
  else
    warn "powertop report failed (some systems restrict MSR access)."
  fi
}

sensors_menu() {
  while true; do
    ui_banner
    show_status_brief
    ui_section "Sensors & powertop"
    echo "${C_BOLD}== Temperatures${C_RESET}"
    show_sensors_summary
    echo "${C_BOLD}== Battery${C_RESET}"
    show_battery
    echo
    echo "  1) Refresh sensor readings"
    echo "  2) Run sensors-detect (interactive)"
    echo "  3) Run powertop 5-second HTML report"
    echo "  0) Back"
    local c
    ask "Choice" "" c || return 0
    case "$c" in
      1) pause ;;
      2) confirm "Run sensors-detect now (interactive)?" n && run_sensors_detect; pause ;;
      3) run_powertop_report; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

menu_add "Laptop" 15 "Sensors & powertop" "Temperatures, sensors-detect, power report" sensors_menu
