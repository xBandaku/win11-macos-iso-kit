"""Checks for writable registry restoration and removal of forced ImageGlass defaults.

UserChoice scanning rule
------------------------
The literal identifiers '--ig-set-default-viewer' and
'Clear-XImageGlassUserChoice' are forbidden anywhere in every text file under
iso-overlay, including comments.

The overlay may mention UserChoice or UserChoiceLatest only once: in the exact
loop in Restore-XDesktopExtras (scripts/lib/Extras.psm1) that matches an old
ImageGlass snapshot record, writes a log message, and continues without saving
that record. The allowance covers the whole record lookup and discarding branch,
is restricted to that file and function, and permits only whitespace differences
in indentation. Every other UserChoice mention, including comments, fails.
Any write or removal through the recorded UserChoice path also fails, and the
generic registry restore is checked separately with old UserChoice snapshots.

The underlying mutation scanner also follows simple variable assignments as
aliases and detects direct and indirect writes and removals.
"""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

from ps_harness import EXTRA_STATE, STATE_MOCKS, extra, run_ps
from test_desktop_extras import ROOT, SCRIPTS, logical_lines, read, rel, split_comments

OVERLAY = ROOT / "iso-overlay"
PS_EXT = {".ps1", ".psm1", ".psd1"}


def overlay_text_files(powershell_only=False):
    result = []
    for path in sorted(OVERLAY.rglob("*")):
        if not path.is_file():
            continue
        suffix = path.suffix.lower()
        if powershell_only:
            if suffix in PS_EXT:
                result.append((path, read(path)))
            continue
        if suffix in {".png", ".ico", ".wav", ".jpg", ".jpeg", ".zip", ".exe", ".dll"}:
            continue
        try:
            text = read(path)
        except UnicodeDecodeError:
            continue
        result.append((path, text))
    assert result, "No overlay files found"
    return result


def functions_in(code: str):
    """Return (name, start, end) for PowerShell function definitions."""
    result = []
    for m in re.finditer(r"(?im)^\s*(?:function|filter)\s+([\w-]+)", code):
        opening = code.find("{", m.end())
        if opening < 0:
            continue
        depth = 0
        quote = None
        for i in range(opening, len(code)):
            c = code[i]
            if quote:
                if c == quote:
                    quote = None
                continue
            if c in "'\"":
                quote = c
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    result.append((m.group(1), m.start(), i + 1))
                    break
    return result


def scoped_functions(code: str):
    functions = functions_in(code)
    funcs = {name.lower(): code[a:b] for name, a, b in reversed(functions)}
    scopes = []
    outer = list(code)
    previous_end = -1
    for name, a, b in sorted(functions, key=lambda x: x[1]):
        if a < previous_end:
            continue
        scopes.append((a, code[a:b]))
        for i in range(a, b):
            if outer[i] != "\n":
                outer[i] = " "
        previous_end = b
    scopes.append((0, "".join(outer)))
    return funcs, sorted(scopes)


VAR = r"\$(?:(?:script|local|global|private):)?[A-Za-z_]\w*"
GET_ITEM = re.compile(r"(?i)(?<![\w-])(?:Get-Item|gi)\b(?![\w-])")
WRITABLE = re.compile(
    r"(?i)\.(?:CreateSubKey\s*\(|OpenSubKey\s*\([^\n]*,\s*(?:"
    r"\$true|1|\[(?:Microsoft\.Win32\.)?RegistryKeyPermissionCheck\]::ReadWriteSubTree"
    r"|\[(?:System\.)?Security\.AccessControl\.RegistryRights\]::\w*Write\w*)\s*\))"
)


def occurrences(var: str, text: str) -> bool:
    return re.search(re.escape(var) + r"(?![\w:])", text, re.I) is not None


