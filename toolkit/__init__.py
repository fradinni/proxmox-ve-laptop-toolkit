"""PVE Laptop Toolkit — lightweight stdlib-only builder for Proxmox VE laptop bundles."""

from .features import (
    APP_NAME,
    APP_VERSION,
    CATEGORIES,
    CONFIG_SECTIONS,
    FEATURE_IDS,
    FEATURES,
    FEATURES_BY_ID,
    Feature,
)

__all__ = [
    "APP_NAME", "APP_VERSION", "CATEGORIES", "CONFIG_SECTIONS",
    "FEATURE_IDS", "FEATURES", "FEATURES_BY_ID", "Feature",
]
__version__ = APP_VERSION
