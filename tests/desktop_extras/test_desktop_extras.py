"""Static QA for the additional desktop features (firewall, packages, backup, toggles).

Excluded-feature matching
-------------------------
The scanner reads kit code and configuration (scripts, XML, JSON, YAML, INI, REG).
Only the repository-root tests/ directory, which necessarily contains the detection
patterns and negative fixtures, is excluded. Build artifacts, caches and Markdown
documentation are also outside this scan.

Names are matched case-insensitively as whole identifiers or parts of package IDs
(for example RamenSoftware.Windhawk), so unrelated words such as "nickel" do not
match. A comment may mention an excluded feature only if that comment explicitly
says the feature is excluded, disabled, or must not be installed. Every other
mention in executable code or configuration fails, even if the same line has an
exclusion comment. Comments do not suppress any other check.
"""

from __future__ import annotations

import functools
import io
import json
import os
import re
import shutil
import subprocess
import tokenize
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
PAYLOAD = ROOT / "iso-overlay" / "sources" / "$OEM$" / "$1" / "Win11MacOS"
SCRIPTS = PAYLOAD / "scripts"
EXTRAS = SCRIPTS / "lib" / "Extras.psm1"
PS_EXT = {".ps1", ".psm1", ".psd1"}
TEXT_EXT = PS_EXT | {".cmd", ".bat", ".sh", ".py", ".xml", ".json", ".yaml", ".yml", ".ini", ".reg"}


def read(path: Path) -> str:
    data = path.read_bytes()
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return data.decode("utf-16")
    return data.decode("utf-8-sig")


def rel(path: Path) -> str:
    return str(path.relative_to(ROOT))


def kit_files():
    for p in sorted(ROOT.rglob("*")):
        if not p.is_file():
            continue
        r = p.relative_to(ROOT)
        if r.parts[0] in {"tests", "artifacts", ".git", ".pytest_cache"} or "__pycache__" in r.parts:
            continue
        if p.suffix.lower() in TEXT_EXT:
            yield p


BT = chr(96)


def blank(s: str) -> str:
    return "".join("\n" if c == "\n" else " " for c in s)


def split_comments(text: str, suffix: str) -> tuple[str, list[tuple[int, str]]]:
    """Return code with comments blanked (offsets preserved), and (line, comment) pairs."""
    suffix = suffix.lower()
    spans: list[tuple[int, int]] = []
    if suffix == ".py":
        try:
            lines = text.splitlines(keepends=True)
            offsets = [0]
            for line in lines:
                offsets.append(offsets[-1] + len(line))
            for tok in tokenize.generate_tokens(io.StringIO(text).readline):
                if tok.type == tokenize.COMMENT:
                    spans.append((offsets[tok.start[0] - 1] + tok.start[1],
                                  offsets[tok.end[0] - 1] + tok.end[1]))
        except (tokenize.TokenError, IndentationError, SyntaxError):
            spans = []
    elif suffix in PS_EXT or suffix == ".sh" or suffix in {".yaml", ".yml"}:
        i = 0
        quote = None
        n = len(text)
        while i < n:
            c = text[i]
            if quote:
                if c == BT and quote == '"' and suffix in PS_EXT:
                    i += 2
                    continue
                if c == "\\" and quote == '"' and suffix == ".sh":
                    i += 2
                    continue
                if c == quote:
                    if i + 1 < n and text[i + 1] == quote and suffix in PS_EXT:
                        i += 2
                        continue
                    quote = None
                i += 1
                continue
            if suffix in PS_EXT and text.startswith("<#", i):
                end = text.find("#>", i + 2)
                end = n if end < 0 else end + 2
                spans.append((i, end))
                i = end
                continue
            if c in ("'", '"'):
                # In YAML, apostrophes inside plain scalars are not necessarily quotes.
                if suffix not in {".yaml", ".yml"} or i == 0 or text[i - 1] in " \t:-[,{\n":
                    quote = c
                    i += 1
                    continue
            if c == "#":
                prev = text[i - 1] if i else "\n"
                if i == 0 or prev.isspace() or prev in ";({}|":
                    end = text.find("\n", i)
                    end = n if end < 0 else end
                    spans.append((i, end))
                    i = end
                    continue
            i += 1
    elif suffix == ".xml":
        spans = [(m.start(), m.end()) for m in re.finditer(r"<!--.*?-->", text, re.S)]
    elif suffix in {".cmd", ".bat", ".ini", ".reg"}:
        pos = 0
        for line in text.splitlines(keepends=True):
            s = line.lstrip()
            is_comment = (
                bool(re.match(r"(?i)@?rem(?:\s|$)", s)) or s.startswith("::")
                if suffix in {".cmd", ".bat"}
                else s.startswith(";") or (suffix == ".ini" and s.startswith("#"))
            )
            if is_comment:
                spans.append((pos, pos + len(line.rstrip("\r\n"))))
            pos += len(line)
    out = []
    comments = []
    last = 0
    for a, b in spans:
        out.append(text[last:a])
        out.append(blank(text[a:b]))
        for j, line in enumerate(text[a:b].splitlines()):
            comments.append((text.count("\n", 0, a) + 1 + j, line))
        last = b
    out.append(text[last:])
    return "".join(out), comments


EXCLUDED = {
    "Windhawk": re.compile(r"(?i)(?<![a-z0-9])wind[ _-]?hawk(?![a-z0-9])"),
    "MacType": re.compile(r"(?i)(?<![a-z0-9])mac[ _-]?type(?![a-z0-9])"),
    "Night Light": re.compile(
        r"(?i)(?<![a-z0-9])(?:night[ _-]?light|blue[ _-]?light(?:reduction)?)(?![a-z0-9])"
    ),
    "File History": re.compile(
        r"(?i)(?<![a-z0-9])(?:file[ _-]?history|fhsvc|fhmanagew|start-filehistorybackup)(?![a-z0-9])"
    ),
}

EXCLUSION_COMMENT = re.compile(
    r"(?ix)\b(?:"
    r"do\s+not\s+(?:add|install|use|enable|configure|include|set\s*up)"
    r"|don['’]t\s+(?:add|install|use|enable|configure|include)"
    r"|never\s+(?:add|install|use|enable|configure|include)"
    r"|(?:is|are|was|were|remains?)\s+(?:intentionally\s+|explicitly\s+)?"
    r"(?:excluded|not\s+(?:installed|included|used|enabled|configured|added)|disallowed|rejected|banned)"
    r"|excluded|disallowed|not\s+included"
    r")\b|^\s*(?:\#|<\#|<!--|;|::|rem)?\s*no\s+"
)


