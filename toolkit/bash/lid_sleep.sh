# =============================================================================
# FEATURE: Lid close & sleep control
# =============================================================================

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
    ui_banner
    show_status_brief
    ui_section "Lid close & sleep settings"
    lid_sleep_status
    echo
    echo "  1) Prevent sleep when the lid is closed (recommended for a Proxmox laptop)"
    echo "  2) Restore default lid/sleep behavior"
    echo "  0) Back"
    local c
    ask "Choice" "" c || return 0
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

quick_apply_lid() {
  ui_section "Lid close & sleep (preconfigured default)"
  if [[ "${PROFILE_LID_KEEP_AWAKE:-yes}" == "yes" ]]; then
    enable_lid_ignore
  else
    disable_lid_ignore
  fi
}

guided_lid() {
  if [[ "${PROFILE_LID_KEEP_AWAKE:-yes}" == "yes" ]]; then
    confirm "Keep the laptop awake when the lid is closed (default: yes)?" y || return 1
    enable_lid_ignore
  else
    info "The preconfigured default keeps the standard suspend-on-lid-close behaviour."
    if confirm "Restore the default lid/sleep behaviour now?" y; then
      disable_lid_ignore
    fi
  fi
}

menu_add "Laptop" 20 "Lid close & sleep" "Keep awake with the lid shut / restore defaults" lid_sleep_menu
quick_add "Lid close & sleep" quick_apply_lid
guided_add "Lid close & sleep — keep awake with the lid closed (per defaults)" guided_lid
