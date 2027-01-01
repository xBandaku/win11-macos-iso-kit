#!/usr/bin/env python3
"""Create a temporary CI-only boot medium without changing the builder's ISO."""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
HOOK_NAME = "WinMacOS-CI-Completion.ps1"
MARKER = b"WINMACOS_CI_ONLY_COMPLETION_HOOK_V1"
NS = "urn:schemas-microsoft-com:unattend"
COMMAND = (
    'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "'
    + "67..90|%{$p=[string][char]$_+':\\" + HOOK_NAME + "';if(Test-Path $p){& $p -Install}}"
    + '"'
)


def run(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def patch_answer(original: bytes) -> bytes:
    bom = b"\xef\xbb\xbf" if original.startswith(b"\xef\xbb\xbf") else b""
    text = original[len(bom):].decode("utf-8")
    if HOOK_NAME in text:
        raise ValueError("input ISO already contains the CI completion command")
    root = ET.fromstring(text)
    commands = root.findall(f".//{{{NS}}}FirstLogonCommands")
    if len(commands) != 1:
        raise ValueError("expected one FirstLogonCommands element in the kit answer file")
    if text.count("<FirstLogonCommands>") != 1:
        raise ValueError("unsupported FirstLogonCommands element")
    for command in commands[0]:
        order = command.find(f"{{{NS}}}Order")
        if order is None or int(order.text or "0") < 1:
            raise ValueError("unexpected first-logon command order")

    # Register the watcher first so it also observes a first-logon run that resumes after a reboot.
    ci_order = 1
    if max(int(c.find(f"{{{NS}}}Order").text) for c in commands[0]) >= 500:
        raise ValueError("no available first-logon command order")
    start = text.index("<FirstLogonCommands>") + len("<FirstLogonCommands>")
    end = text.index("</FirstLogonCommands>", start)
    section = text[start:end]
    orders = list(re.finditer(r"<Order>(\d+)</Order>", section))
    if len(orders) != len(commands[0]):
        raise ValueError("unsupported first-logon command order")
    section = re.sub(r"<Order>(\d+)</Order>", lambda m: f"<Order>{int(m.group(1)) + 1}</Order>", section)
    text = text[:start] + section + text[end:]
    added = (
        f'<SynchronousCommand wcm:action="add"><Order>{ci_order}</Order>'
        f"<CommandLine>{escape(COMMAND)}</CommandLine>"
        "<RequiresUserInput>false</RequiresUserInput></SynchronousCommand>"
    )
    changed = text.replace("<FirstLogonCommands>", "<FirstLogonCommands>" + added, 1)
    # Only indentation between XML elements is removed. Trailing spaces are valid XML.
    changed = re.sub(r">\s+<", "><", changed).rstrip()
    data = bom + changed.encode("utf-8")
    if len(data) > len(original):
        # Descriptions are informational; the commands themselves remain unchanged.
        changed = re.sub(r"<Description>[^<]*</Description>", "", changed)
        data = bom + changed.encode("utf-8")
    if len(data) > len(original):
        raise ValueError("CI completion command does not fit in the existing answer-file space")
    ET.fromstring(data[len(bom):])
    return data + b" " * (len(original) - len(data))


def find_offsets(image: Path, content: bytes) -> list[int]:
    if not content:
        raise ValueError("empty answer file")
    offsets: list[int] = []
    overlap = len(content) - 1
    tail = b""
    base = 0
    with image.open("rb") as f:
        while True:
            chunk = f.read(8 * 1024 * 1024)
            if not chunk:
                break
            block = tail + chunk
            pos = 0
            while True:
                pos = block.find(content, pos)
                if pos < 0:
                    break
                absolute = base + pos
                if not offsets or offsets[-1] != absolute:
                    offsets.append(absolute)
                pos += 1
            if overlap:
                keep = min(overlap, len(block))
                tail = block[-keep:]
            else:
                tail = b""
            base += len(block) - len(tail)
    return offsets


def prepare(iso: Path, work: Path) -> tuple[Path, Path]:
    iso = iso.resolve(strict=True)
    work = work.resolve(strict=True)
    stage = work / "ci-completion"
    stage.mkdir()
    host = stage / "host"
    host.mkdir()
    original_path = host / "autounattend.xml"
    if shutil.which("xorriso"):
        run(["xorriso", "-osirrox", "on", "-indev", str(iso), "-extract", "/autounattend.xml", str(original_path)])
    elif shutil.which("7z"):
        run(["7z", "e", "-y", f"-o{host}", str(iso), "autounattend.xml"])
    else:
        raise RuntimeError("xorriso or 7z is required to read the test ISO")
    original = original_path.read_bytes()
    patched = patch_answer(original)
    offsets = find_offsets(iso, original)
    if not offsets:
        raise RuntimeError("could not locate the answer file in the ISO; refusing to boot an unmodified test image")

    overlay = work / "ci-install-overlay.qcow2"
    run(["qemu-img", "create", "-q", "-f", "qcow2", "-F", "raw", "-b", str(iso), str(overlay)])
    patch_path = host / "patched-autounattend.xml"
    patch_path.write_bytes(patched)
    commands: list[str] = ["qemu-io", "-f", "qcow2"]
    # qemu-io monitors split arguments on whitespace; use a relative file in the working directory.
    for offset in offsets:
        commands += ["-c", f"write -s patched-autounattend.xml {offset} {len(patched)}"]
    commands.append(str(overlay))
    subprocess.run(commands, cwd=host, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    media = stage / "media"
    media.mkdir()
    hook = (HERE / HOOK_NAME).read_bytes().replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
    if MARKER not in hook:
        raise RuntimeError("CI completion hook marker is missing")
    (media / HOOK_NAME).write_bytes(hook)
    second = work / "ci-completion.iso"
    run(["xorriso", "-as", "mkisofs", "-quiet", "-J", "-r", "-V", "WINMACOS_CI", "-o", str(second), str(media)])
    if os.path.samefile(overlay, iso):
        raise RuntimeError("CI overlay must be separate from the input ISO")
    return overlay, second


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--iso", type=Path, required=True)
    ap.add_argument("--work", type=Path, required=True)
    args = ap.parse_args()
    try:
        prepare(args.iso, args.work)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or b"").decode(errors="replace")
        raise SystemExit(f"ERROR: CI completion media: {exc}\n{detail}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
