"""Fetch and cache the list of available Proxmox VE releases.

Release information comes from the official Proxmox download servers:

* https://download.proxmox.com/debian/pve/dists/  -> Debian suites (trixie, bookworm, ...)
* .../<suite>/pve-no-subscription/binary-amd64/Packages.gz -> proxmox-ve & pve-manager versions
* https://download.proxmox.com/iso/ -> ISO image names (point releases)

If the network is unavailable the last good catalog is used from the cache,
falling back to a small built-in list.
"""
from __future__ import annotations

import gzip
import json
import lzma
import os
import re
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

PVE_BASE = "https://download.proxmox.com/debian/pve"
ISO_BASE = "https://download.proxmox.com/iso/"
USER_AGENT = "pve-laptop-toolkit/2.0 (+https://github.com/local/pve-laptop-toolkit)"

# Debian suites that Proxmox VE has shipped on.
KNOWN_SUITES: Dict[str, Dict[str, str]] = {
    "trixie": {"debian_version": "13", "debian_codename": "trixie", "debian_name": 'Debian 13 "trixie"'},
    "bookworm": {"debian_version": "12", "debian_codename": "bookworm", "debian_name": 'Debian 12 "bookworm"'},
    "bullseye": {"debian_version": "11", "debian_codename": "bullseye", "debian_name": 'Debian 11 "bullseye"'},
    "forky": {"debian_version": "14", "debian_codename": "forky", "debian_name": 'Debian 14 "forky"'},
}


def cache_root() -> Path:
    env = os.environ.get("PVE_TOOLKIT_CACHE")
    if env:
        return Path(env).expanduser()
    xdg = os.environ.get("XDG_CACHE_HOME")
    base = Path(xdg).expanduser() if xdg else Path.home() / ".cache"
    return base / "pve-laptop-toolkit"


@dataclass
class Release:
    id: str
    major: int
    minor: int
    meta_version: str
    pve_manager_version: str
    suite: str
    debian_version: str
    debian_codename: str
    debian_name: str
    arch: str = "amd64"
    repo_url: str = PVE_BASE
    iso: Optional[str] = None
    is_latest: bool = False

    @property
    def name(self) -> str:
        return f"Proxmox VE {self.id}"

    @property
    def title(self) -> str:
        return f"Proxmox VE {self.id}"

    @property
    def subtitle(self) -> str:
        bits = [f"{self.debian_name}"]
        if self.pve_manager_version:
            bits.append(f"pve-manager {self.pve_manager_version}")
        if self.iso:
            bits.append(self.iso)
        return " · ".join(bits)

    def to_dict(self) -> Dict:
        d = asdict(self)
        d["name"] = self.name
        return d

    @classmethod
    def from_dict(cls, d: Dict) -> "Release":
        return cls(
            id=str(d["id"]),
            major=int(d["major"]),
            minor=int(d["minor"]),
            meta_version=str(d.get("meta_version", d["id"])),
            pve_manager_version=str(d.get("pve_manager_version", "")),
            suite=str(d["suite"]),
            debian_version=str(d.get("debian_version", KNOWN_SUITES.get(d["suite"], {}).get("debian_version", ""))),
            debian_codename=str(d.get("debian_codename", d["suite"])),
            debian_name=str(d.get("debian_name", KNOWN_SUITES.get(d["suite"], {}).get("debian_name", d["suite"]))),
            arch=str(d.get("arch", "amd64")),
            repo_url=str(d.get("repo_url", PVE_BASE)),
            iso=d.get("iso") or None,
            is_latest=bool(d.get("is_latest", False)),
        )


@dataclass
class CatalogMeta:
    source: str  # online | cache | builtin
    fetched_at: float = 0.0
    warning: str = ""
    notes: List[str] = field(default_factory=list)

    @property
    def fetched_label(self) -> str:
        if not self.fetched_at:
            return "built-in list"
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(self.fetched_at))


BUILTIN_RELEASES = (
    ('9.3', '9.3.0', '9.3.1', 'trixie', 'proxmox-ve_9.3-1.iso'),
    ('9.2', '9.2.0', '9.2.41', 'trixie', 'proxmox-ve_9.2-1.iso'),
    ('9.1', '9.1.0', '9.1.19', 'trixie', 'proxmox-ve_9.1-1.iso'),
    ('9.0', '9.0.0', '9.0.18', 'trixie', None),
    ('8.4', '8.4.0', '8.4.21', 'bookworm', 'proxmox-ve_8.4-1.iso'),
    ('8.3', '8.3.0', '8.3.7', 'bookworm', None),
    ('8.2', '8.2.0', '8.2.10', 'bookworm', None),
    ('8.1', '8.1.0', '8.1.11', 'bookworm', None),
    ('8.0', '8.0.2', '8.0.9', 'bookworm', None),
    ('7.4', '7.4-1', '7.4-20', 'bullseye', 'proxmox-ve_7.4-1.iso'),
    ('7.3', '7.3-1', '7.3-6', 'bullseye', None),
    ('7.2', '7.2-1', '7.2-15', 'bullseye', None),
    ('7.1', '7.1-2', '7.1-13', 'bullseye', None),
    ('7.0', '7.0-2', '7.0-15', 'bullseye', None),
)


