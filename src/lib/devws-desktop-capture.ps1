# DevWS R3 current-desktop capture.
#
# Read-only discovery produces observation facts only. The user reviews and
# selects candidates in the editor; the save path re-enumerates the selected
# windows and writes one validated, atomic configuration revision.
#
# This library deliberately reuses the existing app-window, terminal, cwd,
# monitor, mutation and atomic-save primitives. It never moves, focuses,
# closes, tags or launches a window.

$script:DevWSDesktopCaptureShellProcesses = @(
    "explorer.exe",
    "shellexperiencehost.exe",
    "startmenuexperiencehost.exe",
    "searchhost.exe",
    "textinputhost.exe",
    "tabtip.exe",
    "tabtip32.exe",
    "inputhost.exe",
    "ctfmon.exe",
    "applicationframehost.exe",
    "lockapp.exe",
    "devws.editor.exe",
    "microsoft.cmdpal.ui.exe",
    "nvidia overlay.exe",
    "powertoys.quickaccess.exe",
    "widgets.exe",
    "widgetservice.exe",
    "widgetsplatformruntime.exe"
)

$script:DevWSDesktopCaptureShellClasses = @(
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "Progman",
    "WorkerW",
    "Windows.UI.Core.CoreWindow",
    "ApplicationFrameWindow",
    "ShellHandwritingCanvas"
)

function Get-DevWSDesktopCapturePropertyList {
    # Get-DevWSProperty deliberately returns arrays as a single object. List
    # consumers must unroll before indexing or foreach so a two-tab JSON array
    # never collapses into one opaque element.
    param(
        $Object,
        [string]$Name
    )

    $value = Get-DevWSProperty -Object $Object -Name $Name

    if ($null -eq $value) {
        return @()
    }

    return @($value | ForEach-Object { $_ })
}

function Test-DevWSDesktopCaptureShellWindow {
    param(
        [string]$ProcessName,
        [string]$ClassName
    )

    if (-not [string]::IsNullOrWhiteSpace($ProcessName) -and
        $script:DevWSDesktopCaptureShellProcesses -contains $ProcessName.ToLowerInvariant()) {
        return $true
    }

    if (-not [string]::IsNullOrWhiteSpace($ClassName)) {
        foreach ($shellClass in $script:DevWSDesktopCaptureShellClasses) {
            if ([string]::Equals($ClassName, $shellClass, [StringComparison]::Ordinal) -or
                $ClassName.StartsWith("$shellClass ", [StringComparison]::Ordinal)) {
                return $true
            }
        }
    }

    return $false
}

function Get-DevWSDesktopCaptureLightTopology {
    # Immediate display bounds for the preview. Identity/fingerprint work is
    # deliberately deferred; the async directory/topology pass supplies the
    # authoritative topology before save.
    Add-Type -AssemblyName System.Windows.Forms

    $monitors = [System.Collections.Generic.List[object]]::new()
    $left = [int]::MaxValue
    $top = [int]::MaxValue
    $right = [int]::MinValue
    $bottom = [int]::MinValue

    foreach ($screen in @([System.Windows.Forms.Screen]::AllScreens)) {
        $bounds = $screen.Bounds
        $work = $screen.WorkingArea
        $left = [Math]::Min($left, [int]$bounds.X)
        $top = [Math]::Min($top, [int]$bounds.Y)
        $right = [Math]::Max($right, [int]($bounds.X + $bounds.Width))
        $bottom = [Math]::Max($bottom, [int]($bounds.Y + $bounds.Height))

        $monitors.Add([pscustomobject][ordered]@{
            FriendlyName     = ""
            Primary          = [bool]$screen.Primary
            MonitorRect      = [pscustomobject][ordered]@{ x = [int]$bounds.X; y = [int]$bounds.Y; w = [int]$bounds.Width; h = [int]$bounds.Height }
            WorkRect         = [pscustomobject][ordered]@{ x = [int]$work.X; y = [int]$work.Y; w = [int]$work.Width; h = [int]$work.Height }
            ScalePercent     = 100
            OutputTechnology = ""
            IdentityToken    = ""
            DevicePath       = ""
        }) | Out-Null
    }

    if ($monitors.Count -eq 0) {
        $left = 0; $top = 0; $right = 1; $bottom = 1
    }

    return [pscustomobject][ordered]@{
        Available         = $true
        Fingerprint       = $null
        Monitors          = @($monitors.ToArray())
        VirtualScreenRect = [pscustomobject][ordered]@{ x = $left; y = $top; w = ($right - $left); h = ($bottom - $top) }
        Error             = $null
    }
}

function Get-DevWSDesktopCaptureMonitorPlacement {
    param(
        [Parameter(Mandatory)]$Rect,
        [Parameter(Mandatory)]$Topology
    )

    if ($null -eq $Topology -or -not [bool](Get-DevWSProperty -Object $Topology -Name "Available")) {
        return [pscustomobject][ordered]@{
            Available       = $false
            Index           = -1
            Label           = "monitor unavailable"
            Placement       = "unavailable"
            IntersectionArea = 0
            OverlapRatio    = 0.0
            MonitorRect     = $null
            Identity        = $null
        }
    }

    $rectWidth  = [int]$Rect.w
    $rectHeight = [int]$Rect.h
    $rectArea   = [long]$rectWidth * [long]$rectHeight
    $best       = $null
    $bestArea   = [long]0
    $hits       = [System.Collections.Generic.List[object]]::new()
    $monitors   = @($Topology.Monitors)
    $index      = 0

    foreach ($monitor in $monitors) {
        $monitorRect = Get-DevWSProperty -Object $monitor -Name "MonitorRect"
        if ($null -eq $monitorRect) { $index++; continue }

        $left   = [Math]::Max([int]$Rect.x, [int]$monitorRect.x)
        $top    = [Math]::Max([int]$Rect.y, [int]$monitorRect.y)
        $right  = [Math]::Min([int]$Rect.x + $rectWidth, [int]$monitorRect.x + [int]$monitorRect.w)
        $bottom = [Math]::Min([int]$Rect.y + $rectHeight, [int]$monitorRect.y + [int]$monitorRect.h)

        if ($right -gt $left -and $bottom -gt $top) {
            $area = [long]($right - $left) * [long]($bottom - $top)
            $hits.Add([pscustomobject]@{ Index = $index; Monitor = $monitor; Area = $area }) | Out-Null
            if ($area -gt $bestArea) {
                $bestArea = $area
                $best = $hits[$hits.Count - 1]
            }
        }

        $index++
    }

    if ($null -eq $best) {
        return [pscustomobject][ordered]@{
            Available        = $true
            Index            = -1
            Label            = "off-screen"
            Placement        = "offscreen"
            IntersectionArea = 0
            OverlapRatio     = 0.0
            MonitorRect      = $null
            Identity         = $null
        }
    }

    $monitor = $best.Monitor
    $label = [string](Get-DevWSProperty -Object $monitor -Name "FriendlyName")
    if ([string]::IsNullOrWhiteSpace($label)) {
        $label = "Display $($best.Index + 1)"
    }

    return [pscustomobject][ordered]@{
        Available        = $true
        Index            = [int]$best.Index
        Label            = $label
        Placement        = $(if ($hits.Count -gt 1) { "straddling" } else { "contained" })
        IntersectionArea = [long]$best.Area
        OverlapRatio     = $(if ($rectArea -gt 0) { [double]$best.Area / [double]$rectArea } else { 0.0 })
        MonitorRect      = Get-DevWSProperty -Object $monitor -Name "MonitorRect"
        Identity         = [string](Get-DevWSProperty -Object $monitor -Name "IdentityToken")
    }
}

function Get-DevWSTerminalIdentityRecords {
    # One identity implementation for preview and save. The High broker is
    # authoritative when available (the editor normally runs at Medium and
    # cannot read elevated Windows Terminal UI Automation); the local resolver
    # remains the repository/test and non-elevated fallback.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        [AllowNull()]$ExpectedByTerminalId = $null
    )

    $target = @(Get-DevWSSets -Config $Config | Where-Object { [string]$_.id -ieq $SetId }) | Select-Object -First 1

    if ($null -eq $target) {
        return @{}
    }

    $terminals = @($target.windows | Where-Object { $null -ne $_ -and [string]$_.type -eq "terminal" })
    $map = @{}

    if ($terminals.Count -eq 0) {
        return $map
    }

    $brokerOk = $false
    $brokerRecords = @{}

    if ($null -ne (Get-Command Invoke-DevWSElevatedBrokerTerminalIdentities -ErrorAction SilentlyContinue)) {
        $refs = [System.Collections.Generic.List[object]]::new()

        foreach ($terminal in $terminals) {
            $id = [string]$terminal.id
            $expected = $null

            if ([string]::IsNullOrWhiteSpace([string]$terminal.windowId)) {
                continue
            }

            if ($null -ne $ExpectedByTerminalId -and $ExpectedByTerminalId.ContainsKey($id)) {
                $expected = $ExpectedByTerminalId[$id]
            }

            $ref = [ordered]@{
                id       = $id
                windowId = [string]$terminal.windowId
            }

            if ($null -ne $expected) {
                $hwnd = [string](Get-DevWSProperty -Object $expected -Name "hwnd")

                if (-not [string]::IsNullOrWhiteSpace($hwnd)) { $ref.hwnd = $hwnd }

                $pidValue = 0

                if ([int]::TryParse([string](Get-DevWSProperty -Object $expected -Name "pid"), [ref]$pidValue) -and $pidValue -gt 0) {
                    $ref.pid = [int]$pidValue
                }
            }

            $refs.Add($ref) | Out-Null
        }

        try {
            $result = Invoke-DevWSElevatedBrokerTerminalIdentities -SetId $SetId -TerminalRefs @($refs.ToArray())

            if ([bool]$result.Ok) {
                $brokerOk = $true
                $brokerRecords = $result.Terminals
            }
        }
        catch {
            $brokerOk = $false
        }
    }

    $state = $null
    $stateLoaded = $false

    foreach ($terminal in $terminals) {
        $id = [string]$terminal.id
        $windowId = [string]$terminal.windowId

        if ($brokerOk -and $brokerRecords.ContainsKey($id)) {
            $record = $brokerRecords[$id]
            $map[$id] = [pscustomobject]@{
                Id              = $id
                WindowId        = $windowId
                Status          = [string]$record.status
                Source          = [string]$record.source
                Evidence        = [string]$record.evidence
                Hwnd            = [long]$record.hwnd
                WindowRuntimeId = [string]$record.windowRuntimeId
                TabRuntimeIds   = @($record.tabRuntimeIds)
                Error           = [string]$record.error
            }
            continue
        }

        if (-not $stateLoaded) {
            $state = Read-DevWSRuntimeState
            $stateLoaded = $true
        }

        try {
            $resolved = Resolve-DevWSTerminalHwnd `
                -WindowId $windowId `
                -SetId $SetId `
                -State $state `
                -TerminalId $id
        }
        catch {
            $resolved = $null
        }

        $status = if ($null -ne $resolved -and [string]$resolved.Status -eq "present") { "present" } elseif ($null -ne $resolved) { [string]$resolved.Status } else { "error" }
        $errorText = if ($null -ne $resolved) { "" } else { "terminal identity was unavailable" }
        $resolvedHwnd = if ($null -ne $resolved -and [long]$resolved.Hwnd -gt 0) { [long]$resolved.Hwnd } else { [long]0 }
        $expected = $null

        if ($null -ne $ExpectedByTerminalId -and $ExpectedByTerminalId.ContainsKey($id)) {
            $expected = $ExpectedByTerminalId[$id]
        }

        if ($status -eq "present" -and $null -ne $expected) {
            $expectedHwndText = [string](Get-DevWSProperty -Object $expected -Name "hwnd")
            $expectedHwnd = [long]0

            if ($expectedHwndText -match '^\s*hwnd:([0-9a-fA-F]+)\s*$') {
                $expectedHwnd = [long][Convert]::ToInt64([string]$matches[1], 16)
            }
            elseif (-not [long]::TryParse($expectedHwndText, [ref]$expectedHwnd)) {
                $expectedHwnd = [long]0
            }

            if ($expectedHwnd -gt 0 -and $resolvedHwnd -ne $expectedHwnd) {
                $status = "mismatch"
                $errorText = "resolved HWND $resolvedHwnd does not match reviewed HWND $expectedHwnd"
            }

            $expectedPid = [long](Get-DevWSProperty -Object $expected -Name "pid")

            if ($status -eq "present" -and $expectedPid -gt 0) {
                $actualPid = [int](Get-DevWSWindowProcessId -Hwnd $resolvedHwnd)

                if ($actualPid -ne [int]$expectedPid) {
                    $status = "mismatch"
                    $errorText = "resolved HWND $resolvedHwnd belongs to PID $actualPid, not reviewed PID $expectedPid"
                }
            }
        }

        $map[$id] = [pscustomobject]@{
            Id              = $id
            WindowId        = $windowId
            Status          = $status
            Source          = $(if ($null -ne $resolved) { [string]$resolved.Source } else { "" })
            Evidence        = $(if ($null -ne $resolved) { [string]$resolved.IdentityEvidence } else { "" })
            Hwnd            = $resolvedHwnd
            WindowRuntimeId = $(if ($null -ne $resolved) { [string]$resolved.WindowRuntimeId } else { "" })
            TabRuntimeIds   = $(if ($null -ne $resolved) { @($resolved.TabRuntimeIds) } else { @() })
            Error           = $errorText
        }
    }

    # One live HWND can never represent two terminal definitions. The High
    # broker marks duplicates itself; this is the equivalent local guard for
    # preview/save when the broker is unavailable.
    foreach ($group in @($map.Values | Where-Object { [string]$_.Status -eq "present" } | Group-Object { [long]$_.Hwnd } | Where-Object { $_.Count -gt 1 })) {
        foreach ($record in @($group.Group)) {
            $record.Status = "ambiguous"
            $record.Error = "multiple terminal definitions resolve to the same live HWND $($record.Hwnd)"
        }
    }

    return $map
}

