#!/usr/bin/env python3
"""Static parity check: both v1.2 builders expose the same new flags and defaults.

Compares the PowerShell param() block of scripts/Build-Win11MacOSIso.ps1 with the
option parsing and usage text of scripts/build-iso.sh.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SH = ROOT / "scripts" / "build-iso.sh"
PS = ROOT / "scripts" / "Build-Win11MacOSIso.ps1"


def main() -> int:
    errors: list[str] = []
    sh = SH.read_text(encoding="utf-8")
    ps = PS.read_text(encoding="utf-8-sig")

    m = re.search(r"param\((.*?)\n\)", ps, re.S)
    if not m:
        print("FAIL: could not find param() block in ps1", file=sys.stderr)
        return 1
    params = m.group(1)

    # (bash option, PowerShell parameter, kind)
    pairs = [
        ("--drivers", "DriversPath", "string"),
        ("--edition", "Edition", "string"),
        ("--trim-editions", "TrimEditions", "switch"),
    ]
    for bash_opt, ps_name, kind in pairs:
        if not re.search(r"^\s*" + re.escape(bash_opt) + r"\)", sh, re.M):
            errors.append(f"build-iso.sh does not parse {bash_opt}")
        if bash_opt not in sh.split("usage() {", 1)[-1].split("<<'EOF'", 1)[-1].split("EOF", 1)[0]:
            errors.append(f"build-iso.sh usage text does not document {bash_opt}")
        if not re.search(r"\$" + ps_name + r"\b", params):
            errors.append(f"ps1 param block lacks -{ps_name}")
        else:
            decl = re.search(r"((?:\[[^\]]*\]\s*)*)\$" + ps_name + r"\b([^\n]*)", params)
            text = (decl.group(1) or "") + (decl.group(2) or "") if decl else ""
            if kind == "switch" and "[switch]" not in text:
                errors.append(f"-{ps_name} should be a [switch]")
            if kind == "string" and "[string]" not in text:
                errors.append(f"-{ps_name} should be a [string]")
            if "=" in (decl.group(2) if decl else ""):
                errors.append(f"-{ps_name} has a default value; v1.2 features must default to off")

    # Defaults off in bash
    for var, default in (("DRIVERS_DIR", '""'), ("EDITION", '""'), ("TRIM_EDITIONS", "0")):
        if not re.search(r"^" + var + "=" + re.escape(default) + r"\s*$", sh, re.M):
            errors.append(f"build-iso.sh {var} is not defaulted to {default} (off)")

    # No automatic use of <kit>/drivers
    if re.search(r"KIT_ROOT\}/drivers", sh) or re.search(r"KitRoot 'drivers'", ps):
        errors.append("a builder picks up <kit>/drivers automatically; drivers must be opt-in")

    # Same validation rules and messages in both builders
    shared = [
        ("trim needs edition", r"--trim-editions needs --edition", r"-TrimEditions needs -Edition"),
        ("no .inf", r"contains no \.inf file", r"contains no \.inf file"),
        ("escaping symlink", r"symlink that escapes the folder", r"symlink that escapes the folder"),
        ("path traversal", r"path traversal component", r"path traversal component"),
        ("folder not found", r"folder not found", r"folder not found"),
        ("available images", r"Available images:", r"Available images:"),
        ("test hook", r"WIN11MACOS_TEST_CORRUPT_TRIM", r"WIN11MACOS_TEST_CORRUPT_TRIM"),
        ("interactive disk", r"WillShowUI", r"WillShowUI"),
        ("image name key", r"/IMAGE/NAME", r"/IMAGE/NAME"),
    ]
    for label, sh_pat, ps_pat in shared:
        if not re.search(sh_pat, sh):
            errors.append(f"build-iso.sh missing {label} ({sh_pat})")
        if not re.search(ps_pat, ps):
            errors.append(f"ps1 missing {label} ({ps_pat})")

    # Neither builder may service images for drivers or add a product key element.
    for name, text in (("build-iso.sh", sh), ("ps1", ps)):
        if re.search(r"(?i)/Add-Driver|Add-WindowsDriver", text):
            errors.append(f"{name} uses offline driver injection")
        if re.search(r"<ProductKey>|\bProductKey\b\s*=", text):
            errors.append(f"{name} contains a ProductKey element or assignment")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1
    print("[parity-v12] PASS: --drivers/-DriversPath, --edition/-Edition, --trim-editions/-TrimEditions present, default off, shared validation")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
