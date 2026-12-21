"""Command-line interface for the PVE Laptop Toolkit builder."""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from . import APP_NAME, APP_VERSION, FEATURES, FEATURE_IDS, FEATURES_BY_ID
from . import builder, features as feat, generator, releases, state

APP_ROOT = Path(__file__).resolve().parent.parent

# ---------------------------------------------------------------------------
# Small terminal styling helpers (never required for functionality)
# ---------------------------------------------------------------------------

def _color_enabled(stream=None) -> bool:
    stream = stream or sys.stdout
    return bool(getattr(stream, "isatty", lambda: False)()) and not os.environ.get("NO_COLOR")


class _C:
    def __init__(self, enabled: bool):
        if enabled:
            self.reset = "\033[0m"; self.bold = "\033[1m"; self.dim = "\033[2m"
            self.orange = "\033[38;5;208m"; self.amber = "\033[38;5;214m"
            self.cyan = "\033[38;5;80m"; self.green = "\033[38;5;114m"
            self.red = "\033[38;5;203m"; self.blue = "\033[38;5;75m"
            self.white = "\033[1;38;5;255m"
        else:
            self.reset = self.bold = self.dim = ""
            self.orange = self.amber = self.cyan = self.green = self.red = self.blue = self.white = ""


def _say(msg: str = "", color: str = "", stream=None) -> None:
    stream = stream or sys.stdout
    c = _C(_color_enabled(stream))
    prefix = getattr(c, color, "") if color else ""
    suffix = c.reset if prefix else ""
    print(f"{prefix}{msg}{suffix}", file=stream, flush=True)


# ---------------------------------------------------------------------------
# Feature selection / profile helpers
# ---------------------------------------------------------------------------

def parse_features_arg(spec: Optional[str]) -> List[str]:
    if spec is None:
        return feat.default_features()
    tokens: List[str] = []
    for chunk in str(spec).replace(";", ",").split(","):
        t = chunk.strip().lower()
        if t:
            tokens.append(t)
    if not tokens or tokens == ["default"]:
        return feat.default_features()
    result: List[str] = []
    for t in tokens:
        if t == "all":
            for fid in FEATURE_IDS:
                if fid not in result:
                    result.append(fid)
        elif t == "none":
            result = []
        elif t == "default":
            for fid in feat.default_features():
                if fid not in result:
                    result.append(fid)
        elif t.startswith("no-") or t.startswith("-"):
            fid = t[3:] if t.startswith("no-") else t[1:]
            if fid not in FEATURES_BY_ID:
                raise ValueError(f"unknown feature '{fid}' (valid: {', '.join(FEATURE_IDS)})")
            if fid in result:
                result.remove(fid)
            else:
                # Remove from default selection when combined like "default,no-sensors"
                if fid in result:
                    result.remove(fid)
        elif t in FEATURES_BY_ID:
            if t not in result:
                result.append(t)
        else:
            raise ValueError(f"unknown feature '{t}' (valid: {', '.join(FEATURE_IDS)})")
    if spec and "default" in tokens:
        # start from defaults and apply +/- modifiers
        base = feat.default_features()
        for t in tokens:
            if t.startswith("no-"):
                fid = t[3:]
                if fid in FEATURES_BY_ID and fid in base:
                    base.remove(fid)
            elif t.startswith("-"):
                fid = t[1:]
                if fid in FEATURES_BY_ID and fid in base:
                    base.remove(fid)
            elif t == "all":
                base = list(FEATURE_IDS)
            elif t == "none":
                base = []
            elif t in FEATURES_BY_ID and t not in base:
                base.append(t)
        result = base
    ordered = [fid for fid in FEATURE_IDS if fid in set(result)]
    return ordered


def _parse_bool(raw: str) -> bool:
    s = raw.strip().lower()
    if s in ("1", "true", "yes", "y", "on"):
        return True
    if s in ("0", "false", "no", "n", "off"):
        return False
    raise ValueError(f"expected a boolean (yes/no), got '{raw}'")