function Get-DevWSDesktopCaptureManagedTerminals {
    param(
        [Parameter(Mandatory)]$Config,
        $State
    )

    $map = @{}
    $sets = @(Get-DevWSSets -Config $Config)

    foreach ($set in $sets) {
        if ($null -eq $set) { continue }

        $identityMap = Get-DevWSTerminalIdentityRecords -Config $Config -SetId ([string]$set.id)

        foreach ($terminal in @($set.windows)) {
            if ($null -eq $terminal -or [string]$terminal.type -ne "terminal") { continue }

            $windowId = [string](Get-DevWSProperty -Object $terminal -Name "windowId")
            if ([string]::IsNullOrWhiteSpace($windowId)) { continue }

            $resolved = $identityMap[[string]$terminal.id]

            if ($null -eq $resolved -or [string]$resolved.Status -ne "present" -or [long]$resolved.Hwnd -le 0) {
                continue
            }

            $tabs = @($terminal.tabs)
            $savedDefaultPath = [string](Get-DevWSProperty -Object $terminal -Name "path")
            $activeTab = [Math]::Min(
                [Math]::Max([int](Get-DevWSProperty -Object $terminal -Name "activeTab"), 0),
                [Math]::Max($tabs.Count - 1, 0)
            )
            $tabCwds = [System.Collections.Generic.List[object]]::new()
            $activeLivePath = $null
            $activeLiveSource = $null

            # Live discovery starts with the tracked per-tab publication. It
            # is authoritative for managed terminals even when the shell runs
            # elevated, and it is the only source that preserves the identity
            # of each configured tab.
            for ($tabIndex = 0; $tabIndex -lt $tabs.Count; $tabIndex++) {
                $tab = $tabs[$tabIndex]
                $savedTabPath = [string](Get-DevWSProperty -Object $tab -Name "path")

                if ([string]::IsNullOrWhiteSpace($savedTabPath)) {
                    $savedTabPath = $savedDefaultPath
                }

                $livePath = $null
                $liveReason = "live-unavailable"
                $liveSource = "Saved"
                $liveStatus = "saved-fallback"

                try {
                    $resolvedCwd = Resolve-DevWSTrackedCwd `
                        -SetId ([string]$set.id) `
                        -TerminalId ([string]$terminal.id) `
                        -TabIndex $tabIndex
                }
                catch {
                    $resolvedCwd = $null
                    $liveReason = "tracked-unavailable"
                }

                if ($null -ne $resolvedCwd -and
                    [string]$resolvedCwd.Status -eq "available" -and
                    -not [string]::IsNullOrWhiteSpace([string]$resolvedCwd.Cwd)) {
                    $livePath = [string]$resolvedCwd.Cwd
                    $liveReason = "tracked"
                    $liveSource = "Tracked"
                    $liveStatus = "verified-live"

                    if ($tabIndex -eq $activeTab) {
                        $activeLivePath = $livePath
                        $activeLiveSource = $liveSource
                    }
                }
                elseif ($null -ne $resolvedCwd -and -not [string]::IsNullOrWhiteSpace([string]$resolvedCwd.Reason)) {
                    $liveReason = [string]$resolvedCwd.Reason
                }

                $tabCwds.Add([pscustomobject][ordered]@{
                    index   = $tabIndex
                    path    = $(if ($null -ne $livePath) { $livePath } else { $savedTabPath })
                    savedPath = $savedTabPath
                    status  = $liveStatus
                    reason  = $liveReason
                    source  = $liveSource
                }) | Out-Null
            }

            $command = ""
            $arguments = @()
            if ($tabs.Count -gt 0 -and $null -ne $tabs[0]) {
                $command = [string](Get-DevWSProperty -Object $tabs[0] -Name "command")
                $arguments = @($tabs[0].args)
            }

            # The common path is the active tab's verified live directory when
            # available. Otherwise the configured path remains the explicit
            # saved fallback; an unverified tab never becomes the default.
            $path = if ($null -ne $activeLivePath) { $activeLivePath } else { $savedDefaultPath }
            $cwdStatus = if ($null -ne $activeLivePath) { "verified-live" } else { "saved-fallback" }
            $cwdReason = if ($null -ne $activeLivePath) { "tracked" } else { "live-unavailable" }

            $map[[long]$resolved.Hwnd] = [pscustomobject][ordered]@{
                Managed         = $true
                SetId           = [string]$set.id
                TerminalId      = [string]$terminal.id
                WindowId        = $windowId
                Path            = $path
                SavedPath       = $savedDefaultPath
                Cwd             = $activeLivePath
                CwdStatus       = $cwdStatus
                CwdReason       = $cwdReason
                DefaultPathStatus = $cwdStatus
                DefaultPathReason = $cwdReason
                TabCwds         = @($tabCwds.ToArray())
                Command         = $command
                Args            = @($arguments)
                Tabs            = @($tabs)
                ActiveTab       = $activeTab
                TabCount        = $tabs.Count
            }
        }
    }

    return $map
}

function ConvertFrom-DevWSDesktopCaptureHwndCandidate {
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

function Test-DevWSDesktopCaptureManagedTitle {
    param(
        [string]$Title,
        $Terminal
    )

    if ([string]::IsNullOrWhiteSpace($Title)) {
        return $false
    }

    $windowId = [string](Get-DevWSProperty -Object $Terminal -Name "windowId")

    if ([string]::IsNullOrWhiteSpace($windowId)) {
        return $false
    }

    $tabCount = if (Test-DevWSProperty -Object $Terminal -Name "tabs") { @($Terminal.tabs).Count } else { 1 }
    $tabCount = [Math]::Max(1, $tabCount)

    for ($tabIndex = 0; $tabIndex -lt $tabCount; $tabIndex++) {
        if ($Title -ieq (Get-DevWSTerminalTabTitle -WindowId $windowId -TabIndex $tabIndex)) {
            return $true
        }
    }

    return $false
}

function Get-DevWSDesktopCaptureManagedTerminalsFast {
    # Fast capture preview mapping: runtime state plus the active window title
    # only. It deliberately does not traverse UI Automation; an unmatched
    # managed definition stays a new terminal in the preview. Save-time
    # matching performs the same title check against the target set, so a
    # visible managed terminal keeps its identity even if this preview missed it.
    param(
        [Parameter(Mandatory)]$Config,
        $State,
        [AllowEmptyCollection()][object[]]$Windows = @()
    )

    $map = @{}
    $terminalWindows = @($Windows | Where-Object {
        $null -ne $_ -and
        ([string]$_.class -eq "CASCADIA_HOSTING_WINDOW_CLASS" -or
         [string]$_.processName -eq "WindowsTerminal.exe")
    })

    foreach ($set in @(Get-DevWSSets -Config $Config)) {
        if ($null -eq $set) { continue }

        foreach ($terminal in @($set.windows)) {
            if ($null -eq $terminal -or [string]$terminal.type -ne "terminal") { continue }

            $windowId = [string](Get-DevWSProperty -Object $terminal -Name "windowId")

            if ([string]::IsNullOrWhiteSpace($windowId)) { continue }

            $hwnd = 0

            if ($null -ne $State) {
                $entry = Get-DevWSRuntimeTerminal -State $State -SetId ([string]$set.id) -Id ([string]$terminal.id)

                if ($null -ne $entry -and [long]$entry.hwnd -gt 0) {
                    $entryHwnd = [long]$entry.hwnd

                    if (@($terminalWindows | Where-Object { [long]$_.hwnd -eq $entryHwnd }).Count -gt 0) {
                        $hwnd = $entryHwnd
                    }
                }
            }

            if ($hwnd -eq 0) {
                foreach ($window in $terminalWindows) {
                    if (Test-DevWSDesktopCaptureManagedTitle -Title ([string]$window.title) -Terminal $terminal) {
                        $hwnd = [long]$window.hwnd
                        break
                    }
                }
            }

            if ($hwnd -le 0) { continue }

            $tabs = @($terminal.tabs)
            $command = ""
            $arguments = @()

            if ($tabs.Count -gt 0 -and $null -ne $tabs[0]) {
                $command = [string](Get-DevWSProperty -Object $tabs[0] -Name "command")
                $arguments = @($tabs[0].args)
            }

            $map[$hwnd] = [pscustomobject][ordered]@{
                Managed     = $true
                SetId       = [string]$set.id
                TerminalId  = [string]$terminal.id
                WindowId    = $windowId
                Path        = [string](Get-DevWSProperty -Object $terminal -Name "path")
                SavedPath   = [string](Get-DevWSProperty -Object $terminal -Name "path")
                Cwd         = $null
                CwdStatus   = "pending"
                CwdReason   = "deferred"
                DefaultPathStatus = "pending"
                DefaultPathReason = "deferred"
                TabCwds     = @()
                Command     = $command
                Args        = @($arguments)
                Tabs        = @($tabs)
                ActiveTab   = [int](Get-DevWSProperty -Object $terminal -Name "activeTab")
                TabCount    = $tabs.Count
            }
        }
    }

    return $map
}

function Get-DevWSDesktopCaptureAppGroupKey {
    param($Window)

    $path = [string]$Window.processPath
    if (-not [string]::IsNullOrWhiteSpace($path)) {
        return $path.ToLowerInvariant()
    }

    return ([string]$Window.processName).ToLowerInvariant()
}

function Get-DevWSDesktopCaptureUnionRect {
    param([AllowEmptyCollection()][object[]]$Rects = @())

    $valid = @($Rects | Where-Object { $null -ne $_ -and [int]$_.w -gt 0 -and [int]$_.h -gt 0 })
    if ($valid.Count -eq 0) { return $null }

    $minX = [int](@($valid | ForEach-Object { [int]$_.x }) | Measure-Object -Minimum).Minimum
    $minY = [int](@($valid | ForEach-Object { [int]$_.y }) | Measure-Object -Minimum).Minimum
    $maxX = [int](@($valid | ForEach-Object { [int]$_.x + [int]$_.w }) | Measure-Object -Maximum).Maximum
    $maxY = [int](@($valid | ForEach-Object { [int]$_.y + [int]$_.h }) | Measure-Object -Maximum).Maximum

    return [pscustomobject][ordered]@{
        x = $minX
        y = $minY
        w = $maxX - $minX
        h = $maxY - $minY
    }
}

function Set-DevWSDesktopCaptureTerminalSuggestion {
    param(
        [Parameter(Mandatory)]$Terminal,
        $Suggestion
    )

    if ($null -eq $Suggestion) {
        return
    }

    $status = [string]$Suggestion.cwdStatus
    $suggestedPath = [string]$Suggestion.suggestedPath
    $savedDefaultPath = [string](Get-DevWSProperty -Object $Terminal -Name "savedDefaultPath")

    $Terminal | Add-Member -NotePropertyName "isOpenCode" -NotePropertyValue ([bool]$Suggestion.isOpenCode) -Force
    $Terminal | Add-Member -NotePropertyName "suggestedPath" -NotePropertyValue $suggestedPath -Force
    $Terminal | Add-Member -NotePropertyName "cwdStatus" -NotePropertyValue $status -Force
    if ($null -ne (Get-DevWSProperty -Object $Suggestion -Name "cwdReason")) {
        $Terminal | Add-Member -NotePropertyName "cwdReason" -NotePropertyValue ([string]$Suggestion.cwdReason) -Force
    }
    $Terminal | Add-Member -NotePropertyName "cwdCandidates" -NotePropertyValue @($Suggestion.cwdCandidates) -Force

    $tabSuggestionByIndex = @{}
    $tabSuggestionBySourceIndex = @{}
    foreach ($entry in @(Get-DevWSDesktopCapturePropertyList -Object $Suggestion -Name "tabCwd")) {
        if ($null -eq $entry) { continue }
        $tabSuggestionByIndex[[int]$entry.index] = $entry
        $entrySourceIndex = Get-DevWSProperty -Object $entry -Name "sourceIndex"
        if ($null -ne $entrySourceIndex) {
            $tabSuggestionBySourceIndex[[int]$entrySourceIndex] = $entry
        }
    }

    foreach ($tab in @(Get-DevWSDesktopCapturePropertyList -Object $Terminal -Name "tabs")) {
        if ($null -eq $tab) { continue }

        $tabSourceIndexValue = Get-DevWSProperty -Object $tab -Name "sourceIndex"
        $tabIndexValue = $tabSourceIndexValue
        if ($null -eq $tabIndexValue) {
            $tabIndexValue = Get-DevWSProperty -Object $tab -Name "index"
        }
        if ($null -eq $tabIndexValue) { continue }

        $entry = if ($null -ne $tabSourceIndexValue -and $tabSuggestionBySourceIndex.ContainsKey([int]$tabSourceIndexValue)) {
            $tabSuggestionBySourceIndex[[int]$tabSourceIndexValue]
        }
        else {
            $tabSuggestionByIndex[[int]$tabIndexValue]
        }
        if ($null -eq $entry) { continue }

        $entrySavedPath = [string](Get-DevWSProperty -Object $entry -Name "savedPath")
        if (-not [string]::IsNullOrWhiteSpace($entrySavedPath)) {
            $tab | Add-Member -NotePropertyName "savedPath" -NotePropertyValue $entrySavedPath -Force
        }

        $entryStatus = [string](Get-DevWSProperty -Object $entry -Name "status")
        $entryPath = [string](Get-DevWSProperty -Object $entry -Name "path")

        if ($entryStatus -eq "verified-live" -and -not [string]::IsNullOrWhiteSpace($entryPath)) {
            $tab | Add-Member -NotePropertyName "livePath" -NotePropertyValue $entryPath -Force
            $tab | Add-Member -NotePropertyName "liveStatus" -NotePropertyValue "verified-live" -Force
            $tab | Add-Member -NotePropertyName "liveSource" -NotePropertyValue ([string]$entry.source) -Force
        }
        elseif ([string](Get-DevWSProperty -Object $tab -Name "liveStatus") -ne "verified-live") {
            $fallbackStatus = if ($entryStatus -in @("multiple", "unavailable")) { $entryStatus } elseif ([bool]$Terminal.managed) { "saved-fallback" } else { "unavailable" }
            $tab | Add-Member -NotePropertyName "liveStatus" -NotePropertyValue $fallbackStatus -Force
        }
    }

    if ([bool]$Terminal.managed) {
        if ($status -eq "verified-live" -and -not [string]::IsNullOrWhiteSpace($suggestedPath)) {
            $Terminal | Add-Member -NotePropertyName "defaultPath" -NotePropertyValue $suggestedPath -Force
            $Terminal | Add-Member -NotePropertyName "defaultPathStatus" -NotePropertyValue "verified-live" -Force
            $Terminal | Add-Member -NotePropertyName "defaultPathReason" -NotePropertyValue ([string]$Suggestion.cwdReason) -Force
        }
        else {
            $Terminal | Add-Member -NotePropertyName "defaultPath" -NotePropertyValue $savedDefaultPath -Force
            $fallbackDefaultStatus = if ($status -eq "multiple") {
                "multiple"
            }
            elseif ([string]::IsNullOrWhiteSpace($savedDefaultPath)) {
                "unavailable"
            }
            else {
                "saved-fallback"
            }
            $Terminal | Add-Member -NotePropertyName "defaultPathStatus" -NotePropertyValue $fallbackDefaultStatus -Force
            $Terminal | Add-Member -NotePropertyName "defaultPathReason" -NotePropertyValue ([string]$Suggestion.cwdReason) -Force
        }
        return
    }

    $Terminal | Add-Member -NotePropertyName "defaultPath" -NotePropertyValue $(if ($status -in @("verified-live", "detected", "suggested") -and -not [string]::IsNullOrWhiteSpace($suggestedPath)) { $suggestedPath } else { "" }) -Force
    $Terminal | Add-Member -NotePropertyName "defaultPathStatus" -NotePropertyValue $status -Force
    $Terminal | Add-Member -NotePropertyName "defaultPathReason" -NotePropertyValue ([string]$Suggestion.cwdReason) -Force
}

function Get-DevWSDesktopCapturePreview {
    param(
        [Parameter(Mandatory)]$Context,
        [switch]$Basic
    )

    $config = $Context.Config
    $topology = if ($Basic) { Get-DevWSDesktopCaptureLightTopology } else { Get-DevWSMonitorTopology }
    $state = Read-DevWSRuntimeState
    $probed = @(Get-DevWSAppWindowProbe -Config $config -Candidates @(Get-DevWSAppWindowCandidates))
    $managedTerminals = if ($Basic) {
        Get-DevWSDesktopCaptureManagedTerminalsFast -Config $config -State $state -Windows $probed
    }
    else {
        Get-DevWSDesktopCaptureManagedTerminals -Config $config -State $state
    }
    $applications = [ordered]@{}
    $terminals = [System.Collections.Generic.List[object]]::new()

    foreach ($window in $probed) {
        if ($null -eq $window -or -not [bool]$window.visible) { continue }

        $rect = Get-DevWSWindowHwndRect -Hwnd ([long]$window.hwnd)
        if ($null -eq $rect -or -not [bool]$rect.Valid) { continue }
        if ([int]$rect.w -lt 80 -or [int]$rect.h -lt 40) { continue }

        $processName = [string]$window.processName
        $className = [string]$window.class
        if (Test-DevWSDesktopCaptureShellWindow -ProcessName $processName -ClassName $className) { continue }

        $hwnd = [long]$window.hwnd
        $placement = Get-DevWSDesktopCaptureMonitorPlacement -Rect $rect -Topology $topology
        $candidateId = ("hwnd:{0:x}" -f $hwnd)
        $ownerError = [string](Get-DevWSProperty -Object $window -Name "ownerError")
        $ownerKey = [string](Get-DevWSProperty -Object $window -Name "ownerKey")

        if ([string]::Equals($className, "CASCADIA_HOSTING_WINDOW_CLASS", [StringComparison]::Ordinal) -or
            [string]::Equals($processName, "WindowsTerminal.exe", [StringComparison]::OrdinalIgnoreCase)) {
            $managed = $managedTerminals[$hwnd]
            # Discovery is intentionally a window-level read. Live UI Automation
            # tab traversal is slow and is not needed to create a new managed
            # definition; managed definitions already carry their tab count in
            # the configuration.
            $tabNames = @()
            $tabCount = if ($null -ne $managed) { [int]$managed.TabCount } else { 0 }
            $title = [string]$window.title
            if ([string]::IsNullOrWhiteSpace($title)) {
                $title = "Windows Terminal window"
            }

            $tabModels = @()

            if ($null -ne $managed) {
                $tabIndex = 0

                foreach ($configuredTab in @($managed.Tabs)) {
                    $savedTabPath = [string](Get-DevWSProperty -Object $configuredTab -Name "path")

                    if ([string]::IsNullOrWhiteSpace($savedTabPath)) {
                        $savedTabPath = [string]$managed.SavedPath
                    }

                    $tabCwd = @($managed.TabCwds | Where-Object { [int]$_.index -eq $tabIndex }) | Select-Object -First 1
                    $livePath = if ($null -ne $tabCwd) { [string]$tabCwd.path } else { "" }
                    $liveStatus = if ($null -ne $tabCwd) { [string]$tabCwd.status } else { $(if ($Basic) { "pending" } else { "saved-fallback" }) }
                    $liveSource = if ($null -ne $tabCwd) { [string]$tabCwd.source } else { "Saved" }

                    $tabModels += [pscustomobject][ordered]@{
                        sourceIndex = $tabIndex
                        command     = [string](Get-DevWSProperty -Object $configuredTab -Name "command")
                        args        = $(if (Test-DevWSProperty -Object $configuredTab -Name "args") { @($configuredTab.args) } else { @() })
                        path        = [string](Get-DevWSProperty -Object $configuredTab -Name "path")
                        savedPath   = $savedTabPath
                        livePath    = $(if ($liveStatus -eq "verified-live") { $livePath } else { "" })
                        liveStatus  = $liveStatus
                        liveSource  = $liveSource
                        titleMode   = $(if (Test-DevWSProperty -Object $configuredTab -Name "titleMode") { [string]$configuredTab.titleMode } else { "auto" })
                        title       = [string](Get-DevWSProperty -Object $configuredTab -Name "title")
                    }
                    $tabIndex++
                }
            }

            $terminals.Add([pscustomobject][ordered]@{
                candidateId      = $candidateId
                hwnd             = $candidateId
                pid              = [uint32]$window.pid
                title            = $title
                processName      = $processName
                processPath      = [string]$window.processPath
                className        = $className
                rect             = $rect
                monitorIndex     = [int]$placement.Index
                monitorLabel     = [string]$placement.Label
                placement        = [string]$placement.Placement
                tabCount         = $tabCount
                tabNames         = @($tabNames)
                readOk           = ($null -ne $managed)
                managed          = ($null -ne $managed)
                managedSetId     = $(if ($null -ne $managed) { [string]$managed.SetId } else { $null })
                managedTerminalId = $(if ($null -ne $managed) { [string]$managed.TerminalId } else { $null })
                managedWindowId  = $(if ($null -ne $managed) { [string]$managed.WindowId } else { $null })
                cwdStatus        = $(if ($null -ne $managed) { [string]$managed.CwdStatus } elseif ($Basic) { "pending" } else { "unavailable" })
                cwdReason        = $(if ($null -ne $managed) { [string]$managed.CwdReason } elseif ($Basic) { "deferred" } else { "unmanaged" })
                defaultPath      = $(if ($null -ne $managed) { $(if ($Basic) { [string]$managed.SavedPath } else { [string]$managed.Path }) } else { "" })
                savedDefaultPath = $(if ($null -ne $managed) { [string]$managed.SavedPath } else { "" })
                defaultPathStatus = $(if ($null -ne $managed) { $(if ($Basic) { "pending" } else { [string]$managed.DefaultPathStatus }) } elseif ($Basic) { "pending" } else { "unavailable" })
                defaultPathReason = $(if ($null -ne $managed) { $(if ($Basic) { "deferred" } else { [string]$managed.DefaultPathReason }) } elseif ($Basic) { "deferred" } else { "unmanaged" })
                command          = $(if ($null -ne $managed) { [string]$managed.Command } else { "" })
                args             = $(if ($null -ne $managed) { @($managed.Args) } else { @() })
                tabs             = @($tabModels)
                activeTab        = $(if ($null -ne $managed) { [int]$managed.ActiveTab } else { 0 })
                isOpenCode       = ($title -match '^\s*OC\s*\|')
                suggestedPath    = ""
                cwdCandidates    = @()
                ownerKey         = $ownerKey
                ownerError       = $ownerError
            }) | Out-Null
            continue
        }

        $groupKey = Get-DevWSDesktopCaptureAppGroupKey -Window $window
        if ([string]::IsNullOrWhiteSpace($groupKey)) { continue }

        if (-not $applications.Contains($groupKey)) {
            $applications[$groupKey] = [pscustomobject][ordered]@{
                candidateId       = "app:" + $groupKey
                processName       = $processName
                processPath       = [string]$window.processPath
                displayName       = $(if ([string]::IsNullOrWhiteSpace($processName)) { "application" } else { [IO.Path]::GetFileNameWithoutExtension($processName) })
                windows           = [System.Collections.Generic.List[object]]::new()
                externalSessionSuggested = $false
                existing          = [System.Collections.Generic.List[object]]::new()
            }
        }

        $group = $applications[$groupKey]
        $group.windows.Add([pscustomobject][ordered]@{
            hwnd          = $candidateId
            pid           = [uint32]$window.pid
            title         = [string]$window.title
            className     = $className
            rect          = $rect
            monitorIndex  = [int]$placement.Index
            monitorLabel  = [string]$placement.Label
            placement     = [string]$placement.Placement
            ownerKey      = $ownerKey
            ownerError    = $ownerError
        }) | Out-Null
    }

    if (-not $Basic -and $terminals.Count -gt 0) {
        # The asynchronous/full pass enriches EVERY terminal, including
        # already-managed ones. Managed terminals first use their tracked
        # per-tab publications; the process tree remains an additional live
        # source for tabs without a publication.
        $directorySuggestions = Get-DevWSDesktopCaptureDirectorySuggestions -TerminalWindows @($terminals.ToArray())

        foreach ($terminal in $terminals) {
            $suggestion = $directorySuggestions[[string]$terminal.hwnd]

            if ($null -ne $suggestion) {
                Set-DevWSDesktopCaptureTerminalSuggestion -Terminal $terminal -Suggestion $suggestion
            }
        }
    }

    foreach ($group in @($applications.Values)) {
        $group.externalSessionSuggested = ($group.windows.Count -gt 1)

        foreach ($set in @(Get-DevWSSets -Config $config)) {
            foreach ($app in @($set.windows)) {
                if ($null -eq $app -or [string]$app.type -ne "app") { continue }
                $match = Get-DevWSProperty -Object $app -Name "match"
                if ($null -eq $match) { continue }
                $kind = [string](Get-DevWSProperty -Object $match -Name "kind")
                $value = [string](Get-DevWSProperty -Object $match -Name "value")
                $matches = $false
                if ($kind -eq "exe") {
                    $matches = ([string]$group.processName -ieq $value)
                }
                elseif ($kind -eq "processPathContains") {
                    $matches = (-not [string]::IsNullOrWhiteSpace([string]$group.processPath) -and
                        ([string]$group.processPath).IndexOf($value, [StringComparison]::OrdinalIgnoreCase) -ge 0)
                }
                if ($matches) {
                    $group.existing.Add([pscustomobject][ordered]@{
                        setId = [string]$set.id
                        itemId = [string]$app.id
                        windowHandling = (Get-DevWSAppWindowHandling -Item $app)
                        managedWindowAssignment = (Get-DevWSManagedWindowAssignment -Item $app)
                        instanceMode = (Get-DevWSAppInstanceMode -Item $app)
                        managedWindows = @(
                            foreach ($managedWindow in @(Get-DevWSManagedWindows -Item $app)) {
                                [pscustomobject][ordered]@{
                                    id      = [string](Get-DevWSProperty -Object $managedWindow -Name "id")
                                    name    = [string](Get-DevWSProperty -Object $managedWindow -Name "name")
                                    enabled = (Get-DevWSManagedWindowEnabled -Window $managedWindow)
                                    titleMatch = $(if (Test-DevWSProperty -Object $managedWindow -Name "titleMatch") {
                                        [pscustomobject][ordered]@{
                                            kind  = [string](Get-DevWSProperty -Object (Get-DevWSManagedWindowTitleMatch -Window $managedWindow) -Name "kind")
                                            value = [string](Get-DevWSProperty -Object (Get-DevWSManagedWindowTitleMatch -Window $managedWindow) -Name "value")
                                        }
                                    } else { $null })
                                }
                            }
                        )
                    }) | Out-Null
                }
            }
        }
    }

    $setModels = @(Get-DevWSSets -Config $config | ForEach-Object {
        [pscustomobject][ordered]@{
            id = [string]$_.id
            isDefault = ([string]$_.id -ieq [string]$config.defaultSet)
            itemCount = @($_.windows).Count
        }
    })

    $monitorModels = [System.Collections.Generic.List[object]]::new()
    $virtualScreenRect = $null

    if ($null -ne $topology -and [bool]$topology.Available) {
        $virtualScreenRect = Get-DevWSProperty -Object $topology -Name "VirtualScreenRect"

        foreach ($monitor in @($topology.Monitors)) {
            $monitorModels.Add([pscustomobject][ordered]@{
                identity         = [string](Get-DevWSProperty -Object $monitor -Name "IdentityToken")
                instance         = [string](Get-DevWSProperty -Object $monitor -Name "DevicePath")
                friendlyName     = [string](Get-DevWSProperty -Object $monitor -Name "FriendlyName")
                primary          = [bool](Get-DevWSProperty -Object $monitor -Name "Primary")
                monitorRect      = Get-DevWSProperty -Object $monitor -Name "MonitorRect"
                workRect         = Get-DevWSProperty -Object $monitor -Name "WorkRect"
                scalePercent     = [int](Get-DevWSProperty -Object $monitor -Name "ScalePercent")
                outputTechnology = [string](Get-DevWSProperty -Object $monitor -Name "OutputTechnology")
            }) | Out-Null
        }
    }

    $suggestedSetId = "captured-desktop"
    $suffix = 2
    while (@($setModels | Where-Object { $_.id -ieq $suggestedSetId }).Count -gt 0) {
        $suggestedSetId = "captured-desktop-$suffix"
        $suffix++
    }

    $topologyFingerprint = if ($null -ne $topology -and [bool]$topology.Available) {
        [string](Get-DevWSProperty -Object $topology -Name "Fingerprint")
    }
    else {
        ""
    }

    return [pscustomobject][ordered]@{
        baseSha256            = (Get-DevWSFileSha256 -Path $Context.Location.Path)
        topologyFingerprint   = $(if ([string]::IsNullOrWhiteSpace($topologyFingerprint)) { $null } else { $topologyFingerprint })
        topologyAvailable     = (-not [string]::IsNullOrWhiteSpace($topologyFingerprint))
        defaultSet            = [string]$config.defaultSet
        suggestedSetId        = $suggestedSetId
        sets                  = @($setModels)
        monitors              = @($monitorModels.ToArray())
        virtualScreenRect     = $virtualScreenRect
        applications          = @($applications.Values | Sort-Object displayName)
        terminals             = @($terminals.ToArray() | Sort-Object title)
        cwdPending            = [bool]$Basic
    }
}

function Get-DevWSDesktopCaptureAppId {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$TargetSet,
        [Parameter(Mandatory)][string]$DisplayName
    )

    $base = ($DisplayName.ToLowerInvariant() -replace '[^a-z0-9._-]', '-')
    if ([string]::IsNullOrWhiteSpace($base)) { $base = "app" }
    if ($base -match '^\d+$') { $base = "app-$base" }

    $allIds = @(Get-DevWSSets -Config $Config | ForEach-Object {
        @($_.windows) | ForEach-Object { [string]$_.id }
    })
    $candidate = $base
    $suffix = 2
    while (@($allIds | Where-Object { $_ -ieq $candidate }).Count -gt 0) {
        $candidate = "$base-$suffix"
        $suffix++
    }

    return $candidate
}

function Get-DevWSDesktopCaptureTerminalId {
    param(
        [Parameter(Mandatory)]$TargetSet,
        [Parameter(Mandatory)][string]$DisplayName
    )

    $base = ($DisplayName.ToLowerInvariant() -replace '[^a-z0-9._-]', '-')
    if ([string]::IsNullOrWhiteSpace($base)) { $base = "terminal" }
    if ($base -match '^\d+$') { $base = "terminal-$base" }

    $candidate = $base
    $suffix = 2
    while (@(@($TargetSet.windows) | Where-Object { [string]$_.id -ieq $candidate }).Count -gt 0) {
        $candidate = "$base-$suffix"
        $suffix++
    }

    return $candidate
}

function Test-DevWSDesktopCaptureAppMatch {
    param(
        $App,
        [string]$ProcessName,
        [string]$ProcessPath
    )

    $match = Get-DevWSProperty -Object $App -Name "match"
    if ($null -eq $match) { return $false }

    $kind = [string](Get-DevWSProperty -Object $match -Name "kind")
    $value = [string](Get-DevWSProperty -Object $match -Name "value")

    if ($kind -eq "exe") { return ($ProcessName -ieq $value) }
    if ($kind -eq "processPathContains") {
        return (-not [string]::IsNullOrWhiteSpace($ProcessPath) -and
            $ProcessPath.IndexOf($value, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    }

    return $false
}

function Get-DevWSDesktopCaptureExpectedWindows {
    # The reviewed preview supplies the HWND/PID identity of every selected
    # window. Saving compares those expectations with a fresh enumeration; a
    # missing or duplicated expectation is refused rather than guessed.
    param(
        [Parameter(Mandatory)]$Selection,
        [Parameter(Mandatory)][string]$Label
    )

    $windows = if (Test-DevWSProperty -Object $Selection -Name "windows") { @($Selection.windows) } else { @() }
    if ($windows.Count -eq 0) {
        throw "The selected $Label has no reviewed window identity. Capture again."
    }

    $expected = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($window in $windows) {
        if ($null -eq $window) { continue }

        $hwnd = [string](Get-DevWSProperty -Object $window -Name "hwnd")
        $processId = [long](Get-DevWSProperty -Object $window -Name "pid")

        if ([string]::IsNullOrWhiteSpace($hwnd) -or $processId -le 0) {
            throw "The selected $Label has incomplete window identity. Capture again."
        }

        if (-not $seen.Add($hwnd)) {
            throw "The selected $Label lists window '$hwnd' more than once. Capture again."
        }

        $expected.Add([pscustomobject][ordered]@{ Hwnd = $hwnd; Pid = $processId }) | Out-Null
    }

    if ($expected.Count -eq 0) {
        throw "The selected $Label has no reviewed window identity. Capture again."
    }

    return @($expected.ToArray())
}

function Set-DevWSDesktopCaptureExistingLayout {
    param(
        [Parameter(Mandatory)]$Item,
        [Parameter(Mandatory)]$Rect,
        [Parameter(Mandatory)]$Topology
    )

    if (Test-DevWSItemRelativeMode -Item $Item) {
        $relative = Get-DevWSRelativeLayoutFromCapture `
            -Rect $Rect `
            -Topology $Topology `
            -ExistingRelativeLayout (Get-DevWSProperty -Object $Item -Name "layoutRelative")

        if (-not [bool]$relative.Ok) {
            throw "Existing item '$([string]$Item.id)' uses relative placement and the captured rectangle cannot be re-anchored: $($relative.Message)"
        }

        $Item | Add-Member -NotePropertyName "layoutRelative" -NotePropertyValue $relative.RelativeLayout -Force
        $Item | Add-Member -NotePropertyName "layoutMode" -NotePropertyValue "relative" -Force
    }

    Set-DevWSLayout -Item $Item -Rect $Rect
}

function Set-DevWSDesktopCaptureTerminalTabs {
    param(
        [Parameter(Mandatory)]$Item,
        [AllowEmptyCollection()][object[]]$Tabs = @(),
        [int]$ActiveTab = 0
    )

    $existingTabs = @()

    if (Test-DevWSProperty -Object $Item -Name "tabs") {
        $existingTabs = @($Item.tabs)
    }

    $newTabs = [System.Collections.Generic.List[object]]::new()

    foreach ($tab in $Tabs) {
        if ($null -eq $tab) { continue }

        $target = $null
        $sourceIndexValue = if (Test-DevWSProperty -Object $tab -Name "sourceIndex") {
            Get-DevWSProperty -Object $tab -Name "sourceIndex"
        }
        else {
            $null
        }

        if ($null -ne $sourceIndexValue -and [string]::IsNullOrWhiteSpace([string]$sourceIndexValue) -eq $false) {
            $sourceIndex = [int]$sourceIndexValue

            if ($sourceIndex -ge 0 -and $sourceIndex -lt $existingTabs.Count) {
                $sourceTab = $existingTabs[$sourceIndex]

                if ($null -ne $sourceTab) {
                    # Clone the configured tab so unknown per-tab properties
                    # survive a capture save. Only the managed fields change.
                    $target = $sourceTab | Select-Object -Property *
                }
            }
        }

        if ($null -eq $target) {
            $target = [pscustomobject]@{}
        }

        $command = [string](Get-DevWSProperty -Object $tab -Name "command")
        $arguments = if (Test-DevWSProperty -Object $tab -Name "args") { @($tab.args) } else { @() }
        $target | Add-Member -NotePropertyName "command" -NotePropertyValue $(if ([string]::IsNullOrWhiteSpace($command)) { $null } else { $command }) -Force
        $target | Add-Member -NotePropertyName "args" -NotePropertyValue @($arguments) -Force

        $tabPath = [string](Get-DevWSProperty -Object $tab -Name "path")

        if ([string]::IsNullOrWhiteSpace($tabPath)) {
            if (Test-DevWSProperty -Object $target -Name "path") {
                $target.PSObject.Properties.Remove("path")
            }
        }
        else {
            $target | Add-Member -NotePropertyName "path" -NotePropertyValue $tabPath -Force
        }

        $titleMode = [string](Get-DevWSProperty -Object $tab -Name "titleMode")
        if ([string]::IsNullOrWhiteSpace($titleMode) -or $titleMode -ieq "auto") {
            if (Test-DevWSProperty -Object $target -Name "titleMode") {
                $target.PSObject.Properties.Remove("titleMode")
            }
        }
        else {
            $target | Add-Member -NotePropertyName "titleMode" -NotePropertyValue $titleMode.ToLowerInvariant() -Force
        }

        $tabTitle = [string](Get-DevWSProperty -Object $tab -Name "title")
        if ([string]::IsNullOrWhiteSpace($tabTitle)) {
            if (Test-DevWSProperty -Object $target -Name "title") {
                $target.PSObject.Properties.Remove("title")
            }
        }
        else {
            $target | Add-Member -NotePropertyName "title" -NotePropertyValue $tabTitle -Force
        }

        $newTabs.Add($target) | Out-Null
    }

    if ($newTabs.Count -eq 0) {
        throw "Terminal '$([string]$Item.id)' needs at least one tab."
    }

    $Item | Add-Member -NotePropertyName "tabs" -NotePropertyValue @($newTabs.ToArray()) -Force
    $Item | Add-Member -NotePropertyName "activeTab" -NotePropertyValue ([Math]::Min([Math]::Max($ActiveTab, 0), $newTabs.Count - 1)) -Force
}

function Set-DevWSDesktopCaptureManagedWindows {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)]$Config,
        [AllowEmptyCollection()][object[]]$Selections = @(),
        [Parameter(Mandatory)]$SelectedByHwnd,
        [Parameter(Mandatory)]$Topology,
        [Parameter(Mandatory)][string]$ProcessName,
        $Set = $null,
        [switch]$PreserveUnselected
    )

    if ($Selections.Count -eq 0) {
        throw "Managed-window capture requires at least one included window."
    }

    $existingChildren = @(Get-DevWSManagedWindows -Item $App)
    $usedChildIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $usedHwnds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $result = [System.Collections.Generic.List[object]]::new()
    $identityAssignments = @{}
    $matchedExistingCount = 0
    $suffix = 1

    foreach ($selection in $Selections) {
        if ($null -eq $selection) { continue }

        $hwnd = [string](Get-DevWSProperty -Object $selection -Name "hwnd")
        if ([string]::IsNullOrWhiteSpace($hwnd)) {
            throw "A managed-window capture entry has no reviewed window identity. Capture again."
        }

        if (-not $usedHwnds.Add($hwnd)) {
            throw "Managed-window capture lists window '$hwnd' more than once. Capture again."
        }

        if (-not $SelectedByHwnd.ContainsKey($hwnd)) {
            throw "Managed-window capture window '$hwnd' is no longer available. Capture again."
        }

        $window = $SelectedByHwnd[$hwnd]
        $name = [string](Get-DevWSProperty -Object $selection -Name "name")

        if ([string]::IsNullOrWhiteSpace($name)) {
            throw "Managed window '$hwnd' needs a non-empty name."
        }

        $windowId = [string](Get-DevWSProperty -Object $selection -Name "windowId")
        $child = $null

        if (-not [string]::IsNullOrWhiteSpace($windowId)) {
            $child = @($existingChildren | Where-Object { [string]$_.id -ieq $windowId }) | Select-Object -First 1
        }

        $titleKind = [string](Get-DevWSProperty -Object $selection -Name "titleMatchKind")
        $titleValue = [string](Get-DevWSProperty -Object $selection -Name "titleMatchValue")

        if ($null -eq $child -and -not [string]::IsNullOrWhiteSpace($titleValue)) {
            $rule = [pscustomobject]@{ kind = $(if ([string]::IsNullOrWhiteSpace($titleKind)) { "contains" } else { $titleKind }); value = $titleValue }
            $titleMatches = @($existingChildren | Where-Object {
                $existingRule = Get-DevWSManagedWindowTitleMatch -Window $_
                $null -ne $existingRule -and
                ([string]$existingRule.kind -ieq [string]$rule.kind) -and
                ([string]$existingRule.value -ceq [string]$rule.value)
            })

            if ($titleMatches.Count -eq 1) {
                $child = $titleMatches[0]
            }
        }

        if ($null -eq $child -or $usedChildIds.Contains([string]$child.id)) {
            $child = $null

            while ($true) {
                $candidateId = if (-not [string]::IsNullOrWhiteSpace($windowId) -and $suffix -eq 1) { $windowId } else { "window-$suffix" }
                $candidateId = ($candidateId.ToLowerInvariant() -replace '[^a-z0-9._-]', '-').Trim('-')

                if ([string]::IsNullOrWhiteSpace($candidateId)) {
                    $candidateId = "window-$suffix"
                }

                if (-not $usedChildIds.Contains($candidateId) -and
                    @($existingChildren | Where-Object { [string]$_.id -ieq $candidateId }).Count -eq 0) {
                    $windowId = $candidateId
                    break
                }

                $suffix++
            }
        }
        else {
            $windowId = [string]$child.id
        }

        if ($null -ne $child -and $usedChildIds.Contains([string]$child.id)) {
            $child = $null
        }

        if ($null -ne $child) {
            $matchedExistingCount++
        }

        $target = if ($null -ne $child) {
            $child | Select-Object -Property *
        }
        else {
            [pscustomobject][ordered]@{
                layout = [pscustomobject][ordered]@{
                    x = [int]$window.rect.x
                    y = [int]$window.rect.y
                    w = [int]$window.rect.w
                    h = [int]$window.rect.h
                }
            }
        }

        $target | Add-Member -NotePropertyName "id" -NotePropertyValue $windowId -Force
        $target | Add-Member -NotePropertyName "name" -NotePropertyValue $name.Trim() -Force
        $target | Add-Member -NotePropertyName "enabled" -NotePropertyValue $true -Force

        if ([string]::IsNullOrWhiteSpace($titleValue)) {
            if ($null -ne $target.PSObject.Properties['titleMatch']) {
                $target.PSObject.Properties.Remove('titleMatch')
            }
        }
        else {
            $target | Add-Member -NotePropertyName "titleMatch" -NotePropertyValue ([pscustomobject][ordered]@{
                kind  = $(if ([string]::IsNullOrWhiteSpace($titleKind)) { "contains" } else { $titleKind.ToLowerInvariant() })
                value = $titleValue.Trim()
            }) -Force
        }

        if (Test-DevWSItemRelativeMode -Item $target) {
            Set-DevWSDesktopCaptureExistingLayout -Item $target -Rect $window.rect -Topology $Topology
        }
        else {
            Set-DevWSLayout -Item $target -Rect $window.rect
        }

        $usedChildIds.Add($windowId) | Out-Null
        $identityAssignments[[string]$window.hwnd] = [string]$windowId
        $result.Add($target) | Out-Null
    }

    if ($result.Count -eq 0) {
        throw "Managed-window capture requires at least one included window."
    }

    # A capture updates the windows the user reviewed. Existing definitions that
    # were not part of the reviewed selection are preserved rather than silently
    # deleted; explicit removal stays an editor/configuration action.
    $preserveRemainder = $PreserveUnselected -and $matchedExistingCount -gt 0

    if ($preserveRemainder) {
        foreach ($existingChild in $existingChildren) {
            if ($null -eq $existingChild) {
                continue
            }

            if (-not $usedChildIds.Contains([string]$existingChild.id)) {
                $result.Add($existingChild) | Out-Null
            }
        }
    }
    elseif ($null -ne $Set -and $existingChildren.Count -gt 0) {
        # No reviewed window could be tied back to an existing child (for
        # example all old children lacked markers). Replace the unidentifiable
        # definitions instead of accumulating duplicates, and remove their
        # sparse profile keys.
        Remove-DevWSDesktopCaptureManagedWindowProfiles -App $App -Set $Set
    }

    # Attach the exact live window to the reviewed managed definition. This is
    # the application-window equivalent of terminal runtime state: it survives
    # title changes and application-driven window reordering for as long as the
    # window exists, without relying on enumeration order.
    if ($null -ne $Set) {
        $configuredIdentities = @(Get-DevWSConfiguredManagedWindowIdentities -Config $Config)

        foreach ($entry in $identityAssignments.GetEnumerator()) {
            $identityWindow = $SelectedByHwnd[[string]$entry.Key]

            if ($null -eq $identityWindow) { continue }

            $identityHwnd = ConvertFrom-DevWSDesktopCaptureHwndCandidate -Value ([string]$identityWindow.hwnd)

            if ($identityHwnd -le 0) { continue }

            # A reviewed window must carry exactly one managed-window identity.
            # Clear every configured identity that could already attach it
            # (same set, another set, or an older app definition) before
            # assigning the reviewed child.
            foreach ($configuredIdentity in $configuredIdentities) {
                [void](Remove-DevWSManagedWindowIdentity `
                    -Hwnd $identityHwnd `
                    -SetId ([string]$configuredIdentity.SetId) `
                    -ItemId ([string]$configuredIdentity.ItemId) `
                    -WindowId ([string]$configuredIdentity.WindowId))
            }

            try {
                [void](Set-DevWSManagedWindowIdentity `
                    -Hwnd $identityHwnd `
                    -SetId ([string]$Set.id) `
                    -ItemId ([string]$App.id) `
                    -WindowId ([string]$entry.Value))
            }
            catch {
                # Identity is auxiliary evidence for later launches. A window
                # can disappear or reject a property during a capture save; the
                # reviewed configuration and geometry are still valid, and the
                # next launch falls back to its persistent marker or position.
                Write-DevWSLaunchTrace -Event "managed-window-identity-skip" -Data ([ordered]@{
                    hwnd   = [long]$identityHwnd
                    set    = [string]$Set.id
                    app    = [string]$App.id
                    window = [string]$entry.Value
                    error  = $_.Exception.Message
                })
            }
        }
    }

    $App | Add-Member -NotePropertyName "managedWindows" -NotePropertyValue @($result.ToArray()) -Force
}

