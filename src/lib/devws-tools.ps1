# DevWS user-facing tooling: safe config editing, doctor, and app detection.
#
# These helpers are read-only or editor-only conveniences. They never touch
# workspace lifecycle (launch/focus/reset/save-layout), scheduled tasks,
# AutoHotkey, window movement, or runtime HWND state. The only external
# process this module starts is the user's chosen text editor.

# --- editor selection ---

function Test-DevWSVsCodeEditorName {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return $false
    }

    $base = [System.IO.Path]::GetFileNameWithoutExtension($Name)

    return ($base -in @("code", "code-insiders", "codium"))
}

function Resolve-DevWSEditorPath {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Name)) {
        return $null
    }

    if (Test-Path -LiteralPath $Name -PathType Leaf) {
        return (Resolve-Path -LiteralPath $Name).Path
    }

    $command = Get-Command $Name -ErrorAction SilentlyContinue

    if ($null -eq $command) {
        return $null
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$command.Source)) {
        return [string]$command.Source
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$command.Path)) {
        return [string]$command.Path
    }

    return [string]$command.Name
}

function New-DevWSEditorSpec {
    param(
        [Parameter(Mandatory)]
        [string]$Name,
        [Parameter(Mandatory)]
        [string]$Path
    )

    $family    = "other"
    $arguments = @()

    if ((Test-DevWSVsCodeEditorName -Name $Name) -or (Test-DevWSVsCodeEditorName -Name $Path)) {
        # VS Code-family shims need --wait so the temporary file is fully
        # closed before validation reads it back.
        $family    = "vscode"
        $arguments = @("--wait")
    }

    return [pscustomobject]@{
        Name      = $Name
        Path      = $Path
        Family    = $family
        Arguments = $arguments
    }
}

function Get-DevWSEditorSpec {
    param(
        [string]$EditorOverride = $env:DEVWS_EDITOR,
        [string]$PreferredEditor = "code"
    )

    if (-not [string]::IsNullOrWhiteSpace($EditorOverride)) {
        $resolved = Resolve-DevWSEditorPath -Name $EditorOverride

        if ([string]::IsNullOrWhiteSpace($resolved)) {
            throw "Editor '$EditorOverride' from DEVWS_EDITOR was not found. Fix or unset DEVWS_EDITOR."
        }

        return (New-DevWSEditorSpec -Name $EditorOverride -Path $resolved)
    }

    $preferred = Resolve-DevWSEditorPath -Name $PreferredEditor

    if (-not [string]::IsNullOrWhiteSpace($preferred)) {
        return (New-DevWSEditorSpec -Name $PreferredEditor -Path $preferred)
    }

    $notepad = Resolve-DevWSEditorPath -Name "notepad.exe"

    if ([string]::IsNullOrWhiteSpace($notepad)) {
        throw "No text editor found. Set DEVWS_EDITOR or install VS Code; Notepad was not found either."
    }

    return (New-DevWSEditorSpec -Name "notepad.exe" -Path $notepad)
}

