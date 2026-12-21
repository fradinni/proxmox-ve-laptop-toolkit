# AGENTS.md — working on Proxmox VE Laptop Toolkit

This file tells AI agents (and maintainers) everything needed to work on, test, and release this project.

## Project at a glance

- **What it is:** a lightweight, dependency-free Python 3 builder that generates a tailored Proxmox VE laptop setup script (Wi-Fi uplink, routed `vmbr0`/NAT, offline `.deb` packages, embedded defaults) for any available Proxmox VE release.
- **Audience:** users preparing an offline Proxmox VE laptop host; bundles are copied to USB and run as root on the PVE host.
- **Stack:** Python 3.9+ standard library only (`curses` TUI, `urllib`, `argparse`, etc.) + Bash templates + `bash -n`.
- **Repository:** `git@github.com:fradinni/proxmox-ve-laptop-toolkit.git` (public, default branch `main`, owner `fradinni`).
- **Version:** single source of truth is `APP_VERSION` in `toolkit/features.py`. Currently `1.0.1` (released as `v1.0.1`).
- **License:** MIT (`LICENSE`). UI and docs are in English.

## Codebase map

| Path | Purpose |
|---|---|
| `pve-laptop-toolkit` | Executable launcher (`python3 toolkit.cli`). |
| `toolkit/features.py` | Feature catalog (`FEATURES`), config schema (`CONFIG_SECTIONS`), validators, defaults, dependency resolution, profile summaries, `APP_NAME`/`APP_VERSION`. |
| `toolkit/releases.py` | Live Proxmox VE catalog from `download.proxmox.com` (dists + Packages + ISO listing), cache (`~/.cache/pve-laptop-toolkit/releases.json`, `PVE_TOOLKIT_CACHE` override), built-in fallback. |
| `toolkit/packages.py` | Debian/PVE `Packages` parsing, `PackageUniverse` with Provides/version compare, closure resolver, parallel downloader with SHA-256 verification, `MANIFEST.txt`/`SHA256SUMS` writers. |
| `toolkit/generator.py` | Assembles `proxmox-laptop-setup.sh` from `toolkit/bash/*.sh` + generated config header; writes bundle README, `build-info.json`, `config-profile.json`. |
| `toolkit/builder.py` | `BuildRequest`/`BuildResult` and `build_bundle()`: validate → resolve → download → generate → verify. |
| `toolkit/cli.py` | `tui` (default on TTY), `build`, `list-versions`, `features`, `defaults`. |
| `toolkit/tui.py` | Curses 5-step builder (Release, Features, Defaults, Review, Build/Result). |
| `toolkit/state.py` | TUI state persistence (`~/.config/pve-laptop-toolkit/state.json`). |
| `toolkit/bash/core.sh` | Core UI helpers, config/backup helpers, host boot hooks (`pve-wifi-wait.sh`, `pve-wifi-apply-host.sh`, `pve-wifi-nat`), package installer, status/diagnostics, menus, CLI `main()`. |
| `toolkit/bash/<feature>.sh` | One module per feature: `wifi`, `vm_bridge`, `port_forward`, `dns_hosts`, `lid_sleep`, `power_mgmt`, `sensors`, `hardware_info`, `wifi_tools`. Each registers its menu/quick/guided entries. |
| `dist/` | Generated build output (gitignored; never committed — release assets are source archives built from the tag with `git archive`, not `dist/`). |
| `assets/header.svg` | Animated README header; contains a hard-coded version pill (`v1.0.1`) that must be bumped with releases. |
| `README.md` | User-facing docs (short, concise, animated header). |
| `AGENTS.md` | This file. |

## Rules and invariants