function Remove-DevWSDesktopCaptureManagedWindowProfiles {
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)]$Set
    )

    $profiles = Get-DevWSProperty -Object $Set -Name "layoutProfiles"

    if ($null -eq $profiles -or $profiles -isnot [array]) {
        return
    }

    foreach ($profile in @($profiles)) {
        if ($null -eq $profile) { continue }

        $layouts = Get-DevWSProperty -Object $profile -Name "layouts"

        if ($null -eq $layouts -or $layouts -isnot [System.Management.Automation.PSCustomObject]) {
            continue
        }

        foreach ($managedWindow in @(Get-DevWSManagedWindows -Item $App)) {
            $childId = [string](Get-DevWSProperty -Object $managedWindow -Name "id")

            if ([string]::IsNullOrWhiteSpace($childId)) { continue }

            $key = "$([string]$app.id)/$childId"
            $property = @($layouts.PSObject.Properties | Where-Object { $_.Name -ieq $key }) | Select-Object -First 1

            if ($null -ne $property) {
                $layouts.PSObject.Properties.Remove($property.Name)
            }
        }
    }
}

function Invoke-DevWSDesktopCaptureSave {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)]$Payload,
        $PreviewOverride = $null,
        $TopologyOverride = $null
    )

    $baseSha = [string](Get-DevWSProperty -Object $Payload -Name "baseSha256")
    if ([string]::IsNullOrWhiteSpace($baseSha) -or
        $baseSha -cne (Get-DevWSFileSha256 -Path $Context.Location.Path)) {
        throw "The configuration changed since the desktop was captured. Refresh and capture again."
    }

    $topology = if ($null -ne $TopologyOverride) { $TopologyOverride } else { Get-DevWSMonitorTopology }
    if (-not [bool]$topology.Available) {
        throw "The monitor topology is unavailable; no workspace was saved."
    }

    $expectedTopology = [string](Get-DevWSProperty -Object $Payload -Name "topologyFingerprint")
    if ([string]::IsNullOrWhiteSpace($expectedTopology)) {
        throw "The capture payload has no monitor topology fingerprint. Refresh and capture again."
    }
    if (-not [string]::Equals($expectedTopology, [string]$topology.Fingerprint, [StringComparison]::Ordinal)) {
        throw "The monitor topology changed since the desktop was captured. Refresh and capture again."
    }

    $preview = if ($null -ne $PreviewOverride) {
        $PreviewOverride
    }
    else {
        Get-DevWSDesktopCapturePreview -Context $Context
    }
    $appByHwnd = @{}
    foreach ($app in @($preview.applications)) {
        foreach ($window in @($app.windows)) {
            $appByHwnd[[string]$window.hwnd] = [pscustomobject]@{ App = $app; Window = $window }
        }
    }
    $termByHwnd = @{}
    foreach ($terminal in @($preview.terminals)) {
        $termByHwnd[[string]$terminal.hwnd] = $terminal
    }

    $config = $Context.Config
    $targetSet = $null
    $newSetId = [string](Get-DevWSProperty -Object $Payload -Name "newSetId")
    $existingSetId = [string](Get-DevWSProperty -Object $Payload -Name "setId")

    if (-not [string]::IsNullOrWhiteSpace($newSetId)) {
        Assert-DevWSNewSetId -Config $config -Id $newSetId
        $targetSet = Add-DevWSSet -Config $config -Id $newSetId
    }
    elseif (-not [string]::IsNullOrWhiteSpace($existingSetId)) {
        $targetSet = Resolve-DevWSSet -Config $config -Reference $existingSetId
    }
    else {
        throw "Choose an existing workspace or enter a new workspace id."
    }

    $created = [System.Collections.Generic.List[object]]::new()
    $updated = [System.Collections.Generic.List[object]]::new()
    $ownershipRemovals = [System.Collections.Generic.List[object]]::new()
    $ownershipRemovalKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($selection in @($Payload.applications)) {
        if ($null -eq $selection) { continue }

        $expectedApplication = [string](Get-DevWSProperty -Object $selection -Name "candidateId")
        if ([string]::IsNullOrWhiteSpace($expectedApplication)) {
            throw "The selected application has no reviewed identity. Capture again."
        }

        $expectedWindows = @(Get-DevWSDesktopCaptureExpectedWindows -Selection $selection -Label "application")
        $selected = [System.Collections.Generic.List[object]]::new()
        $appGroup = $null

        foreach ($expectedWindow in $expectedWindows) {
            $hwnd = [string]$expectedWindow.Hwnd
            if (-not $appByHwnd.ContainsKey($hwnd)) {
                throw "The selected application window '$hwnd' is no longer available. Capture again."
            }

            $current = $appByHwnd[$hwnd]
            if (-not [string]::Equals([string]$current.App.candidateId, $expectedApplication, [StringComparison]::Ordinal)) {
                throw "The selected window '$hwnd' now belongs to a different application. Capture again."
            }
            if ([long]$current.Window.pid -ne [long]$expectedWindow.Pid) {
                throw "The selected application window '$hwnd' changed process since the desktop was captured. Capture again."
            }

            if ($null -eq $appGroup) { $appGroup = $current.App }
            if (-not [string]::IsNullOrWhiteSpace([string]$current.Window.ownerError)) {
                throw "The selected application window '$hwnd' has unreadable DevWS ownership: $($current.Window.ownerError)"
            }

            $selected.Add($current.Window) | Out-Null
        }

        $processName = [string]$appGroup.processName
        $processPath = [string]$appGroup.processPath

        $requestedHandling = [string](Get-DevWSProperty -Object $selection -Name "windowHandling")
        if (-not [string]::IsNullOrWhiteSpace($requestedHandling) -and
            $requestedHandling -cne "single" -and
            $requestedHandling -cne "externalSession" -and
            $requestedHandling -cne "managedWindows") {
            throw "The selected application has an unsupported window handling '$requestedHandling'."
        }

        $external = if ($requestedHandling -ceq "externalSession") {
            $true
        }
        elseif ($requestedHandling -ceq "single" -or $requestedHandling -ceq "managedWindows") {
            $false
        }
        else {
            [bool](Get-DevWSProperty -Object $selection -Name "externalSession")
        }

        $managed = ($requestedHandling -ceq "managedWindows")
        $handling = if ($managed) { "managedWindows" } elseif ($external) { "externalSession" } else { "single" }
        $requestedAssignment = [string](Get-DevWSProperty -Object $selection -Name "managedWindowAssignment")

        if (-not [string]::IsNullOrWhiteSpace($requestedAssignment)) {
            $requestedAssignment = Resolve-DevWSManagedWindowAssignmentValue -Value $requestedAssignment
        }

        if ($selected.Count -gt 1 -and -not $external -and -not $managed) {
            throw "Application '$processName' has $($selected.Count) selected windows. Choose managed windows or select one window."
        }

        $rects = @($selected | ForEach-Object { $_.rect })
        $layout = if ($external -or $managed) { Get-DevWSDesktopCaptureUnionRect -Rects $rects } else { $selected[0].rect }
        if ($null -eq $layout) { throw "The selected application has no valid geometry." }

        $selectedByHwnd = @{}
        foreach ($window in $selected) {
            $selectedByHwnd[[string]$window.hwnd] = $window
        }

        $managedSelections = if ($managed) {
            @(Get-DevWSDesktopCapturePropertyList -Object $selection -Name "managedWindows")
        }
        else {
            @()
        }
        $existingItems = @(@($targetSet.windows) | Where-Object {
            [string]$_.type -eq "app" -and
            (Test-DevWSDesktopCaptureAppMatch -App $_ -ProcessName $processName -ProcessPath $processPath)
        })

        if ($existingItems.Count -gt 1) {
            throw "Workspace '$([string]$targetSet.id)' has multiple app definitions matching '$processName'; resolve the duplicate before capturing."
        }

        $existing = if ($existingItems.Count -eq 1) { $existingItems[0] } else { $null }
        $convertingDedicated = $null -ne $existing -and (Get-DevWSAppInstanceMode -Item $existing) -cne "shared"
        $targetOwnerKey = if ($null -ne $existing) { "$([string]$targetSet.id)/$([string]$existing.id)" } else { "" }

        if ($convertingDedicated -and -not $managed) {
            throw "Workspace '$([string]$targetSet.id)' has '$($existing.id)' as a dedicated app. Capture can only convert it to shared managed windows."
        }

        foreach ($window in $selected) {
            $ownerKey = [string]$window.ownerKey
            if ([string]::IsNullOrWhiteSpace($ownerKey)) { continue }
            if ($external -or $managed) {
                # A dedicated app's own ownership markers are exactly what the
                # explicit managed-window conversion removes. Ownership from any
                # other workspace is still refused.
                if ($convertingDedicated -and
                    [string]::Equals($ownerKey, $targetOwnerKey, [StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }

                throw "The selected application window '$($window.hwnd)' carries DevWS ownership '$ownerKey'; a shared managed-window application cannot own individual windows."
            }
            $allowedOwner = if ($existingItems.Count -eq 1) {
                "$([string]$targetSet.id)/$([string]$existingItems[0].id)"
            } else { "" }
            if (-not [string]::Equals($ownerKey, $allowedOwner, [StringComparison]::OrdinalIgnoreCase)) {
                throw "The selected application window '$($window.hwnd)' is owned by '$ownerKey', not by the target workspace item."
            }
        }

        if ($convertingDedicated) {
            # The item stops being dedicated, so remove its ownership marker
            # from every window in this app group, including windows the user
            # did not include in the managed-window selection. The removal is
            # performed after all validation and rolled back if the config save
            # fails.
            foreach ($candidate in @($appByHwnd.Values | Where-Object {
                [string]$_.App.candidateId -ceq $expectedApplication -and
                [string]$_.Window.ownerKey -ieq $targetOwnerKey
            })) {
                $candidateHwnd = ConvertFrom-DevWSDesktopCaptureHwndCandidate -Value ([string]$candidate.Window.hwnd)

                if ($candidateHwnd -le 0) { continue }

                $removalKey = "$targetOwnerKey|$candidateHwnd"

                if ($ownershipRemovalKeys.Add($removalKey)) {
                    $ownershipRemovals.Add([pscustomobject]@{
                        Hwnd     = [long]$candidateHwnd
                        SetId    = [string]$targetSet.id
                        ItemId   = [string]$existing.id
                    }) | Out-Null
                }
            }
        }

        if ($existingItems.Count -eq 1) {
            $existing = $existingItems[0]
            $existingHandling = Get-DevWSAppWindowHandling -Item $existing

            if ($convertingDedicated) {
                $existing | Add-Member -NotePropertyName "instanceMode" -NotePropertyValue "shared" -Force
            }

            if ($managed -and $processName -ieq "firefox.exe") {
                $existingArgs = @(Get-DevWSAppNewWindowArguments -Item $existing)

                if ($existingArgs.Count -eq 0) {
                    $existing | Add-Member -NotePropertyName "newWindowArgs" -NotePropertyValue @("-new-window", "about:blank") -Force
                }
            }

            if ($managed) {
                Set-DevWSDesktopCaptureManagedWindows `
                    -App $existing `
                    -Config $config `
                    -Selections $managedSelections `
                    -SelectedByHwnd $selectedByHwnd `
                    -Topology $topology `
                    -ProcessName $processName `
                    -Set $targetSet `
                    -PreserveUnselected

                $existing | Add-Member -NotePropertyName "windowHandling" -NotePropertyValue "managedWindows" -Force

                if ($existingHandling -cne "managedWindows") {
                    $assignmentToApply = if ([string]::IsNullOrWhiteSpace($requestedAssignment)) { "flexible" } else { $requestedAssignment }
                    $existing | Add-Member -NotePropertyName "managedWindowAssignment" -NotePropertyValue $assignmentToApply -Force
                }
                elseif (-not [string]::IsNullOrWhiteSpace($requestedAssignment)) {
                    $existingAssignment = Get-DevWSManagedWindowAssignment -Item $existing

                    if ($requestedAssignment -cne $existingAssignment) {
                        $existing | Add-Member -NotePropertyName "managedWindowAssignment" -NotePropertyValue $requestedAssignment -Force
                    }
                }

                Set-DevWSDesktopCaptureExistingLayout -Item $existing -Rect $layout -Topology $topology
            }
            else {
                if ($existingHandling -eq "managedWindows") {
                    Remove-DevWSDesktopCaptureManagedWindowProfiles -App $existing -Set $targetSet

                    if ($null -ne $existing.PSObject.Properties['managedWindows']) {
                        $existing.PSObject.Properties.Remove('managedWindows')
                    }
                }

                if ($null -ne $existing.PSObject.Properties['newWindowArgs']) {
                    $existing.PSObject.Properties.Remove('newWindowArgs')
                }

                if ($null -ne $existing.PSObject.Properties['managedWindowAssignment']) {
                    $existing.PSObject.Properties.Remove('managedWindowAssignment')
                }

                if ($external) {
                    $existing | Add-Member -NotePropertyName "windowHandling" -NotePropertyValue "externalSession" -Force
                    # External-session geometry is compatibility state only.
                }
                else {
                    if ($null -ne $existing.PSObject.Properties['windowHandling']) {
                        $existing.PSObject.Properties.Remove('windowHandling')
                    }

                    Set-DevWSDesktopCaptureExistingLayout -Item $existing -Rect $layout -Topology $topology
                }
            }

            $updated.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$existing.id; type = "app" }) | Out-Null
        }
        else {
            $appId = Get-DevWSDesktopCaptureAppId -Config $config -TargetSet $targetSet -DisplayName ([string]$appGroup.displayName)
            $processId = [uint32]0

            foreach ($window in @($selected)) {
                if ($null -ne $window -and [long]$window.pid -gt 0) {
                    $processId = [uint32]$window.pid
                    break
                }
            }

            $captureIdentity = Resolve-DevWSProcessPackageIdentity -ProcessPath $processPath -ProcessId $processId
            $launchKind = "exe"
            $launchValue = if (-not [string]::IsNullOrWhiteSpace($processPath)) { $processPath } else { $processName }

            if ([string]$captureIdentity.Status -eq "resolved") {
                $launchKind = "appId"
                $launchValue = [string]$captureIdentity.AppId
            }
            elseif ([string]$captureIdentity.Status -ne "not-packaged") {
                throw "Packaged application '$processName' cannot be captured with a stable launch identity ($($captureIdentity.Status)): $($captureIdentity.Reason)"
            }

            $newWindowArgs = if ($managed -and $processName -ieq "firefox.exe") {
                @("-new-window", "about:blank")
            }
            else {
                @()
            }
            $managedAssignment = if ($managed) {
                if ([string]::IsNullOrWhiteSpace($requestedAssignment)) { "flexible" } else { $requestedAssignment }
            }
            else {
                ""
            }

            $item = Add-DevWSApp `
                -Config $config `
                -Id $appId `
                -LaunchKind $launchKind `
                -LaunchValue $launchValue `
                -MatchKind "exe" `
                -MatchValue $processName `
                -InstanceMode "shared" `
                -WindowHandling $handling `
                -ManagedWindowAssignment $managedAssignment `
                -NewWindowArgs @($newWindowArgs) `
                -Set $targetSet
            Set-DevWSLayout -Item $item -Rect $layout

            if ($managed) {
                Set-DevWSDesktopCaptureManagedWindows `
                    -App $item `
                    -Config $config `
                    -Selections $managedSelections `
                    -SelectedByHwnd $selectedByHwnd `
                    -Topology $topology `
                    -ProcessName $processName `
                    -Set $targetSet
            }

            $created.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$item.id; type = "app" }) | Out-Null
        }
    }

    $state = Read-DevWSRuntimeState

    foreach ($selection in @($Payload.terminals)) {
        if ($null -eq $selection) { continue }

        $hwnd = [string]$selection.hwnd
        if ([string]::IsNullOrWhiteSpace($hwnd)) { continue }
        if (-not $termByHwnd.ContainsKey($hwnd)) {
            throw "The selected terminal window '$hwnd' is no longer available. Capture again."
        }

        $terminalCandidate = $termByHwnd[$hwnd]
        $expectedPid = [long](Get-DevWSProperty -Object $selection -Name "pid")
        if ($expectedPid -le 0) {
            throw "The selected terminal window '$hwnd' has no reviewed process identity. Capture again."
        }
        if ([long]$terminalCandidate.pid -ne $expectedPid) {
            throw "The selected terminal window '$hwnd' changed process since the desktop was captured. Capture again."
        }

        $selectedHwnd = ConvertFrom-DevWSDesktopCaptureHwndCandidate -Value ([string]$terminalCandidate.hwnd)

        if ($selectedHwnd -le 0) {
            throw "The selected terminal window '$hwnd' has an unreadable HWND. Capture again."
        }

        $path = [string]$selection.path
        if ([string]::IsNullOrWhiteSpace($path)) {
            throw "Terminal '$($terminalCandidate.title)' has no working directory. Enter a path before saving."
        }

        $requestedTabs = if (Test-DevWSProperty -Object $selection -Name "tabs") { @($selection.tabs) } else { @() }

        if ($requestedTabs.Count -eq 0) {
            $legacyCommand = [string](Get-DevWSProperty -Object $selection -Name "command")
            $legacyArgs = if (Test-DevWSProperty -Object $selection -Name "args") { @($selection.args) } else { @() }
            $requestedTabs = @([pscustomobject]@{
                command = $legacyCommand
                args    = @($legacyArgs)
                path    = ""
            })
        }

        $activeTab = [int](Get-DevWSProperty -Object $selection -Name "activeTab")
        $managedSetId = [string]$terminalCandidate.managedSetId
        $managedTerminalId = [string]$terminalCandidate.managedTerminalId
        $terminalExisting = $null
        $terminalCandidates = [System.Collections.Generic.List[object]]::new()
        $targetTerminals = @(@($targetSet.windows) | Where-Object { [string]$_.type -eq "terminal" })

        # Preview matches are tentative. Establish existing identity only
        # through the canonical resolver, never through the title alone.
        if ([bool]$terminalCandidate.managed -and
            [string]::Equals($managedSetId, [string]$targetSet.id, [StringComparison]::OrdinalIgnoreCase)) {
            $previewMatch = @($targetTerminals | Where-Object { [string]$_.id -ieq $managedTerminalId }) | Select-Object -First 1

            if ($null -ne $previewMatch) {
                $terminalCandidates.Add($previewMatch) | Out-Null
            }
        }

        foreach ($candidate in $targetTerminals) {
            if (@($terminalCandidates | Where-Object { [string]$_.id -ieq [string]$candidate.id }).Count -gt 0) {
                continue
            }

            $titleMatch = Test-DevWSDesktopCaptureManagedTitle -Title ([string]$terminalCandidate.title) -Terminal $candidate

            if (-not $titleMatch) {
                $entry = Get-DevWSRuntimeTerminal -State $state -SetId ([string]$targetSet.id) -Id ([string]$candidate.id)
                $titleMatch = ($null -ne $entry -and [long]$entry.hwnd -eq $selectedHwnd)
            }

            if ($titleMatch) {
                $terminalCandidates.Add($candidate) | Out-Null
            }
        }

        $verifiedCandidates = [System.Collections.Generic.List[object]]::new()
        $expectedById = @{}

        foreach ($candidate in $terminalCandidates) {
            $expectedById[[string]$candidate.id] = [pscustomobject]@{
                hwnd = [string]$selection.hwnd
                pid  = [long](Get-DevWSProperty -Object $selection -Name "pid")
            }
        }

        $identityMap = Get-DevWSTerminalIdentityRecords `
            -Config $config `
            -SetId ([string]$targetSet.id) `
            -ExpectedByTerminalId $expectedById

        foreach ($candidate in $terminalCandidates) {
            $resolved = $identityMap[[string]$candidate.id]

            if ($null -ne $resolved -and [string]$resolved.Status -eq "present" -and
                [long]$resolved.Hwnd -eq $selectedHwnd) {
                $verifiedCandidates.Add($candidate) | Out-Null
            }
        }

        if ($verifiedCandidates.Count -eq 1) {
            $terminalExisting = $verifiedCandidates[0]
        }
        elseif ($verifiedCandidates.Count -gt 1) {
            throw "The selected terminal window '$($terminalCandidate.title)' resolves to multiple managed definitions in workspace '$([string]$targetSet.id)'. Resolve the duplicate before capturing."
        }
        elseif ($terminalCandidates.Count -gt 0) {
            throw "The selected terminal window '$($terminalCandidate.title)' could not be confirmed as an existing managed terminal. Capture again, or create a new terminal by closing the managed terminal first."
        }

        if ($null -ne $terminalExisting) {
            Set-DevWSDesktopCaptureExistingLayout -Item $terminalExisting -Rect $terminalCandidate.rect -Topology $topology
            $terminalExisting.path = $path
            Set-DevWSDesktopCaptureTerminalTabs -Item $terminalExisting -Tabs $requestedTabs -ActiveTab $activeTab
            $updated.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$terminalExisting.id; type = "terminal" }) | Out-Null
        }
        else {
            $displayName = if (-not [string]::IsNullOrWhiteSpace([string]$terminalCandidate.title)) {
                [IO.Path]::GetFileNameWithoutExtension([string]$terminalCandidate.title)
            } else { "terminal" }
            $terminalId = Get-DevWSDesktopCaptureTerminalId -TargetSet $targetSet -DisplayName $displayName
            $item = Add-DevWSTerminal -Config $config -Id $terminalId -Path $path -Command "" -Set $targetSet
            Set-DevWSDesktopCaptureTerminalTabs -Item $item -Tabs $requestedTabs -ActiveTab $activeTab
            Set-DevWSLayout -Item $item -Rect $terminalCandidate.rect
            $created.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$item.id; type = "terminal" }) | Out-Null
        }
    }

    if ($created.Count -eq 0 -and $updated.Count -eq 0) {
        throw "No applications or terminals were selected."
    }

    if ([bool](Get-DevWSProperty -Object $Payload -Name "makeDefault")) {
        $null = Set-DevWSDefaultSet -Config $config -Reference ([string]$targetSet.id)
    }

    $removedOwnership = [System.Collections.Generic.List[object]]::new()

    try {
        foreach ($removal in $ownershipRemovals) {
            $removed = Remove-DevWSAppOwnership `
                -Hwnd $removal.Hwnd `
                -SetId $removal.SetId `
                -ItemId $removal.ItemId

            if ([bool]$removed.Removed) {
                $removedOwnership.Add($removal) | Out-Null
            }
        }

        $written = $null
        $writtenRef = [ref]$written
        Save-DevWSConfig `
            -Config $config `
            -Location $Context.Location `
            -ExpectedSha256 $baseSha `
            -WrittenSha256 $writtenRef
    }
    catch {
        # A failed conversion must not leave the old dedicated definition
        # unowned while its configuration was never written.
        foreach ($removed in $removedOwnership) {
            try {
                $null = Set-DevWSAppOwnership -Hwnd $removed.Hwnd -SetId $removed.SetId -ItemId $removed.ItemId
            }
            catch {
            }
        }

        throw
    }

    return [pscustomobject][ordered]@{
        setId     = [string]$targetSet.id
        newSha256 = [string]$writtenRef.Value
        created   = @($created.ToArray())
        updated   = @($updated.ToArray())
    }
}

