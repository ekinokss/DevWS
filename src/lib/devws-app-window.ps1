# DevWS Phase 8 app window resolution.
#
# Responsibilities:
#   - generic Win32 enumeration of real top-level windows (one process may own
#     several windows, so Get-Process.MainWindowHandle is never used);
#   - pure app match evaluation for the configured match kinds (exe,
#     processPathContains);
#   - bounded ownership classification against configured dedicated apps;
#   - pure selection/lifecycle resolution with the Pass 2 ambiguity policy:
#       dedicated: unique exact owner, otherwise adopt exactly one matching
#                  unowned window, otherwise fail ambiguity;
#       shared:    exactly one eligible (unowned by any dedicated item) match,
#                  otherwise fail ambiguity;
#   - pure external-session GROUP classification (windowHandling
#     'externalSession'): exact eligible visible-window collection and count,
#     never a primary HWND, fail-closed on ownership conflict/corruption;
#   - pure managed-window assignment (windowHandling 'managedWindows'):
#     marker-first per-child identity, never enumeration order, fail-closed on
#     ambiguity/ownership conflict;
#   - ownership tagging for adopted/created dedicated windows only (shared,
#     external-session and managed-window apps never receive a DevWS ownership
#     property).
#
# Required libraries (dot-source first): devws-config.ps1 (config helpers),
# devws-app-ownership.ps1 (Win32 ownership primitives) and devws-native.ps1
# (shared native runtime).

$script:DevWSAppLaunchTimeoutSecondsDefault = 12
$script:DevWSAppLaunchPollMillisecondsDefault = 500

function Initialize-DevWSAppWindowNative {
    # Guarded subsystem access to the shared native runtime. Repeated
    # dot-sourcing or repeated initialization is a type-presence no-op.
    if ($null -ne ([System.Management.Automation.PSTypeName]'DevWSAppWindowNative').Type) {
        return
    }

    Initialize-DevWSNativeRuntime
}

function Get-DevWSAppWindowCandidates {
    param([switch]$IncludeInvisible)

    Initialize-DevWSAppWindowNative

    # Fact acquisition is native: one EnumWindows pass plus visible-process
    # metadata, preserving enumeration order and the historical candidate
    # semantics (hidden records keep empty metadata, an inaccessible path
    # degrades to unavailable, disappearing processes never abort the pass).
    # PowerShell member lookup is case-insensitive, so the CLR candidate
    # properties keep every existing lowercase consumer working; matching,
    # ownership and lifecycle policy stay in PowerShell.
    return [DevWSAppWindowCandidateCollector]::CollectAppWindowCandidates($IncludeInvisible.IsPresent)
}

