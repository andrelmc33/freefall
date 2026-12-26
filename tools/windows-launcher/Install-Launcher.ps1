# Copies the launcher next to a Freefall folder (bin\ and brain\) and makes a
# Desktop and a Start menu shortcut for the current user. No admin needed
# when the folder is writable (a local build, not C:\Program Files\Freefall).
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Root,
    [string]$Name = 'Freefall (agir)',
    [switch]$NoDesktop
)
$ErrorActionPreference = 'Stop'
# Absolute: WScript.Shell resolves a relative shortcut target against the
# process directory, not PowerShell's location.
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath
foreach ($need in 'bin\freefall-windows.exe', 'brain\python\python.exe') {
    if (-not (Test-Path -LiteralPath (Join-Path $Root $need) -PathType Leaf)) { throw "No $need under $Root" }
}
$here = Split-Path -Parent $PSCommandPath
foreach ($f in 'Freefall-Launcher.ps1', 'Freefall-Launcher.cmd') {
    Copy-Item -LiteralPath (Join-Path $here $f) -Destination (Join-Path $Root $f) -Force
}
$target = Join-Path $Root 'Freefall-Launcher.cmd'
$folders = @([Environment]::GetFolderPath('Programs'))
if (-not $NoDesktop) { $folders += [Environment]::GetFolderPath('Desktop') }
$shell = New-Object -ComObject WScript.Shell
foreach ($folder in $folders) {
    $link = $shell.CreateShortcut((Join-Path $folder "$Name.lnk"))
    $link.TargetPath = $target
    $link.WorkingDirectory = $Root
    $link.Description = 'Freefall: age dentro de um aplicativo (Background, Private mode)'
    $link.Save()
    Write-Host "shortcut: $(Join-Path $folder "$Name.lnk")"
}
