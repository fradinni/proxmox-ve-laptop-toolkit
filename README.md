<div align="center">
  <img src="assets/header.svg" alt="Proxmox VE Laptop Toolkit — animated banner" width="100%">

  <p>
    <a href="https://github.com/fradinni/proxmox-ve-laptop-toolkit/releases"><img src="https://img.shields.io/github/v/release/fradinni/proxmox-ve-laptop-toolkit?label=release&color=ff7a1a" alt="Latest release"></a>
    <img src="https://img.shields.io/badge/Python-3.9%2B%20stdlib-3776ab?logo=python&logoColor=white" alt="Python 3.9+ stdlib">
    <img src="https://img.shields.io/badge/Proxmox%20VE-7.x%20%7C%209.x-e57000" alt="Proxmox VE 7.x to 9.x">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3da639" alt="MIT license"></a>
  </p>
</div>

**Turn a laptop into a Wi-Fi Proxmox VE host — with a setup script tailored to the exact release and features you pick.** One lightweight, dependency-free Python app builds a beautiful interactive Bash toolkit, a bundle-specific README, and the exact offline `.deb` packages for any Proxmox VE release.

## ✨ Highlights

- **Live release catalog** — fetches available Proxmox VE releases (7.x → 9.x), Debian suites, `pve-manager` versions and ISOs from `download.proxmox.com`, with cache and built-in fallbacks.
- **Pick only what you need** — nine opt-in laptop features; omitted features leave no menus, helpers or packages in the generated script. Dependencies are handled automatically.
- **Everything explained** — a full-screen TUI shows what each feature and default does, with inline validation and a port-forwarding rule editor.
- **Embedded defaults** — pre-fill Wi-Fi, `vmbr0`/NAT, DHCP, port forwards, lid/sleep and power settings so the on-host setup is mostly one **Quick setup** step.
- **Correct offline packages** — resolves the selected tools against the target PVE + Debian suite, subtracts the Proxmox base system, verifies SHA-256 and writes a manifest.
- **Polished generated script** — only selected modules compiled in, boxed menu UI, Quick/Guided setup, diagnostics, logs/backups/restore and offline installer.

## 🚀 Quick start

**Requirements:** Linux/macOS (or WSL) with Python 3.9+ (standard library only; `curses` for the TUI) and `bash`. Internet is needed on the build machine for the first package index fetch; cached/seed packages let later builds run offline.

```bash
git clone git@github.com:fradinni/proxmox-ve-laptop-toolkit.git
cd proxmox-ve-laptop-toolkit

./pve-laptop-toolkit                      # interactive full-screen builder
```

Or build non-interactively:

```bash
./pve-laptop-toolkit list-versions        # available Proxmox VE releases
./pve-laptop-toolkit features             # features, packages and config options
./pve-laptop-toolkit build --release 9.3 --output dist
```

The build writes a ready-to-copy bundle into `dist/`:

```text
dist/
├── proxmox-laptop-setup.sh   # self-contained script for the target + features
├── README.md                 # release, defaults, package list, troubleshooting
├── packages/                 # exact .deb files + MANIFEST.txt + SHA256SUMS
├── build-info.json           # release / features / package metadata
└── config-profile.json       # normalised defaults (no Wi-Fi password)
```

Copy `dist/` to a USB drive, then on the Proxmox host (local console, as root):

```bash
cd /path/to/bundle
sudo bash proxmox-laptop-setup.sh
```

Choose **Quick setup** to apply the embedded defaults (only the Wi-Fi password and any blank values are asked on the host), **Guided setup** for step-by-step wizards, or a specific menu. Verify packages first with `cd packages && sha256sum -c SHA256SUMS`.

> **Wi-Fi password:** never stored in the script, defaults, README or JSON. It is entered on the Proxmox host through a hidden prompt and written only to a root-only `0600` `wpa_supplicant` file.

### Interactive TUI

```text
1 Release  ›  2 Features  ›  3 Defaults  ›  4 Review  ›  5 Build
```

The five-step wizard saves your choices to `~/.config/pve-laptop-toolkit/state.json`. Navigate features with a live detail pane, edit defaults with validation and a port-forward rule editor, choose the output directory, then watch dependency resolution, downloads and verification progress.

## 🧩 Features

| Id | What it adds | Default | Requires | Tool packages |
|---|---|:---:|---|---|
| `wifi` | Persistent Wi-Fi uplink (wpa_supplicant + ifupdown2), no NetworkManager | ✅ | — | `wpasupplicant`, `wireless-regdb`, `iw`, `rfkill` |
| `vm_bridge` | Routed `vmbr0` bridge with NAT, optional dnsmasq DHCP/DNS for VMs | ✅ | `wifi` | `dnsmasq` |
| `port_forward` | Publish VM services on the laptop's Wi-Fi IP with DNAT rules | — | `vm_bridge` | — |
| `dns_hosts` | Change DNS servers, update `/etc/hosts`, test resolution | ✅ | — | — |
| `lid_sleep` | Keep serving VMs with the lid closed (or restore suspend) | ✅ | — | — |
| `power_mgmt` | TLP, thermald and CPU frequency/governor info | ✅ | — | `tlp`, `thermald`, `linux-cpupower` |
| `sensors` | Temperature readings, `sensors-detect`, powertop HTML report | ✅ | — | `lm-sensors`, `powertop` |
| `hardware_info` | PCI/USB/Wi-Fi chipset diagnostics (`lspci`, `lsusb`, hwinfo, inxi…) | ✅ | — | `hwinfo`, `lshw`, `inxi`, `acpi`, `usbutils` |
| `wifi_tools` | Link/power-save diagnostics, `iwconfig`, `wavemon`, `net-tools` | ✅ | — | `wavemon`, `wireless-tools`, `net-tools` |