function Invoke-DevWSEditorFile {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        [Parameter(Mandatory)]
        $EditorSpec
    )

    $arguments = @()

    foreach ($argument in @($EditorSpec.Arguments)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$argument)) {
            $arguments += [string]$argument
        }
    }

    # Quote the temporary path so spaces survive, and wait for the editing
    # session to finish before reading the file back.
    $arguments += "`"$FilePath`""

    try {
        $process = Start-Process `
            -FilePath $EditorSpec.Path `
            -ArgumentList $arguments `
            -Wait `
            -PassThru
    }
    catch {
        throw "Editor '$($EditorSpec.Name)' could not be started: $($_.Exception.Message)"
    }

    if ($null -eq $process) {
        throw "Editor '$($EditorSpec.Name)' did not report a process; the edit was not completed."
    }

    return [int]$process.ExitCode
}

# --- temporary config editing ---

function Test-DevWSFileBytesEqual {
    param(
        [Parameter(Mandatory)]
        [string]$PathA,
        [Parameter(Mandatory)]
        [string]$PathB
    )

    $bytesA = [System.IO.File]::ReadAllBytes($PathA)
    $bytesB = [System.IO.File]::ReadAllBytes($PathB)

    return ([Convert]::ToBase64String($bytesA) -eq [Convert]::ToBase64String($bytesB))
}

function New-DevWSEditCopy {
    param(
        [Parameter(Mandatory)]
        [string]$SourcePath,
        [string]$Directory
    )

    if ([string]::IsNullOrWhiteSpace($Directory)) {
        $Directory = Get-DevWSRuntimeRoot
    }

    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    }

    $target = Join-Path $Directory ("devws-edit-" + [guid]::NewGuid().ToString("N") + ".json")
    Copy-Item -LiteralPath $SourcePath -Destination $target -Force

    return $target
}

function Invoke-DevWSEditSession {
    param(
        [Parameter(Mandatory)]
        $Location,
        $EditorSpec
    )

    Assert-DevWSConfigWritable -Location $Location

    if ($null -eq $EditorSpec) {
        # Resolve the editor before creating any copy: an invalid
        # DEVWS_EDITOR must fail without leaving a temporary file behind.
        $EditorSpec = Get-DevWSEditorSpec
    }

    $tempPath = New-DevWSEditCopy -SourcePath $Location.Path

    try {
        $exitCode = Invoke-DevWSEditorFile -FilePath $tempPath -EditorSpec $EditorSpec
    }
    catch {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        throw
    }

    if ($exitCode -ne 0) {
        $changed = -not (Test-DevWSFileBytesEqual -PathA $Location.Path -PathB $tempPath)

        if (-not $changed) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
            throw "Editor '$($EditorSpec.Name)' exited with code $exitCode.`nCanonical config was not changed."
        }

        throw "Editor '$($EditorSpec.Name)' exited with code $exitCode.`nCanonical config was not changed.`nYour edited copy is preserved at:`n  $tempPath"
    }

    if (Test-DevWSFileBytesEqual -PathA $Location.Path -PathB $tempPath) {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue

        return [pscustomobject]@{
            Status   = "unchanged"
            TempPath = $tempPath
            Config   = $null
        }
    }

    try {
        $config = Read-DevWSConfigFile -Path $tempPath
        Assert-DevWSConfig -Config $config -Source $tempPath
    }
    catch {
        throw "Edited config is invalid: $($_.Exception.Message)`nCanonical config was not changed.`nYour edited copy is preserved at:`n  $tempPath"
    }

    # Established atomic save path: validates the serialized result and
    # replaces the canonical file in one move.
    Save-DevWSConfig -Config $config -Location $Location

    Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue

    return [pscustomobject]@{
        Status   = "saved"
        TempPath = $tempPath
        Config   = $config
    }
}

# --- graphical workspace editor launch ---

function Get-DevWSEditorAppPath {
    # Resolve the installed graphical editor from the installation location.
    # Repository runs use the same installed payload; the editor is never
    # launched from a checkout, so no PATH or working-directory lookup can
    # select a different executable.
    param(
        [string]$InstallRoot = (Get-DevWSInstallRoot)
    )

    if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
        throw "The DevWS installation root could not be resolved."
    }

    return (Join-Path $InstallRoot 'app\editor\DevWS.Editor.exe')
}

function Get-DevWSEditorAppProcesses {
    param(
        [Parameter(Mandatory)]
        [string]$ExecutablePath
    )

    $fullPath = [System.IO.Path]::GetFullPath($ExecutablePath)
    $matches = [System.Collections.Generic.List[object]]::new()

    foreach ($process in @(Get-Process -Name 'DevWS.Editor' -ErrorAction SilentlyContinue)) {
        try {
            $processPath = [System.IO.Path]::GetFullPath([string]$process.Path)

            if ([string]::Equals($processPath, $fullPath, [StringComparison]::OrdinalIgnoreCase)) {
                $matches.Add($process) | Out-Null
            }
        }
        catch {
            # A process whose path cannot be read is not assumed to be the
            # installed editor.
        }
    }

    return @($matches.ToArray() | Sort-Object -Property StartTime -Descending)
}

function Get-DevWSEditorAppProcessIntegrity {
    param(
        [Parameter(Mandatory)]
        [System.Diagnostics.Process]$Process
    )

    try {
        $Process.Refresh()

        if ($Process.HasExited -or $Process.Handle -eq [IntPtr]::Zero) {
            return $null
        }

        return (Get-DevWSProcessIntegrityLevel -ProcessHandle $Process.Handle)
    }
    catch {
        return $null
    }
}

