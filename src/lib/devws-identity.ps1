# DevWS terminal identity: HWND validation and discovery.
#
# Discovery is either
#   A. non-creating: validated runtime state, then UI Automation tab names; or
#   B. locator-assisted (see devws-locator.ps1), used by elevated capture and
#      as a fallback where a present window must still be attached to.
# Destructive reset never uses a locator HWND as managed-terminal identity.
#
# A stored HWND is valid only when it still exists, belongs to
# WindowsTerminal, and is associated with the configured windowId tab.
# The pure validators below are unit-testable without any GUI state.

function Test-DevWSProcessNameIsWindowsTerminal {
    param([string]$ProcessName)

    if ([string]::IsNullOrWhiteSpace($ProcessName)) {
        return $false
    }

    $name = $ProcessName.Trim()

    if ($name.EndsWith(".exe", [StringComparison]::OrdinalIgnoreCase)) {
        $name = $name.Substring(0, $name.Length - 4)
    }

    return ($name -ieq "WindowsTerminal")
}

function Test-DevWSHwndAssociation {
    param(
        [Parameter(Mandatory)]
        [string]$WindowId,
        [string]$ExpectedWindowId,
        [string]$ProcessName,
        $TabNames,
        [int]$ExpectedProcessId = 0,
        [AllowEmptyString()][string]$ExpectedProcessStartTimeUtc = "",
        [int]$ProcessId = 0,
        [AllowEmptyString()][string]$ProcessStartTimeUtc = "",
        [switch]$RequireProcess
    )

    # A state entry recorded for another managed terminal never validates.
    if (-not [string]::IsNullOrWhiteSpace($ExpectedWindowId) -and -not ($ExpectedWindowId -ieq $WindowId)) {
        return $false
    }

    if (-not [string]::IsNullOrWhiteSpace($ProcessName)) {
        if (-not (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $ProcessName)) {
            return $false
        }
    }
    elseif ($RequireProcess) {
        return $false
    }

    # Title-independent state identity: the recorded HWND's Windows Terminal
    # process instance (PID + start time) must still match. This remains valid
    # while the user-visible tab titles are automatic or custom.
    if ($ExpectedProcessId -gt 0 -and -not [string]::IsNullOrWhiteSpace($ExpectedProcessStartTimeUtc)) {
        if ($ProcessId -le 0 -or [int]$ProcessId -ne [int]$ExpectedProcessId) {
            return $false
        }

        $expectedStart = [DateTimeOffset]::MinValue
        $actualStart   = [DateTimeOffset]::MinValue

        if (-not [DateTimeOffset]::TryParse($ExpectedProcessStartTimeUtc, [ref]$expectedStart) -or
            -not [DateTimeOffset]::TryParse($ProcessStartTimeUtc, [ref]$actualStart)) {
            return $false
        }

        return ([Math]::Abs(($expectedStart - $actualStart).TotalSeconds) -lt 1)
    }

    # Legacy state without process identity (and title-based recovery) still
    # requires the managed title family.
    if (-not (Test-DevWSTerminalTitleFamily -WindowId $WindowId -TabNames $TabNames)) {
        return $false
    }

    return $true
}

