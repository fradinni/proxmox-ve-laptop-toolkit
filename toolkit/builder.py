"""High-level bundle build orchestration shared by the CLI and the TUI."""
from __future__ import annotations

import os
import shutil
import subprocess
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

from . import features as feat
from . import generator
from . import packages
from .packages import PackageError, PackageRecord, ResolveResult
from .releases import Release, cache_root

ProgressFn = Callable[[str, str, int, int], None]


class BuildError(Exception):
    def __init__(self, message: str, details: Optional[List[str]] = None):
        super().__init__(message)
        self.details = details or []


@dataclass
class BuildResult:
    release: Release
    features: List[str]
    added_features: List[str]
    profile: Dict[str, Any]
    output_dir: Path
    scripts_only: bool = False
    dry_run: bool = False
    built_at: float = 0.0
    script_path: Optional[Path] = None
    readme_path: Optional[Path] = None
    packages_dir: Optional[Path] = None
    build_info_path: Optional[Path] = None
    profile_path: Optional[Path] = None
    records: List[PackageRecord] = field(default_factory=list)
    total_bytes: int = 0
    downloaded_from_network: int = 0
    base_pkg_count: int = 0
    warnings: List[str] = field(default_factory=list)
    unresolved: List[Tuple[str, str]] = field(default_factory=list)
    syntax_ok: Optional[bool] = None
    syntax_message: str = ""
    checksums_ok: Optional[bool] = None
    checksum_message: str = ""
    catalog_source: str = ""
    catalog_fetched: float = 0.0
    duration_seconds: float = 0.0

    @property
    def ok(self) -> bool:
        return (self.syntax_ok is not False) and (self.checksums_ok is not False)


def _clean_stale_packages(packages_dir: Path, keep_names: Sequence[str]) -> None:
    if not packages_dir.is_dir():
        return
    keep = set(keep_names)
    for f in packages_dir.glob("*.deb"):
        if f.name not in keep:
            try:
                f.unlink()
            except OSError:
                pass


def _verify_syntax(script_path: Path) -> Tuple[Optional[bool], str]:
    bash = shutil.which("bash")
    if not bash:
        return None, "bash not found — syntax check skipped"
    try:
        proc = subprocess.run([bash, "-n", str(script_path)], capture_output=True, text=True, timeout=30)
    except Exception as exc:  # noqa: BLE001
        return False, f"bash -n failed to run: {exc}"
    if proc.returncode == 0:
        return True, "bash -n passed"
    return False, (proc.stderr or proc.stdout).strip() or "bash -n reported an error"


def _verify_checksums(packages_dir: Path, records: Sequence[PackageRecord]) -> Tuple[bool, str]:
    for rec in records:
        path = packages_dir / rec.basename
        if not path.is_file():
            return False, f"missing package file: {rec.basename}"
        digest = packages.sha256_file(path)
        if digest.lower() != rec.sha256.lower():
            return False, f"SHA256 mismatch for {rec.basename} (manifest {rec.sha256[:12]}…, file {digest[:12]}…)"
    sums = packages_dir / "SHA256SUMS"
    if records and not sums.is_file():
        return False, "SHA256SUMS was not written"
    return True, f"{len(records)} package checksum(s) verified"