Select features with `--features`: `default`, `all`, `none`, explicit ids (`wifi,vm_bridge`), or modifiers (`default,no-sensors`). Run `./pve-laptop-toolkit features` for full explanations and every profile option.

## ⚙️ Defaults

Embed defaults for the selected features so Quick setup and the wizards need minimal input on the host:

```bash
./pve-laptop-toolkit build --release 9.3 --output dist \
  --features default,port_forward \
  --set wifi.ssid=HomeWiFi --set wifi.country=FR \
  --set wifi.address=192.168.1.50/24 --set wifi.gateway=192.168.1.1 \
  --set vm_bridge.address=10.10.10.1/24 \
  --set 'port_forward.forwards=tcp|8080|10.10.10.50|80|web' \
  --set lid_sleep.keep_awake=yes --set power_mgmt.enable_tlp=yes
```

| Section | Keys |
|---|---|
| `wifi` | `iface`, `ssid`, `security` (`psk`/`sae`/`open`), `country`, `hidden`, `mode` (`static`/`dhcp`), `address`, `gateway`, `dns` |
| `vm_bridge` | `address`, `dhcp`, `dhcp_start`, `dhcp_end` |
| `port_forward` | `forwards` — `proto\|ext_port\|vm_ip\|int_port[\|comment]` rules separated by `;` or a JSON array |
| `lid_sleep` | `keep_awake` |
| `power_mgmt` | `enable_tlp`, `enable_thermald` |

Values are validated before building: CIDR syntax, gateway inside the Wi-Fi subnet, DHCP range inside `vmbr0`, VM IP inside `vmbr0`, duplicate external ports, and no overlap between the Wi-Fi and `vmbr0` subnets. Use `--profile FILE` with a JSON profile (e.g. a previous `config-profile.json` or `./pve-laptop-toolkit defaults`).

## 🖥️ CLI reference

| Command | Purpose |
|---|---|
| `./pve-laptop-toolkit` / `tui` | Full-screen interactive builder |
| `build` | Resolve, download, generate, verify (default output: `dist`) |
| `list-versions` | Live Proxmox VE releases (`--offline`, `--json`) |
| `features` | Feature catalog, packages and defaults schema (`--json`) |
| `defaults` | Effective defaults profile with validation errors |

Useful `build` flags: `--release ID\|latest`, `--features SPEC`, `--profile FILE`, `--set SEC.KEY=VALUE`, `--output DIR`, `--offline`, `--refresh`, `--dry-run`, `--seed-dir DIR`, `--no-seed`, `--cache-dir DIR`, `--no-verify`, `--json`.

```bash
# See what would be bundled without downloading anything
./pve-laptop-toolkit build --release 8.4 --features all --dry-run

# Build using only cached metadata/indexes/packages
./pve-laptop-toolkit build --release 9.3 --offline --output dist
```

## 🔍 How it works

```text
PVE dists + packages indexes ─┐
Debian suite indexes ─────────┴─► dependency closure ─► minus Proxmox base closure ─► feature .deb set
                                                              │
selected feature modules ─► bash templates + config header ───┼─► proxmox-laptop-setup.sh
embedded defaults ────────────────────────────────────────────┴─► README + JSON metadata
```

- **Release catalog** is cached for 6 hours in `~/.cache/pve-laptop-toolkit/` (`PVE_TOOLKIT_CACHE` overrides; a built-in 14-release catalog covers fully offline first runs).
- **Package indexes** are fetched for `pve-no-subscription` on the target suite plus Debian `main`, `<suite>-updates` and `<suite>-security`, with `Packages.gz`/`.xz` support.
- **Packages** are downloaded in parallel to a content-addressed cache, verified by SHA-256, and seeded from the repository's `packages/` directory when possible (PVE 9.3 default builds need no download). Debian `firmware-*` packages are excluded because Proxmox ships `pve-firmware`.
- **Verification** runs `bash -n` on the generated script and re-checks every package checksum unless `--no-verify` is given.
- **Generated script** re-verifies `SHA256SUMS` on the host, installs only missing/older packages with `dpkg -i --force-confdef --force-confold`, then runs `dpkg --configure -a` and `dpkg --audit`.

## 📁 Project layout

```text
pve-laptop-toolkit        executable launcher
toolkit/
├── cli.py                argparse CLI
├── tui.py                curses full-screen builder
├── builder.py            build pipeline orchestration
├── releases.py           Proxmox VE catalog fetch/cache/fallback
├── packages.py           index parser, resolver, downloader
├── features.py           feature catalog, defaults schema, validators
├── generator.py          script assembly + bundle README/metadata
├── state.py              TUI state persistence
└── bash/                 modular Bash templates (core + one per feature)
assets/header.svg         animated README banner
packages/                 PVE 9.3 offline package seed (legacy reference bundle)
```

The repository-root `proxmox-laptop-setup.sh` + `packages/` form the original PVE 9.3 reference bundle; the builder app supersedes it and uses `packages/` as a local seed.

## 📄 License

[MIT](LICENSE) © 2026 fradinni
