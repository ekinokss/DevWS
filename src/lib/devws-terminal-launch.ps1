# DevWS canonical terminal launch policy (Stage 2 two-warm-host architecture).
#
# ONE implementation of elevated managed-terminal planning, kickoff and
# completion. Both the persistent elevated broker
# (workers\elevated-broker.ps1) and the task-driven fallback worker
# (workers\elevated.ps1) call these functions; no terminal launch policy is
# duplicated anywhere else.
#
# Planning contract (side-effect free):
#   - state-first validation: a validated set-scoped runtime-state HWND makes a
#     terminal present/state and can never later be reclassified missing;
#   - a live but unreadable state or candidate HWND is `inaccessible`, never
#     `missing`, and the launch planner refuses creation for it;
#   - one fast native CASCADIA_HOSTING_WINDOW_CLASS enumeration;
#   - zero unmatched WT candidates => unresolved terminals are missing with no
#     UI Automation traversal at all (fast-missing);
#   - only unmatched candidate HWNDs receive managed per-HWND UI Automation
#     reads (never a global desktop scan, never raw IUIAutomation COM);
#   - an initializing WT window that momentarily exposes zero tabs is retried
#     boundedly before any conclusion (never attach to an existing window);
#   - duplicate windowId across distinct HWNDs is an explicit `ambiguous`
#     refusal (state HWND wins only when it itself validates); it is never
#     `missing` and never a first-match;
#   - the plan carries a cheap WT-generation token (sorted top-level HWND set)
#     revalidated immediately before kickoff.
#
# Each terminal record is built exactly once with final classification values;
# no ordered-dictionary/object is mutated after a copy is taken.
#
# Kickoff: one ProcessStartInfo WT invocation per missing terminal, back to
# back, exact argument boundaries, no waits.
#
# Completion: ONE shared polling loop resolves every pending windowId from one
# batch snapshot per tick; per-terminal failure aggregation stays in configured
# order.

$script:DevWSTerminalLaunchIdentityTimeoutSecondsDefault = 15
$script:DevWSTerminalLaunchPollMillisecondsDefault       = 250
$script:DevWSTerminalEmptyTabRetryCountDefault           = 2
$script:DevWSTerminalEmptyTabRetryDelayMilliseconds      = 250

function Test-DevWSTerminalTopLevelHwnd {
    # Exact-HWND class check for a state-associated window that was not in the
    # class-scoped candidate enumeration. No UI Automation and no mutation.
    param([Parameter(Mandatory)][long]$Hwnd)

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $false
    }

    Initialize-DevWSNativeRuntime
    return [bool][DevWSTerminalNative]::IsWindowsTerminalTopLevelHwnd([long]$Hwnd)
}

function Get-DevWSTerminalTopLevelHwnds {
    # Fast class-scoped enumeration; the filter runs in C#.
    Initialize-DevWSNativeRuntime
    return [long[]][DevWSTerminalNative]::GetWindowsTerminalTopLevelHwnds()
}

function Read-DevWSTerminalHwndTabs {
    # One managed per-HWND UI Automation read. The result distinguishes HWND
    # liveness from successful tab observation and preserves bounded retries
    # for genuine Windows Terminal initialization. A failed or still-empty read
    # is not evidence of absence.
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [int]$EmptyRetryCount = $script:DevWSTerminalEmptyTabRetryCountDefault,
        [int]$EmptyRetryDelayMilliseconds = $script:DevWSTerminalEmptyTabRetryDelayMilliseconds,
        [scriptblock]$TabReadProvider = $null
    )

    if ($null -eq $TabReadProvider) {
        $TabReadProvider = { param([long]$ReadHwnd) Get-DevWSTabReadResultFromHwnd -Hwnd $ReadHwnd }
    }

    $attempt = 0

    while ($true) {
        $read = & $TabReadProvider $Hwnd

        $hasHwndPresent = $null -ne $read.PSObject.Properties["HwndPresent"]
        $hasReadOk      = $null -ne $read.PSObject.Properties["ReadOk"]
        $hasComplete    = $null -ne $read.PSObject.Properties["Complete"]

        $hwndPresent = if ($hasHwndPresent) { [bool]$read.HwndPresent } else { [bool]$read.Ok }
        $readOk      = if ($hasReadOk) { [bool]$read.ReadOk } else { [bool]$read.Ok }
        $complete    = if ($hasComplete) { [bool]$read.Complete } else { $true }
        $rawCount    = [int]$read.RawCount
        $nameFailures = if ($null -ne $read.PSObject.Properties["NameReadFailures"]) { [int]$read.NameReadFailures } else { 0 }

        if ($hwndPresent -and $readOk -and $rawCount -gt 0 -and $complete -and $nameFailures -eq 0) { break }
        if (-not $hwndPresent) { break }
        if (-not $readOk) { break }
        if ($attempt -ge $EmptyRetryCount) { break }

        $attempt++
        Start-Sleep -Milliseconds $EmptyRetryDelayMilliseconds
    }

    $tabNames = $read.TabNames

    if ($null -eq $tabNames) {
        $tabNames = New-DevWSPresentTabNameSet -Names @()
    }

    return [pscustomobject]@{
        Ok               = [bool]$hwndPresent
        HwndPresent      = [bool]$hwndPresent
        ReadOk           = [bool]$readOk
        Complete         = [bool]$complete
        TabNames         = $tabNames
        RawCount         = [int]$rawCount
        NameReadFailures = [int]$nameFailures
        EmptyRetries     = $attempt
        ErrorKind        = if ($null -ne $read.PSObject.Properties["ErrorKind"]) { [string]$read.ErrorKind } else { "none" }
        Error            = if ($null -ne $read.PSObject.Properties["Error"]) { [string]$read.Error } else { $null }
    }
}

function Get-DevWSTerminalWindowSnapshot {
    # One batch snapshot: every current WT top-level HWND with its process name,
    # tab-name set and raw tab count.
    param([long[]]$WtHwnds)

    if (-not $PSBoundParameters.ContainsKey("WtHwnds")) {
        $WtHwnds = Get-DevWSTerminalTopLevelHwnds
    }

    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($hwnd in @($WtHwnds)) {
        $read = Read-DevWSTerminalHwndTabs -Hwnd $hwnd

        $entries.Add([pscustomobject]@{
            Hwnd        = [long]$hwnd
            ProcessName = (Get-DevWSWindowHwndProcessName -Hwnd $hwnd)
            TabNames    = $read.TabNames
            RawCount    = [int]$read.RawCount
        }) | Out-Null
    }

    return $entries.ToArray()
}

