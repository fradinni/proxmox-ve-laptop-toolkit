"""Persist builder state between runs (~/.config/pve-laptop-toolkit/state.json)."""
from __future__ import annotations

import json
import os
import time
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import features as feat
from .releases import Release, find_release


def state_path() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME")
    base = Path(xdg).expanduser() if xdg else Path.home() / ".config"
    return base / "pve-laptop-toolkit" / "state.json"


DEFAULT_STATE: Dict[str, Any] = {
    "version": 1,
    "release_id": "",
    "features": [],
    "profile": {},
    "output": "dist",
}


def load_state() -> Dict[str, Any]:
    path = state_path()
    data: Dict[str, Any] = dict(DEFAULT_STATE)
    data["features"] = feat.default_features()
    data["profile"] = feat.default_profile()
    if path.is_file():
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                if isinstance(raw.get("release_id"), str):
                    data["release_id"] = raw["release_id"]
                if isinstance(raw.get("features"), list):
                    valid = [f for f in raw["features"] if f in feat.FEATURES_BY_ID]
                    data["features"] = valid
                if isinstance(raw.get("profile"), dict):
                    data["profile"] = feat.normalize_profile(feat.merge_profile(feat.default_profile(), raw["profile"]))
                if isinstance(raw.get("output"), str) and raw["output"].strip():
                    data["output"] = raw["output"].strip()
        except Exception:  # noqa: BLE001
            pass
    return data


def save_state(release_id: str, features: List[str], profile: Dict[str, Any], output: str) -> None:
    path = state_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "version": 1,
            "release_id": release_id,
            "features": list(features),
            "profile": feat.normalize_profile(profile),
            "output": output,
            "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        tmp.replace(path)
    except Exception:  # noqa: BLE001
        pass


def pick_release(releases: List[Release], release_id: str) -> Optional[Release]:
    if release_id:
        rel = find_release(releases, release_id)
        if rel:
            return rel
    for r in releases:
        if r.is_latest:
            return r
    return releases[0] if releases else None
