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
    "ApplicationFrameWindow"
)

function Test-DevWSDesktopCaptureShellWindow {
    param(
        [string]$ProcessName,
        [string]$ClassName
    )

    if (-not [string]::IsNullOrWhiteSpace($ProcessName) -and
        $script:DevWSDesktopCaptureShellProcesses -contains $ProcessName.ToLowerInvariant()) {
        return $true
    }

    if (-not [string]::IsNullOrWhiteSpace($ClassName) -and
        $script:DevWSDesktopCaptureShellClasses -contains $ClassName) {
        return $true
    }

    return $false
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

function Get-DevWSDesktopCaptureManagedTerminals {
    param(
        [Parameter(Mandatory)]$Config,
        $State
    )

    $map = @{}
    $sets = @(Get-DevWSSets -Config $Config)

    foreach ($set in $sets) {
        if ($null -eq $set) { continue }

        foreach ($terminal in @($set.windows)) {
            if ($null -eq $terminal -or [string]$terminal.type -ne "terminal") { continue }

            $windowId = [string](Get-DevWSProperty -Object $terminal -Name "windowId")
            if ([string]::IsNullOrWhiteSpace($windowId)) { continue }

            $resolved = Resolve-DevWSTerminalHwnd `
                -WindowId $windowId `
                -SetId ([string]$set.id) `
                -State $State `
                -TerminalId ([string]$terminal.id)

            if ($null -eq $resolved -or [string]$resolved.Status -ne "present" -or [long]$resolved.Hwnd -le 0) {
                continue
            }

            $cwdStatus = "unavailable"
            $cwdReason = "cwd-unavailable"
            $cwd = $null
            $tabs = @($terminal.tabs)

            for ($tabIndex = 0; $tabIndex -lt $tabs.Count; $tabIndex++) {
                $resolvedCwd = Resolve-DevWSTrackedCwd `
                    -SetId ([string]$set.id) `
                    -TerminalId ([string]$terminal.id) `
                    -TabIndex $tabIndex

                if ($null -ne $resolvedCwd -and [string]$resolvedCwd.Status -eq "available" -and
                    -not [string]::IsNullOrWhiteSpace([string]$resolvedCwd.Cwd)) {
                    $cwdStatus = "available"
                    $cwdReason = [string]$resolvedCwd.Reason
                    $cwd = [string]$resolvedCwd.Cwd
                    break
                }

                if ($null -ne $resolvedCwd) {
                    $cwdReason = [string]$resolvedCwd.Reason
                }
            }

            $command = ""
            $arguments = @()
            if ($tabs.Count -gt 0 -and $null -ne $tabs[0]) {
                $command = [string](Get-DevWSProperty -Object $tabs[0] -Name "command")
                $arguments = @($tabs[0].args)
            }

            $path = if (-not [string]::IsNullOrWhiteSpace($cwd)) {
                $cwd
            }
            else {
                [string](Get-DevWSProperty -Object $terminal -Name "path")
            }

            $map[[long]$resolved.Hwnd] = [pscustomobject][ordered]@{
                Managed     = $true
                SetId       = [string]$set.id
                TerminalId  = [string]$terminal.id
                WindowId    = $windowId
                Path        = $path
                Cwd         = $cwd
                CwdStatus   = $cwdStatus
                CwdReason   = $cwdReason
                Command     = $command
                Args        = @($arguments)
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

function Get-DevWSDesktopCapturePreview {
    param(
        [Parameter(Mandatory)]$Context
    )

    $config = $Context.Config
    $topology = Get-DevWSMonitorTopology
    $state = Read-DevWSRuntimeState
    $probed = @(Get-DevWSAppWindowProbe -Config $config -Candidates @(Get-DevWSAppWindowCandidates))
    $managedTerminals = Get-DevWSDesktopCaptureManagedTerminals -Config $config -State $state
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
                cwdStatus        = $(if ($null -ne $managed) { [string]$managed.CwdStatus } else { "unavailable" })
                cwdReason        = $(if ($null -ne $managed) { [string]$managed.CwdReason } else { "unmanaged" })
                defaultPath      = $(if ($null -ne $managed) { [string]$managed.Path } else { "" })
                command          = $(if ($null -ne $managed) { [string]$managed.Command } else { "" })
                args             = $(if ($null -ne $managed) { @($managed.Args) } else { @() })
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
                        instanceMode = (Get-DevWSAppInstanceMode -Item $app)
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

    return [pscustomobject][ordered]@{
        baseSha256            = (Get-DevWSFileSha256 -Path $Context.Location.Path)
        topologyFingerprint   = $(if ($null -ne $topology -and [bool]$topology.Available) { [string]$topology.Fingerprint } else { $null })
        topologyAvailable     = ($null -ne $topology -and [bool]$topology.Available)
        defaultSet            = [string]$config.defaultSet
        suggestedSetId        = $suggestedSetId
        sets                  = @($setModels)
        monitors              = @($monitorModels.ToArray())
        virtualScreenRect     = $virtualScreenRect
        applications          = @($applications.Values | Sort-Object displayName)
        terminals             = @($terminals.ToArray() | Sort-Object title)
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
            $requestedHandling -cne "single" -and $requestedHandling -cne "externalSession") {
            throw "The selected application has an unsupported window handling '$requestedHandling'."
        }

        $external = if ($requestedHandling -ceq "externalSession") {
            $true
        }
        elseif ($requestedHandling -ceq "single") {
            $false
        }
        else {
            [bool](Get-DevWSProperty -Object $selection -Name "externalSession")
        }

        if ($selected.Count -gt 1 -and -not $external) {
            throw "Application '$processName' has $($selected.Count) selected windows. Choose application-managed window handling or select one window."
        }

        $rects = @($selected | ForEach-Object { $_.rect })
        $layout = if ($external) { Get-DevWSDesktopCaptureUnionRect -Rects $rects } else { $selected[0].rect }
        if ($null -eq $layout) { throw "The selected application has no valid geometry." }

        $handling = if ($external) { "externalSession" } else { "single" }
        $existingItems = @(@($targetSet.windows) | Where-Object {
            [string]$_.type -eq "app" -and
            (Test-DevWSDesktopCaptureAppMatch -App $_ -ProcessName $processName -ProcessPath $processPath)
        })

        foreach ($window in $selected) {
            $ownerKey = [string]$window.ownerKey
            if ([string]::IsNullOrWhiteSpace($ownerKey)) { continue }
            if ($external) {
                throw "The selected external-session window '$($window.hwnd)' carries DevWS ownership '$ownerKey'; an external group cannot own windows."
            }
            $allowedOwner = if ($existingItems.Count -eq 1) {
                "$([string]$targetSet.id)/$([string]$existingItems[0].id)"
            } else { "" }
            if (-not [string]::Equals($ownerKey, $allowedOwner, [StringComparison]::OrdinalIgnoreCase)) {
                throw "The selected application window '$($window.hwnd)' is owned by '$ownerKey', not by the target workspace item."
            }
        }

        if ($existingItems.Count -gt 1) {
            throw "Workspace '$([string]$targetSet.id)' has multiple app definitions matching '$processName'; resolve the duplicate before capturing."
        }

        if ($existingItems.Count -eq 1) {
            $existing = $existingItems[0]
            $existingHandling = Get-DevWSAppWindowHandling -Item $existing
            if ($existingHandling -cne $handling) {
                throw "Workspace '$([string]$targetSet.id)' already has '$($existing.id)' with windowHandling '$existingHandling'; it cannot be reused for '$handling'."
            }
            if ((Get-DevWSAppInstanceMode -Item $existing) -cne "shared") {
                throw "Workspace '$([string]$targetSet.id)' already has '$($existing.id)' as a dedicated app; capture only reuses shared apps."
            }

            if ($existingHandling -cne "externalSession") {
                Set-DevWSDesktopCaptureExistingLayout -Item $existing -Rect $layout -Topology $topology
            }
            # An external-session group's layout, relative layout and any
            # profile rectangles are compatibility state only. DevWS never
            # places that group, so a capture must not replace them with the
            # union of the observed live windows.

            $updated.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$existing.id; type = "app" }) | Out-Null
        }
        else {
            $appId = Get-DevWSDesktopCaptureAppId -Config $config -TargetSet $targetSet -DisplayName ([string]$appGroup.displayName)
            $launchValue = if (-not [string]::IsNullOrWhiteSpace($processPath)) { $processPath } else { $processName }
            $item = Add-DevWSApp `
                -Config $config `
                -Id $appId `
                -LaunchKind "exe" `
                -LaunchValue $launchValue `
                -MatchKind "exe" `
                -MatchValue $processName `
                -InstanceMode "shared" `
                -WindowHandling $handling `
                -Set $targetSet
            Set-DevWSLayout -Item $item -Rect $layout
            $created.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$item.id; type = "app" }) | Out-Null
        }
    }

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

        $path = [string]$selection.path
        if ([string]::IsNullOrWhiteSpace($path)) {
            throw "Terminal '$($terminalCandidate.title)' has no working directory. Enter a path before saving."
        }

        $command = [string]$selection.command
        $arguments = @($selection.args)
        $managedSetId = [string]$terminalCandidate.managedSetId
        $managedTerminalId = [string]$terminalCandidate.managedTerminalId
        $terminalExisting = $null

        if ([bool]$terminalCandidate.managed -and
            [string]::Equals($managedSetId, [string]$targetSet.id, [StringComparison]::OrdinalIgnoreCase)) {
            $terminalExisting = @(@($targetSet.windows) | Where-Object {
                [string]$_.type -eq "terminal" -and [string]$_.id -ieq $managedTerminalId
            }) | Select-Object -First 1
        }

        if ($null -ne $terminalExisting) {
            Set-DevWSDesktopCaptureExistingLayout -Item $terminalExisting -Rect $terminalCandidate.rect -Topology $topology
            $terminalExisting.path = $path
            $tabs = @($terminalExisting.tabs)
            if ($tabs.Count -eq 0) {
                $terminalExisting.tabs = @([pscustomobject][ordered]@{ command = $null; args = @() })
                $tabs = @($terminalExisting.tabs)
            }
            $tabs[0].command = $(if ([string]::IsNullOrWhiteSpace($command)) { $null } else { $command })
            $tabs[0].args = @($arguments)
            $updated.Add([pscustomobject]@{ setId = [string]$targetSet.id; itemId = [string]$terminalExisting.id; type = "terminal" }) | Out-Null
        }
        else {
            $displayName = if (-not [string]::IsNullOrWhiteSpace([string]$terminalCandidate.title)) {
                [IO.Path]::GetFileNameWithoutExtension([string]$terminalCandidate.title)
            } else { "terminal" }
            $terminalId = Get-DevWSDesktopCaptureTerminalId -TargetSet $targetSet -DisplayName $displayName
            $item = Add-DevWSTerminal -Config $config -Id $terminalId -Path $path -Command "" -Set $targetSet
            $item.tabs[0].command = $(if ([string]::IsNullOrWhiteSpace($command)) { $null } else { $command })
            $item.tabs[0].args = @($arguments)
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

    $written = $null
    $writtenRef = [ref]$written
    Save-DevWSConfig `
        -Config $config `
        -Location $Context.Location `
        -ExpectedSha256 $baseSha `
        -WrittenSha256 $writtenRef

    return [pscustomobject][ordered]@{
        setId     = [string]$targetSet.id
        newSha256 = [string]$writtenRef.Value
        created   = @($created.ToArray())
        updated   = @($updated.ToArray())
    }
}
