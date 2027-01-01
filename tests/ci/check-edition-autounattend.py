#!/usr/bin/env python3
"""Statically assert autounattend.xml edition injection rules.

Verifies that --edition / -Edition adds /IMAGE/NAME=<expected> and
WillShowUI=OnError, and does NOT add an <InstallTo> element (so Setup skips
the edition picker while still showing the disk picker).
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


def local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def check_xml(xml_text: str, expected_edition: str) -> list[str]:
    errors: list[str] = []
    root = ET.fromstring(xml_text)

    # 1. Must NOT contain InstallTo anywhere
    install_to = [el for el in root.iter() if local(el.tag) == "InstallTo"]
    if install_to:
        errors.append(f"Found unexpected <InstallTo> element(s) ({len(install_to)}); disk picker must remain interactive")

    # 2. Must contain OSImage -> InstallFrom -> MetaData with Key=/IMAGE/NAME and Value=expected_edition
    found_image_name = False
    found_will_show_ui = False
    for el in root.iter():
        if local(el.tag) == "OSImage":
            for child in el:
                if local(child.tag) == "WillShowUI" and (child.text or "").strip() == "OnError":
                    found_will_show_ui = True
                if local(child.tag) == "InstallFrom":
                    for md in child:
                        if local(md.tag) == "MetaData":
                            key = ""
                            val = ""
                            for f in md:
                                if local(f.tag) == "Key":
                                    key = (f.text or "").strip()
                                elif local(f.tag) == "Value":
                                    val = (f.text or "").strip()
                            if key == "/IMAGE/NAME" and val == expected_edition:
                                found_image_name = True

    if not found_image_name:
        errors.append(f"Missing OSImage/InstallFrom/MetaData /IMAGE/NAME = '{expected_edition}'")
    if not found_will_show_ui:
        errors.append("Missing OSImage/WillShowUI = 'OnError'")

    return errors


def main() -> int:
    ap = argparse.ArgumentParser(description="Statically check autounattend.xml edition injection")
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--xml", type=Path, help="Path to autounattend.xml")
    g.add_argument("--iso", type=Path, help="Path to built ISO to extract autounattend.xml from via 7z")
    ap.add_argument("--edition", required=True, help="Expected /IMAGE/NAME value")
    ap.add_argument("--json-out", type=Path, default=None)
    args = ap.parse_args()

    if args.xml:
        xml_text = args.xml.read_text(encoding="utf-8-sig")
    else:
        with tempfile.TemporaryDirectory(prefix="chk-ed-") as td:
            subprocess.run(
                ["7z", "x", "-y", "-bso0", "-bsp0", f"-o{td}", str(args.iso), "autounattend.xml"],
                check=True,
            )
            xml_path = Path(td) / "autounattend.xml"
            if not xml_path.is_file():
                print("[check-edition-autounattend] FAIL: autounattend.xml not found in ISO", file=sys.stderr)
                return 1
            xml_text = xml_path.read_text(encoding="utf-8-sig")

    errors = check_xml(xml_text, args.edition)
    payload = {
        "suite": "edition-autounattend-static",
        "status": "pass" if not errors else "fail",
        "expected_edition": args.edition,
        "errors": errors,
    }
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if errors:
        print(f"[check-edition-autounattend] FAIL: {errors}", file=sys.stderr)
        return 1
    print(f"[check-edition-autounattend] PASS: /IMAGE/NAME='{args.edition}', WillShowUI=OnError, no InstallTo")
    return 0


if __name__ == "__main__":
    sys.exit(main())
