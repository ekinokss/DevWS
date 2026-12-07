# DevWS shared terminal operations (Focus / Capture).
#
# ONE implementation of the terminal-side Focus and Capture policy, shared by:
#   - the short-lived scheduled workers (fallback path):
#       workers\elevated-focus.ps1, workers\elevated-capture.ps1
#   - the persistent elevated broker (normal path):
#       workers\elevated-broker.ps1 (focus-terminals / capture-terminals)
#
# Callers resolve the target set, the enabled terminal definitions (configured
# order) and the runtime state BEFORE invoking these functions, so a host can
# perform all side-effect-free request validation before it accepts an
# operation. The functions below contain no request/result IPC and no config
# reloading: they are pure policy over the supplied inputs.
#
# Focus policy (unchanged from the historic scheduled worker):
#   reverse configured order; exact set-scoped HWND identity; strictly
#   non-creating (missing terminals are skipped); AHK focus; configured
#   activeTab selection; UIA-discovered HWNDs refresh the runtime cache;
#   per-terminal errors aggregate into one actionable failure.
#
# Capture policy (unchanged from the historic scheduled worker):
#   exact identity first; locator-assisted attach when the tab is known but the
#   HWND was not recovered; a locator-only race window is marked MISSING and
#   closed again, never treated as managed; minimized/invalid geometry fails
#   capture; runtime cache refresh when the source is not state; MISSING
#   terminals fail the operation without ever creating anything; geometry is
#   written with a temp file + atomic replace.