function Test-DevWSAppWindowMatch {
    param(
        [Parameter(Mandatory)]
        $Candidate,
        [Parameter(Mandatory)]
        $Match
    )

    # Pure match evaluation. Hidden windows (including Chromium helper
    # top-level windows) are never normal app candidates.
    if (-not [bool]$Candidate.visible) {
        return $false
    }

    $kind  = [string]$Match.kind
    $value = [string]$Match.value

    switch ($kind) {
        "exe" {
            $name = $null

            if (-not [string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
                $name = [System.IO.Path]::GetFileName([string]$Candidate.processPath)
            }
            elseif (-not [string]::IsNullOrWhiteSpace([string]$Candidate.processName)) {
                $name = [string]$Candidate.processName
            }

            return ($null -ne $name -and $name -ieq $value)
        }

        "processPathContains" {
            if ([string]::IsNullOrWhiteSpace([string]$Candidate.processPath)) {
                return $false
            }

            return (([string]$Candidate.processPath).IndexOf($value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
        }

        default {
            throw "Unsupported app match.kind '$kind' (supported: exe, processPathContains)."
        }
    }
}

function Get-DevWSConfiguredAppWindowMatches {
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        $Candidate
    )

    # Read-only diagnostic matching with full scoped identity: every matching
    # configured app across every set in config order, with its explicit mode.
    $matches = [System.Collections.Generic.List[object]]::new()

    foreach ($set in @(Get-DevWSSets -Config $Config)) {
        if ($null -eq $set) {
            continue
        }

        $setId = [string]$set.id

        foreach ($item in @($set.windows)) {
            if ($null -eq $item -or $item.type -ne "app") {
                continue
            }

            if (Test-DevWSAppWindowMatch -Candidate $Candidate -Match $item.match) {
                $matches.Add([pscustomobject]@{
                    SetId        = $setId
                    ItemId       = [string]$item.id
                    ScopedId     = "$setId/$([string]$item.id)"
                    InstanceMode = (Get-DevWSAppInstanceMode -Item $item)
                    App          = $item
                }) | Out-Null
            }
        }
    }

    return $matches.ToArray()
}

function Get-DevWSConfiguredAppDefinition {
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        [string]$ScopedId
    )

    # Resolve one configured app definition by scoped identity
    # ('<set>/<item>', case-insensitive); used to verify that an owned HWND
    # still matches the definition that owns it.
    foreach ($set in @(Get-DevWSSets -Config $Config)) {
        if ($null -eq $set) {
            continue
        }

        foreach ($item in @($set.windows)) {
            if ($null -eq $item -or $item.type -ne "app") {
                continue
            }

            if ("$([string]$set.id)/$([string]$item.id)" -ieq $ScopedId) {
                return $item
            }
        }
    }

    return $null
}

function Get-DevWSConfiguredDedicatedAppIdentities {
    param(
        [Parameter(Mandatory)]
        $Config
    )

    # Every explicitly dedicated app across all sets, in config order. The
    # bounded ownership lookup only ever checks these scoped identities.
    $identities = [System.Collections.Generic.List[object]]::new()

    foreach ($set in @(Get-DevWSSets -Config $Config)) {
        if ($null -eq $set) {
            continue
        }

        $setId = [string]$set.id

        foreach ($item in @($set.windows)) {
            if ($null -eq $item -or $item.type -ne "app") {
                continue
            }

            if ((Get-DevWSAppInstanceMode -Item $item) -eq "dedicated") {
                $identities.Add([pscustomobject]@{
                    SetId  = $setId
                    ItemId = [string]$item.id
                    Key    = "$setId/$([string]$item.id)"
                }) | Out-Null
            }
        }
    }

    return $identities.ToArray()
}

function Get-DevWSRenameSetDedicatedIdentities {
    param(
        [Parameter(Mandatory)]
        $Set
    )

    # The dedicated-ownership identities of exactly ONE set, in config order.
    # `ws rename-set` ownership lookups are ALWAYS bounded to this list: an
    # ownership property belonging only to another set (or to no configured
    # set) is invisible to the rename preflight and can never block it.
    $identities = [System.Collections.Generic.List[object]]::new()
    $setId = [string]$Set.id

    foreach ($item in @($Set.windows)) {
        if ($null -eq $item -or $item.type -ne "app") {
            continue
        }

        if ((Get-DevWSAppInstanceMode -Item $item) -eq "dedicated") {
            $identities.Add([pscustomobject]@{
                SetId  = $setId
                ItemId = [string]$item.id
            }) | Out-Null
        }
    }

    return $identities.ToArray()
}

function Get-DevWSRenameSetOwnershipBlockers {
    # Read-only fail-closed preflight for `ws rename-set` (accepted Candidate B
    # policy: refuse, never migrate). Reports every live window that carries an
    # exact ownership property of one of the TARGET SET's configured dedicated
    # apps (invariant-lowercase scoped identity, bounded lookups only). Shared
    # apps never carry ownership and therefore never block.
    #
    # Ownership-read corruption among the target set's bounded descriptors is
    # never guessed past: the helper throws so the rename refuses. Corruption
    # that does not involve this set's descriptors cannot be observed here.
    #
    # Synthetic callers may inject -Candidates (top-level candidate records)
    # and -OwnershipReader (bounded per-HWND ownership read) for deterministic
    # tests; production uses the real enumeration and real primitives.
    param(
        [Parameter(Mandatory)]
        $Set,
        [AllowNull()]
        [object[]]$Candidates = $null,
        [scriptblock]$OwnershipReader = $null
    )

    $setId = [string]$Set.id
    $identities = @(Get-DevWSRenameSetDedicatedIdentities -Set $Set)

    if ($identities.Count -eq 0) {
        # A set with no dedicated apps (shared-only or itemless) can never own
        # a window, so there is nothing to observe and nothing can block.
        return @()
    }

    $descriptors = @(Get-DevWSAppOwnershipDescriptors -Candidates $identities)

    if ($null -eq $OwnershipReader) {
        $OwnershipReader = {
            param($Hwnd, $BoundDescriptors)
            return (Get-DevWSAppOwnershipFromDescriptors -Hwnd $Hwnd -Descriptors $BoundDescriptors)
        }
    }

    if ($null -eq $Candidates) {
        $Candidates = @(Get-DevWSAppWindowCandidates -IncludeInvisible)
    }

    $blockers = [System.Collections.Generic.List[object]]::new()

    foreach ($candidate in @($Candidates)) {
        if ($null -eq $candidate) {
            continue
        }

        $owner = $null

        try {
            $owner = & $OwnershipReader ([long]$candidate.hwnd) $descriptors
        }
        catch {
            throw ("Cannot rename set '$setId': the dedicated-ownership preflight failed closed on window HWND $($candidate.hwnd). " + $_.Exception.Message)
        }

        if ($null -eq $owner) {
            continue
        }

        $ownerItemId = [string]$owner.ItemId

        $blockers.Add([pscustomobject]@{
            SetId       = $setId
            ItemId      = $ownerItemId
            ScopedId    = "$setId/$ownerItemId"
            Hwnd        = [long]$candidate.hwnd
            ProcessName = [string]$candidate.processName
            Title       = [string]$candidate.title
        }) | Out-Null
    }

    return $blockers.ToArray()
}

function Format-DevWSSetRenameOwnershipRefusal {
    # Actionable refusal text for a blocked rename. Identifies the set, every
    # live old-scoped dedicated owner (scoped id + HWND, plus process/title
    # when reliably available) and the recovery action.
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$SetId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Blockers
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("Cannot rename set '$SetId' while dedicated apps still own live windows:") | Out-Null

    foreach ($blocker in @($Blockers)) {
        $detail = ""

        if (-not [string]::IsNullOrWhiteSpace([string]$blocker.ProcessName)) {
            $detail = " (" + [string]$blocker.ProcessName

            if (-not [string]::IsNullOrWhiteSpace([string]$blocker.Title)) {
                $detail += " - '" + [string]$blocker.Title + "'"
            }

            $detail += ")"
        }

        $lines.Add("  dedicated app '$($blocker.ScopedId)' still owns live window HWND $($blocker.Hwnd)$detail.") | Out-Null
    }

    $lines.Add("Close that app and retry. No window was changed by this refusal.") | Out-Null

    return ($lines -join [Environment]::NewLine)
}

function Get-DevWSConfiguredManagedWindowIdentities {
    param([Parameter(Mandatory)]$Config)

    $identities = [System.Collections.Generic.List[object]]::new()

    foreach ($set in @(Get-DevWSSets -Config $Config)) {
        if ($null -eq $set) { continue }

        foreach ($app in @($set.windows)) {
            if ($null -eq $app -or [string]$app.type -ne "app") { continue }
            if ((Get-DevWSAppWindowHandling -Item $app) -ne "managedWindows") { continue }

            foreach ($managedWindow in @(Get-DevWSManagedWindows -Item $app)) {
                if (-not (Get-DevWSManagedWindowEnabled -Window $managedWindow)) { continue }

                $windowId = [string](Get-DevWSProperty -Object $managedWindow -Name "id")

                if ([string]::IsNullOrWhiteSpace($windowId)) { continue }

                $identities.Add([pscustomobject]@{
                    SetId    = [string]$set.id
                    ItemId   = [string]$app.id
                    WindowId = $windowId
                }) | Out-Null
            }
        }
    }

    return $identities.ToArray()
}

function Get-DevWSAppWindowProbe {
    param(
        [Parameter(Mandatory)]
        $Config,
        [AllowEmptyCollection()]
        [object[]]$Candidates,
        [switch]$TolerantOwnership
    )

    # Read-only classification of every live top-level window: match state plus
    # the single scoped dedicated owner (if any). Multiple ownership properties
    # on one window are corruption and fail through Get-DevWSAppOwnership.
    # -TolerantOwnership is diagnostic-only (detect-app): the corruption error
    # is captured per window instead of aborting the whole probe.
    if (-not $PSBoundParameters.ContainsKey("Candidates")) {
        $Candidates = @(Get-DevWSAppWindowCandidates -IncludeInvisible)
    }

    $identities  = @(Get-DevWSConfiguredDedicatedAppIdentities -Config $Config)
    $descriptors = @(Get-DevWSAppOwnershipDescriptors -Candidates $identities)
    $managedIdentities = @(Get-DevWSConfiguredManagedWindowIdentities -Config $Config)
    $managedDescriptors = @(Get-DevWSManagedWindowIdentityDescriptors -Candidates $managedIdentities)
    $probed = [System.Collections.Generic.List[object]]::new()

    foreach ($candidate in @($Candidates)) {
        $owner      = $null
        $ownerError = $null
        $managedIdentity = $null
        $managedIdentityError = $null

        try {
            $owner = Get-DevWSAppOwnershipFromDescriptors -Hwnd ([long]$candidate.hwnd) -Descriptors $descriptors
        }
        catch {
            if (-not $TolerantOwnership) {
                throw
            }

            $ownerError = $_.Exception.Message
        }

        try {
            $managedIdentity = Get-DevWSManagedWindowIdentityFromDescriptors -Hwnd ([long]$candidate.hwnd) -Descriptors $managedDescriptors
        }
        catch {
            $managedIdentityError = $_.Exception.Message
        }

        $probed.Add([pscustomobject]@{
            hwnd         = [long]$candidate.hwnd
            pid          = [uint32]$candidate.pid
            processName  = [string]$candidate.processName
            processPath  = [string]$candidate.processPath
            visible      = [bool]$candidate.visible
            class        = [string]$candidate.class
            title        = [string]$candidate.title
            ownerSetId   = if ($owner) { [string]$owner.SetId } else { $null }
            ownerItemId  = if ($owner) { [string]$owner.ItemId } else { $null }
            ownerKey     = if ($owner) { "$($owner.SetId)/$($owner.ItemId)" } else { $null }
            ownerError   = $ownerError
            managedSetId = if ($managedIdentity) { [string]$managedIdentity.SetId } else { $null }
            managedItemId = if ($managedIdentity) { [string]$managedIdentity.ItemId } else { $null }
            managedWindowId = if ($managedIdentity) { [string]$managedIdentity.WindowId } else { $null }
            managedIdentityKey = if ($managedIdentity) { "$($managedIdentity.SetId)/$($managedIdentity.ItemId)/$($managedIdentity.WindowId)" } else { $null }
            managedIdentityError = $managedIdentityError
        }) | Out-Null
    }

    return $probed.ToArray()
}

function Test-DevWSProbedWindowOwned {
    param(
        [Parameter(Mandatory)]
        $Probed
    )

    # Tolerant ownership predicate: a synthetic caller may expose a missing
    # owner key as an empty string rather than $null.
    return (-not [string]::IsNullOrWhiteSpace([string]$Probed.ownerKey))
}

function Set-DevWSProbedWindowOwnership {
    param(
        [AllowEmptyCollection()]
        [object[]]$Probed = @(),
        [Parameter(Mandatory)]
        [long]$Hwnd,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [string]$ItemId
    )

    # Synchronize an already-captured in-memory probe snapshot with a
    # successful Win32 ownership write. This is NOT a replacement for the Win32
    # ownership verification; it only updates the matching record so later
    # resolutions in the same launch transaction see the newly scoped owner.
    # An HWND that is not present in the supplied snapshot is never invented.
    foreach ($record in @($Probed)) {
        if ($null -eq $record) {
            continue
        }

        if ([long]$record.hwnd -eq $Hwnd) {
            # PowerShell 7.6 does not allow assigning a property that does not
            # already exist on a PSCustomObject; Add-Member -Force creates or
            # replaces the four ownership fields on any probe record shape.
            $record | Add-Member -MemberType NoteProperty -Name ownerSetId -Value $SetId -Force
            $record | Add-Member -MemberType NoteProperty -Name ownerItemId -Value $ItemId -Force
            $record | Add-Member -MemberType NoteProperty -Name ownerKey -Value "$SetId/$ItemId" -Force
            $record | Add-Member -MemberType NoteProperty -Name ownerError -Value $null -Force
        }
    }
}

function Resolve-DevWSAppWindowSelection {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Probed,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [string]$ItemId,
        [Parameter(Mandatory)]
        $Match,
        [Parameter(Mandatory)]
        [ValidateSet("dedicated", "shared")]
        [string]$Mode
    )

    # Pure steady-state selection. Returns:
    #   resolved       - Hwnd usable as-is
    #   adopt          - exactly one matching unowned window, caller tags it
    #   missing        - nothing suitable is currently visible
    #   ambiguous      - fail; DevWS never chooses arbitrarily
    #   owned-mismatch - exact owner exists but no longer matches the definition
    $targetKey = "$SetId/$ItemId"
    $matching  = @($Probed | Where-Object { Test-DevWSAppWindowMatch -Candidate $_ -Match $Match })

    if ($Mode -eq "dedicated") {
        $exact = @($Probed | Where-Object { (Test-DevWSProbedWindowOwned -Probed $_) -and ([string]$_.ownerKey) -ieq $targetKey })

        if ($exact.Count -gt 1) {
            $hwnds = @($exact | ForEach-Object { $_.hwnd }) -join ", "
            return [pscustomobject]@{
                Status  = "ambiguous"
                Hwnd    = 0
                Message = "App '$targetKey' ownership is corrupt: multiple live windows ($hwnds) carry ownership '$targetKey'. Close the duplicate windows or remove the stale ownership."
            }
        }

        if ($exact.Count -eq 1) {
            $ownedHwnd = [long]$exact[0].hwnd
            $ownedStillMatches = @($matching | Where-Object { [long]$_.hwnd -eq $ownedHwnd }).Count -gt 0

            if (-not $ownedStillMatches) {
                return [pscustomobject]@{
                    Status  = "owned-mismatch"
                    Hwnd    = $ownedHwnd
                    Message = "Window $ownedHwnd is owned by '$targetKey' but no longer matches the app definition (match $($Match.kind) '$($Match.value)'). DevWS will not claim a different window; update the app definition or close that window."
                }
            }

            return [pscustomobject]@{ Status = "resolved"; Hwnd = $ownedHwnd; Message = $null }
        }

        $unownedMatching = @($matching | Where-Object { -not (Test-DevWSProbedWindowOwned -Probed $_) })

        if ($unownedMatching.Count -eq 1) {
            return [pscustomobject]@{ Status = "adopt"; Hwnd = [long]$unownedMatching[0].hwnd; Message = $null }
        }

        if ($unownedMatching.Count -gt 1) {
            $hwnds = @($unownedMatching | ForEach-Object { $_.hwnd }) -join ", "
            return [pscustomobject]@{
                Status  = "ambiguous"
                Hwnd    = 0
                Message = "App '$targetKey' has $($unownedMatching.Count) matching unowned windows ($hwnds). Close the extra windows or make the app definition match exactly one window; DevWS never chooses arbitrarily."
            }
        }

        return [pscustomobject]@{ Status = "missing"; Hwnd = 0; Message = $null }
    }

    # shared: windows owned by ANY dedicated item are never eligible.
    $eligible = @($matching | Where-Object { -not (Test-DevWSProbedWindowOwned -Probed $_) })

    if ($eligible.Count -eq 1) {
        return [pscustomobject]@{ Status = "resolved"; Hwnd = [long]$eligible[0].hwnd; Message = $null }
    }

    if ($eligible.Count -gt 1) {
        $hwnds = @($eligible | ForEach-Object { $_.hwnd }) -join ", "
        return [pscustomobject]@{
            Status  = "ambiguous"
            Hwnd    = 0
            Message = "App '$targetKey' is configured shared but $($eligible.Count) eligible matching windows exist ($hwnds). Close the extra windows or make the configuration/window ownership unambiguous."
        }
    }

    return [pscustomobject]@{ Status = "missing"; Hwnd = 0; Message = $null }
}