def excluded_feature_violations(text: str, suffix: str, name: str = "<fixture>") -> list[str]:
    code, comments = split_comments(text, suffix)
    found = []
    for i, line in enumerate(code.splitlines(), 1):
        for feature, pat in EXCLUDED.items():
            if pat.search(line):
                found.append(f"{name}:{i}: excluded feature {feature}: {line.strip()}")
    for i, comment in comments:
        for feature, pat in EXCLUDED.items():
            if pat.search(comment) and not EXCLUSION_COMMENT.search(comment):
                found.append(f"{name}:{i}: excluded feature {feature} in comment: {comment.strip()}")
    return sorted(set(found))


def code_of(path: Path) -> str:
    return split_comments(read(path), path.suffix)[0]


@functools.lru_cache(maxsize=1)
def ps_index():
    """Use the PowerShell parser to extract functions and toggle parameters."""
    pwsh = shutil.which("pwsh") or ("/tmp/pwsh/pwsh" if os.access("/tmp/pwsh/pwsh", os.X_OK) else None)
    assert pwsh, "pwsh is required for AST checks"
    script = r'''
$ErrorActionPreference = 'Stop'
$root = $env:QA_PS_ROOT
$result = @{}
Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' } | ForEach-Object {
  $tokens = $null; $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors)
  if ($errors.Count) { throw "Parse error in $($_.FullName): $($errors[0].Message)" }
  $funcs = @{}
  foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    $funcs[$f.Name] = @{ start = $f.Extent.StartOffset; end = $f.Extent.EndOffset; line = $f.Extent.StartLineNumber }
  }
  $params = @()
  if ($ast.ParamBlock) {
    foreach ($p in $ast.ParamBlock.Parameters) {
      $types = @($p.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.TypeConstraintAst] } | ForEach-Object { $_.TypeName.Name })
      $params += @{ name = $p.Name.VariablePath.UserPath; types = $types; default = $(if ($p.DefaultValue) { $p.DefaultValue.Extent.Text } else { $null }) }
    }
  }
  $result[$_.FullName.Substring($root.Length + 1)] = @{ functions = $funcs; params = $params }
}
$result | ConvertTo-Json -Depth 8 -Compress
'''
    env = dict(os.environ, QA_PS_ROOT=str(SCRIPTS))
    p = subprocess.run([pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script],
                       capture_output=True, text=True, env=env, timeout=60)
    assert p.returncode == 0, p.stderr
    return json.loads(p.stdout)


def fn(name: str) -> str:
    index = ps_index()["lib/Extras.psm1"]["functions"]
    assert name in index, f"{rel(EXTRAS)}: missing function {name}"
    text = read(EXTRAS)
    f = index[name]
    code = code_of(EXTRAS)
    return code[f["start"]:f["end"]] if len(code) == len(text) else code_of_function(text, f)


def code_of_function(text: str, f: dict) -> str:
    return split_comments(text[f["start"]:f["end"]], ".psm1")[0]


def has(text: str, pattern: str, message: str = "") -> re.Match:
    m = re.search(pattern, text, re.I | re.S)
    assert m, message or f"Missing pattern: {pattern}"
    return m


def ordered(text: str, first: str, second: str, message: str):
    a = has(text, first, message)
    b = has(text, second, message)
    assert a.start() < b.start(), message


def logical_lines(text: str) -> list[tuple[int, str]]:
    """Join PowerShell backtick/backslash continued commands, keeping the first line number."""
    result = []
    buf = ""
    start = 1
    for i, line in enumerate(text.splitlines(), 1):
        if not buf:
            start = i
        stripped = line.rstrip()
        if stripped.endswith(BT) or (stripped.endswith("\\") and "firewall" in stripped.lower()):
            buf += stripped[:-1] + " "
        else:
            result.append((start, buf + line))
            buf = ""
    if buf:
        result.append((start, buf))
    return result


# ----------------------------- excluded features -----------------------------

def test_no_excluded_features():
    violations = []
    for p in kit_files():
        violations.extend(excluded_feature_violations(read(p), p.suffix, rel(p)))
        for feature, pat in EXCLUDED.items():
            if pat.search(p.name):
                violations.append(f"{rel(p)}: filename refers to excluded feature {feature}")
    assert not violations, "\n".join(violations)


@pytest.mark.parametrize("text,suffix", [
    ("winget install --id RamenSoftware.Windhawk --exact", ".ps1"),
    ("Start-Process MacType.exe", ".ps1"),
    ("Start-Process 'ms-settings:nightlight'", ".ps1"),
    ("Set-Service fhsvc -StartupType Automatic", ".ps1"),
    ("$x = 'Do not install Windhawk'", ".ps1"),
    ("Install-Thing MacType # MacType is excluded", ".ps1"),
    ("<# Do not install anything else #>\nStart FileHistory", ".ps1"),
    ("# Install Windhawk now", ".ps1"),
    ('{"app": "File History"}', ".json"),
    ("x = 'night_light'  # ok", ".py"),
])
def test_excluded_feature_matcher_rejects_setup(text, suffix):
    assert excluded_feature_violations(text, suffix)


@pytest.mark.parametrize("text,suffix", [
    ("# Do not install Windhawk or MacType.", ".ps1"),
    ("<# Night Light and File History are excluded. #>", ".psm1"),
    ("# No Night Light", ".sh"),
    ("x = 1  # MacType is not included", ".py"),
    ("<!-- Never enable File History -->", ".xml"),
    (":: Windhawk is excluded", ".cmd"),
    ("$night = 1; $light = 2; $file = 'history.txt'", ".ps1"),
])
def test_excluded_feature_matcher_allows_harmless_text(text, suffix):
    assert excluded_feature_violations(text, suffix) == []


# ---------------------------------- firewall ---------------------------------

def split_ps_commands(line: str) -> list[str]:
    return re.split(r";", line)


def ps_arg(command: str, name: str) -> str | None:
    m = re.search(
        r"(?i)(?:^|\s)-" + re.escape(name) +
        r"(?:\s*:\s*|\s+)(\"[^\"]*\"|'[^']*'|@\([^)]*\)|[^\s|;]+)",
        command,
    )
    return m.group(1).strip() if m else None


def unquote(v: str | None) -> str:
    if v is None:
        return ""
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
        return v[1:-1]
    return v