def _builtin_catalog() -> List[Release]:
    out = []
    for rid, meta, mgr, suite, iso in BUILTIN_RELEASES:
        major, minor = (int(x) for x in rid.split("."))
        info = KNOWN_SUITES[suite]
        out.append(Release(
            id=rid, major=major, minor=minor, meta_version=meta,
            pve_manager_version=mgr, suite=suite,
            debian_version=info["debian_version"],
            debian_codename=info["debian_codename"],
            debian_name=info["debian_name"], iso=iso,
        ))
    out[0].is_latest = True
    return out


def _decompress(data: bytes, name: str) -> bytes:
    if name.endswith(".xz"):
        return lzma.decompress(data)
    return gzip.decompress(data)


def _http_get(url: str, timeout: float = 15.0, retries: int = 1) -> bytes:
    last_err: Optional[Exception] = None
    for attempt in range(retries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "*/*"})
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except Exception as exc:  # noqa: BLE001 - network errors of many kinds
            last_err = exc
            if attempt < retries:
                time.sleep(0.6)
    raise RuntimeError(f"{url}: {last_err}")


def _parse_packages_versions(data: bytes, wanted: Tuple[str, ...]) -> Dict[str, List[str]]:
    text = data.decode("utf-8", "replace")
    found: Dict[str, List[str]] = {w: [] for w in wanted}
    pkg: Optional[str] = None
    for block in text.split("\n\n"):
        if not block.strip():
            continue
        name = ""
        ver = ""
        arch = ""
        for line in block.splitlines():
            if line.startswith("Package: "):
                name = line[9:].strip()
            elif line.startswith("Version: "):
                ver = line[9:].strip()
            elif line.startswith("Architecture: "):
                arch = line[14:].strip()
            elif not line.strip():
                break
        if name in found and arch in ("amd64", "all", ""):
            found[name].append(ver)
    return found


def _parse_deb_version(v: str) -> Tuple[int, int, int]:
    """Very small numeric version weight for choosing the newest release."""
    def rank(part: str) -> int:
        if part.isdigit():
            return int(part)
        if not part:
            return 0
        # split alpha prefix + digits; for tilde suffixes rank lower
        neg = -100 if "~" in part else 0
        nums = re.findall(r"\d+", part)
        return neg + (int(nums[0]) if nums else 0)
    epoch = 0
    rest = v
    if ":" in rest:
        e, rest = rest.split(":", 1)
        if e.isdigit():
            epoch = int(e)
    upstream, _, rev = rest.partition("-")
    up_parts = [rank(p) for p in upstream.split(".")]
    rev_parts = [rank(p) for p in rev.split(".")] if rev else [0]
    return epoch, (up_parts[0] if up_parts else 0) * 1000 + (up_parts[1] if len(up_parts) > 1 else 0), (up_parts[2] if len(up_parts) > 2 else 0) * 1000 + rev_parts[0]


def _discover_suites() -> List[str]:
    html = _http_get(f"{PVE_BASE}/dists/", timeout=12, retries=1).decode("utf-8", "replace")
    suites = re.findall(r'href="([A-Za-z0-9._-]+)/"', html)
    seen = []
    for s in suites:
        if s in KNOWN_SUITES and s not in seen:
            seen.append(s)
    return seen or ["trixie", "bookworm", "bullseye"]


def _fetch_suite_versions(suite: str) -> Tuple[str, Dict[str, List[str]]]:
    last_err: Optional[Exception] = None
    for ext in ("gz", "xz"):
        url = f"{PVE_BASE}/dists/{suite}/pve-no-subscription/binary-amd64/Packages.{ext}"
        try:
            raw = _http_get(url, timeout=25, retries=1)
            data = _decompress(raw, ext)
            return suite, _parse_packages_versions(data, ("proxmox-ve", "pve-manager"))
        except Exception as exc:  # noqa: BLE001
            last_err = exc
    raise RuntimeError(f"Could not fetch {suite} package list: {last_err}")


def _fetch_isos() -> Dict[Tuple[int, int], str]:
    html = _http_get(ISO_BASE, timeout=12, retries=1).decode("utf-8", "replace")
    isos: Dict[Tuple[int, int], Tuple[Tuple[int, int], str]] = {}
    for m in re.finditer(r"proxmox-ve_(\d+)\.(\d+)-(\d+)(-arm64)?\.iso", html):
        if m.group(4):
            continue
        major, minor, build = int(m.group(1)), int(m.group(2)), int(m.group(3))
        fname = f"proxmox-ve_{major}.{minor}-{build}.iso"
        key = (major, minor)
        prev = isos.get(key)
        if prev is None or (build, fname) > prev:
            isos[key] = (build, fname)
    return {k: v[1] for k, v in isos.items()}