def _parse_forwards_value(raw: str) -> List[Dict[str, Any]]:
    s = raw.strip()
    if not s:
        return []
    if s.startswith("["):
        data = json.loads(s)
        if not isinstance(data, list):
            raise ValueError("forwards JSON must be an array of rule objects")
        out = []
        for item in data:
            if not isinstance(item, dict):
                raise ValueError("each forward rule must be an object")
            out.append({
                "proto": str(item.get("proto", "tcp")).lower(),
                "ext_port": str(item.get("ext_port", "")),
                "vm_ip": str(item.get("vm_ip", "")),
                "int_port": str(item.get("int_port", "")),
                "comment": str(item.get("comment", "")),
            })
        return out
    rules: List[Dict[str, Any]] = []
    for part in s.split(";"):
        part = part.strip()
        if not part:
            continue
        fields = [x.strip() for x in part.split("|")]
        if len(fields) < 4:
            raise ValueError("forward rules use proto|ext_port|vm_ip|int_port[|comment], separated by ';'")
        rules.append({
            "proto": fields[0].lower(), "ext_port": fields[1], "vm_ip": fields[2],
            "int_port": fields[3], "comment": fields[4] if len(fields) > 4 else "",
        })
    return rules


def apply_profile_sets(profile: Dict[str, Any], sets: Sequence[str]) -> Dict[str, Any]:
    prof = json.loads(json.dumps(feat.normalize_profile(profile)))  # deep copy to plain dicts
    for item in sets or []:
        if "=" not in item:
            raise ValueError(f"--set expects section.key=value, got '{item}'")
        lhs, raw = item.split("=", 1)
        if "." not in lhs:
            raise ValueError(f"--set expects section.key=value, got '{item}'")
        sec, key = lhs.split(".", 1)
        sec = sec.strip().lower()
        key = key.strip()
        specs = feat.CONFIG_SECTIONS.get(sec)
        if specs is None:
            raise ValueError(f"unknown profile section '{sec}' (valid: {', '.join(feat.CONFIG_SECTIONS)})")
        spec = next((sp for sp in specs if sp.key == key), None)
        if spec is None:
            raise ValueError(f"unknown option '{sec}.{key}' (valid: {', '.join(sp.key for sp in specs)})")
        if spec.kind == "bool":
            prof[sec][key] = _parse_bool(raw)
        elif spec.kind == "select":
            val = raw.strip()
            allowed = [c[0] for c in spec.choices]
            if val not in allowed:
                raise ValueError(f"{sec}.{key} must be one of: {', '.join(allowed)}")
            prof[sec][key] = val
        elif spec.kind == "list":
            prof[sec][key] = _parse_forwards_value(raw)
        else:
            prof[sec][key] = raw
    return feat.normalize_profile(prof)


