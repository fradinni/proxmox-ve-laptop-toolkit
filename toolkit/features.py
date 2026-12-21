"""PVE Laptop Toolkit — feature catalog, defaults schema and validation.

This module is the single source of truth for what the builder can include in
the generated Proxmox script.  It has no third-party dependencies.
"""
from __future__ import annotations

import ipaddress
import re
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional, Tuple

APP_NAME = "PVE Laptop Toolkit"
APP_VERSION = "1.0.0"


@dataclass(frozen=True)
class Feature:
    id: str
    title: str
    category: str
    tagline: str
    description: str
    bullets: Tuple[str, ...]
    packages: Tuple[str, ...] = ()
    requires: Tuple[str, ...] = ()
    default_enabled: bool = True
    configurable: bool = False
    config_label: str = ""
    config_files: Tuple[str, ...] = ()
    notes: str = ""
    icon: str = "•"


# Order of features is also their display order in the app.
FEATURES: Tuple[Feature, ...] = (
    Feature(
        id="wifi",
        title="Wi-Fi uplink",
        category="Connectivity",
        tagline="Persistent Wi-Fi using wpa_supplicant + ifupdown2 (no NetworkManager)",
        description=(
            "Turns a wireless interface into the Proxmox host's primary uplink. The wizard "
            "detects Wi-Fi hardware, scans nearby networks (or lets you type an SSID), asks "
            "for the security type, password, country code and IPv4 settings, then writes a "
            "managed block in /etc/network/interfaces together with a root-only wpa_supplicant "
            "profile. On every boot it unblocks rfkill, sets the regulatory domain, waits for "
            "association, updates /etc/hosts and /etc/resolv.conf, disables Wi-Fi power saving "
            "and applies NAT rules."
        ),
        bullets=(
            "WPA2/WPA3-Personal (PSK), WPA3-SAE and open networks; optional hidden SSID",
            "Static IPv4 (CIDR + gateway + DNS) or DHCP, with validation and subnet checks",
            "Country/regulatory domain and rfkill unblocking handled automatically",
            "Credentials are stored root-only (0600); config changes are backed up and rolled back if validation fails",
        ),
        packages=("wpasupplicant", "wireless-regdb", "iw", "rfkill"),
        configurable=True,
        config_label="Wi-Fi connection defaults",
        config_files=(
            "/etc/network/interfaces",
            "/etc/wpa_supplicant/wpa_supplicant-<iface>.conf",
            "/etc/default/pve-wifi",
            "/usr/local/sbin/pve-wifi-wait.sh",
            "/usr/local/sbin/pve-wifi-apply-host.sh",
        ),
        notes=(
            "The Wi-Fi password is never stored in the generated script or in defaults — "
            "it is asked when you run the Wi-Fi wizard or quick setup on the Proxmox host. "
            "Use the local console for the first setup: reloading networking drops SSH over Wi-Fi."
        ),
        icon="≋",
    ),
    Feature(
        id="vm_bridge",
        title="VM bridge & NAT (vmbr0)",
        category="Virtual machines",
        tagline="Routed internal vmbr0 bridge with NAT and optional DHCP/DNS for VMs",
        description=(
            "802.11 infrastructure Wi-Fi cannot be bridged at layer 2, so this creates vmbr0 "
            "as an internal Linux bridge on a private IPv4 subnet and routes/NATs VM traffic "
            "out through the Wi-Fi interface. Optional dnsmasq provides DHCP and DNS to VMs "
            "on vmbr0; persistent iptables chains (PVE-WIFI-NAT / PVE-WIFI-FWD) and "
            "net.ipv4.ip_forward are applied on every network reload."
        ),
        bullets=(
            "Creates vmbr0 (bridge-ports none) with your chosen private IPv4 address",
            "MASQUERADE + FORWARD rules in dedicated iptables chains, reapplied on boot",
            "Optional dnsmasq DHCP range (default .100–.200, 12 h lease) and DNS for VMs",
            "Warns when the Proxmox firewall is enabled, since it can block the NAT path",
        ),
        packages=("dnsmasq",),
        requires=("wifi",),
        configurable=True,
        config_label="VM bridge & NAT defaults",
        config_files=(
            "/etc/network/interfaces",
            "/etc/dnsmasq.d/pve-wifi-vmbr0.conf",
            "/etc/sysctl.d/99-pve-wifi-nat.conf",
            "/usr/local/sbin/pve-wifi-nat",
        ),
        notes=(
            "Attach VM network devices to bridge vmbr0. Without DHCP, configure VMs statically "
            "inside the vmbr0 subnet with the vmbr0 host IP as gateway."
        ),
        icon="⇄",
    ),
    Feature(
        id="port_forward",
        title="Port forwarding to VMs",
        category="Virtual machines",
        tagline="Publish VM services on the laptop's Wi-Fi IP using DNAT rules",
        description=(
            "Adds a port-forwarding manager on top of vmbr0 NAT. Rules map a TCP or UDP port "
            "on the Wi-Fi IP to a VM IP and port. They are stored in /etc/pve-wifi-forwards.conf "
            "and rendered as iptables DNAT + FORWARD ACCEPT rules in the dedicated PVE-WIFI-PF "
            "and PVE-WIFI-FWD chains, so they survive network reloads."
        ),
        bullets=(
            "Add, delete and inspect TCP/UDP port forwards from a menu",
            "Rules validated against the vmbr0 subnet with duplicate detection",
            "Optional preconfigured rules in defaults (applied by quick setup)",
            "Shows active iptables NAT/forward rules for troubleshooting",
        ),
        requires=("vm_bridge",),
        default_enabled=False,
        configurable=True,
        config_label="Port forwarding rules",
        config_files=("/etc/pve-wifi-forwards.conf", "/usr/local/sbin/pve-wifi-nat"),
        notes="Incoming connections are forwarded from your Wi-Fi IP; your router may also need port forwarding to the laptop.",
        icon="⇥",
    ),
    Feature(
        id="dns_hosts",
        title="DNS & /etc/hosts tools",
        category="Connectivity",
        tagline="Set DNS servers, keep hostname mapping current, test resolution",
        description=(
            "Adds maintenance tools to change DNS servers (saved to /etc/default/pve-wifi and "
            "written to /etc/resolv.conf), update the hostname → IP mapping in /etc/hosts after "
            "an address change, and quickly test name resolution. The DNS servers from your "
            "Wi-Fi defaults are applied automatically by the Wi-Fi hook as well."
        ),
        bullets=(
            "Change and persist DNS servers",
            "Refresh /etc/hosts when the Wi-Fi IP changes",
            "Test hostname and public DNS resolution",
        ),
        icon="⌂",
    ),
    Feature(
        id="lid_sleep",
        title="Lid close & sleep control",
        category="Laptop",
        tagline="Keep the Proxmox laptop awake when the lid is closed",
        description=(
            "Writes a systemd-logind drop-in that ignores the lid switch on AC power, battery "
            "and when docked, masks sleep/suspend/hibernate targets, and reloads systemd-logind. "
            "The laptop keeps serving VMs with the lid shut. The previous behavior can be "
            "restored at any time from the menu."
        ),
        bullets=(
            "Ignores lid-close events and masks sleep targets",
            "Shows current logind lid settings, sleep target state and ACPI lid state",
            "One-click restore of the default suspend-on-lid-close behavior",
        ),
        configurable=True,
        config_label="Lid & sleep default",
        config_files=("/etc/systemd/logind.conf.d/99-pve-laptop-lid.conf",),
        icon="☾",
    ),
    Feature(
        id="power_mgmt",
        title="Power management (TLP & thermald)",
        category="Laptop",
        tagline="Battery tuning, thermal daemon and CPU frequency insights",
        description=(
            "Installs TLP (laptop power/battery management), thermald (thermal daemon, mainly "
            "for Intel laptops) and cpupower. Adds a menu to enable or disable TLP and thermald, "
            "and to inspect CPU frequency/governor information. Quick setup and guided setup "
            "can enable the services according to your defaults."
        ),
        bullets=(
            "Enable/disable TLP and thermald services with status output",
            "Show cpupower frequency and scaling governor information",
            "Defaults control whether TLP and thermald are turned on during quick/guided setup",
        ),
        packages=("tlp", "thermald", "linux-cpupower"),
        configurable=True,
        config_label="Power management defaults",
        notes="TLP applies a conservative battery profile by default; review /etc/tlp.conf later if you need custom thresholds.",
        icon="✦",
    ),
    Feature(
        id="sensors",
        title="Sensors & powertop",
        category="Laptop",
        tagline="Temperatures, battery overview and 5-second power reports",
        description=(
            "Installs lm-sensors and powertop. Adds a menu showing temperatures, battery state, "
            "running sensors-detect, and generating a 5-second powertop HTML report saved to "
            "/var/log/powertop.html."
        ),
        bullets=(
            "Live temperature readings and interactive sensors-detect",
            "Battery capacity/status overview from sysfs (and acpi when installed)",
            "Powertop HTML report at /var/log/powertop.html",
        ),
        packages=("lm-sensors", "powertop"),
        icon="◉",
    ),
    Feature(
        id="hardware_info",
        title="Hardware info toolkit",
        category="Hardware & diagnostics",
        tagline="Identify Wi-Fi chipsets, firmware, USB and PCI devices",
        description=(
            "Installs hwinfo, lshw, inxi, acpi and usbutils (lsusb), and adds a hardware "
            "overview menu: PCI network devices, USB devices, lspci, lshw, hwinfo, inxi and "
            "battery info. Useful to diagnose missing Wi-Fi drivers or firmware."
        ),
        bullets=(
            "PCI/network device listing with kernel driver in use",
            "USB, lspci, lshw, hwinfo, inxi and acpi summaries",
            "Wi-Fi driver/firmware hints in the diagnostics menu",
        ),
        packages=("hwinfo", "lshw", "inxi", "acpi", "usbutils"),
        icon="❖",
    ),
    Feature(
        id="wifi_tools",
        title="Wi-Fi diagnostics tools",
        category="Hardware & diagnostics",
        tagline="wavemon, wireless-tools (iwconfig/iwlist) and net-tools",
        description=(
            "Installs wavemon, wireless-tools and net-tools. Adds a small menu to check and "
            "disable Wi-Fi power saving, and show wireless link details with iw/iwconfig, "
            "rfkill and interface addresses."
        ),
        bullets=(
            "Inspect and disable Wi-Fi power saving on the configured interface",
            "iwconfig / iw / rfkill quick view, wavemon available on the CLI",
            "ifconfig / netstat available for classic network checks",
        ),
        packages=("wavemon", "wireless-tools", "net-tools"),
        icon="⌁",
    ),
)