function Select-DevWSTerminalHwndCandidate {
    param(
        [AllowEmptyCollection()]
        $Candidates = @(),
        [Parameter(Mandatory)]
        [string]$WindowId,
        [switch]$RequireProcess
    )

    foreach ($candidate in @($Candidates)) {
        if ($null -eq $candidate) {
            continue
        }

        if (Test-DevWSHwndAssociation `
            -WindowId $WindowId `
            -ExpectedWindowId $candidate.ExpectedWindowId `
            -ProcessName $candidate.ProcessName `
            -TabNames $candidate.TabNames `
            -ExpectedProcessId $(if ($null -ne $candidate.PSObject.Properties['ExpectedProcessId']) { [int]$candidate.ExpectedProcessId } else { 0 }) `
            -ExpectedProcessStartTimeUtc $(if ($null -ne $candidate.PSObject.Properties['ExpectedProcessStartTimeUtc']) { [string]$candidate.ExpectedProcessStartTimeUtc } else { "" }) `
            -ProcessId $(if ($null -ne $candidate.PSObject.Properties['ProcessId']) { [int]$candidate.ProcessId } else { 0 }) `
            -ProcessStartTimeUtc $(if ($null -ne $candidate.PSObject.Properties['ProcessStartTimeUtc']) { [string]$candidate.ProcessStartTimeUtc } else { "" }) `
            -RequireProcess:$RequireProcess) {
            return [pscustomobject]@{
                Hwnd        = [long]$candidate.Hwnd
                ProcessName = $candidate.ProcessName
            }
        }
    }

    return $null
}

function Test-DevWSCreatedTabCount {
    param(
        [Parameter(Mandatory)]
        [int]$ActualCount,
        [Parameter(Mandatory)]
        [int]$ConfiguredCount
    )

    # A freshly created managed window must not hold more tabs than were
    # configured; more means `wt -w` attached to an already-existing window.
    #
    # The count is always a raw TabItem count (duplicates preserved), never a
    # deduplicated name set: every configured tab shares the windowId title.
    #
    # A temporarily lower count is tolerated because UI Automation
    # materialization can lag; callers wait briefly via
    # Wait-DevWSTabCountFromHwnd before applying this guard.
    return ($ActualCount -le $ConfiguredCount)
}

function Get-DevWSHwndCandidate {
    param(
        [Parameter(Mandatory)]
        [long]$Hwnd,
        [string]$ExpectedWindowId
    )

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $null
    }

    $processIdentity = if ($null -ne (Get-Command Get-DevWSWindowProcessIdentity -ErrorAction SilentlyContinue)) {
        Get-DevWSWindowProcessIdentity -Hwnd $Hwnd
    }
    else {
        $null
    }

    return [pscustomobject]@{
        Hwnd                    = $Hwnd
        ExpectedWindowId        = $ExpectedWindowId
        ProcessName             = (Get-DevWSWindowHwndProcessName -Hwnd $Hwnd)
        ProcessId               = if ($null -ne $processIdentity) { [int]$processIdentity.ProcessId } else { 0 }
        ProcessStartTimeUtc     = if ($null -ne $processIdentity) { [string]$processIdentity.ProcessStartTimeUtc } else { "" }
        TabNames                = (Get-DevWSPresentTabNamesFromHwnd -Hwnd $Hwnd)
    }
}

function Get-DevWSTerminalHwnd {
    param(
        [Parameter(Mandatory)]
        [string]$WindowId
    )

    $hwnd = Find-DevWSTerminalTopLevelHwnd -WindowId $WindowId

    if (-not $hwnd) {
        return 0
    }

    # Reuse the shared association validator: a UIA-recovered HWND must pass
    # the same identity requirements as a stored HWND (HWND exists, process is
    # WindowsTerminal, scoped tab association matches windowId). A foreign
    # application exposing a same-named tab must never be accepted.
    $candidate = Get-DevWSHwndCandidate -Hwnd $hwnd
    $selected  = Select-DevWSTerminalHwndCandidate `
        -Candidates @($candidate) `
        -WindowId $WindowId `
        -RequireProcess

    if ($null -eq $selected) {
        return 0
    }

    return [long]$selected.Hwnd
}

function Wait-DevWSTerminalHwnd {
    param(
        [Parameter(Mandatory)]
        [string]$WindowId,
        [int]$TimeoutSeconds = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        $hwnd = Get-DevWSTerminalHwnd -WindowId $WindowId

        if ($hwnd) {
            return $hwnd
        }

        Start-Sleep -Milliseconds 250
    }

    return 0
}

function Get-DevWSResetIdentityConflict {
    # Read-only duplicate-identity check for a positively present reset target.
    # The shared presence snapshot validates the selected state HWND; this
    # additionally refuses if another live Windows Terminal candidate exposes
    # the same managed windowId. It never selects or closes anything.
    param(
        [Parameter(Mandatory)][long]$SelectedHwnd,
        [AllowEmptyCollection()][long[]]$WtHwnds = @(),
        [Parameter(Mandatory)][string]$WindowId,
        $State = $null,
        [AllowEmptyString()][string]$SelectedSetId = "",
        [AllowEmptyString()][string]$SelectedTerminalId = "",
        [scriptblock]$CandidateReader = $null,
        [scriptblock]$ProcessNameProvider = $null
    )

    if ($null -eq $CandidateReader) {
        $CandidateReader = { param([long]$Hwnd) Read-DevWSTerminalHwndTabs -Hwnd $Hwnd }
    }

    if ($null -eq $ProcessNameProvider) {
        $ProcessNameProvider = { param([long]$Hwnd) Get-DevWSWindowHwndProcessName -Hwnd $Hwnd }
    }

    $conflicts = [System.Collections.Generic.List[long]]::new()

    if ($null -ne $State -and
        -not [string]::IsNullOrWhiteSpace($SelectedSetId) -and
        -not [string]::IsNullOrWhiteSpace($SelectedTerminalId)) {
        $selectedKey = Get-DevWSRuntimeTerminalKey -SetId $SelectedSetId -Id $SelectedTerminalId

        foreach ($key in @($State.terminals.Keys)) {
            if ([string]$key -ieq $selectedKey) {
                continue
            }

            $entry = $State.terminals[$key]

            if ($null -ne $entry -and [long]$entry.hwnd -eq $SelectedHwnd) {
                $conflicts.Add([long]$SelectedHwnd) | Out-Null
                break
            }
        }
    }

    foreach ($hwnd in @($WtHwnds)) {
        if ([long]$hwnd -eq $SelectedHwnd) {
            continue
        }

        $processName = [string](& $ProcessNameProvider ([long]$hwnd))

        if (-not (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $processName)) {
            continue
        }

        $read = & $CandidateReader ([long]$hwnd)

        if ($null -eq $read) {
            continue
        }

        $present = if ($null -ne $read.PSObject.Properties["HwndPresent"]) { [bool]$read.HwndPresent } else { [bool]$read.Ok }
        $readOk = if ($null -ne $read.PSObject.Properties["ReadOk"]) { [bool]$read.ReadOk } else { [bool]$read.Ok }

        if (-not $present -or -not $readOk) {
            continue
        }

        $names = if ($null -ne $read.PSObject.Properties["TabNames"]) { @($read.TabNames) } else { @() }

        if (Test-DevWSTerminalTitleFamily -WindowId $WindowId -TabNames $names) {
            $conflicts.Add([long]$hwnd) | Out-Null
        }
    }

    $conflictList = @($conflicts | Sort-Object)
    $diagnostic = if ($conflictList.Count -eq 0) {
        $null
    }
    else {
        "managed windowId '$WindowId' is exposed by the selected HWND $SelectedHwnd and conflicting HWND(s) $($conflictList -join ', ')"
    }

    return [pscustomobject]@{
        Conflict   = ($conflictList.Count -gt 0)
        Hwnds      = $conflictList
        Diagnostic = $diagnostic
    }
}

function Test-DevWSResetTargetIdentity {
    # Narrow TOCTOU revalidation run immediately before the destructive close.
    # It re-observes the EXACT selected HWND and requires that it still exists,
    # still belongs to WindowsTerminal, and either still exposes the canonical
    # managed title family (legacy state) or still belongs to the recorded
    # Windows Terminal process instance (title-independent state).
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [Parameter(Mandatory)][string]$WindowId,
        [int]$ExpectedProcessId = 0,
        [AllowEmptyString()][string]$ExpectedProcessStartTimeUtc = "",
        [scriptblock]$HwndExistsProvider = $null,
        [scriptblock]$ProcessNameProvider = $null,
        [scriptblock]$TabReadProvider = $null
    )

    if ($null -eq $HwndExistsProvider) {
        $HwndExistsProvider = { param([long]$Target) Test-DevWSWindowHwnd -Hwnd $Target }
    }

    if ($null -eq $ProcessNameProvider) {
        $ProcessNameProvider = { param([long]$Target) Get-DevWSWindowHwndProcessName -Hwnd $Target }
    }

    if ($null -eq $TabReadProvider) {
        $TabReadProvider = { param([long]$Target) Read-DevWSTerminalHwndTabs -Hwnd $Target }
    }

    if (-not (& $HwndExistsProvider $Hwnd)) {
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "hwnd-gone"
            Diagnostic = "HWND $Hwnd no longer exists immediately before the destructive close"
        }
    }

    $processName = [string](& $ProcessNameProvider $Hwnd)

    if (-not (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $processName)) {
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "process-mismatch"
            Diagnostic = "HWND $Hwnd is owned by '$processName', not WindowsTerminal"
        }
    }

    if ($ExpectedProcessId -gt 0 -and -not [string]::IsNullOrWhiteSpace($ExpectedProcessStartTimeUtc)) {
        if (-not (Test-DevWSWindowProcessIdentity -Hwnd $Hwnd -ProcessId $ExpectedProcessId -ProcessStartTimeUtc $ExpectedProcessStartTimeUtc)) {
            return [pscustomobject]@{
                Ok         = $false
                Reason     = "process-identity-mismatch"
                Diagnostic = "HWND $Hwnd no longer belongs to the recorded Windows Terminal process instance"
            }
        }

        return [pscustomobject]@{
            Ok         = $true
            Reason     = "verified-process-identity"
            Diagnostic = $null
        }
    }

    $read = & $TabReadProvider $Hwnd

    if ($null -eq $read) {
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "unreadable"
            Diagnostic = "HWND $Hwnd tab observation returned no result"
        }
    }

    $present = if ($null -ne $read.PSObject.Properties["HwndPresent"]) { [bool]$read.HwndPresent } else { [bool]$read.Ok }
    $readOk = if ($null -ne $read.PSObject.Properties["ReadOk"]) { [bool]$read.ReadOk } else { [bool]$read.Ok }

    if (-not $present) {
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "hwnd-gone"
            Diagnostic = "HWND $Hwnd disappeared during the destructive-close revalidation"
        }
    }

    if (-not $readOk) {
        $kind = if ($null -ne $read.PSObject.Properties["ErrorKind"]) { [string]$read.ErrorKind } else { "unreadable" }
        $errorText = if ($null -ne $read.PSObject.Properties["Error"]) { [string]$read.Error } else { "" }
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "unreadable"
            Diagnostic = "HWND $Hwnd tab observation failed ($kind; $errorText)"
        }
    }

    $names = if ($null -ne $read.PSObject.Properties["TabNames"]) { @($read.TabNames) } else { @() }

    if (-not (Test-DevWSTerminalTitleFamily -WindowId $WindowId -TabNames $names)) {
        return [pscustomobject]@{
            Ok         = $false
            Reason     = "title-family-mismatch"
            Diagnostic = "HWND $Hwnd no longer exposes the canonical managed title family for '$WindowId'"
        }
    }

    return [pscustomobject]@{
        Ok         = $true
        Reason     = "verified"
        Diagnostic = $null
    }
}