function Invoke-DevWSTerminalFocusOperation {
    param(
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Terminals,
        $State
    )

    $errors  = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $limitations = [System.Collections.Generic.List[string]]::new()

    # Reverse order intentionally: the first configured terminal becomes the
    # final active window. Strictly non-creating: this validates existing
    # terminals through HWND state and UI Automation only. It never invokes
    # `wt`, so a window that disappears mid-operation can never be recreated
    # by focus. No directory validation is performed either.
    $terminalList = @($Terminals)

    for ($i = $terminalList.Count - 1; $i -ge 0; $i--) {
        $terminal = $terminalList[$i]

        try {
            $terminalId = [string]$terminal.id
            $windowId   = [string]$terminal.windowId

            $identity = Resolve-DevWSTerminalHwnd -WindowId $windowId -SetId $SetId -State $State -TerminalId $terminalId

            if ($identity.Status -ne "present") {
                $skipped.Add("terminal '$terminalId' ($windowId)")
                continue
            }

            Focus-DevWSWindowHwnd -Hwnd $identity.Hwnd -Context "terminal '$terminalId' ($windowId)"

            # HWND-scoped UI Automation selection: no `wt`, no creation risk.
            # Select only by a verified lifetime tab identity, never by visual
            # position.
            $entry = if ($null -ne $State -and -not [string]::IsNullOrWhiteSpace($terminalId)) {
                Get-DevWSRuntimeTerminal -State $State -SetId $SetId -Id $terminalId
            }
            else {
                $null
            }

            $configuredTabIds = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties["tabRuntimeIds"]) { @($entry.tabRuntimeIds) } else { @() }
            $activeIndex = [int]$terminal.activeTab
            $activeRuntimeId = if (@($configuredTabIds).Count -gt $activeIndex) { [string]$configuredTabIds[$activeIndex] } else { "" }

            if (-not [string]::IsNullOrWhiteSpace($activeRuntimeId)) {
                [void](Select-DevWSTabByRuntimeIdFromHwnd `
                    -Hwnd $identity.Hwnd `
                    -RuntimeId $activeRuntimeId `
                    -Context "terminal '$terminalId' ($windowId)")
            }
            elseif ($identity.IdentityEvidence -eq "title") {
                [void](Select-DevWSTabByManagedIndexFromHwnd `
                    -Hwnd $identity.Hwnd `
                    -WindowId $windowId `
                    -ConfiguredIndex $activeIndex `
                    -Context "terminal '$terminalId' ($windowId)")
            }
            else {
                $limitations.Add("terminal '$terminalId' ($windowId) was focused but activeTab $activeIndex was not applied: no verified tab lifetime identity is recorded") | Out-Null
            }

            if ($identity.Source -eq "uia") {
                Update-DevWSRuntimeTerminal -SetId $SetId -Id $terminalId -WindowId $windowId -Hwnd $identity.Hwnd
            }
        }
        catch {
            $errors.Add("Terminal '$($terminal.id)' in set '$SetId': $($_.Exception.Message)")
        }
    }

    if ($errors.Count -gt 0) {
        throw ($errors -join " | ")
    }

    if ($skipped.Count -gt 0) {
        $message = "OK; skipped missing: $($skipped -join ', ')"

        if ($limitations.Count -gt 0) {
            $message += "; limitations: $($limitations -join ' | ')"
        }

        return $message
    }

    if ($limitations.Count -gt 0) {
        return "OK; limitations: $($limitations -join ' | ')"
    }

    return "OK"
}

function Invoke-DevWSTerminalCaptureOperation {
    param(
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Terminals,
        $State,
        [string]$OutputPath,
        [string]$SnapshotOutputPath,
        [string]$ClaimPath = ""
    )

    $lines   = [System.Collections.Generic.List[string]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()

    $useClaim = -not [string]::IsNullOrWhiteSpace($ClaimPath)

    if ($useClaim) {
        # Phase 2-B protected publication: the caller owns the claim scope; the
        # artifacts live inside the claimed operation directory. A fresh claim
        # can never contain a stale observation, so no pre-delete is needed.
        if (-not [string]::IsNullOrWhiteSpace($OutputPath) -and (Test-Path -LiteralPath $OutputPath)) {
            throw "A protected capture claim cannot be combined with a caller-supplied output path."
        }

        $OutputPath = Join-Path $ClaimPath "capture-elevated.txt"
        $snapshotPath = Join-Path $ClaimPath "capture-elevated.snapshots.json"
    }
    else {
        if ([string]::IsNullOrWhiteSpace($OutputPath)) {
            throw "A capture operation requires either -ClaimPath or -OutputPath."
        }

        # Pass 6D legacy path: the optional active-tab snapshot sidecar is a
        # deterministic sibling of the geometry artifact. Stale state is
        # removed before the operation runs so a failed new write can never
        # leak an old observation.
        $snapshotPath = $SnapshotOutputPath

        if ([string]::IsNullOrWhiteSpace($snapshotPath)) {
            $snapshotParent = Split-Path -Parent $OutputPath

            if ([string]::IsNullOrWhiteSpace($snapshotParent)) { $snapshotParent = (Get-Location).Path }

            $snapshotPath = Join-Path $snapshotParent "capture-elevated.snapshots.json"
        }

        Remove-Item -LiteralPath $snapshotPath -Force -ErrorAction SilentlyContinue
    }

    $snapshots = [System.Collections.Generic.List[object]]::new()

    foreach ($terminal in @($Terminals)) {
        $terminalId = [string]$terminal.id
        $windowId   = [string]$terminal.windowId
        $activeTab  = [int]$terminal.activeTab

        $identity = Resolve-DevWSTerminalHwnd -WindowId $windowId -SetId $SetId -State $State -TerminalId $terminalId
        $locator  = $null
        $entry = if ($null -ne $State -and -not [string]::IsNullOrWhiteSpace($terminalId)) {
            Get-DevWSRuntimeTerminal -State $State -SetId $SetId -Id $terminalId
        }
        else {
            $null
        }
        $configuredTabIds = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties["tabRuntimeIds"]) { @($entry.tabRuntimeIds) } else { @() }

        # Pass 6D: read-only active-tab snapshot for an already-resolved exact
        # identity. This observation happens BEFORE any locator-assisted
        # recovery so a temporary locator-selected tab can never become the
        # canonical activeTab. Terminals without a non-creatively recovered
        # HWND are recorded fail-closed as locator-active and are never
        # snapshotted through a locator.
        $snapshotEntry = [ordered]@{
            id                         = $terminalId
            windowId                   = $windowId
            status                     = "locator-active"
            selectedConfiguredTabIndex = $null
        }

        if ($identity.Status -eq "present") {
            try {
                $snapshot = Get-DevWSTerminalTabSnapshotFromHwnd `
                    -Hwnd $identity.Hwnd `
                    -WindowId $windowId `
                    -ConfiguredTabCount (@($terminal.tabs).Count) `
                    -ConfiguredRuntimeIds $configuredTabIds

                $snapshotEntry.status = [string]$snapshot.Status

                if ($null -ne $snapshot.SelectedConfiguredTabIndex) {
                    $snapshotEntry.selectedConfiguredTabIndex = [int]$snapshot.SelectedConfiguredTabIndex
                }
            }
            catch {
                $snapshotEntry.status = "hwnd-unavailable"
            }
        }

        $snapshots.Add([pscustomobject]$snapshotEntry) | Out-Null

        try {
            if ($identity.Status -ne "present" -and (Find-DevWSTerminalTopLevelHwnd -WindowId $windowId) -gt 0) {
                # Presence is established (a tab exposing a managed title for
                # this windowId exists) but the HWND could not be recovered
                # non-creatively. Attach a temporary locator to the existing
                # window; never create a missing terminal.
                $locator = Start-DevWSLocator -WindowId $windowId

                if ($locator.OwnsWindow) {
                    # The terminal disappeared between the presence check and
                    # the attach, so the locator created a new, locator-only
                    # window. Never capture geometry or runtime state for it;
                    # the finally block closes the locator-only window.
                    $lines.Add("$terminalId|MISSING")
                    $missing.Add("terminal '$terminalId' ($windowId)")
                    continue
                }

                $identity = [pscustomobject]@{
                    Status = "present"
                    Hwnd   = [long]$locator.Hwnd
                    Source = "locator"
                }
            }

            if ($identity.Status -ne "present") {
                $lines.Add("$terminalId|MISSING")
                $missing.Add("terminal '$terminalId' ($windowId)")
                continue
            }

            $rect = Get-DevWSWindowHwndRect -Hwnd $identity.Hwnd

            if ($null -eq $rect -or -not $rect.Valid) {
                throw "Terminal '$terminalId' ($windowId) is minimized or has invalid geometry."
            }

            $lines.Add("$terminalId|$($rect.x)|$($rect.y)|$($rect.w)|$($rect.h)")

            if ($identity.Source -ne "state") {
                Update-DevWSRuntimeTerminal -SetId $SetId -Id $terminalId -WindowId $windowId -Hwnd $identity.Hwnd
            }
        }
        finally {
            if ($null -ne $locator) {
                if ($locator.OwnsWindow) {
                    # Locator-only window created by the race: close it entirely.
                    # Nothing was captured or persisted for this terminal.
                    if (Test-DevWSWindowHwnd -Hwnd $locator.Hwnd) {
                        Close-DevWSWindowHwnd `
                            -Hwnd $locator.Hwnd `
                            -Context "locator-only window for terminal '$terminalId' ($windowId)"

                        [void](Wait-DevWSWindowHwndGone -Hwnd $locator.Hwnd -TimeoutSeconds 10)
                    }
                }
                else {
                    $cleanup = Remove-DevWSLocator -Locator $locator

                    if (-not $cleanup.Removed) {
                        throw "Locator cleanup failed: $($cleanup.Message)"
                    }

                    # Creating the locator changed the active tab. Restore the
                    # configured activeTab without invoking `wt`; use a
                    # verified tab runtime id when present, otherwise fall back
                    # to the canonical managed title family that authorized the
                    # locator in the first place.
                    $activeRuntimeId = if ($identity.Source -eq "state" -and @($configuredTabIds).Count -gt $activeTab) { [string]$configuredTabIds[$activeTab] } else { "" }

                    if (-not [string]::IsNullOrWhiteSpace($activeRuntimeId)) {
                        [void](Select-DevWSTabByRuntimeIdFromHwnd `
                            -Hwnd $locator.Hwnd `
                            -RuntimeId $activeRuntimeId `
                            -Context "terminal '$terminalId' ($windowId)")
                    }
                    else {
                        [void](Select-DevWSTabByManagedIndexFromHwnd `
                            -Hwnd $locator.Hwnd `
                            -WindowId $windowId `
                            -ConfiguredIndex $activeTab `
                            -Context "terminal '$terminalId' ($windowId)")
                    }
                }
            }
        }
    }

    # Write geometry atomically; report MISSING terminals as a failure without
    # ever creating them. The caller keeps canonical config untouched.
    $tempPath = "$OutputPath.tmp"
    [System.IO.File]::WriteAllLines($tempPath, $lines, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($tempPath, $OutputPath, $true)

    # Pass 6D optional active-tab snapshot sidecar, written with the same
    # temp + atomic replace discipline. Observation, serialization, and write
    # failures are OPTIONAL-state failures: they must never turn a valid
    # geometry capture into a capture failure.
    $snapshotTemp = "$snapshotPath.tmp"

    try {
        $payload = [ordered]@{
            version   = 1
            terminals = $snapshots.ToArray()
        }

        $json = $payload | ConvertTo-Json -Compress -Depth 6

        [System.IO.File]::WriteAllText($snapshotTemp, $json, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($snapshotTemp, $snapshotPath, $true)
    }
    catch {
        Remove-Item -LiteralPath $snapshotTemp -Force -ErrorAction SilentlyContinue
    }

    if ($missing.Count -gt 0) {
        throw "Geometry was not captured for: $($missing -join ', ')."
    }

    return "OK"
}

# ---------------------------------------------------------------------------
# Read-only live CWD discovery for capture
# ---------------------------------------------------------------------------
#
# The desktop capture preview and the editor run at Medium integrity. Windows
# Terminal tabs launched by DevWS are elevated (High) and their shells publish
# authoritative CWDs into the protected state tree, but a Medium process can
# neither read the elevated shells' PEBs nor reliably inspect their console
# titles. The persistent High broker therefore performs the whole discovery and
# returns data only; it never selects, focuses, creates, closes or reconfigures
# a terminal.
#
# Two independent sources are used, in this order:
#
#   1. Exact tracked identity. A runtime-state entry whose window runtime id and
#      complete tab-runtime-id set match the live window is authoritative. The
#      configured tab index is mapped through those runtime ids, and the tab's
#      protected publication is resolved with the normal liveness rules. No
#      title participates in path selection.
#   2. Exact process identity. Windows Terminal spends one direct child shell
#      per tab. Its console title is the tab title reported by the shell/child;
#      a shell may be mapped to a tab only when that title is unique in the
#      requested window set. Bootstrap shells additionally carry their exact
#      set/terminal/tab identity on the command line. Ambiguous titles are
#      reported as ambiguity, never guessed.
#
# Everything returns the same shape as Get-DevWSDesktopCaptureDirectorySuggestions
# (a hashtable keyed by the caller's hwnd string) so the `ws capture-desktop
# --cwd` consumer can use either provider without translating paths.

function ConvertFrom-DevWSCwdDiscoveryHwnd {
    param([AllowEmptyString()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return [long]0
    }

    if ($Value -match '^\s*hwnd:([0-9a-fA-F]+)\s*$') {
        return [long][Convert]::ToInt64([string]$matches[1], 16)
    }

    $parsed = [long]0

    if ([long]::TryParse($Value, [ref]$parsed) -and $parsed -gt 0) {
        return [long]$parsed
    }

    return [long]0
}

function Get-DevWSCwdDiscoveryProcessSnapshot {
    # One process snapshot for the whole batch. CommandLine is required to
    # recognize the DevWS bootstrap shells; it is never used to infer a path.
    try {
        return @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Select-Object ProcessId, ParentProcessId, Name, CommandLine, CreationDate)
    }
    catch {
        return @()
    }
}

function ConvertFrom-DevWSCwdBootstrapCommandLine {
    # Parse ONLY the exact bootstrap parameters. Presence of the static helper
    # name is required so an unrelated process argument can never masquerade as
    # DevWS tracking identity.
    param([AllowEmptyString()][string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine) -or
        $CommandLine.IndexOf('cwd-shell-bootstrap.ps1', [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        return $null
    }

    $values = @{}
    $regex = [regex]'(?i)(?<name>-[A-Za-z]+)\s+(?:"(?<dq>[^"]*)"|''(?<sq>[^'']*)''|(?<bare>[^\s]+))'

    foreach ($match in $regex.Matches($CommandLine)) {
        $name = $match.Groups['name'].Value.ToLowerInvariant()
        $value = if ($match.Groups['dq'].Success) {
            $match.Groups['dq'].Value
        }
        elseif ($match.Groups['sq'].Success) {
            $match.Groups['sq'].Value
        }
        else {
            $match.Groups['bare'].Value
        }

        $values[$name] = $value
    }

    if (-not $values.ContainsKey('-setid') -or -not $values.ContainsKey('-terminalid')) {
        return $null
    }

    $tabIndex = 0

    if ($values.ContainsKey('-tabindex')) {
        [void][int]::TryParse([string]$values['-tabindex'], [ref]$tabIndex)
    }

    return [pscustomobject]@{
        SetId      = [string]$values['-setid']
        TerminalId = [string]$values['-terminalid']
        WindowId   = $(if ($values.ContainsKey('-windowid')) { [string]$values['-windowid'] } else { "" })
        TabIndex   = [int]$tabIndex
    }
}

function Get-DevWSCwdConsoleTitles {
    # Read the console title of each PID without attaching the broker's own
    # console. A short-lived Windows-subsystem PowerShell child detaches its
    # console and attaches to each target in turn. The child is created from an
    # EncodedCommand (no script file), writes bounded base64 lines to redirected
    # stdout and is killed on timeout. Read-only; the target consoles are never
    # modified.
    param(
        [AllowEmptyCollection()][int[]]$ProcessIds = @(),
        [int]$TimeoutMilliseconds = 10000
    )

    $result = @{}
    $ids = @($ProcessIds | Where-Object { $_ -gt 0 } | Select-Object -Unique)

    if ($ids.Count -eq 0) {
        return $result
    }

    $pidList = ($ids | ForEach-Object { [string][int]$_ }) -join ','

    $probe = @'
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DevWSConsoleTitleProbe
{
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint processId);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern uint GetConsoleTitle(StringBuilder buffer, uint size);
}
"@
[void][DevWSConsoleTitleProbe]::FreeConsole()
foreach ($id in @(__DEVWS_PIDS__)) {
    if (-not [DevWSConsoleTitleProbe]::AttachConsole([uint32]$id)) {
        [Console]::Out.WriteLine("$id`tERR`t" + [Runtime.InteropServices.Marshal]::GetLastWin32Error())
        continue
    }
    try {
        $buffer = New-Object Text.StringBuilder 2048
        $null = [DevWSConsoleTitleProbe]::GetConsoleTitle($buffer, 2048)
        [Console]::Out.WriteLine("$id`tOK`t" + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($buffer.ToString())))
    }
    finally {
        [void][DevWSConsoleTitleProbe]::FreeConsole()
    }
}
'@
    $probe = $probe.Replace('__DEVWS_PIDS__', $pidList)

    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
    $exe = $null

    try {
        $exe = (Get-Process -Id $PID -ErrorAction Stop).Path
    }
    catch {
        $exe = $null
    }

    if ([string]::IsNullOrWhiteSpace($exe) -or -not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        return $result
    }

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $exe
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)) {
        $startInfo.ArgumentList.Add($argument)
    }

    $process = $null

    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            try { $process.Kill($true) } catch { }
            return $result
        }

        $text = $stdoutTask.GetAwaiter().GetResult()

        foreach ($line in ($text -split "`r?`n")) {
            $parts = $line -split "`t"

            if ($parts.Count -ne 3 -or $parts[1] -ne 'OK') {
                continue
            }

            $parsedPid = 0

            if (-not [int]::TryParse($parts[0], [ref]$parsedPid) -or $parsedPid -le 0) {
                continue
            }

            try {
                $title = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($parts[2]))
                $result[$parsedPid] = $title
            }
            catch { }
        }
    }
    catch {
        return $result
    }
    finally {
        if ($null -ne $process) {
            try { $process.Dispose() } catch { }
        }
    }

    return $result
}