function Get-DevWSDesktopCaptureTabKind {
    # Shell/OpenCode classification is derived from the configured startup
    # command, never from the window title. Unknown commands are deliberately
    # unmapped so a live process directory can never be attached to the wrong
    # tab by guesswork.
    param([AllowEmptyString()][string]$Command)

    if ([string]::IsNullOrWhiteSpace($Command)) {
        return "shell"
    }

    $name = [System.IO.Path]::GetFileNameWithoutExtension($Command.Trim())

    if ($name -ieq "opencode") {
        return "opencode"
    }

    if ($name -in @("pwsh", "powershell", "cmd", "bash", "wsl", "wslhost", "sh")) {
        return "shell"
    }

    return "other"
}

function Get-DevWSDesktopCaptureUniqueCandidates {
    param([AllowEmptyCollection()][object[]]$Candidates = @())

    $seen = @{}
    $unique = [System.Collections.Generic.List[object]]::new()

    foreach ($candidate in @($Candidates)) {
        if ($null -eq $candidate) { continue }

        $path = [string](Get-DevWSProperty -Object $candidate -Name "path")
        if ([string]::IsNullOrWhiteSpace($path)) { continue }

        $key = $path.TrimEnd('\').ToLowerInvariant()

        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $unique.Add($candidate) | Out-Null
        }
    }

    return @($unique.ToArray() | Sort-Object -Property @{ Expression = { [string](Get-DevWSProperty -Object $_ -Name "path") } })
}