def fetch_releases(timeout: float = 15.0) -> Tuple[List[Release], CatalogMeta]:
    notes: List[str] = []
    suites = _discover_suites()
    versions_by_suite: Dict[str, Dict[str, List[str]]] = {}
    with ThreadPoolExecutor(max_workers=max(1, len(suites))) as pool:
        futures = {pool.submit(_fetch_suite_versions, s): s for s in suites}
        for fut in futures:
            suite = futures[fut]
            try:
                _, versions = fut.result()
                versions_by_suite[suite] = versions
            except Exception as exc:  # noqa: BLE001
                notes.append(f"{suite}: {exc}")
    if not versions_by_suite:
        raise RuntimeError("; ".join(notes) or "no Proxmox suites reachable")
    try:
        isos = _fetch_isos()
    except Exception as exc:  # noqa: BLE001
        isos = {}
        notes.append(f"ISO listing unavailable: {exc}")

    releases: List[Release] = []
    for suite, versions in versions_by_suite.items():
        info = KNOWN_SUITES.get(suite, {"debian_version": "?", "debian_codename": suite, "debian_name": suite})
        meta_by_minor: Dict[Tuple[int, int], str] = {}
        for v in versions.get("proxmox-ve", []):
            m = re.match(r"^(\d+)\.(\d+)", v)
            if not m:
                continue
            key = (int(m.group(1)), int(m.group(2)))
            if key not in meta_by_minor or _deb_version_key(v) > _deb_version_key(meta_by_minor[key]):
                meta_by_minor[key] = v
        for (major, minor), meta in meta_by_minor.items():
            mgr_versions = []
            for v in versions.get("pve-manager", []):
                m = re.match(rf"^{major}\.{minor}(?:[.\-]|$)", v)
                if m:
                    mgr_versions.append(v)
            mgr = max(mgr_versions, key=_deb_version_key) if mgr_versions else ""
            releases.append(Release(
                id=f"{major}.{minor}", major=major, minor=minor,
                meta_version=meta, pve_manager_version=mgr, suite=suite,
                debian_version=info["debian_version"],
                debian_codename=info["debian_codename"],
                debian_name=info["debian_name"],
                iso=isos.get((major, minor)),
            ))
    if not releases:
        raise RuntimeError("no Proxmox VE releases found in repository metadata")
    releases.sort(key=lambda r: (r.major, r.minor, _deb_version_key(r.meta_version)), reverse=True)
    releases[0].is_latest = True
    meta = CatalogMeta(source="online", fetched_at=time.time(), notes=notes)
    return releases, meta


def _deb_version_key(v: str) -> Tuple:
    # numeric-ish key good enough for proxmox-ve / pve-manager version ordering
    parts = re.split(r"[.\-:]", v)
    out = []
    for p in parts:
        m = re.match(r"^(\d+)", p)
        out.append(int(m.group(1)) if m else 0)
    out += [0] * 4
    return tuple(out[:5])


def _cache_file() -> Path:
    return cache_root() / "releases.json"


def load_saved_catalog() -> Tuple[Optional[List[Release]], Optional[CatalogMeta]]:
    path = _cache_file()
    if not path.is_file():
        return None, None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        releases = [Release.from_dict(r) for r in data.get("releases", [])]
        if not releases:
            return None, None
        meta = CatalogMeta(source="cache", fetched_at=float(data.get("fetched_at", 0)),
                           warning=data.get("warning", ""), notes=list(data.get("notes", [])))
        return releases, meta
    except Exception:  # noqa: BLE001
        return None, None


def save_catalog(releases: List[Release], meta: CatalogMeta) -> None:
    path = _cache_file()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "fetched_at": meta.fetched_at or time.time(),
            "notes": meta.notes,
            "releases": [r.to_dict() for r in releases],
        }
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        tmp.replace(path)
    except Exception:  # noqa: BLE001
        pass


def load_catalog(force_refresh: bool = False, offline: bool = False) -> Tuple[List[Release], CatalogMeta]:
    """Return (releases, meta). Never raises; falls back to cache then built-in."""
    cached, cached_meta = load_saved_catalog()
    if offline:
        if cached:
            cached_meta.source = "cache"
            cached_meta.warning = "Offline mode — showing cached release information."
            return cached, cached_meta
        rels = _builtin_catalog()
        return rels, CatalogMeta(source="builtin", warning="Offline mode — showing built-in release list.")
    try:
        releases, meta = fetch_releases()
        save_catalog(releases, meta)
        return releases, meta
    except Exception as exc:  # noqa: BLE001
        err = str(exc)
        if cached:
            cached_meta.source = "cache"
            cached_meta.warning = f"Could not refresh releases ({err}); showing cached list from {cached_meta.fetched_label}."
            return cached, cached_meta
        rels = _builtin_catalog()
        return rels, CatalogMeta(source="builtin", warning=f"Could not fetch releases ({err}); showing built-in list.")


def find_release(releases: List[Release], release_id: str) -> Optional[Release]:
    rid = str(release_id).strip().lstrip("vV")
    for r in releases:
        if r.id == rid or r.meta_version == rid:
            return r
    # allow "9" to mean latest 9.x
    if re.fullmatch(r"\d+", rid):
        for r in releases:
            if r.major == int(rid):
                return r
    return None