function Get-DevWSConfiguredTabRuntimeMapping {
    # Map live tab runtime ids back onto the configured tab index space.
    #
    # StoredRuntimeIds (when present) is authoritative and already in
    # configured order. The helper preserves those associations across visual
    # reordering and returns empty slots for removed tabs; it never renumbers
    # by current position. Without stored ids, the legacy canonical managed
    # titles provide the configured index for each tab. Ambiguous/unreadable
    # title attribution is reported as not verified so callers preserve the
    # previous state instead of persisting a guessed mapping.
    param(
        [Parameter(Mandatory)][string]$WindowId,
        [Parameter(Mandatory)][int]$ConfiguredTabCount,
        [AllowEmptyCollection()][string[]]$StoredRuntimeIds = @(),
        [AllowEmptyCollection()][object[]]$Entries = @(),
        [bool]$RuntimeReadComplete = $true
    )

    $entryList = @($Entries)
    $mapping = [string[]]::new([Math]::Max(0, $ConfiguredTabCount))
    $missing = [System.Collections.Generic.List[int]]::new()
    $duplicates = [System.Collections.Generic.List[int]]::new()
    $unverified = [System.Collections.Generic.List[int]]::new()
    $extra = [System.Collections.Generic.List[string]]::new()

    $stored = @($StoredRuntimeIds | ForEach-Object { [string]$_ })
    $useStored = (@($stored).Count -gt 0)

    if ($useStored -and -not $RuntimeReadComplete) {
        # An incomplete tab read must not look like removal. Preserve every
        # stored configured-slot id exactly; the caller can decide whether the
        # operation (for example destructive reset finalization) can continue.
        $preserved = [string[]]::new([Math]::Max(0, $ConfiguredTabCount))

        for ($i = 0; $i -lt $ConfiguredTabCount; $i++) {
            if ($i -lt $stored.Count) {
                $preserved[$i] = [string]$stored[$i]
            }
        }

        return [pscustomobject]@{
            Ok                         = $true
            Complete                   = $false
            Mapping                    = @($preserved)
            MatchedConfiguredCount     = @($preserved | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
            MissingConfiguredIndexes   = @()
            DuplicateConfiguredIndexes = @()
            UnverifiedConfiguredIndexes = @()
            ExtraRuntimeIds            = @()
            Source                     = "stored-preserved"
        }
    }

    if ($useStored) {
        $storedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $currentCounts = @{}

        foreach ($id in $stored) {
            if (-not [string]::IsNullOrWhiteSpace($id)) {
                [void]$storedSet.Add($id)
            }
        }

        foreach ($entry in $entryList) {
            $id = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties["RuntimeId"]) { [string]$entry.RuntimeId } else { "" }

            if (-not [string]::IsNullOrWhiteSpace($id)) {
                if (-not $currentCounts.ContainsKey($id)) { $currentCounts[$id] = 0 }
                $currentCounts[$id]++
            }
        }

        for ($i = 0; $i -lt $ConfiguredTabCount; $i++) {
            $id = if ($i -lt $stored.Count) { [string]$stored[$i] } else { "" }

            if ([string]::IsNullOrWhiteSpace($id)) {
                $missing.Add($i) | Out-Null
                continue
            }

            $count = if ($currentCounts.ContainsKey($id)) { [int]$currentCounts[$id] } else { 0 }

            if ($count -eq 1) {
                $mapping[$i] = $id
            }
            elseif ($count -eq 0) {
                $missing.Add($i) | Out-Null
            }
            else {
                $duplicates.Add($i) | Out-Null
            }
        }

        foreach ($id in @($currentCounts.Keys)) {
            if (-not $storedSet.Contains([string]$id)) {
                $extra.Add([string]$id) | Out-Null
            }
        }

        return [pscustomobject]@{
            Ok                         = ($duplicates.Count -eq 0)
            Complete                   = $RuntimeReadComplete
            Mapping                    = @($mapping)
            MatchedConfiguredCount     = @($mapping | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
            MissingConfiguredIndexes   = @($missing.ToArray())
            DuplicateConfiguredIndexes = @($duplicates.ToArray())
            UnverifiedConfiguredIndexes = @($unverified.ToArray())
            ExtraRuntimeIds            = @($extra.ToArray())
            Source                     = "stored"
        }
    }

    $byIndex = @{}
    $managedCount = 0

    foreach ($entry in $entryList) {
        if ($null -eq $entry) {
            continue
        }

        $name = if ($null -ne $entry.PSObject.Properties["Name"]) { [string]$entry.Name } else { "" }
        $id   = if ($null -ne $entry.PSObject.Properties["RuntimeId"]) { [string]$entry.RuntimeId } else { "" }

        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }

        $resolved = Resolve-DevWSTerminalTabTitle -WindowId $WindowId -Title $name

        if (-not [bool]$resolved.IsManaged) {
            continue
        }

        $managedCount++
        $configured = [int]$resolved.TabIndex

        if ($configured -lt 0 -or $configured -ge $ConfiguredTabCount) {
            $extra.Add($id) | Out-Null
            continue
        }

        if ([string]::IsNullOrWhiteSpace($id)) {
            $unverified.Add($configured) | Out-Null
            continue
        }

        if ($byIndex.ContainsKey($configured)) {
            $duplicates.Add($configured) | Out-Null
            continue
        }

        $byIndex[$configured] = $id
    }

    for ($i = 0; $i -lt $ConfiguredTabCount; $i++) {
        if ($byIndex.ContainsKey($i)) {
            $mapping[$i] = [string]$byIndex[$i]
        }
        else {
            $missing.Add($i) | Out-Null
        }
    }

    return [pscustomobject]@{
        Ok                         = ($managedCount -gt 0 -and $duplicates.Count -eq 0 -and $unverified.Count -eq 0)
        Complete                   = $true
        Mapping                    = @($mapping)
        MatchedConfiguredCount     = @($mapping | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        MissingConfiguredIndexes   = @($missing.ToArray())
        DuplicateConfiguredIndexes = @($duplicates.ToArray())
        UnverifiedConfiguredIndexes = @($unverified.ToArray())
        ExtraRuntimeIds            = @($extra.ToArray())
        Source                     = "title"
    }
}

function New-DevWSTerminalPlanRecord {
    # One terminal plan record, built once with final values. ApplyGeometry
    # and Layout are the FROZEN placement decision for this record: production
    # callers supply explicit placements; direct callers without a placement
    # map keep the historical default (move=true, Terminal.layout).
    param(
        [Parameter(Mandatory)][int]$Order,
        [Parameter(Mandatory)]$Terminal,
        [Parameter(Mandatory)][string]$SetId,
        [Parameter(Mandatory)][ValidateSet("present", "missing", "ambiguous", "failed")][string]$State,
        [string]$Source,
        [long]$Hwnd = 0,
        [int]$ProcessId = 0,
        [AllowEmptyString()][string]$ProcessStartTimeUtc = "",
        [AllowEmptyString()][string]$WindowRuntimeId = "",
        [AllowEmptyCollection()][string[]]$TabRuntimeIds = @(),
        [bool]$WindowRuntimeVerified = $false,
        [bool]$TitleFamilyVerified = $false,
        $TrackingContexts = $null,
        [AllowNull()][string[]]$CreateArguments = $null,
        [string]$Diagnostic = $null,
        [string]$Error = $null,
        [bool]$ApplyGeometry = $true,
        [AllowNull()]$Layout = $null
    )

    return [pscustomobject]@{
        Order           = $Order
        Terminal        = $Terminal
        TerminalId      = [string]$Terminal.id
        SetId           = $SetId
        WindowId        = [string]$Terminal.windowId
        ActiveTab       = [int]$Terminal.activeTab
        State           = $State
        Source          = $Source
        Hwnd            = [long]$Hwnd
        ProcessId       = [int]$ProcessId
        ProcessStartTimeUtc = [string]$ProcessStartTimeUtc
        WindowRuntimeId = [string]$WindowRuntimeId
        TabRuntimeIds   = @($TabRuntimeIds)
        WindowRuntimeVerified = [bool]$WindowRuntimeVerified
        TitleFamilyVerified   = [bool]$TitleFamilyVerified
        TrackingContexts = $TrackingContexts
        CreateArguments = $CreateArguments
        Diagnostic      = $Diagnostic
        Error           = $Error
        ApplyGeometry   = $ApplyGeometry
        Layout          = if ($null -ne $Layout) { $Layout } else { $Terminal.layout }
    }
}

function Test-DevWSTerminalPlacementRecords {
    # Shape validation for caller-supplied terminal placement records. This is
    # the ONE wire-shape parser (broker protocol, Helper request file and
    # reset request file all reuse it); correlation against configured
    # terminals lives in Resolve-DevWSTerminalPlacementPayload. Never touches
    # monitor/profile policy.
    #
    # Returns Ok/Error/Records. A record is:
    #   { "id": "<stable id>", "move": true, "x": 0, "y": 0, "w": 100, "h": 50 }
    #   { "id": "<stable id>", "move": false }
    param([AllowNull()]$Records)

    if ($null -eq $Records) {
        return [pscustomobject]@{ Ok = $false; Error = "terminalPlacements must be an array of placement records"; Records = @() }
    }

    if ($Records -isnot [array]) {
        return [pscustomobject]@{ Ok = $false; Error = "terminalPlacements must be an array of placement records"; Records = @() }
    }

    $validated = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $index = 0

    foreach ($record in @($Records)) {
        $label = "terminalPlacements[$index]"

        if ($null -eq $record -or $record -isnot [System.Management.Automation.PSCustomObject]) {
            return [pscustomobject]@{ Ok = $false; Error = "$label must be a JSON object"; Records = @() }
        }

        foreach ($property in @($record.PSObject.Properties)) {
            if (@("id", "move", "x", "y", "w", "h") -notcontains [string]$property.Name) {
                return [pscustomobject]@{ Ok = $false; Error = "$label has an unsupported field '$($property.Name)'"; Records = @() }
            }
        }

        $idProperty = $record.PSObject.Properties["id"]

        if ($null -eq $idProperty -or $idProperty.Value -isnot [string] -or
            [string]::IsNullOrWhiteSpace([string]$idProperty.Value) -or
            ([string]$idProperty.Value).Length -gt 200 -or
            -not (Test-DevWSStableIdSyntax -Id ([string]$idProperty.Value))) {
            return [pscustomobject]@{ Ok = $false; Error = "$label 'id' must be a non-empty stable identifier"; Records = @() }
        }

        $id = [string]$idProperty.Value

        if (-not $seen.Add($id)) {
            return [pscustomobject]@{ Ok = $false; Error = "terminalPlacements repeats terminal id '$id'"; Records = @() }
        }

        $moveProperty = $record.PSObject.Properties["move"]

        if ($null -eq $moveProperty -or $moveProperty.Value -isnot [bool]) {
            return [pscustomobject]@{ Ok = $false; Error = "$label 'move' must be a boolean"; Records = @() }
        }

        $move = [bool]$moveProperty.Value

        $xProperty = $record.PSObject.Properties["x"]
        $yProperty = $record.PSObject.Properties["y"]
        $wProperty = $record.PSObject.Properties["w"]
        $hProperty = $record.PSObject.Properties["h"]

        if (-not $move) {
            foreach ($geometryProperty in @($xProperty, $yProperty, $wProperty, $hProperty)) {
                if ($null -ne $geometryProperty) {
                    return [pscustomobject]@{ Ok = $false; Error = "$label must not carry geometry when move is false"; Records = @() }
                }
            }

            $validated.Add([pscustomobject]@{ Id = $id; Move = $false; X = 0; Y = 0; W = 0; H = 0 }) | Out-Null
            $index++
            continue
        }

        if ($null -eq $xProperty -or -not (Test-DevWSInteger $xProperty.Value) -or
            $null -eq $yProperty -or -not (Test-DevWSInteger $yProperty.Value) -or
            $null -eq $wProperty -or -not (Test-DevWSInteger $wProperty.Value) -or
            $null -eq $hProperty -or -not (Test-DevWSInteger $hProperty.Value) -or
            [int]$wProperty.Value -le 0 -or [int]$hProperty.Value -le 0) {
            return [pscustomobject]@{ Ok = $false; Error = "$label requires integer x, y and positive integer w, h when move is true"; Records = @() }
        }

        $validated.Add([pscustomobject]@{
            Id   = $id
            Move = $true
            X    = [int]$xProperty.Value
            Y    = [int]$yProperty.Value
            W    = [int]$wProperty.Value
            H    = [int]$hProperty.Value
        }) | Out-Null

        $index++
    }

    return [pscustomobject]@{ Ok = $true; Error = $null; Records = @($validated.ToArray()) }
}

function Resolve-DevWSTerminalPlacementPayload {
    # Shared validation/correlation of caller-supplied terminal placement
    # records against configured terminal definitions (broker prepare
    # payload, Helper request file, reset request file). Elevated hosts
    # receive final geometry decisions only; this function never samples
    # monitors and never resolves profiles.
    #
    # Modes:
    #   legacy ($null records)   - every configured terminal with the
    #                              historical default (move=true,
    #                              Terminal.layout); exact by construction.
    #   -RequireExactMembership  - launch: exactly one record per enabled
    #                              configured terminal.
    #   subset (default)         - reset: every record must name a configured
    #                              terminal; unlisted terminals are untouched.
    #
    # Returns:
    #   Terminals  - configured definitions targeted by the records
    #                (configured order)
    #   Placements - case-insensitive id -> { ApplyGeometry; Layout }
    param(
        [AllowNull()]$Placements,
        [AllowEmptyCollection()][object[]]$Terminals = @(),
        [switch]$RequireExactMembership
    )

    $terminalList = @($Terminals)
    $map = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)

    if ($null -eq $Placements) {
        foreach ($terminal in $terminalList) {
            $map[[string]$terminal.id] = [pscustomobject]@{
                ApplyGeometry = $true
                Layout        = $terminal.layout
            }
        }

        return [pscustomobject]@{
            Terminals  = @($terminalList)
            Placements = $map
        }
    }

    $validation = Test-DevWSTerminalPlacementRecords -Records $Placements

    if (-not $validation.Ok) {
        throw "Invalid terminal placement payload: $($validation.Error)."
    }

    foreach ($record in @($validation.Records)) {
        $layout = $null

        if ([bool]$record.Move) {
            $layout = [pscustomobject]@{
                x = [int]$record.X
                y = [int]$record.Y
                w = [int]$record.W
                h = [int]$record.H
            }
        }

        $map[[string]$record.Id] = [pscustomobject]@{
            ApplyGeometry = [bool]$record.Move
            Layout        = $layout
        }
    }

    # Correlation: every record must name a configured terminal.
    foreach ($id in @($map.Keys)) {
        $known = $false

        foreach ($terminal in $terminalList) {
            if (([string]$terminal.id) -ieq [string]$id) { $known = $true; break }
        }

        if (-not $known) {
            throw "No configured terminal with id '$id' exists in the target set (configured: $(@($terminalList | ForEach-Object { [string]$_.id }) -join ', '))."
        }
    }

    # Launch mode: every configured terminal must have a record; never guess.
    if ($RequireExactMembership) {
        foreach ($terminal in $terminalList) {
            if (-not $map.Contains([string]$terminal.id)) {
                throw "Terminal '$([string]$terminal.id)' has no placement record; refusing to guess geometry."
            }
        }
    }

    $selected = [System.Collections.Generic.List[object]]::new()

    foreach ($terminal in $terminalList) {
        if ($map.Contains([string]$terminal.id)) {
            $selected.Add($terminal) | Out-Null
        }
    }

    return [pscustomobject]@{
        Terminals  = @($selected.ToArray())
        Placements = $map
    }
}

function Get-DevWSTerminalLaunchPlacement {
    # Frozen placement lookup for one terminal; the historical default
    # (move=true, Terminal.layout) applies for direct callers that supply no
    # explicit placement map or omit a terminal.
    param(
        [AllowNull()]$Placements,
        [AllowEmptyString()][string]$TerminalId,
        $Terminal
    )

    if ($null -ne $Placements -and $Placements.Contains($TerminalId)) {
        return $Placements[$TerminalId]
    }

    return [pscustomobject]@{
        ApplyGeometry = $true
        Layout        = $Terminal.layout
    }
}