function Get-DevWSDesktopCaptureTabDirectories {
    # Pure per-tab live-directory selection. Inputs are already-read facts:
    # tracked per-tab publications, live process candidates and the saved
    # per-tab fallbacks. No title text participates in path selection.
    param(
        [AllowEmptyCollection()][object[]]$Tabs = @(),
        [AllowEmptyCollection()][object[]]$TrackedCwds = @(),
        [AllowEmptyCollection()][object[]]$Candidates = @(),
        [int]$ActiveTab = 0,
        [switch]$Managed
    )

    $tabList = @($Tabs | Where-Object { $null -ne $_ })
    $openCodeCandidates = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates @($Candidates | Where-Object { [string]$_.source -eq "OpenCode" }))
    $shellCandidates = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates @($Candidates | Where-Object { [string]$_.source -eq "Shell" }))
    $allCandidates = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates $Candidates)

    $trackedByIndex = @{}
    foreach ($tracked in @($TrackedCwds)) {
        if ($null -eq $tracked) { continue }
        if ([string](Get-DevWSProperty -Object $tracked -Name "status") -eq "verified-live" -and
            -not [string]::IsNullOrWhiteSpace([string](Get-DevWSProperty -Object $tracked -Name "path"))) {
            $trackedByIndex[[int](Get-DevWSProperty -Object $tracked -Name "index")] = $tracked
        }
    }

    $kindCounts = @{}
    $tabKinds = @{}

    foreach ($tab in $tabList) {
        $index = [int](Get-DevWSProperty -Object $tab -Name "index")
        $kind = Get-DevWSDesktopCaptureTabKind -Command ([string](Get-DevWSProperty -Object $tab -Name "command"))
        $tabKinds[$index] = $kind

        if (-not $kindCounts.ContainsKey($kind)) {
            $kindCounts[$kind] = 0
        }
        $kindCounts[$kind] = [int]$kindCounts[$kind] + 1
    }

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($tab in $tabList) {
        $index = [int](Get-DevWSProperty -Object $tab -Name "index")
        $kind = [string]$tabKinds[$index]
        $savedPath = [string](Get-DevWSProperty -Object $tab -Name "savedPath")

        if ([string]::IsNullOrWhiteSpace($savedPath)) {
            $savedPath = [string](Get-DevWSProperty -Object $tab -Name "path")
        }

        $path = $savedPath
        $hasSavedPath = -not [string]::IsNullOrWhiteSpace($savedPath)
        $status = if ($Managed -and $hasSavedPath) { "saved-fallback" } else { "unavailable" }
        $reason = if ($Managed -and $hasSavedPath) { "live-unavailable" } else { "unavailable" }
        $source = if ($Managed -and $hasSavedPath) { "Saved" } else { "" }

        if ($trackedByIndex.ContainsKey($index)) {
            $tracked = $trackedByIndex[$index]
            $path = [string]$tracked.path
            $status = "verified-live"
            $reason = "tracked"
            $source = "Tracked"
        }
        else {
            $pool = switch ($kind) {
                "opencode" { @($openCodeCandidates) }
                "shell" { @($shellCandidates) }
                default { @() }
            }

            if ($pool.Count -eq 1) {
                # One live directory for this tab kind is safe to attach to
                # every tab of that kind; the directory is the same for each.
                $path = [string]$pool[0].path
                $status = "verified-live"
                $reason = "process"
                $source = [string]$pool[0].source
            }
            elseif ($pool.Count -gt 1) {
                $status = "multiple"
                $reason = "multiple-process-directories"
                $source = ""
            }
            elseif ($tabList.Count -eq 1 -and $allCandidates.Count -eq 1) {
                $path = [string]$allCandidates[0].path
                $status = "verified-live"
                $reason = "process"
                $source = [string]$allCandidates[0].source
            }
        }

        $results.Add([pscustomobject][ordered]@{
            index       = $index
            sourceIndex = $(if ($null -ne (Get-DevWSProperty -Object $tab -Name "sourceIndex")) {
                [int](Get-DevWSProperty -Object $tab -Name "sourceIndex")
            } else { $null })
            path      = $path
            savedPath = $savedPath
            status    = $status
            reason    = $reason
            source    = $source
        }) | Out-Null
    }

    $preferred = $null
    $activeResult = @($results | Where-Object { [int]$_.index -eq $ActiveTab }) | Select-Object -First 1

    if ($null -ne $activeResult -and [string]$activeResult.status -eq "verified-live") {
        $preferred = $activeResult
    }
    elseif (-not $Managed) {
        $preferred = @($results | Where-Object { [string]$_.status -eq "verified-live" }) | Select-Object -First 1
    }

    $suggestedPath = ""
    $status = "unavailable"
    $reason = if ($Managed) { "live-unavailable" } else { "unmanaged" }

    if ($null -ne $preferred) {
        $suggestedPath = [string]$preferred.path
        $status = "verified-live"
        $reason = [string]$preferred.reason
    }
    elseif (-not $Managed -and $allCandidates.Count -eq 1) {
        # No per-tab mapping was possible, but exactly one live directory is a
        # candidate. Keep it explicitly a suggestion; never present it as a
        # verified directory or derive it from the title.
        $suggestedPath = [string]$allCandidates[0].path
        $status = if ([string]$allCandidates[0].source -eq "OpenCode") { "detected" } else { "suggested" }
        $reason = "process"
    }
    elseif (@($results | Where-Object { [string]$_.status -eq "multiple" }).Count -gt 0 -or
        (@($results).Count -eq 0 -and $allCandidates.Count -gt 1)) {
        $status = "multiple"
        $reason = "multiple-process-directories"
    }
    elseif ($Managed -and (@($results | Where-Object {
        -not [string]::IsNullOrWhiteSpace([string]$_.savedPath)
    }).Count -gt 0)) {
        $status = "saved-fallback"
        $reason = "live-unavailable"
    }

    $suggestionCandidates = [System.Collections.Generic.List[object]]::new()
    $seenCandidates = @{}

    foreach ($candidate in @($results | Where-Object { [string]$_.status -eq "verified-live" } | ForEach-Object {
        [pscustomobject]@{ path = [string]$_.path; source = [string]$_.source; processId = 0 }
    }) + @($allCandidates)) {
        if ($null -eq $candidate -or [string]::IsNullOrWhiteSpace([string]$candidate.path)) { continue }

        $key = ([string]$candidate.path).TrimEnd('\').ToLowerInvariant()

        if (-not $seenCandidates.ContainsKey($key)) {
            $seenCandidates[$key] = $true
            $suggestionCandidates.Add([pscustomobject][ordered]@{
                path      = [string]$candidate.path
                source    = [string]$candidate.source
                processId = [int](Get-DevWSProperty -Object $candidate -Name "processId")
            }) | Out-Null
        }
    }

    return [pscustomobject][ordered]@{
        suggestedPath = $suggestedPath
        cwdStatus     = $status
        cwdReason     = $reason
        cwdCandidates = @($suggestionCandidates.ToArray())
        tabCwd        = @($results.ToArray())
    }
}

