# Win11 macOS-Edition PowerShell Profile
# Loads Oh My Posh with the bundled macOS-inspired theme when installed.

$ompTheme = 'C:\Win11MacOS\assets\configs\terminal\oh-my-posh-macos.omp.json'
if ((Get-Command oh-my-posh -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $ompTheme)) {
    oh-my-posh init pwsh --config $ompTheme | Invoke-Expression
}

if (Get-Module -ListAvailable -Name PSReadLine) {
    Import-Module PSReadLine -ErrorAction SilentlyContinue
    try {
        Set-PSReadLineOption -EditMode Windows -BellStyle None
        Set-PSReadLineOption -PredictionSource History -ErrorAction SilentlyContinue
        Set-PSReadLineKeyHandler -Key UpArrow -Function HistorySearchBackward
        Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward
    } catch {
        # Ignore on older PSReadLine versions bundled with Windows PowerShell 5.1
    }
}