function Resolve-DevWSAppWindowGroup {
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Probed,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [string]$ItemId,
        [Parameter(Mandatory)]
        $Match,
        [Parameter(Mandatory)]
        [ValidateSet("single", "externalSession")]
        [string]$WindowHandling,
        [scriptblock]$VerifyCandidate = $null
    )

    # Pure external-session group classification (R2-B).
    #
    # An external-session app delegates its window arrangement and session to
    # the application itself. Its windows are therefore a GROUP, not one owned
    # window: this primitive returns every eligible HWND plus an exact count and
    # never designates a primary window. It is deliberately separate from
    # Resolve-DevWSAppWindowSelection, whose dedicated/shared behavior is
    # unchanged.
    #
    # Status vocabulary:
    #   present  - at least one eligible visible matching window; WindowCount and
    #              Hwnds are exact and Hwnds preserve probe order;
    #   missing  - zero eligible matching windows;
    #   conflict - an eligible matching window carries a DevWS ownership
    #              property (another app's, or a stale tag of this scoped id);
    #              external groups never own windows and never ignore the tag;
    #   error    - the snapshot or ownership facts are not trustworthy
    #              (corrupted ownership, an incoherent duplicate HWND, an
    #              invalid record, or a failed live re-verification). An error
    #              is NEVER downgraded to 'missing'.
    #
    # -VerifyCandidate is an optional deterministic seam for the caller's live
    # re-check: it receives one matching record and returns $true only while the
    # HWND is still present, visible and matching. A false result excludes the
    # window from the count (it is reported in DisappearedHwnds); a throw is an
    # error. Without it the classifier is purely a function of the snapshot.
    $targetKey = "$SetId/$ItemId"
    $result = [ordered]@{
        TargetKey        = $targetKey
        WindowHandling   = $WindowHandling
        Status           = "error"
        WindowCount      = 0
        Hwnds            = @()
        Conflicts        = @()
        DisappearedHwnds = @()
        Message          = $null
    }

    if ($WindowHandling -cne "externalSession") {
        $result.Message = "App '$targetKey' uses windowHandling '$WindowHandling'; an external-session window group can only be classified for 'externalSession' apps."
        return [pscustomobject]$result
    }

    $matching = [System.Collections.Generic.List[object]]::new()
    $byHwnd   = [System.Collections.Generic.Dictionary[long, object]]::new()

    foreach ($candidate in @($Probed)) {
        if ($null -eq $candidate) {
            $result.Message = "App '$targetKey' window group cannot be classified: the probe snapshot contains a null candidate record."
            return [pscustomobject]$result
        }

        if (-not (Test-DevWSAppWindowMatch -Candidate $candidate -Match $Match)) {
            continue
        }

        $hwndValue = Get-DevWSProperty -Object $candidate -Name "hwnd"
        $hwnd      = [long]0

        if ($hwndValue -is [bool] -or -not [long]::TryParse([string]$hwndValue, [ref]$hwnd) -or $hwnd -le 0) {
            $result.Message = "App '$targetKey' window group cannot be classified: the probe snapshot contains a matching record with an invalid window handle ('$hwndValue')."
            return [pscustomobject]$result
        }

        if ($byHwnd.ContainsKey($hwnd)) {
            # One HWND can never be two windows. Identical duplicate records
            # collapse; records that disagree about the same handle make the
            # snapshot incoherent, so no count is reported at all.
            $existing        = $byHwnd[$hwnd]
            $differentFields = [System.Collections.Generic.List[string]]::new()

            foreach ($field in @("pid", "processPath", "visible", "ownerKey", "ownerError")) {
                $left  = [string](Get-DevWSProperty -Object $existing  -Name $field)
                $right = [string](Get-DevWSProperty -Object $candidate -Name $field)

                if ($left -cne $right) {
                    $differentFields.Add($field) | Out-Null
                }
            }

            if ($differentFields.Count -gt 0) {
                $result.Message = "App '$targetKey' window group cannot be classified: the probe snapshot lists HWND $hwnd more than once with conflicting facts ($($differentFields -join ', ')). A duplicated handle is never counted twice."
                return [pscustomobject]$result
            }

            continue
        }

        $byHwnd[$hwnd] = $candidate
        $matching.Add($candidate) | Out-Null
    }

    $eligible    = [System.Collections.Generic.List[object]]::new()
    $disappeared = [System.Collections.Generic.List[long]]::new()

    foreach ($record in $matching) {
        if ($null -ne $VerifyCandidate) {
            try {
                $stillEligible = & $VerifyCandidate $record
            }
            catch {
                $result.DisappearedHwnds = @($disappeared.ToArray())
                $result.Message = "App '$targetKey' window group cannot be classified: re-verifying HWND $($record.hwnd) failed ($($_.Exception.Message)). No window was changed."
                return [pscustomobject]$result
            }

            if (-not [bool]$stillEligible) {
                $disappeared.Add([long]$record.hwnd) | Out-Null
                continue
            }
        }

        $eligible.Add($record) | Out-Null
    }

    $result.DisappearedHwnds = @($disappeared.ToArray())

    $conflicts   = [System.Collections.Generic.List[object]]::new()
    $ownerErrors = [System.Collections.Generic.List[object]]::new()

    foreach ($record in $eligible) {
        $ownerError = [string](Get-DevWSProperty -Object $record -Name "ownerError")

        if (-not [string]::IsNullOrWhiteSpace($ownerError)) {
            $ownerErrors.Add([pscustomobject]@{
                Hwnd  = [long]$record.hwnd
                Error = $ownerError
            }) | Out-Null
            continue
        }

        if (Test-DevWSProbedWindowOwned -Probed $record) {
            $conflicts.Add([pscustomobject]@{
                Hwnd     = [long]$record.hwnd
                OwnerKey = [string]$record.ownerKey
            }) | Out-Null
        }
    }

    if ($ownerErrors.Count -gt 0) {
        $details = @($ownerErrors | ForEach-Object { "HWND $($_.Hwnd): $($_.Error)" }) -join "; "
        $result.Message = "App '$targetKey' window group cannot be classified: ownership is unreadable ($details). The group is not reported as missing and no fallback window is chosen."
        return [pscustomobject]$result
    }

    if ($conflicts.Count -gt 0) {
        $details = @($conflicts | ForEach-Object { "HWND $($_.Hwnd) carries '$($_.OwnerKey)'" }) -join "; "
        $result.Status    = "conflict"
        $result.Conflicts = @($conflicts.ToArray())
        $result.Message   = "App '$targetKey' window group cannot be classified: $details. An external-session group never owns or claims windows; close the conflicting window or remove the stale DevWS ownership before retrying. No window was changed."
        return [pscustomobject]$result
    }

    if ($eligible.Count -eq 0) {
        $result.Status = "missing"
        return [pscustomobject]$result
    }

    $result.Status      = "present"
    $result.WindowCount = $eligible.Count
    $result.Hwnds       = @($eligible | ForEach-Object { [long]$_.hwnd })

    return [pscustomobject]$result
}

