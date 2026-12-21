# =============================================================================
# FEATURE: Power management (TLP, thermald, cpupower)
# =============================================================================

power_enable_tlp() {
  if ! have systemctl; then warn "systemctl not available."; return 1; fi
  if systemctl cat tlp.service >/dev/null 2>&1; then
    if systemctl enable --now tlp >/dev/null 2>&1; then
      ok "TLP enabled and started."
    else
      err "Failed to enable/start TLP."
    fi
    systemctl --no-pager status tlp 2>&1 | head -n 12 || true
  else
    warn "tlp.service not found. Install the offline packages first."
    return 1
  fi
}

power_disable_tlp() {
  if have systemctl; then
    systemctl disable --now tlp >/dev/null 2>&1 && ok "TLP disabled and stopped." || warn "TLP was not running or not installed."
  else
    warn "systemctl not available."
  fi
}

power_enable_thermald() {
  if ! have systemctl; then warn "systemctl not available."; return 1; fi
  if systemctl cat thermald.service >/dev/null 2>&1; then
    if systemctl enable --now thermald >/dev/null 2>&1; then
      ok "thermald enabled and started."
    else
      err "Failed to enable/start thermald."
    fi
    systemctl --no-pager status thermald 2>&1 | head -n 12 || true
  else
    warn "thermald.service not found. Install the offline packages first."
    return 1
  fi
}

power_disable_thermald() {
  if have systemctl; then
    systemctl disable --now thermald >/dev/null 2>&1 && ok "thermald disabled and stopped." || warn "thermald was not running or not installed."
  else
    warn "systemctl not available."
  fi
}

show_cpu_power_info() {
  if have cpupower; then
    cpupower frequency-info 2>/dev/null | sed 's/^/  /' || true
    echo "  Current governors:"
    cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null | sort | uniq -c | sed 's/^/    /' || true
  else
    warn "cpupower is not installed."
  fi
}

power_mgmt_status() {
  local s st
  for s in tlp thermald; do
    if have systemctl; then
      st="$(systemctl is-active "$s" 2>/dev/null || true)"
      printf '  %-10s %s\n' "$s" "${st:-unknown}"
    else
      printf '  %-10s %s\n' "$s" "unknown"
    fi
  done
}

power_mgmt_menu() {
  while true; do
    ui_banner
    show_status_brief
    ui_section "Power management (TLP, thermald, CPU governor)"
    power_mgmt_status
    echo
    echo "  1) Laptop overview (battery, temperatures, services, TLP, cpupower)"
    echo "  2) Enable/start TLP power management"
    echo "  3) Disable/stop TLP"
    echo "  4) Enable/start thermald"
    echo "  5) Disable/stop thermald"
    echo "  6) CPU frequency / governor info"
    echo "  0) Back"
    local c
    ask "Choice" "" c || return 0
    case "$c" in
      1)
        echo "${C_BOLD}== Battery${C_RESET}"; show_battery
        echo "${C_BOLD}== Temperatures${C_RESET}"
        if have sensors; then sensors 2>/dev/null | sed 's/^/  /' || true; else echo "  lm-sensors not installed"; fi
        echo "${C_BOLD}== Services${C_RESET}"; power_mgmt_status
        if have tlp-stat; then echo "${C_BOLD}== TLP status${C_RESET}"; tlp-stat -s 2>/dev/null | sed 's/^/  /' | head -n 25 || true; fi
        if have cpupower; then echo "${C_BOLD}== cpupower${C_RESET}"; cpupower frequency-info 2>/dev/null | sed 's/^/  /' | head -n 20 || true; fi
        pause
        ;;
      2) power_enable_tlp; pause ;;
      3) power_disable_tlp; pause ;;
      4) power_enable_thermald; pause ;;
      5) power_disable_thermald; pause ;;
      6) show_cpu_power_info; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

quick_apply_power() {
  ui_section "Power management (preconfigured defaults)"
  if ! have systemctl; then
    warn "systemctl not available; skipping service configuration."
    return 1
  fi
  if [[ "${PROFILE_POWER_TLP:-yes}" == "yes" ]]; then
    power_enable_tlp
  else
    power_disable_tlp
  fi
  if [[ "${PROFILE_POWER_THERMALD:-yes}" == "yes" ]]; then
    power_enable_thermald
  else
    power_disable_thermald
  fi
  return 0
}

guided_power() {
  local enable_tlp="${PROFILE_POWER_TLP:-yes}" enable_thermald="${PROFILE_POWER_THERMALD:-yes}"
  if confirm "Apply the power-management defaults (TLP: $enable_tlp, thermald: $enable_thermald)?" y; then
    quick_apply_power
  else
    return 1
  fi
}

menu_add "Laptop" 10 "Power management" "TLP, thermald, CPU governor and battery" power_mgmt_menu
quick_add "Power management (TLP/thermald)" quick_apply_power
guided_add "Power management — enable TLP and thermald per defaults" guided_power