FEATURES_BY_ID: Dict[str, Feature] = {f.id: f for f in FEATURES}
FEATURE_IDS: Tuple[str, ...] = tuple(f.id for f in FEATURES)

CATEGORIES: Tuple[str, ...] = (
    "Connectivity",
    "Virtual machines",
    "Laptop",
    "Hardware & diagnostics",
)


# ---------------------------------------------------------------------------
# Default profile schema
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class FieldSpec:
    key: str
    label: str
    kind: str  # text | select | bool | list
    default: Any
    help: str
    choices: Tuple[Tuple[str, str], ...] = ()  # (value, label)
    placeholder: str = ""
    validate: Optional[Callable[[Any, Dict[str, Any]], Optional[str]]] = None


def _valid_cidr(value: str) -> bool:
    try:
        iface = ipaddress.IPv4Interface(value)
    except Exception:
        return False
    return (
        1 <= iface.network.prefixlen <= 30
        and not iface.ip.is_loopback
        and not iface.ip.is_multicast
        and not iface.ip.is_unspecified
        and iface.ip != iface.network.network_address
        and iface.ip != iface.network.broadcast_address
    )


def _valid_ipv4(value: str) -> bool:
    try:
        ip = ipaddress.IPv4Address(value)
    except Exception:
        return False
    return not (ip.is_loopback or ip.is_multicast or ip.is_unspecified)


