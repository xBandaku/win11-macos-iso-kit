#!/usr/bin/env python3
"""Unit tests for boot-order arguments and reboot-into-media detection."""

from __future__ import annotations

import json
import subprocess
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path

CI = Path(__file__).resolve().parent
boot = SourceFileLoader("boot_order", str(CI / "boot-order.py")).load_module()
detect = SourceFileLoader("detect_setup_screen", str(CI / "detect-setup-screen.py")).load_module()
verdict = SourceFileLoader("vm_verdict", str(CI / "vm-verdict.py")).load_module()

DIALOG = (
    "Windows Setup It looks like you started an upgrade and booted from installation media. "
    "If you want to continue with the upgrade, remove the media from your PC and click Yes. "
    "If you want to perform a clean installation instead, click No."
)


def test_boot_order_disk_before_install_cd() -> None:
    args = boot.qemu_storage_args("/tmp/disk.qcow2", "/tmp/install.iso")
    joined = " ".join(args)
    assert "bootindex=0" in joined
    assert "ide-hd,drive=disk0,bus=ide.0,bootindex=0" in args
    assert "ide-cd,drive=installcd,bus=ide.2,bootindex=1" in args
    assert "order=dc" not in joined
    assert "answercd" not in joined


def test_boot_order_answer_cd_is_last_and_present() -> None:
    args = boot.qemu_storage_args("/tmp/disk.qcow2", "/tmp/install.iso", "/tmp/answer.iso")
    assert "ide-cd,drive=answercd,bus=ide.3,bootindex=2" in args
    disk = args.index("ide-hd,drive=disk0,bus=ide.0,bootindex=0")
    cd = args.index("ide-cd,drive=installcd,bus=ide.2,bootindex=1")
    ans = args.index("ide-cd,drive=answercd,bus=ide.3,bootindex=2")
    assert disk < cd < ans


def test_boot_order_cli_nul_separated() -> None:
    proc = subprocess.run(
        [sys.executable, str(CI / "boot-order.py"), "args", "--disk", "/d", "--install-iso", "/i", "--answer-iso", "/a"],
        capture_output=True,
        check=True,
    )
    parts = [p.decode() for p in proc.stdout.split(b"\0") if p]
    assert "ide-hd,drive=disk0,bus=ide.0,bootindex=0" in parts
    assert "ide-cd,drive=installcd,bus=ide.2,bootindex=1" in parts
    assert "ide-cd,drive=answercd,bus=ide.3,bootindex=2" in parts


def test_dialog_text_is_reboot_into_media() -> None:
    assert boot.upgrade_media_dialog(DIALOG)
    assert detect.classify(DIALOG)["screen"] == "reboot-into-media"


def test_dialog_ocr_noise_still_matches() -> None:
    noisy = "It looks like you started an upgrade and booted from installation media. Yes No"
    assert detect.classify(noisy)["screen"] == "reboot-into-media"


def test_normal_install_screen_is_not_media_dialog() -> None:
    text = "Installing Windows 11 Your PC will restart several times. 39% complete"
    assert not boot.upgrade_media_dialog(text)
    assert detect.classify(text)["screen"] == "other"


def test_second_setup_pass_after_first_reboot() -> None:
    disk = "Select location to install Windows 11 Disk 0 Unallocated Space"
    lang = "Language to install English (United States)"
    assert boot.second_setup_pass(disk, first_pass_done=True)
    assert boot.second_setup_pass(lang, first_pass_done=True)
    assert not boot.second_setup_pass(disk, first_pass_done=False)
    assert not boot.second_setup_pass(lang, first_pass_done=False)


def test_firmware_cd_boot_after_first_pass() -> None:
    cd = 'BdsDxe: loading Boot0002 "UEFI QEMU DVD-ROM QM00005" from PciRoot(0x0)/Pci(0x1F,0x2)/Sata(0x2,0xFFFF,0x0)'
    disk = 'BdsDxe: loading Boot0008 "Windows Boot Manager" from HD(1,GPT,...)'
    assert boot.firmware_cd_boot(cd)
    assert not boot.firmware_cd_boot(disk)
    assert boot.reboot_into_media(cd, first_pass_done=True)
    assert not boot.reboot_into_media(cd, first_pass_done=False)


def test_verdict_reboot_into_media_reason() -> None:
    status, reasons = verdict.judge(
        timed_out=False,
        qemu_exit=0,
        setupcomplete=False,
        first_logon=False,
        reboot_into_media=True,
    )
    assert status == "fail"
    assert any(r.startswith("reboot-into-media") for r in reasons)


def test_verdict_cli_reboot_into_media() -> None:
    proc = subprocess.run(
        [sys.executable, str(CI / "vm-verdict.py"), "--reboot-into-media", "1"],
        capture_output=True,
        text=True,
    )
    payload = json.loads(proc.stdout)
    assert proc.returncode == 1
    assert payload["status"] == "fail"
    assert payload["reasons"][0].startswith("reboot-into-media")


def test_run_vm_install_uses_dedicated_qmp_event_socket() -> None:
    """QMP event listener must not share the command socket, or QEMU blocks screendump/send-key/eject."""
    script = (CI / "run-vm-install.sh").read_text(encoding="utf-8")
    assert 'QMP_EVENTS_SOCK="${WORK}/qmp-events.sock"' in script
    assert '-qmp "unix:${QMP_SOCK},server,nowait"' in script
    assert '-qmp "unix:${QMP_EVENTS_SOCK},server,nowait"' in script
    assert 'python3 - "${QMP_EVENTS_SOCK}" "${QMP_EVENTS}"' in script

def test_boot_order_cli_ci_overlay_uses_qcow2() -> None:
    for extra, expected in (([], "raw"), (["--install-format", "raw"], "raw"), (["--install-format", "qcow2"], "qcow2")):
        proc = subprocess.run(
            [sys.executable, str(CI / "boot-order.py"), "args", "--disk", "/d", "--install-iso", "/i", "--answer-iso", "/a"] + extra,
            capture_output=True,
            check=True,
        )
        parts = [p.decode() for p in proc.stdout.split(b"\0") if p]
        assert f"file=/i,format={expected},if=none,id=installcd,readonly=on" in parts
        assert "file=/a,format=raw,if=none,id=answercd,readonly=on" in parts