function Get-DevWSDesktopCaptureDirectorySuggestions {
    param([AllowEmptyCollection()][object[]]$TerminalWindows = @())

    $result = @{}

    if ($TerminalWindows.Count -eq 0) {
        return $result
    }

    Initialize-DevWSCwdProcessReader

    $processes = @()

    if ($null -ne ('DevWSCwdProcessReader' -as [type])) {
        try {
            $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop |
                Select-Object ProcessId, ParentProcessId, Name, CommandLine)
        }
        catch {
            $processes = @()
        }
    }

    $children = @{}

    foreach ($process in $processes) {
        $parentId = [int]$process.ParentProcessId

        if (-not $children.ContainsKey($parentId)) {
            $children[$parentId] = [System.Collections.Generic.List[object]]::new()
        }

        $children[$parentId].Add($process) | Out-Null
    }

    $candidateCache = @{}
    $trackedReaderAvailable = ($null -ne (Get-Command Resolve-DevWSTrackedCwd -ErrorAction SilentlyContinue))

    foreach ($terminal in $TerminalWindows) {
        $windowPid = [int]$terminal.pid
        $key = [string]$terminal.hwnd
        $isOpenCode = ([string]$terminal.title) -match '^\s*OC\s*\|'
        $managed = [bool](Get-DevWSProperty -Object $terminal -Name "managed")
        $tabs = @(Get-DevWSDesktopCapturePropertyList -Object $terminal -Name "tabs")
        $activeTab = [int](Get-DevWSProperty -Object $terminal -Name "activeTab")

        if (-not $candidateCache.ContainsKey($windowPid)) {
            $openCodeCandidates = [System.Collections.Generic.List[object]]::new()
            $shellCandidates = [System.Collections.Generic.List[object]]::new()
            $queue = [System.Collections.Generic.Queue[object]]::new()

            if ($children.ContainsKey($windowPid)) {
                foreach ($child in @($children[$windowPid])) {
                    $queue.Enqueue([pscustomobject]@{ Process = $child; Depth = 1 })
                }
            }

            while ($queue.Count -gt 0) {
                $entry = $queue.Dequeue()
                $process = $entry.Process
                $processName = [System.IO.Path]::GetFileNameWithoutExtension([string]$process.Name).ToLowerInvariant()
                $commandLine = [string]$process.CommandLine
                $processIsOpencode = $processName -eq 'opencode' -or $commandLine.IndexOf('opencode', [StringComparison]::OrdinalIgnoreCase) -ge 0

                if ($processIsOpencode) {
                    $cwd = Get-DevWSCwdProcessCwd -ProcessId ([int]$process.ProcessId)

                    if (-not [string]::IsNullOrWhiteSpace($cwd)) {
                        $openCodeCandidates.Add([pscustomobject][ordered]@{
                            path      = $cwd
                            source    = "OpenCode"
                            processId = [int]$process.ProcessId
                        }) | Out-Null
                    }
                }
                elseif ($processName -in @("pwsh", "powershell", "cmd", "bash", "wsl")) {
                    $cwd = Get-DevWSCwdProcessCwd -ProcessId ([int]$process.ProcessId)

                    if (-not [string]::IsNullOrWhiteSpace($cwd)) {
                        $shellCandidates.Add([pscustomobject][ordered]@{
                            path      = $cwd
                            source    = "Shell"
                            processId = [int]$process.ProcessId
                        }) | Out-Null
                    }
                }

                if ([int]$entry.Depth -lt 4 -and $children.ContainsKey([int]$process.ProcessId)) {
                    foreach ($child in @($children[[int]$process.ProcessId])) {
                        $queue.Enqueue([pscustomobject]@{ Process = $child; Depth = [int]$entry.Depth + 1 })
                    }
                }
            }

            $profileRoot = ([string]$env:USERPROFILE).TrimEnd('\')
            $openCodeCandidates = @($openCodeCandidates |
                Where-Object { ([string]$_.path).TrimEnd('\') -ine $profileRoot })

            $candidateCache[$windowPid] = [pscustomobject][ordered]@{
                OpenCode = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates $openCodeCandidates)
                Shell    = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates $shellCandidates)
                All      = @(Get-DevWSDesktopCaptureUniqueCandidates -Candidates (@($openCodeCandidates) + @($shellCandidates)))
            }
        }

        $cache = $candidateCache[$windowPid]
        $candidates = if ($isOpenCode -and @($cache.OpenCode).Count -gt 0) {
            @($cache.OpenCode)
        }
        elseif (-not $isOpenCode -and @($cache.Shell).Count -gt 0) {
            @($cache.Shell)
        }
        else {
            @($cache.All)
        }

        $trackedCwds = @()
        $tabModels = @()
        $tabIndex = 0

        foreach ($tab in $tabs) {
            $savedPath = [string](Get-DevWSProperty -Object $tab -Name "savedPath")

            if ([string]::IsNullOrWhiteSpace($savedPath)) {
                $savedPath = [string](Get-DevWSProperty -Object $tab -Name "path")
            }

            $tabModels += [pscustomobject][ordered]@{
                index       = $tabIndex
                sourceIndex = $(if ($null -ne (Get-DevWSProperty -Object $tab -Name "sourceIndex")) {
                    [int](Get-DevWSProperty -Object $tab -Name "sourceIndex")
                } else { $null })
                command   = [string](Get-DevWSProperty -Object $tab -Name "command")
                savedPath = $savedPath
            }

            if ($managed -and $trackedReaderAvailable) {
                $setId = [string](Get-DevWSProperty -Object $terminal -Name "managedSetId")
                $terminalId = [string](Get-DevWSProperty -Object $terminal -Name "managedTerminalId")

                if (-not [string]::IsNullOrWhiteSpace($setId) -and -not [string]::IsNullOrWhiteSpace($terminalId)) {
                    $resolvedCwd = $null

                    try {
                        $resolvedCwd = Resolve-DevWSTrackedCwd -SetId $setId -TerminalId $terminalId -TabIndex $tabIndex
                    }
                    catch {
                        $resolvedCwd = $null
                    }

                    if ($null -ne $resolvedCwd -and
                        [string]$resolvedCwd.Status -eq "available" -and
                        -not [string]::IsNullOrWhiteSpace([string]$resolvedCwd.Cwd)) {
                        $trackedCwds += [pscustomobject][ordered]@{
                            index  = $tabIndex
                            path   = [string]$resolvedCwd.Cwd
                            status = "verified-live"
                            reason = "tracked"
                            source = "Tracked"
                        }
                    }
                }
            }

            $tabIndex++
        }

        $tabSelection = Get-DevWSDesktopCaptureTabDirectories `
            -Tabs $tabModels `
            -TrackedCwds $trackedCwds `
            -Candidates $candidates `
            -ActiveTab $activeTab `
            -Managed:$managed

        $result[$key] = [pscustomobject][ordered]@{
            isOpenCode    = $isOpenCode
            suggestedPath = [string]$tabSelection.suggestedPath
            cwdStatus     = [string]$tabSelection.cwdStatus
            cwdReason     = [string]$tabSelection.cwdReason
            cwdCandidates = @($tabSelection.cwdCandidates)
            tabCwd        = @($tabSelection.tabCwd)
        }
    }

    return $result
}