def validate_dns_list(value: str) -> Optional[str]:
    items = value.replace(",", " ").split()
    if not items:
        return "Enter at least one DNS server (e.g. 1.1.1.1 9.9.9.9)."
    for item in items:
        try:
            ipaddress.ip_address(item)
        except Exception:
            return f"'{item}' is not a valid IPv4 or IPv6 address."
    return None


def validate_forward(rule: Dict[str, Any], vmbr_addr: str = "") -> Optional[str]:
    proto = str(rule.get("proto", "")).lower()
    if proto not in ("tcp", "udp"):
        return "Protocol must be tcp or udp."
    for key, label in (("ext_port", "External port"), ("int_port", "Internal port")):
        raw = str(rule.get(key, ""))
        if not raw.isdigit() or not (1 <= int(raw) <= 65535):
            return f"{label} must be a number between 1 and 65535."
    ip_raw = str(rule.get("vm_ip", ""))
    if not _valid_ipv4(ip_raw):
        return "VM IP must be a valid IPv4 address (e.g. 10.10.10.50)."
    if vmbr_addr:
        try:
            iface = ipaddress.IPv4Interface(vmbr_addr)
            ip = ipaddress.IPv4Address(ip_raw)
            if ip not in iface.network:
                return f"VM IP must be inside the vmbr0 subnet {iface.network}."
            if ip == iface.ip:
                return "VM IP cannot be the vmbr0 host IP."
            if ip in (iface.network.network_address, iface.network.broadcast_address):
                return "VM IP cannot be the network or broadcast address."
        except Exception:
            pass
    return None