function Test-DevWSCwdRuntimeTabSet {
    # Exact set equality. A missing/duplicate/blank runtime id is never treated
    # as a positional match.
    param(
        [AllowEmptyCollection()][string[]]$Stored = @(),
        [AllowEmptyCollection()][string[]]$Live = @()
    )

    if ($Stored.Count -ne $Live.Count -or $Stored.Count -eq 0) {
        return $false
    }

    foreach ($value in $Stored) {
        if ([string]::IsNullOrWhiteSpace($value)) { return $false }
        if (@($Live | Where-Object { $_ -ceq $value }).Count -ne 1) { return $false }
    }

    foreach ($value in $Live) {
        if ([string]::IsNullOrWhiteSpace($value)) { return $false }
        if (@($Stored | Where-Object { $_ -ceq $value }).Count -ne 1) { return $false }
    }

    return $true
}

function Get-DevWSCwdRuntimeEntryMatches {
    # Runtime entries are set-scoped. A live window is matched by its XAML
    # TabView runtime id (survives title changes/reordering, changes on window
    # recreation) plus the exact tab runtime-id set. Process identity is an
    # additional guard when the entry recorded one.
    param(
        [AllowEmptyCollection()][object[]]$Entries = @(),
        [Parameter(Mandatory)]$Identity,
        [int]$ProcessId = 0,
        $ProcessStartTimeUtc = $null
    )

    $matches = [System.Collections.Generic.List[object]]::new()

    if ($null -eq $Identity -or -not [bool]$Identity.Ok -or -not [bool]$Identity.Complete) {
        return @()
    }

    foreach ($entry in @($Entries)) {
        if ($null -eq $entry -or $null -eq $entry.Record) { continue }

        if ([string]::IsNullOrWhiteSpace([string]$entry.Record.windowRuntimeId) -or
            [string]$entry.Record.windowRuntimeId -cne [string]$Identity.WindowRuntimeId) {
            continue
        }

        if (-not (Test-DevWSCwdRuntimeTabSet -Stored @($entry.Record.tabRuntimeIds) -Live @($Identity.TabRuntimeIds))) {
            continue
        }

        if ([int]$entry.Record.processId -gt 0 -and [int]$entry.Record.processId -ne $ProcessId) {
            continue
        }

        if (-not [string]::IsNullOrWhiteSpace([string]$entry.Record.processStartTimeUtc)) {
            if ($null -eq $ProcessStartTimeUtc) { continue }

            $recorded = [DateTimeOffset]::MinValue

            if (-not [DateTimeOffset]::TryParse(
                    [string]$entry.Record.processStartTimeUtc,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::AssumeUniversal,
                    [ref]$recorded)) {
                continue
            }

            $delta = [Math]::Abs(($ProcessStartTimeUtc.ToUniversalTime() - $recorded.UtcDateTime).TotalSeconds)

            if ($delta -gt 2) { continue }
        }

        $matches.Add($entry) | Out-Null
    }

    return @($matches.ToArray())
}

