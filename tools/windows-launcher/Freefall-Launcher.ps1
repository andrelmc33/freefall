# Freefall launcher for Windows: asks which app and which task, then runs
# freefall-windows in Background mode bound to that app (Private mode).
#
# The stock Start menu entry (freefall.cmd) only plans tasks (dry-run). This
# one acts, but only inside the app you pick: the pointer never moves, and
# only that app's windows are shared with the model.
#
# Works in Windows PowerShell 5.1 and PowerShell 7. Keep this file UTF-8 with
# a BOM, or 5.1 misreads the accents.
[CmdletBinding()]
param(
    # Folder that holds bin\freefall-windows.exe and brain\python\python.exe.
    # Default: FREEFALL_ROOT, else the folder this script is in.
    [string]$Root,
    # Seconds the client waits for one task (the client's own default is 30).
    [ValidateRange(10, 600)][int]$Seconds = 180,
    # Bind to this app and skip the question (the executable name, e.g. notepad).
    [string]$App,
    # Run this one task and exit with the client's exit status.
    [string]$Task,
    # Only plan: show what the agent would do, post nothing.
    [switch]$DryRun,
    # Leave the app where it is instead of bringing it to the front before a task.
    [switch]$NoFocus,
    # Print the apps that could be picked and exit.
    [switch]$ListApps
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = if ($env:FREEFALL_ROOT) { $env:FREEFALL_ROOT } else { $PSScriptRoot } }
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# Apps the client refuses as a Private mode target (clients/windows/README.md),
# and shells that host this launcher.
$Refused = @('WindowsTerminal', 'ApplicationFrameHost')
$Hidden = $Refused + @('TextInputHost', 'explorer', 'cmd', 'powershell', 'pwsh',
    'conhost', 'OpenConsole', 'freefall-windows', 'python')