RULE_CMD = re.compile(r"(?i)\b(?:New|Set|Copy|Rename|Enable)-NetFirewallRule\b")


def resolve_variable(text: str, value: str | None, lineno: int | None = None) -> str:
    """Resolve a simple variable to its nearest preceding assignment."""
    v = unquote(value)
    if re.fullmatch(r"\$[A-Za-z_]\w*", v):
        scope = text if lineno is None else "\n".join(text.splitlines()[:lineno])
        assignments = re.findall(
            r"(?im)^\s*" + re.escape(v) + r"\s*=\s*([^\r\n]+)", scope
        )
        if assignments:
            return unquote(assignments[-1])
    return v


def classify_rule(resolved: str) -> str | None:
    if re.search(r"(?i)LocalSend", resolved):
        return "LocalSend"
    if re.search(r"(?i)OpenSSH", resolved):
        return "OpenSSH"
    if re.search(r"(?i)AgentControl.*LAN|Agent.*LAN", resolved):
        return "AgentLAN"
    return None


def enclosing_blocks(code: str, offset: int) -> list[str]:
    """Return the headers of PowerShell blocks enclosing an offset."""
    stack: list[str] = []
    quote = None
    for i, c in enumerate(code[:offset]):
        if quote:
            if c == quote:
                quote = None
            continue
        if c in "'\"":
            quote = c
        elif c == "{":
            start = max(code.rfind("\n", 0, i), code.rfind("}", 0, i), code.rfind("{", 0, i), code.rfind(";", 0, i))
            stack.append(" ".join(code[start + 1:i].split()))
        elif c == "}" and stack:
            stack.pop()
    return stack


def restores_preexisting_openssh(code: str, lineno: int, cmd: str, command: str) -> bool:
    # Exact argument list: no profile, splatting, pipeline input, or other rules.
    if cmd.strip() != command.strip():
        return False
    if not re.fullmatch(
        r"""Enable-NetFirewallRule\s+-Name\s+(?:'OpenSSH-Server-In-TCP'|"OpenSSH-Server-In-TCP"|OpenSSH-Server-In-TCP)"""
        r"""(?:\s+-ErrorAction\s+(?:SilentlyContinue|Stop))?""",
        command.strip(), re.I,
    ):
        return False

    lines = code.splitlines(keepends=True)
    prefix = "".join(lines[:lineno - 1])
    current = lines[lineno - 1] if lineno <= len(lines) else ""
    at = current.find(command)
    if at < 0:
        return False
    blocks = enclosing_blocks(code, len(prefix) + at)
    if len(blocks) < 2 or blocks[-1].lower() != "else":
        return False
    if blocks[-2] not in {
        r"elseif ($sshSnap.PSObject.Properties['firewallRuleEnabled'] -and $sshSnap.firewallRuleEnabled)",
        r"elseif ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleEnabled'] -and $sshSnap.firewallRuleEnabled)",
    }:
        return False

    # The branch distinction must come from the recorded pre-installation state.
    def literal(text: str) -> str:
        return r"\s+".join(re.escape(part) for part in text.split())

    guard = literal(
        "$ruleExistedBefore = $true if ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleExisted']) "
        "{ $recorded = $sshSnap.firewallRuleExisted if ($recorded -is [bool] -and -not $recorded) "
        "{ $ruleExistedBefore = $false } } if (-not $ruleExistedBefore)"
    )
    matches = list(re.finditer(guard + r"\s*", prefix))
    if not matches:
        return False
    branch = prefix[matches[-1].end():] + current[:at]
    pattern = (
        r"\{[^{}]*\}\s*" + re.escape(blocks[-2]) + r"\s*\{\s*"
        + literal(
            "$enabled = [string]$sshSnap.firewallRuleEnabled "
            "if ($enabled -eq 'False' -or $enabled -eq '0') {"
        )
        + r"\s*Disable-NetFirewallRule[^{}]*\}\s*else\s*\{\s*"
    )
    return re.fullmatch(pattern, branch, re.S) is not None


def firewall_violations(text: str, suffix: str, name: str = "<fixture>") -> tuple[list[str], list[dict]]:
    code, _ = split_comments(text, suffix)
    errors: list[str] = []
    rules: list[dict] = []
    for lineno, line in logical_lines(code):
        where = f"{name}:{lineno}"
        for cmd in split_ps_commands(line):
            m = RULE_CMD.search(cmd)
            if m:
                command = cmd[m.start():]
                verb = m.group(0).lower()
                target = ps_arg(command, "Name") or ps_arg(command, "DisplayName")
                resolved = resolve_variable(code, target, lineno)
                kind = classify_rule(resolved)
                profile = ps_arg(command, "Profile")
                rule = dict(where=where, verb=verb, target=resolved, kind=kind,
                            profile=profile, command=command)
                rules.append(rule)
                if kind is None:
                    errors.append(f"{where}: unapproved firewall rule: {command.strip()}")
                # Only uninstall may re-enable the exact OpenSSH rule, and only in the
                # branch that restores a pre-existing, previously enabled rule.
                restoring_previous = (
                    verb == "enable-netfirewallrule"
                    and Path(name).name == "Uninstall-AgentControl.ps1"
                    and restores_preexisting_openssh(code, lineno, cmd, command)
                )
                if verb == "enable-netfirewallrule" and re.search(r"(?i)(?:^|\s)-P(?:r(?:o(?:f(?:i(?:le?)?)?)?)?)?(?=[\s:]|$)", command):
                    errors.append(f"{where}: re-enabling a firewall rule must not change its profile: {command.strip()}")
                if not restoring_previous and (
                    verb in {"new-netfirewallrule", "enable-netfirewallrule", "copy-netfirewallrule"} or profile is not None
                ):
                    values = [
                        unquote(x).lower()
                        for x in re.split(r"[, ]+", unquote(profile).removeprefix("@(").removesuffix(")"))
                        if x.strip()
                    ]
                    if values != ["private"]:
                        errors.append(
                            f"{where}: firewall rule must use Private profile only "
                            f"(Public, Domain and Any/default are forbidden); got {profile!r}: {command.strip()}"
                        )
            if re.search(r"(?i)\badvfirewall\b.*\bfirewall\b.*\b(add|set)\s+rule\b", cmd):
                # No netsh rule creation is currently part of the kit; fail closed.
                errors.append(f"{where}: unapproved netsh firewall rule change: {cmd.strip()}")
            if re.search(r"(?i)\badvfirewall\b.*\bstate\s*=?\s*off\b", cmd):
                errors.append(f"{where}: disables Windows Firewall: {cmd.strip()}")
            if re.search(r"(?i)\b(?:Set|Disable)-NetFirewallProfile\b|\bDisable-NetFirewallProfile\b", cmd):
                enabled = unquote(ps_arg(cmd, "Enabled")).lstrip("$").lower()
                if re.search(r"(?i)Disable-NetFirewallProfile", cmd) or (
                    ps_arg(cmd, "Enabled") is not None and enabled not in {"true", "1"}
                ):
                    errors.append(f"{where}: disables Windows Firewall profile: {cmd.strip()}")
            if re.search(r"(?i)EnableFirewall\b.*(?:\b0\b|\$false|dword:0+)", cmd) and not re.search(
                r"(?i)EnableFirewall\D{0,20}(?:dword:0*1\b|\b1\b|\$true)", cmd
            ):
                errors.append(f"{where}: disables Windows Firewall in registry: {cmd.strip()}")
            if re.search(r"(?i)\b(?:Stop|Disable|Set)-Service\b.*\b(?:mpssvc|BFE)\b", cmd):
                if re.search(r"(?i)\b(?:Stop|Disable)-Service\b|Disabled|Manual", cmd):
                    errors.append(f"{where}: weakens Windows Firewall service: {cmd.strip()}")
            if re.search(r"(?i)HNetCfg\.FwPolicy2|HNetCfg\.FWRule|\.FirewallEnabled\s*=\s*\$false", cmd):
                errors.append(f"{where}: unapproved COM firewall change: {cmd.strip()}")
            if re.search(r"(?i)SharedAccess\\+Parameters\\+FirewallPolicy\\+FirewallRules", cmd):
                if re.search(r"(?i)New-|Set-|Add-|reg(?:\.exe)?\s+add", cmd):
                    errors.append(f"{where}: unapproved registry firewall rule: {cmd.strip()}")
    return errors, rules