function Test-DevWSManagedWindowTitleMatch {
    param(
        [AllowEmptyString()]
        [string]$Title,
        $Rule
    )

    # Persistent title markers are display-plus-identity evidence supplied by
    # the application or an existing window-title extension. Matching is deliberately
    # narrow: an explicit contains/regex rule, never a heuristic over changing
    # page titles.
    if ($null -eq $Rule) {
        return $false
    }

    $kind  = [string](Get-DevWSProperty -Object $Rule -Name "kind")
    $value = [string](Get-DevWSProperty -Object $Rule -Name "value")

    if ([string]::IsNullOrWhiteSpace($value)) {
        return $false
    }

    switch ($kind) {
        "contains" {
            return ($Title.IndexOf($value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
        }

        "regex" {
            try {
                return [regex]::IsMatch($Title, $value, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            }
            catch {
                return $false
            }
        }

        default {
            return $false
        }
    }
}

function Get-DevWSManagedWindowSelectionLayout {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)]$Window,
        [AllowNull()]$Placements = $null
    )

    $key = "$([string]$App.id)/$([string]$Window.id)"

    if ($null -ne $Placements -and $Placements -is [System.Collections.IDictionary] -and $Placements.Contains($key)) {
        $placement = $Placements[$key]
        $apply = Get-DevWSProperty -Object $placement -Name "ApplyGeometry"
        $layout = Get-DevWSProperty -Object $placement -Name "Layout"

        if (($null -eq $apply -or [bool]$apply) -and $null -ne $layout) {
            return $layout
        }

        return $null
    }

    return (Get-DevWSProperty -Object $Window -Name "layout")
}

function Get-DevWSManagedWindowSelectionMatchCost {
    param(
        [Parameter(Mandatory)]$Rect,
        [Parameter(Mandatory)]$Layout
    )

    if ($null -eq $Rect) {
        return [double]::MaxValue
    }

    $wx = [double]$Rect.x
    $wy = [double]$Rect.y
    $ww = [double]$Rect.w
    $wh = [double]$Rect.h
    $lx = [double]$Layout.x
    $ly = [double]$Layout.y
    $lw = [double]$Layout.w
    $lh = [double]$Layout.h

    if ($ww -le 0 -or $wh -le 0 -or $lw -le 0 -or $lh -le 0) {
        return [double]::MaxValue
    }

    $centerDistance = [Math]::Abs(($wx + ($ww / 2)) - ($lx + ($lw / 2))) + [Math]::Abs(($wy + ($wh / 2)) - ($ly + ($lh / 2)))
    $sizeDistance = ([Math]::Abs($ww - $lw) + [Math]::Abs($wh - $lh)) / 2

    return ($centerDistance + $sizeDistance)
}

function Get-DevWSManagedWindowSelectionMatchThreshold {
    param([Parameter(Mandatory)]$Layout)

    $size = [Math]::Max([double]$Layout.w, [double]$Layout.h)

    return [Math]::Max(250.0, (0.35 * $size))
}

function Invoke-DevWSManagedWindowGeometryPermutation {
    param(
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][double]$Total,
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][object[]]$Costs,
        [Parameter(Mandatory)][int]$DefinitionCount,
        [Parameter(Mandatory)][int]$WindowCount
    )

    if ($Index -eq $WindowCount) {
        if ($Total -lt $State.Best) {
            $State.Second = $State.Best
            $State.Best = $Total
            $State.BestAssignment = [int[]]$State.Current.Clone()
            $State.BestPairs = [double[]]$State.CurrentCosts.Clone()
        }
        elseif ($Total -lt $State.Second) {
            $State.Second = $Total
        }

        return
    }

    for ($definitionIndex = 0; $definitionIndex -lt $DefinitionCount; $definitionIndex++) {
        if ($State.Used[$definitionIndex]) {
            continue
        }

        $cost = [double]$Costs[$Index][$definitionIndex]
        $State.Used[$definitionIndex] = $true
        $State.Current[$Index] = $definitionIndex
        $State.CurrentCosts[$Index] = $cost

        Invoke-DevWSManagedWindowGeometryPermutation `
            -Index ($Index + 1) `
            -Total ($Total + $cost) `
            -State $State `
            -Costs $Costs `
            -DefinitionCount $DefinitionCount `
            -WindowCount $WindowCount

        $State.Used[$definitionIndex] = $false
    }
}

function Get-DevWSManagedWindowGeometryAssignments {
    # Spatial bootstrap for an application whose managed windows have no
    # durable title marker. Multi-window applications restore windows at their previous
    # positions, which DevWS itself set, so a clear one-to-one spatial match is
    # stable across restarts. The match is accepted only when every pair is
    # close, the best assignment is clearly better than the next one, and the
    # number of matching windows does not exceed the configured definitions.
    # Ambiguous or overlapping windows stay unresolved; no enumeration order or
    # page title is ever an input.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Definitions,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Windows,
        [Parameter(Mandatory)]$App,
        [AllowNull()]$Placements = $null
    )

    if ($Definitions.Count -eq 0 -or $Windows.Count -eq 0 -or
        $Windows.Count -gt $Definitions.Count -or $Definitions.Count -gt 6) {
        return @()
    }

    $layouts = [System.Collections.Generic.List[object]]::new()
    $thresholds = [System.Collections.Generic.List[double]]::new()

    foreach ($definition in $Definitions) {
        $layout = Get-DevWSManagedWindowSelectionLayout -App $App -Window $definition -Placements $Placements

        if ($null -eq $layout) {
            return @()
        }

        $width = [double]$layout.w
        $height = [double]$layout.h

        if ($width -le 0 -or $height -le 0) {
            return @()
        }

        $layouts.Add($layout) | Out-Null
        $thresholds.Add((Get-DevWSManagedWindowSelectionMatchThreshold -Layout $layout)) | Out-Null
    }

    $costs = [System.Collections.Generic.List[object]]::new()

    foreach ($window in $Windows) {
        $rect = Get-DevWSProperty -Object $window -Name "rect"

        if (($null -eq $rect -or [double]$rect.w -le 0 -or [double]$rect.h -le 0) -and
            $null -ne (Get-Command Get-DevWSWindowHwndRect -ErrorAction SilentlyContinue)) {
            try {
                $rect = Get-DevWSWindowHwndRect -Hwnd ([long]$window.hwnd)
            }
            catch {
                $rect = $null
            }
        }

        if ($null -eq $rect -or [double]$rect.w -le 0 -or [double]$rect.h -le 0) {
            return @()
        }

        $row = [double[]]::new($Definitions.Count)

        for ($definitionIndex = 0; $definitionIndex -lt $Definitions.Count; $definitionIndex++) {
            $row[$definitionIndex] = Get-DevWSManagedWindowSelectionMatchCost `
                -Rect $rect `
                -Layout $layouts[$definitionIndex]
        }

        $costs.Add($row) | Out-Null
    }

    $state = @{
        Used           = [bool[]]::new($Definitions.Count)
        Current        = [int[]]::new($Windows.Count)
        CurrentCosts   = [double[]]::new($Windows.Count)
        Best           = [double]::MaxValue
        Second         = [double]::MaxValue
        BestAssignment = $null
        BestPairs      = $null
    }

    Invoke-DevWSManagedWindowGeometryPermutation `
        -Index 0 `
        -Total 0 `
        -State $state `
        -Costs @($costs.ToArray()) `
        -DefinitionCount $Definitions.Count `
        -WindowCount $Windows.Count

    if ($null -eq $state.BestAssignment) {
        return @()
    }

    # A close runner-up means the windows are too similar in position/size to
    # identify safely. Exact ties are never broken by enumeration order, and an
    # exact match is allowed only when every other assignment is measurably
    # worse.
    if ($state.Second -le ($state.Best + 1.0)) {
        return @()
    }

    if ($state.Best -gt 0 -and $state.Second -lt ($state.Best * 1.5)) {
        return @()
    }

    $result = [System.Collections.Generic.List[object]]::new()

    for ($windowIndex = 0; $windowIndex -lt $Windows.Count; $windowIndex++) {
        $definitionIndex = [int]$state.BestAssignment[$windowIndex]
        $pairCost = [double]$state.BestPairs[$windowIndex]

        if ($pairCost -gt $thresholds[$definitionIndex]) {
            return @()
        }

        $result.Add([pscustomobject]@{
            WindowId = [string]$Definitions[$definitionIndex].id
            Hwnd     = [long]$Windows[$windowIndex].hwnd
            Title    = [string]$Windows[$windowIndex].title
            Cost     = $pairCost
        }) | Out-Null
    }

    return @($result.ToArray())
}