Add-Type -Namespace Freefall -Name Win -MemberDefinition @"
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern IntPtr GetTopWindow(IntPtr h);
[DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowExW(IntPtr parent, IntPtr after, string cls, string title);
[DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
"@
# The window in front when the launcher started: its own, where the client's
# questions are answered.
$Self = [Freefall.Win]::GetForegroundWindow()


# The titled, visible top-level windows from the top of the Z-order down, each
# with the app that owns it. The client binds --private NAME to the topmost
# window of that app, so the launcher lists and raises windows the same way.
# A Store app's frame belongs to ApplicationFrameHost; the app is the owner of
# the CoreWindow inside it.
function Get-AppWindows {
    $names = @{}
    $sb = New-Object System.Text.StringBuilder 512
    $h = [Freefall.Win]::GetTopWindow([IntPtr]::Zero)
    $guard = 0
    while ($h -ne [IntPtr]::Zero -and $guard -lt 5000) {
        $guard++
        $cur = $h
        $h = [Freefall.Win]::GetWindow($cur, 2)
        if (-not [Freefall.Win]::IsWindowVisible($cur)) { continue }
        [void]$sb.Clear()
        if ([Freefall.Win]::GetWindowTextW($cur, $sb, 512) -le 0) { continue }
        $title = $sb.ToString()
        [void]$sb.Clear()
        [void][Freefall.Win]::GetClassNameW($cur, $sb, 512)
        $owner = $cur
        if ($sb.ToString() -eq 'ApplicationFrameWindow') {
            $core = [Freefall.Win]::FindWindowExW($cur, [IntPtr]::Zero, 'Windows.UI.Core.CoreWindow', $null)
            if ($core -eq [IntPtr]::Zero) { continue }
            $owner = $core
        }
        $procId = [uint32]0
        [void][Freefall.Win]::GetWindowThreadProcessId($owner, [ref]$procId)
        if ($procId -eq 0) { continue }
        if (-not $names.ContainsKey($procId)) {
            $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
            $names[$procId] = if ($p) { $p.ProcessName } else { '' }
        }
        if (-not $names[$procId]) { continue }
        [pscustomobject]@{ Name = $names[$procId]; Title = $title; Handle = $cur }
    }
}

function Get-PickableApp {
    $seen = @{}
    foreach ($w in @(Get-AppWindows)) {
        if ($Hidden -contains $w.Name -or $seen.ContainsKey($w.Name)) { continue }
        $seen[$w.Name] = $true
        $title = $w.Title
        if ($title.Length -gt 60) { $title = $title.Substring(0, 57) + '...' }
        [pscustomobject]@{ Name = $w.Name; Title = $title }
    }
}

# The topmost window of the app, or Zero.
function Get-AppWindow([string]$app) {
    foreach ($w in @(Get-AppWindows)) { if ($w.Name -eq $app) { return $w.Handle } }
    return [IntPtr]::Zero
}

# Background mode refuses a click on a point another window covers
# (off_target_window), so the app is brought to the front before each task.
# Windows only lets the foreground process do that; a tap of an unassigned
# key (0xE8, which no app reads) is the usual way around it for a launcher
# the user is typing into.
function Set-Front([IntPtr]$h) {
    if ($h -eq [IntPtr]::Zero) { return $false }
    if ([Freefall.Win]::IsIconic($h)) { [void][Freefall.Win]::ShowWindow($h, 9) }
    if ([Freefall.Win]::GetForegroundWindow() -eq $h) { return $true }
    [void][Freefall.Win]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 150
    if ([Freefall.Win]::GetForegroundWindow() -eq $h) { return $true }
    [Freefall.Win]::keybd_event(0xE8, 0, 0, [UIntPtr]::Zero)
    [Freefall.Win]::keybd_event(0xE8, 0, 2, [UIntPtr]::Zero)
    [void][Freefall.Win]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 400
    return ([Freefall.Win]::GetForegroundWindow() -eq $h)
}

# The first loopback port from 8765 that nothing listens on. A brain another
# Freefall started (the Start menu entry) serves only that Freefall, so this
# launcher never shares a port: its client starts its own brain on a free one.
function Get-FreePort {
    $used = @{}
    try {
        foreach ($l in [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            $used[$l.Port] = $true
        }
    } catch { }
    foreach ($p in 8765..8795) { if (-not $used.ContainsKey($p)) { return $p } }
    throw 'Nenhuma porta livre entre 8765 e 8795.'
}

function Test-AppName([string]$name) {
    if ($name -notmatch '^[A-Za-z0-9_.+ -]{1,64}$' -or $name.StartsWith('-')) {
        Write-Host '  Nome inválido: use o nome do executável, sem caminho (ex.: notepad).' -ForegroundColor Yellow
        return $false
    }
    if ($Refused -contains ($name -replace '\.exe$', '')) {
        Write-Host "  O Freefall recusa '$name' como alvo. Para apps da Store use o próprio executável (Notepad, CalculatorApp); para um terminal, abra-o em janela própria." -ForegroundColor Yellow
        return $false
    }
    return $true
}

function Read-App {
    while ($true) {
        $apps = @(Get-PickableApp)
        Write-Host ''
        Write-Host 'Em qual aplicativo o Freefall deve agir?' -ForegroundColor Cyan
        for ($i = 0; $i -lt $apps.Count; $i++) {
            Write-Host ('  {0,2}. {1,-22} {2}' -f ($i + 1), $apps[$i].Name, $apps[$i].Title)
        }
        if ($apps.Count -eq 0) { Write-Host '  (nenhuma janela encontrada; digite o nome do executável)' }
        $answer = Read-Host 'Número, nome do executável, ou Enter para atualizar a lista (sair = fechar)'
        if ($null -eq $answer) { return $null }
        $answer = $answer.Trim()
        if ($answer -eq '') { continue }
        if ($answer -in @('sair', ':sair', 'exit', 'quit')) { return $null }
        $n = 0
        if ([int]::TryParse($answer, [ref]$n)) {
            if ($n -ge 1 -and $n -le $apps.Count) { return $apps[$n - 1].Name }
            Write-Host '  Número fora da lista.' -ForegroundColor Yellow
            continue
        }
        $name = $answer -replace '\.exe$', ''
        if (Test-AppName $name) { return $name }
    }
}

function Write-Outcome($result) {
    if ($result.Stopped) { Write-Host 'Interrompido por você (Esc duas vezes).' -ForegroundColor Yellow; return }
    switch ($result.Code) {
        0 { Write-Host 'Concluído.' -ForegroundColor Green }
        1 { Write-Host 'A tarefa parou antes de terminar (veja o motivo acima).' -ForegroundColor Yellow }
        2 { Write-Host 'Argumento inválido (veja acima).' -ForegroundColor Yellow }
        3 { Write-Host 'Outro Freefall está usando este cérebro. Feche a janela "Freefall brain" e tente de novo.' -ForegroundColor Yellow }
        default { Write-Host "O cliente saiu com o código $($result.Code)." -ForegroundColor Yellow }
    }
}

function Invoke-Task([string]$exe, [string]$app, [string]$text, [bool]$plan) {
    # A double quote inside an argument is not passed reliably to a native
    # program by Windows PowerShell 5.1, so the task carries single quotes.
    $text = $text -replace '"', "'"

    # Legacy argument passing (5.1) quotes an argument with a space without
    # doubling a trailing backslash, which would escape the closing quote.
    if ($PSNativeCommandArgumentPassing -notin 'Windows', 'Standard' -and $text -match '\s') {
        $text = $text -replace '(\\+)$', '$1$1'
    }
    $port = Get-FreePort
    $mode = if ($plan) { 'dry-run' } else { 'background' }
    $cmdArgs = @('--brain', "ws://127.0.0.1:$port/v1/session", '--mode', $mode, '--private', $app,
        '--seconds', "$Seconds", '--text', $text)
    # A confirmation is asked in this window and only the two digits it shows
    # allow it; nothing here answers for the user.
    if (-not $plan) { $cmdArgs += @('--confirm', 'ask') }

    $front = $false
    $prev = [IntPtr]::Zero
    # This window, for the client's questions: the one in front when the
    # launcher started ($Self, taken at the top of the script).
    $self = $script:Self
    if (-not $plan -and -not $NoFocus) {
        # The client asks for consent in this window the first time (no
        # --yes here: that answer is the user's). The app stays behind for
        # that run, so the Enter goes to the question and not to the app.
        $consent = Join-Path $env:USERPROFILE '.freefall\client-consent.json'
        if (-not (Test-Path -LiteralPath $consent)) {
            Write-Host '  Primeira execução: o Freefall vai pedir sua confirmação aqui nesta janela (Enter aceita). Desta vez o aplicativo não é trazido para a frente.' -ForegroundColor Yellow
        } else {
            $prev = [Freefall.Win]::GetForegroundWindow()
            $front = Set-Front (Get-AppWindow $app)
            if (-not $front) { Write-Host "  Aviso: não consegui trazer '$app' para a frente; cliques podem ser recusados se outra janela o cobrir." -ForegroundColor Yellow }
        }
    }
    Write-Host ''
    # Out-Host: the client's lines go to the screen, not into this function's result.
    $stopped = $false
    # The client's stderr is read too: its confirmation question comes there,
    # and this window (behind the app by now) comes forward for it, then the
    # app again once it is answered. A native stderr line arrives as an error
    # record (hence Continue); its text is the exception's message, since an
    # empty one prints as a type name in Windows PowerShell 5.1.
    $ErrorActionPreference = 'Continue'
    $asking = $false
    & $exe @cmdArgs 2>&1 | ForEach-Object {
        # Only stderr carries a question: the model's own words (say: lines,
        # on stdout) can never pass for one.
        $fromErr = $_ -is [System.Management.Automation.ErrorRecord]
        $line = if ($fromErr) { "$($_.Exception.Message)" } else { "$_" }
        if ($line -like 'stopped: Esc*') { $stopped = $true }
        if ($fromErr -and $line -like 'Freefall asks before it goes on:*') {
            $asking = $true
            Write-Host $line -ForegroundColor Yellow
        } elseif ($fromErr -and $asking -and $line -like 'Type * and Enter to allow it*') {
            # All of the question first, then the window: nothing typed can
            # reach this window before the question is on screen.
            Write-Host $line -ForegroundColor Yellow
            if ($self -ne [IntPtr]::Zero) { [void](Set-Front $self) }
            try { [Console]::Beep(880, 150) } catch { }
        } elseif ($fromErr -and $line -like '*Press Enter to accept*') {
            # The recipients question: Enter alone accepts it, so this window
            # is not pulled under the user's hands; they come to it.
            Write-Host $line -ForegroundColor Yellow
            try { [Console]::Beep(880, 150) } catch { }
        } else {
            if ($fromErr -and $asking -and $line -match '^(allowed|refused|.*: refused)$') {
                $asking = $false
                if ($front) { [void](Set-Front (Get-AppWindow $app)) }
            }
            $line
        }
    } | Out-Host
    $code = $LASTEXITCODE
    if ($front -and $prev -ne [IntPtr]::Zero) { [void](Set-Front $prev) }
    return [pscustomobject]@{ Code = $code; Stopped = $stopped }
}

$exe = Join-Path $Root 'bin\freefall-windows.exe'
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
    Write-Host "Não encontrei $exe. Defina FREEFALL_ROOT ou passe -Root com a pasta do Freefall." -ForegroundColor Red
    exit 2
}
# The client starts its own brain from here; without it every task would end
# at "cannot reach the brain", since the port picked is one nothing listens on.
if (-not (Test-Path -LiteralPath (Join-Path $Root 'brain\python\python.exe') -PathType Leaf)) {
    Write-Host "Não encontrei o cérebro em $Root\brain\python\python.exe. O lançador precisa da pasta completa do Freefall (bin\ e brain\)." -ForegroundColor Red
    exit 2
}

if ($ListApps) { Get-PickableApp | ForEach-Object { "{0}`t{1}" -f $_.Name, $_.Title }; exit 0 }

if ($App) {
    $App = $App -replace '\.exe$', ''
    if (-not (Test-AppName $App)) { exit 2 }
}

if ($Task) {
    if (-not $App) { Write-Host 'Use -App junto com -Task.' -ForegroundColor Red; exit 2 }
    if (-not $Task.Trim()) { Write-Host 'A tarefa está vazia.' -ForegroundColor Red; exit 2 }
    $result = Invoke-Task $exe $App $Task.Trim() ([bool]$DryRun)
    Write-Outcome $result
    exit $result.Code
}

try { $Host.UI.RawUI.WindowTitle = 'Freefall' } catch { }
Write-Host 'Freefall para Windows (lançador)' -ForegroundColor Cyan
Write-Host 'Ele age SOMENTE dentro do aplicativo escolhido, sem mover o ponteiro.'
Write-Host 'Apenas as janelas desse aplicativo são enviadas ao modelo. Esc duas vezes interrompe tudo.'
Write-Host 'O aplicativo é trazido para a frente a cada tarefa. Ações que pedem confirmação (enviar, apagar, pagar) são perguntadas nesta janela: só os dois dígitos mostrados na pergunta autorizam; qualquer outra resposta, ou nenhuma, recusa e encerra a tarefa.'

$plan = [bool]$DryRun
if (-not $App) { $App = Read-App }
if (-not $App) { exit 0 }

while ($true) {
    Write-Host ''
    $label = if ($plan) { 'só planejar' } else { 'agir' }
    Write-Host "Aplicativo: $App   Modo: $label   Limite: $Seconds s" -ForegroundColor Cyan
    Write-Host 'Comandos: :app (trocar aplicativo)  :plano (alternar agir/só planejar)  :sair'
    $text = Read-Host 'O que o Freefall deve fazer?'
    if ($null -eq $text) { exit 0 }
    $text = $text.Trim()
    if ($text -eq '') { continue }
    if ($text -match '^:?(sair|exit|quit)$') { exit 0 }
    if ($text -eq ':app') { $picked = Read-App; if ($picked) { $App = $picked }; continue }
    if ($text -eq ':plano') { $plan = -not $plan; continue }
    if ($text.StartsWith(':')) { Write-Host '  Comando desconhecido.' -ForegroundColor Yellow; continue }
    Write-Outcome (Invoke-Task $exe $App $text $plan)
}
