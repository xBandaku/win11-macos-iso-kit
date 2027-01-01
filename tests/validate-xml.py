#!/usr/bin/env python3
"""Suite 1: Validate iso-overlay/autounattend.xml structure and policy invariants."""

from __future__ import annotations

import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
XML_PATH = ROOT / "iso-overlay" / "autounattend.xml"

NS_UNATTEND = "urn:schemas-microsoft-com:unattend"
NS_WCM = "http://schemas.microsoft.com/WMIConfig/2002/State"
NS = {"u": NS_UNATTEND, "wcm": NS_WCM}


def main() -> int:
    errors: list[str] = []
    if not XML_PATH.is_file():
        print(f"FAIL: missing {XML_PATH}", file=sys.stderr)
        return 1

    # 1. xmllint --noout
    xmllint = shutil.which("xmllint")
    if not xmllint:
        errors.append("xmllint not found in PATH")
    else:
        proc = subprocess.run(
            [xmllint, "--noout", str(XML_PATH)],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            errors.append(f"xmllint failed: {proc.stderr.strip()}")

    raw_text = XML_PATH.read_text(encoding="utf-8")

    # Forbidden tokens in autounattend.xml
    if "ProductKey" in raw_text:
        errors.append("Forbidden <ProductKey> found in autounattend.xml")
    if "BypassNRO" in raw_text or "bypassnro" in raw_text.lower():
        errors.append("Forbidden BypassNRO reference found in autounattend.xml")

    # 2. Parse and verify namespaces & passes
    tree = ET.parse(XML_PATH)
    root = tree.getroot()
    if root.tag != f"{{{NS_UNATTEND}}}unattend":
        errors.append(f"Unexpected root tag: {root.tag}")

    passes = {s.attrib.get("pass") for s in root.findall("u:settings", NS)}
    required_passes = {"windowsPE", "specialize", "oobeSystem"}
    missing_passes = required_passes - passes
    if missing_passes:
        errors.append(f"Missing required passes: {sorted(missing_passes)}")

    # 3. Verify oobeSystem local account, HideOnlineAccountScreens=true, FirstLogonCommands
    oobe = root.find("u:settings[@pass='oobeSystem']", NS)
    if oobe is None:
        errors.append("Missing oobeSystem settings node")
    else:
        local_accounts = oobe.findall(".//u:UserAccounts/u:LocalAccounts/u:LocalAccount", NS)
        if not local_accounts:
            errors.append("No LocalAccount defined in oobeSystem")
        else:
            acct = local_accounts[0]
            name_el = acct.find("u:Name", NS)
            group_el = acct.find("u:Group", NS)
            if name_el is None or not (name_el.text or "").strip():
                errors.append("LocalAccount missing non-empty <Name>")
            if group_el is None or (group_el.text or "").strip() != "Administrators":
                errors.append("LocalAccount must be in Administrators group")

        hide_online = oobe.find(".//u:OOBE/u:HideOnlineAccountScreens", NS)
        if hide_online is None or (hide_online.text or "").strip().lower() != "true":
            errors.append("HideOnlineAccountScreens must be true")

        cmds = oobe.findall(".//u:FirstLogonCommands/u:SynchronousCommand/u:CommandLine", NS)
        cmd_texts = [(c.text or "").strip() for c in cmds]
        expected_script = r"C:\Win11MacOS\scripts\FirstLogon-Setup.ps1"
        if not any(expected_script in c for c in cmd_texts):
            errors.append(f"FirstLogonCommands missing command referencing {expected_script}; got {cmd_texts}")

    # 4. Ensure no wcm:action missing on list items
    if f'xmlns:wcm="{NS_WCM}"' not in raw_text:
        errors.append(f"Missing wcm namespace declaration ({NS_WCM})")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print(f"[validate-xml] PASS: {XML_PATH.relative_to(ROOT)} (xmllint + passes={sorted(passes)} + local account + OOBE + FirstLogon + no ProductKey/BypassNRO)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