def _v_iface(v: Any, _: Dict[str, Any]) -> Optional[str]:
    s = str(v).strip()
    if s == "auto" or s == "":
        return None
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", s):
        return "Interface must be 'auto' or a Linux interface name such as wlan0."
    return None


def _v_ssid(v: Any, _: Dict[str, Any]) -> Optional[str]:
    s = str(v)
    if len(s.encode("utf-8")) > 32:
        return "SSID must be at most 32 bytes."
    return None


def _v_country(v: Any, _: Dict[str, Any]) -> Optional[str]:
    s = str(v).strip().upper()
    if s == "":
        return None
    if not re.fullmatch(r"[A-Z]{2}", s):
        return "Country code must be 2 letters (e.g. FR) or blank."
    return None


def _v_wifi_addr(v: Any, _data: Dict[str, Any]) -> Optional[str]:
    s = str(v).strip()
    if not s:
        return None  # blank = ask on the Proxmox host
    if not _valid_cidr(s):
        return "Use a valid IPv4 CIDR (prefix /1–/30, not network/broadcast), e.g. 192.168.1.50/24."
    return None


def _v_wifi_gw(v: Any, data: Dict[str, Any]) -> Optional[str]:
    s = str(v).strip()
    if not s:
        return None
    if not _valid_ipv4(s):
        return "Gateway must be a valid IPv4 address."
    addr = str(data.get("address", "")).strip()
    if data.get("mode") == "static" and addr and _valid_cidr(addr):
        if ipaddress.IPv4Address(s) not in ipaddress.IPv4Interface(addr).network:
            return f"Gateway {s} is outside the subnet of {addr}."
    return None


def _v_plain_dns(v: Any, _: Dict[str, Any]) -> Optional[str]:
    return validate_dns_list(str(v))


def _v_vmbr_addr(v: Any, _: Dict[str, Any]) -> Optional[str]:
    s = str(v).strip()
    if not _valid_cidr(s):
        return "Use a private IPv4 CIDR such as 10.10.10.1/24 (prefix /1–/30)."
    return None