def all_firewall():
    errors, rules = [], []
    for p in kit_files():
        e, r = firewall_violations(read(p), p.suffix, rel(p))
        errors.extend(e)
        for item in r:
            item["path"] = p
        rules.extend(r)
    return errors, rules


def test_firewall_allowlist_and_private_profiles():
    errors, rules = all_firewall()
    assert rules, "No firewall rules found"
    assert not errors, "\n".join(errors)


def test_localsend_firewall_scope():
    _, rules = all_firewall()
    local = [r for r in rules if r["kind"] == "LocalSend"]
    assert any(r["verb"] == "new-netfirewallrule" for r in local), "Missing LocalSend New-NetFirewallRule"
    body = fn("Set-XLocalSendFirewall")
    has(body, r"foreach\s*\(\s*\$proto\s+in\s+@\(\s*'(?:TCP)'\s*,\s*'UDP'\s*\)\s*\)",
        "LocalSend must iterate over TCP and UDP")
    has(body, r"\$exe\s*=\s*Get-XLocalSendExe")
    has(body, r"if\s*\(\s*-not\s+\$exe\s*\)\s*\{[^}]*return")
    exe = fn("Get-XLocalSendExe")
    has(exe, r"localsend_app\.exe")
    for r in local:
        cmd = r["command"]
        assert unquote(ps_arg(cmd, "LocalPort")) == "53317", r
        assert unquote(ps_arg(cmd, "Profile")) == "Private", r
        assert unquote(ps_arg(cmd, "Program")) == "$exe", r
        assert unquote(ps_arg(cmd, "Protocol")) in {"$proto", "TCP", "UDP"}, r
        assert unquote(ps_arg(cmd, "Action")).lower() == "allow", r
        assert unquote(ps_arg(cmd, "Direction")).lower() == "inbound", r


