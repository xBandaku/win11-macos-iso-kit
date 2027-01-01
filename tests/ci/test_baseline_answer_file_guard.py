#!/usr/bin/env python3
"""Guard tests: the test-only baseline answer file must stay out of the kit."""

from __future__ import annotations

import subprocess
import sys
import zipfile
from pathlib import Path

import pytest

CI = Path(__file__).resolve().parent
GUARD = CI / "check-baseline-answer-file.py"
SIGNATURE = "QA-TEST-ONLY-BASELINE-AUTOUNATTEND"


def _repo(tmp_path: Path) -> Path:
    root = tmp_path / "repo"
    (root / "scripts").mkdir(parents=True)
    (root / "iso-overlay").mkdir()
    (root / "tests/ci/fixtures").mkdir(parents=True)
    (root / "artifacts").mkdir()
    (root / "scripts/build.sh").write_text("#!/bin/bash\necho ok\n", encoding="utf-8")
    (root / "iso-overlay/autounattend.xml").write_text("<unattend/>\n", encoding="utf-8")
    (root / "tests/ci/fixtures/baseline-autounattend.xml").write_text(
        f"<!-- {SIGNATURE} -->\n<unattend/>\n", encoding="utf-8"
    )
    with zipfile.ZipFile(root / "artifacts/win11-macos-iso-kit.zip", "w") as zf:
        zf.writestr("iso-overlay/autounattend.xml", "<unattend/>\n")
    return root


def _run(root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(GUARD), "--repo-root", str(root)],
        capture_output=True,
        text=True,
        check=False,
    )


def test_clean_tree_passes(tmp_path: Path) -> None:
    proc = _run(_repo(tmp_path))
    assert proc.returncode == 0, proc.stdout + proc.stderr


def test_filename_in_scripts_fails(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    (root / "scripts/baseline-autounattend.xml").write_text("<unattend/>\n", encoding="utf-8")
    proc = _run(root)
    assert proc.returncode == 1
    assert "forbidden filename" in proc.stdout


def test_signature_in_iso_overlay_fails(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    (root / "iso-overlay/autounattend.xml").write_text(f"<!-- {SIGNATURE} -->\n", encoding="utf-8")
    proc = _run(root)
    assert proc.returncode == 1
    assert "content signature" in proc.stdout


def test_signature_in_kit_zip_fails(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    with zipfile.ZipFile(root / "artifacts/win11-macos-iso-kit.zip", "w") as zf:
        zf.writestr("copied.xml", f"<!-- {SIGNATURE} -->\n")
    proc = _run(root)
    assert proc.returncode == 1
    assert "content signature" in proc.stdout


def test_filename_in_kit_zip_fails(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    with zipfile.ZipFile(root / "artifacts/win11-macos-iso-kit.zip", "w") as zf:
        zf.writestr("tests/ci/other/baseline-autounattend.xml", "<unattend/>\n")
    proc = _run(root)
    assert proc.returncode == 1
    assert "forbidden filename" in proc.stdout


ALLOWED = (
    "tests/ci/fixtures/baseline-autounattend.xml",
    "tests/ci/check-baseline-answer-file.py",
    "tests/ci/test_baseline_answer_file_guard.py",
    "tests/ci/make-baseline-answer-iso.sh",
)


def _write_zip(root: Path, members: dict[str, str], backslashes: bool = False) -> Path:
    target = root / "artifacts" / "explicit.zip"
    with zipfile.ZipFile(target, "w") as zf:
        for name, content in members.items():
            if backslashes:
                name = name.replace("/", chr(92))
            zf.writestr(name, content)
    return target


def _run_zip(root: Path, target: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(GUARD), "--repo-root", str(root), "--zip", str(target)],
        capture_output=True,
        text=True,
        check=False,
    )


@pytest.mark.parametrize("prefix", ["", "win11-macos-iso-kit/"])
@pytest.mark.parametrize("backslashes", [False, True])
def test_allowlisted_paths_in_zip_pass(tmp_path: Path, prefix: str, backslashes: bool) -> None:
    root = _repo(tmp_path)
    members = {prefix + path: f"<!-- {SIGNATURE} -->" for path in ALLOWED}
    proc = _run_zip(root, _write_zip(root, members, backslashes))
    assert proc.returncode == 0, proc.stdout + proc.stderr


LEAKS = [
    ("baseline-autounattend.xml", "<unattend/>"),
    ("autounattend.xml", f"<!-- {SIGNATURE} -->"),
    ("check-baseline-answer-file.py", SIGNATURE),
]


@pytest.mark.parametrize("location", ["", "iso-overlay/", "iso-overlay/tests/ci/fixtures/", "scripts/", "tests/ci/"])
@pytest.mark.parametrize("basename,content", LEAKS)
@pytest.mark.parametrize("prefix", ["", "win11-macos-iso-kit/"])
def test_copies_outside_allowlist_in_zip_fail(
    tmp_path: Path, location: str, basename: str, content: str, prefix: str
) -> None:
    root = _repo(tmp_path)
    members = {prefix + path: f"<!-- {SIGNATURE} -->" for path in ALLOWED}
    rel = location + basename
    if location == 'tests/ci/':
        rel = location + ('other/' + basename if basename == 'baseline-autounattend.xml' else 'other.py')
    members[prefix + rel] = content
    members[prefix + 'README.md'] = 'kit'
    proc = _run_zip(root, _write_zip(root, members))
    assert proc.returncode == 1, proc.stdout + proc.stderr
    assert rel in proc.stdout


def test_marker_in_other_tests_path_fails(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    proc = _run_zip(root, _write_zip(root, {'tests/ci/other.py': SIGNATURE, 'README.md': 'kit'}))
    assert proc.returncode == 1
    assert 'tests/ci/other.py' in proc.stdout


def test_unwrapped_kit_directory_is_not_stripped_as_prefix(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    proc = _run_zip(root, _write_zip(root, {'iso-overlay/tests/ci/fixtures/baseline-autounattend.xml': SIGNATURE}))
    assert proc.returncode == 1
    assert 'iso-overlay/tests/ci/fixtures/baseline-autounattend.xml' in proc.stdout


def test_only_a_single_prefix_is_stripped(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    proc = _run_zip(root, _write_zip(root, {'kit/inner/tests/ci/check-baseline-answer-file.py': SIGNATURE}))
    assert proc.returncode == 1


@pytest.mark.parametrize("location", ["iso-overlay", "iso-overlay/tests/ci/fixtures", "scripts", "scripts/tests/ci"])
@pytest.mark.parametrize("basename,content", LEAKS)
def test_copies_in_tree_fail(tmp_path: Path, location: str, basename: str, content: str) -> None:
    root = _repo(tmp_path)
    target = root / location / basename
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding='utf-8')
    for path in ALLOWED:
        allowed = root / path
        allowed.parent.mkdir(parents=True, exist_ok=True)
        allowed.write_text(SIGNATURE, encoding='utf-8')
    proc = _run(root)
    assert proc.returncode == 1, proc.stdout + proc.stderr
    assert str(target) in proc.stdout


def test_allowlisted_tree_files_pass(tmp_path: Path) -> None:
    root = _repo(tmp_path)
    for path in ALLOWED:
        allowed = root / path
        allowed.parent.mkdir(parents=True, exist_ok=True)
        allowed.write_text(SIGNATURE, encoding='utf-8')
    proc = _run(root)
    assert proc.returncode == 0, proc.stdout + proc.stderr
