#!/usr/bin/env python3
"""Third-party license inventory test.

Enumerates bundled/pinned third-party apps, assets, configs, cursors, and Python
runtime dependencies across the kit, and cross-checks them against LICENSE-THIRD-PARTY.md
and NOTICE (noting if NOTICE does not exist). Fails on anything bundled/pinned but unlisted.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

WINGET_PATTERNS: dict[str, list[str]] = {
    "Microsoft.WindowsTerminal": ["windows terminal"],
    "Git.Git": ["git for windows"],
    "Python.Python.3.12": ["python 3.12"],
    "OpenJS.NodeJS.LTS": ["node.js lts"],
    "Seelen.SeelenUI": ["seelen ui"],
    "Flow-Launcher.Flow-Launcher": ["flow launcher"],
    "Microsoft.PowerToys": ["powertoys"],
    "ArminOsaj.AutoDarkMode": ["auto dark mode", "arminosaj.autodarkmode"],
    "Flameshot.Flameshot": ["flameshot"],
    "voidtools.Everything": ["everything"],
    "Klocman.BulkCrapUninstaller": ["bulk crap uninstaller", "klocman.bulkcrapuninstaller"],
    "JanDeDobbeleer.OhMyPosh": ["oh my posh"],
    "M2Team.NanaZip": ["nanazip", "m2team.nanazip"],
    "QL-Win.QuickLook": ["quicklook"],
    "ModernFlyouts.ModernFlyouts": ["modernflyouts"],
    "FilesCommunity.Files": ["files-community/files", "| files |"],
    "LocalSend.LocalSend": ["localsend"],
    "Ditto.Ditto": ["ditto"],
    "MicaForEveryone.MicaForEveryone": ["mica for everyone"],
    "DuongDieuPhap.ImageGlass": ["imageglass"],
}

CONFIG_DIR_PATTERNS: dict[str, list[str]] = {
    "autodarkmode": ["auto dark mode"],
    "ditto": ["ditto"],
    "files": ["files-community/files"],
    "flameshot": ["flameshot"],
    "imageglass": ["imageglass"],
    "launcher": ["flow launcher"],
    "micaforeveryone": ["mica for everyone"],
    "modernflyouts": ["modernflyouts"],
    "powertoys": ["powertoys"],
    "seelen": ["seelen ui"],
    "terminal": ["windows terminal", "oh my posh"],
}

DOWNLOAD_PIN_PATTERNS: dict[str, list[str]] = {
    "alt-app-switcher": ["altappswitcher"],
    "files-community-fallback": ["files-community/files"],
    "apple-cursor-dark": ["apple_cursor", "macos-windows.zip"],
    "apple-cursor-light": ["apple_cursor", "macos-white-windows.zip"],
}


def extract_winget_pins(common_psm1: Path) -> list[str]:
    text = common_psm1.read_text(encoding="utf-8", errors="replace")
    m = re.search(r"\$script:PinnedWingetPackages\s*=\s*\[PSCustomObject\]@\{(.*?)\n\}", text, re.S)
    if not m:
        return []
    return re.findall(r"'([A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+)'", m.group(1))


def extract_requirements(req_path: Path) -> list[str]:
    pkgs: list[str] = []
    if not req_path.is_file():
        return pkgs
    for raw in req_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        m = re.match(r"^([A-Za-z0-9_.-]+)", line)
        if m:
            pkgs.append(m.group(1))
    return pkgs


def check_listed(doc_lower: str, item: str, patterns: list[str] | None = None) -> bool:
    candidates = patterns if patterns else [item.lower()]
    for pat in candidates:
        if re.search(r"(?<![a-z0-9_-])" + re.escape(pat.lower()) + r"(?![a-z0-9_-])", doc_lower):
            return True
        if pat.lower() in doc_lower and ("/" in pat or "|" in pat or " " in pat):
            return True
    return False


def load_download_pins(path: Path) -> list[dict]:
    """Read 'downloads' and/or legacy 'pins'; dedupe repeated entries by id."""
    data = json.loads(path.read_text(encoding="utf-8-sig"))
    if not isinstance(data, dict):
        raise ValueError("expected a JSON object with a 'downloads' or 'pins' list")
    keys = [k for k in ("downloads", "pins") if k in data]
    if not keys:
        raise ValueError("neither 'downloads' nor 'pins' key exists")

    entries: list[dict] = []
    seen: set[str] = set()
    for key in keys:
        items = data[key]
        if not isinstance(items, list):
            raise ValueError(f"'{key}' must be a list, got {type(items).__name__}")
        for idx, entry in enumerate(items):
            if not isinstance(entry, dict):
                raise ValueError(f"'{key}[{idx}]' must be an object")
            pid = entry.get("id")
            if pid is not None and not isinstance(pid, str):
                raise ValueError(f"'{key}[{idx}].id' must be a string")
            dedupe_key = ("id:" + pid) if pid else ("json:" + json.dumps(entry, sort_keys=True))
            if dedupe_key not in seen:
                seen.add(dedupe_key)
                entries.append(entry)
    if not entries:
        raise ValueError("the combined 'downloads'/'pins' list is empty")
    return entries


def main() -> int:
    ap = argparse.ArgumentParser(description="Verify all bundled/pinned third-party items are listed in LICENSE-THIRD-PARTY.md")
    ap.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args()

    root = args.repo_root.resolve()
    lic_path = root / "LICENSE-THIRD-PARTY.md"
    notice_path = root / "NOTICE"
    notice_exists = notice_path.is_file()

    if not lic_path.is_file():
        print(f"[license-inventory] FAIL: {lic_path} not found", file=sys.stderr)
        return 1

    doc_text = lic_path.read_text(encoding="utf-8", errors="replace")
    if notice_exists:
        doc_text += "\n" + notice_path.read_text(encoding="utf-8", errors="replace")
    doc_lower = doc_text.lower()

    checked: list[dict] = []
    missing: list[dict] = []

    def record(category: str, name: str, source: str, ok: bool) -> None:
        entry = {"category": category, "name": name, "source": source, "listed": ok}
        checked.append(entry)
        if not ok:
            missing.append(entry)

    common_psm1 = root / "iso-overlay/sources/$OEM$/$1/Win11MacOS/scripts/lib/Common.psm1"
    for pkg in extract_winget_pins(common_psm1):
        ok = check_listed(doc_lower, pkg, WINGET_PATTERNS.get(pkg, [pkg]))
        record("winget-pin", pkg, "Common.psm1", ok)

    pins_json = root / "iso-overlay/sources/$OEM$/$1/Win11MacOS/scripts/download-pins.json"
    try:
        download_entries = load_download_pins(pins_json)
    except (OSError, ValueError) as exc:
        msg = f"Cannot load download pins from {pins_json}: {exc}"
        print(f"[license-inventory] FAIL: {msg}", file=sys.stderr)
        if args.json_out:
            args.json_out.parent.mkdir(parents=True, exist_ok=True)
            args.json_out.write_text(json.dumps({
                "suite": "license-inventory",
                "status": "fail",
                "error": msg,
                "notice_exists": notice_exists,
            }, indent=2) + "\n", encoding="utf-8")
        return 1
    for entry in download_entries:
        pid = entry.get("id", "")
        ok = check_listed(doc_lower, pid, DOWNLOAD_PIN_PATTERNS.get(pid, [pid, entry.get("name", pid)]))
        record("download-pin", pid, "download-pins.json", ok)

    cursor_manifest = root / "assets/cursors/manifest.json"
    if cursor_manifest.is_file():
        cm = json.loads(cursor_manifest.read_text(encoding="utf-8"))
        cname = cm.get("name") or cm.get("project") or "apple_cursor"
        ok = check_listed(doc_lower, "apple_cursor", ["apple_cursor", str(cname).lower()])
        record("cursor-asset", "apple_cursor", "assets/cursors/manifest.json", ok)

    cfg_root = root / "assets/configs"
    if cfg_root.is_dir():
        for d in sorted(p for p in cfg_root.iterdir() if p.is_dir()):
            ok = check_listed(doc_lower, d.name, CONFIG_DIR_PATTERNS.get(d.name, [d.name]))
            record("bundled-config", d.name, f"assets/configs/{d.name}", ok)

    for subdir, expected in [
        ("assets/wallpapers", None),
        ("assets/sounds", None),
        ("assets/icons", ["assets/icons/"]),
    ]:
        sdir = root / subdir
        if sdir.is_dir():
            for f in sorted(p for p in sdir.iterdir() if p.is_file()):
                pats = expected if expected else [f.name]
                ok = check_listed(doc_lower, f.name, pats)
                record("kit-asset", f.name, f"{subdir}/{f.name}", ok)

    req_path = root / "iso-overlay/sources/$OEM$/$1/Win11MacOS/agent-control/requirements.txt"
    for pkg in extract_requirements(req_path):
        ok = check_listed(doc_lower, pkg, [pkg])
        record("python-runtime", pkg, "agent-control/requirements.txt", ok)

    result = {
        "suite": "license-inventory",
        "status": "pass" if not missing else "fail",
        "license_file": str(lic_path),
        "notice_exists": notice_exists,
        "notice_note": "NOTICE file present" if notice_exists else "NOTICE file does not exist at repo root",
        "counts": {
            "total": len(checked),
            "listed": len(checked) - len(missing),
            "unlisted": len(missing),
        },
        "unlisted": missing,
        "checked": checked,
    }

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")

    print(f"[license-inventory] Checked {len(checked)} items ({len(checked)-len(missing)} listed, {len(missing)} unlisted); NOTICE exists: {notice_exists}")
    if missing:
        print("[license-inventory] FAIL: Unlisted third-party/bundled items found:", file=sys.stderr)
        for m in missing:
            print(f"  - [{m['category']}] {m['name']} (from {m['source']})", file=sys.stderr)
        return 1
    print("[license-inventory] PASS: All bundled/pinned items accounted for in LICENSE-THIRD-PARTY.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