def test_agent_lan_firewall_is_opt_in():
    p = SCRIPTS / "Toggle-AgentControl.ps1"
    text = code_of(p)
    gate = has(text, r"if\s*\(\s*\$EnableLan\s*\)\s*\{")
    # Find the matching closing brace.
    depth = 0
    end = len(text)
    for i in range(gate.end() - 1, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                end = i
                break
    gated = text[gate.end():end]
    total = len(re.findall(r"(?i)\bNew-NetFirewallRule\b", text))
    assert total >= 1
    assert len(re.findall(r"(?i)\bNew-NetFirewallRule\b", gated)) == total
    _, rules = all_firewall()
    for r in rules:
        if r["kind"] == "AgentLAN":
            assert r["path"] == p, f"Agent LAN rule outside opt-in toggle: {r['where']}"


@pytest.mark.parametrize("text", [
    "New-NetFirewallRule -Name Other -Profile Private",
    "New-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Private,Domain",
    "New-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Public",
    "New-NetFirewallRule -Name OpenSSH-Server-In-TCP",
    "New-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any",
    "Set-NetFirewallProfile -Profile Private -Enabled False",
    "Set-NetFirewallProfile -Enabled $false",
    "netsh advfirewall set allprofiles state off",
    "netsh advfirewall firewall add rule name=Other dir=in action=allow",
    "Set-ItemProperty -Path $x -Name EnableFirewall -Value 0",
])
def test_firewall_matcher_rejects_violations(text):
    assert firewall_violations(text, ".ps1")[0]


def ssh_restore_fixture(enable: str = "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue") -> str:
    return (
        "$ruleExistedBefore = $true\n"
        "if ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleExisted']) {\n"
        "    $recorded = $sshSnap.firewallRuleExisted\n"
        "    if ($recorded -is [bool] -and -not $recorded) {\n"
        "        $ruleExistedBefore = $false\n"
        "    }\n"
        "}\n"
        "if (-not $ruleExistedBefore) {\n"
        "    Remove-NetFirewallRule -Name 'OpenSSH-Server-In-TCP'\n"
        "} elseif ($sshSnap -and $sshSnap.PSObject.Properties['firewallRuleEnabled'] -and $sshSnap.firewallRuleEnabled) {\n"
        "    $enabled = [string]$sshSnap.firewallRuleEnabled\n"
        "    if ($enabled -eq 'False' -or $enabled -eq '0') {\n"
        "        Disable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP'\n"
        "    } else {\n"
        f"        {enable}\n"
        "    }\n"
        "}\n"
    )


def test_firewall_allows_only_preexisting_openssh_reenable():
    assert firewall_violations(ssh_restore_fixture(), ".ps1", "Uninstall-AgentControl.ps1")[0] == []


@pytest.mark.parametrize("command", [
    "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private",
    "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Public",
    "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Pro",
    "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' @changes",
    "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP','Other'",
    "Enable-NetFirewallRule -Name 'Other-SSH' ",
    "Get-NetFirewallRule | Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP'",
    "New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP'",
    "New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Private,Domain",
    "New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Public",
    "Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Any",
    "Set-NetFirewallProfile -Profile Private -Enabled False",
    "Set-NetFirewallProfile -Profile Public -Enabled False",
])
def test_firewall_reenable_exception_rejects_other_changes(command):
    assert firewall_violations(ssh_restore_fixture(command), ".ps1", "Uninstall-AgentControl.ps1")[0]


@pytest.mark.parametrize("variant", ["unguarded", "outside", "no-record", "kit-created-branch", "other-file"])
def test_firewall_reenable_exception_requires_preexisting_guard(variant):
    enable = "Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP'"
    text = ssh_restore_fixture(enable)
    name = "Uninstall-AgentControl.ps1"
    if variant == "unguarded":
        text = enable
    elif variant == "outside":
        text += enable + "\n"
    elif variant == "no-record":
        text = text.replace("firewallRuleExisted", "unrelatedFlag")
    elif variant == "kit-created-branch":
        text = text.replace("Remove-NetFirewallRule", "Enable-NetFirewallRule")
    elif variant == "other-file":
        name = "Enable-OpenSSH.ps1"
    assert firewall_violations(text, ".ps1", name)[0]


def test_firewall_matcher_accepts_private_and_comments():
    text = (
        "# never disables firewall profiles\n"
        "New-NetFirewallRule -Name OpenSSH-Server-In-TCP "
    )
    text += BT + "\n  -Profile Private\nSet-NetFirewallProfile -Enabled True\n"
    assert firewall_violations(text, ".ps1")[0] == []


# ------------------------------ backup / restore ------------------------------

def test_uninstall_invokes_generic_restore():
    uninstall = code_of(SCRIPTS / "Uninstall-MacOSTheme.ps1")
    has(uninstall, r"\bStop-XDesktopExtras\b")
    has(uninstall, r"\bRestore-XDesktopExtras\b")
    has(fn("Restore-XDesktopExtras"), r"\bStop-XDesktopExtras\b")


def restore_collection(collection: str, restorer: str):
    restore = fn("Restore-XDesktopExtras")
    assert re.search(rf"\.extras\.{collection}\b", restore), f"Restore does not read extras.{collection}"
    assert re.search(rf"\b{restorer}\s+-Entry\s+\$e\b", restore), f"Restore does not call {restorer}"


def test_generic_snapshot_restore_chain():
    set_value = fn("Set-XValue")
    ordered(set_value, r"\bSave-XValue\b", r"\bWrite-XValue\b", "Set-XValue must snapshot before writing")
    copy = fn("Copy-XFile")
    ordered(copy, r"\bSave-XFile\b", r"\[System\.IO\.File\]::Copy\(", "Copy-XFile must snapshot before copying")

    save = fn("Save-XValue")
    ordered(save, r"\bRead-XValue\b", r"\bAdd-XEntry\b", "Save-XValue must read original value")
    has(save, r"-List\s+'values'")
    has(save, r"Path\s*=\s*\$p\s*;\s*Name\s*=\s*\$Name")
    restore = fn("Restore-XValue")
    has(restore, r"Get-XHive\s+\$Entry\.Path")
    has(restore, r"\$Entry\.Name")

    has(fn("Save-XRegistryTree"), r"-List\s+'registry'")
    has(fn("Restore-XRegistryTree"), r"Get-XHive\s+\$Entry\.Target")
    has(fn("Save-XFile"), r"-List\s+'files'")
    has(fn("Restore-XFile"), r"\$Entry\.Target")
    restore_collection("values", "Restore-XValue")
    restore_collection("registry", "Restore-XRegistryTree")
    restore_collection("files", "Restore-XFile")


@pytest.mark.parametrize("pattern", [
    r"Set-XValue\s+-Path\s+\$path\s+-Name\s+'FlipFlopWheel'",
    r"Set-XValue\s+-Path\s+'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\PrecisionTouchPad'\s+-Name\s+'ScrollDirection'",
], ids=["mouse-FlipFlopWheel", "touchpad-ScrollDirection"])
def test_scrolling_backup_and_revert(pattern):
    body = fn("Set-XNaturalScrolling")
    has(body, pattern, "Scrolling setting must be changed through snapshotting Set-XValue")
    test_generic_snapshot_restore_chain()


def shared_constant(name: str) -> str:
    code = code_of(EXTRAS)
    matches = re.findall(
        r"(?m)^\s*\$script:" + re.escape(name) + r"\s*=\s*'([^'\r\n]+)'\s*$", code
    )
    all_writes = re.findall(
        r"(?im)\$script:" + re.escape(name) + r"\s*(?:=|\+=)(?!=)", code
    )
    assert len(matches) == 1 and len(all_writes) == 1, f"{name} must have exactly one shared definition"
    return matches[0]


def test_file_associations_backup_and_revert():
    save = fn("Save-XImageExtension")
    has(save, r'Save-XRegistryTree\s+-Path\s+"HKCU\\Software\\Classes\\\$Extension"\s+-Group\s+\'imageglass\'')
    has(save, r'Save-XRegistryTree\s+-Path\s+"HKCU\\Software\\Classes\\\$prog"\s+-Group\s+\'imageglass\'')
    assert not re.search(r"(?i)UserChoice", save), "Image association setup must not manage UserChoice"
    apply = fn("Set-XImageGlass")
    ordered(apply, r"Save-XImageExtension\s+-Extension\s+\$ext",
            r"\bInvoke-XImageCommand\b|Write-XValue\b",
            "File associations must be saved before ImageGlass changes them")

    snapshot = fn("Save-XRegistryTree")
    has(snapshot, r"\$p\s*=\s*Convert-XRegPath\s+\$Path")
    has(snapshot, r"Target\s*=\s*\$p\s*;")
    allowed = fn("Test-XAllowedRestore")
    has(allowed, r'"HKCU\\Software\\Classes\\\$ext"')
    has(allowed, r'"HKCU\\Software\\Classes\\\$prog"')
    restore = fn("Restore-XRegistryTree")
    ordered(restore, r"Assert-XAllowedRestore\s+-Type\s+'registry'\s+-Entry\s+\$Entry",
            r"Get-XHive\s+\$Entry\.Target",
            "Association restore must check the shared allowlist first")
    has(restore, r"\$target\s*=\s*\[string\]\$Entry\.Target")
    restore_collection("registry", "Restore-XRegistryTree")


HASH_WRITE = re.compile(
    r"(?ix)"
    r"(?:-Name\s+|\-v\s+|\"|\')"
    r"(?:Hash|ProgIdHash|UserChoiceHash)(?:\"|'|\b)"
)
REGISTRY_WRITE = re.compile(
    r"(?i)\b(?:Set-ItemProperty|New-ItemProperty|Set-Item|New-Item|SetValue|Write-XValue|Set-XValue)\b"
    r"|\breg(?:\.exe)?\s+(?:add|import)\b|\"Hash\"\s*="
)


def userchoice_hash_violations(text: str, suffix: str, name: str = "<fixture>") -> list[str]:
    code, _ = split_comments(text, suffix)
    errors = []
    tainted: set[str] = set()
    lines = logical_lines(code)
    # Track simple variables that hold UserChoice paths within the same scope.
    for _, line in lines:
        m = re.search(r"(?i)^\s*(\$?[A-Za-z_]\w*)\s*=.*(?:UserChoice|FileExts)", line)
        if m:
            tainted.add(m.group(1))
    changed = True
    while changed:
        changed = False
        for _, line in lines:
            m = re.search(r"^\s*(\$?[A-Za-z_]\w*)\s*=(.*)", line)
            if m and m.group(1) not in tainted:
                rhs = m.group(2)
                if any(re.search(re.escape(v) + r"\b", rhs, re.I) for v in tainted):
                    # Only propagate path construction, not arbitrary reads.
                    if re.search(r"(?i)UserChoice|Join-Path|^\s*[\"']", rhs):
                        tainted.add(m.group(1))
                        changed = True

    reg_section = ""
    for lineno, line in lines:
        if suffix.lower() == ".reg" and line.strip().startswith("["):
            reg_section = line.strip()
            continue
        if suffix.lower() == ".reg":
            if re.search(r"(?i)UserChoice", reg_section) and re.search(r"(?i)^\s*\"Hash\"\s*=", line):
                errors.append(f"{name}:{lineno}: writes UserChoice hash: {line.strip()}")
            continue
        refs = re.search(r"(?i)UserChoice", line) or any(
            re.search(re.escape(v) + r"\b", line, re.I) for v in tainted
        )
        hash_ref = re.search(
            r"(?i)(?:-Name\s+|-v\s+|['\"])(?:Hash|ProgIdHash|UserChoiceHash)(?:\b|['\"])"
            r"|UserChoiceHash|(?:Generate|Compute|Get|Write|Set)-?UserChoice\w*Hash",
            line,
        )
        if refs and REGISTRY_WRITE.search(line) and hash_ref:
            errors.append(f"{name}:{lineno}: writes UserChoice hash: {line.strip()}")
        elif re.search(r"(?i)UserChoiceHash|(?:Generate|Compute|Write|Set)[-_]?UserChoice\w*", line) and re.search(
            r"(?i)hash|write|set", line
        ):
            # A function definition or call specifically generating UserChoice hashes.
            if re.match(r"(?i)\s*(?:function|def)\s+", line) or REGISTRY_WRITE.search(line):
                errors.append(f"{name}:{lineno}: UserChoice hash generation: {line.strip()}")
        # Generic helper writing a hash to a variable whose path is UserChoice.
        if refs and REGISTRY_WRITE.search(line) and re.search(r"(?i)\bProgId\b", line):
            errors.append(f"{name}:{lineno}: writes protected UserChoice association: {line.strip()}")
    return errors


def test_no_userchoice_hash_writes():
    errors = []
    for p in kit_files():
        text = read(p)
        if p == EXTRAS:
            # Restoring the user's original exported registry data is allowed.
            # Remove only the restore functions, which copy saved original snapshots.
            idx = ps_index()["lib/Extras.psm1"]["functions"]
            for name in ("Restore-XRegistryTree",):
                f = idx[name]
                text = text[:f["start"]] + blank(text[f["start"]:f["end"]]) + text[f["end"]:]
        errors.extend(userchoice_hash_violations(text, p.suffix, rel(p)))
    assert not errors, "\n".join(errors)


@pytest.mark.parametrize("text,suffix", [
    (r"Set-ItemProperty -Path 'HKCU:\...\FileExts\.png\UserChoice' -Name Hash -Value $h", ".ps1"),
    ("$k = \"HKCU\\...\\FileExts\\.png\\UserChoice\"\nWrite-XValue -Path $k -Name 'Hash' -Kind String -Data $h", ".psm1"),
    ("[HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts\\.png\\UserChoice]\n\"Hash\"=\"abc\"", ".reg"),
    ("function Get-None {}\nfunction Set-UserChoiceHash {}", ".ps1"),
])
def test_userchoice_hash_matcher_rejects_writes(text, suffix):
    assert userchoice_hash_violations(text, suffix)


def test_userchoice_hash_matcher_allows_snapshots_and_comments():
    text = (
        "# UserChoice is never written here and no UserChoice hash is generated.\n"
        "$fileExt = \"HKCU\\...\\FileExts\\$Extension\"\n"
        "Save-XRegistryTree -Path \"$fileExt\\UserChoice\" -Group 'imageglass'\n"
    )
    assert userchoice_hash_violations(text, ".psm1") == []


def test_ditto_backup_and_revert():
    assert shared_constant("XDittoKey") == r"HKCU\Software\Ditto"
    body = fn("Set-XDitto")
    has(body, r"\$reg\s*=\s*\$script:XDittoKey\b")
    assignments = re.findall(r"(?im)^\s*\$reg\s*=.*$", body)
    assert len(assignments) == 1, f"Ditto registry variable is reassigned: {assignments}"
    ordered(body, r"Save-XValue\s+-Path\s+\$reg\s+-Name\s+\$e\.Name\s+-Group\s+'ditto'",
            r"\b(?:Set-ItemProperty|New-ItemProperty)\b",
            "Ditto registry must be saved before modification")
    snapshot = fn("Save-XValue")
    has(snapshot, r"\$p\s*=\s*Convert-XRegPath\s+\$Path")
    has(snapshot, r"Target\s*=\s*\$target;\s*Path\s*=\s*\$p;\s*Name\s*=\s*\$Name")

    allowed = fn("Test-XAllowedRestore")
    has(allowed, r"if\s*\(\$path\s+-eq\s+\$script:XDittoKey\)\s*\{\s*return\s*\(\$script:XDittoValues\s+-contains\s+\$name\)")
    restore = fn("Restore-XValue")
    ordered(restore, r"Assert-XAllowedRestore\s+-Type\s+'values'\s+-Entry\s+\$Entry",
            r"\[string\]\$Entry\.Path\s+-eq\s+\$script:XDittoKey",
            "Ditto restore must check the allowlist first")
    has(restore, r"Restore-XDittoExclusions\s+-Entry\s+\$Entry")
    has(restore, r"Get-XHive\s+\$Entry\.Path")
    restore_collection("values", "Restore-XValue")
    has(fn("Restore-XDesktopExtras"), r"HKCU\\Software\\Ditto|\$script:XDittoKey")


@pytest.mark.parametrize("function,pattern", [
    ("Set-XMica", r"Copy-XFile\s+-Source\s+\$src\s+-Destination\s+\$dest\s+-Group\s+'mica'"),
    ("Copy-XImageGlassConfig", r"Copy-XFile\s+-Source\s+\$src\s+-Destination\s+\(Join-Path\s+\$destRoot\s+'igconfig\.json'\)"),
], ids=["Mica-settings.json", "ImageGlass-igconfig.json"])
def test_app_config_backup_and_revert(function, pattern):
    body = fn(function)
    has(body, pattern)
    if function == "Set-XMica":
        has(body, r"\$dest\s*=.*LocalState\\settings\.json")
    has(fn("Copy-XFile"), r"\A.*Save-XFile.*File\]::Copy")
    restore_collection("files", "Restore-XFile")


def test_keyboard_manager_backup_and_revert(tmp_path):
    from ps_harness import FILE_PATH_ADAPTER, KEYBOARD, KEYBOARD_MOCKS, STATE_MOCKS, run_ps

    path = fn("Get-XKeyboardPath")
    has(path, r"PowerToys\\Keyboard Manager\\default\.json")
    enable = fn("Enable-XCmdShortcuts")
    ordered(enable, r"Save-XFile\s+-Path\s+\$path", r"Write-XJson\s+-Path\s+\$path",
            "Keyboard Manager default.json must be saved before writing")
    disable = fn("Disable-XCmdShortcuts")
    has(disable, r"Get-XKeyboardPath")
    assert not re.search(r"(?i)\bRestore-XFile\b|::Copy\s*\(|\bCopy-Item\b", disable), \
        "Disabling shortcuts must not restore the whole Keyboard Manager file"
    restore_collection("files", "Restore-XFile")
    has(code_of(SCRIPTS / "Uninstall-MacOSTheme.ps1"), r"Toggle-CmdShortcuts\.ps1|Disable-XCmdShortcuts")

    run_ps(tmp_path, KEYBOARD, STATE_MOCKS + FILE_PATH_ADAPTER + KEYBOARD_MOCKS + r'''
$original = Text $kb
Enable-XCmdShortcuts
$c = Read-XJson $kb
Check (@($c.remapShortcuts.global).Count -eq 13) 'First enable must add 12 shortcuts'
Check (@(Get-XFlag 'CmdAdded').Count -eq 12) 'First enable must record 12 owned shortcuts'

# The user changes other settings while the kit shortcuts are active.
$c = Read-XJson $kb
$c.PSObject.Properties.Remove('originalOnly')
$c | Add-Member -NotePropertyName userAdded -NotePropertyValue 'preserve me'
$c.remapShortcuts.global = @($c.remapShortcuts.global) + @(
    [PSCustomObject]@{ originalKeys='17;114'; newRemapKeys='17;115'; operationType=0 }
)
$c.remapKeys.inProcess = @([PSCustomObject]@{ originalKeys='20'; newRemapKeys='27' })
Put $c

$before = @((Text $kb), (Text $ptFile), (Text $script:StateFile))
$stops = $script:Events.Count
Enable-XCmdShortcuts
$after = @((Text $kb), (Text $ptFile), (Text $script:StateFile))
for ($i = 0; $i -lt 3; $i++) {
    Check ($before[$i] -ceq $after[$i]) "Second enable changed file or state index $i"
}
Check ($script:Events.Count -eq $stops) 'Second enable restarted PowerToys'

# Direct whole-file restoration is refused while shortcuts are active.
$snap = Find-XEntry -State (Get-XBackup) -List 'files' -Target $kb
Check ($null -ne $snap) 'Original keyboard snapshot is missing'
Check ((Text $snap.Backup) -ceq $original) 'Snapshot does not contain the original file'
Must-Throw { Restore-XFile -Entry $snap } 'Whole-file keyboard restore was allowed'
Check ((Text $kb) -ceq $before[0]) 'Whole-file keyboard restore changed the current file'

Disable-XCmdShortcuts
$d = Read-XJson $kb
$keys = @($d.remapShortcuts.global | ForEach-Object { $_.originalKeys })
Check (($keys -join ',') -eq '17;112,17;114') ("Disable removed the wrong shortcuts: " + ($keys -join ','))
Check ($d.userAdded -eq 'preserve me') 'Disable lost a user setting'
Check ($null -eq $d.PSObject.Properties['originalOnly']) 'Disable restored an obsolete user setting'
Check (@($d.remapKeys.inProcess).Count -eq 1) 'Disable lost a user key remap'
Check (-not [bool](Get-XFlag 'CmdEnabled' $false)) 'Shortcuts remain enabled'
$settings = Read-XJson $ptFile
Check ($settings.enabled.'Keyboard Manager' -eq $false) 'PowerToys setting was not restored'
Check ($settings.enabled.Other -eq $true) 'Unrelated PowerToys setting changed'
''')


def test_localsend_firewall_backup_and_revert():
    body = fn("Set-XLocalSendFirewall")
    ordered(body, r"Add-XEntry\s+-State\s+\$state\s+-List\s+'firewall'", r"\bNew-NetFirewallRule\b",
            "LocalSend firewall must be recorded before creating rules")
    has(body, r"Win11MacOS-LocalSend-")
    has(body, r"Owned\s*=\s*\(\$existing\.Count\s+-eq\s+0\)")
    restore = fn("Restore-XDesktopExtras")
    has(restore, r"foreach\s*\(\s*\$e\s+in\s+@\(\$s\.extras\.firewall\)\s*\)")
    ordered(restore, r"if\s*\(\s*-not\s+\$e\.Owned\s*\)\s*\{\s*continue", 
            r"Remove-NetFirewallRule.*-Name\s+\$e\.Target",
            "Firewall restore must remove only kit-owned rules")


def test_hotcorners_task_backup_and_revert():
    enable = fn("Enable-XHotCorners")
    ordered(enable, r"Set-XFlag\s+'HotCornersOwned'\s+\$true", r"\bRegister-ScheduledTask\b",
            "Hot corners ownership must be recorded before registering the task")
    ordered(enable, r"Set-XHotConfig\s+-Enabled\s+\$true", r"\bRegister-ScheduledTask\b",
            "Hot corners config must be saved before registering the task")
    has(enable, r"if\s*\(\$existing\)\s*\{[^}]*pre-existing", "")
    remove = fn("Remove-XHotCorners")
    has(remove, r"Get-XFlag\s+'HotCornersOwned'")
    has(remove, r"Unregister-ScheduledTask\s+-TaskName\s+\$script:HotTask")
    has(fn("Stop-XDesktopExtras"), r"\bRemove-XHotCorners\b")
    has(fn("Restore-XDesktopExtras"), r"Get-XHotTask")


# ----------------------------------- toggles ----------------------------------

@pytest.mark.parametrize("script", ["Toggle-CmdShortcuts.ps1", "Toggle-HotCorners.ps1"])
def test_toggle_script_ast_parameters(script):
    params = {p["name"].lower(): p for p in ps_index()[script]["params"]}
    for name in ("enable", "disable", "status"):
        assert name in params, f"{script}: missing -{name.title()}"
        assert any(t.lower() == "switch" for t in params[name]["types"]), f"{script}: -{name} is not a switch"
    for name in ("enable", "disable", "status"):
        default = params[name]["default"]
        assert default in (None, "$false"), f"{script}: unexpected default for -{name}: {default}"


def test_cmd_shortcuts_default_off():
    toggle = code_of(SCRIPTS / "Toggle-CmdShortcuts.ps1")
    flags = re.findall(r"Get-XFlag\s+'CmdEnabled'\s+(\S+?)\)", toggle)
    assert flags and all(f.lower() == "$false" for f in flags), flags
    has(fn("Get-XFlag"), r"\$Default")

    # Nothing installed or run automatically may apply the optional remaps.
    callers = []
    for p in kit_files():
        if p.suffix.lower() not in PS_EXT | {".cmd", ".xml", ".sh"}:
            continue
        code = code_of(p)
        for lineno, line in enumerate(code.splitlines(), 1):
            if re.search(r"(?i)\bEnable-XCmdShortcuts\b", line) and not re.search(r"(?i)^\s*'Enable-XCmdShortcuts'", line):
                if p.name == "Toggle-CmdShortcuts.ps1" or (p == EXTRAS and "function Enable-XCmdShortcuts" in line):
                    continue
                callers.append(f"{rel(p)}:{lineno}: {line.strip()}")
            if p.name != "Toggle-CmdShortcuts.ps1" and re.search(
                r"(?i)(?:&\s*|powershell[^\r\n]*-File\s+)[^\r\n]*(?:Toggle-CmdShortcuts\.ps1|\$cmdToggle)[^\r\n]*-Enable\b",
                line,
            ):
                callers.append(f"{rel(p)}:{lineno}: {line.strip()}")
            if re.search(r"(?i)Set-XFlag\s+'CmdEnabled'\s+\$true", line):
                enable_range = ps_index()["lib/Extras.psm1"]["functions"]["Enable-XCmdShortcuts"]
                full = read(EXTRAS)
                start_line = full.count("\n", 0, enable_range["start"]) + 1
                end_line = full.count("\n", 0, enable_range["end"]) + 1
                if not (p == EXTRAS and start_line <= lineno <= end_line):
                    callers.append(f"{rel(p)}:{lineno}: {line.strip()}")
    assert not callers, "Cmd shortcuts enabled outside the explicit toggle:\n" + "\n".join(callers)

    initialize = fn("Initialize-XDesktopExtras")
    has(initialize, r"if\s*\(\[bool\]\(Get-XFlag\s+'CmdEnabled'\s+\$false\)\)")
    for automatic in ("Initialize-XDesktopExtras", "Invoke-XDesktopExtras"):
        body = fn(automatic)
        assert not re.search(r"(?i)Enable-XCmdShortcuts|cmd-shortcuts\.json|Get-XKeyboardPath", body), automatic
    # Starting the toggle with no arguments is an interactive toggle, not an install default.
    has(toggle, r"if\s*\(\$Enable\)\s*\{\s*Enable-XCmdShortcuts")


def test_hotcorners_task_current_interactive_user():
    body = fn("Enable-XHotCorners")
    account = has(body, r"\$(\w+)\s*=\s*\[System\.Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\.(?:Name|User\.Value)")
    var = re.escape("$" + account.group(1))
    principal = has(body, r"\$(\w+)\s*=\s*New-ScheduledTaskPrincipal\s+[^\r\n]+")
    line = principal.group(0)
    has(line, r"-UserId\s+" + var + r"\b", line)
    has(line, r"-LogonType\s+Interactive\b", line)
    trigger = has(body, r"\$(\w+)\s*=\s*New-ScheduledTaskTrigger\s+-AtLogOn\s+-User\s+" + var + r"\b")
    register = has(body, r"Register-ScheduledTask\s+[^\r\n]+").group(0)
    has(register, r"-Principal\s+\$" + re.escape(principal.group(1)) + r"\b")
    has(register, r"-Trigger\s+\$" + re.escape(trigger.group(1)) + r"\b")

    hot_code = [body, fn("Disable-XHotCorners"), fn("Remove-XHotCorners"),
                code_of(SCRIPTS / "Toggle-HotCorners.ps1")]
    for part in hot_code:
        assert not re.search(
            r"(?i)\b(?:New-Service|sc(?:\.exe)?\s+(?:create|config))\b"
            r"|-(?:UserId|User)\s+['\"]?(?:NT AUTHORITY\\)?SYSTEM\b"
            r"|S-1-5-18|-LogonType\s+(?:ServiceAccount|Password|S4U|InteractiveOrPassword)\b",
            part,
        ), "Hot corners must not run as SYSTEM or as a service"
    runtime = code_of(PAYLOAD / "hotcorners" / "hotcorners.py")
    has(runtime, r"session_id\(\)\s*==\s*0")
