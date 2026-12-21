"""Debian/Proxmox package index handling, dependency resolution and download.

The resolver mirrors how the original offline bundle was produced: it computes
the dependency closure of the Proxmox base system (``proxmox-ve``) for the
target Debian suite and then, for the selected features, bundles only the
packages that are not already part of that base system.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import lzma
import os
import re
import shutil
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from functools import cmp_to_key
from pathlib import Path
from typing import Callable, Dict, Iterable, List, Optional, Sequence, Tuple

from .releases import Release, cache_root

USER_AGENT = "pve-laptop-toolkit/2.0"
INDEX_TTL_SECONDS = 6 * 3600

ProgressFn = Callable[[str, str, int, int], None]


class PackageError(Exception):
    pass


# ---------------------------------------------------------------------------
# Debian version comparison (dpkg algorithm)
# ---------------------------------------------------------------------------

def _char_order(c: str) -> int:
    if c == "~":
        return -1
    if c.isdigit():
        return 0
    if ("A" <= c <= "Z") or ("a" <= c <= "z"):
        return ord(c)
    return ord(c) + 256


def _verrevcmp(a: str, b: str) -> int:
    ia = ib = 0
    la, lb = len(a), len(b)
    while ia < la or ib < lb:
        first_diff = 0
        while (ia < la and not a[ia].isdigit()) or (ib < lb and not b[ib].isdigit()):
            ac = _char_order(a[ia]) if ia < la and not a[ia].isdigit() else 0
            bc = _char_order(b[ib]) if ib < lb and not b[ib].isdigit() else 0
            if ac != bc:
                return -1 if ac < bc else 1
            ia += 1
            ib += 1
        while ia < la and a[ia] == "0":
            ia += 1
        while ib < lb and b[ib] == "0":
            ib += 1
        while ia < la and a[ia].isdigit() and ib < lb and b[ib].isdigit():
            if first_diff == 0:
                first_diff = ord(a[ia]) - ord(b[ib])
            ia += 1
            ib += 1
        if ia < la and a[ia].isdigit():
            return 1
        if ib < lb and b[ib].isdigit():
            return -1
        if first_diff:
            return -1 if first_diff < 0 else 1
    return 0


def _split_version(v: str) -> Tuple[int, str, str]:
    v = v.strip()
    epoch = 0
    if ":" in v:
        e, v = v.split(":", 1)
        try:
            epoch = int(e)
        except ValueError:
            epoch = 0
    if "-" in v:
        up, rev = v.rsplit("-", 1)
    else:
        up, rev = v, ""
    return epoch, up, rev


def compare_versions(a: str, b: str) -> int:
    """Return -1, 0 or 1 comparing two Debian versions."""
    ea, ua, ra = _split_version(a)
    eb, ub, rb = _split_version(b)
    if ea != eb:
        return -1 if ea < eb else 1
    c = _verrevcmp(ua, ub)
    if c:
        return c
    return _verrevcmp(ra, rb)


def version_compare(a: str, b: str) -> int:
    return compare_versions(a, b)


def _version_ok(version: str, op: Optional[str], wanted: Optional[str]) -> bool:
    if not op or wanted is None:
        return True
    c = compare_versions(version, wanted)
    if op in (">=",):
        return c >= 0
    if op in (">", ">>"):
        return c > 0
    if op in ("<=",):
        return c <= 0
    if op in ("<", "<<"):
        return c < 0
    if op == "=":
        return c == 0
    return False


# ---------------------------------------------------------------------------
# Repository setup and index cache
# ---------------------------------------------------------------------------

@dataclass
class RepoSpec:
    name: str
    base_url: str
    component: str
    suite: str
    required: bool = True
    priority: int = 0  # higher preferred when versions are equal


def repo_specs(suite: str) -> List[RepoSpec]:
    return [
        RepoSpec("pve", "https://download.proxmox.com/debian/pve", "pve-no-subscription", suite, True, 10),
        RepoSpec("debian-main", "https://deb.debian.org/debian", "main", suite, True, 0),
        RepoSpec("debian-updates", "https://deb.debian.org/debian", "main", f"{suite}-updates", False, 0),
        RepoSpec("debian-security", "https://deb.debian.org/debian-security", "main", f"{suite}-security", False, 0),
    ]


@dataclass
class IndexFetchResult:
    repo: RepoSpec
    path: Optional[Path]
    warning: Optional[str] = None


def _index_dir(cache_dir: Path, suite: str) -> Path:
    return cache_dir / "indexes" / suite


def _cached_index_files(cache_dir: Path, repo: RepoSpec) -> List[Path]:
    d = _index_dir(cache_dir, repo.suite)
    return [d / f"{repo.name}.Packages.{ext}" for ext in ("xz", "gz")]


def _meta_path(cache_dir: Path, repo: RepoSpec) -> Path:
    return _index_dir(cache_dir, repo.suite) / f"{repo.name}.meta.json"


def _read_meta(cache_dir: Path, repo: RepoSpec) -> Dict:
    try:
        return json.loads(_meta_path(cache_dir, repo).read_text(encoding="utf-8"))
    except Exception:  # noqa: BLE001
        return {}


def _pick_cached(cache_dir: Path, repo: RepoSpec) -> Optional[Path]:
    for p in _cached_index_files(cache_dir, repo):
        if p.is_file() and p.stat().st_size > 100:
            return p
    return None


def _download_index(repo: RepoSpec, timeout: float = 30.0) -> Tuple[bytes, str]:
    last_err: Optional[Exception] = None
    for ext in ("xz", "gz"):
        url = f"{repo.base_url}/dists/{repo.suite}/{repo.component}/binary-amd64/Packages.{ext}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "*/*"})
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = resp.read()
            if len(data) < 100 or data.lstrip()[:1] == b"<":
                raise RuntimeError("unexpected non-index response")
            if ext == "xz":
                lzma.decompress(data[:4096] if False else data)
            else:
                gzip.decompress(data[:4096] if False else data)
            return data, ext
        except Exception as exc:  # noqa: BLE001
            last_err = exc
    raise PackageError(f"Could not download {repo.name} index for {repo.suite}: {last_err}")


def fetch_index(repo: RepoSpec, cache_dir: Path, offline: bool = False, refresh: bool = False) -> IndexFetchResult:
    cached = _pick_cached(cache_dir, repo)
    meta = _read_meta(cache_dir, repo)
    fetched_at = float(meta.get("fetched_at", 0) or 0)
    fresh = cached is not None and (time.time() - fetched_at) < INDEX_TTL_SECONDS
    if cached is not None and (offline or (fresh and not refresh)):
        return IndexFetchResult(repo, cached, None)
    if offline:
        if cached is not None:
            return IndexFetchResult(repo, cached, None)
        msg = f"offline mode and no cached index for {repo.name} ({repo.suite})"
        if repo.required:
            raise PackageError(msg)
        return IndexFetchResult(repo, None, msg)
    try:
        data, ext = _download_index(repo)
    except PackageError as exc:
        if cached is not None:
            return IndexFetchResult(repo, cached, f"{exc}; using cached index from {time.strftime('%Y-%m-%d %H:%M', time.localtime(fetched_at))}")
        if repo.required:
            raise
        return IndexFetchResult(repo, None, str(exc))
    d = _index_dir(cache_dir, repo.suite)
    d.mkdir(parents=True, exist_ok=True)
    for old in _cached_index_files(cache_dir, repo):
        try:
            old.unlink()
        except OSError:
            pass
    path = d / f"{repo.name}.Packages.{ext}"
    tmp = path.with_suffix(path.suffix + ".part")
    tmp.write_bytes(data)
    tmp.replace(path)
    try:
        _meta_path(cache_dir, repo).write_text(json.dumps({
            "fetched_at": time.time(),
            "url": f"{repo.base_url}/dists/{repo.suite}/{repo.component}/binary-amd64/Packages.{ext}",
            "size": len(data),
        }), encoding="utf-8")
    except OSError:
        pass
    return IndexFetchResult(repo, path, None)


def _read_index_bytes(path: Path) -> bytes:
    raw = path.read_bytes()
    if path.suffix == ".xz":
        return lzma.decompress(raw)
    if path.suffix == ".gz":
        return gzip.decompress(raw)
    return raw


def parse_packages_text(text: str, repo_name: str, priority: int, base_url: str) -> List[Dict[str, str]]:
    out: List[Dict[str, str]] = []
    keep = ("Package", "Version", "Architecture", "Depends", "Pre-Depends", "Provides", "Filename", "Size", "SHA256", "Priority", "Essential")
    for block in text.split("\n\n"):
        if not block.strip():
            continue
        stanza: Dict[str, str] = {}
        key: Optional[str] = None
        for line in block.splitlines():
            if line[:1] in (" ", "\t") and key:
                stanza[key] = stanza.get(key, "") + "\n" + line
            elif ":" in line:
                k, v = line.split(":", 1)
                key = k
                if k in keep:
                    stanza[k] = v.strip()
        if "Package" not in stanza or "Version" not in stanza or "Filename" not in stanza:
            continue
        arch = stanza.get("Architecture", "")
        if arch not in ("amd64", "all"):
            continue
        if "SHA256" not in stanza:
            continue
        stanza["_repo"] = repo_name
        stanza["_priority"] = str(priority)
        stanza["_base_url"] = base_url
        out.append(stanza)
    return out


# ---------------------------------------------------------------------------
# Dependency parsing and resolution
# ---------------------------------------------------------------------------

_DEP_RE = re.compile(
    r"^([a-z0-9][a-z0-9+.\-]*)(?::[a-z0-9\-]+)?\s*(?:\(\s*(<<|<=|=|>=|>>|<|>)\s*([^)\s]+)\s*\))?\s*(?:\[[^\]]*\])?\s*(?:<[^>]*>)?$"
)


def parse_dep_groups(stanza: Dict[str, str]) -> List[List[Tuple[str, Optional[str], Optional[str]]]]:
    groups: List[List[Tuple[str, Optional[str], Optional[str]]]] = []
    for field in ("Pre-Depends", "Depends"):
        raw = stanza.get(field, "")
        for part in raw.split(","):
            part = part.strip()
            if not part:
                continue
            alts: List[Tuple[str, Optional[str], Optional[str]]] = []
            for alt in part.split("|"):
                alt = alt.strip()
                if not alt:
                    continue
                m = _DEP_RE.match(alt)
                if not m:
                    continue
                name, op, ver = m.group(1), m.group(2), m.group(3)
                alts.append((name, op, ver))
            if alts:
                groups.append(alts)
    return groups


def parse_provides(stanza: Dict[str, str]) -> List[Tuple[str, Optional[str]]]:
    out: List[Tuple[str, Optional[str]]] = []
    raw = stanza.get("Provides", "")
    for part in raw.split(","):
        part = part.strip()
        if not part:
            continue
        m = re.match(r"^([a-z0-9][a-z0-9+.\-]*)(?::[a-z0-9\-]+)?\s*(?:\(\s*=\s*([^)\s]+)\s*\))?$", part)
        if m:
            out.append((m.group(1), m.group(2)))
    return out


def _sat(version: str, op: Optional[str], wanted: Optional[str]) -> bool:
    return _version_ok(version, op, wanted)


class PackageUniverse:
    def __init__(self) -> None:
        self.cands: Dict[str, List[Dict[str, str]]] = {}
        self.providers: Dict[str, List[Tuple[Dict[str, str], Optional[str]]]] = {}

    def add(self, stanza: Dict[str, str]) -> None:
        self.cands.setdefault(stanza["Package"], []).append(stanza)
        for name, ver in parse_provides(stanza):
            self.providers.setdefault(name, []).append((stanza, ver))

    def finish(self) -> None:
        def cmp_stanza(a: Dict[str, str], b: Dict[str, str]) -> int:
            c = compare_versions(a["Version"], b["Version"])
            if c:
                return -c  # best/highest first
            pa, pb = int(a.get("_priority", "0")), int(b.get("_priority", "0"))
            if pa != pb:
                return -1 if pa > pb else 1
            return -1 if a["Package"] < b["Package"] else (1 if a["Package"] > b["Package"] else 0)

        key = cmp_to_key(cmp_stanza)
        for name in self.cands:
            self.cands[name].sort(key=key)
        for name in self.providers:
            self.providers[name].sort(key=lambda t: key(t[0]))

    def best(self, name: str, op: Optional[str] = None, ver: Optional[str] = None) -> Optional[Dict[str, str]]:
        for s in self.cands.get(name, []):
            if _sat(s["Version"], op, ver):
                return s
        return None

    def best_provider(self, name: str, op: Optional[str] = None, ver: Optional[str] = None) -> Optional[Dict[str, str]]:
        for s, pver in self.providers.get(name, []):
            if op is None:
                return s
            if pver is not None and _sat(pver, op, ver):
                return s
        return None


@dataclass
class ResolveResult:
    records: List["PackageRecord"]
    base_size: int
    missing_roots: List[str] = field(default_factory=list)
    warnings: List[str] = field(default_factory=list)
    unresolved: List[Tuple[str, str]] = field(default_factory=list)


@dataclass
class PackageRecord:
    name: str
    version: str
    arch: str
    filename: str
    url: str
    size: int
    sha256: str
    repo: str

    @property
    def basename(self) -> str:
        return Path(self.filename).name

    def to_manifest_row(self) -> str:
        return f"{self.name}\t{self.version}\t{self.arch}\t{self.basename}"


def _base_satisfied(base: Dict[str, Dict[str, str]], universe: PackageUniverse, name: str,
                    op: Optional[str], ver: Optional[str]) -> bool:
    if name in base:
        return _sat(base[name]["Version"], op, ver)
    # virtual package provided by a base package
    for s, pver in universe.providers.get(name, []):
        if s["Package"] in base:
            if op is None:
                return True
            if pver is not None and _sat(pver, op, ver):
                return True
    return False


def compute_closure(universe: PackageUniverse, roots: Sequence[str], base: Optional[Dict[str, Dict[str, str]]] = None,
                    base_satisfied: bool = True) -> Tuple[Dict[str, Dict[str, str]], List[Tuple[str, Optional[str], Optional[str]]]]:
    """Resolve dependency closure of ``roots``.

    When ``base`` is given, dependencies already satisfied by the base system
    are not included (their newer counterparts are only added if a versioned
    constraint cannot be met by the base version).
    """
    selected: Dict[str, Dict[str, str]] = {}
    missing: List[Tuple[str, Optional[str], Optional[str]]] = []

    def resolves_in_base(name: str, op: Optional[str], ver: Optional[str]) -> bool:
        return base is not None and base_satisfied and _base_satisfied(base, universe, name, op, ver)

    def find_candidate(name: str, op: Optional[str], ver: Optional[str]) -> Optional[Dict[str, str]]:
        s = universe.best(name, op, ver)
        if s is not None:
            return s
        return universe.best_provider(name, op, ver)

    def already_selected_ok(name: str, op: Optional[str], ver: Optional[str]) -> bool:
        if name in selected and _sat(selected[name]["Version"], op, ver):
            return True
        # a selected provider may satisfy virtual deps
        for s, pver in universe.providers.get(name, []):
            if s["Package"] in selected and (op is None or (pver is not None and _sat(pver, op, ver))):
                return True
        return False

    def visit(name: str, op: Optional[str] = None, ver: Optional[str] = None, chain: str = "") -> bool:
        if resolves_in_base(name, op, ver):
            return True
        if already_selected_ok(name, op, ver):
            return True
        stanza = find_candidate(name, op, ver)
        if stanza is None:
            missing.append((name, op, ver))
            return False
        pkg = stanza["Package"]
        if pkg in selected:
            return _sat(selected[pkg]["Version"], op, ver)
        selected[pkg] = stanza
        for alts in parse_dep_groups(stanza):
            satisfied = False
            # 1) already satisfied by base / selection
            for (an, aop, aver) in alts:
                if resolves_in_base(an, aop, aver) or already_selected_ok(an, aop, aver):
                    satisfied = True
                    break
            if satisfied:
                continue
            # 2) choose the first resolvable alternative
            chosen = None
            for (an, aop, aver) in alts:
                if universe.best(an, aop, aver) is not None or universe.best_provider(an, aop, aver) is not None:
                    chosen = (an, aop, aver)
                    break
            if chosen is None:
                # Prefer an alternative provided by a base package if any, otherwise record missing
                alt = alts[0]
                missing.append((alt[0], alt[1], alt[2]))
                continue
            an, aop, aver = chosen
            if not visit(an, aop, aver, chain=f"{chain} > {pkg}" if chain else pkg):
                # try other alternatives before giving up
                ok = False
                for (bn, bop, bver) in alts:
                    if (bn, bop, bver) == chosen:
                        continue
                    if universe.best(bn, bop, bver) is not None or universe.best_provider(bn, bop, bver) is not None:
                        if visit(bn, bop, bver, chain=pkg):
                            ok = True
                            break
                if not ok:
                    continue
        return True

    for root in roots:
        visit(root)
    return selected, missing


def _record_from_stanza(s: Dict[str, str]) -> PackageRecord:
    base = s["_base_url"].rstrip("/")
    filename = s["Filename"]
    return PackageRecord(
        name=s["Package"], version=s["Version"], arch=s.get("Architecture", "all"),
        filename=filename, url=f"{base}/{filename}",
        size=int(s.get("Size", "0") or 0), sha256=s.get("SHA256", ""), repo=s.get("_repo", ""),
    )


def resolve_packages(roots: Sequence[str], release: Release, cache_dir: Optional[Path] = None,
                     offline: bool = False, refresh: bool = False,
                     progress: Optional[ProgressFn] = None) -> ResolveResult:
    progress = progress or (lambda *_: None)
    cache_dir = Path(cache_dir) if cache_dir else cache_root()
    specs = repo_specs(release.suite)
    results = fetch_index(specs[0], cache_dir, offline, refresh)  # type: ignore[arg-type]
    # fetch remaining indexes in parallel
    warnings: List[str] = []
    if results.warning:
        warnings.append(results.warning)
    index_results: Dict[str, IndexFetchResult] = {specs[0].name: results}
    with ThreadPoolExecutor(max_workers=3) as pool:
        futs = {pool.submit(fetch_index, s, cache_dir, offline, refresh): s for s in specs[1:]}
        for fut in as_completed(futs):
            spec = futs[fut]
            try:
                res = fut.result()
            except PackageError as exc:
                if spec.required:
                    raise
                res = IndexFetchResult(spec, None, str(exc))
            index_results[spec.name] = res
            if res.warning:
                warnings.append(res.warning)

    universe = PackageUniverse()
    for spec in specs:
        res = index_results.get(spec.name)
        if not res or not res.path:
            continue
        progress("indexes", f"Parsing {spec.name} ({spec.suite}) index…", 0, 0)
        try:
            text = _read_index_bytes(res.path).decode("utf-8", "replace")
        except Exception as exc:  # noqa: BLE001
            if spec.required:
                raise PackageError(f"Cached index for {spec.name} is corrupt ({exc}); re-run with --refresh-index") from exc
            warnings.append(f"{spec.name}: cached index unreadable ({exc})")
            continue
        for stanza in parse_packages_text(text, spec.name, spec.priority, spec.base_url):
            universe.add(stanza)
    universe.finish()
    if not universe.cands:
        raise PackageError("package indexes are empty — cannot resolve packages")
    if "proxmox-ve" not in universe.cands:
        raise PackageError(f"proxmox-ve package not found in the {release.suite} Proxmox repository")

    progress("resolve", f"Computing the Proxmox VE {release.major} base system closure…", 0, 0)
    base, base_missing = compute_closure(universe, ["proxmox-ve"])
    if not base:
        raise PackageError("failed to compute the Proxmox base system closure")
    if base_missing:
        # Not fatal: unusual virtual packages in the base metadata.
        hints = ", ".join(sorted({m[0] for m in base_missing})[:5])
        warnings.append(f"Base closure had {len(base_missing)} unresolved virtual/optional dependencies ({hints})")

    progress("resolve", "Resolving feature package dependencies…", 0, 0)
    need, missing = compute_closure(universe, list(roots), base=base)
    missing_roots: List[str] = []
    unresolved: List[Tuple[str, str]] = []
    for name, op, ver in missing:
        if name in roots and name not in need:
            if name not in missing_roots:
                missing_roots.append(name)
        else:
            unresolved.append((name, f"{op or ''}{ver or ''}".strip()))
    for name in missing_roots:
        warnings.append(f"Package '{name}' is not available for {release.name} ({release.suite}) — it will be skipped")
    if unresolved:
        sample = ", ".join(sorted({f"{n} {c}".strip() for n, c in unresolved})[:6])
        warnings.append(f"{len(unresolved)} dependency reference(s) could not be resolved ({sample})")

    records = [_record_from_stanza(need[p]) for p in sorted(need)]
    records.sort(key=lambda r: r.name)
    progress("resolve", f"Resolved {len(records)} package(s) to download.", len(records), len(records))
    return ResolveResult(records=records, base_size=len(base), missing_roots=missing_roots, warnings=warnings, unresolved=unresolved)


# ---------------------------------------------------------------------------
# Downloads
# ---------------------------------------------------------------------------

def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 256), b""):
            h.update(chunk)
    return h.hexdigest()


def _load_seed_dir(seed_dir: Path) -> Dict[str, str]:
    """Return {sha256: filepath} from a directory with SHA256SUMS."""
    sums = seed_dir / "SHA256SUMS"
    out: Dict[str, str] = {}
    if not sums.is_file():
        return out
    try:
        for line in sums.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.strip().split(None, 1)
            if len(parts) == 2:
                digest, fname = parts[0].lower(), parts[1].strip().lstrip("*")
                p = seed_dir / fname
                if p.is_file():
                    out[digest] = str(p)
    except Exception:  # noqa: BLE001
        pass
    return out


def _cache_deb_path(cache_dir: Path, rec: PackageRecord) -> Path:
    """Cache filename for a package (flatten the repository path)."""
    return cache_dir / "debs" / f"{rec.sha256[:16]}_{Path(rec.filename).name}"


def _download_one(rec: PackageRecord, cache_dir: Path, timeout: float = 60.0) -> bool:
    """Download/cache one package. Returns True if fetched from network."""
    debs_dir = cache_dir / "debs"
    debs_dir.mkdir(parents=True, exist_ok=True)
    target = _cache_deb_path(cache_dir, rec)
    if target.is_file() and sha256_file(target) == rec.sha256.lower():
        return False
    last_err: Optional[Exception] = None
    for attempt in range(2):
        tmp = target.with_suffix(target.suffix + f".part{attempt}")
        try:
            req = urllib.request.Request(rec.url, headers={"User-Agent": USER_AGENT, "Accept": "*/*"})
            with urllib.request.urlopen(req, timeout=timeout) as resp, open(tmp, "wb") as f:
                shutil.copyfileobj(resp, f, length=1024 * 512)
            digest = sha256_file(tmp)
            if digest != rec.sha256.lower():
                raise PackageError(f"SHA256 mismatch for {rec.filename} (expected {rec.sha256[:12]}…, got {digest[:12]}…)")
            tmp.replace(target)
            return True
        except Exception as exc:  # noqa: BLE001
            last_err = exc
            try:
                tmp.unlink()
            except OSError:
                pass
            time.sleep(0.4)
    raise PackageError(f"Failed to download {rec.filename} from {rec.url}: {last_err}")


def download_packages(records: Sequence[PackageRecord], dest_dir: Path, cache_dir: Optional[Path] = None,
                      seed_dirs: Optional[Sequence[Path]] = None, progress: Optional[ProgressFn] = None,
                      max_workers: int = 4, offline: bool = False) -> int:
    """Populate ``dest_dir`` with the package files. Returns number downloaded from network."""
    progress = progress or (lambda *_: None)
    cache_dir = Path(cache_dir) if cache_dir else cache_root()
    dest_dir = Path(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    seeds: Dict[str, str] = {}
    for sd in seed_dirs or []:
        if sd and Path(sd).is_dir():
            seeds.update(_load_seed_dir(Path(sd)))

    total = len(records)
    downloaded = 0
    done = 0
    lock = threading.Lock()
    errors: List[str] = []

    def prepare_cache(rec: PackageRecord) -> Tuple[PackageRecord, bool]:
        """Ensure package exists in cache (copy from seed/local cache or download)."""
        nonlocal downloaded
        debs_dir = cache_dir / "debs"
        debs_dir.mkdir(parents=True, exist_ok=True)
        target = _cache_deb_path(cache_dir, rec)
        if target.is_file() and sha256_file(target) == rec.sha256.lower():
            with lock:
                downloaded += 0
            return rec, False
        seed = seeds.get(rec.sha256.lower())
        if seed:
            try:
                if sha256_file(Path(seed)) == rec.sha256.lower():
                    shutil.copyfile(seed, target)
                    return rec, False
            except Exception:  # noqa: BLE001
                pass
        if offline:
            raise PackageError(f"{rec.basename} is not in the local cache and offline mode is on")
        fetched = _download_one(rec, cache_dir)
        with lock:
            if fetched:
                downloaded += 1
        return rec, fetched

    if total:
        progress("download", f"Preparing {total} package(s)…", 0, total)
    with ThreadPoolExecutor(max_workers=max(1, max_workers)) as pool:
        futs = {pool.submit(prepare_cache, rec): rec for rec in records}
        for fut in as_completed(futs):
            rec = futs[fut]
            try:
                _, fetched = fut.result()
            except Exception as exc:  # noqa: BLE001
                errors.append(str(exc))
                done += 1
                progress("download", f"Failed: {rec.basename} — {exc}", done, total)
                continue
            src = _cache_deb_path(cache_dir, rec)
            dst = dest_dir / Path(rec.filename).name
            try:
                shutil.copyfile(src, dst)
            except Exception as exc:  # noqa: BLE001
                errors.append(f"could not copy {rec.basename}: {exc}")
            done += 1
            verb = "Downloaded" if fetched else "Cached"
            progress("download", f"{verb} {rec.basename}", done, total)
    if errors:
        raise PackageError("Package download failed:\n  - " + "\n  - ".join(errors[:8]))
    return downloaded


def write_bundle_metadata(dest_dir: Path, records: Sequence[PackageRecord], release: Release,
                          feature_names: Optional[Sequence[str]] = None) -> None:
    dest = Path(dest_dir)
    dest.mkdir(parents=True, exist_ok=True)
    lines = [
        f"# Offline package manifest for {release.name} ({release.debian_name}, {release.arch})",
        f"# Generated: {time.strftime('%Y-%m-%d %H:%M:%S')}",
        f"# Resolved against: pve-no-subscription ({release.suite}) + Debian main/updates/security ({release.suite})",
    ]
    if feature_names:
        lines.append(f"# Features: {', '.join(feature_names)}")
    lines.append("# Format: package<TAB>version<TAB>architecture<TAB>filename")
    for rec in records:
        lines.append(rec.to_manifest_row())
    (dest / "MANIFEST.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
    sum_lines = []
    for rec in sorted(records, key=lambda r: r.basename):
        p = dest / rec.basename
        digest = sha256_file(p) if p.is_file() else rec.sha256
        sum_lines.append(f"{digest}  {rec.basename}")
    (dest / "SHA256SUMS").write_text("\n".join(sum_lines) + ("\n" if sum_lines else ""), encoding="utf-8")
