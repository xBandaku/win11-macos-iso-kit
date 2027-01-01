"""Semantic checks for the newly added desktop configuration files."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "assets" / "configs"
PAYLOAD = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"
MIRROR = PAYLOAD / "assets" / "configs"

PASSWORD_MANAGERS = [
    "KeePass.exe", "KeePassXC.exe", "1Password.exe", "Bitwarden.exe",
    "Dashlane.exe", "LastPass.exe", "Proton Pass.exe", "ProtonPass.exe", "NordPass.exe",
    "Enpass.exe", "KeeperPasswordManager.exe",
]


def load(path: Path):
    assert path.is_file(), f"Missing required config: {path.relative_to(ROOT)}"
    return json.loads(path.read_text(encoding="utf-8-sig"))


def config_path(base: Path, name: str) -> Path:
    src = SOURCE / name
    if base == SOURCE:
        return src
    mirror = MIRROR / name
    if not mirror.is_file() or not src.is_file() or mirror.read_bytes() != src.read_bytes():
        pytest.skip(f"Stale or missing overlay copy of {name}; reported by asset-mirror-parity")
    return mirror


@pytest.fixture(params=["source", "overlay"])
def configs(request) -> Path:
    return SOURCE if request.param == "source" else MIRROR


def decode_registry(path: Path) -> str:
    data = path.read_bytes()
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16")
    return data.decode("utf-8-sig")


def parse_registry(text: str):
    lines = text.splitlines()
    assert lines and lines[0] == "Windows Registry Editor Version 5.00", "Invalid .reg header"
    sections = {}
    current = None
    for lineno, raw in enumerate(lines[1:], 2):
        line = raw.strip()
        if not line or line.startswith(";"):
            continue
        if line.startswith("[") and line.endswith("]"):
            current = line[1:-1]
            assert current not in sections, f"Duplicate registry section at line {lineno}"
            sections[current] = {}
            continue
        assert current is not None, f"Registry value outside a section at line {lineno}"
        m = re.fullmatch(r'("(?:[^"\\]|\\.)*")=(.*)', line)
        assert m, f"Unsupported or malformed registry line {lineno}: {line}"
        name = json.loads(m.group(1))
        value = m.group(2)
        assert name.casefold() not in {k.casefold() for k in sections[current]}, f"Duplicate value {name}"
        if re.fullmatch(r"dword:[0-9a-fA-F]{1,8}", value):
            parsed = ("REG_DWORD", int(value[6:], 16))
        elif value.startswith('"'):
            parsed = ("REG_SZ", json.loads(value))
        else:
            raise AssertionError(f"Unsupported registry data at line {lineno}: {value}")
        sections[current][name] = parsed
    return sections


def key_list(value) -> list[str]:
    if isinstance(value, list):
        parts = [str(v) for v in value]
    else:
        parts = re.split(r"[;+,\s]+", str(value).strip())
    aliases = {
        "alt": "18", "menu": "18", "vk_menu": "18",
        "lalt": "164", "lmenu": "164",
        "ralt": "165", "rmenu": "165",
        "tab": "9", "ctrl": "17", "control": "17",
        "shift": "16",
    }
    return [aliases.get(p.lower(), p) for p in parts if p]


def test_cmd_shortcuts(configs):
    doc = load(config_path(configs, "powertoys/keyboardmanager/cmd-shortcuts.json"))
    mappings = doc["remapShortcuts"]["global"]
    assert isinstance(mappings, list)
    assert len(mappings) == 12, f"Expected exactly 12 global remaps, found {len(mappings)}"
    originals = []
    for m in mappings:
        assert isinstance(m.get("originalKeys"), str) and m["originalKeys"]
        assert isinstance(m.get("newRemapKeys"), str) and m["newRemapKeys"]
        assert m.get("operationType") == 0
        originals.append(tuple(key_list(m["originalKeys"])))
    assert len(set(originals)) == len(originals), "Duplicate original shortcuts"

    # Inspect every category so Alt+Tab cannot be remapped through another list.
    def inspect(node):
        if isinstance(node, dict):
            if "originalKeys" in node:
                keys = set(key_list(node["originalKeys"]))
                assert not (keys & {"18", "164", "165"} and "9" in keys), f"Alt+Tab is remapped: {node}"
                # Remapping Alt or Tab as an individual key would also affect Alt+Tab.
                assert not (len(keys) == 1 and keys & {"18", "164", "165", "9"}), f"Alt+Tab component remapped: {node}"
            for child in node.values():
                inspect(child)
        elif isinstance(node, list):
            for child in node:
                inspect(child)

    inspect(doc)


def test_ditto_settings_and_registry(configs):
    manifest = load(config_path(configs, "ditto/ditto-settings.json"))
    registry = parse_registry(decode_registry(config_path(configs, "ditto/ditto.reg")))
    entries = manifest["values"]
    names = [e["name"] for e in entries]
    assert len(names) == len(set(names)), "Duplicate Ditto settings"
    expected = {e["name"]: (e["type"], e["data"]) for e in entries}
    values = {name: data for name, (_, data) in expected.items()}

    assert manifest["registryKey"] in {r"HKEY_CURRENT_USER\Software\Ditto", r"HKCU\Software\Ditto"}
    assert manifest.get("registryFile") == "ditto.reg"
    assert list(registry) == [r"HKEY_CURRENT_USER\Software\Ditto"]
    assert values["DittoHotKey"] == 0x556
    assert values["MaxEntries"] == 500
    assert values["MaxClipSizeInBytes"] == 10485760
    excluded = [x for x in values["CopyAppExclude"].split(";") if x]
    assert len(excluded) == 11
    assert set(excluded) == set(PASSWORD_MANAGERS)
    assert registry[r"HKEY_CURRENT_USER\Software\Ditto"] == expected

    # The manifest and registry copies must also agree across source and overlay when available.
    source_reg = parse_registry(decode_registry(SOURCE / "ditto" / "ditto.reg"))
    mirror_reg_path = MIRROR / "ditto" / "ditto.reg"
    if mirror_reg_path.is_file() and configs == MIRROR:
        assert source_reg == registry


def test_mica_2_config(configs):
    doc = load(config_path(configs, "micaforeveryone/default.json"))
    assert isinstance(doc, dict) and set(doc) == {"rules", "telemetryEnabled"}, \
        "Expected Mica 2.x JSON with rules and telemetryEnabled"
    assert doc["telemetryEnabled"] is False, "Mica telemetry must be disabled"
    rules = doc["rules"]
    assert isinstance(rules, list)
    global_rules = [r for r in rules if r.get("type") == "global"]
    process_rules = [r for r in rules if r.get("type") == "process"]
    assert len(global_rules) == 1
    assert process_rules, "Mica process exclusions are missing"
    assert len(global_rules) + len(process_rules) == len(rules), f"Unexpected Mica rule types: {rules}"
    names = [r.get("processName") for r in process_rules]
    for name in names:
        assert isinstance(name, str) and name.strip(), f"Invalid Mica process name: {name!r}"
        assert not name.strip().lower().endswith(".exe"), f"Mica process name ends in .exe: {name}"
    assert len({n.casefold() for n in names}) == len(names), "Duplicate Mica process exclusions"


def test_imageglass_config_parses(configs):
    doc = load(config_path(configs, "imageglass/igconfig.json"))
    assert isinstance(doc, dict) and doc
    assert isinstance(doc.get("_Metadata"), dict)


def test_powertoys_added_features(configs):
    enabled = load(config_path(configs, "powertoys/settings.json"))["enabled"]
    for feature in ("FancyZones", "TextExtractor", "QuickAccent", "Awake", "Keyboard Manager"):
        assert enabled.get(feature) is True, f"{feature} should be enabled"
    assert enabled.get("PowerToys Run") is False


def test_hotcorners_shipped_config():
    doc = load(PAYLOAD / "hotcorners" / "config.json")
    assert isinstance(doc.get("enabled"), bool)
    assert isinstance(doc.get("corners"), dict) and doc["corners"]
    assert set(doc["corners"]) <= {"top_left", "top_right", "bottom_left", "bottom_right"}
    assert set(doc["corners"].values()) <= {"task_view", "show_desktop"}
    assert type(doc.get("threshold_px")) is int and doc["threshold_px"] >= 1
    assert type(doc.get("dwell_ms")) is int and doc["dwell_ms"] >= 0


def all_keys(node):
    if isinstance(node, dict):
        for key, value in node.items():
            yield key
            yield from all_keys(value)
    elif isinstance(node, list):
        for value in node:
            yield from all_keys(value)


def test_powertoys_advanced_paste_and_no_removed_features(configs):
    doc = load(config_path(configs, "powertoys/settings.json"))
    assert doc["enabled"].get("AdvancedPaste") is True, "PowerToys AdvancedPaste must be enabled"
    forbidden = {"pasteplain", "videoconference"}
    found = [
        key for key in all_keys(doc)
        if re.sub(r"[^a-z0-9]", "", key.casefold()) in forbidden
    ]
    assert not found, f"PowerToys contains forbidden keys: {found}"


def test_imageglass_config_is_v10(configs):
    doc = load(config_path(configs, "imageglass/igconfig.json"))
    metadata = doc.get("_Metadata")
    assert isinstance(metadata, dict)
    version = metadata.get("Version")
    assert type(version) in (int, float) and version == 10.0, f"Expected ImageGlass 10.0, got {version!r}"
    assert not [key for key in all_keys(doc) if key.casefold() == "enablecentertoolbar"]