def readonly_delete_violations(text: str, name: str) -> list[str]:
    code, _ = split_comments(text, ".ps1")
    errors = []
    _, scopes = scoped_functions(code)
    for base, scope in scopes:
        readonly: dict[str, str] = {}
        for m in re.finditer(r"[^\n;]+", scope):
            statement = m.group(0)
            assignment = re.search(r"(?i)(" + VAR + r")\s*=(?!=)\s*(.*)", statement)
            if assignment:
                var, rhs = assignment.group(1).lower(), assignment.group(2)
                if GET_ITEM.search(rhs) and not WRITABLE.search(rhs):
                    readonly[var] = f"{var} from Get-Item at line {code.count(chr(10), 0, base + m.start()) + 1}"
                elif WRITABLE.search(rhs):
                    readonly.pop(var, None)
                else:
                    alias = re.fullmatch(r"\s*\(?\s*(" + VAR + r")\s*\)?\s*", rhs)
                    if alias and alias.group(1).lower() in readonly:
                        readonly[var] = readonly[alias.group(1).lower()]
                    else:
                        readonly.pop(var, None)

            for deletion in re.finditer(r"(?i)\.\s*DeleteValue\s*\(", statement):
                receiver = statement[:deletion.start()].rstrip()
                direct = re.search(r"(" + VAR + r")\s*$", receiver)
                origin = None
                if direct:
                    origin = readonly.get(direct.group(1).lower())
                elif receiver.endswith(")"):
                    if GET_ITEM.search(receiver) and not WRITABLE.search(receiver):
                        origin = "inline Get-Item"
                if origin:
                    offset = base + m.start()
                    line = code.count("\n", 0, offset) + 1
                    errors.append(
                        f"{name}:{line}: DeleteValue on a read-only registry key ({origin}); "
                        f"use Remove-ItemProperty or OpenSubKey(..., $true): {statement.strip()}"
                    )

        for line, command in logical_lines(scope):
            if GET_ITEM.search(command) and re.search(r"(?i)\|\s*(?:ForEach-Object|%)\b.*\$_\s*\.\s*DeleteValue", command):
                errors.append(
                    f"{name}:{code.count(chr(10), 0, base) + line}: piped Get-Item key used with DeleteValue: {command.strip()}"
                )
    return list(dict.fromkeys(errors))


def registry_function(path: Path, name: str) -> tuple[str, int]:
    code, _ = split_comments(read(path), path.suffix)
    for found, a, b in functions_in(code):
        if found.lower() == name.lower():
            return code[a:b], code.count("\n", 0, a) + 1
    raise AssertionError(f"{rel(path)}: missing function {name}")


def test_overlay_registry_value_removal_uses_writable_keys():
    errors = []
    for path, text in overlay_text_files(powershell_only=True):
        errors.extend(readonly_delete_violations(text, rel(path)))

    for path, name in [
        (SCRIPTS / "lib" / "Common.psm1", "Restore-RegistryValueFromSnapshot"),
        (SCRIPTS / "Uninstall-MacOSTheme.ps1", "Remove-ThemeObject"),
    ]:
        body, line = registry_function(path, name)
        # Follow a shared removal helper only when its implementation itself
        # removes values through Remove-ItemProperty or a writable key.
        helpers = re.findall(r"\bRemove-WinMacOSRegistryValue\b", body)
        delegated = False
        if helpers:
            helper, _ = registry_function(SCRIPTS / "lib" / "Common.psm1", "Remove-WinMacOSRegistryValue")
            delegated = bool(re.search(r"(?i)\bRemove-ItemProperty\b", helper) or WRITABLE.search(helper))
        if not delegated and not re.search(r"(?i)\bRemove-ItemProperty\b", body) and not WRITABLE.search(body):
            bad = re.search(r"(?i)\.DeleteValue\s*\(", body)
            at = line + body.count("\n", 0, bad.start()) if bad else line
            errors.append(
                f"{rel(path)}:{at}: {name} neither uses Remove-ItemProperty nor opens a writable registry key"
            )
    assert not errors, "\n".join(errors)


@pytest.mark.parametrize("text", [
    "$key = Get-Item -LiteralPath $Path\n$key.DeleteValue('x')",
    "$key = Get-Item $Path\n$alias = $key\n$alias.DeleteValue('x')",
    "(Get-Item -LiteralPath $Path).DeleteValue('x')",
    "Get-Item $Path | ForEach-Object { $_.DeleteValue('x') }",
])
def test_readonly_registry_scanner_rejects_get_item_deletes(text):
    assert readonly_delete_violations(text, "fixture.ps1")


@pytest.mark.parametrize("text", [
    "Remove-ItemProperty -LiteralPath $Path -Name 'x' -ErrorAction Stop",
    "$key = $hive.OpenSubKey($sub, $true)\n$key.DeleteValue('x')",
])
def test_readonly_registry_scanner_allows_writable_removal(text):
    assert readonly_delete_violations(text, "fixture.ps1") == []