1. **No third-party dependencies.** The app must run with Python 3.9+ stdlib only. Do not add `requirements.txt`, pip installs, or external assets fetched at runtime (README badges/animated SVG are presentation only).
2. **Do not hand-edit generated files.** `dist/` is disposable output. Bash logic lives in `toolkit/bash/*.sh`; the generated script's header/defaults come from `toolkit/generator.py` and the selected profile.
3. **Never store Wi-Fi passwords** in generated scripts, defaults/profile JSON, state, README, logs, fixtures or tests. The password is only requested on the Proxmox host and written root-only (`0600`).
4. **Feature order matters:** `FEATURE_IDS` order is `wifi, vm_bridge, port_forward, dns_hosts, lid_sleep, power_mgmt, sensors, hardware_info, wifi_tools`. Bash modules are concatenated in that order after `core.sh`. Dependencies: `vm_bridge → wifi`, `port_forward → vm_bridge`.
5. **New feature checklist:** add `Feature(...)` in `toolkit/features.py` (with `packages`, `requires`, config fields/validators, default), add `toolkit/bash/<id>.sh` module using only helpers available in `core.sh`/previous modules (or add stubs to `core.sh` when optional), register it in `FEATURE_MODULES` in `toolkit/generator.py`, and verify both full and minimal builds with `bash -n` plus a menu smoke test.
6. **Validation parity:** Python validators in `features.py` guard the builder; bash modules must still validate on the host (inputs may be edited later). Keep `validate_selected_profile()` checks intact (Wi-Fi/vmbr0 subnet overlap, gateway in subnet, DHCP range, VM IP in vmbr0, duplicate forwards).
7. **TUI/CLI parity:** new options must be exposed both in `--set`/profile JSON and in the TUI Defaults screen; document them in `README.md` and `./pve-laptop-toolkit features`.
8. **Release/package behavior:** packages are resolved against the target PVE suite (`pve-no-subscription`) + Debian `main`/`<suite>-updates`/`<suite>-security`, minus the `proxmox-ve` base closure, excluding Debian `firmware-*` (conflicts with `pve-firmware`). Keep SHA-256 verification mandatory.
9. **Host compatibility:** target is Debian-based Proxmox VE (7.x bullseye, 8.x bookworm, 9.x trixie) with Bash, ifupdown2, systemd, iptables and python3. The build machine may be any Linux/macOS with Python 3.9+ and bash (the maintainer's dev host is not Debian/PVE and is not root, so the generated script cannot be run end-to-end as root there).
10. **No committed binaries:** the repository contains source only. Generated bundles (`dist/`) and release archives are ignored by `.gitignore`; package downloads and caches live outside the repo (`~/.cache/pve-laptop-toolkit/`). `--seed-dir` can optionally reuse `.deb` files from a user-provided directory.
11. **Style:** small, readable stdlib Python with type hints where practical; shell uses `set -uo pipefail` (set by generator), quoted variables, `have()` checks, and UI helpers (`ui_banner`, `ui_section`, `ui_panel_begin/end`, `ui_kv`, `ok/warn/err/info`). Comments only where they add clarity.

## Testing and verification

Run from the repo root before committing or releasing:

```bash
# 1. Syntax check all Python
python3 -m py_compile toolkit/*.py

# 2. CLI sanity (works online or with cache)
./pve-laptop-toolkit --version
./pve-laptop-toolkit list-versions --offline
./pve-laptop-toolkit features
./pve-laptop-toolkit defaults

# 3. Resolve-only build check (use cached indexes if available)
./pve-laptop-toolkit build --release 9.3 --dry-run

# 4. Full build + automatic bash -n and package SHA-256 verification
rm -rf dist
./pve-laptop-toolkit build --release latest --output dist
bash dist/proxmox-laptop-setup.sh --version
bash dist/proxmox-laptop-setup.sh --status >/dev/null
(cd dist/packages && sha256sum -c SHA256SUMS --quiet)

# 5. Feature subset / dependency check
./pve-laptop-toolkit build --release 9.3 --features sensors --dry-run
./pve-laptop-toolkit build --release 9.3 --features port_forward --dry-run   # auto-adds wifi + vm_bridge
```

Additional smoke checks:

- **Generated script menu (non-root trick):** the script refuses to run as non-root, so source it without the final `main "$@"` line and call `main_menu` with `echo 0 |` in a `tmux` pane (e.g. 110×48). Verify the banner fits, Quick setup panel lists only selected features, and a subset build (e.g. `--features sensors`) has no omitted feature menus.
- **TUI:** drive `./pve-laptop-toolkit tui --offline --output /tmp/demo` inside `tmux` (keys: `Enter`, arrows, `Space`, `b`, `q`). Use an isolated `XDG_CONFIG_HOME=/tmp/...` so tests don't touch the user's saved state. Test at 120 columns and ~80 columns.
- **Network download path:** `./pve-laptop-toolkit build --release 8.4 --features sensors --cache-dir /tmp/pve-cache-84 --output /tmp/pve-84-test` downloads and verifies bookworm packages.
- **Default resolution check:** PVE 9.3 default features resolve to 27 packages (compare `--dry-run` output against the release bundle's `packages/MANIFEST.txt` when needed).
- Clean `__pycache__` before committing if desired; it is gitignored.

## Versioning and release procedure (GitHub)

Repository: **https://github.com/fradinni/proxmox-ve-laptop-toolkit** (`git@github.com:fradinni/proxmox-ve-laptop-toolkit.git`), default branch `main`. GitHub CLI (`gh`) is authenticated as `fradinni` with `repo` scope. Releases use tags `vMAJOR.MINOR.PATCH`; `dist/` is not committed — the built bundle is attached to the GitHub Release.

To release a new version `X.Y.Z`:

1. **Start from a clean, up-to-date `main`:**
   ```bash
   git switch main && git pull --ff-only
   git status   # must be clean
   ```
2. **Bump the version everywhere it is hard-coded:**
   - `toolkit/features.py`: `APP_VERSION = "X.Y.Z"` (single source; propagates to CLI `--version`, TUI header, generated script `SCRIPT_VERSION`, README, metadata).
   - `assets/header.svg`: version pill `vX.Y.Z` (search `>v1.0.1<`).
   - Run `grep -rn 'v1\.0\.1\|APP_VERSION' --exclude-dir=dist --exclude-dir=.git .` and update any stale references (README uses the static release badge from GitHub, so it needs no manual bump).
3. **Run the full test and verification checklist above** (including a clean `rm -rf dist && ./pve-laptop-toolkit build --release latest --output dist`). Confirm `bash dist/proxmox-laptop-setup.sh --version` prints `X.Y.Z`, checksums verify and `bash -n` passes.
4. **Commit, tag and push first** (the release archives are built from the tag):
   ```bash
   git add -A
   git commit -m "release: v${VERSION}"
   git tag -a "v${VERSION}" -m "Release v${VERSION}"
   git push origin main
   git push origin "v${VERSION}"
   ```
5. **Build the release assets — repository source archives in both `.zip` and `.tar.gz`** (outside the repo or in the ignored repo root):
   ```bash
   rm -f "proxmox-ve-laptop-toolkit-${VERSION}.zip" "proxmox-ve-laptop-toolkit-${VERSION}.tar.gz"   # VERSION=X.Y.Z
   git archive --format=zip --prefix="proxmox-ve-laptop-toolkit-${VERSION}/" \
     -o "proxmox-ve-laptop-toolkit-${VERSION}.zip" "v${VERSION}"
   git archive --format=tar.gz --prefix="proxmox-ve-laptop-toolkit-${VERSION}/" \
     -o "proxmox-ve-laptop-toolkit-${VERSION}.tar.gz" "v${VERSION}"
   ```
   The archives contain the **tracked repository source files** at the tag (`README.md`, `AGENTS.md`, `LICENSE`, `assets/`, `pve-laptop-toolkit`, `toolkit/`, `.gitignore`) — **not** `dist/`, generated packages/scripts, caches or `.git/`. Always publish **both formats** on every GitHub Release (do not publish zip only). If a prebuilt bundle is also wanted, build it via the app and attach it separately with a clear suffix (e.g. `-pve9.3-bundle.zip`); do not substitute it for the source archives.
6. **Write release notes covering the changes since the last release**:
   - Inspect the commits since the previous tag (`git log --oneline "v${PREVIOUS}".."v${VERSION}"`).
   - The release description **must** contain a human-readable summary of the changes since the last release (new features, fixes and notable behavior changes), not just an empty body or auto-generated link list. Write it to a temporary file such as `notes.md` and pass it with `--notes-file`.
   - **Publish the GitHub Release** with those notes and both source archives:
   ```bash
   gh release create "v${VERSION}" \
     "proxmox-ve-laptop-toolkit-${VERSION}.zip" \
     "proxmox-ve-laptop-toolkit-${VERSION}.tar.gz" \
     --repo fradinni/proxmox-ve-laptop-toolkit \
     --title "v${VERSION}" \
     --notes-file notes.md \
     --latest
   ```
7. **Verify the release is public and both assets exist and contain repo files:**
   ```bash
   gh release view "v${VERSION}" --repo fradinni/proxmox-ve-laptop-toolkit
   gh release view "v${VERSION}" --repo fradinni/proxmox-ve-laptop-toolkit \
     --json assets --jq '.assets[].name'
   unzip -l "proxmox-ve-laptop-toolkit-${VERSION}.zip"
   tar -tzf "proxmox-ve-laptop-toolkit-${VERSION}.tar.gz"
   git ls-remote --tags git@github.com:fradinni/proxmox-ve-laptop-toolkit.git
   ```
   Confirm both `proxmox-ve-laptop-toolkit-${VERSION}.zip` and `proxmox-ve-laptop-toolkit-${VERSION}.tar.gz` are attached and contain the repo source tree (no `dist/` or `.git/`), then report the release URL (`https://github.com/fradinni/proxmox-ve-laptop-toolkit/releases/tag/v${VERSION}`) and each asset name/size.

Notes:

- Every GitHub Release description **must** contain the changes since the last release, summarized for users (do not publish with empty or auto-generated-only notes).
- Never force-push or rewrite tags that have been published; bump the version for any follow-up fix.
- If the initial push fails because the remote was just created empty, push `main` and tags explicitly (`git push -u origin main && git push origin --tags`).
- `git` identity for the maintainer is configured globally (`Nicolas FRADIN <fradinni@gmail.com>`).