function Get-DevWSCwdDiscoverySelectedTabIndex {
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [scriptblock]$RootProvider = $null
    )

    try {
        Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
        Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop

        $root = if ($null -ne $RootProvider) {
            & $RootProvider $Hwnd
        }
        else {
            [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd)
        }

        if ($null -eq $root) { return 0 }

        $tabs = $root.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            (New-DevWSTabItemCondition)
        )

        for ($index = 0; $index -lt $tabs.Count; $index++) {
            try {
                $pattern = $tabs.Item($index).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
                if ([bool]$pattern.Current.IsSelected) { return [int]$index }
            }
            catch {
            }
        }
    }
    catch {
    }

    return 0
}

function Get-DevWSCwdLiveDiscovery {
    # Batched read-only discovery for the requested Windows Terminal windows.
    # Returns a hashtable keyed by the caller's hwnd string. Provider parameters
    # are test seams; production calls leave them unset.
    param(
        [AllowEmptyCollection()][object[]]$TerminalWindows = @(),
        [scriptblock]$ProcessProvider = $null,
        [scriptblock]$WindowIdentityProvider = $null,
        [scriptblock]$ProcessCwdProvider = $null,
        [scriptblock]$ConsoleTitleProvider = $null,
        [scriptblock]$RuntimeStateProvider = $null,
        [scriptblock]$TrackedCwdProvider = $null,
        [scriptblock]$ProcessStartProvider = $null,
        [scriptblock]$SelectedTabProvider = $null
    )

    $result = [ordered]@{}

    if ($null -eq $ProcessProvider) {
        $ProcessProvider = { Get-DevWSCwdDiscoveryProcessSnapshot }
    }

    if ($null -eq $WindowIdentityProvider) {
        $WindowIdentityProvider = { param([long]$Hwnd) Get-DevWSTerminalRuntimeIdentity -Hwnd $Hwnd }
    }

    if ($null -eq $ProcessCwdProvider) {
        $ProcessCwdProvider = { param([int]$ProcessId) Get-DevWSCwdProcessCwd -ProcessId $ProcessId }
    }

    if ($null -eq $ConsoleTitleProvider) {
        $ConsoleTitleProvider = { param([int[]]$ProcessIds) Get-DevWSCwdConsoleTitles -ProcessIds $ProcessIds }
    }

    if ($null -eq $RuntimeStateProvider) {
        $RuntimeStateProvider = { Read-DevWSRuntimeState }
    }

    if ($null -eq $TrackedCwdProvider) {
        $TrackedCwdProvider = {
            param([string]$SetId, [string]$TerminalId, [int]$TabIndex)
            Resolve-DevWSTrackedCwd -SetId $SetId -TerminalId $TerminalId -TabIndex $TabIndex
        }
    }

    if ($null -eq $ProcessStartProvider) {
        $ProcessStartProvider = {
            param([int]$ProcessId)
            try { (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime.ToUniversalTime() } catch { $null }
        }
    }

    if ($null -eq $SelectedTabProvider) {
        $SelectedTabProvider = { param([long]$Hwnd) Get-DevWSCwdDiscoverySelectedTabIndex -Hwnd $Hwnd }
    }

    $windows = [System.Collections.Generic.List[object]]::new()

    foreach ($candidate in @($TerminalWindows)) {
        if ($null -eq $candidate) { continue }

        $key = [string](Get-DevWSProperty -Object $candidate -Name "hwnd")

        if ([string]::IsNullOrWhiteSpace($key)) { continue }

        $hwnd = ConvertFrom-DevWSCwdDiscoveryHwnd -Value $key
        $processId = 0

        if (-not [int]::TryParse([string](Get-DevWSProperty -Object $candidate -Name "pid"), [ref]$processId)) {
            $processId = 0
        }

        $windows.Add([pscustomobject]@{
            Key           = $key
            Hwnd          = $hwnd
            ProcessId     = $processId
            Title         = [string](Get-DevWSProperty -Object $candidate -Name "title")
            InputIsOpenCode = [bool](Get-DevWSProperty -Object $candidate -Name "isOpenCode")
            InputTabs     = @(Get-DevWSProperty -Object $candidate -Name "tabs")
        }) | Out-Null
    }

    if ($windows.Count -eq 0) {
        return $result
    }

    $state = & $RuntimeStateProvider
    $entries = [System.Collections.Generic.List[object]]::new()

    if ($null -ne $state -and $null -ne $state.terminals) {
        foreach ($key in @($state.terminals.Keys)) {
            $slash = ([string]$key).IndexOf('/')

            if ($slash -le 0 -or $slash -ge (([string]$key).Length - 1)) { continue }

            $entries.Add([pscustomobject]@{
                Key        = [string]$key
                SetId      = ([string]$key).Substring(0, $slash)
                TerminalId = ([string]$key).Substring($slash + 1)
                Record     = $state.terminals[$key]
            }) | Out-Null
        }
    }

    try {
        $processes = @(& $ProcessProvider)
    }
    catch {
        $processes = @()
    }

    $contexts = @{}

    foreach ($window in $windows) {
        if (-not $contexts.ContainsKey([int]$window.ProcessId)) {
            $contexts[[int]$window.ProcessId] = [pscustomobject]@{
                ProcessId   = [int]$window.ProcessId
                Windows     = [System.Collections.Generic.List[object]]::new()
                Identities  = @{}
                Candidates  = [System.Collections.Generic.List[object]]::new()
                StartTime   = $null
            }
        }

        $contexts[[int]$window.ProcessId].Windows.Add($window) | Out-Null
    }

    foreach ($context in @($contexts.Values)) {
        $context.StartTime = & $ProcessStartProvider $context.ProcessId

        foreach ($window in @($context.Windows)) {
            try {
                $context.Identities[$window.Key] = & $WindowIdentityProvider $window.Hwnd
            }
            catch {
                $context.Identities[$window.Key] = $null
            }
        }

        $children = @($processes | Where-Object { [int]$_.ParentProcessId -eq [int]$context.ProcessId })
        $candidateProcesses = [System.Collections.Generic.List[object]]::new()

        foreach ($child in $children) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension([string]$child.Name).ToLowerInvariant()
            $commandLine = [string]$child.CommandLine
            $isOpenCode = ($name -eq 'opencode') -or
                          (($name -in @('node', 'bun', 'deno')) -and
                           $commandLine.IndexOf('opencode', [StringComparison]::OrdinalIgnoreCase) -ge 0)
            $isShell = $name -in @('pwsh', 'powershell', 'cmd', 'bash', 'wsl')

            if (-not ($isOpenCode -or $isShell)) { continue }

            $cwd = $null

            try {
                $cwd = & $ProcessCwdProvider ([int]$child.ProcessId)
            }
            catch {
                $cwd = $null
            }

            if ([string]::IsNullOrWhiteSpace($cwd)) { continue }

            $cwd = ([string]$cwd).TrimEnd('\')

            if ([string]::IsNullOrWhiteSpace($cwd) -or
                -not [System.IO.Path]::IsPathRooted($cwd) -or
                -not [System.IO.Directory]::Exists($cwd)) {
                continue
            }

            $candidateProcesses.Add([pscustomobject]@{
                ProcessId = [int]$child.ProcessId
                Source    = $(if ($isOpenCode) { "OpenCode" } else { "Shell" })
                Cwd       = $cwd
                Title     = ""
                Bootstrap = ConvertFrom-DevWSCwdBootstrapCommandLine -CommandLine $commandLine
                Claimed   = $false
            }) | Out-Null
        }

        if ($candidateProcesses.Count -gt 0) {
            try {
                $titles = & $ConsoleTitleProvider @($candidateProcesses | ForEach-Object { [int]$_.ProcessId })
            }
            catch {
                $titles = @{}
            }

            foreach ($candidateProcess in @($candidateProcesses)) {
                if ($null -ne $titles -and $titles.ContainsKey([int]$candidateProcess.ProcessId)) {
                    $candidateProcess.Title = [string]$titles[[int]$candidateProcess.ProcessId]
                }
            }
        }

        $context.Candidates = $candidateProcesses
    }

    foreach ($window in $windows) {
        $context = $contexts[[int]$window.ProcessId]
        $identity = $context.Identities[$window.Key]
        $tabStates = [System.Collections.Generic.List[object]]::new()

        if ($null -ne $identity -and [bool]$identity.Ok) {
            for ($index = 0; $index -lt [int]$identity.TabCount; $index++) {
                $tabStates.Add([pscustomobject]@{
                    Index          = $index
                    Name           = if ($index -lt @($identity.TabNames).Count) { [string]$identity.TabNames[$index] } else { "" }
                    RuntimeId      = if ($index -lt @($identity.TabRuntimeIds).Count) { [string]$identity.TabRuntimeIds[$index] } else { "" }
                    Path           = $null
                    Source         = ""
                    Reason         = ""
                    Status         = "unavailable"
                    SourceIndex    = $null
                }) | Out-Null
            }
        }

        $isOpenCode = [bool]$window.InputIsOpenCode -or ([string]$window.Title -match '^\s*OC\s*\|')

        # 1. Exact tracked identity: runtime-state entry -> configured index ->
        # protected publication. This is the authoritative path for every
        # still-running DevWS-launched tab (including elevation).
        if ($tabStates.Count -gt 0 -and $null -ne $identity) {
            try {
                $matches = @(Get-DevWSCwdRuntimeEntryMatches `
                    -Entries $entries `
                    -Identity $identity `
                    -ProcessId ([int]$window.ProcessId) `
                    -ProcessStartTimeUtc $context.StartTime)
            }
            catch {
                $matches = @()
            }

            if ($matches.Count -eq 1) {
                $entry = $matches[0]

                foreach ($tabState in @($tabStates)) {
                    $configured = [Array]::IndexOf([string[]]$entry.Record.tabRuntimeIds, [string]$tabState.RuntimeId)

                    if ($configured -lt 0) { continue }

                    try {
                        $tracked = & $TrackedCwdProvider $entry.SetId $entry.TerminalId $configured
                    }
                    catch {
                        $tracked = $null
                    }

                    if ($null -eq $tracked -or [string]$tracked.Status -ne "available" -or
                        [string]::IsNullOrWhiteSpace([string]$tracked.Cwd)) {
                        continue
                    }

                    $trackedCwd = ([string]$tracked.Cwd).TrimEnd('\')

                    if ([string]::IsNullOrWhiteSpace($trackedCwd) -or
                        -not [System.IO.Path]::IsPathRooted($trackedCwd) -or
                        -not [System.IO.Directory]::Exists($trackedCwd)) {
                        continue
                    }

                    $tabState.Path = $trackedCwd
                    $tabState.Source = "Tracked"
                    $tabState.Reason = "tracked"
                    $tabState.Status = "verified-live"
                    $tabState.SourceIndex = [int]$configured

                    $claim = @($context.Candidates | Where-Object {
                        -not [bool]$_.Claimed -and
                        $null -ne $_.Bootstrap -and
                        [string]$_.Bootstrap.SetId -ceq [string]$entry.SetId -and
                        [string]$_.Bootstrap.TerminalId -ceq [string]$entry.TerminalId -and
                        [int]$_.Bootstrap.TabIndex -eq [int]$configured
                    }) | Select-Object -First 1

                    if ($null -eq $claim -and -not [string]::IsNullOrWhiteSpace([string]$tabState.Name)) {
                        $titleMatches = @($context.Candidates | Where-Object {
                            -not [bool]$_.Claimed -and
                            -not [string]::IsNullOrWhiteSpace([string]$_.Title) -and
                            [string]$_.Title -ceq [string]$tabState.Name
                        })

                        if ($titleMatches.Count -eq 1) { $claim = $titleMatches[0] }
                    }

                    if ($null -ne $claim) { $claim.Claimed = $true }
                }
            }
        }

        # 2. Exact bootstrap identity without a usable publication: the shell's
        # own command line names its set/terminal/tab, and the runtime entry
        # maps that identity to this window. Its live PEB directory is then a
        # verified process directory for that exact tab.
        foreach ($candidateProcess in @($context.Candidates | Where-Object {
            $null -ne $identity -and [bool]$identity.Ok -and
            -not [bool]$_.Claimed -and $null -ne $_.Bootstrap
        })) {
            $entry = @($entries | Where-Object {
                [string]$_.SetId -ceq [string]$candidateProcess.Bootstrap.SetId -and
                [string]$_.TerminalId -ceq [string]$candidateProcess.Bootstrap.TerminalId -and
                [string]$_.Record.windowRuntimeId -ceq [string]$identity.WindowRuntimeId
            }) | Select-Object -First 1

            if ($null -eq $entry) { continue }

            $configured = [int]$candidateProcess.Bootstrap.TabIndex

            if ($configured -lt 0 -or $configured -ge @($entry.Record.tabRuntimeIds).Count) { continue }

            $runtimeId = [string]$entry.Record.tabRuntimeIds[$configured]
            $currentIndex = -1

            for ($index = 0; $index -lt $tabStates.Count; $index++) {
                if ([string]$tabStates[$index].RuntimeId -ceq $runtimeId) {
                    $currentIndex = $index
                    break
                }
            }

            if ($currentIndex -lt 0) { continue }

            $tabState = $tabStates[$currentIndex]

            if (-not [string]::IsNullOrWhiteSpace([string]$tabState.Path)) { continue }

            $tabState.Path = [string]$candidateProcess.Cwd
            $tabState.Source = [string]$candidateProcess.Source
            $tabState.Reason = "process"
            $tabState.Status = "verified-live"
            $tabState.SourceIndex = [int]$configured
            $candidateProcess.Claimed = $true
        }

        # 3. Console-title identity for tabs that are not tracked. Exact title
        # equality with a single unclaimed direct shell is safe; duplicate
        # titles stay ambiguous. A final count-based elimination only runs when
        # exactly one unresolved tab and one unclaimed process remain.
        $allTabs = [System.Collections.Generic.List[object]]::new()

        foreach ($otherWindow in @($context.Windows)) {
            $otherIdentity = $context.Identities[$otherWindow.Key]

            if ($null -eq $otherIdentity -or -not [bool]$otherIdentity.Ok) { continue }

            for ($index = 0; $index -lt [int]$otherIdentity.TabCount; $index++) {
                $allTabs.Add([pscustomobject]@{
                    WindowKey = [string]$otherWindow.Key
                    Index     = $index
                    Name      = if ($index -lt @($otherIdentity.TabNames).Count) { [string]$otherIdentity.TabNames[$index] } else { "" }
                }) | Out-Null
            }
        }

        foreach ($tabState in @($tabStates | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.Path) -and -not [string]::IsNullOrWhiteSpace([string]$_.Name) })) {
            $nameTabs = @($allTabs | Where-Object { [string]$_.Name -ceq [string]$tabState.Name })
            $titleMatches = @($context.Candidates | Where-Object {
                -not [bool]$_.Claimed -and
                -not [string]::IsNullOrWhiteSpace([string]$_.Title) -and
                [string]$_.Title -ceq [string]$tabState.Name
            })

            if ($nameTabs.Count -eq 1 -and $titleMatches.Count -eq 1) {
                $titleMatches[0].Claimed = $true
                $tabState.Path = [string]$titleMatches[0].Cwd
                $tabState.Source = [string]$titleMatches[0].Source
                $tabState.Reason = "process"
                $tabState.Status = "verified-live"
            }
            elseif ($titleMatches.Count -gt 1) {
                $tabState.Status = "multiple"
                $tabState.Reason = "multiple-process-directories"
            }
        }

        $unresolved = @($tabStates | Where-Object { [string]::IsNullOrWhiteSpace([string]$_.Path) })
        $unclaimed = @($context.Candidates | Where-Object { -not [bool]$_.Claimed })

        if ($unresolved.Count -eq 1 -and $unclaimed.Count -eq 1) {
            $unresolved[0].Path = [string]$unclaimed[0].Cwd
            $unresolved[0].Source = [string]$unclaimed[0].Source
            $unresolved[0].Reason = "process"
            $unresolved[0].Status = "verified-live"
            $unclaimed[0].Claimed = $true
        }

        $selectedIndex = 0

        try {
            $selectedIndex = [int](& $SelectedTabProvider $window.Hwnd)
        }
        catch {
            $selectedIndex = 0
        }

        $suggested = $null

        if ($selectedIndex -ge 0 -and $selectedIndex -lt $tabStates.Count -and
            -not [string]::IsNullOrWhiteSpace([string]$tabStates[$selectedIndex].Path)) {
            $suggested = $tabStates[$selectedIndex]
        }
        else {
            $suggested = @($tabStates | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.Path) }) | Select-Object -First 1
        }

        $tabCwd = [System.Collections.Generic.List[object]]::new()

        foreach ($tabState in @($tabStates)) {
            $savedPath = ""
            $inputTab = @($window.InputTabs | Where-Object { [int](Get-DevWSProperty -Object $_ -Name "index") -eq [int]$tabState.Index }) | Select-Object -First 1

            if ($null -ne $inputTab) {
                $savedPath = [string](Get-DevWSProperty -Object $inputTab -Name "savedPath")
            }

            $tabCwd.Add([pscustomobject][ordered]@{
                index       = [int]$tabState.Index
                sourceIndex = $tabState.SourceIndex
                path        = $(if ([string]::IsNullOrWhiteSpace([string]$tabState.Path)) { "" } else { [string]$tabState.Path })
                savedPath   = $savedPath
                status      = [string]$tabState.Status
                reason      = [string]$tabState.Reason
                source      = [string]$tabState.Source
            }) | Out-Null
        }

        $candidateModels = [System.Collections.Generic.List[object]]::new()
        $seenCandidates = @{}

        foreach ($candidateModel in @(
            $tabStates | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.Path) } | ForEach-Object {
                [pscustomobject]@{ Path = [string]$_.Path; Source = [string]$_.Source; ProcessId = 0 }
            }
        ) + @($context.Candidates | ForEach-Object {
            [pscustomobject]@{ Path = [string]$_.Cwd; Source = [string]$_.Source; ProcessId = [int]$_.ProcessId }
        })) {
            if ($null -eq $candidateModel -or [string]::IsNullOrWhiteSpace([string]$candidateModel.Path)) { continue }

            $candidateKey = ([string]$candidateModel.Path).TrimEnd('\').ToLowerInvariant()

            if ($seenCandidates.ContainsKey($candidateKey)) { continue }

            $seenCandidates[$candidateKey] = $true
            $candidateModels.Add([pscustomobject][ordered]@{
                path      = [string]$candidateModel.Path
                source    = [string]$candidateModel.Source
                processId = [int]$candidateModel.ProcessId
            }) | Out-Null
        }

        $status = "unavailable"
        $reason = "no-live-directory"

        if ($null -ne $suggested) {
            $status = "verified-live"
            $reason = [string]$suggested.Reason
        }
        elseif (@($tabStates | Where-Object { [string]$_.Status -eq "multiple" }).Count -gt 0) {
            $status = "multiple"
            $reason = "multiple-process-directories"
        }

        if (@($context.Candidates | Where-Object { [string]$_.Source -eq "OpenCode" }).Count -gt 0) {
            $isOpenCode = $true
        }

        $result[[string]$window.Key] = [pscustomobject][ordered]@{
            isOpenCode    = [bool]$isOpenCode
            suggestedPath = $(if ($null -ne $suggested) { [string]$suggested.Path } else { "" })
            cwdStatus     = $status
            cwdReason     = $reason
            cwdCandidates = @($candidateModels.ToArray())
            tabCwd        = @($tabCwd.ToArray())
        }
    }

    return $result
}