function Get-DevWSManagedWindowFlexibleMatchCost {
    # Flexible assignment always produces a finite preference cost. Windows
    # without readable geometry sort deterministically after measurable ones;
    # they are still assigned rather than causing valid restoration to fail.
    param(
        [Parameter(Mandatory)]
        $Definition,
        [Parameter(Mandatory)]
        $Window,
        [Parameter(Mandatory)]
        $App,
        [AllowNull()]
        $Placements = $null
    )

    $layout = Get-DevWSManagedWindowSelectionLayout -App $App -Window $Definition -Placements $Placements

    if ($null -eq $layout) {
        $layout = Get-DevWSProperty -Object $Definition -Name "layout"
    }

    if ($null -eq $layout) {
        return 1.0e12
    }

    $rect = Get-DevWSProperty -Object $Window -Name "rect"

    if (($null -eq $rect -or [double]$rect.w -le 0 -or [double]$rect.h -le 0) -and
        $null -ne (Get-Command Get-DevWSWindowHwndRect -ErrorAction SilentlyContinue)) {
        try {
            $rect = Get-DevWSWindowHwndRect -Hwnd ([long]$Window.hwnd)
        }
        catch {
            $rect = $null
        }
    }

    $cost = Get-DevWSManagedWindowSelectionMatchCost -Rect $rect -Layout $layout

    if ([double]::IsNaN($cost) -or [double]::IsInfinity($cost) -or $cost -ge 1.0e15) {
        return 1.0e12
    }

    return [double]$cost
}

function Get-DevWSManagedWindowMinCostAssignment {
    # Deterministic Hungarian (Kuhn-Munkres) minimum-cost perfect assignment on
    # a square cost matrix. Rows are processed in configured slot order and
    # columns in stable window-key order; strict comparisons make equal-cost
    # ties resolve to the lowest column index instead of depending on probe
    # enumeration order.
    param(
        [Parameter(Mandatory)]
        [double[,]]$Costs,
        [Parameter(Mandatory)]
        [int]$Size
    )

    if ($Size -le 0) {
        return [int[]]@()
    }

    $u = [double[]]::new($Size + 1)
    $v = [double[]]::new($Size + 1)
    $p = [int[]]::new($Size + 1)
    $way = [int[]]::new($Size + 1)

    for ($i = 1; $i -le $Size; $i++) {
        $p[0] = $i
        $j0 = 0
        $minv = [double[]]::new($Size + 1)
        $used = [bool[]]::new($Size + 1)

        for ($j = 0; $j -le $Size; $j++) {
            $minv[$j] = [double]::PositiveInfinity
        }

        do {
            $used[$j0] = $true
            $i0 = $p[$j0]
            $delta = [double]::PositiveInfinity
            $j1 = 0

            for ($j = 1; $j -le $Size; $j++) {
                if ($used[$j]) {
                    continue
                }

                $cur = $Costs[($i0 - 1), ($j - 1)] - $u[$i0] - $v[$j]

                if ($cur -lt $minv[$j]) {
                    $minv[$j] = $cur
                    $way[$j] = $j0
                }

                if ($minv[$j] -lt $delta) {
                    $delta = $minv[$j]
                    $j1 = $j
                }
            }

            if ($j1 -eq 0) {
                throw "Managed-window assignment could not find an augmenting path."
            }

            for ($j = 0; $j -le $Size; $j++) {
                if ($used[$j]) {
                    $u[$p[$j]] += $delta
                    $v[$j] -= $delta
                }
                else {
                    $minv[$j] -= $delta
                }
            }

            $j0 = $j1
        } while ($p[$j0] -ne 0)

        do {
            $j1 = $way[$j0]
            $p[$j0] = $p[$j1]
            $j0 = $j1
        } while ($j0 -ne 0)
    }

    $rowToColumn = [int[]]::new($Size)

    for ($j = 1; $j -le $Size; $j++) {
        if ($p[$j] -gt 0) {
            $rowToColumn[$p[$j] - 1] = $j - 1
        }
    }

    return $rowToColumn
}