def build_bundle(req: "BuildRequest", progress: Optional[ProgressFn] = None) -> BuildResult:
    """Validate, resolve, download and generate a complete bundle."""
    started = time.time()
    progress = progress or (lambda *_: None)
    built_at = req.built_at if req.built_at is not None else time.time()

    # ---- 1. selection & defaults -------------------------------------------
    requested = [f for f in feat.FEATURE_IDS if f in set(req.features)]
    unknown = [f for f in req.features if f not in feat.FEATURES_BY_ID]
    if unknown:
        raise BuildError("Unknown feature id(s): " + ", ".join(unknown))
    selected, added = feat.resolve_feature_dependencies(requested)
    profile = feat.normalize_profile(req.profile)
    errors = feat.validate_selected_profile(selected, profile)
    if errors:
        lines = [f"{k}: {msg}" for k, msg in errors.items()]
        raise BuildError("The defaults profile has validation errors.", lines)

    progress("prepare", "Validated feature selection and defaults.", 0, 0)
    roots = feat.feature_package_roots(selected)
    cache_dir = Path(req.cache_dir) if req.cache_dir else cache_root()

    # ---- 2. resolve packages ------------------------------------------------
    res: ResolveResult
    if roots:
        progress("resolve", f"Resolving dependencies for {len(roots)} feature package(s) on {req.release.name}…", 0, 0)
        try:
            res = packages.resolve_packages(
                roots, req.release, cache_dir=cache_dir, offline=req.offline, refresh=req.refresh,
                progress=progress,
            )
        except PackageError as exc:
            raise BuildError(str(exc)) from exc
        except Exception as exc:  # noqa: BLE001
            raise BuildError(f"Package resolution failed: {exc}") from exc
    else:
        res = ResolveResult(records=[], base_size=0, missing_roots=[], warnings=[], unresolved=[])

    records = list(res.records)
    total_bytes = sum(r.size for r in records)
    warnings = list(res.warnings)

    result = BuildResult(
        release=req.release,
        features=selected,
        added_features=added,
        profile=profile,
        output_dir=Path(req.output_dir),
        dry_run=req.dry_run,
        built_at=built_at,
        records=records,
        total_bytes=total_bytes,
        base_pkg_count=res.base_size,
        warnings=warnings,
        unresolved=list(res.unresolved),
        catalog_source=req.catalog_source,
        catalog_fetched=req.catalog_fetched,
    )
    if req.dry_run:
        progress("done", f"Dry run: {len(records)} package(s) would be bundled ({generator.human_size(total_bytes)}).", 0, 0)
        result.duration_seconds = time.time() - started
        return result

    # ---- 3. download packages ----------------------------------------------
    out_dir = Path(req.output_dir)
    try:
        out_dir.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise BuildError(f"Could not create the output directory {out_dir}: {exc}") from exc
    if not os.access(out_dir, os.W_OK):
        raise BuildError(f"The output directory {out_dir} is not writable.")
    pkgs_dir = out_dir / "packages"
    result.packages_dir = pkgs_dir

    if records:
        _clean_stale_packages(pkgs_dir, [r.basename for r in records])
        try:
            downloaded = packages.download_packages(
                records, pkgs_dir, cache_dir=cache_dir, seed_dirs=req.seed_dirs,
                progress=progress, offline=req.offline,
            )
        except PackageError as exc:
            raise BuildError(str(exc)) from exc
        result.downloaded_from_network = downloaded
        try:
            packages.write_bundle_metadata(pkgs_dir, records, req.release, feature_names=selected)
        except Exception as exc:  # noqa: BLE001
            raise BuildError(f"Could not write package metadata: {exc}") from exc
    else:
        # No packages needed: drop stale artifacts from a previous build.
        _clean_stale_packages(pkgs_dir, [])
        for name in ("MANIFEST.txt", "SHA256SUMS"):
            f = pkgs_dir / name
            if f.exists():
                try:
                    f.unlink()
                except OSError:
                    pass
        try:
            if pkgs_dir.is_dir() and not any(pkgs_dir.iterdir()):
                pkgs_dir.rmdir()
        except OSError:
            pass
        if not pkgs_dir.exists():
            result.packages_dir = None
        progress("download", "No extra packages required for this feature selection.", 0, 0)

    # ---- 4. generate script, README and metadata ---------------------------
    progress("generate", "Generating proxmox-laptop-setup.sh…", 0, 0)
    script_path = out_dir / "proxmox-laptop-setup.sh"
    try:
        generator.write_script(script_path, req.release, selected, profile, records,
                               built_at=built_at, added_features=added)
    except Exception as exc:  # noqa: BLE001
        raise BuildError(f"Could not generate the setup script: {exc}") from exc
    result.script_path = script_path
    script_sha = generator.sha256_file(script_path)

    progress("generate", "Writing README.md and build metadata…", 1, 3)
    readme_path = out_dir / "README.md"
    generator.write_readme(
        readme_path, req.release, selected, profile, records, built_at, script_sha,
        added_features=added, warnings=warnings, base_pkg_count=res.base_size,
        catalog_source=req.catalog_source, catalog_fetched=req.catalog_fetched,
        total_downloaded=result.downloaded_from_network,
    )
    result.readme_path = readme_path
    try:
        info_path, profile_path = generator.write_metadata(
            out_dir, req.release, selected, profile, records, built_at, script_path,
            added_features=added, warnings=warnings, base_pkg_count=res.base_size,
            catalog_source=req.catalog_source, catalog_fetched=req.catalog_fetched,
            downloaded_from_network=result.downloaded_from_network,
        )
        result.build_info_path = info_path
        result.profile_path = profile_path
    except Exception as exc:  # noqa: BLE001
        raise BuildError(f"Could not write build metadata: {exc}") from exc

    # ---- 5. verify ----------------------------------------------------------
    if req.verify:
        progress("verify", "Checking the generated script and package checksums…", 2, 3)
        result.syntax_ok, result.syntax_message = _verify_syntax(script_path)
        if records:
            result.checksums_ok, result.checksum_message = _verify_checksums(pkgs_dir, records)
        else:
            result.checksums_ok, result.checksum_message = True, "no packages to verify"
        if not result.ok:
            problems = []
            if result.syntax_ok is False:
                problems.append(result.syntax_message)
            if result.checksums_ok is False:
                problems.append(result.checksum_message)
            raise BuildError("Bundle verification failed.", problems)
    else:
        result.syntax_ok = None
        result.checksums_ok = None

    result.duration_seconds = time.time() - started
    progress("done", f"Bundle ready in {out_dir} ({len(records)} package(s), {generator.human_size(total_bytes)}).", 3, 3)
    return result


@dataclass
class BuildRequest:
    release: Release
    features: List[str]
    profile: Dict[str, Any]
    output_dir: Path
    offline: bool = False
    refresh: bool = False
    seed_dirs: List[Path] = field(default_factory=list)
    cache_dir: Optional[Path] = None
    dry_run: bool = False
    verify: bool = True
    built_at: Optional[float] = None
    catalog_source: str = ""
    catalog_fetched: float = 0.0
