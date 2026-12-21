# =============================================================================
# FEATURE: Hardware info toolkit (hwinfo, lshw, inxi, acpi, usbutils, lspci)
# =============================================================================

hardware_network_summary() {
  echo "== PCI network / wireless devices"
  if have lspci; then
    lspci -nnk 2>/dev/null | grep -iA3 -E 'network|wireless' | sed 's/^/  /' || true
  else
    warn "lspci not installed (pciutils)."
  fi
  echo "== USB devices"
  if have lsusb; then
    lsusb 2>/dev/null | sed 's/^/  /' || true
  fi
  if have hwinfo; then
    echo "== hwinfo (WLAN / network cards)"
    hwinfo --wlan --netcard 2>/dev/null | head -n 80 | sed 's/^/  /' || true
  fi
}

hardware_full_overview() {
  if have inxi; then
    echo "== inxi -Fxxxz"
    inxi -Fxxxz -c0 2>/dev/null | sed 's/^/  /' || true
  else
    warn "inxi not installed."
  fi
  if have lshw; then
    echo "== lshw -short"
    lshw -short 2>/dev/null | head -n 60 | sed 's/^/  /' || true
  fi
  if have hwinfo; then
    echo "== hwinfo --short"
    hwinfo --short 2>/dev/null | head -n 80 | sed 's/^/  /' || true
  fi
}

hardware_battery_summary() {
  echo "== Battery"
  show_battery
  if have acpi; then
    echo "== acpi -V"
    acpi -V 2>/dev/null | sed 's/^/  /' || true
  fi
}

hardware_info_menu() {
  while true; do
    ui_banner
    show_status_brief
    ui_section "Hardware info toolkit"
    ui_panel_begin "DIAGNOSTICS OPTIONS"
    ui_line "Identify Wi-Fi chipsets, firmware, USB and PCI devices." "$C_DIM"
    ui_line "Tools: lspci, lsusb, hwinfo, lshw, inxi, acpi" "$C_DIM"
    ui_panel_end
    echo
    echo "  1) PCI network devices + USB + hwinfo network cards"
    echo "  2) Full hardware overview (inxi, lshw, hwinfo)"
    echo "  3) Battery & ACPI summary"
    echo "  4) Wi-Fi driver / firmware hints"
    echo "  0) Back"
    local c
    ask "Choice" "" c || return 0
    case "$c" in
      1) hardware_network_summary; pause ;;
      2) hardware_full_overview; pause ;;
      3) hardware_battery_summary; pause ;;
      4) show_wifi_hardware_hints; pause ;;
      0|"") return 0 ;;
      *) err "Invalid choice." ;;
    esac
  done
}

menu_add "Hardware & diagnostics" 10 "Hardware info toolkit" "Chipsets, USB, PCI, inxi, lshw, hwinfo" hardware_info_menu