function Resolve-DevWSManagedWindowFlexibleSelection {
    # Practical assignment policy:
    #   1. managedIdentityKey wins as a positive live-window identity;
    #   2. explicit titleMatch rules claim their marked windows (closest
    #      geometry, then stable HWND, if a marker matches more than one);
    #   3. remaining unmarked slots and remaining eligible unmarked windows are
    #      paired by deterministic global minimum geometric distance;
    #   4. unmatched slots stay missing so launch creates them, and unmatched
    #      windows remain untouched as excess.
    # No input enumeration order or page-title heuristic can influence the
    # result. Ownership conflicts remain failures before this function runs.
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Definitions,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Matching,
        [Parameter(Mandatory)]
        $App,
        [AllowNull()]
        $Placements = $null,
        [Parameter(Mandatory)]
        [string]$TargetKey,
        [Parameter(Mandatory)]
        $Result
    )

    $records = [System.Collections.Generic.List[object]]::new()
    $recordById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($definition in $Definitions) {
        $windowId = [string]$definition.id
        $record = [pscustomobject][ordered]@{
            WindowId          = $windowId
            Name              = [string]$definition.name
            Status            = "missing"
            Hwnd              = [long]0
            Title             = ""
            TitleMatch        = (Get-DevWSManagedWindowTitleMatch -Window $definition)
            Message           = $null
            GeometryBootstrap = $false
            ManagedIdentityKey = ""
            AssignmentSource  = "missing"
        }

        $records.Add($record) | Out-Null
        $recordById[$windowId] = $record
    }

    $claimed = [System.Collections.Generic.Dictionary[long, string]]::new()
    $blocked = [System.Collections.Generic.HashSet[long]]::new()

    # Phase 1: preserve positively identified windows whose live identity
    # property names this definition.
    foreach ($definition in $Definitions) {
        $windowId = [string]$definition.id
        $record = $recordById[$windowId]
        $identityKey = "$TargetKey/$windowId"
        $identityMatches = @($Matching | Where-Object {
            [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey") -ieq $identityKey
        })

        if ($identityMatches.Count -gt 1) {
            $record.Status = "ambiguous"
            $record.Message = "Managed-window identity matched $($identityMatches.Count) windows; no window was chosen."
            $record.AssignmentSource = "ambiguous-identity"

            foreach ($identityMatch in $identityMatches) {
                [void]$blocked.Add([long]$identityMatch.hwnd)
            }

            continue
        }

        if ($identityMatches.Count -eq 1) {
            $hwnd = [long]$identityMatches[0].hwnd

            if ($claimed.ContainsKey($hwnd)) {
                $record.Status = "ambiguous"
                $record.Message = "Window $hwnd is already claimed by managed window '$($claimed[$hwnd])'."
                $record.AssignmentSource = "ambiguous"
                continue
            }

            $record.Status = "resolved"
            $record.Hwnd = $hwnd
            $record.Title = [string]$identityMatches[0].title
            $record.ManagedIdentityKey = $identityKey
            $record.AssignmentSource = "identity"
            $claimed[$hwnd] = $windowId
        }
    }

    # Phase 2: explicit title markers claim remaining eligible unmarked-identity
    # windows. A marker that matches multiple windows picks by geometry then
    # stable HWND; the marker itself remains authoritative and geometry never
    # steals a window already positively identified.
    foreach ($definition in $Definitions) {
        $windowId = [string]$definition.id
        $record = $recordById[$windowId]

        if ($record.Status -ne "missing") {
            continue
        }

        $rule = Get-DevWSManagedWindowTitleMatch -Window $definition

        if ($null -eq $rule) {
            continue
        }

        $candidates = @($Matching | Where-Object {
            $hwnd = [long]$_.hwnd
            $candidateIdentity = [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey")

            (-not $claimed.ContainsKey($hwnd)) -and
            (-not $blocked.Contains($hwnd)) -and
            [string]::IsNullOrWhiteSpace($candidateIdentity) -and
            (Test-DevWSManagedWindowTitleMatch -Title ([string]$_.title) -Rule $rule)
        })

        if ($candidates.Count -eq 0) {
            continue
        }

        $bestCandidate = $null
        $bestCost = [double]::PositiveInfinity
        $bestHwnd = [long]::MaxValue

        foreach ($candidate in @($candidates | Sort-Object @{ Expression = { [long]$_.hwnd } })) {
            $candidateCost = Get-DevWSManagedWindowFlexibleMatchCost -Definition $definition -Window $candidate -App $App -Placements $Placements
            $candidateHwnd = [long]$candidate.hwnd

            if ($candidateCost -lt $bestCost -or
                ($candidateCost -eq $bestCost -and $candidateHwnd -lt $bestHwnd)) {
                $bestCandidate = $candidate
                $bestCost = $candidateCost
                $bestHwnd = $candidateHwnd
            }
        }

        if ($null -ne $bestCandidate) {
            $record.Status = "resolved"
            $record.Hwnd = $bestHwnd
            $record.Title = [string]$bestCandidate.title
            $record.ManagedIdentityKey = ""
            $record.GeometryBootstrap = $false
            $record.AssignmentSource = "title-marker"
            $claimed[$bestHwnd] = $windowId
        }
    }

    # Phase 3: deterministic geometry-preferred assignment for unmarked slots.
    $unmarkedDefinitions = @($Definitions | Where-Object {
        $record = $recordById[[string]$_.id]
        $null -eq (Get-DevWSManagedWindowTitleMatch -Window $_) -and
        $record.Status -eq "missing"
    })

    $unclaimedWindows = @($Matching | Where-Object {
        $hwnd = [long]$_.hwnd
        $candidateIdentity = [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey")

        (-not $claimed.ContainsKey($hwnd)) -and
        (-not $blocked.Contains($hwnd)) -and
        [string]::IsNullOrWhiteSpace($candidateIdentity)
    } | Sort-Object @{ Expression = { [long]$_.hwnd } })

    if ($unmarkedDefinitions.Count -gt 0 -and $unclaimedWindows.Count -gt 0) {
        $definitionCount = $unmarkedDefinitions.Count
        $windowCount = $unclaimedWindows.Count
        $size = [Math]::Max($definitionCount, $windowCount)
        $costs = [double[,]]::new($size, $size)

        for ($row = 0; $row -lt $size; $row++) {
            for ($column = 0; $column -lt $size; $column++) {
                if ($row -lt $definitionCount -and $column -lt $windowCount) {
                    $costs[$row, $column] = Get-DevWSManagedWindowFlexibleMatchCost `
                        -Definition $unmarkedDefinitions[$row] `
                        -Window $unclaimedWindows[$column] `
                        -App $App `
                        -Placements $Placements
                }
                else {
                    $costs[$row, $column] = 0.0
                }
            }
        }

        $assignment = @(Get-DevWSManagedWindowMinCostAssignment -Costs $costs -Size $size)

        for ($definitionIndex = 0; $definitionIndex -lt $definitionCount; $definitionIndex++) {
            $column = [int]$assignment[$definitionIndex]

            if ($column -lt 0 -or $column -ge $windowCount) {
                continue
            }

            $definition = $unmarkedDefinitions[$definitionIndex]
            $window = $unclaimedWindows[$column]
            $hwnd = [long]$window.hwnd
            $windowId = [string]$definition.id

            if ($claimed.ContainsKey($hwnd)) {
                continue
            }

            $record = $recordById[$windowId]
            $record.Status = "resolved"
            $record.Hwnd = $hwnd
            $record.Title = [string]$window.title
            $record.GeometryBootstrap = $true
            $record.ManagedIdentityKey = ""
            $record.AssignmentSource = "geometry"
            $claimed[$hwnd] = $windowId
        }
    }

    $Result.Windows = @($records.ToArray())
    $Result.PresentCount = @($records | Where-Object { $_.Status -eq "resolved" }).Count
    $Result.MissingCount = @($records | Where-Object { $_.Status -eq "missing" }).Count
    $Result.AmbiguousCount = @($records | Where-Object { $_.Status -eq "ambiguous" }).Count
    $Result.ExcessCount = @($Matching | Where-Object {
        $hwnd = [long]$_.hwnd
        $candidateIdentity = [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey")

        (-not $claimed.ContainsKey($hwnd)) -and
        (-not $blocked.Contains($hwnd)) -and
        [string]::IsNullOrWhiteSpace($candidateIdentity)
    }).Count

    if ($Result.AmbiguousCount -gt 0) {
        $details = @($records | Where-Object { $_.Status -eq "ambiguous" } | ForEach-Object { "'$($_.WindowId)': $($_.Message)" }) -join " "
        $Result.Status = "ambiguous"
        $Result.Message = "App '$TargetKey' has ambiguous managed windows. $details"
    }
    elseif ($Result.PresentCount -eq 0) {
        $Result.Status = "missing"
    }
    elseif ($Result.MissingCount -gt 0) {
        $Result.Status = "partial"
    }
    else {
        $Result.Status = "ok"
    }

    return [pscustomobject]$Result
}

function Resolve-DevWSManagedWindowSelection {
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Probed,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [string]$ItemId,
        [Parameter(Mandatory)]
        $App,
        [AllowNull()]
        $Placements = $null,
        [switch]$AllowGeometryBootstrap
    )

    # Pure, fail-closed assignment of live windows to configured managed-window
    # definitions.
    #
    # Identity rules:
    #   - an explicit titleMatch rule may claim exactly one eligible window;
    #   - a definition without a rule may claim exactly one still-unclaimed
    #     window only when it is the sole such definition;
    #   - with -AllowGeometryBootstrap and no markers at all, a clear saved-
    #     position assignment may identify windows; close or overlapping
    #     positions resolve nothing;
    #   - enumeration order is never used, changing page titles never create a
    #     match, and any collision is reported as ambiguous;
    #   - a matching window carrying DevWS ownership is a conflict because a
    #     managed-windows application is shared and must never own individual
    #     windows.
    $targetKey = "$SetId/$ItemId"
    $definitions = @(Get-DevWSManagedWindows -Item $App | Where-Object { Get-DevWSManagedWindowEnabled -Window $_ })
    $result = [ordered]@{
        TargetKey      = $targetKey
        Status         = "ok"
        Windows        = @()
        PresentCount   = 0
        MissingCount   = 0
        AmbiguousCount = 0
        ExcessCount    = 0
        Message        = $null
    }

    if ($definitions.Count -eq 0) {
        $result.Status = "error"
        $result.Message = "App '$targetKey' has no enabled managed-window definitions."
        return [pscustomobject]$result
    }

    $matching = [System.Collections.Generic.List[object]]::new()
    $ownerErrors = [System.Collections.Generic.List[string]]::new()
    $conflicts = [System.Collections.Generic.List[string]]::new()

    foreach ($candidate in @($Probed)) {
        if ($null -eq $candidate) {
            $result.Status = "error"
            $result.Message = "App '$targetKey' managed-window selection received a null candidate."
            return [pscustomobject]$result
        }

        if (-not (Test-DevWSAppWindowMatch -Candidate $candidate -Match $App.match)) {
            continue
        }

        $ownerError = [string](Get-DevWSProperty -Object $candidate -Name "ownerError")

        if (-not [string]::IsNullOrWhiteSpace($ownerError)) {
            $ownerErrors.Add("HWND $($candidate.hwnd): $ownerError") | Out-Null
            continue
        }

        $managedIdentityError = [string](Get-DevWSProperty -Object $candidate -Name "managedIdentityError")

        if (-not [string]::IsNullOrWhiteSpace($managedIdentityError)) {
            $ownerErrors.Add("HWND $($candidate.hwnd) managed identity: $managedIdentityError") | Out-Null
            continue
        }

        $ownerKey = [string](Get-DevWSProperty -Object $candidate -Name "ownerKey")

        if (-not [string]::IsNullOrWhiteSpace($ownerKey)) {
            $conflicts.Add("HWND $($candidate.hwnd) carries '$ownerKey'") | Out-Null
            continue
        }

        $matching.Add($candidate) | Out-Null
    }

    if ($ownerErrors.Count -gt 0) {
        $result.Status = "error"
        $result.Message = "App '$targetKey' managed windows cannot be resolved because ownership is unreadable ($(@($ownerErrors) -join '; '))."
        return [pscustomobject]$result
    }

    if ($conflicts.Count -gt 0) {
        $result.Status = "conflict"
        $result.Message = "App '$targetKey' managed windows cannot own live windows, but $(@($conflicts) -join '; '). Remove the stale DevWS ownership or close the conflicting window. No window was changed."
        return [pscustomobject]$result
    }

    if ([string](Get-DevWSManagedWindowAssignment -Item $App) -eq "flexible") {
        return (Resolve-DevWSManagedWindowFlexibleSelection `
            -Definitions $definitions `
            -Matching @($matching.ToArray()) `
            -App $App `
            -Placements $Placements `
            -TargetKey $targetKey `
            -Result $result)
    }

    $records = [System.Collections.Generic.List[object]]::new()
    $claimed = [System.Collections.Generic.Dictionary[long, string]]::new()
    $ambiguousIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $missingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $geometryByWindowId = @{}

    $allDefinitionsUnmarked = (@($definitions | Where-Object {
        $null -eq (Get-DevWSManagedWindowTitleMatch -Window $_)
    }).Count -eq $definitions.Count)
    $anyWindowIdentity = (@($matching | Where-Object {
        [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey") -like "$targetKey/*"
    }).Count -gt 0)

    if ($AllowGeometryBootstrap -and $allDefinitionsUnmarked -and -not $anyWindowIdentity) {
        $geometryWindows = @($matching | Where-Object {
            [string]::IsNullOrWhiteSpace([string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey"))
        })

        foreach ($assignment in @(Get-DevWSManagedWindowGeometryAssignments `
            -Definitions $definitions `
            -Windows $geometryWindows `
            -App $App `
            -Placements $Placements)) {
            $geometryByWindowId[[string]$assignment.WindowId] = $assignment
        }
    }

    foreach ($definition in $definitions) {
        $windowId = [string]$definition.id
        $name = [string]$definition.name
        $rule = Get-DevWSManagedWindowTitleMatch -Window $definition
        $record = [pscustomobject][ordered]@{
            WindowId          = $windowId
            Name              = $name
            Status            = "missing"
            Hwnd              = [long]0
            Title             = ""
            TitleMatch        = $rule
            Message           = $null
            GeometryBootstrap = $false
            ManagedIdentityKey = ""
        }

        $identityKey = "$targetKey/$windowId"
        $identityMatches = @($matching | Where-Object {
            [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey") -ieq $identityKey
        })
        $geometry = $geometryByWindowId[$windowId]

        if ($null -ne $geometry) {
            $hwnd = [long]$geometry.Hwnd

            if (-not $claimed.ContainsKey($hwnd)) {
                $record.Status = "resolved"
                $record.Hwnd = $hwnd
                $record.Title = [string]$geometry.Title
                $record.GeometryBootstrap = $true
                $claimed[$hwnd] = $windowId
            }
            else {
                $record.Status = "ambiguous"
                $record.Message = "Window $hwnd is already claimed by managed window '$($claimed[$hwnd])'."
                $ambiguousIds.Add($windowId) | Out-Null
                $ambiguousIds.Add([string]$claimed[$hwnd]) | Out-Null
            }
        }
        elseif ($identityMatches.Count -eq 1) {
            $hwnd = [long]$identityMatches[0].hwnd

            if (-not $claimed.ContainsKey($hwnd)) {
                $record.Status = "resolved"
                $record.Hwnd = $hwnd
                $record.Title = [string]$identityMatches[0].title
                $record.ManagedIdentityKey = $identityKey
                $claimed[$hwnd] = $windowId
            }
            else {
                $record.Status = "ambiguous"
                $record.Message = "Window $hwnd is already claimed by managed window '$($claimed[$hwnd])'."
                $ambiguousIds.Add($windowId) | Out-Null
                $ambiguousIds.Add([string]$claimed[$hwnd]) | Out-Null
            }
        }
        elseif ($identityMatches.Count -gt 1) {
            $record.Status = "ambiguous"
            $record.Message = "Managed-window identity matched $($identityMatches.Count) windows; no window was chosen."
            $ambiguousIds.Add($windowId) | Out-Null
        }
        elseif ($null -ne $rule) {
            $titleMatches = @($matching | Where-Object {
                $candidateIdentity = [string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey")

                (([string]::IsNullOrWhiteSpace($candidateIdentity) -or $candidateIdentity -ieq $identityKey)) -and
                (Test-DevWSManagedWindowTitleMatch -Title ([string]$_.title) -Rule $rule)
            })

            if ($titleMatches.Count -gt 1) {
                $record.Status = "ambiguous"
                $record.Message = "Title marker matched $($titleMatches.Count) windows ($(@($titleMatches | ForEach-Object { $_.hwnd }) -join ', ')); no window was chosen."
                $ambiguousIds.Add($windowId) | Out-Null
            }
            elseif ($titleMatches.Count -eq 1) {
                $hwnd = [long]$titleMatches[0].hwnd

                if ($claimed.ContainsKey($hwnd)) {
                    $record.Status = "ambiguous"
                    $record.Message = "Window $hwnd is already claimed by managed window '$($claimed[$hwnd])'."
                    $ambiguousIds.Add($windowId) | Out-Null
                    $ambiguousIds.Add([string]$claimed[$hwnd]) | Out-Null
                }
                else {
                    $record.Status = "resolved"
                    $record.Hwnd = $hwnd
                    $record.Title = [string]$titleMatches[0].title
                    $record.ManagedIdentityKey = [string](Get-DevWSProperty -Object $titleMatches[0] -Name "managedIdentityKey")
                    $claimed[$hwnd] = $windowId
                }
            }
            else {
                $missingIds.Add($windowId) | Out-Null
            }
        }

        $records.Add($record) | Out-Null
    }

    # Definitions without a durable marker can only be assigned when the live
    # and configured remainders are both exactly one. Two unlabelled windows
    # are inherently ambiguous and are never paired by enumeration order.
    $unmarked = @($definitions | Where-Object {
        $null -eq (Get-DevWSManagedWindowTitleMatch -Window $_)
    })

    if ($unmarked.Count -gt 0) {
        $unclaimed = @($matching | Where-Object {
            -not $claimed.ContainsKey([long]$_.hwnd) -and
            [string]::IsNullOrWhiteSpace([string](Get-DevWSProperty -Object $_ -Name "managedIdentityKey"))
        })

        if ($unmarked.Count -eq 1 -and $unclaimed.Count -eq 1) {
            $windowId = [string]$unmarked[0].id
            $record = @($records | Where-Object { [string]$_.WindowId -ieq $windowId }) | Select-Object -First 1

            if ($null -ne $record -and $record.Status -eq "missing") {
                $record.Status = "resolved"
                $record.Hwnd = [long]$unclaimed[0].hwnd
                $record.Title = [string]$unclaimed[0].title
                $claimed[[long]$unclaimed[0].hwnd] = $windowId
                $missingIds.Remove($windowId) | Out-Null
            }
        }
        else {
            foreach ($definition in $unmarked) {
                $windowId = [string]$definition.id
                $record = @($records | Where-Object { [string]$_.WindowId -ieq $windowId }) | Select-Object -First 1

                if ($null -eq $record -or $record.Status -ne "missing") {
                    continue
                }

                if ($unclaimed.Count -eq 0) {
                    $missingIds.Add($windowId) | Out-Null
                }
                else {
                    $record.Status = "ambiguous"
                    $record.Message = "$($unclaimed.Count) unclaimed matching windows exist and this definition has no persistent title marker; no window was chosen."
                    $ambiguousIds.Add($windowId) | Out-Null
                }
            }
        }
    }

    $result.Windows = @($records.ToArray())
    $result.PresentCount = @($records | Where-Object { $_.Status -eq "resolved" }).Count
    $result.MissingCount = @($records | Where-Object { $_.Status -eq "missing" }).Count
    $result.AmbiguousCount = @($records | Where-Object { $_.Status -eq "ambiguous" }).Count

    if ($result.AmbiguousCount -gt 0) {
        $details = @($records | Where-Object { $_.Status -eq "ambiguous" } | ForEach-Object { "'$($_.WindowId)': $($_.Message)" }) -join " "
        $result.Status = "ambiguous"
        $result.Message = "App '$targetKey' has ambiguous managed windows. $details"
    }
    elseif ($result.PresentCount -eq 0) {
        $result.Status = "missing"
    }
    elseif ($result.MissingCount -gt 0) {
        $result.Status = "partial"
    }
    else {
        $result.Status = "ok"
    }

    return [pscustomobject]$result
}

function Resolve-DevWSAppLaunchOutcome {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Probed,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [long[]]$PreLaunchHwnds,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [string]$ItemId,
        [Parameter(Mandatory)]
        $Match,
        [Parameter(Mandatory)]
        [ValidateSet("dedicated", "shared")]
        [string]$Mode
    )

    # Pure post-launch evaluation. For dedicated apps only windows that
    # appeared after the launch snapshot are eligible, so focusing an existing
    # window is never mistaken for creating a distinct one.
    $targetKey = "$SetId/$ItemId"

    if ($Mode -eq "dedicated") {
        $newMatching = @(
            $Probed |
                Where-Object { $PreLaunchHwnds -notcontains [long]$_.hwnd } |
                Where-Object { Test-DevWSAppWindowMatch -Candidate $_ -Match $Match }
        )

        $suitable = @($newMatching | Where-Object { -not (Test-DevWSProbedWindowOwned -Probed $_) -or ([string]$_.ownerKey) -ieq $targetKey })

        if ($suitable.Count -eq 1) {
            return [pscustomobject]@{
                Status       = "resolved"
                Hwnd         = [long]$suitable[0].hwnd
                NeedsTagging = (-not (Test-DevWSProbedWindowOwned -Probed $suitable[0]))
                Message      = $null
            }
        }

        if ($suitable.Count -gt 1) {
            $hwnds = @($suitable | ForEach-Object { $_.hwnd }) -join ", "
            return [pscustomobject]@{
                Status       = "ambiguous"
                Hwnd         = 0
                NeedsTagging = $false
                Message      = "Dedicated app '$targetKey' created multiple new matching windows ($hwnds); refusing to choose one. Close the extra windows and retry."
            }
        }

        return [pscustomobject]@{ Status = "missing"; Hwnd = 0; NeedsTagging = $false; Message = $null }
    }

    # shared: re-evaluate the eligible set (any dedicated-owned match excluded).
    $matching = @($Probed | Where-Object { Test-DevWSAppWindowMatch -Candidate $_ -Match $Match })
    $eligible = @($matching | Where-Object { -not (Test-DevWSProbedWindowOwned -Probed $_) })

    if ($eligible.Count -eq 1) {
        return [pscustomobject]@{ Status = "resolved"; Hwnd = [long]$eligible[0].hwnd; NeedsTagging = $false; Message = $null }
    }

    if ($eligible.Count -gt 1) {
        $hwnds = @($eligible | ForEach-Object { $_.hwnd }) -join ", "
        return [pscustomobject]@{
            Status       = "ambiguous"
            Hwnd         = 0
            NeedsTagging = $false
            Message      = "Shared app '$targetKey' has $($eligible.Count) eligible matching windows ($hwnds); refusing to choose one. Close the extra windows and retry."
        }
    }

    return [pscustomobject]@{ Status = "missing"; Hwnd = 0; NeedsTagging = $false; Message = $null }
}

function Assert-DevWSAppInstanceModeExplicit {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Apps,
        [Parameter(Mandatory)]
        [string]$SetId
    )

    # Pass 2 lifecycle never guesses a mode. Structural validation still allows
    # the transitional missing field; the live lifecycle does not.
    foreach ($app in @($Apps)) {
        if ($null -eq $app) {
            continue
        }

        if ((Get-DevWSAppInstanceMode -Item $app) -notin @("dedicated", "shared")) {
            throw "App '$SetId/$($app.id)' has no instanceMode. Phase 8 app lifecycle requires explicit 'dedicated' or 'shared' mode."
        }
    }
}

function Complete-DevWSAppLaunchAttempt {
    # One shared evaluation step for a launched app: pure post-launch outcome
    # resolution, ownership tagging/verification and the bounded timeout
    # errors. Used by the per-app resolver loop and by the batch launch
    # finalization loop so both share identical policy.
    param(
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        $App,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Probed,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [long[]]$PreLaunchHwnds,
        [Parameter(Mandatory)]
        [datetime]$Deadline,
        [Parameter(Mandatory)]
        [int]$LaunchTimeoutSeconds
    )

    $mode   = Get-DevWSAppInstanceMode -Item $App
    $itemId = [string]$App.id
    $appRef = "$SetId/$itemId"

    $outcome = Resolve-DevWSAppLaunchOutcome `
        -Probed $Probed `
        -PreLaunchHwnds $PreLaunchHwnds `
        -SetId $SetId `
        -ItemId $itemId `
        -Match $App.match `
        -Mode $mode

    if ($outcome.Status -eq "resolved") {
        $hwnd = [long]$outcome.Hwnd

        if ($outcome.NeedsTagging) {
            [void](Set-DevWSAppOwnership -Hwnd $hwnd -SetId $SetId -ItemId $itemId)

            if (-not (Test-DevWSAppOwnership -Hwnd $hwnd -SetId $SetId -ItemId $itemId)) {
                throw "Failed to verify DevWS ownership '$appRef' on newly created window $hwnd."
            }
        }

        return [pscustomobject]@{ Status = "resolved"; Hwnd = $hwnd }
    }

    if ($outcome.Status -eq "ambiguous") {
        throw $outcome.Message
    }

    if ((Get-Date) -ge $Deadline) {
        if ($mode -eq "dedicated") {
            throw "Dedicated app '$appRef' did not create a distinct window. The configured application may be single-instance; configure it shared instead if that is the intended behavior."
        }

        throw "Shared app '$appRef' did not produce exactly one matching window within $LaunchTimeoutSeconds seconds."
    }

    return [pscustomobject]@{ Status = "pending"; Hwnd = [long]0 }
}

function Resolve-DevWSAppLifecycleWindow {
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        $App,
        [Parameter(Mandatory)]
        [ValidateSet("launch", "focus", "capture", "classify")]
        [string]$Operation,
        [scriptblock]$ProbeProvider,
        [scriptblock]$Launcher,
        [AllowEmptyCollection()]
        [object[]]$InitialProbe,
        [int]$LaunchTimeoutSeconds = $script:DevWSAppLaunchTimeoutSecondsDefault,
        [int]$PollMilliseconds = $script:DevWSAppLaunchPollMillisecondsDefault
    )

    # Ownership-aware app lifecycle entry point. Returns the exact HWND to
    # operate on, or 0 when the app is missing for a non-launch operation.
    # Every failure throws an actionable error; there is no silent fallback.
    $mode = Get-DevWSAppInstanceMode -Item $App
    $itemId = [string]$App.id
    $appRef = "$SetId/$itemId"

    if ($mode -notin @("dedicated", "shared")) {
        throw "App '$appRef' has no instanceMode. Phase 8 app lifecycle requires explicit 'dedicated' or 'shared' mode."
    }

    if (-not $ProbeProvider) {
        $ProbeProvider = { Get-DevWSAppWindowProbe -Config $Config }
    }

    if (-not $Launcher) {
        $Launcher = { param($LaunchApp) Invoke-DevWSAppLaunchCommand -App $LaunchApp }
    }

    # Pass 3: a caller may supply one shared steady-state probe for several
    # apps. It is used only for this first selection; a launch that is still
    # missing always refreshes immediately before launching (below).
    $hasInitialProbe = ($PSBoundParameters.ContainsKey("InitialProbe") -and $null -ne $InitialProbe)

    if ($hasInitialProbe) {
        $probed = @($InitialProbe)
    }
    else {
        $probed = @(& $ProbeProvider)
    }

    $selection = Resolve-DevWSAppWindowSelection -Probed $probed -SetId $SetId -ItemId $itemId -Match $App.match -Mode $mode

    if ($selection.Status -eq "missing" -and $Operation -eq "launch" -and $hasInitialProbe) {
        # A shared snapshot is never trusted as the launch baseline: refresh
        # immediately before launching so an app that appeared after the shared
        # probe is never duplicated, and so dedicated pre-launch HWNDs describe
        # the real world immediately before this specific launch.
        $probed = @(& $ProbeProvider)
        $selection = Resolve-DevWSAppWindowSelection -Probed $probed -SetId $SetId -ItemId $itemId -Match $App.match -Mode $mode
    }

    switch ([string]$selection.Status) {
        "resolved" {
            return [long]$selection.Hwnd
        }

        "adopt" {
            $hwnd = [long]$selection.Hwnd
            [void](Set-DevWSAppOwnership -Hwnd $hwnd -SetId $SetId -ItemId $itemId)

            if (-not (Test-DevWSAppOwnership -Hwnd $hwnd -SetId $SetId -ItemId $itemId)) {
                throw "Failed to verify DevWS ownership '$appRef' on window $hwnd."
            }

            # Keep a supplied shared snapshot coherent for later apps: the
            # window is now owned and must be ineligible for them.
            Set-DevWSProbedWindowOwnership -Probed $probed -Hwnd $hwnd -SetId $SetId -ItemId $itemId

            return $hwnd
        }

        "ambiguous" {
            throw $selection.Message
        }

        "owned-mismatch" {
            throw $selection.Message
        }

        "missing" {
            if ($Operation -ne "launch") {
                return 0
            }
        }

        default {
            throw "Unexpected app window selection status '$($selection.Status)' for '$appRef'."
        }
    }

    # Dedicated/shared launch: snapshot, invoke the configured launch once,
    # then poll for a bounded time.
    $preLaunchHwnds = @($probed | ForEach-Object { [long]$_.hwnd })
    & $Launcher $App

    $deadline = (Get-Date).AddSeconds($LaunchTimeoutSeconds)

    while ($true) {
        $post    = @(& $ProbeProvider)
        $attempt = Complete-DevWSAppLaunchAttempt `
            -SetId $SetId `
            -App $App `
            -Probed $post `
            -PreLaunchHwnds $preLaunchHwnds `
            -Deadline $deadline `
            -LaunchTimeoutSeconds $LaunchTimeoutSeconds

        if ($attempt.Status -eq "resolved") {
            return [long]$attempt.Hwnd
        }

        Start-Sleep -Milliseconds $PollMilliseconds
    }
}
