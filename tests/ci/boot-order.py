#!/usr/bin/env python3
"""Boot-order arguments and reboot-into-media checks for the VM install harness.

QEMU q35 attaches if=ide drives to the ICH9 AHCI controller:
  index 0 -> ide.0 (disk)
  index 2 -> ide.2 (install CD)
  index 3 -> ide.3 (optional answer-file CD)

bootindex is a device property, so the drives are opened with if=none and
attached with ide-hd / ide-cd. Lower bootindex wins. The empty disk is not
bootable at power-on, so firmware falls through to the install CD. After the
first Setup pass the disk is bootable, and bootindex 0 makes OVMF try it
before the CD. The answer-file CD gets bootindex 2, after both, and is never
ejected.
"""

from __future__ import annotations

import argparse
import re
import sys


def qemu_storage_args(
    disk: str,
    install_iso: str,
    answer_iso: str | None = None,
    install_format: str = "raw",
) -> list[str]:
    """Return QEMU arguments that boot the disk before the install CD."""
    if install_format not in ("raw", "qcow2"):
        raise ValueError("unsupported installation media format: " + install_format)
    args = [
        "-drive", f"file={disk},format=qcow2,if=none,id=disk0,file.locking=off",
        "-device", "ide-hd,drive=disk0,bus=ide.0,bootindex=0",
        "-drive", f"file={install_iso},format={install_format},if=none,id=installcd,readonly=on",
        "-device", "ide-cd,drive=installcd,bus=ide.2,bootindex=1",
    ]
    if answer_iso:
        args += [
            "-drive", f"file={answer_iso},format=raw,if=none,id=answercd,readonly=on",
            "-device", "ide-cd,drive=answercd,bus=ide.3,bootindex=2",
        ]
    return args


def _norm(text: str) -> str:
    return re.sub(r"\s+", " ", text.lower())


def upgrade_media_dialog(text: str) -> bool:
    """True for Setup's 'started an upgrade and booted from installation media' dialog."""
    c = _norm(text)
    if "started an upgrade" in c and "installation media" in c:
        return True
    if "booted from installation media" in c:
        return True
    # OCR sometimes drops a word; require the distinctive pair.
    if "upgrade" in c and "installation media" in c and ("yes" in c or "remove the media" in c):
        return True
    return False


def firmware_cd_boot(text: str) -> bool:
    c = _norm(text)
    if "windows boot manager" in c:
        return False
    return ("bdsdxe" in c or "loading boot" in c) and ("dvd-rom" in c or "dud-rom" in c or "cd-rom" in c or "cdrom" in c)


def setup_start_page(text: str) -> bool:
    c = _norm(text)
    return (
        "language to install" in c
        or "install now" in c
        or "select location" in c
        or "license terms" in c
    )


def installing_phase(text: str) -> bool:
    c = _norm(text)
    return "installing windows" in c or ("% complete" in c and "restart" in c)


def second_setup_pass(text: str, *, first_pass_done: bool) -> bool:
    """A Setup UI page or a CD firmware boot after the first pass has ended."""
    if not first_pass_done:
        return False
    if upgrade_media_dialog(text):
        return True
    if firmware_cd_boot(text):
        return True
    c = _norm(text)
    if "select location" in c or "language to install" in c or "install now" in c:
        return True
    return False


def reboot_into_media(text: str, *, first_pass_done: bool) -> bool:
    if upgrade_media_dialog(text):
        return True
    return second_setup_pass(text, first_pass_done=first_pass_done)


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("args")
    p.add_argument("--disk", required=True)
    p.add_argument("--install-iso", required=True)
    p.add_argument("--answer-iso", default="")
    p.add_argument("--install-format", choices=["raw", "qcow2"], default="raw")
    args = ap.parse_args()
    if args.cmd == "args":
        out = qemu_storage_args(args.disk, args.install_iso, args.answer_iso or None, args.install_format)
        sys.stdout.write("\0".join(out) + "\0")
    return 0


if __name__ == "__main__":
    sys.exit(main())