USERCHOICE = re.compile(r"(?i)UserChoice(?:Latest)?")
FORBIDDEN = re.compile(r"(?i)--ig-set-default-viewer|Clear-XImageGlassUserChoice")
WRITE = re.compile(
    r"(?i)(?<![\w-])(?:"
    r"Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Clear-ItemProperty|"
    r"Set-Item|New-Item|Remove-Item|Clear-Item|Rename-Item|Copy-Item|Move-Item|"
    r"Write-XValue|Set-XValue|Remove-ThemeObject|"
    r"ri|rm|del|erase|rd|sp|si|ni|rp"
    r")(?![\w-])"
    r"|\.(?:SetValue|DeleteValue|DeleteSubKey|DeleteSubKeyTree|CreateSubKey)\s*\("
    r"|\breg(?:\.exe)?\s+(?:add|delete|copy|import|restore)\b"
    r"|\bwinreg\.(?:SetValue\w*|Delete\w*|CreateKey\w*)"
)
READ_ONLY_HELPERS = {
    "save-xregistrytree", "save-xvalue", "save-ximageextension",
    "read-xtree", "read-xvalue", "test-xallowedrestore", "assert-xallowedrestore",
}


def userchoice_violations(text: str, suffix: str, name: str, overlay_functions=None) -> list[tuple[int, str]]:
    errors = []
    for lineno, line in enumerate(text.splitlines(), 1):
        for m in FORBIDDEN.finditer(line):
            errors.append((lineno, f"{name}:{lineno}: forbidden identifier {m.group(0)}: {line.strip()}"))

    code, _ = split_comments(text, suffix)
    code = FORBIDDEN.sub(lambda m: " " * len(m.group(0)), code)
    funcs = overlay_functions or {}
    mutating_helpers = set()
    for helper, body in funcs.items():
        if helper in READ_ONLY_HELPERS:
            continue
        if re.match(r"(?i)(?:write|set|remove|clear|delete|update|reset|restore|new|add)-", helper):
            inner = re.sub(r"(?im)^\s*function\s+[\w-]+", "", body)
            if WRITE.search(inner):
                mutating_helpers.add(helper)

    if suffix in PS_EXT:
        _, scopes = scoped_functions(code)
    else:
        scopes = [(0, code)]

    seen_lines = set()
    for base, scope in scopes:
        aliases: set[str] = set()
        for m in re.finditer(r"[^\n;]+", scope):
            statement = m.group(0)
            if not statement.strip():
                continue
            lineno = code.count("\n", 0, base + m.start()) + 1
            direct = USERCHOICE.search(statement) is not None
            referenced = direct or any(occurrences(v, statement) for v in aliases)

            violation = False
            if referenced and not re.match(r"\s*function\s+", statement, re.I):
                violation = bool(WRITE.search(statement) or WRITABLE.search(statement))
                if not violation:
                    violation = any(
                        re.search(r"(?i)(?<![\w-])" + re.escape(helper) + r"(?![\w-])", statement)
                        for helper in mutating_helpers
                    )
            if suffix == ".reg" and direct and re.match(r"\s*\[", statement):
                violation = True

            if violation and lineno not in seen_lines:
                errors.append((lineno, f"{name}:{lineno}: writes or removes protected UserChoice path: {statement.strip()}"))
                seen_lines.add(lineno)

            assignment = re.match(r"\s*(" + VAR + r")\s*(\+?=)\s*(.*)", statement)
            if assignment:
                var, operator, rhs = assignment.groups()
                path_expression = USERCHOICE.search(rhs) is not None or any(
                    occurrences(v, rhs) for v in aliases
                )
                constructors = re.match(
                    r"""\s*(?:\[[\w.]+\])?\s*(?:["']|\$|\(?Join-Path\b|\[(?:System\.)?IO\.Path\]::Combine)""",
                    rhs, re.I,
                )
                read_call = re.search(r"(?i)\b(?:Read|Get|Save|Test|Assert)-[\w-]+", rhs)
                guard = re.search(r"(?i)\s-(?:match|notmatch|like|notlike|eq|ne|contains|in)\s", rhs)
                lookup = re.search(r"@\(", rhs)
                if (path_expression and constructors and not read_call and not guard
                        and not lookup and not WRITE.search(rhs) and not WRITABLE.search(rhs)):
                    aliases.add(var.lower())
                elif WRITABLE.search(rhs) and path_expression:
                    # Opening a writable handle is itself a possible mutation;
                    # subsequent value writes through that handle are forbidden.
                    aliases.add(var.lower())
                elif operator != "+=":
                    aliases.discard(var.lower())

            foreach = re.match(r"\s*foreach\s*\(\s*(" + VAR + r")\s+in\s+(.*)", statement, re.I)
            if foreach and USERCHOICE.search(foreach.group(2)):
                aliases.add(foreach.group(1).lower())

    return sorted(errors, key=lambda e: e[0])