def _v_dhcp_start(v: Any, data: Dict[str, Any]) -> Optional[str]:
    if not data.get("dhcp"):
        return None
    s = str(v).strip()
    addr = str(data.get("address", "")).strip()
    if not _valid_ipv4(s):
        return "DHCP start must be a valid IPv4 address."
    if _valid_cidr(addr):
        iface = ipaddress.IPv4Interface(addr)
        ip = ipaddress.IPv4Address(s)
        if ip not in iface.network or ip == iface.ip or ip in (iface.network.network_address, iface.network.broadcast_address):
            return f"DHCP start must be a usable host address inside {iface.network} (not the bridge IP)."
    return None


def _v_dhcp_end(v: Any, data: Dict[str, Any]) -> Optional[str]:
    if not data.get("dhcp"):
        return None
    s = str(v).strip()
    if not _valid_ipv4(s):
        return "DHCP end must be a valid IPv4 address."
    start = str(data.get("dhcp_start", "")).strip()
    addr = str(data.get("address", "")).strip()
    if _valid_ipv4(start) and int(ipaddress.IPv4Address(s)) < int(ipaddress.IPv4Address(start)):
        return "DHCP end must be greater than or equal to DHCP start."
    if _valid_cidr(addr):
        iface = ipaddress.IPv4Interface(addr)
        ip = ipaddress.IPv4Address(s)
        if ip not in iface.network or ip == iface.ip or ip in (iface.network.network_address, iface.network.broadcast_address):
            return f"DHCP end must be a usable host address inside {iface.network} (not the bridge IP)."
    return None


WIFI_FIELDS: Tuple[FieldSpec, ...] = (
    FieldSpec("iface", "Wi-Fi interface", "text", "auto",
              "Use 'auto' to detect the wireless interface (or ask if several exist), or type a name like wlan0.",
              placeholder="auto", validate=_v_iface),
    FieldSpec("ssid", "Wi-Fi network (SSID)", "text", "",
              "Pre-fills the SSID in the wizard. Leave blank to scan/ask on the Proxmox host.",
              placeholder="(ask on host)", validate=_v_ssid),
    FieldSpec("security", "Security type", "select", "psk",
              "WPA2/WPA3-Personal uses a passphrase (psk); choose WPA3-SAE only for SAE-only networks.",
              choices=(("psk", "WPA2/WPA3-Personal (password)"), ("sae", "WPA3-SAE only"), ("open", "Open (no password)"))),
    FieldSpec("country", "Country code", "text", "",
              "2-letter regulatory domain such as FR, DE, US. Leave blank to keep the current setting.",
              placeholder="FR", validate=_v_country),
    FieldSpec("hidden", "Hidden SSID", "bool", False,
              "Enable when the access point does not broadcast its SSID (adds scan_ssid=1)."),
    FieldSpec("mode", "IPv4 mode", "select", "static",
              "Static is recommended for a Proxmox host so the web UI address never changes.",
              choices=(("static", "Static IPv4"), ("dhcp", "DHCP"))),
    FieldSpec("address", "Static address / CIDR", "text", "",
              "Required for static mode when applying defaults — e.g. 192.168.1.50/24. Leave blank to be prompted on the host.",
              placeholder="192.168.1.50/24", validate=_v_wifi_addr),
    FieldSpec("gateway", "Default gateway", "text", "",
              "Usually the router IP. Blank lets the host wizard suggest x.x.x.1 from the address.",
              placeholder="192.168.1.1", validate=_v_wifi_gw),
    FieldSpec("dns", "DNS servers", "text", "1.1.1.1 9.9.9.9",
              "Space-separated DNS servers applied in static mode (e.g. 1.1.1.1 9.9.9.9). Also used by dnsmasq for VMs.",
              placeholder="1.1.1.1 9.9.9.9", validate=_v_plain_dns),
)