function Wait-DevWSEditorAppProcess {
    param(
        [Parameter(Mandatory)]
        [string]$ExecutablePath,
        [AllowEmptyCollection()]
        [int[]]$ExcludedProcessIds = @(),
        [int]$TimeoutSeconds = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    do {
        foreach ($process in @(Get-DevWSEditorAppProcesses -ExecutablePath $ExecutablePath)) {
            if ($ExcludedProcessIds -notcontains [int]$process.Id) {
                return $process
            }
        }

        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)

    return $null
}

function Wait-DevWSEditorAppWindow {
    param(
        [Parameter(Mandatory)]
        [System.Diagnostics.Process]$Process,
        [int]$TimeoutSeconds = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    do {
        try {
            $Process.Refresh()

            if ($Process.HasExited) {
                return $false
            }

            if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
                return $true
            }
        }
        catch {
            return $false
        }

        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)

    return $false
}

function Assert-DevWSEditorAppMediumIntegrity {
    param(
        [Parameter(Mandatory)]
        [System.Diagnostics.Process]$Process,
        [switch]$StopOnFailure
    )

    $integrity = Get-DevWSEditorAppProcessIntegrity -Process $Process
    $name = if ($null -ne $integrity) { [string]$integrity.Name } else { "Unknown" }

    if ($null -ne $integrity -and [bool]$integrity.IsMedium) {
        return $integrity
    }

    if ($StopOnFailure) {
        try {
            Stop-Process -Id $Process.Id -Force -ErrorAction Stop
        }
        catch {
            # The failure below remains authoritative; the process may have
            # exited on its own.
        }
    }

    throw "The DevWS Editor is running at $name integrity (PID $($Process.Id)); it must run at normal (Medium) integrity. Close it and run 'ws editor' again."
}

function Get-DevWSEditorAppDesktopShellPath {
    # explorer.exe lives directly under the Windows folder, not System32. The
    # OS-known folder is authoritative; PATH lookup is never used.
    $windows = [Environment]::GetFolderPath('Windows')

    if ([string]::IsNullOrWhiteSpace($windows)) {
        throw "The Windows folder could not be resolved; cannot locate the interactive desktop shell."
    }

    $shell = Join-Path $windows 'explorer.exe'

    if (-not (Test-Path -LiteralPath $shell -PathType Leaf)) {
        throw "The interactive desktop shell was not found at '$shell'."
    }

    return $shell
}

function Start-DevWSEditorAppAtNormalIntegrity {
    # Launch through the current desktop shell when the caller is elevated.
    # The interactive Explorer process already owns a Medium token, so the
    # editor starts at normal integrity without UAC, a helper console or a
    # manual privilege switch. A non-elevated caller starts it directly.
    param(
        [Parameter(Mandatory)]
        [string]$ExecutablePath
    )

    $currentIntegrity = Get-DevWSProcessIntegrityLevel
    $before = @(Get-DevWSEditorAppProcesses -ExecutablePath $ExecutablePath |
        ForEach-Object { [int]$_.Id })
    $process = $null

    switch ([string]$currentIntegrity.Name) {
        "Medium" {
            $process = Start-Process `
                -FilePath $ExecutablePath `
                -WorkingDirectory (Split-Path -Parent $ExecutablePath) `
                -PassThru
        }

        "High" {
            $sessionId = (Get-Process -Id $PID).SessionId
            $shell = @(Get-Process -Name 'explorer' -ErrorAction SilentlyContinue |
                Where-Object { $_.SessionId -eq $sessionId } |
                Select-Object -First 1)

            if ($shell.Count -eq 0) {
                throw "The DevWS Editor needs the normal-integrity desktop shell, but no Explorer process is running in this session. Sign in to the desktop or run 'ws editor' from a non-elevated terminal."
            }

            $explorer = Get-DevWSEditorAppDesktopShellPath

            try {
                Start-Process -FilePath $explorer -ArgumentList ('"{0}"' -f $ExecutablePath) | Out-Null
            }
            catch {
                throw "The DevWS Editor could not be handed to the desktop shell: $($_.Exception.Message)"
            }

            $process = Wait-DevWSEditorAppProcess `
                -ExecutablePath $ExecutablePath `
                -ExcludedProcessIds $before
        }

        default {
            throw "ws editor requires a Medium or High terminal; the current process is $($currentIntegrity.Name) integrity."
        }
    }

    if ($null -ne $process) {
        # Verify the launched instance rather than assuming the shell honored
        # the requested token. An unexpected elevated instance is stopped and
        # reported, never silently accepted.
        [void](Assert-DevWSEditorAppMediumIntegrity -Process $process -StopOnFailure)

        if (-not (Wait-DevWSEditorAppWindow -Process $process)) {
            try {
                if (-not $process.HasExited) {
                    Stop-Process -Id $process.Id -Force -ErrorAction Stop
                }
            }
            catch {
            }

            throw "The DevWS Editor process started but no main window appeared. It may have failed during startup; run it once from a normal terminal to see the error."
        }

        return $process
    }

    # The desktop shell returned without a new process. Re-check in case an
    # existing instance was focused instead of a second one being created.
    $existing = @(Get-DevWSEditorAppProcesses -ExecutablePath $ExecutablePath)

    if ($existing.Count -gt 0) {
        $ready = @($existing | Where-Object {
            $integrity = Get-DevWSEditorAppProcessIntegrity -Process $_
            $null -ne $integrity -and [bool]$integrity.IsMedium
        })

        if ($ready.Count -gt 0) {
            if (-not (Wait-DevWSEditorAppWindow -Process $ready[0])) {
                throw "The DevWS Editor is running (PID $($ready[0].Id)) but no main window appeared."
            }

            return $ready[0]
        }

        [void](Assert-DevWSEditorAppMediumIntegrity -Process $existing[0])
    }

    throw "The desktop shell did not start the DevWS Editor. Run '$ExecutablePath' once from a normal terminal to see the error."
}

function Invoke-DevWSEditorApp {
    param([string]$InstallRoot = (Get-DevWSInstallRoot))

    $editorPath = Get-DevWSEditorAppPath -InstallRoot $InstallRoot

    if (-not (Test-Path -LiteralPath $editorPath -PathType Leaf)) {
        throw "The graphical workspace editor is not installed at '$editorPath'. Run install.ps1 to install the editor payload."
    }

    $existing = @(Get-DevWSEditorAppProcesses -ExecutablePath $editorPath)
    $ready = [System.Collections.Generic.List[object]]::new()

    foreach ($process in $existing) {
        $integrity = Get-DevWSEditorAppProcessIntegrity -Process $process

        if ($null -ne $integrity -and [bool]$integrity.IsMedium) {
            $ready.Add($process) | Out-Null
        }
    }

    if ($ready.Count -gt 0) {
        $process = $ready[0]

        if (-not (Wait-DevWSEditorAppWindow -Process $process -TimeoutSeconds 5)) {
            throw "The DevWS Editor is running (PID $($process.Id)) but no main window is available to focus."
        }

        Focus-DevWSWindowHwnd -Hwnd ([long]$process.MainWindowHandle) -Context "DevWS Editor (PID $($process.Id))"
        Write-Host "Focused the running DevWS Editor (PID $($process.Id))." -ForegroundColor Green
        return
    }

    if ($existing.Count -gt 0) {
        # Do not focus an elevated instance: it is outside the supported
        # normal-integrity mode and must be closed deliberately.
        [void](Assert-DevWSEditorAppMediumIntegrity -Process $existing[0])
    }

    $launched = Start-DevWSEditorAppAtNormalIntegrity -ExecutablePath $editorPath
    Focus-DevWSWindowHwnd -Hwnd ([long]$launched.MainWindowHandle) -Context "DevWS Editor (PID $($launched.Id))"

    Write-Host "Opened the DevWS workspace editor at normal integrity." -ForegroundColor Green
    Write-Host "  $editorPath" -ForegroundColor DarkGray
}

# --- doctor orchestration ---

function Invoke-DevWSDoctorCheck {
    param(
        # Optional injection points for tests; production callers pass nothing
        # and use the real installed-machine context.
        $Context,
        $Summary,
        [string]$Title = "DevWS doctor"
    )

    if ($null -eq $Summary) {
        if ($null -eq $Context) {
            $Context = Get-DevWSHealthContext
        }

        $Summary = Invoke-DevWSHealthCheck -Context $Context
    }

    Write-Host ""
    Write-Host $Title -ForegroundColor Cyan
    Write-Host ""

    Write-DevWSHealthReport -Summary $Summary

    return $Summary
}

function Get-DevWSDoctorExitCode {
    param(
        [Parameter(Mandatory)]
        $Summary
    )

    if ($Summary.Ok) {
        return 0
    }

    return 1
}

# --- detect-app helpers (Phase 8: ownership-aware top-level windows) ---
#
# Detect-app is read-only diagnostics over the Phase 8 generic visible
# top-level window layer (src\lib\devws-app-window.ps1). There is deliberately
# no second process-based matcher here: one visible top-level HWND is one row,
# and configured matching uses the same runtime match rules as lifecycle.

function Test-DevWSDetectAppFilter {
    param(
        [Parameter(Mandatory)]
        $Candidate,
        [AllowEmptyCollection()]
        [object[]]$Matches = @(),
        [AllowEmptyString()]
        [string]$Filter = ""
    )

    if ([string]::IsNullOrWhiteSpace($Filter)) {
        return $true
    }

    $fields = @(
        [string]$Candidate.processName,
        [string]$Candidate.processPath,
        [string]$Candidate.title,
        [string]$Candidate.class
    )

    if (-not [string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
        $fields += [System.IO.Path]::GetFileName([string]$Candidate.processPath)
    }

    foreach ($match in @($Matches)) {
        $mode = [string]$match.InstanceMode

        if ([string]::IsNullOrWhiteSpace($mode)) {
            $mode = "missing"
        }

        $fields += [string]$match.ScopedId
        $fields += ("{0} [{1}]" -f [string]$match.ScopedId, $mode)
    }

    foreach ($field in $fields) {
        if (-not [string]::IsNullOrWhiteSpace($field) -and
            $field.IndexOf($Filter, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return $true
        }
    }

    return $false
}

function Get-DevWSDetectAppLines {
    param(
        [Parameter(Mandatory)]
        $Candidate,
        [AllowEmptyCollection()]
        [object[]]$Matches = @(),
        $OwnerApp
    )

    $matchList = @($Matches)
    $lines = [System.Collections.Generic.List[string]]::new()

    $processName = [string]$Candidate.processName

    if ([string]::IsNullOrWhiteSpace($processName)) {
        $processName = "(unknown process)"
    }

    $lines.Add($processName)
    $lines.Add(("  hwnd:        {0}" -f [long]$Candidate.hwnd))
    $lines.Add(("  pid:         {0}" -f [uint32]$Candidate.pid))
    $lines.Add(("  title:       {0}" -f [string]$Candidate.title))
    $lines.Add(("  class:       {0}" -f [string]$Candidate.class))

    $exeName = ""

    if (-not [string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
        $exeName = [System.IO.Path]::GetFileName([string]$Candidate.processPath)
    }
    elseif ($processName -ne "(unknown process)") {
        $exeName = $processName

        if (-not $exeName.EndsWith(".exe", [StringComparison]::OrdinalIgnoreCase)) {
            $exeName = "$exeName.exe"
        }
    }

    if ([string]::IsNullOrWhiteSpace($exeName)) {
        $lines.Add("  exe:        unavailable")
    }
    else {
        $lines.Add(("  exe:        {0}" -f $exeName))
    }

    if ([string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
        $lines.Add("  path:       unavailable")
    }
    else {
        $lines.Add(("  path:       {0}" -f [string]$Candidate.processPath))
    }

    # Ownership is read-only diagnostics: only configured dedicated tags are
    # ever shown; shared windows remain unowned and are never given a fake
    # owner label.
    if (-not [string]::IsNullOrWhiteSpace([string]$Candidate.ownerError)) {
        $lines.Add(("  ownership:  corruption: {0}" -f [string]$Candidate.ownerError))
    }
    elseif (-not [string]::IsNullOrWhiteSpace([string]$Candidate.ownerKey)) {
        $lines.Add(("  ownership:  {0}" -f [string]$Candidate.ownerKey))

        if ($null -eq $OwnerApp) {
            $lines.Add("  owner status: unknown (definition is not in the current config)")
        }
        elseif (-not (Test-DevWSAppWindowMatch -Candidate $Candidate -Match $OwnerApp.match)) {
            $lines.Add("  owner status: mismatch")
        }
    }
    else {
        $lines.Add("  ownership:  (unowned)")
    }

    if ($matchList.Count -eq 0) {
        $lines.Add("  configured: (none)")

        if (-not [string]::IsNullOrWhiteSpace($exeName)) {
            $lines.Add(("  suggested match:  exe {0}" -f $exeName))
        }

        if ([string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
            $lines.Add("  suggested launch: unavailable (executable path is unreadable)")
        }
        else {
            $lines.Add(("  suggested launch: exe {0}" -f [string]$Candidate.processPath))
        }
    }
    else {
        $lines.Add("  configured:")

        foreach ($match in $matchList) {
            $mode = [string]$match.InstanceMode

            if ([string]::IsNullOrWhiteSpace($mode)) {
                $mode = "missing"
            }

            $lines.Add(("    {0} [{1}]" -f [string]$match.ScopedId, $mode))
        }
    }

    return $lines.ToArray()
}