function Get-DevWSTerminalPresenceSnapshot {
    # Pure read-only terminal classification for one resolved set (the launch
    # plan's Steps 1-2): state-first exact validation against the set-scoped
    # runtime cache, one shared WT candidate/tab-read cache, the fast-missing
    # optimization, and duplicate-windowId ambiguity. NEVER creates cwd
    # tracking contexts or creation arguments and never writes state.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        $State = $null,
        [AllowNull()][object[]]$Terminals = $null,
        [long[]]$WtHwnds,
        [scriptblock]$CandidateReader = $null,
        [scriptblock]$ProcessNameProvider = $null,
        [scriptblock]$HwndExistsProvider = $null,
        [scriptblock]$HwndValidator = $null,
        [scriptblock]$RuntimeIdentityProvider = $null,
        [scriptblock]$ProcessIdentityProvider = $null
    )

    $target = Resolve-DevWSLifecycleTarget -Config $Config -SetId $SetId

    if ($null -eq $Terminals) {
        $Terminals = @(Get-DevWSWindows -Config $Config -Type "terminal" -EnabledOnly -Set $target.Set)
    }

    $terminalList = @($Terminals)

    Assert-DevWSElevatedTerminals -Terminals $terminalList

    if (-not $PSBoundParameters.ContainsKey("WtHwnds")) {
        # No terminals means no window candidates are needed at all; never pay
        # a native enumeration (or require the native runtime) for nothing.
        # @(...) keeps a zero-window enumeration a genuinely EMPTY array:
        # a bare empty result would bind $null and @($null) is a one-element
        # array, which would fabricate a ghost candidate and defeat fast-missing.
        $WtHwnds = @(if ($terminalList.Count -gt 0) { Get-DevWSTerminalTopLevelHwnds } else { @() })
    }

    $wtSet = [System.Collections.Generic.HashSet[long]]::new()
    $accounted = [System.Collections.Generic.HashSet[long]]::new()

    $resolvedWtHwnds = [System.Collections.Generic.List[long]]::new()
    foreach ($hwnd in @($WtHwnds)) {
        [void]$wtSet.Add([long]$hwnd)
        $resolvedWtHwnds.Add([long]$hwnd) | Out-Null
    }

    if ($null -eq $CandidateReader) {
        $CandidateReader = { param([long]$Hwnd) Read-DevWSTerminalHwndTabs -Hwnd $Hwnd }
    }

    if ($null -eq $ProcessNameProvider) {
        $ProcessNameProvider = { param([long]$Hwnd) Get-DevWSWindowHwndProcessName -Hwnd $Hwnd }
    }

    if ($null -eq $HwndExistsProvider) {
        $HwndExistsProvider = { param([long]$Hwnd) Test-DevWSWindowHwnd -Hwnd $Hwnd }
    }

    if ($null -eq $HwndValidator) {
        $HwndValidator = { param([long]$Hwnd) Test-DevWSTerminalTopLevelHwnd -Hwnd $Hwnd }
    }

    if ($null -eq $RuntimeIdentityProvider) {
        $RuntimeIdentityProvider = { param([long]$Hwnd) Get-DevWSTerminalRuntimeIdentity -Hwnd $Hwnd }
    }

    if ($null -eq $ProcessIdentityProvider) {
        $ProcessIdentityProvider = { param([long]$Hwnd) Get-DevWSWindowProcessIdentity -Hwnd $Hwnd }
    }

    $readCache = @{}
    $readCount = 0
    $stateHits = 0
    $snapshotHits = 0
    $fastMissing = 0
    $ambiguousCount = 0
    $inaccessibleCount = 0
    $failedCount = 0
    $stateUncertainty = @{}

    # Final classification per configured index. Values are final once set:
    # this is a classification TABLE, not a mutable plan object, and the plan
    # records below are built from it exactly once.
    $classify = @{}
    $unresolved = [System.Collections.Generic.List[int]]::new()

    # ---- Step 1: state-first exact validation --------------------------------
    for ($index = 0; $index -lt $terminalList.Count; $index++) {
        $terminal = $terminalList[$index]
        $windowId = [string]$terminal.windowId
        $classification = $null

        if ($null -ne $State -and $null -ne $terminal.id -and -not [string]::IsNullOrWhiteSpace([string]$terminal.id)) {
            $entry = Get-DevWSRuntimeTerminal -State $State -SetId $target.SetId -Id ([string]$terminal.id)

            if ($null -ne $entry -and $entry.hwnd) {
                $hwnd = [long]$entry.hwnd
                $entryProcessId = if ($null -ne $entry.PSObject.Properties["processId"]) { [int]$entry.processId } else { 0 }
                $entryProcessStart = if ($null -ne $entry.PSObject.Properties["processStartTimeUtc"]) { [string]$entry.processStartTimeUtc } else { "" }
                $entryRuntimeId = if ($null -ne $entry.PSObject.Properties["windowRuntimeId"]) { [string]$entry.windowRuntimeId } else { "" }

                if (-not [string]::IsNullOrWhiteSpace($entryRuntimeId)) {
                    $procName = [string](& $ProcessNameProvider $hwnd)
                    $exists   = [bool](& $HwndExistsProvider $hwnd)
                    $classOk  = if ($exists) { [bool](& $HwndValidator $hwnd) } else { $false }
                    $runtime  = if ($exists -and $classOk -and (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $procName)) { & $RuntimeIdentityProvider $hwnd } else { $null }
                    $identity = if ($exists) { & $ProcessIdentityProvider $hwnd } else { $null }

                    $processMatches = $true

                    if ($entryProcessId -gt 0 -and -not [string]::IsNullOrWhiteSpace($entryProcessStart)) {
                        $processMatches = ($null -ne $identity -and [int]$identity.ProcessId -eq $entryProcessId)

                        if ($processMatches) {
                            $expectedStart = [DateTimeOffset]::MinValue
                            $actualStart   = [DateTimeOffset]::MinValue
                            $processMatches = [DateTimeOffset]::TryParse($entryProcessStart, [ref]$expectedStart) -and
                                [DateTimeOffset]::TryParse([string]$identity.ProcessStartTimeUtc, [ref]$actualStart) -and
                                ([Math]::Abs(($expectedStart - $actualStart).TotalSeconds) -lt 1)
                        }
                    }

                    if ($exists -and $classOk -and (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $procName) -and
                        $null -ne $runtime -and [bool]$runtime.Ok -and $processMatches) {
                        if ([string]$runtime.WindowRuntimeId -ceq $entryRuntimeId) {
                            $storedTabRuntimeIds = if ($null -ne $entry.PSObject.Properties["tabRuntimeIds"]) { @($entry.tabRuntimeIds) } else { @() }
                            $runtimeTabIds = if ($null -ne $runtime.PSObject.Properties["TabRuntimeIds"]) { @($runtime.TabRuntimeIds) } else { @() }
                            $runtimeTabNames = if ($null -ne $runtime.PSObject.Properties["TabNames"]) { @($runtime.TabNames) } else { @() }
                            $runtimeEntries = [System.Collections.Generic.List[object]]::new()

                            for ($tabIndex = 0; $tabIndex -lt @($runtimeTabIds).Count; $tabIndex++) {
                                $runtimeEntries.Add([pscustomobject]@{
                                    RuntimeId = [string]$runtimeTabIds[$tabIndex]
                                    Name      = if ($tabIndex -lt @($runtimeTabNames).Count) { [string]$runtimeTabNames[$tabIndex] } else { "" }
                                }) | Out-Null
                            }

                            $mapping = Get-DevWSConfiguredTabRuntimeMapping `
                                -WindowId $windowId `
                                -ConfiguredTabCount (@($terminal.tabs).Count) `
                                -StoredRuntimeIds $storedTabRuntimeIds `
                                -Entries $runtimeEntries.ToArray() `
                                -RuntimeReadComplete ([int]$runtime.RuntimeIdFailures -eq 0)

                            $classify[$index] = [pscustomobject]@{
                                State                 = "present"
                                Source                = "state"
                                Hwnd                  = $hwnd
                                Diagnostic            = $null
                                ProcessId             = if ($null -ne $identity) { [int]$identity.ProcessId } else { 0 }
                                ProcessStartTimeUtc   = if ($null -ne $identity) { [string]$identity.ProcessStartTimeUtc } else { "" }
                                WindowRuntimeId       = [string]$runtime.WindowRuntimeId
                                TabRuntimeIds         = if ([bool]$mapping.Ok) { @($mapping.Mapping) } else { @() }
                                WindowRuntimeVerified = $true
                                TitleFamilyVerified   = $false
                            }
                            $stateHits++
                            [void]$accounted.Add($hwnd)
                            continue
                        }
                    }

                    if ($exists -and $classOk) {
                        $diagnostic = if ($null -eq $runtime -or -not [bool]$runtime.Ok) {
                            $kind = if ($null -ne $runtime.PSObject.Properties["ErrorKind"]) { [string]$runtime.ErrorKind } else { "unreadable" }
                            "state HWND $hwnd window-lifetime identity could not be read ($kind)"
                        }
                        elseif (-not $processMatches) {
                            "state HWND $hwnd no longer belongs to the recorded Windows Terminal process instance"
                        }
                        else {
                            "state HWND $hwnd no longer belongs to the recorded window lifetime"
                        }

                        $classify[$index] = [pscustomobject]@{
                            State                 = "inaccessible"
                            Source                = "state"
                            Hwnd                  = [long]$hwnd
                            Diagnostic            = $diagnostic
                            WindowRuntimeVerified = $false
                            TitleFamilyVerified   = $false
                        }
                        $inaccessibleCount++
                    }
                    else {
                        $classify[$index] = [pscustomobject]@{
                            State                 = "missing"
                            Source                = "state"
                            Hwnd                  = [long]0
                            Diagnostic            = $null
                            WindowRuntimeVerified = $false
                            TitleFamilyVerified   = $false
                        }
                    }

                    continue
                }

                if ($entryProcessId -gt 0 -and -not [string]::IsNullOrWhiteSpace($entryProcessStart)) {
                    $procName = [string](& $ProcessNameProvider $hwnd)
                    $exists   = [bool](& $HwndExistsProvider $hwnd)
                    $classOk  = if ($exists) { [bool](& $HwndValidator $hwnd) } else { $false }
                    $identity = if ($exists) { & $ProcessIdentityProvider $hwnd } else { $null }

                    if ($exists -and $classOk -and (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $procName) -and $null -ne $identity) {
                        $candidate = [pscustomobject]@{
                            Hwnd                        = $hwnd
                            ExpectedWindowId            = [string]$entry.windowId
                            ProcessName                 = $procName
                            ProcessId                   = [int]$identity.ProcessId
                            ProcessStartTimeUtc         = [string]$identity.ProcessStartTimeUtc
                            ExpectedProcessId           = $entryProcessId
                            ExpectedProcessStartTimeUtc = $entryProcessStart
                            TabNames                    = (New-DevWSPresentTabNameSet -Names @())
                        }

                        $selected = Select-DevWSTerminalHwndCandidate -Candidates @($candidate) -WindowId $windowId -RequireProcess

                        if ($null -ne $selected) {
                            $classify[$index] = [pscustomobject]@{
                                State                 = "present"
                                Source                = "state"
                                Hwnd                  = $hwnd
                                Diagnostic            = $null
                                ProcessId             = [int]$identity.ProcessId
                                ProcessStartTimeUtc   = [string]$identity.ProcessStartTimeUtc
                                WindowRuntimeId       = ""
                                TabRuntimeIds         = @()
                                WindowRuntimeVerified = $false
                                TitleFamilyVerified   = $false
                            }
                            $stateHits++
                            [void]$accounted.Add($hwnd)
                        }
                    }

                    if ($classify.ContainsKey($index)) {
                        continue
                    }

                    if ($exists -and $classOk) {
                        $classify[$index] = [pscustomobject]@{
                            State      = "inaccessible"
                            Source     = "state"
                            Hwnd       = [long]$hwnd
                            Diagnostic = "state HWND $hwnd no longer belongs to the recorded Windows Terminal process instance"
                        }
                        $inaccessibleCount++
                    }
                    else {
                        $classify[$index] = [pscustomobject]@{ State = "missing"; Source = "state"; Hwnd = [long]0; Diagnostic = $null }
                    }

                    continue
                }

                if ($wtSet.Contains($hwnd)) {
                    if (-not $readCache.ContainsKey($hwnd)) {
                        $readCount++
                        $readCache[$hwnd] = & $CandidateReader $hwnd
                    }

                    $read = $readCache[$hwnd]
                    $hwndPresent = if ($null -ne $read.PSObject.Properties["HwndPresent"]) { [bool]$read.HwndPresent } else { [bool]$read.Ok }
                    $readOk      = if ($null -ne $read.PSObject.Properties["ReadOk"]) { [bool]$read.ReadOk } else { [bool]$read.Ok }
                    $complete    = if ($null -ne $read.PSObject.Properties["Complete"]) { [bool]$read.Complete } else { $true }
                    $rawCount    = [int]$read.RawCount
                    $tabNames    = $read.TabNames
                    if ($null -eq $tabNames) { $tabNames = New-DevWSPresentTabNameSet -Names @() }
                    $readKind    = if ($null -ne $read.PSObject.Properties["ErrorKind"]) { [string]$read.ErrorKind } else { "none" }
                    $readError   = if ($null -ne $read.PSObject.Properties["Error"]) { [string]$read.Error } else { $null }

                    if ($hwndPresent -and $readOk) {
                        $candidate = [pscustomobject]@{
                            Hwnd             = $hwnd
                            ExpectedWindowId = [string]$entry.windowId
                            ProcessName      = [string](& $ProcessNameProvider $hwnd)
                            TabNames         = $tabNames
                        }

                        $selected = Select-DevWSTerminalHwndCandidate -Candidates @($candidate) -WindowId $windowId -RequireProcess

                        if ($null -ne $selected) {
                            $runtimeForTitle = & $RuntimeIdentityProvider $hwnd
                            $titleRuntimeId = ""
                            $titleTabRuntimeIds = @()

                            if ($null -ne $runtimeForTitle -and [bool]$runtimeForTitle.Ok -and [int]$runtimeForTitle.NameReadFailures -eq 0) {
                                $titleEntries = [System.Collections.Generic.List[object]]::new()
                                $titleTabIds = @($runtimeForTitle.TabRuntimeIds)
                                $titleNames = @($runtimeForTitle.TabNames)

                                for ($tabIndex = 0; $tabIndex -lt @($titleTabIds).Count; $tabIndex++) {
                                    $titleEntries.Add([pscustomobject]@{
                                        RuntimeId = [string]$titleTabIds[$tabIndex]
                                        Name      = if ($tabIndex -lt @($titleNames).Count) { [string]$titleNames[$tabIndex] } else { "" }
                                    }) | Out-Null
                                }

                                $titleMapping = Get-DevWSConfiguredTabRuntimeMapping `
                                    -WindowId $windowId `
                                    -ConfiguredTabCount (@($terminal.tabs).Count) `
                                    -Entries $titleEntries.ToArray()

                                if ([bool]$titleMapping.Ok) {
                                    $titleRuntimeId = [string]$runtimeForTitle.WindowRuntimeId
                                    $titleTabRuntimeIds = @($titleMapping.Mapping)
                                }
                            }

                            $classification = [pscustomobject]@{
                                State                 = "present"
                                Source                = "state"
                                Hwnd                  = $hwnd
                                Diagnostic            = $null
                                WindowRuntimeId       = $titleRuntimeId
                                TabRuntimeIds         = $titleTabRuntimeIds
                                WindowRuntimeVerified = $false
                                TitleFamilyVerified   = $true
                            }
                            $stateHits++
                            [void]$accounted.Add($hwnd)
                        }
                    }

                    if ($null -eq $classification -and $hwndPresent -and (-not $readOk -or -not $complete -or $tabNames.Count -eq 0)) {
                        $uncertainKind = if (-not $readOk) { $readKind } elseif ($rawCount -eq 0) { "empty-tab-observation" } elseif ($tabNames.Count -eq 0) { "unnamed-tab-observation" } else { "incomplete-tab-observation" }
                        $uncertainDetail = if ([string]::IsNullOrWhiteSpace($readError)) { $uncertainKind } else { "$uncertainKind; $readError" }
                        $stateUncertainty[$index] = [pscustomobject]@{
                            Hwnd       = [long]$hwnd
                            ErrorKind  = $uncertainKind
                            Error      = $readError
                            Diagnostic = "state HWND $hwnd exists but its managed tab identity could not be verified ($uncertainDetail)"
                        }
                    }
                }
                else {
                    # The cached HWND was not in the class-scoped candidate
                    # enumeration. A live, class-correct Windows Terminal HWND
                    # is still relevant evidence and must not reach fast-missing.
                    $procName = [string](& $ProcessNameProvider $hwnd)
                    $exists   = [bool](& $HwndExistsProvider $hwnd)
                    $classOk  = if ($exists) { [bool](& $HwndValidator $hwnd) } else { $false }

                    if ($exists -and $classOk -and (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $procName)) {
                        $stateUncertainty[$index] = [pscustomobject]@{
                            Hwnd       = [long]$hwnd
                            ErrorKind  = "state-hwnd-not-enumerated"
                            Error      = $null
                            Diagnostic = "state HWND $hwnd is a live Windows Terminal window but was not present in the candidate enumeration"
                        }
                    }
                }
            }
        }

        if ($null -ne $classification) {
            $classify[$index] = $classification
        }
        else {
            $unresolved.Add($index) | Out-Null
        }
    }

    # ---- Step 2: unmatched candidates (or fast-missing) ----------------------
    if ($unresolved.Count -gt 0) {
        $candidateHwnds = [System.Collections.Generic.List[long]]::new()

        foreach ($hwnd in $resolvedWtHwnds) {
            if (-not $accounted.Contains($hwnd)) {
                $candidateHwnds.Add($hwnd) | Out-Null
            }
        }

        if ($candidateHwnds.Count -eq 0) {
            # Fast path: no unmatched class-scoped candidate. A cached live
            # state HWND that was not enumerated remains uncertainty; only
            # terminals with no such evidence are genuinely missing.
            foreach ($index in $unresolved) {
                if ($stateUncertainty.ContainsKey($index)) {
                    $uncertainty = $stateUncertainty[$index]
                    $classify[$index] = [pscustomobject]@{
                        State      = "inaccessible"
                        Source     = "state"
                        Hwnd       = [long]$uncertainty.Hwnd
                        Diagnostic = [string]$uncertainty.Diagnostic
                    }
                    $inaccessibleCount++
                }
                else {
                    $classify[$index] = [pscustomobject]@{ State = "missing"; Source = "fast-missing"; Hwnd = [long]0; Diagnostic = $null }
                    $fastMissing++
                }
            }
        }
        else {
            $facts = [System.Collections.Generic.List[object]]::new()

            foreach ($hwnd in $candidateHwnds) {
                if (-not $readCache.ContainsKey($hwnd)) {
                    $readCount++
                    $readCache[$hwnd] = & $CandidateReader $hwnd
                }

                $read = $readCache[$hwnd]
                $hwndPresent = if ($null -ne $read.PSObject.Properties["HwndPresent"]) { [bool]$read.HwndPresent } else { [bool]$read.Ok }
                $readOk      = if ($null -ne $read.PSObject.Properties["ReadOk"]) { [bool]$read.ReadOk } else { [bool]$read.Ok }
                $complete    = if ($null -ne $read.PSObject.Properties["Complete"]) { [bool]$read.Complete } else { $true }
                $tabNames    = $read.TabNames
                if ($null -eq $tabNames) { $tabNames = New-DevWSPresentTabNameSet -Names @() }
                $readKind    = if ($null -ne $read.PSObject.Properties["ErrorKind"]) { [string]$read.ErrorKind } else { "none" }
                $readError   = if ($null -ne $read.PSObject.Properties["Error"]) { [string]$read.Error } else { $null }

                $facts.Add([pscustomobject]@{
                    Hwnd           = [long]$hwnd
                    HwndPresent    = [bool]$hwndPresent
                    ProcessName    = [string](& $ProcessNameProvider $hwnd)
                    TabNames       = $tabNames
                    RawCount       = [int]$read.RawCount
                    ReadOk         = [bool]$readOk
                    Complete       = [bool]$complete
                    NameReadFailures = if ($null -ne $read.PSObject.Properties["NameReadFailures"]) { [int]$read.NameReadFailures } else { 0 }
                    ErrorKind      = $readKind
                    Error          = $readError
                }) | Out-Null
            }

            $uncertainFacts = @($facts | Where-Object {
                $_.HwndPresent -and
                (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $_.ProcessName) -and
                ((-not $_.ReadOk) -or (-not $_.Complete) -or $_.TabNames.Count -eq 0)
            })

            foreach ($index in $unresolved) {
                $terminal = $terminalList[$index]
                $windowId = [string]$terminal.windowId

                $eligible = @($facts | Where-Object {
                    $_.HwndPresent -and
                    $_.ReadOk -and
                    (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $_.ProcessName) -and
                    (Test-DevWSTerminalTitleFamily -WindowId $windowId -TabNames $_.TabNames)
                })

                if ($eligible.Count -eq 1) {
                    $snapshotHwnd = [long]$eligible[0].Hwnd
                    $snapshotRuntime = & $RuntimeIdentityProvider $snapshotHwnd
                    $snapshotRuntimeId = ""
                    $snapshotTabRuntimeIds = @()

                    if ($null -ne $snapshotRuntime -and [bool]$snapshotRuntime.Ok -and [int]$snapshotRuntime.NameReadFailures -eq 0) {
                        $snapshotEntries = [System.Collections.Generic.List[object]]::new()
                        $snapshotTabIds = @($snapshotRuntime.TabRuntimeIds)
                        $snapshotNames = @($snapshotRuntime.TabNames)

                        for ($tabIndex = 0; $tabIndex -lt @($snapshotTabIds).Count; $tabIndex++) {
                            $snapshotEntries.Add([pscustomobject]@{
                                RuntimeId = [string]$snapshotTabIds[$tabIndex]
                                Name      = if ($tabIndex -lt @($snapshotNames).Count) { [string]$snapshotNames[$tabIndex] } else { "" }
                            }) | Out-Null
                        }

                        $snapshotMapping = Get-DevWSConfiguredTabRuntimeMapping `
                            -WindowId $windowId `
                            -ConfiguredTabCount (@($terminal.tabs).Count) `
                            -Entries $snapshotEntries.ToArray()

                        if ([bool]$snapshotMapping.Ok) {
                            $snapshotRuntimeId = [string]$snapshotRuntime.WindowRuntimeId
                            $snapshotTabRuntimeIds = @($snapshotMapping.Mapping)
                        }
                    }

                    $classify[$index] = [pscustomobject]@{
                        State                 = "present"
                        Source                = "snapshot"
                        Hwnd                  = $snapshotHwnd
                        Diagnostic            = $null
                        WindowRuntimeId       = $snapshotRuntimeId
                        TabRuntimeIds         = $snapshotTabRuntimeIds
                        WindowRuntimeVerified = $false
                        TitleFamilyVerified   = $true
                    }
                    $snapshotHits++
                }
                elseif ($eligible.Count -gt 1) {
                    $hwndList = @($eligible | ForEach-Object { [long]$_.Hwnd }) -join ", "
                    $classify[$index] = [pscustomobject]@{
                        State      = "ambiguous"
                        Source     = "snapshot"
                        Hwnd       = [long]0
                        Diagnostic = "windowId '$windowId' is exposed by $($eligible.Count) Windows Terminal windows (HWNDs $hwndList); refusing to choose and refusing to launch."
                    }
                    $ambiguousCount++
                }
                else {
                    $hasStateUncertainty = $stateUncertainty.ContainsKey($index)

                    if ($hasStateUncertainty -or $uncertainFacts.Count -gt 0) {
                        $details = [System.Collections.Generic.List[string]]::new()

                        if ($hasStateUncertainty) {
                            $details.Add([string]$stateUncertainty[$index].Diagnostic) | Out-Null
                        }

                        foreach ($uncertain in $uncertainFacts) {
                            $detail = if ([string]::IsNullOrWhiteSpace([string]$uncertain.Error)) { [string]$uncertain.ErrorKind } else { "$($uncertain.ErrorKind); $($uncertain.Error)" }
                            $details.Add("candidate HWND $($uncertain.Hwnd) could not be verified ($detail)") | Out-Null
                        }

                        $classify[$index] = [pscustomobject]@{
                            State      = "inaccessible"
                            Source     = if ($hasStateUncertainty) { "state" } else { "snapshot" }
                            Hwnd       = if ($hasStateUncertainty) { [long]$stateUncertainty[$index].Hwnd } else { [long]0 }
                            Diagnostic = "presence could not be verified: $($details -join '; ')"
                        }
                        $inaccessibleCount++
                    }
                    else {
                        $classify[$index] = [pscustomobject]@{ State = "missing"; Source = "snapshot"; Hwnd = [long]0; Diagnostic = $null }
                    }
                }
            }
        }
    }

    # ---- final read-only records (classification only) -----------------------
    $records = [System.Collections.Generic.List[object]]::new()
    $missingClassified = 0
    $failedClassified = 0

    for ($index = 0; $index -lt $terminalList.Count; $index++) {
        $terminal = $terminalList[$index]
        $classification = $classify[$index]

        if ($null -eq $classification) {
            # Defensive: every terminal must be classified; an unclassified
            # entry is a failed terminal, never silently treated as missing.
            $records.Add([pscustomobject]@{
                Order      = $index
                Terminal   = $terminal
                TerminalId = [string]$terminal.id
                WindowId   = [string]$terminal.windowId
                State      = "failed"
                Source     = $null
                Hwnd       = [long]0
                Diagnostic = "terminal was not classified"
            }) | Out-Null
            $failedClassified++
            continue
        }

        if ($classification.State -eq "missing") { $missingClassified++ }

        $records.Add([pscustomobject]@{
            Order                 = $index
            Terminal              = $terminal
            TerminalId            = [string]$terminal.id
            WindowId              = [string]$terminal.windowId
            State                 = [string]$classification.State
            Source                = $classification.Source
            Hwnd                  = [long]$classification.Hwnd
            ProcessId             = if ($null -ne $classification.PSObject.Properties["ProcessId"]) { [int]$classification.ProcessId } else { 0 }
            ProcessStartTimeUtc   = if ($null -ne $classification.PSObject.Properties["ProcessStartTimeUtc"]) { [string]$classification.ProcessStartTimeUtc } else { "" }
            WindowRuntimeId       = if ($null -ne $classification.PSObject.Properties["WindowRuntimeId"]) { [string]$classification.WindowRuntimeId } else { "" }
            TabRuntimeIds         = if ($null -ne $classification.PSObject.Properties["TabRuntimeIds"]) { @($classification.TabRuntimeIds) } else { @() }
            WindowRuntimeVerified = if ($null -ne $classification.PSObject.Properties["WindowRuntimeVerified"]) { [bool]$classification.WindowRuntimeVerified } else { $false }
            TitleFamilyVerified   = if ($null -ne $classification.PSObject.Properties["TitleFamilyVerified"]) { [bool]$classification.TitleFamilyVerified } else { $false }
            Diagnostic            = $classification.Diagnostic
        }) | Out-Null
    }

    $sorted = @($resolvedWtHwnds | Sort-Object)

    return [pscustomobject]@{
        SetId     = $target.SetId
        WtHwnds   = $sorted
        Terminals = $records.ToArray()
        Counts    = [pscustomobject]@{
            Present      = $stateHits + $snapshotHits
            Missing      = $missingClassified
            Ambiguous    = $ambiguousCount
            Inaccessible = $inaccessibleCount
            Failed       = $failedClassified
        }
        Stats     = [pscustomobject]@{
            StateHits        = $stateHits
            SnapshotHits     = $snapshotHits
            FastMissing      = $fastMissing
            InaccessibleHits = $inaccessibleCount
            UiaReads         = $readCount
        }
    }
}

function Wait-DevWSResetTerminalPresence {
    # Bounded, read-only post-recreation identity wait. It reuses the shared
    # structured presence snapshot so the reset worker can report why a new
    # HWND could not be verified instead of returning a bare zero.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        $State = $null,
        [Parameter(Mandatory)]$Terminal,
        [int]$TimeoutSeconds = 15,
        [scriptblock]$PresenceProvider = $null
    )

    $terminalId = [string]$Terminal.id
    $windowId   = [string]$Terminal.windowId

    if ($null -eq $PresenceProvider) {
        $PresenceProvider = {
            param($Config, $SetId, $State, $Terminal)
            Get-DevWSTerminalPresenceSnapshot -Config $Config -SetId $SetId -State $State -Terminals @($Terminal)
        }
    }

    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSeconds))
    $attempts = 0
    $last = $null

    while ($true) {
        $attempts++
        $snapshot = $null

        try {
            $snapshot = & $PresenceProvider $Config $SetId $State $Terminal
        }
        catch {
            $last = [pscustomobject]@{
                State      = "failed"
                Source     = "snapshot"
                Hwnd       = [long]0
                Diagnostic = (Get-DevWSUiaErrorText -Error $_)
            }
        }

        if ($null -ne $snapshot) {
            $records = @($snapshot.Terminals | Where-Object {
                [string]$_.TerminalId -ceq $terminalId -and [string]$_.WindowId -ceq $windowId
            })

            if ($records.Count -eq 1) {
                $last = $records[0]
            }
            else {
                $last = [pscustomobject]@{
                    State      = "failed"
                    Source     = "snapshot"
                    Hwnd       = [long]0
                    Diagnostic = "presence observation returned $($records.Count) records for terminal '$terminalId' ($windowId)"
                }
            }
        }

        if ($null -ne $last -and [string]$last.State -eq "present" -and [long]$last.Hwnd -gt 0) {
            return [pscustomobject]@{
                Ok         = $true
                Hwnd       = [long]$last.Hwnd
                State      = "present"
                Source     = [string]$last.Source
                Diagnostic = $null
                Attempts   = $attempts
            }
        }

        if ((Get-Date) -ge $deadline) {
            $state = if ($null -eq $last) { "failed" } else { [string]$last.State }
            $source = if ($null -eq $last) { "snapshot" } else { [string]$last.Source }
            $diagnostic = if ($null -eq $last) { "no presence observation was returned" } else { [string]$last.Diagnostic }

            return [pscustomobject]@{
                Ok         = $false
                Hwnd       = [long]0
                State      = $state
                Source     = $source
                Diagnostic = $diagnostic
                Attempts   = $attempts
            }
        }

        Start-Sleep -Milliseconds 250
    }
}

function Get-DevWSTerminalLaunchPlan {
    # Side-effect-free terminal launch plan for one resolved set.
    #
    # Classification is delegated to the shared read-only presence snapshot;
    # only genuinely missing terminals proceed to cwd tracking context and
    # creation arguments. The externally observable plan result is unchanged.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        $State = $null,
        [AllowNull()][object[]]$Terminals = $null,
        [long[]]$WtHwnds,
        [scriptblock]$CandidateReader = $null,
        [scriptblock]$ProcessNameProvider = $null,
        [scriptblock]$HwndExistsProvider = $null,
        [scriptblock]$HwndValidator = $null,
        [scriptblock]$TrackingContextFactory = $null,
        [scriptblock]$CreateArgumentsFactory = $null,
        [AllowNull()][System.Collections.IDictionary]$Placements = $null
    )

    if ($null -eq $TrackingContextFactory) {
        $TrackingContextFactory = {
            param($Terminal)
            New-DevWSCwdTrackingContexts -SetId $SetId -TerminalId ([string]$Terminal.id) -WindowId ([string]$Terminal.windowId) -Terminal $Terminal
        }
    }

    if ($null -eq $CreateArgumentsFactory) {
        $CreateArgumentsFactory = {
            param($Terminal, $TrackingContexts)
            [string[]]@(New-DevWSTerminalCreateArguments -Terminal $Terminal -TrackingContexts $TrackingContexts -SetId $SetId)
        }
    }

    $snapshotArgs = @{
        Config = $Config
        SetId  = $SetId
        State  = $State
    }

    if ($PSBoundParameters.ContainsKey("Terminals")) { $snapshotArgs.Terminals = $Terminals }
    if ($PSBoundParameters.ContainsKey("WtHwnds")) { $snapshotArgs.WtHwnds = $WtHwnds }
    if ($null -ne $CandidateReader) { $snapshotArgs.CandidateReader = $CandidateReader }
    if ($null -ne $ProcessNameProvider) { $snapshotArgs.ProcessNameProvider = $ProcessNameProvider }
    if ($null -ne $HwndExistsProvider) { $snapshotArgs.HwndExistsProvider = $HwndExistsProvider }
    if ($null -ne $HwndValidator) { $snapshotArgs.HwndValidator = $HwndValidator }

    $snapshot = Get-DevWSTerminalPresenceSnapshot @snapshotArgs

    # Frozen placement map (optional). Production callers (broker, Helper)
    # pass explicit lifecycle placements; direct callers without one keep the
    # historical default (move=true, Terminal.layout) with zero churn.
    $placementMap = $null

    if ($null -ne $Placements) {
        $placementMap = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($key in @($Placements.Keys)) {
            $placementMap[[string]$key] = $Placements[$key]
        }
    }

    # ---- Step 3: build the final records exactly once ------------------------
    $records = [System.Collections.Generic.List[object]]::new()
    $missingCount = 0
    $failedCount = 0

    foreach ($entry in @($snapshot.Terminals)) {
        $terminal = $entry.Terminal
        $setIdValue = [string]$snapshot.SetId
        $placement = Get-DevWSTerminalLaunchPlacement -Placements $placementMap -TerminalId ([string]$terminal.id) -Terminal $terminal

        if ($entry.State -eq "present") {
            $records.Add((New-DevWSTerminalPlanRecord `
                -Order ([int]$entry.Order) `
                -Terminal $terminal `
                -SetId $setIdValue `
                -State "present" `
                -Source $entry.Source `
                -Hwnd ([long]$entry.Hwnd) `
                -ProcessId $(if ($null -ne $entry.PSObject.Properties["ProcessId"]) { [int]$entry.ProcessId } else { 0 }) `
                -ProcessStartTimeUtc $(if ($null -ne $entry.PSObject.Properties["ProcessStartTimeUtc"]) { [string]$entry.ProcessStartTimeUtc } else { "" }) `
                -WindowRuntimeId $(if ($null -ne $entry.PSObject.Properties["WindowRuntimeId"]) { [string]$entry.WindowRuntimeId } else { "" }) `
                -TabRuntimeIds $(if ($null -ne $entry.PSObject.Properties["TabRuntimeIds"]) { @($entry.TabRuntimeIds) } else { @() }) `
                -WindowRuntimeVerified $(if ($null -ne $entry.PSObject.Properties["WindowRuntimeVerified"]) { [bool]$entry.WindowRuntimeVerified } else { $false }) `
                -TitleFamilyVerified $(if ($null -ne $entry.PSObject.Properties["TitleFamilyVerified"]) { [bool]$entry.TitleFamilyVerified } else { $false }) `
                -ApplyGeometry ([bool]$placement.ApplyGeometry) `
                -Layout $placement.Layout)) | Out-Null
            continue
        }

        if ($entry.State -eq "ambiguous") {
            $records.Add((New-DevWSTerminalPlanRecord `
                -Order ([int]$entry.Order) `
                -Terminal $terminal `
                -SetId $setIdValue `
                -State "ambiguous" `
                -Source $entry.Source `
                -Diagnostic $entry.Diagnostic `
                -ApplyGeometry ([bool]$placement.ApplyGeometry) `
                -Layout $placement.Layout)) | Out-Null
            continue
        }

        if ($entry.State -eq "inaccessible") {
            $errorText = if ([string]::IsNullOrWhiteSpace([string]$entry.Diagnostic)) { "terminal presence could not be verified" } else { [string]$entry.Diagnostic }
            $records.Add((New-DevWSTerminalPlanRecord `
                -Order ([int]$entry.Order) `
                -Terminal $terminal `
                -SetId $setIdValue `
                -State "failed" `
                -Source $entry.Source `
                -Diagnostic $entry.Diagnostic `
                -Error $errorText `
                -ApplyGeometry ([bool]$placement.ApplyGeometry) `
                -Layout $placement.Layout)) | Out-Null
            $failedCount++
            continue
        }

        if ($entry.State -eq "failed") {
            $errorText = if ([string]::IsNullOrWhiteSpace([string]$entry.Diagnostic)) { "terminal was not classified" } else { [string]$entry.Diagnostic }
            $records.Add((New-DevWSTerminalPlanRecord -Order ([int]$entry.Order) -Terminal $terminal -SetId $setIdValue -State "failed" -Error $errorText -ApplyGeometry ([bool]$placement.ApplyGeometry) -Layout $placement.Layout)) | Out-Null
            $failedCount++
            continue
        }

        if ($entry.State -ne "missing") {
            $records.Add((New-DevWSTerminalPlanRecord -Order ([int]$entry.Order) -Terminal $terminal -SetId $setIdValue -State "failed" -Error "unexpected classification '$($entry.State)'" -ApplyGeometry ([bool]$placement.ApplyGeometry) -Layout $placement.Layout)) | Out-Null
            $failedCount++
            continue
        }

        # Missing: build the per-tab cwd tracking bundle and the exact creation
        # arguments. A failure here fails only this terminal.
        try {
            $tracking = & $TrackingContextFactory $terminal
            $createArguments = [string[]]@(& $CreateArgumentsFactory $terminal $tracking)

            $records.Add((New-DevWSTerminalPlanRecord `
                -Order ([int]$entry.Order) `
                -Terminal $terminal `
                -SetId $setIdValue `
                -State "missing" `
                -Source $entry.Source `
                -TrackingContexts $tracking `
                -CreateArguments $createArguments `
                -ApplyGeometry ([bool]$placement.ApplyGeometry) `
                -Layout $placement.Layout)) | Out-Null
            $missingCount++
        }
        catch {
            $records.Add((New-DevWSTerminalPlanRecord -Order ([int]$entry.Order) -Terminal $terminal -SetId $setIdValue -State "failed" -Error $_.Exception.Message -ApplyGeometry ([bool]$placement.ApplyGeometry) -Layout $placement.Layout)) | Out-Null
            $failedCount++
        }
    }

    $sorted = @($snapshot.WtHwnds)

    return [pscustomobject]@{
        PlanId      = [guid]::NewGuid().ToString("N")
        SetId       = [string]$snapshot.SetId
        CreatedAtUtc = [DateTimeOffset]::UtcNow
        WtHwnds     = $sorted
        WtToken     = ($sorted -join ",")
        Terminals   = $records.ToArray()
        Counts      = [pscustomobject]@{
            Present   = [int]$snapshot.Counts.Present
            Missing   = $missingCount
            Ambiguous = [int]$snapshot.Counts.Ambiguous
            Failed    = $failedCount
        }
        Stats       = [pscustomobject]@{
            StateHits     = [int]$snapshot.Stats.StateHits
            SnapshotHits  = [int]$snapshot.Stats.SnapshotHits
            FastMissing   = [int]$snapshot.Stats.FastMissing
            UiaReads      = [int]$snapshot.Stats.UiaReads
            Candidates    = @($snapshot.WtHwnds).Count
        }
    }
}

function Test-DevWSTerminalLaunchPlanFresh {
    # Cheap plan-freshness token check: the sorted top-level WT HWND set must be
    # unchanged. Millisecond class; no UI Automation.
    #
    # A plan with no terminals performs no side effects, so it is trivially
    # fresh: there is nothing a changed window population could invalidate.
    param(
        [Parameter(Mandatory)]$Plan,
        [long[]]$WtHwnds
    )

    if (@($Plan.Terminals).Count -eq 0) {
        return $true
    }

    if (-not $PSBoundParameters.ContainsKey("WtHwnds")) {
        $WtHwnds = Get-DevWSTerminalTopLevelHwnds
    }

    $planned = @($Plan.WtHwnds)

    if (@($WtHwnds).Count -ne $planned.Count) {
        return $false
    }

    if ($planned.Count -eq 0) {
        return $true
    }

    $set = [System.Collections.Generic.HashSet[long]]::new()

    foreach ($hwnd in $planned) {
        [void]$set.Add([long]$hwnd)
    }

    foreach ($hwnd in @($WtHwnds)) {
        if (-not $set.Contains([long]$hwnd)) {
            return $false
        }
    }

    return $true
}

function Get-DevWSTerminalLaunchPlanSummary {
    # Compact wire/result summary of a plan (no window objects).
    param([Parameter(Mandatory)]$Plan)

    return [ordered]@{
        planId    = [string]$Plan.PlanId
        setId     = [string]$Plan.SetId
        counts    = [ordered]@{
            present   = [int]$Plan.Counts.Present
            missing   = [int]$Plan.Counts.Missing
            ambiguous = [int]$Plan.Counts.Ambiguous
            failed    = [int]$Plan.Counts.Failed
        }
        terminals = @($Plan.Terminals | ForEach-Object {
            [ordered]@{
                terminalId = [string]$_.TerminalId
                windowId   = [string]$_.WindowId
                state      = [string]$_.State
                source     = [string]$_.Source
                hwnd       = [long]$_.Hwnd
            }
        })
    }
}

function Get-DevWSLaunchWindowIdentity {
    # Positive launch correlation. A window appearing at the same time as a
    # `wt` invocation is not proof that DevWS created it. A temporary,
    # GUID-titled locator tab is attached to the requested WT window name; the
    # exact locator title proves which top-level HWND received it. The HWND
    # must be new (not present before the kick and not claimed by another
    # terminal), must hold exactly configured+1 tabs while the locator exists,
    # and must keep the same TabView runtime id after the locator is removed.
    param(
        [Parameter(Mandatory)][string]$WindowId,
        [Parameter(Mandatory)][int]$ConfiguredTabCount,
        [AllowEmptyCollection()][long[]]$BaselineHwnds = @(),
        [AllowEmptyCollection()][long[]]$ClaimedHwnds = @(),
        [int]$TimeoutSeconds = 15,
        [scriptblock]$LocatorStarter = $null,
        [scriptblock]$LocatorRemover = $null,
        [scriptblock]$RuntimeIdentityProvider = $null,
        [scriptblock]$TopLevelValidator = $null,
        [scriptblock]$ProcessNameProvider = $null,
        [scriptblock]$ProcessIdentityProvider = $null
    )

    if ($null -eq $LocatorStarter) {
        $LocatorStarter = { param([string]$TargetWindowId) Start-DevWSLocator -WindowId $TargetWindowId -TimeoutSeconds 10 }
    }

    if ($null -eq $LocatorRemover) {
        $LocatorRemover = { param($Locator) Remove-DevWSLocator -Locator $Locator }
    }

    if ($null -eq $RuntimeIdentityProvider) {
        $RuntimeIdentityProvider = { param([long]$Target) Get-DevWSTerminalRuntimeIdentity -Hwnd $Target }
    }

    if ($null -eq $TopLevelValidator) {
        $TopLevelValidator = { param([long]$Target) Test-DevWSTerminalTopLevelHwnd -Hwnd $Target }
    }

    if ($null -eq $ProcessNameProvider) {
        $ProcessNameProvider = { param([long]$Target) Get-DevWSWindowHwndProcessName -Hwnd $Target }
    }

    if ($null -eq $ProcessIdentityProvider) {
        $ProcessIdentityProvider = { param([long]$Target) Get-DevWSWindowProcessIdentity -Hwnd $Target }
    }

    $locator = & $LocatorStarter $WindowId
    $removed = $false

    try {
        if ($null -eq $locator -or [long]$locator.Hwnd -le 0) {
            throw "a locator window did not identify the requested Windows Terminal window"
        }

        $hwnd = [long]$locator.Hwnd

        if (@($BaselineHwnds) -contains $hwnd) {
            throw "the requested window name already belonged to a live Windows Terminal window; refusing to treat the locator attachment as a new DevWS window"
        }

        if (@($ClaimedHwnds) -contains $hwnd) {
            throw "the identified window was already claimed by another terminal in this launch"
        }

        if (-not (& $TopLevelValidator $hwnd)) {
            throw "the locator HWND $hwnd is not a Windows Terminal top-level window"
        }

        $processName = [string](& $ProcessNameProvider $hwnd)

        if (-not (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $processName)) {
            throw "the locator HWND $hwnd belongs to '$processName', not WindowsTerminal"
        }

        $expectedWithLocator = $ConfiguredTabCount + 1
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
        $runtime = $null

        while ([DateTimeOffset]::UtcNow -lt $deadline) {
            $runtime = & $RuntimeIdentityProvider $hwnd

            if ($null -ne $runtime -and [bool]$runtime.Ok -and [int]$runtime.TabCount -ge $expectedWithLocator) {
                break
            }

            Start-Sleep -Milliseconds 150
        }

        if ($null -eq $runtime -or -not [bool]$runtime.Ok) {
            $kind = if ($null -ne $runtime.PSObject.Properties["ErrorKind"]) { [string]$runtime.ErrorKind } else { "unreadable" }
            throw "the identified window's lifetime tab identity could not be read ($kind)"
        }

        if ([int]$runtime.TabCount -ne $expectedWithLocator) {
            throw "the identified window reports $($runtime.TabCount) tabs; expected exactly $expectedWithLocator (configured tabs plus the locator)"
        }

        if ([int]$runtime.RuntimeIdFailures -gt 0) {
            throw "the identified window has unreadable tab runtime ids; refusing to record partial tab identity"
        }

        $windowRuntimeId = [string]$runtime.WindowRuntimeId

        if ([string]::IsNullOrWhiteSpace($windowRuntimeId)) {
            throw "the identified window has no window-lifetime runtime id"
        }

        $removal = & $LocatorRemover $locator

        if ($null -eq $removal -or -not [bool]$removal.Removed) {
            $detail = if ($null -ne $removal) { [string]$removal.Message } else { "no result" }
            throw "the temporary locator tab could not be removed ($detail); runtime state was left unchanged"
        }

        $removed = $true

        $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
        $final = $null

        while ([DateTimeOffset]::UtcNow -lt $deadline) {
            $final = & $RuntimeIdentityProvider $hwnd

            if ($null -ne $final -and [bool]$final.Ok -and [int]$final.TabCount -eq $ConfiguredTabCount) {
                break
            }

            Start-Sleep -Milliseconds 150
        }

        if ($null -eq $final -or -not [bool]$final.Ok) {
            $kind = if ($null -ne $final.PSObject.Properties["ErrorKind"]) { [string]$final.ErrorKind } else { "unreadable" }
            throw "the window lifetime identity could not be read after locator removal ($kind)"
        }

        if ([int]$final.TabCount -ne $ConfiguredTabCount) {
            throw "the window reports $($final.TabCount) tabs after locator removal; expected exactly $ConfiguredTabCount configured tabs"
        }

        if ([int]$final.RuntimeIdFailures -gt 0) {
            throw "the window has unreadable tab runtime ids after locator removal"
        }

        if ([string]$final.WindowRuntimeId -cne $windowRuntimeId) {
            throw "the window lifetime identity changed across locator removal; refusing to record an unstable identity"
        }

        $identity = & $ProcessIdentityProvider $hwnd

        return [pscustomobject]@{
            Hwnd                = [long]$hwnd
            ProcessId           = if ($null -ne $identity) { [int]$identity.ProcessId } else { 0 }
            ProcessStartTimeUtc = if ($null -ne $identity) { [string]$identity.ProcessStartTimeUtc } else { "" }
            WindowRuntimeId     = [string]$final.WindowRuntimeId
            TabRuntimeIds       = @($final.TabRuntimeIds)
            LocatorTitle        = [string]$locator.Title
        }
    }
    finally {
        if (-not $removed -and $null -ne $locator -and -not [string]::IsNullOrWhiteSpace([string]$locator.Title)) {
            try {
                [void](& $LocatorRemover $locator)
            }
            catch {
                # The original correlation failure is more important; the
                # caller reports that the window was not adopted.
            }
        }
    }
}

function Start-DevWSTerminalLaunchPlan {
    # Back-to-back kickoff of every missing terminal: one ProcessStartInfo WT
    # invocation each, exact argument boundaries, no cmd.exe/PowerShell
    # re-parsing, no waits, prompt process-object disposal. One terminal's
    # invocation failure never blocks later independent terminals.
    param(
        [Parameter(Mandatory)]$Plan,
        [string]$WtPath,
        [scriptblock]$ProcessStarter = $null
    )

    $kicked = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()
    $claimed = [System.Collections.Generic.HashSet[long]]::new()
    $waitForWindow = ($null -eq $ProcessStarter)

    # The trusted Windows Terminal launcher (installed: the administrator-
    # protected package executable; repository: the explicit test stub) is
    # resolved lazily exactly once, immediately before the first actual
    # launch. A failed trust validation throws before any Process.Start.
    $resolvedWtPath = $WtPath

    foreach ($record in @($Plan.Terminals)) {
        if ($record.State -ne "missing") {
            continue
        }

        if ([string]::IsNullOrWhiteSpace($resolvedWtPath)) {
            $resolvedWtPath = Resolve-DevWSTrustedWindowsTerminalPath
        }

        $startedAt = [DateTimeOffset]::UtcNow
        $baselineHwnds = if ($waitForWindow) { @(Get-DevWSTerminalTopLevelHwnds) } else { @() }
        $newHwnd = [long]0
        $newProcessId = 0
        $newProcessStart = ""
        $newWindowRuntimeId = ""
        $newTabRuntimeIds = @()

        try {
            if ($null -ne $ProcessStarter) {
                & $ProcessStarter $record
            }
            else {
                $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
                $startInfo.FileName = $resolvedWtPath
                $startInfo.UseShellExecute = $false
                $startInfo.CreateNoWindow = $true

                foreach ($argument in @($record.CreateArguments)) {
                    [void]$startInfo.ArgumentList.Add([string]$argument)
                }

                $process = [System.Diagnostics.Process]::Start($startInfo)
                $process.Dispose()
            }
        }
        catch {
            $failures.Add([pscustomobject]@{
                Order      = [int]$record.Order
                TerminalId = [string]$record.TerminalId
                Ref        = "$([string]$Plan.SetId)/$($record.TerminalId)"
                Message    = $_.Exception.Message
            }) | Out-Null
            continue
        }

        if ($waitForWindow) {
            # A new HWND is only a timing signal here, never identity. Wait
            # briefly for the initial window to materialize, then correlate the
            # exact window through a GUID-titled locator tab.
            $materializeDeadline = [DateTimeOffset]::UtcNow.AddSeconds(10)

            while ([DateTimeOffset]::UtcNow -lt $materializeDeadline) {
                $afterLaunch = @(Get-DevWSTerminalTopLevelHwnds)
                $novel = @($afterLaunch | Where-Object {
                    $candidateHwnd = [long]$_
                    -not ($baselineHwnds -contains $candidateHwnd) -and -not $claimed.Contains($candidateHwnd)
                })

                if ($novel.Count -gt 0) {
                    break
                }

                Start-Sleep -Milliseconds 150
            }

            try {
                $correlated = Get-DevWSLaunchWindowIdentity `
                    -WindowId ([string]$record.WindowId) `
                    -ConfiguredTabCount (@($record.Terminal.tabs).Count) `
                    -BaselineHwnds $baselineHwnds `
                    -ClaimedHwnds @($claimed) `
                    -TimeoutSeconds $script:DevWSTerminalLaunchIdentityTimeoutSecondsDefault
            }
            catch {
                $failures.Add([pscustomobject]@{
                    Order      = [int]$record.Order
                    TerminalId = [string]$record.TerminalId
                    Ref        = "$([string]$Plan.SetId)/$($record.TerminalId)"
                    Message    = "could not positively correlate the created window: $($_.Exception.Message)"
                }) | Out-Null
                continue
            }

            $newHwnd = [long]$correlated.Hwnd
            $newProcessId = [int]$correlated.ProcessId
            $newProcessStart = [string]$correlated.ProcessStartTimeUtc
            $newWindowRuntimeId = [string]$correlated.WindowRuntimeId
            $newTabRuntimeIds = @($correlated.TabRuntimeIds)

            [void]$claimed.Add($newHwnd)
        }

        $kicked.Add([pscustomobject]@{
            Order               = [int]$record.Order
            TerminalId          = [string]$record.TerminalId
            WindowId            = [string]$record.WindowId
            CreateArguments     = $record.CreateArguments
            StartedAtUtc        = $startedAt
            DeadlineUtc         = $startedAt.AddSeconds($script:DevWSTerminalLaunchIdentityTimeoutSecondsDefault)
            Hwnd                = [long]$newHwnd
            ProcessId           = [int]$newProcessId
            ProcessStartTimeUtc = [string]$newProcessStart
            WindowRuntimeId     = [string]$newWindowRuntimeId
            TabRuntimeIds       = @($newTabRuntimeIds)
        }) | Out-Null
    }

    return [pscustomobject]@{
        Kicks    = $kicked.ToArray()
        Failures = $failures.ToArray()
    }
}

function Complete-DevWSTerminalLaunchPlan {
    # Shared completion: finalize present terminals exactly like the historic
    # worker (move + activeTab + runtime-state when the source was UIA), then
    # resolve every kicked terminal through ONE batch snapshot per polling tick.
    # Plan-level failures (ambiguous/failed classification) and kick failures
    # aggregate with completion failures in configured terminal order.
    param(
        [Parameter(Mandatory)]$Plan,
        $KickResult = $null,
        [AllowEmptyCollection()][object[]]$Kicks = @(),
        [int]$PollMilliseconds = $script:DevWSTerminalLaunchPollMillisecondsDefault,
        [scriptblock]$SnapshotProvider = $null
    )

    if ($null -eq $SnapshotProvider) {
        $SnapshotProvider = { Get-DevWSTerminalWindowSnapshot }
    }

    $failures = [System.Collections.Generic.List[object]]::new()
    $finalized = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $setId = [string]$Plan.SetId

    if ($null -ne $KickResult) {
        foreach ($failure in @($KickResult.Failures)) {
            $failures.Add($failure) | Out-Null
        }

        $kicks = @($KickResult.Kicks)
    }
    else {
        $kicks = @($Kicks)
    }

    # Classification-level refusals are terminal failures too: an ambiguous
    # windowId can never be launched and a failed terminal never started.
    foreach ($record in @($Plan.Terminals)) {
        if ($record.State -eq "ambiguous") {
            $failures.Add([pscustomobject]@{
                Order      = [int]$record.Order
                TerminalId = [string]$record.TerminalId
                Ref        = "$setId/$($record.TerminalId)"
                Message    = if (-not [string]::IsNullOrWhiteSpace([string]$record.Diagnostic)) { [string]$record.Diagnostic } else { "the managed windowId is ambiguous; refusing to choose." }
            }) | Out-Null
        }
        elseif ($record.State -eq "failed") {
            $failures.Add([pscustomobject]@{
                Order      = [int]$record.Order
                TerminalId = [string]$record.TerminalId
                Ref        = "$setId/$($record.TerminalId)"
                Message    = [string]$record.Error
            }) | Out-Null
        }
    }

    $recordsByOrder = @{}
    foreach ($record in @($Plan.Terminals)) {
        $recordsByOrder[[int]$record.Order] = $record
    }

    # ---- Present terminals: move + activeTab (+ state refresh when UIA) ------
    foreach ($record in @($Plan.Terminals)) {
        if ($record.State -ne "present") {
            continue
        }

        $ref = "$setId/$($record.TerminalId)"

        try {
            if ([bool]$record.ApplyGeometry) {
                Move-DevWSWindowHwnd `
                    -Hwnd ([long]$record.Hwnd) `
                    -Layout $record.Layout `
                    -Context "terminal '$ref' ($($record.WindowId))"
            }
            else {
                Write-DevWSLaunchTrace -Event "layout-geometry-skipped" -Data ([ordered]@{
                    set = $setId
                    id  = [string]$record.TerminalId
                })
            }

            $recordWindowRuntimeId = if ($null -ne $record.PSObject.Properties["WindowRuntimeId"]) { [string]$record.WindowRuntimeId } else { "" }
            $recordTabRuntimeIds = @()
            if ($null -ne $record.PSObject.Properties["TabRuntimeIds"] -and $null -ne $record.TabRuntimeIds) {
                $recordTabRuntimeIds = @($record.TabRuntimeIds)
            }
            $activeTabIndex = [int]$record.ActiveTab
            $activeTabRuntimeId = if ($recordTabRuntimeIds.Count -gt $activeTabIndex) { [string]$recordTabRuntimeIds[$activeTabIndex] } else { "" }

            if (-not [string]::IsNullOrWhiteSpace($activeTabRuntimeId)) {
                [void](Select-DevWSTabByRuntimeIdFromHwnd `
                    -Hwnd ([long]$record.Hwnd) `
                    -RuntimeId $activeTabRuntimeId `
                    -Context "terminal '$ref' ($($record.WindowId))")
            }
            elseif ([bool]$record.TitleFamilyVerified) {
                [void](Select-DevWSTabByManagedIndexFromHwnd `
                    -Hwnd ([long]$record.Hwnd) `
                    -WindowId ([string]$record.WindowId) `
                    -ConfiguredIndex $activeTabIndex `
                    -Context "terminal '$ref' ($($record.WindowId))")
            }
            else {
                $warnings.Add("Terminal '$($record.TerminalId)' in set '$setId' was focused but activeTab $activeTabIndex was not applied: no verified tab lifetime identity is recorded for this already-running window.") | Out-Null
            }

            $updateRuntimeId = $recordWindowRuntimeId
            $updateTabRuntimeIds = @($recordTabRuntimeIds)

            if ([string]::IsNullOrWhiteSpace($updateRuntimeId) -and [bool]$record.TitleFamilyVerified) {
                $runtime = Get-DevWSTerminalRuntimeIdentity -Hwnd ([long]$record.Hwnd)

                if ($null -ne $runtime -and [bool]$runtime.Ok -and [int]$runtime.NameReadFailures -eq 0) {
                    $enrichEntries = [System.Collections.Generic.List[object]]::new()
                    $enrichIds = @($runtime.TabRuntimeIds)
                    $enrichNames = @($runtime.TabNames)

                    for ($tabIndex = 0; $tabIndex -lt @($enrichIds).Count; $tabIndex++) {
                        $enrichEntries.Add([pscustomobject]@{
                            RuntimeId = [string]$enrichIds[$tabIndex]
                            Name      = if ($tabIndex -lt @($enrichNames).Count) { [string]$enrichNames[$tabIndex] } else { "" }
                        }) | Out-Null
                    }

                    $mapping = Get-DevWSConfiguredTabRuntimeMapping `
                        -WindowId ([string]$record.WindowId) `
                        -ConfiguredTabCount (@($record.Terminal.tabs).Count) `
                        -Entries $enrichEntries.ToArray()

                    if ([bool]$mapping.Ok) {
                        $updateRuntimeId = [string]$runtime.WindowRuntimeId
                        $updateTabRuntimeIds = @($mapping.Mapping)
                    }
                }
            }

            if (-not [string]::IsNullOrWhiteSpace($updateRuntimeId)) {
                Update-DevWSRuntimeTerminal `
                    -SetId $setId `
                    -Id $record.TerminalId `
                    -WindowId $record.WindowId `
                    -Hwnd ([long]$record.Hwnd) `
                    -ProcessId $(if ($null -ne $record.PSObject.Properties["ProcessId"]) { [int]$record.ProcessId } else { 0 }) `
                    -ProcessStartTimeUtc $(if ($null -ne $record.PSObject.Properties["ProcessStartTimeUtc"]) { [string]$record.ProcessStartTimeUtc } else { "" }) `
                    -WindowRuntimeId $updateRuntimeId `
                    -TabRuntimeIds $updateTabRuntimeIds
            }
            elseif ([string]$record.Source -eq "snapshot") {
                Update-DevWSRuntimeTerminal -SetId $setId -Id $record.TerminalId -WindowId $record.WindowId -Hwnd ([long]$record.Hwnd)
            }

            $finalized.Add($ref) | Out-Null
        }
        catch {
            $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = $_.Exception.Message }) | Out-Null
        }
    }

    # ---- Kicked terminals: one shared batch snapshot per tick ---------------
    $pending = [System.Collections.Generic.List[object]]::new()

    foreach ($kick in @($kicks)) {
        $record = $recordsByOrder[[int]$kick.Order]

        if ($null -eq $record -or $record.State -ne "missing") {
            continue
        }

        $pending.Add([pscustomobject]@{ Kick = $kick; Record = $record }) | Out-Null
    }

    while ($pending.Count -gt 0) {
        $snapshot = @(& $SnapshotProvider)
        $remaining = [System.Collections.Generic.List[object]]::new()

        foreach ($entry in $pending) {
            $record = $entry.Record
            $kick = $entry.Kick
            $windowId = [string]$record.WindowId
            $ref = "$setId/$($record.TerminalId)"

            if ([long]$kick.Hwnd -gt 0) {
                $hwnd = [long]$kick.Hwnd
                $kickProcessId = if ($null -ne $kick.PSObject.Properties["ProcessId"]) { [int]$kick.ProcessId } else { 0 }
                $kickProcessStart = if ($null -ne $kick.PSObject.Properties["ProcessStartTimeUtc"]) { [string]$kick.ProcessStartTimeUtc } else { "" }
                $kickWindowRuntimeId = if ($null -ne $kick.PSObject.Properties["WindowRuntimeId"]) { [string]$kick.WindowRuntimeId } else { "" }
                $kickTabRuntimeIds = @()
                if ($null -ne $kick.PSObject.Properties["TabRuntimeIds"] -and $null -ne $kick.TabRuntimeIds) {
                    $kickTabRuntimeIds = @($kick.TabRuntimeIds)
                }

                if (-not (Test-DevWSWindowHwnd -Hwnd $hwnd) -or
                    -not (Test-DevWSTerminalTopLevelHwnd -Hwnd $hwnd) -or
                    -not (Test-DevWSProcessNameIsWindowsTerminal -ProcessName (Get-DevWSWindowHwndProcessName -Hwnd $hwnd)) -or
                    ($kickProcessId -gt 0 -and -not (Test-DevWSWindowProcessIdentity -Hwnd $hwnd -ProcessId $kickProcessId -ProcessStartTimeUtc $kickProcessStart))) {
                    $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the created window identity changed before completion." }) | Out-Null
                    continue
                }

                $configuredCount = @($record.Terminal.tabs).Count
                $runtime = $null

                if (-not [string]::IsNullOrWhiteSpace($kickWindowRuntimeId)) {
                    $runtime = Get-DevWSTerminalRuntimeIdentity -Hwnd $hwnd

                    if ($null -eq $runtime -or -not [bool]$runtime.Ok) {
                        $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the created window lifetime identity could not be re-read before completion." }) | Out-Null
                        continue
                    }

                    if ([string]$runtime.WindowRuntimeId -cne $kickWindowRuntimeId) {
                        $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the created window lifetime identity changed before completion." }) | Out-Null
                        continue
                    }

                    if ([int]$runtime.TabCount -ne $configuredCount -or [int]$runtime.RuntimeIdFailures -gt 0) {
                        $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the created window reports $($runtime.TabCount) tabs with $($runtime.RuntimeIdFailures) unreadable tab identities; expected exactly $configuredCount." }) | Out-Null
                        continue
                    }

                    $currentEntries = [System.Collections.Generic.List[object]]::new()

                    foreach ($currentId in @($runtime.TabRuntimeIds)) {
                        $currentEntries.Add([pscustomobject]@{ RuntimeId = [string]$currentId; Name = "" }) | Out-Null
                    }

                    $creationMapping = Get-DevWSConfiguredTabRuntimeMapping `
                        -WindowId $windowId `
                        -ConfiguredTabCount $configuredCount `
                        -StoredRuntimeIds $kickTabRuntimeIds `
                        -Entries $currentEntries.ToArray()

                    if (-not [bool]$creationMapping.Ok -or [int]$creationMapping.MatchedConfiguredCount -ne $configuredCount) {
                        $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the created window no longer contains every configured tab lifetime id; refusing to persist a partial or reordered mapping." }) | Out-Null
                        continue
                    }

                    # Keep the creation-time configured-order mapping. A later
                    # visual reorder must not renumber configured tabs.
                    $kickTabRuntimeIds = @()
                    if ($null -ne $creationMapping -and $null -ne $creationMapping.Mapping) {
                        $kickTabRuntimeIds = @($creationMapping.Mapping)
                    }
                }
                else {
                    $read = Read-DevWSTerminalHwndTabs -Hwnd $hwnd

                    if ($read.HwndPresent -and $read.ReadOk -and -not (Test-DevWSCreatedTabCount -ActualCount ([int]$read.RawCount) -ConfiguredCount $configuredCount)) {
                        $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = "the window reports $($read.RawCount) tabs for $configuredCount configured tabs; wt may have attached to an existing window." }) | Out-Null
                        continue
                    }
                }

                try {
                    if ([bool]$record.ApplyGeometry) {
                        Move-DevWSWindowHwnd -Hwnd $hwnd -Layout $record.Layout -Context "terminal '$ref' ($windowId)"
                    }

                    $kickActiveTabIndex = [int]$record.ActiveTab
                    $kickActiveRuntimeId = if ($kickTabRuntimeIds.Count -gt $kickActiveTabIndex) { [string]$kickTabRuntimeIds[$kickActiveTabIndex] } else { "" }

                    if (-not [string]::IsNullOrWhiteSpace($kickActiveRuntimeId)) {
                        [void](Select-DevWSTabByRuntimeIdFromHwnd `
                            -Hwnd $hwnd `
                            -RuntimeId $kickActiveRuntimeId `
                            -Context "terminal '$ref' ($windowId)")
                    }
                    else {
                        # Injected test starters have no runtime correlation;
                        # production kicks always carry tab runtime ids.
                        [void](Select-DevWSTabByIndexFromHwnd `
                            -Hwnd $hwnd `
                            -Index ([int]$record.ActiveTab) `
                            -Context "terminal '$ref' ($windowId)")
                    }

                    Update-DevWSRuntimeTerminal `
                        -SetId $setId `
                        -Id $record.TerminalId `
                        -WindowId $windowId `
                        -Hwnd $hwnd `
                        -ProcessId $kickProcessId `
                        -ProcessStartTimeUtc $kickProcessStart `
                        -WindowRuntimeId $kickWindowRuntimeId `
                        -TabRuntimeIds $kickTabRuntimeIds

                    $finalized.Add($ref) | Out-Null
                }
                catch {
                    $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = $_.Exception.Message }) | Out-Null
                }

                continue
            }

            $matches = @($snapshot | Where-Object {
                (Test-DevWSProcessNameIsWindowsTerminal -ProcessName $_.ProcessName) -and
                (Test-DevWSTerminalTitleFamily -WindowId $windowId -TabNames $_.TabNames)
            })

            if ($matches.Count -gt 1) {
                $hwndList = @($matches | ForEach-Object { [long]$_.Hwnd }) -join ", "
                $failures.Add([pscustomobject]@{
                    Order      = [int]$record.Order
                    TerminalId = [string]$record.TerminalId
                    Ref        = $ref
                    Message    = "the created windowId '$windowId' is exposed by $($matches.Count) Windows Terminal windows (HWNDs $hwndList); refusing to choose."
                }) | Out-Null
                continue
            }

            if ($matches.Count -eq 1) {
                $match = $matches[0]
                $configuredCount = @($record.Terminal.tabs).Count

                # Safety net: a freshly created window holds exactly the
                # configured tabs. More (raw, duplicate-preserving) TabItems
                # means `wt -w` attached to an existing window and must be
                # reported, never silently kept. A temporarily lower count is
                # tolerated (UIA materialization lag).
                if (-not (Test-DevWSCreatedTabCount -ActualCount ([int]$match.RawCount) -ConfiguredCount $configuredCount)) {
                    $failures.Add([pscustomobject]@{
                        Order      = [int]$record.Order
                        TerminalId = [string]$record.TerminalId
                        Ref        = $ref
                        Message    = "the window reports $($match.RawCount) tabs for $configuredCount configured tabs; wt may have attached to an existing window."
                    }) | Out-Null
                    continue
                }

                try {
                    if ([bool]$record.ApplyGeometry) {
                        Move-DevWSWindowHwnd `
                            -Hwnd ([long]$match.Hwnd) `
                            -Layout $record.Layout `
                            -Context "terminal '$ref' ($windowId)"
                    }
                    else {
                        Write-DevWSLaunchTrace -Event "layout-geometry-skipped" -Data ([ordered]@{
                            set = $setId
                            id  = [string]$record.TerminalId
                        })
                    }

                    Update-DevWSRuntimeTerminal -SetId $setId -Id $record.TerminalId -WindowId $windowId -Hwnd ([long]$match.Hwnd)

                    $finalized.Add($ref) | Out-Null
                }
                catch {
                    $failures.Add([pscustomobject]@{ Order = [int]$record.Order; TerminalId = [string]$record.TerminalId; Ref = $ref; Message = $_.Exception.Message }) | Out-Null
                }

                continue
            }

            if ([DateTimeOffset]::UtcNow -gt $kick.DeadlineUtc) {
                $failures.Add([pscustomobject]@{
                    Order      = [int]$record.Order
                    TerminalId = [string]$record.TerminalId
                    Ref        = $ref
                    Message    = "was created but could not be identified."
                }) | Out-Null
                continue
            }

            $remaining.Add($entry) | Out-Null
        }

        $pending = $remaining

        if ($pending.Count -gt 0) {
            Start-Sleep -Milliseconds $PollMilliseconds
        }
    }

    $orderedFailures = [System.Collections.Generic.List[string]]::new()

    foreach ($failure in @($failures | Sort-Object { $_.Order })) {
        $orderedFailures.Add("Terminal '$($failure.TerminalId)' in set '$setId': $($failure.Message)") | Out-Null
    }

    return [pscustomobject]@{
        SetId     = $setId
        Finalized = $finalized.ToArray()
        Failed    = @($failures | ForEach-Object { $_.Ref })
        Failures  = $orderedFailures.ToArray()
        Warnings  = $warnings.ToArray()
    }
}