VMBR_FIELDS: Tuple[FieldSpec, ...] = (
    FieldSpec("address", "vmbr0 address / CIDR", "text", "10.10.10.1/24",
              "Private subnet for VMs. Must not overlap the Wi-Fi subnet. 10.10.10.1/24 is a good default.",
              placeholder="10.10.10.1/24", validate=_v_vmbr_addr),
    FieldSpec("dhcp", "DHCP + DNS for VMs", "bool", True,
              "Run dnsmasq on vmbr0 to hand out leases and DNS to VMs. If off, configure VMs with static IPs."),
    FieldSpec("dhcp_start", "DHCP range start", "text", "10.10.10.100",
              "First address handed out to VMs (must be inside the vmbr0 subnet, not the bridge IP).",
              placeholder="10.10.10.100", validate=_v_dhcp_start),
    FieldSpec("dhcp_end", "DHCP range end", "text", "10.10.10.200",
              "Last address handed out to VMs (start ≤ end, inside the vmbr0 subnet).",
              placeholder="10.10.10.200", validate=_v_dhcp_end),
)

VMBR_EXTRA_VALIDATOR = None  # cross-field checks live in _v_dhcp_* / _v_wifi_gw


def validate_fields(specs: Tuple[FieldSpec, ...], data: Dict[str, Any]) -> Dict[str, str]:
    """Return {field_key: error_message} for a data dict."""
    errors: Dict[str, str] = {}
    for spec in specs:
        if spec.validate:
            err = spec.validate(data.get(spec.key, ""), data)
            if err:
                errors[spec.key] = err
    return errors


CONFIG_SECTIONS: Dict[str, Tuple[FieldSpec, ...]] = {
    "wifi": WIFI_FIELDS,
    "vm_bridge": VMBR_FIELDS,
    "port_forward": (
        FieldSpec("forwards", "Port forwarding rules", "list", [],
                  "Preconfigured DNAT rules applied by quick setup and listed by the port forwarding menu."),
    ),
    "lid_sleep": (
        FieldSpec("keep_awake", "Keep awake with lid closed", "bool", True,
                  "Default action for quick setup: ignore the lid switch and mask sleep targets."),
    ),
    "power_mgmt": (
        FieldSpec("enable_tlp", "Enable TLP", "bool", True,
                  "Enable and start tlp.service during quick/guided setup."),
        FieldSpec("enable_thermald", "Enable thermald", "bool", True,
                  "Enable and start thermald.service during quick/guided setup (useful on Intel laptops)."),
    ),
}


def default_profile() -> Dict[str, Dict[str, Any]]:
    profile: Dict[str, Dict[str, Any]] = {}
    for fid, specs in CONFIG_SECTIONS.items():
        profile[fid] = {}
        for spec in specs:
            val = spec.default
            profile[fid][spec.key] = list(val) if isinstance(val, list) else val
    # sensible defaults
    profile["wifi"]["mode"] = "static"
    return profile


def default_features() -> List[str]:
    return [f.id for f in FEATURES if f.default_enabled]


def normalize_profile(profile: Optional[Dict[str, Any]]) -> Dict[str, Dict[str, Any]]:
    base = default_profile()
    if not isinstance(profile, dict):
        return base
    for fid, specs in CONFIG_SECTIONS.items():
        src = profile.get(fid)
        if not isinstance(src, dict):
            continue
        for spec in specs:
            if spec.key not in src:
                continue
            val = src[spec.key]
            if spec.kind == "bool":
                if isinstance(val, str):
                    val = val.strip().lower() in ("1", "true", "yes", "on")
                base[fid][spec.key] = bool(val)
            elif spec.kind == "list":
                if isinstance(val, list):
                    cleaned = []
                    for item in val:
                        if isinstance(item, dict):
                            cleaned.append({
                                "proto": str(item.get("proto", "tcp")).lower(),
                                "ext_port": str(item.get("ext_port", "")),
                                "vm_ip": str(item.get("vm_ip", "")),
                                "int_port": str(item.get("int_port", "")),
                                "comment": str(item.get("comment", "")),
                            })
                        elif isinstance(item, str):
                            parts = item.split("|")
                            if len(parts) >= 4:
                                cleaned.append({
                                    "proto": parts[0].strip().lower(),
                                    "ext_port": parts[1].strip(),
                                    "vm_ip": parts[2].strip(),
                                    "int_port": parts[3].strip(),
                                    "comment": parts[4].strip() if len(parts) > 4 else "",
                                })
                    base[fid][spec.key] = cleaned
            elif spec.kind == "select":
                sval = str(val)
                allowed = [c[0] for c in spec.choices]
                if sval in allowed:
                    base[fid][spec.key] = sval
            else:
                base[fid][spec.key] = str(val)
    # Normalise a few values
    w = base["wifi"]
    w["iface"] = (w.get("iface") or "auto").strip() or "auto"
    w["country"] = (w.get("country") or "").strip().upper()
    w["dns"] = " ".join(str(w.get("dns", "")).replace(",", " ").split())
    w["address"] = str(w.get("address", "")).strip()
    w["gateway"] = str(w.get("gateway", "")).strip()
    v = base["vm_bridge"]
    v["address"] = str(v.get("address", "")).strip()
    v["dhcp_start"] = str(v.get("dhcp_start", "")).strip()
    v["dhcp_end"] = str(v.get("dhcp_end", "")).strip()
    return base