OBSOLETE_SNAPSHOT_FILE = rel(SCRIPTS / "lib" / "Extras.psm1")
OBSOLETE_SNAPSHOT_BLOCK = ("$obsoleteTarget = [string](Get-XP $e 'Target' '')", "if ([string](Get-XP $e 'Group' '') -eq 'imageglass' -and", "$obsoleteTarget -match '^HKCU\\\\Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Explorer\\\\FileExts\\\\\\.(jpg|jpeg|png|gif|bmp|webp|tif|tiff|heic|avif)\\\\UserChoice(Latest)?$') {", 'Write-XLog -Message "Discarding obsolete default-app snapshot for $obsoleteTarget; leaving the current Windows setting unchanged." -Level \'WARN\'', 'continue', '}')


def strict_userchoice_violations(text: str, suffix: str, name: str, overlay_functions=None) -> list[tuple[int, str]]:
    """Allow only the exact obsolete-snapshot discard block, once, in Extras.psm1."""
    errors = userchoice_violations(text, suffix, name, overlay_functions)
    lines = text.splitlines()
    expected = OBSOLETE_SNAPSHOT_BLOCK
    allowed = set()
    if name == OBSOLETE_SNAPSHOT_FILE and suffix == ".psm1":
        code, _ = split_comments(text, suffix)
        ranges = [
            (code.count(chr(10), 0, a) + 1, code.count(chr(10), 0, b) + 1)
            for fn, a, b in functions_in(code)
            if fn.lower() == "restore-xdesktopextras"
        ]
        size = len(expected)
        matches = []
        for i in range(len(lines) - size + 1):
            if tuple(line.strip() for line in lines[i:i + size]) == expected:
                if any(a <= i + 1 and i + size <= b for a, b in ranges):
                    matches.append(i)
        for i in matches[:1]:
            for j in range(i, i + size):
                if USERCHOICE.search(lines[j]):
                    allowed.add(j + 1)

    reported = {line for line, _ in errors}
    for lineno, line in enumerate(lines, 1):
        if USERCHOICE.search(FORBIDDEN.sub("", line)) and lineno not in allowed and lineno not in reported:
            errors.append((
                lineno,
                f"{name}:{lineno}: UserChoice reference outside the allowed obsolete-snapshot discard block: {line.strip()}",
            ))
    return sorted(errors, key=lambda e: e[0])


def test_overlay_does_not_force_imageglass_or_modify_userchoice():
    files = overlay_text_files()
    funcs = {}
    for path, text in files:
        if path.suffix.lower() in PS_EXT:
            code, _ = split_comments(text, path.suffix)
            found, _ = scoped_functions(code)
            funcs.update(found)
    errors = []
    for path, text in files:
        errors.extend(
            message for _, message in
            strict_userchoice_violations(text, path.suffix.lower(), rel(path), funcs)
        )
    assert not errors, "\n".join(errors)


@pytest.mark.parametrize("text", [
    "ImageGlass.exe --ig-set-default-viewer .png",
    "Clear-XImageGlassUserChoice -Path $target",
    r"Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.png\UserChoice' -Name ProgId -Value X",
    '$p = "$base\\UserChoice"\n$q = $p\nRemove-Item -LiteralPath $q',
    r'$key = $hive.OpenSubKey("$base\UserChoiceLatest", $true)',
])
def test_userchoice_scanner_rejects_forced_defaults_and_mutations(text):
    assert userchoice_violations(text, ".ps1", "fixture.ps1")


def test_userchoice_scanner_allows_read_only_references():
    text = r'''
# UserChoice is never changed here.
Save-XRegistryTree -Path "$fileExt\UserChoice" -Group 'imageglass'
$allowed = @(
 "$base\UserChoice",
 "$base\UserChoiceLatest"
)
$p = "$base\UserChoice"
Read-XTree -Path $p
if ($target -match '\\UserChoice(Latest)?$') {
    return
}
'''
    assert userchoice_violations(text, ".ps1", "fixture.ps1") == []


def obsolete_snapshot_fixture(function="Restore-XDesktopExtras", extra_statement=None):
    body = list(OBSOLETE_SNAPSHOT_BLOCK)
    if extra_statement:
        body.insert(-2, extra_statement)
    return "function " + function + " {\n" + "\n".join("    " + line for line in body) + "\n}\n"


def test_strict_userchoice_scan_allows_only_obsolete_snapshot_discard():
    text = obsolete_snapshot_fixture()
    assert strict_userchoice_violations(text, ".psm1", OBSOLETE_SNAPSHOT_FILE) == []