def load_profile_file(path: Optional[str]) -> Dict[str, Any]:
    if not path:
        return {}
    p = Path(path).expanduser()
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except Exception as exc:  # noqa: BLE001
        raise ValueError(f"could not read profile {p}: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError(f"profile {p} must contain a JSON object")
    if isinstance(data.get("profile"), dict) and not any(k in data for k in feat.CONFIG_SECTIONS):
        data = data["profile"]
    return data


def effective_profile(profile_file: Optional[str], sets: Sequence[str]) -> Dict[str, Any]:
    base = feat.default_profile()
    overrides = load_profile_file(profile_file)
    merged = feat.merge_profile(base, overrides)
    if sets:
        merged = apply_profile_sets(merged, sets)
    return feat.normalize_profile(merged)


# ---------------------------------------------------------------------------
# Catalog / release helpers
# ---------------------------------------------------------------------------

def _print_catalog_status(meta: releases.CatalogMeta, stream=None) -> None:
    stream = stream or sys.stdout
    if meta.source == "online":
        _say(f"Catalog: live from download.proxmox.com · fetched {meta.fetched_label}", "dim", stream)
    elif meta.source == "cache":
        _say(f"Catalog: cached copy · fetched {meta.fetched_label}", "amber", stream)
    else:
        _say("Catalog: built-in list", "amber", stream)
    if meta.warning:
        _say(f"Warning: {meta.warning}", "amber", stream)


def select_release(release_arg: Optional[str], rels: List[releases.Release]) -> releases.Release:
    if not rels:
        raise ValueError("no releases available")
    arg = (release_arg or "latest").strip()
    if arg.lower() in ("latest", "newest", ""):
        for r in rels:
            if r.is_latest:
                return r
        return rels[0]
    rel = releases.find_release(rels, arg)
    if rel:
        return rel
    avail = ", ".join(r.id for r in rels)
    raise ValueError(f"release '{arg}' not found in the catalog (available: {avail})")


def _default_seed_dirs(args) -> List[Path]:
    seeds: List[Path] = []
    if getattr(args, "no_seed", False):
        return seeds
    for s in getattr(args, "seed_dir", None) or []:
        seeds.append(Path(s).expanduser())
    if not seeds:
        candidate = APP_ROOT / "packages"
        if candidate.is_dir():
            seeds.append(candidate)
    return seeds


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

def cmd_list_versions(args) -> int:
    rels, meta = releases.load_catalog(offline=args.offline)
    if args.json:
        payload = {
            "source": meta.source,
            "fetched_at": meta.fetched_at,
            "fetched_label": meta.fetched_label,
            "warning": meta.warning,
            "releases": [r.to_dict() for r in rels],
        }
        print(json.dumps(payload, indent=2))
        return 0
    _say(f"{APP_NAME} — available Proxmox VE releases", "white")
    _print_catalog_status(meta)
    print()
    headers = ("ID", "Debian", "Suite", "proxmox-ve", "pve-manager", "ISO", "Latest")
    rows = []
    for r in rels:
        rows.append((r.id, r.debian_name, r.suite, r.meta_version, r.pve_manager_version or "—",
                     r.iso or "—", "yes" if r.is_latest else ""))
    widths = [max(len(headers[i]), max((len(str(row[i])) for row in rows), default=0)) for i in range(len(headers))]
    c = _C(_color_enabled())
    fmt = "  ".join("{:<%d}" % w for w in widths)
    _say(fmt.format(*headers), "orange")
    _say("  ".join("─" * w for w in widths), "dim")
    for row in rows:
        line = fmt.format(*row)
        if row[6] == "yes":
            print(f"{c.green}{line}{c.reset}")
        else:
            print(line)
    if meta.warning:
        print()
        _say(meta.warning, "amber", sys.stderr)
    print()
    _say("Use: pve-laptop-toolkit build --release <ID> [--features ...] [--output DIST]", "dim")
    return 0


def cmd_features(args) -> int:
    if args.json:
        data = []
        for f in FEATURES:
            data.append({
                "id": f.id, "title": f.title, "category": f.category, "tagline": f.tagline,
                "description": f.description, "bullets": list(f.bullets), "packages": list(f.packages),
                "requires": list(f.requires), "default_enabled": f.default_enabled,
                "configurable": f.configurable, "config_label": f.config_label,
                "config_files": list(f.config_files), "notes": f.notes,
            })
        print(json.dumps(data, indent=2))
        return 0
    c = _C(_color_enabled())
    _say(f"{APP_NAME} — feature catalog", "white")
    _say("Features are opt-in modules compiled into the generated script; only selected features are included.", "dim")
    default_ids = set(feat.default_features())
    current_cat = None
    for f in FEATURES:
        if f.category != current_cat:
            current_cat = f.category
            print()
            _say(f"◆ {current_cat}", "orange")
        mark = "✓" if f.id in default_ids else " "
        print(f"  [{mark}] {c.cyan}{f.id:<14}{c.reset} {c.white}{f.title}{c.reset}")
        print(f"        {f.tagline}")
        if f.packages:
            print(f"        {c.dim}packages: {', '.join(f.packages)}{c.reset}")
        if f.requires:
            print(f"        {c.dim}requires: {', '.join(f.requires)}{c.reset}")
    print()
    _say("Profile options for --set section.key=value", "orange")
    for sec, specs in feat.CONFIG_SECTIONS.items():
        print(f"  {c.cyan}{sec}{c.reset}")
        for sp in specs:
            kind = sp.kind
            if kind == "select":
                vals = " | ".join(v for v, _ in sp.choices)
                default = next((v for v, _ in sp.choices if v == sp.default), str(sp.default))
                kind_txt = f"one of {vals}"
            elif kind == "bool":
                kind_txt = "yes/no"
                default = "yes" if sp.default else "no"
            elif kind == "list":
                kind_txt = "rules proto|ext_port|vm_ip|int_port[|comment], ';'-separated or JSON"
                default = "(none)"
            else:
                kind_txt = "text"
                default = str(sp.default) if str(sp.default) else "(blank)"
            print(f"    {c.white}{sp.key:<15}{c.reset} {sp.label}")
            print(f"    {c.dim}{'':<15} {kind_txt} · default: {default}{c.reset}")
            for ln in feat.wrap_help(sp.help, 84):
                print(f"    {c.dim}{'':<15} {ln}{c.reset}")
    print()
    _say("Defaults are marked ✓. Use --features all, --features default,no-sensors, or explicit ids.", "dim")
    return 0


def cmd_defaults(args) -> int:
    prof = effective_profile(args.profile, args.set or [])
    selected = parse_features_arg(getattr(args, "features", None))
    selected, added = feat.resolve_feature_dependencies(selected)
    out = {
        "features": selected,
        "added_dependencies": added,
        "profile": prof,
        "summary": [{"label": k, "value": v} for k, v in feat.profile_summary_lines(selected, prof)],
        "validation_errors": feat.validate_selected_profile(selected, prof),
    }
    print(json.dumps(out, indent=2))
    return 0 if not out["validation_errors"] else 1


def cmd_build(args) -> int:
    json_mode = getattr(args, "json", False)
    stdout_stream = sys.stdout
    quiet = json_mode

    def progress(phase: str, message: str, done: int, total: int) -> None:
        if quiet:
            return
        if phase == "download" and total and done and "Downloaded" not in message and "Cached" not in message:
            return
        if phase in ("indexes", "resolve") and message.startswith("Parsing"):
            return
        label = {"prepare": "prep", "resolve": "deps", "indexes": "deps", "download": "pkgs",
                 "generate": "gen", "verify": "check", "done": "done"}.get(phase, phase)
        suffix = f" [{done}/{total}]" if total else ""
        _say(f"  {label:<5} {message}{suffix}", "dim", sys.stderr if not json_mode else sys.stderr)

    try:
        profile = effective_profile(args.profile, args.set or [])
        selected = parse_features_arg(args.features)
        selected, added = feat.resolve_feature_dependencies(selected)
    except ValueError as exc:
        _say(f"✖ {exc}", "red", sys.stderr)
        return 2

    rels, meta = releases.load_catalog(offline=args.offline)
    try:
        rel = select_release(args.release, rels)
    except ValueError as exc:
        _say(f"✖ {exc}", "red", sys.stderr)
        _print_catalog_status(meta, sys.stderr)
        return 2
    if meta.warning and not quiet:
        _say(f"Warning: {meta.warning}", "amber", sys.stderr)

    errors = feat.validate_selected_profile(selected, profile)
    if errors:
        _say("✖ The defaults profile has validation errors:", "red", sys.stderr)
        for k, msg in errors.items():
            _say(f"  - {k}: {msg}", "red", sys.stderr)
        return 2

    if added and not quiet:
        _say("Auto-added required features: " + ", ".join(FEATURES_BY_ID[a].title for a in added), "dim", sys.stderr)

    req = builder.BuildRequest(
        release=rel, features=selected, profile=profile, output_dir=Path(args.output).expanduser(),
        offline=args.offline, refresh=args.refresh, seed_dirs=_default_seed_dirs(args),
        cache_dir=Path(args.cache_dir).expanduser() if args.cache_dir else None,
        dry_run=args.dry_run, verify=not args.no_verify,
        catalog_source=meta.source, catalog_fetched=meta.fetched_at,
    )
    try:
        result = builder.build_bundle(req, progress=progress)
    except builder.BuildError as exc:
        if json_mode:
            print(json.dumps({"ok": False, "error": str(exc), "details": exc.details}, indent=2))
        else:
            _say(f"✖ Build failed: {exc}", "red", sys.stderr)
            for d in exc.details:
                _say(f"  - {d}", "red", sys.stderr)
        return 1
    except KeyboardInterrupt:
        _say("\n✖ Interrupted.", "red", sys.stderr)
        return 130

    if json_mode:
        payload = {
            "ok": result.ok,
            "output_dir": str(result.output_dir),
            "dry_run": result.dry_run,
            "release": {"id": rel.id, "name": rel.name, "suite": rel.suite, "debian_name": rel.debian_name,
                        "meta_version": rel.meta_version, "pve_manager_version": rel.pve_manager_version},
            "features": result.features,
            "added_features": result.added_features,
            "packages": [
                {"name": r.name, "version": r.version, "arch": r.arch, "filename": r.basename,
                 "size": r.size, "sha256": r.sha256, "repo": r.repo, "url": r.url}
                for r in result.records
            ],
            "packages_total_bytes": result.total_bytes,
            "downloaded_from_network": result.downloaded_from_network,
            "base_package_count": result.base_pkg_count,
            "warnings": result.warnings,
            "syntax_ok": result.syntax_ok,
            "syntax_message": result.syntax_message,
            "checksums_ok": result.checksums_ok,
            "checksum_message": result.checksum_message,
            "script": str(result.script_path) if result.script_path else None,
            "readme": str(result.readme_path) if result.readme_path else None,
            "build_info": str(result.build_info_path) if result.build_info_path else None,
            "duration_seconds": round(result.duration_seconds, 2),
        }
        print(json.dumps(payload, indent=2))
        return 0 if result.ok else 1

    c = _C(_color_enabled())
    if result.dry_run:
        print()
        _say(f"Dry run — {rel.name} ({rel.debian_name})", "white")
        _say(f"Features : {len(result.features)} · packages to bundle: {len(result.records)} "
             f"({generator.human_size(result.total_bytes)})", "dim")
        print()
        print(f"  {'PACKAGE':<26} {'VERSION':<38} {'ARCH':<5} {'SIZE':>9}  REPO")
        print("  " + "─" * 90)
        for r in sorted(result.records, key=lambda x: x.name):
            print(f"  {r.name:<26} {r.version:<38} {r.arch:<5} {generator.human_size(r.size):>9}  {r.repo}")
        for w in result.warnings:
            _say(f"Warning: {w}", "amber", sys.stderr)
        return 0

    print()
    _say(f"✔ Bundle ready in {result.output_dir}", "green")
    print(f"  {c.dim}Target  {c.reset} {rel.name} · {rel.debian_name} · {rel.arch}")
    print(f"  {c.dim}Features{c.reset} {', '.join(FEATURES_BY_ID[f].title for f in result.features)}")
    if result.added_features:
        print(f"  {c.dim}Added   {c.reset} " + ", ".join(FEATURES_BY_ID[f].title for f in result.added_features))
    reused = len(result.records) - result.downloaded_from_network
    pkg_note = f"{result.downloaded_from_network} downloaded, {reused} from cache/seed" if result.records else "none needed"
    print(f"  {c.dim}Packages{c.reset} {len(result.records)} file(s) · {generator.human_size(result.total_bytes)} ({pkg_note})")
    if result.script_path:
        print(f"  {c.dim}Script  {c.reset} {result.script_path}  {c.dim}({result.syntax_message or 'not checked'}){c.reset}")
    if result.readme_path:
        print(f"  {c.dim}README  {c.reset} {result.readme_path}")
    if result.checksums_ok is not None:
        line = f"{c.green}OK{c.reset}" if result.checksums_ok else f"{c.red}FAILED{c.reset}"
        print(f"  {c.dim}Verify  {c.reset} {result.checksum_message} · {line}")
    for w in result.warnings:
        _say(f"  Warning: {w}", "amber", sys.stderr)
    print()
    _say("Next steps", "orange")
    print(f"  1. Copy {result.output_dir}/ to a USB drive (exFAT/Ventoy is fine — run with bash).")
    print(f"  2. On the Proxmox host (local console): sudo bash proxmox-laptop-setup.sh")
    print(f"  3. In the menu start with Quick setup or Guided setup.")
    return 0 if result.ok else 1


def cmd_tui(args) -> int:
    from . import tui
    return tui.run(
        offline=getattr(args, "offline", False),
        release_override=getattr(args, "release", None),
        output_override=getattr(args, "output", None),
    )


# ---------------------------------------------------------------------------
# Parser
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="pve-laptop-toolkit",
        description=f"{APP_NAME} — build a tailored Proxmox VE laptop setup script with offline packages.",
    )
    p.add_argument("--version", action="version", version=f"{APP_NAME} {APP_VERSION}")
    sub = p.add_subparsers(dest="command")

    pt = sub.add_parser("tui", help="launch the interactive full-screen builder (default)")
    pt.add_argument("--offline", action="store_true", help="use only cached release metadata")
    pt.add_argument("--release", "-r", default=None, help="preselect a release id (e.g. 9.3)")
    pt.add_argument("--output", "-o", default=None, help="output directory (default: saved value / dist)")
    pt.set_defaults(func=cmd_tui)

    pb = sub.add_parser("build", help="build the bundle non-interactively")
    pb.add_argument("--release", "-r", default="latest", help="target release id (default: latest)")
    pb.add_argument("--features", default=None,
                    help="comma list of feature ids, 'default', 'all', 'none', modifiers like default,no-sensors")
    pb.add_argument("--profile", default=None, help="JSON file with default-profile overrides")
    pb.add_argument("--set", action="append", default=[], metavar="SECTION.KEY=VALUE",
                    help="override one default value (repeatable), e.g. --set wifi.ssid=Home")
    pb.add_argument("--output", "-o", default="dist", help="output directory (default: dist)")
    pb.add_argument("--offline", action="store_true", help="no network: use cached indexes/packages")
    pb.add_argument("--refresh", action="store_true", help="ignore cached package indexes and re-download them")
    pb.add_argument("--seed-dir", action="append", default=[], help="directory whose .deb files may be reused")
    pb.add_argument("--no-seed", action="store_true", help="do not reuse ./packages as a local seed")
    pb.add_argument("--cache-dir", default=None, help="override the cache directory")
    pb.add_argument("--dry-run", action="store_true", help="resolve dependencies and show the plan only")
    pb.add_argument("--no-verify", action="store_true", help="skip bash -n and checksum verification")
    pb.add_argument("--json", action="store_true", help="print a machine-readable JSON summary")
    pb.set_defaults(func=cmd_build)

    pl = sub.add_parser("list-versions", aliases=["versions"], help="list available Proxmox VE releases")
    pl.add_argument("--offline", action="store_true", help="use cached / built-in catalog only")
    pl.add_argument("--refresh", action="store_true", help="(accepted for symmetry; live fetch is default)")
    pl.add_argument("--json", action="store_true", help="machine-readable output")
    pl.set_defaults(func=cmd_list_versions)

    pf = sub.add_parser("features", aliases=["list-features"], help="show the feature catalog and profile options")
    pf.add_argument("--json", action="store_true", help="machine-readable output")
    pf.set_defaults(func=cmd_features)

    pd = sub.add_parser("defaults", aliases=["show-defaults"], help="show the effective defaults profile as JSON")
    pd.add_argument("--features", default=None, help="feature selection to validate against")
    pd.add_argument("--profile", default=None, help="JSON profile overrides")
    pd.add_argument("--set", action="append", default=[], metavar="SECTION.KEY=VALUE")
    pd.add_argument("--json", action="store_true", help="(output is always JSON)")
    pd.set_defaults(func=cmd_defaults)

    return p


COMMANDS = {"tui", "build", "list-versions", "versions", "features", "list-features", "defaults", "show-defaults"}


def main(argv: Optional[Sequence[str]] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    parser = build_parser()
    if not argv:
        if sys.stdin.isatty() and sys.stdout.isatty():
            args = parser.parse_args(["tui"])
            return args.func(args)
        parser.print_help()
        return 0
    if argv[0] not in COMMANDS and argv[0] not in ("-h", "--help", "--version") and argv[0].startswith("-"):
        # Shorthand: flags without a subcommand mean `build`.
        argv = ["build"] + argv
    args = parser.parse_args(argv)
    if not getattr(args, "command", None):
        parser.print_help()
        return 0
    try:
        return int(args.func(args) or 0)
    except BrokenPipeError:
        return 0
    except KeyboardInterrupt:
        _say("\nInterrupted.", "amber", sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