function Get-DevWSResetPreflightDecision {
    # Pure decision used by the elevated reset worker BEFORE any destructive
    # close. The observation must come from the structured presence snapshot;
    # a locator HWND or a Win32 title match is never sufficient identity.
    param(
        [AllowNull()]$Observation,
        [string]$TerminalId = '',
        [string]$WindowId = ''
    )

    $label = if ([string]::IsNullOrWhiteSpace($TerminalId) -and [string]::IsNullOrWhiteSpace($WindowId)) {
        "terminal"
    }
    elseif ([string]::IsNullOrWhiteSpace($TerminalId)) {
        "terminal '$WindowId'"
    }
    elseif ([string]::IsNullOrWhiteSpace($WindowId)) {
        "terminal '$TerminalId'"
    }
    else {
        "terminal '$TerminalId' ($WindowId)"
    }

    if ($null -eq $Observation) {
        return [pscustomobject]@{
            Action     = "refuse"
            Hwnd       = [long]0
            State      = "failed"
            Reason     = "observation-missing"
            Diagnostic = "no structured presence observation was available"
            Message    = "Refusing to reset ${label}: no structured presence observation was available before the destructive close."
        }
    }

    $state = [string]$Observation.State
    $diagnostic = if ($null -ne $Observation.PSObject.Properties["Diagnostic"]) { [string]$Observation.Diagnostic } else { "" }

    if (-not [string]::IsNullOrWhiteSpace($TerminalId) -and
        $null -ne $Observation.PSObject.Properties["TerminalId"] -and
        [string]$Observation.TerminalId -cne $TerminalId) {
        return [pscustomobject]@{
            Action     = "refuse"
            Hwnd       = [long]0
            State      = $state
            Reason     = "observation-correlation-mismatch"
            Diagnostic = $diagnostic
            Message    = "Refusing to reset ${label}: the presence observation names terminal '$($Observation.TerminalId)'."
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($WindowId) -and
        $null -ne $Observation.PSObject.Properties["WindowId"] -and
        [string]$Observation.WindowId -cne $WindowId) {
        return [pscustomobject]@{
            Action     = "refuse"
            Hwnd       = [long]0
            State      = $state
            Reason     = "observation-correlation-mismatch"
            Diagnostic = $diagnostic
            Message    = "Refusing to reset ${label}: the presence observation names windowId '$($Observation.WindowId)'."
        }
    }

    $detail = if ([string]::IsNullOrWhiteSpace($diagnostic)) { "" } else { " $diagnostic" }

    switch ($state) {
        "present" {
            $hwnd = [long]$Observation.Hwnd

            if ($hwnd -le 0) {
                return [pscustomobject]@{
                    Action     = "refuse"
                    Hwnd       = [long]0
                    State      = $state
                    Reason     = "present-without-hwnd"
                    Diagnostic = $diagnostic
                    Message    = "Refusing to reset ${label}: the terminal was classified present without a live HWND."
                }
            }

            return [pscustomobject]@{
                Action              = "close-recreate"
                Hwnd                = $hwnd
                State               = $state
                Reason              = "verified-present"
                Diagnostic          = $diagnostic
                ProcessId           = if ($null -ne $Observation.PSObject.Properties["ProcessId"]) { [int]$Observation.ProcessId } else { 0 }
                ProcessStartTimeUtc = if ($null -ne $Observation.PSObject.Properties["ProcessStartTimeUtc"]) { [string]$Observation.ProcessStartTimeUtc } else { "" }
                Message             = $null
            }
        }
        "missing" {
            return [pscustomobject]@{
                Action     = "recreate"
                Hwnd       = [long]0
                State      = $state
                Reason     = "missing"
                Diagnostic = $diagnostic
                Message    = $null
            }
        }
        "inaccessible" {
            return [pscustomobject]@{
                Action     = "refuse"
                Hwnd       = [long]0
                State      = $state
                Reason     = "inaccessible"
                Diagnostic = $diagnostic
                Message    = "Refusing to reset ${label}: the terminal is inaccessible and its managed identity could not be verified before the destructive close.$detail"
            }
        }
        "ambiguous" {
            return [pscustomobject]@{
                Action     = "refuse"
                Hwnd       = [long]0
                State      = $state
                Reason     = "ambiguous"
                Diagnostic = $diagnostic
                Message    = "Refusing to reset ${label}: the terminal identity is ambiguous.$detail"
            }
        }
        "failed" {
            return [pscustomobject]@{
                Action     = "refuse"
                Hwnd       = [long]0
                State      = $state
                Reason     = "failed"
                Diagnostic = $diagnostic
                Message    = "Refusing to reset ${label}: terminal presence observation failed.$detail"
            }
        }
        default {
            return [pscustomobject]@{
                Action     = "refuse"
                Hwnd       = [long]0
                State      = $state
                Reason     = "unknown-observation-state"
                Diagnostic = $diagnostic
                Message    = "Refusing to reset ${label}: the presence observation state '$state' is not a verified present or genuinely missing terminal.$detail"
            }
        }
    }
}

function Resolve-DevWSTerminalHwnd {
    param(
        [Parameter(Mandatory)]
        [string]$WindowId,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$SetId,
        $State,
        [string]$TerminalId
    )

    # 1. Validated runtime state, scoped by set + terminal id so duplicate item
    #    ids in different sets can never share a cached HWND.
    if ($null -ne $State -and -not [string]::IsNullOrWhiteSpace($TerminalId)) {
        $entry = Get-DevWSRuntimeTerminal -State $State -SetId $SetId -Id $TerminalId

        if ($null -ne $entry -and $entry.hwnd) {
            $candidate = Get-DevWSHwndCandidate -Hwnd ([long]$entry.hwnd) -ExpectedWindowId $entry.windowId

            if ($null -ne $candidate) {
                $candidate | Add-Member -NotePropertyName ExpectedProcessId -NotePropertyValue ([int]$entry.processId) -Force
                $candidate | Add-Member -NotePropertyName ExpectedProcessStartTimeUtc -NotePropertyValue ([string]$entry.processStartTimeUtc) -Force
            }

            $selected  = Select-DevWSTerminalHwndCandidate `
                -Candidates @($candidate) `
                -WindowId $WindowId `
                -RequireProcess

            if ($null -ne $selected) {
                return [pscustomobject]@{
                    Status = "present"
                    Hwnd   = [long]$selected.Hwnd
                    Source = "state"
                }
            }
        }
    }

    # 2. Non-creating UI Automation discovery by the durable windowId.
    $hwnd = Get-DevWSTerminalHwnd -WindowId $WindowId

    if ($hwnd) {
        return [pscustomobject]@{
            Status = "present"
            Hwnd   = [long]$hwnd
            Source = "uia"
        }
    }

    return [pscustomobject]@{
        Status = "missing"
        Hwnd   = $null
        Source = $null
    }
}