@pytest.mark.parametrize("variant", [
    "write-inside",
    "remove-inside",
    "remove-with-other-api",
    "changed-condition",
    "other-function",
    "other-file",
    "duplicate",
    "read-only-elsewhere",
])
def test_strict_userchoice_scan_rejects_changes_and_other_references(variant):
    text = obsolete_snapshot_fixture()
    name = OBSOLETE_SNAPSHOT_FILE
    if variant == "write-inside":
        text = obsolete_snapshot_fixture(extra_statement="Set-ItemProperty -LiteralPath $obsoleteTarget -Name ProgId -Value X")
    elif variant == "remove-inside":
        text = obsolete_snapshot_fixture(extra_statement="Remove-Item -LiteralPath $obsoleteTarget -Recurse")
    elif variant == "remove-with-other-api":
        text = obsolete_snapshot_fixture(extra_statement="[Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($obsoleteTarget)")
    elif variant == "changed-condition":
        text = text.replace("-eq 'imageglass'", "-ne 'imageglass'")
    elif variant == "other-function":
        text = obsolete_snapshot_fixture(function="Other-Function")
    elif variant == "other-file":
        name = "iso-overlay/other.psm1"
    elif variant == "duplicate":
        text = text[:-2] + "\n".join(OBSOLETE_SNAPSHOT_BLOCK) + "\n}\n"
    elif variant == "read-only-elsewhere":
        text += 'Get-ItemProperty -LiteralPath "HKCU:\\Software\\Test\\UserChoice"\n'
    assert strict_userchoice_violations(text, ".psm1", name), variant


def test_registry_restore_never_changes_userchoice(tmp_path):
    functions = list(EXTRA_STATE) + extra("ConvertTo-XComparable", "Restore-XRegistryTree")
    extras = read(SCRIPTS / "lib" / "Extras.psm1")
    # Load the old helper only while it exists, to observe the current behavior.
    if re.search(r"(?im)^function\s+Clear-XImageGlassUserChoice\b", extras):
        functions += extra("Clear-XImageGlassUserChoice")
    mocks = r'''
$script:Changes = New-Object System.Collections.ArrayList
function Read-XTree {
 param([string]$Path)
 return [PSCustomObject]@{Existed=$true;Nodes=@([PSCustomObject]@{
   Relative='';Values=@([PSCustomObject]@{Name='ProgId';Data=$script:Choice})
 })}
}
function Get-XHive {
 param([string]$Path)
 $key=[PSCustomObject]@{}
 $key | Add-Member ScriptMethod DeleteSubKeyTree { param($a,$b) [void]$script:Changes.Add("delete $a") }
 $key | Add-Member ScriptMethod DeleteSubKey { param($a,$b) [void]$script:Changes.Add("delete $a") }
 $key | Add-Member ScriptMethod DeleteValue { param($a,$b) [void]$script:Changes.Add("delete value $a") }
 $key | Add-Member ScriptMethod CreateSubKey { param($a) [void]$script:Changes.Add("create $a"); return $this }
 $key | Add-Member ScriptMethod OpenSubKey { param($a,$b) return $this }
 $key | Add-Member ScriptMethod Dispose { }
 $i=$Path.IndexOf('\')
 return [PSCustomObject]@{Hive=$key;Sub=$Path.Substring($i+1);Path=$Path}
}
foreach ($suffix in @('UserChoice','UserChoiceLatest')) {
 foreach ($choice in @('ImageGlass','ImageGlass.AssocFile.PNG','MSPaint')) {
  $script:Choice=$choice
  $target="HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.png\$suffix"
  $entry=[PSCustomObject]@{Target=$target;Existed=$false;Nodes=@();Group='imageglass'}
  foreach ($uninstall in @($false,$true)) {
   $script:Changes.Clear()
   try {
     Restore-XRegistryTree -Entry $entry -ForUninstall:$uninstall
   } catch {
     # Rejecting an old snapshot is acceptable if no registry change occurs.
   }
   Check ($script:Changes.Count -eq 0) "Restoring $target changed UserChoice ($choice): $($script:Changes -join ', ')"
  }
 }
}
'''
    run_ps(tmp_path, functions, STATE_MOCKS + mocks)


def test_kit_json_version_is_1_1_0():
    path = OVERLAY / "sources" / "$OEM$" / "$1" / "Win11MacOS" / "kit.json"
    assert path.is_file(), f"Missing kit manifest: {path}"
    text = read(path)
    doc = json.loads(text)
    lines = [
        f"{rel(path)}:{i}: {line.strip()}"
        for i, line in enumerate(text.splitlines(), 1)
        if re.search(r'"version"\s*:', line)
    ]
    assert doc.get("version") == "1.1.0", \
        "Expected kit.json version 1.1.0; " + ("; ".join(lines) or f"{rel(path)}: version is missing")
