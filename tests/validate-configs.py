#!/usr/bin/env python3
"""Suite 4a: Parse and validate every JSON, YAML, and INI config file in the kit."""

from __future__ import annotations

import configparser
import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ASSETS_DIR = ROOT / "assets"
OVERLAY_WIN_DIR = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def main() -> int:
    errors: list[str] = []
    checked = 0

    # 1. Parse all JSON, YAML, INI files in assets/ and overlay/
    scan_roots = [ASSETS_DIR, OVERLAY_WIN_DIR]
    for base in scan_roots:
        for p in sorted(base.rglob("*")):
            if not p.is_file() or "__pycache__" in p.parts:
                continue
            suf = p.suffix.lower()
            try:
                if suf == ".json":
                    json.loads(p.read_text(encoding="utf-8"))
                    checked += 1
                elif suf in (".yaml", ".yml"):
                    data = yaml.safe_load(p.read_text(encoding="utf-8"))
                    if not isinstance(data, dict):
                        errors.append(f"{p.relative_to(ROOT)}: YAML root is not a mapping")
                    checked += 1
                elif suf == ".ini":
                    cp = configparser.ConfigParser(interpolation=None)
                    cp.read_string(p.read_text(encoding="utf-8"))
                    if not cp.sections():
                        errors.append(f"{p.relative_to(ROOT)}: INI has no sections")
                    checked += 1
            except Exception as exc:
                errors.append(f"{p.relative_to(ROOT)}: parse error: {exc}")

    # 2. Asset mirror parity is reported separately by tests/check-mirror-parity.py.

    # 3. Specific config semantic assertions
    cfg = ASSETS_DIR / "configs"

    # Required files exist
    required_configs = [
        cfg / "seelen" / "settings.json",
        cfg / "launcher" / "Settings.json",
        cfg / "launcher" / "explorer-plugin-Settings.json",
        cfg / "autodarkmode" / "config.yaml",
        cfg / "powertoys" / "settings.json",
        cfg / "powertoys" / "fancyzones" / "custom-layouts.json",
        cfg / "powertoys" / "fancyzones" / "settings.json",
        cfg / "flameshot" / "flameshot.ini",
        cfg / "terminal" / "settings.json",
        cfg / "files" / "settings.json",
        cfg / "modernflyouts" / "config.json",
        ASSETS_DIR / "cursors" / "manifest.json",
    ]
    for rc in required_configs:
        if not rc.is_file():
            errors.append(f"Missing required config: {rc.relative_to(ROOT)}")

    # powertoys/settings.json
    pt = json.loads((cfg / "powertoys" / "settings.json").read_text(encoding="utf-8"))
    enabled = pt.get("enabled", {})
    for feat in ("FancyZones", "TextExtractor", "QuickAccent", "Awake", "Keyboard Manager"):
        if enabled.get(feat) is not True:
            errors.append(f"powertoys/settings.json: expected enabled.{feat}=true, got {enabled.get(feat)!r}")
    if enabled.get("PowerToys Run") is not False:
        errors.append(f"powertoys/settings.json: expected enabled['PowerToys Run']=false, got {enabled.get('PowerToys Run')!r}")

    # fancyzones/custom-layouts.json
    fz = json.loads((cfg / "powertoys" / "fancyzones" / "custom-layouts.json").read_text(encoding="utf-8"))
    layouts = fz.get("custom-layouts") or fz.get("custom-zone-sets")
    if not isinstance(layouts, list) or not layouts:
        errors.append("fancyzones/custom-layouts.json: expected non-empty 'custom-layouts' list")
    else:
        for i, lay in enumerate(layouts):
            for key in ("uuid", "name", "type", "info"):
                if key not in lay:
                    errors.append(f"fancyzones/custom-layouts.json: layout[{i}] missing '{key}'")

    # flameshot.ini
    fl = configparser.ConfigParser(interpolation=None)
    fl.read_string((cfg / "flameshot" / "flameshot.ini").read_text(encoding="utf-8"))
    if fl.get("General", "startupLaunch", fallback="").strip().lower() != "true":
        errors.append("flameshot.ini: expected [General] startupLaunch=true")

    # autodarkmode/config.yaml
    adm = yaml.safe_load((cfg / "autodarkmode" / "config.yaml").read_text(encoding="utf-8"))
    if adm.get("AutoThemeSwitchingEnabled") is not True:
        errors.append("autodarkmode/config.yaml: expected AutoThemeSwitchingEnabled=true")
    wp = adm.get("WallpaperSwitch", {}).get("Component", {}).get("GlobalWallpaper", {})
    if not wp.get("Light") or not wp.get("Dark"):
        errors.append("autodarkmode/config.yaml: expected Light and Dark wallpaper paths")

    # cursors/manifest.json
    cm = json.loads((ASSETS_DIR / "cursors" / "manifest.json").read_text(encoding="utf-8"))
    assets = cm.get("assets", [])
    if not isinstance(assets, list) or not assets:
        errors.append("cursors/manifest.json: expected non-empty assets list")
    else:
        for a in assets:
            sha = str(a.get("sha256", "")).lower()
            url = str(a.get("url", ""))
            if not SHA256_RE.match(sha):
                errors.append(f"cursors/manifest.json: invalid sha256 for {a.get('name')}: {sha!r}")
            if not url.startswith("https://github.com/ful1e5/apple_cursor/"):
                errors.append(f"cursors/manifest.json: unexpected download URL: {url!r}")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print(f"[validate-configs] PASS: parsed {checked} JSON/YAML/INI files + verified all semantic schemas")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