def merge_profile(base: Dict[str, Any], override: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Merge an external JSON profile over base and normalise it."""
    merged = {k: (dict(v) if isinstance(v, dict) else v) for k, v in base.items()}
    if isinstance(override, dict):
        for fid, vals in override.items():
            if isinstance(vals, dict) and isinstance(merged.get(fid), dict):
                merged[fid].update(vals)
            elif fid in merged:
                merged[fid] = vals
    return normalize_profile(merged)


def resolve_feature_dependencies(feature_ids: List[str]) -> Tuple[List[str], List[str]]:
    """Return (ordered selected ids, auto-added ids)."""
    selected = set(feature_ids)
    added: List[str] = []
    changed = True
    while changed:
        changed = False
        for fid in list(selected):
            feat = FEATURES_BY_ID.get(fid)
            if not feat:
                continue
            for req in feat.requires:
                if req not in selected:
                    selected.add(req)
                    added.append(req)
                    changed = True
    ordered = [fid for fid in FEATURE_IDS if fid in selected]
    return ordered, [fid for fid in FEATURE_IDS if fid in added]


def feature_package_roots(feature_ids: List[str]) -> List[str]:
    roots: List[str] = []
    for fid in FEATURE_IDS:
        if fid in feature_ids:
            for pkg in FEATURES_BY_ID[fid].packages:
                if pkg not in roots:
                    roots.append(pkg)
    return roots


def dependents_of(fid: str, selected: List[str]) -> List[str]:
    return [other for other in selected if fid in FEATURES_BY_ID[other].requires]


# ---------------------------------------------------------------------------
# Whole-profile validation for a selected feature set
# ---------------------------------------------------------------------------

def _networks_overlap(a: str, b: str) -> bool:
    try:
        na = ipaddress.IPv4Interface(a).network
        nb = ipaddress.IPv4Interface(b).network
        return na.overlaps(nb)
    except Exception:
        return False


def validate_selected_profile(selected: List[str], profile: Dict[str, Any]) -> Dict[str, str]:
    """Validate only the config sections used by the selected features.

    Returns ``{"section.field": "message"}``; empty dict means valid.
    """
    errors: Dict[str, str] = {}
    prof = normalize_profile(profile)
    for fid in FEATURE_IDS:
        if fid not in selected or fid not in CONFIG_SECTIONS:
            continue
        specs = CONFIG_SECTIONS[fid]
        if fid == "port_forward":
            continue  # handled below (needs vmbr address)
        for key, msg in validate_fields(specs, prof[fid]).items():
            errors[f"{fid}.{key}"] = msg

    w = prof["wifi"]
    v = prof["vm_bridge"]
    if "wifi" in selected and "vm_bridge" in selected:
        if w.get("mode") == "static" and str(w.get("address", "")).strip() \
                and _valid_cidr(str(w["address"]).strip()) and _valid_cidr(str(v.get("address", "")).strip()):
            if _networks_overlap(str(w["address"]), str(v["address"])):
                errors["vm_bridge.address"] = (
                    f"vmbr0 subnet {ipaddress.IPv4Interface(v['address']).network} overlaps the Wi-Fi subnet "
                    f"{ipaddress.IPv4Interface(w['address']).network}. Pick a different private subnet (e.g. 10.10.10.1/24)."
                )
                if "wifi.address" not in errors:
                    errors["wifi.address"] = errors["vm_bridge.address"]

    if "port_forward" in selected:
        forwards = prof["port_forward"].get("forwards", [])
        vmbr_addr = str(v.get("address", "")).strip() if "vm_bridge" in selected else ""
        seen = set()
        problems: List[str] = []
        for idx, rule in enumerate(forwards, 1):
            msg = validate_forward(rule, vmbr_addr)
            if msg:
                problems.append(f"rule {idx}: {msg}")
                continue
            key = (str(rule.get("proto", "")).lower(), str(rule.get("ext_port", "")))
            if key in seen:
                problems.append(f"rule {idx}: duplicate {key[0]} external port {key[1]}")
            seen.add(key)
        if problems:
            errors["port_forward.forwards"] = "; ".join(problems[:4]) + ("…" if len(problems) > 4 else "")
    return errors


def profile_summary_lines(selected: List[str], profile: Dict[str, Any]) -> List[Tuple[str, str]]:
    """Human-readable summary rows for the review screen / README."""
    prof = normalize_profile(profile)
    rows: List[Tuple[str, str]] = []
    w = prof["wifi"]
    v = prof["vm_bridge"]
    if "wifi" in selected:
        sec = {"psk": "WPA2/WPA3-Personal", "sae": "WPA3-SAE", "open": "Open"}.get(w["security"], w["security"])
        rows.append(("Wi-Fi SSID", w["ssid"] or "(ask on the Proxmox host)"))
        rows.append(("Wi-Fi security", sec + (" · hidden" if w["hidden"] else "")))
        rows.append(("Wi-Fi interface", w["iface"] or "auto"))
        if w["mode"] == "static":
            addr = w["address"] or "(ask on the Proxmox host)"
            gw = w["gateway"] or "(auto from subnet)"
            rows.append(("Wi-Fi IPv4", f"static {addr} · gateway {gw} · DNS {w['dns']}"))
        else:
            rows.append(("Wi-Fi IPv4", "DHCP"))
        rows.append(("Wi-Fi country", w["country"] or "(keep current)"))
    if "vm_bridge" in selected:
        dhcp = "DHCP " + f"{v['dhcp_start']} – {v['dhcp_end']}" if v["dhcp"] else "static VM addressing (no DHCP)"
        rows.append(("vmbr0", f"{v['address']} · {dhcp}"))
    if "port_forward" in selected:
        fw = prof["port_forward"].get("forwards", [])
        if not fw:
            rows.append(("Port forwards", "none preconfigured (managed from the host menu)"))
        else:
            rows.append(("Port forwards", f"{len(fw)} rule(s): " + ", ".join(
                f"{r['proto']}/{r['ext_port']}→{r['vm_ip']}:{r['int_port']}" for r in fw[:4]
            ) + (" …" if len(fw) > 4 else "")))
    if "lid_sleep" in selected:
        rows.append(("Lid & sleep", "keep awake with lid closed" if prof["lid_sleep"]["keep_awake"] else "default suspend on lid close"))
    if "power_mgmt" in selected:
        p = prof["power_mgmt"]
        rows.append(("Power services", f"TLP {'enable' if p['enable_tlp'] else 'leave off'} · thermald {'enable' if p['enable_thermald'] else 'leave off'}"))
    return rows


def wrap_help(text: str, width: int = 84) -> List[str]:
    """Simple word wrap used by the CLI feature documentation."""
    words = str(text).split()
    lines: List[str] = []
    cur = ""
    for w in words:
        if not cur:
            cur = w
        elif len(cur) + 1 + len(w) <= width:
            cur += " " + w
        else:
            lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    return lines or [""]
