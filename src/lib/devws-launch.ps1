# DevWS canonical launch transaction (Stage 2 two-warm-host architecture).
#
# One shared orchestration is used by the cold CLI path (`ws launch`) and by
# the warm normal coordinator:
#
#   PREPARE (concurrent, side-effect free)
#     app:      Phase A shared probe -> Phase B exactly one fresh refresh
#     broker:   side-effect-free terminal plan over the secure pipe
#   GO barrier
#     broker:   cheap WT-generation revalidation -> GO-ACK -> terminal kickoff
#     app:      back-to-back app kickoff immediately on GO-ACK
#   FINALIZE
#     app:      one shared polling loop
#     broker:   one shared terminal completion loop (its own process)
#
# Ownership, adoption, ambiguity and exact-HWND semantics are unchanged: they
# live in devws-app-window.ps1 and are reused here. Terminal launch policy
# lives in devws-terminal-launch.ps1 and is shared by the broker and the
# fallback worker.
#
# Failure boundary:
#   - before GO-ACK the Helper worker remains a permissible fallback (worker
#     first, then the app batch, preserving Stage-1 overlap);
#   - once GO-ACK is received terminal side effects may have started and the
#     Helper is NEVER used for that request; a lost FINAL is reported as an
#     uncertain broker completion and no terminal work is repeated.
#
# Lifecycle placement (Pass 5D): before the lock the transaction freezes ONE
# placement decision (New-DevWSLaunchLayoutPlan -> New-DevWSLifecycleLayoutPlan).
# A profile-free set never touches the monitor layer; a profile-aware set is
# sampled exactly once; an unsafe topology or an unreachable explicit profile
# rectangle refuses the launch before any side effect. The frozen plan feeds
# the app preparation and the broker/Helper terminal placement transport;
# nothing below re-samples topology or re-resolves profiles, so a launch keeps
# one coherent decision even if the display state changes mid-launch.

# Write-DevWSLaunchTrace lives in devws-paths.ps1 (shared by the CLI, the
# coordinator, every worker and the elevated broker).

function Get-DevWSAppLaunchClassification {
    # One app's launch-preflight classification. Single-window apps retain the
    # existing ownership/ambiguity/adoption path; external-session apps use the
    # pure group classifier and NEVER a single HWND.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        [Parameter(Mandatory)]$App,
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Probed = @(),
        [AllowNull()]$Placements = $null,
        [switch]$AllowGeometryBootstrap
    )

    $handling = Get-DevWSAppWindowHandling -Item $App

    if ($handling -eq "managedWindows") {
        $selection = Resolve-DevWSManagedWindowSelection `
            -Probed $Probed `
            -SetId $SetId `
            -ItemId ([string]$App.id) `
            -App $App `
            -Placements $Placements `
            -AllowGeometryBootstrap:$AllowGeometryBootstrap

        if ($selection.Status -in @("ok", "partial", "missing")) {
            return [pscustomobject]@{
                Status         = if ($selection.Status -eq "missing") { "missing" } else { "present" }
                Kind           = if ($selection.Status -eq "missing") { "missing" } else { "managed-windows" }
                Hwnd           = [long]0
                Hwnds          = @($selection.Windows | Where-Object { $_.Status -eq "resolved" } | ForEach-Object { [long]$_.Hwnd })
                WindowCount    = [int]$selection.PresentCount
                WindowHandling = "managedWindows"
                Windows        = @($selection.Windows)
                Message        = [string]$selection.Message
            }
        }

        return [pscustomobject]@{
            Status         = "error"
            Kind           = [string]$selection.Status
            Hwnd           = [long]0
            Hwnds          = @()
            WindowCount    = 0
            WindowHandling = "managedWindows"
            Windows        = @($selection.Windows)
            Message        = [string]$selection.Message
        }
    }

    if ($handling -eq "externalSession") {
        $group = Resolve-DevWSAppWindowGroup `
            -Probed $Probed `
            -SetId $SetId `
            -ItemId ([string]$App.id) `
            -Match $App.match `
            -WindowHandling "externalSession"

        switch ([string]$group.Status) {
            "present" {
                return [pscustomobject]@{
                    Status         = "present"
                    Kind           = "present"
                    Hwnd           = [long]0
                    Hwnds          = @($group.Hwnds)
                    WindowCount    = [int]$group.WindowCount
                    WindowHandling = "externalSession"
                    Windows        = @()
                    Message        = $null
                }
            }

            "missing" {
                return [pscustomobject]@{
                    Status         = "missing"
                    Kind           = "missing"
                    Hwnd           = [long]0
                    Hwnds          = @()
                    WindowCount    = 0
                    WindowHandling = "externalSession"
                    Windows        = @()
                    Message        = $null
                }
            }

            default {
                return [pscustomobject]@{
                    Status         = "error"
                    Kind           = [string]$group.Status
                    Hwnd           = [long]0
                    Hwnds          = @()
                    WindowCount    = 0
                    WindowHandling = "externalSession"
                    Windows        = @()
                    Message        = [string]$group.Message
                }
            }
        }
    }

    try {
        $hwnd = [long](Resolve-DevWSAppLifecycleWindow `
            -Config $Config `
            -SetId $SetId `
            -App $App `
            -Operation "classify" `
            -InitialProbe $Probed)
    }
    catch {
        return [pscustomobject]@{
            Status         = "error"
            Kind           = "single-window-error"
            Hwnd           = [long]0
            Hwnds          = @()
            WindowCount    = 0
            WindowHandling = "single"
            Windows        = @()
            Message        = [string]$_.Exception.Message
        }
    }

    if ($hwnd -gt 0) {
        return [pscustomobject]@{
            Status         = "present"
            Kind           = "present"
            Hwnd           = $hwnd
            Hwnds          = @()
            WindowCount    = 1
            WindowHandling = "single"
            Windows        = @()
            Message        = $null
        }
    }

    return [pscustomobject]@{
        Status         = "missing"
        Kind           = "missing"
        Hwnd           = [long]0
        Hwnds          = @()
        WindowCount    = 0
        WindowHandling = "single"
        Windows        = @()
        Message        = $null
    }
}

function New-DevWSAppLaunchPlan {
    # App PREPARE: exactly the historic Phase A (one shared probe, classify
    # every app) plus Phase B (exactly one fresh batch refresh when anything is
    # still missing). NO launch and NO window move happens here; present apps
    # are moved by Start-DevWSAppLaunchPlan after the GO barrier.
    #
    # -Placements carries the FROZEN lifecycle placement decisions (id ->
    # { ApplyGeometry; Layout }); direct callers without a map keep the
    # historical App.layout behavior.
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        [string]$SetId,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Apps,
        [AllowNull()]
        [System.Collections.IDictionary]$Placements = $null,
        [switch]$AllowGeometryBootstrap
    )

    $appList = @($Apps)
    $placementMap = $null

    if ($null -ne $Placements) {
        $placementMap = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($key in @($Placements.Keys)) {
            $placementMap[[string]$key] = $Placements[$key]
        }
    }

    $failures = [System.Collections.Generic.List[object]]::new()
    $present = [System.Collections.Generic.List[object]]::new()

    Write-DevWSLaunchTrace -Event "app-prepare-start" -Data ([ordered]@{
        set  = $SetId
        apps = @($appList | ForEach-Object { [string]$_.id })
    })

    # ---- Phase A: one shared snapshot classifies every app ----
    $sharedProbe = @(Get-DevWSAppWindowProbe -Config $Config)
    $pending = [System.Collections.Generic.List[object]]::new()

    foreach ($app in $appList) {
        $appRef = "$SetId/$([string]$app.id)"

        $classification = Get-DevWSAppLaunchClassification -Config $Config -SetId $SetId -App $app -Probed $sharedProbe -Placements $placementMap -AllowGeometryBootstrap:$AllowGeometryBootstrap

        switch ([string]$classification.Status) {
            "present" {
                $present.Add([pscustomobject]@{
                    Ref            = $appRef
                    App            = $app
                    Hwnd           = [long]$classification.Hwnd
                    Hwnds          = @($classification.Hwnds)
                    WindowCount    = [int]$classification.WindowCount
                    WindowHandling = [string]$classification.WindowHandling
                    Windows        = @($classification.Windows)
                }) | Out-Null
            }

            "missing" {
                $pending.Add($app) | Out-Null
            }

            default {
                $failures.Add([pscustomobject]@{
                    Ref     = $appRef
                    Kind    = [string]$classification.Kind
                    Message = [string]$classification.Message
                }) | Out-Null
            }
        }
    }

    # ---- Phase B: exactly one fresh batch refresh for apps still missing ----
    $missing = [System.Collections.Generic.List[object]]::new()
    $probeHwnds = @($sharedProbe | ForEach-Object { [long]$_.hwnd })
    $sharedProbes = 1

    if ($pending.Count -gt 0) {
        $freshProbe = @(Get-DevWSAppWindowProbe -Config $Config)
        $sharedProbes = 2
        $probeHwnds = @($freshProbe | ForEach-Object { [long]$_.hwnd })

        foreach ($app in $pending) {
            $appRef = "$SetId/$([string]$app.id)"

            $classification = Get-DevWSAppLaunchClassification -Config $Config -SetId $SetId -App $app -Probed $freshProbe -Placements $placementMap -AllowGeometryBootstrap:$AllowGeometryBootstrap

            switch ([string]$classification.Status) {
                "present" {
                    $present.Add([pscustomobject]@{
                        Ref            = $appRef
                        App            = $app
                        Hwnd           = [long]$classification.Hwnd
                        Hwnds          = @($classification.Hwnds)
                        WindowCount    = [int]$classification.WindowCount
                        WindowHandling = [string]$classification.WindowHandling
                        Windows        = @($classification.Windows)
                    }) | Out-Null
                }

                "missing" {
                    $missing.Add($app) | Out-Null
                }

                default {
                    $failures.Add([pscustomobject]@{
                        Ref     = $appRef
                        Kind    = [string]$classification.Kind
                        Message = [string]$classification.Message
                    }) | Out-Null
                }
            }
        }
    }

    $plan = [pscustomobject]@{
        SetId        = $SetId
        Apps         = $appList
        Present      = $present.ToArray()
        Missing      = $missing.ToArray()
        ProbeHwnds   = $probeHwnds
        Failures     = $failures.ToArray()
        SharedProbes = $sharedProbes
        Placements   = $placementMap
        ReadyAtUtc   = [DateTimeOffset]::UtcNow
    }

    Write-DevWSLaunchTrace -Event "app-prepare-ready" -Data ([ordered]@{
        set     = $SetId
        present = @($plan.Present | ForEach-Object { $_.Ref })
        missing = @($plan.Missing | ForEach-Object { "$SetId/$([string]$_.id)" })
        probes  = $sharedProbes
    })

    return $plan
}

function Update-DevWSAppLaunchPlan {
    # Part 27: the frozen app evidence may become stale while the broker plans.
    # Re-run Phase B exactly once; a missing app that became resolvable moves to
    # Present (never launched), ambiguity/owned-mismatch still refuses.
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$SetId,
        [switch]$AllowGeometryBootstrap
    )

    $failures = [System.Collections.Generic.List[object]]::new()
    foreach ($failure in @($Plan.Failures)) {
        $failures.Add($failure) | Out-Null
    }

    $present = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Plan.Present)) {
        $present.Add($entry) | Out-Null
    }

    $missing = [System.Collections.Generic.List[object]]::new()
    $probeHwnds = @($Plan.ProbeHwnds)
    $extraProbes = 0

    if (@($Plan.Missing).Count -gt 0) {
        $freshProbe = @(Get-DevWSAppWindowProbe -Config $Config)
        $extraProbes = 1
        $probeHwnds = @($freshProbe | ForEach-Object { [long]$_.hwnd })

        foreach ($app in @($Plan.Missing)) {
            $appRef = "$SetId/$([string]$app.id)"

            $classification = Get-DevWSAppLaunchClassification -Config $Config -SetId $SetId -App $app -Probed $freshProbe -Placements $Plan.Placements -AllowGeometryBootstrap:$AllowGeometryBootstrap

            switch ([string]$classification.Status) {
                "present" {
                    $present.Add([pscustomobject]@{
                        Ref            = $appRef
                        App            = $app
                        Hwnd           = [long]$classification.Hwnd
                        Hwnds          = @($classification.Hwnds)
                        WindowCount    = [int]$classification.WindowCount
                        WindowHandling = [string]$classification.WindowHandling
                        Windows        = @($classification.Windows)
                    }) | Out-Null
                }

                "missing" {
                    $missing.Add($app) | Out-Null
                }

                default {
                    $failures.Add([pscustomobject]@{
                        Ref     = $appRef
                        Kind    = [string]$classification.Kind
                        Message = [string]$classification.Message
                    }) | Out-Null
                }
            }
        }
    }

    Write-DevWSLaunchTrace -Event "app-plan-refreshed" -Data ([ordered]@{
        set     = $SetId
        missing = @($missing | ForEach-Object { "$SetId/$([string]$_.id)" })
    })

    return [pscustomobject]@{
        SetId        = $Plan.SetId
        Apps         = $Plan.Apps
        Present      = $present.ToArray()
        Missing      = $missing.ToArray()
        ProbeHwnds   = $probeHwnds
        Failures     = $failures.ToArray()
        SharedProbes = [int]$Plan.SharedProbes + $extraProbes
        Placements   = (Get-DevWSProperty -Object $Plan -Name "Placements")
        ReadyAtUtc   = [DateTimeOffset]::UtcNow
    }
}

function Get-DevWSAppLaunchPlacement {
    # Frozen placement lookup for one app from the launch plan. The lifecycle
    # layout plan is resolved once per launch; refresh/finalization must never
    # re-resolve it. Direct callers without a placement map keep the
    # historical behavior (move=true, App.layout).
    param(
        $Plan,
        $App
    )

    $placements = Get-DevWSProperty -Object $Plan -Name "Placements"

    if ($null -ne $placements -and $placements.Contains([string]$App.id)) {
        return $placements[[string]$App.id]
    }

    return [pscustomobject]@{
        ApplyGeometry = $true
        Layout        = $App.layout
    }
}

function Get-DevWSManagedWindowLaunchPlacement {
    # Frozen per-child placement lookup for a managed-windows application.
    param(
        $Plan,
        [Parameter(Mandatory)]
        $App,
        [Parameter(Mandatory)]
        [string]$WindowId
    )

    $placements = Get-DevWSProperty -Object $Plan -Name "Placements"
    $key = "$([string]$App.id)/$WindowId"

    if ($null -ne $placements -and $placements.Contains($key)) {
        return $placements[$key]
    }

    $window = @(Get-DevWSManagedWindows -Item $App | Where-Object { [string]$_.id -ieq $WindowId }) | Select-Object -First 1

    return [pscustomobject]@{
        ApplyGeometry = $true
        Layout        = if ($null -ne $window) { $window.layout } else { $App.layout }
    }
}

function Start-DevWSAppLaunchPlan {
    # App KICK: move every present single-window app, then invoke every
    # genuinely missing app's launch command back-to-back. One app's launch
    # failure never blocks later independent apps. Movement uses the FROZEN
    # plan placement; a skipped (unreachable fallback) placement never fails
    # the app.
    #
    # External-session groups are never moved and never receive a primary
    # HWND. When -Config is supplied, every present-or-missing group is
    # reclassified from ONE fresh probe immediately before the launch decision:
    # a group that appeared is not launched; a group that disappeared is
    # launched at most once; conflict/error refuses without launching.
    param(
        [Parameter(Mandatory)]$Plan,
        [AllowNull()]$Config = $null,
        [int]$LaunchTimeoutSeconds = $script:DevWSAppLaunchTimeoutSecondsDefault
    )

    $failures = [System.Collections.Generic.List[object]]::new()
    $moved = [System.Collections.Generic.List[string]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $external = [System.Collections.Generic.List[object]]::new()
    $kicks = [System.Collections.Generic.List[object]]::new()

    $presentSingles = [System.Collections.Generic.List[object]]::new()
    $presentGroups  = [System.Collections.Generic.List[object]]::new()
    $presentManaged = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in @($Plan.Present)) {
        $entryHandling = [string](Get-DevWSAppWindowHandling -Item $entry.App)

        if ($entryHandling -eq "externalSession") {
            $presentGroups.Add($entry) | Out-Null
        }
        elseif ($entryHandling -eq "managedWindows") {
            $presentManaged.Add($entry) | Out-Null
        }
        else {
            $presentSingles.Add($entry) | Out-Null
        }
    }

    foreach ($entry in $presentSingles) {
        $placement = Get-DevWSAppLaunchPlacement -Plan $Plan -App $entry.App

        try {
            if ([bool]$placement.ApplyGeometry) {
                Move-DevWSWindowHwnd -Hwnd ([long]$entry.Hwnd) -Layout $placement.Layout -Context "app '$($entry.Ref)'"
                $moved.Add([string]$entry.Ref) | Out-Null
            }
            else {
                $skipped.Add([string]$entry.Ref) | Out-Null

                Write-DevWSLaunchTrace -Event "layout-geometry-skipped" -Data ([ordered]@{
                    set = [string]$Plan.SetId
                    app = [string]$entry.App.id
                })
            }
        }
        catch {
            $failures.Add([pscustomobject]@{ Ref = [string]$entry.Ref; Kind = "move"; Message = $_.Exception.Message }) | Out-Null
        }
    }

    # Managed-window applications: move every already-resolved child now and
    # leave genuinely missing children to the bounded finalization loop, which
    # creates at most one new window per observation and never duplicates a
    # session-restored window.
    foreach ($entry in $presentManaged) {
        $movedChildren = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($child in @($entry.Windows)) {
            if ([string]$child.Status -eq "resolved") {
                $placement = Get-DevWSManagedWindowLaunchPlacement -Plan $Plan -App $entry.App -WindowId ([string]$child.WindowId)

                try {
                    if ([bool]$placement.ApplyGeometry) {
                        Move-DevWSWindowHwnd -Hwnd ([long]$child.Hwnd) -Layout $placement.Layout -Context "app '$($entry.Ref)' window '$($child.WindowId)'"
                        $moved.Add("$($entry.Ref)/$($child.WindowId)") | Out-Null
                        $movedChildren.Add("$([string]$child.WindowId)|$([long]$child.Hwnd)") | Out-Null
                    }
                    else {
                        $skipped.Add("$($entry.Ref)/$($child.WindowId)") | Out-Null
                    }

                    if ([string]::IsNullOrWhiteSpace([string]$child.ManagedIdentityKey) -and
                        $null -ne (Get-Command Set-DevWSManagedWindowIdentity -ErrorAction SilentlyContinue)) {
                        try {
                            $null = Set-DevWSManagedWindowIdentity `
                                -Hwnd ([long]$child.Hwnd) `
                                -SetId ([string]$Plan.SetId) `
                                -ItemId ([string]$entry.App.id) `
                                -WindowId ([string]$child.WindowId)
                        }
                        catch {
                            Write-DevWSLaunchTrace -Event "managed-window-identity-failed" -Data ([ordered]@{
                                set    = [string]$Plan.SetId
                                app    = [string]$entry.App.id
                                window = [string]$child.WindowId
                                error  = $_.Exception.Message
                            })
                        }
                    }
                }
                catch {
                    $failures.Add([pscustomobject]@{ Ref = "$($entry.Ref)/$($child.WindowId)"; Kind = "move"; Message = $_.Exception.Message }) | Out-Null
                }
            }
        }

        # Even a fully resolved managed app is rechecked in FINALIZE: a window
        # may disappear while the broker prepares, and the bounded creation path
        # must be able to restore it instead of only reporting a stale move.
        $kicks.Add([pscustomobject]@{
            Ref                  = [string]$entry.Ref
            App                  = $entry.App
            WindowHandling       = "managedWindows"
            PreLaunchHwnds       = @($Plan.ProbeHwnds)
            Deadline             = $null
            LaunchTimeoutSeconds = $LaunchTimeoutSeconds
            AppLaunched          = $false
            SettledUntil         = (Get-Date).AddMilliseconds(1500)
            Attempts             = @{}
            Moved                = $movedChildren
        }) | Out-Null
    }

    $missingApps = @($Plan.Missing)
    $missingGroups = [System.Collections.Generic.List[object]]::new()
    $missingManaged = [System.Collections.Generic.List[object]]::new()

    foreach ($app in $missingApps) {
        $handling = [string](Get-DevWSAppWindowHandling -Item $app)

        if ($handling -eq "externalSession") {
            $missingGroups.Add([pscustomobject]@{
                Ref = "$($Plan.SetId)/$([string]$app.id)"
                App = $app
            }) | Out-Null
        }
        elseif ($handling -eq "managedWindows") {
            $missingManaged.Add([pscustomobject]@{
                Ref = "$($Plan.SetId)/$([string]$app.id)"
                App = $app
            }) | Out-Null
        }
    }

    $managedProbe = $null

    if ($missingManaged.Count -gt 0 -and $null -ne $Config) {
        try {
            $managedProbe = @(Get-DevWSAppWindowProbe -Config $Config)
        }
        catch {
            foreach ($entry in $missingManaged) {
                $failures.Add([pscustomobject]@{
                    Ref     = [string]$entry.Ref
                    Kind    = "managed-window-observation-error"
                    Message = "Managed-window app '$($entry.Ref)' could not be rechecked immediately before launch ($($_.Exception.Message)). It was not launched."
                }) | Out-Null
            }
        }
    }

    foreach ($entry in $missingManaged) {
        if ($null -ne $Config -and $null -eq $managedProbe) {
            continue
        }

        $fresh = $null

        if ($null -ne $managedProbe) {
            $fresh = Get-DevWSAppLaunchClassification -Config $Config -SetId $Plan.SetId -App $entry.App -Probed $managedProbe -Placements $Plan.Placements -AllowGeometryBootstrap

            if ([string]$fresh.Status -ne "missing") {
                if ([string]$fresh.Status -eq "present") {
                    $kicks.Add([pscustomobject]@{
                        Ref                  = [string]$entry.Ref
                        App                  = $entry.App
                        WindowHandling       = "managedWindows"
                        PreLaunchHwnds       = @($Plan.ProbeHwnds)
                        Deadline             = $null
                        LaunchTimeoutSeconds = $LaunchTimeoutSeconds
                        AppLaunched          = $false
                        SettledUntil         = (Get-Date).AddMilliseconds(1500)
                        Attempts             = @{}
                    }) | Out-Null
                }
                else {
                    $failures.Add([pscustomobject]@{
                        Ref     = [string]$entry.Ref
                        Kind    = [string]$fresh.Kind
                        Message = [string]$fresh.Message
                    }) | Out-Null
                }

                continue
            }
        }

        try {
            Invoke-DevWSAppLaunchCommand -App $entry.App
            $kicks.Add([pscustomobject]@{
                Ref                  = [string]$entry.Ref
                App                  = $entry.App
                WindowHandling       = "managedWindows"
                PreLaunchHwnds       = @($Plan.ProbeHwnds)
                Deadline             = (Get-Date).AddSeconds($LaunchTimeoutSeconds)
                LaunchTimeoutSeconds = $LaunchTimeoutSeconds
                AppLaunched          = $true
                SettledUntil         = (Get-Date).AddSeconds(15)
                Attempts             = @{}
            }) | Out-Null

            Write-DevWSLaunchTrace -Event "managed-windows-app-kickoff" -Data ([ordered]@{
                set = $Plan.SetId
                app = [string]$entry.App.id
            })
        }
        catch {
            $failures.Add([pscustomobject]@{ Ref = [string]$entry.Ref; Kind = "launch"; Message = $_.Exception.Message }) | Out-Null
        }
    }

    # One fresh group-observation snapshot immediately before launch. The
    # result supersedes the earlier plan status for groups in both directions.
    $launchGroupIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    if (($presentGroups.Count + $missingGroups.Count) -gt 0) {
        $groupProbe = $null
        $groupProbeFailed = $false

        if ($null -ne $Config) {
            try {
                $groupProbe = @(Get-DevWSAppWindowProbe -Config $Config)
            }
            catch {
                $groupProbeFailed = $true
                $groupProbeMessage = [string]$_.Exception.Message

                foreach ($entry in @($presentGroups) + @($missingGroups)) {
                    $failures.Add([pscustomobject]@{
                        Ref     = [string]$entry.Ref
                        Kind    = "external-session-observation-error"
                        Message = "External-session app '$($entry.Ref)' could not be reclassified immediately before launch ($groupProbeMessage). It was not launched or moved."
                    }) | Out-Null
                }
            }
        }

        if (-not $groupProbeFailed) {
            foreach ($entry in $presentGroups) {
                if ($null -eq $groupProbe) {
                    $external.Add([pscustomobject]@{
                        Ref         = [string]$entry.Ref
                        App         = $entry.App
                        WindowCount = [int]$entry.WindowCount
                    }) | Out-Null
                    continue
                }

                $classification = Get-DevWSAppLaunchClassification -Config $Config -SetId $Plan.SetId -App $entry.App -Probed $groupProbe

                switch ([string]$classification.Status) {
                    "present" {
                        $external.Add([pscustomobject]@{
                            Ref         = [string]$entry.Ref
                            App         = $entry.App
                            WindowCount = [int]$classification.WindowCount
                        }) | Out-Null

                        Write-DevWSLaunchTrace -Event "external-session-present" -Data ([ordered]@{
                            set    = [string]$Plan.SetId
                            app    = [string]$entry.App.id
                            windows = [int]$classification.WindowCount
                        })
                    }

                    "missing" {
                        $launchGroupIds.Add([string]$entry.App.id) | Out-Null

                        Write-DevWSLaunchTrace -Event "external-session-disappeared" -Data ([ordered]@{
                            set = [string]$Plan.SetId
                            app = [string]$entry.App.id
                        })
                    }

                    default {
                        $failures.Add([pscustomobject]@{
                            Ref     = [string]$entry.Ref
                            Kind    = [string]$classification.Kind
                            Message = [string]$classification.Message
                        }) | Out-Null
                    }
                }
            }

            foreach ($entry in $missingGroups) {
                if ($null -eq $groupProbe) {
                    $launchGroupIds.Add([string]$entry.App.id) | Out-Null
                    continue
                }

                $classification = Get-DevWSAppLaunchClassification -Config $Config -SetId $Plan.SetId -App $entry.App -Probed $groupProbe

                switch ([string]$classification.Status) {
                    "present" {
                        $external.Add([pscustomobject]@{
                            Ref         = [string]$entry.Ref
                            App         = $entry.App
                            WindowCount = [int]$classification.WindowCount
                        }) | Out-Null

                        Write-DevWSLaunchTrace -Event "external-session-appeared" -Data ([ordered]@{
                            set     = [string]$Plan.SetId
                            app     = [string]$entry.App.id
                            windows = [int]$classification.WindowCount
                        })
                    }

                    "missing" {
                        $launchGroupIds.Add([string]$entry.App.id) | Out-Null
                    }

                    default {
                        $failures.Add([pscustomobject]@{
                            Ref     = [string]$entry.Ref
                            Kind    = [string]$classification.Kind
                            Message = [string]$classification.Message
                        }) | Out-Null
                    }
                }
            }
        }
    }

    $missingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($app in $missingApps) {
        if ([string](Get-DevWSAppWindowHandling -Item $app) -eq "managedWindows") {
            continue
        }

        $missingIds.Add([string]$app.id) | Out-Null
    }

    $planApps = @($Plan.Apps)

    if ($planApps.Count -eq 0) {
        $planApps = @($missingApps) + @($presentGroups | ForEach-Object { $_.App })
    }

    foreach ($app in $planApps) {
        $appRef = "$($Plan.SetId)/$([string]$app.id)"
        $handling = Get-DevWSAppWindowHandling -Item $app

        if ($handling -eq "externalSession") {
            if (-not $launchGroupIds.Contains([string]$app.id)) {
                continue
            }
        }
        elseif (-not $missingIds.Contains([string]$app.id)) {
            continue
        }

        $record = [pscustomobject]@{
            Ref                  = $appRef
            App                  = $app
            WindowHandling       = if ($handling -eq "externalSession") { "externalSession" } else { "single" }
            PreLaunchHwnds       = @($Plan.ProbeHwnds)
            Deadline             = $null
            LaunchTimeoutSeconds = $LaunchTimeoutSeconds
        }

        try {
            Invoke-DevWSAppLaunchCommand -App $app
            $record.Deadline = (Get-Date).AddSeconds($LaunchTimeoutSeconds)
            $kicks.Add($record) | Out-Null

            Write-DevWSLaunchTrace -Event "app-kickoff" -Data ([ordered]@{
                set = $Plan.SetId
                app = [string]$app.id
            })
        }
        catch {
            $failures.Add([pscustomobject]@{ Ref = $appRef; Kind = "launch"; Message = $_.Exception.Message }) | Out-Null
        }
    }

    return [pscustomobject]@{
        Moved    = $moved.ToArray()
        Skipped  = $skipped.ToArray()
        External = $external.ToArray()
        Kicks    = $kicks.ToArray()
        Failures = $failures.ToArray()
    }
}

function Complete-DevWSAppLaunchPlan {
    # App FINALIZE: one shared polling loop for every kicked app (one probe per
    # tick), with the existing pre-launch evidence, deadlines, adoption and
    # move semantics. External-session groups finalize on one or more eligible
    # visible windows and are never moved or assigned a primary HWND.
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)]$Config,
        [AllowEmptyCollection()][object[]]$Kicks = @(),
        [int]$PollMilliseconds = $script:DevWSAppLaunchPollMillisecondsDefault,
        [int]$LaunchTimeoutSeconds = $script:DevWSAppLaunchTimeoutSecondsDefault
    )

    $failures = [System.Collections.Generic.List[object]]::new()
    $finalized = [System.Collections.Generic.List[string]]::new()
    $active = @($Kicks)

    while ($active.Count -gt 0) {
        $postProbe = @(Get-DevWSAppWindowProbe -Config $Config)
        $remaining = [System.Collections.Generic.List[object]]::new()

        foreach ($record in $active) {
            $recordTimeout = if (Test-DevWSProperty -Object $record -Name "LaunchTimeoutSeconds") {
                [int]$record.LaunchTimeoutSeconds
            }
            else {
                $LaunchTimeoutSeconds
            }

            if ([string](Get-DevWSAppWindowHandling -Item $record.App) -eq "managedWindows") {
                $recordTimeout = if (Test-DevWSProperty -Object $record -Name "LaunchTimeoutSeconds") {
                    [int]$record.LaunchTimeoutSeconds
                }
                else {
                    $LaunchTimeoutSeconds
                }

                $selection = Resolve-DevWSManagedWindowSelection `
                    -Probed $postProbe `
                    -SetId $Plan.SetId `
                    -ItemId ([string]$record.App.id) `
                    -App $record.App `
                    -Placements $Plan.Placements `
                    -AllowGeometryBootstrap

                if ($selection.Status -in @("ambiguous", "conflict", "error")) {
                    $failures.Add([pscustomobject]@{
                        Ref     = [string]$record.Ref
                        Kind    = [string]$selection.Status
                        Message = [string]$selection.Message
                    }) | Out-Null
                    continue
                }

                if (-not (Test-DevWSProperty -Object $record -Name "Moved")) {
                    $record | Add-Member -NotePropertyName Moved -NotePropertyValue ([System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)) -Force
                }

                if (-not (Test-DevWSProperty -Object $record -Name "Failed")) {
                    $record | Add-Member -NotePropertyName Failed -NotePropertyValue ([System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)) -Force
                }

                if (-not (Test-DevWSProperty -Object $record -Name "Attempts")) {
                    $record | Add-Member -NotePropertyName Attempts -NotePropertyValue @{} -Force
                }

                foreach ($child in @($selection.Windows)) {
                    $windowId = [string]$child.WindowId

                    if ([string]$child.Status -ne "resolved" -or
                        $record.Moved.Contains("$windowId|$([long]$child.Hwnd)")) {
                        continue
                    }

                    $placement = Get-DevWSManagedWindowLaunchPlacement -Plan $Plan -App $record.App -WindowId $windowId

                    try {
                        if ([bool]$placement.ApplyGeometry) {
                            Move-DevWSWindowHwnd `
                                -Hwnd ([long]$child.Hwnd) `
                                -Layout $placement.Layout `
                                -Context "app '$($record.Ref)' window '$windowId'"
                        }

                        if ([string]::IsNullOrWhiteSpace([string]$child.ManagedIdentityKey) -and
                            $null -ne (Get-Command Set-DevWSManagedWindowIdentity -ErrorAction SilentlyContinue)) {
                            try {
                                $null = Set-DevWSManagedWindowIdentity `
                                    -Hwnd ([long]$child.Hwnd) `
                                    -SetId ([string]$Plan.SetId) `
                                    -ItemId ([string]$record.App.id) `
                                    -WindowId $windowId
                            }
                            catch {
                                Write-DevWSLaunchTrace -Event "managed-window-identity-failed" -Data ([ordered]@{
                                    set    = [string]$Plan.SetId
                                    app    = [string]$record.App.id
                                    window = $windowId
                                    error  = $_.Exception.Message
                                })
                            }
                        }

                        $record.Moved.Add("$windowId|$([long]$child.Hwnd)") | Out-Null
                    }
                    catch {
                        $failures.Add([pscustomobject]@{
                            Ref     = "$($record.Ref)/$windowId"
                            Kind    = "move"
                            Message = $_.Exception.Message
                        }) | Out-Null
                    }
                }

                $now = Get-Date
                $settledUntil = if ((Test-DevWSProperty -Object $record -Name "SettledUntil") -and $null -ne $record.SettledUntil) {
                    [datetime]$record.SettledUntil
                }
                else {
                    $now
                }

                $unresolved = @(
                    $selection.Windows |
                        Where-Object {
                            [string]$_.Status -ne "resolved" -and
                            -not $record.Failed.Contains([string]$_.WindowId)
                        }
                )

                foreach ($child in @($unresolved)) {
                    $windowId = [string]$child.WindowId

                    if (-not $record.Attempts.ContainsKey($windowId)) {
                        continue
                    }

                    $attempt = $record.Attempts[$windowId]

                    if ($now -ge [datetime]$attempt.Deadline) {
                        $record.Attempts.Remove($windowId)
                        $record.Failed.Add($windowId) | Out-Null
                        $failures.Add([pscustomobject]@{
                            Ref     = "$($record.Ref)/$windowId"
                            Kind    = "managed-window-timeout"
                            Message = "Managed window '$windowId' did not appear within $recordTimeout seconds after one new-window launch. The application was not launched again automatically."
                        }) | Out-Null
                    }
                }

                $unresolved = @(
                    $selection.Windows |
                        Where-Object {
                            [string]$_.Status -ne "resolved" -and
                            -not $record.Failed.Contains([string]$_.WindowId)
                        }
                )

                $launchCandidate = $null

                if ($now -ge $settledUntil) {
                    $launchCandidate = @($unresolved | Where-Object {
                        -not $record.Attempts.ContainsKey([string]$_.WindowId)
                    }) | Select-Object -First 1
                }

                if ($null -ne $launchCandidate) {
                    $windowId = [string]$launchCandidate.WindowId
                    $preCreateHwnds = @($postProbe | ForEach-Object { [long]$_.hwnd })

                    try {
                        $null = Invoke-DevWSManagedWindowLaunchCommand `
                            -App $record.App `
                            -SetId ([string]$Plan.SetId) `
                            -ItemId ([string]$record.App.id) `
                            -WindowId $windowId `
                            -PreHwnds @($preCreateHwnds)
                        $record.Attempts[$windowId] = [pscustomobject]@{
                            Deadline  = $now.AddSeconds($recordTimeout)
                            PreHwnds  = @($preCreateHwnds)
                            StartedAt = $now
                        }

                        Write-DevWSLaunchTrace -Event "managed-window-create" -Data ([ordered]@{
                            set    = [string]$Plan.SetId
                            app    = [string]$record.App.id
                            window = $windowId
                        })
                    }
                    catch {
                        $record.Failed.Add($windowId) | Out-Null
                        $failures.Add([pscustomobject]@{
                            Ref     = "$($record.Ref)/$windowId"
                            Kind    = "managed-window-create"
                            Message = $_.Exception.Message
                        }) | Out-Null
                    }
                }

                $unresolved = @(
                    $selection.Windows |
                        Where-Object {
                            [string]$_.Status -ne "resolved" -and
                            -not $record.Failed.Contains([string]$_.WindowId)
                        }
                )

                if ($unresolved.Count -eq 0) {
                    $finalized.Add([string]$record.Ref) | Out-Null

                    Write-DevWSLaunchTrace -Event "managed-windows-finalized" -Data ([ordered]@{
                        set     = [string]$Plan.SetId
                        app     = [string]$record.App.id
                        windows = @($selection.Windows | ForEach-Object { [string]$_.WindowId })
                    })
                }
                else {
                    $remaining.Add($record) | Out-Null
                }

                continue
            }

            if ([string](Get-DevWSAppWindowHandling -Item $record.App) -eq "externalSession") {
                $group = Resolve-DevWSAppWindowGroup `
                    -Probed $postProbe `
                    -SetId $Plan.SetId `
                    -ItemId ([string]$record.App.id) `
                    -Match $record.App.match `
                    -WindowHandling "externalSession"

                switch ([string]$group.Status) {
                    "present" {
                        $finalized.Add([string]$record.Ref) | Out-Null

                        Write-DevWSLaunchTrace -Event "external-session-finalized" -Data ([ordered]@{
                            set     = [string]$Plan.SetId
                            app     = [string]$record.App.id
                            windows = [int]$group.WindowCount
                        })
                    }

                    "missing" {
                        $deadline = if ($null -ne $record.Deadline) {
                            [datetime]$record.Deadline
                        }
                        else {
                            (Get-Date).AddSeconds($recordTimeout)
                        }

                        if ((Get-Date) -ge $deadline) {
                            $failures.Add([pscustomobject]@{
                                Ref     = [string]$record.Ref
                                Kind    = "external-session-timeout"
                                Message = "External-session app '$($record.Ref)' did not produce at least one visible matching window within $recordTimeout seconds. The application was launched once and will not be launched again automatically."
                            }) | Out-Null
                        }
                        else {
                            $remaining.Add($record) | Out-Null
                        }
                    }

                    default {
                        $failures.Add([pscustomobject]@{
                            Ref     = [string]$record.Ref
                            Kind    = [string]$group.Status
                            Message = [string]$group.Message
                        }) | Out-Null
                    }
                }

                continue
            }

            $attempt = $null

            try {
                $attempt = Complete-DevWSAppLaunchAttempt `
                    -SetId $Plan.SetId `
                    -App $record.App `
                    -Probed $postProbe `
                    -PreLaunchHwnds $record.PreLaunchHwnds `
                    -Deadline $record.Deadline `
                    -LaunchTimeoutSeconds $recordTimeout
            }
            catch {
                $failures.Add([pscustomobject]@{ Ref = [string]$record.Ref; Kind = "finalize"; Message = $_.Exception.Message }) | Out-Null
                continue
            }

            if ($null -ne $attempt -and $attempt.Status -eq "resolved") {
                $placement = Get-DevWSAppLaunchPlacement -Plan $Plan -App $record.App

                try {
                    if ([bool]$placement.ApplyGeometry) {
                        Move-DevWSWindowHwnd `
                            -Hwnd ([long]$attempt.Hwnd) `
                            -Layout $placement.Layout `
                            -Context "app '$($record.Ref)'"
                    }
                    else {
                        Write-DevWSLaunchTrace -Event "layout-geometry-skipped" -Data ([ordered]@{
                            set = [string]$Plan.SetId
                            app = [string]$record.App.id
                        })
                    }

                    $finalized.Add([string]$record.Ref) | Out-Null

                    Write-DevWSLaunchTrace -Event "app-finalized" -Data ([ordered]@{
                        set = $Plan.SetId
                        app = [string]$record.App.id
                    })
                }
                catch {
                    $failures.Add([pscustomobject]@{ Ref = [string]$record.Ref; Kind = "move"; Message = $_.Exception.Message }) | Out-Null
                }

                continue
            }

            if ($null -ne $attempt -and $attempt.Status -eq "pending") {
                $remaining.Add($record) | Out-Null
            }
        }

        $active = $remaining.ToArray()

        if ($active.Count -gt 0) {
            Start-Sleep -Milliseconds $PollMilliseconds
        }
    }

    return [pscustomobject]@{
        Finalized = $finalized.ToArray()
        Failures  = $failures.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Canonical launch transaction
# ---------------------------------------------------------------------------

function New-DevWSLaunchLayoutPlan {
    # Normal-side lifecycle placement preflight for one launch target: the
    # frozen per-item effective rectangles (exact matched profile override,
    # sparse fallback per item, or whole-set fallback). Read-only.
    #
    # Returns $null when the target has no enabled items: a no-op launch has
    # no placement policy and therefore pays no topology cost. Otherwise the
    # set's layoutProfiles and targeted relative items decide whether exactly
    # one monitor snapshot is required; an all-absolute profile-free set keeps
    # the legacy path with zero monitor access.
    param(
        $Config,
        [string]$SetId,
        [AllowNull()][object[]]$Terminals = $null,
        [AllowNull()][object[]]$Apps = $null,
        [AllowNull()]$TopologyProvider = $null
    )

    $target = Resolve-DevWSLifecycleTarget -Config $Config -SetId $SetId

    if ($null -eq $Terminals) {
        $Terminals = @(Get-DevWSWindows -Config $Config -Type "terminal" -EnabledOnly -Set $target.Set)
    }

    if ($null -eq $Apps) {
        $Apps = @(Get-DevWSWindows -Config $Config -Type "app" -EnabledOnly -Set $target.Set)
    }

    if ((@($Terminals).Count + @($Apps).Count) -eq 0) {
        return $null
    }

    $wanted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in @(@($Terminals) + @($Apps))) {
        if ($null -ne $item) { $wanted.Add([string]$item.id) | Out-Null }
    }

    $items = [System.Collections.Generic.List[object]]::new()

    foreach ($window in @($target.Set.windows)) {
        if ($null -eq $window -or $window -isnot [System.Management.Automation.PSCustomObject]) { continue }
        if (-not [bool]$window.enabled) { continue }
        if (-not $wanted.Contains([string]$window.id)) { continue }
        $items.Add($window) | Out-Null
    }

    $planArgs = @{
        Config = $Config
        SetId  = $target.SetId
        Set    = $target.Set
        Items  = @($items.ToArray())
    }

    if ($null -ne $TopologyProvider) { $planArgs.TopologyProvider = $TopologyProvider }

    return (New-DevWSLifecycleLayoutPlan @planArgs)
}

function New-DevWSLaunchRequestId {
    # Unique enough inside one session for the broker's single pending plan.
    return [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds().ToString() + [string](Get-Random -Minimum 100 -Maximum 999))
}

function New-DevWSCaptureRequestId {
    # Capture-specific broker request id: millisecond time scaled by 1_000_000
    # plus a 0..999999 random slot (positive Int64, digits only). The launch id
    # generator above is deliberately unchanged. Generator uniqueness is NOT
    # the ownership mechanism: the protected claim (exclusive creation) is the
    # authoritative collision defense and fails closed on any residual
    # collision.
    return [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000 + (Get-Random -Minimum 0 -Maximum 1000000))
}

function Get-DevWSAppLaunchOutcome {
    # Aggregates the per-app failure records from preparation, kickoff and
    # finalization without discarding the itemized diagnostics. Every failed
    # app reference (including managed-window child refs) is counted; every
    # other configured app reference is reported as restored so callers can
    # describe a mixed outcome accurately.
    param(
        [Parameter(Mandatory)]
        [string]$SetId,
        [AllowEmptyCollection()]
        [object[]]$Apps = @(),
        [AllowEmptyCollection()]
        [object[]]$Failures = @(),
        $StartResult = $null,
        $CompleteResult = $null
    )

    $details = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($failure in @($Failures)) {
        if ($null -eq $failure) { continue }

        $ref = [string]$failure.Ref
        $kind = [string]$failure.Kind
        $message = [string]$failure.Message

        if ([string]::IsNullOrWhiteSpace($message)) {
            $message = "application launch failed"
        }

        if ($seen.Add("$ref|$kind|$message")) {
            $details.Add([pscustomobject]@{
                Ref     = $ref
                Kind    = $kind
                Message = $message
            }) | Out-Null
        }
    }

    $failedAppRefs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $restored = [System.Collections.Generic.List[string]]::new()

    foreach ($app in @($Apps)) {
        if ($null -eq $app) { continue }

        $appRef = "$SetId/$([string]$app.id)"
        $failed = $false

        foreach ($detail in $details) {
            if ([string]::Equals([string]$detail.Ref, $appRef, [System.StringComparison]::OrdinalIgnoreCase) -or
                ([string]$detail.Ref).StartsWith(($appRef + '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
                $failed = $true
                break
            }
        }

        if ($failed) {
            [void]$failedAppRefs.Add($appRef)
        }
        else {
            $restored.Add($appRef) | Out-Null
        }
    }

    $messages = @($details | ForEach-Object { [string]$_.Message })

    $summary = [pscustomobject]@{
        Present        = if ($null -ne $StartResult) { @($StartResult.Moved) } else { @() }
        External       = if ($null -ne $StartResult) { @($StartResult.External) } else { @() }
        Launched       = if ($null -ne $StartResult) { @($StartResult.Kicks | ForEach-Object { [string]$_.Ref }) } else { @() }
        Finalized      = if ($null -ne $CompleteResult) { @($CompleteResult.Finalized) } else { @() }
        Failures       = @($messages)
        FailureDetails = @($details.ToArray())
        Restored       = @($restored.ToArray())
    }

    return [pscustomobject]@{
        Summary = $summary
        Details = @($details.ToArray())
        Messages = @($messages)
        FailedAppRefs = @($failedAppRefs)
        Restored = @($restored.ToArray())
    }
}

function Format-DevWSLaunchPartialMessage {
    # One concise structured description shared by the CLI and coordinator
    # terminal frame for a partially restored workspace.
    param(
        [Parameter(Mandatory)]
        [string]$SetId,
        $AppSummary = $null,
        [bool]$TerminalRestored = $false,
        [AllowEmptyCollection()]
        [object[]]$FailureDetails = @()
    )

    $detailList = if ($null -ne $AppSummary -and @($AppSummary.FailureDetails).Count -gt 0) {
        @($AppSummary.FailureDetails)
    }
    else {
        @($FailureDetails)
    }

    $restoredApps = if ($null -ne $AppSummary) { @($AppSummary.Restored) } else { @() }
    $failedRefs = @($detailList | ForEach-Object { [string]$_.Ref } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    $contextParts = [System.Collections.Generic.List[string]]::new()

    if ($restoredApps.Count -gt 0) {
        $contextParts.Add(("restored apps: {0}" -f ($restoredApps -join ", "))) | Out-Null
    }

    if ($TerminalRestored) {
        $contextParts.Add("managed terminals restored") | Out-Null
    }

    if ($failedRefs.Count -gt 0) {
        $contextParts.Add(("failed apps: {0}" -f ($failedRefs -join ", "))) | Out-Null
    }

    $contextText = if ($contextParts.Count -gt 0) { " (" + ($contextParts -join "; ") + ")" } else { "" }
    $messages = @($detailList | ForEach-Object {
        $message = [string]$_.Message
        if ([string]::IsNullOrWhiteSpace($message)) { "application launch failed" } else { $message }
    })
    $failureText = if ($messages.Count -gt 0) { $messages -join " | " } else { "application launch failed" }

    return "Workspace '$SetId' partially restored$contextText; app launch failed: $failureText"
}

function Invoke-DevWSLaunchTransaction {
    # Canonical `launch` orchestration: pure validation (including the
    # Pass-5D lifecycle placement preflight) before the lifecycle lock, every
    # live side effect inside it. The elevated broker prepares the terminal
    # plan concurrently with the app prepare, side effects start only after
    # the GO barrier, and the Helper fallback remains available only before
    # GO-ACK.
    #
    # -LayoutPlan is the optional precomputed placement decision from the
    # warm coordinator (built before its accepted ACK). When supplied it is
    # validated and NEVER re-derived; when absent exactly one lifecycle plan
    # is computed here before any side effect.
    #
    # Returns Status 'completed', or 'partial' when one or more app launches
    # failed while unrelated apps or managed terminals were still restored.
    # The partial result carries itemized FailureDetails; it is never thrown
    # as a whole-workspace failure. Terminal failures and app failures with
    # no unrelated restoration still throw.
    param(
        [Parameter(Mandatory)]
        $Config,
        [string]$SetId,
        [AllowNull()]
        $LayoutPlan = $null
    )

    $target = Resolve-DevWSLifecycleTarget -Config $Config -SetId $SetId

    # Path validation applies only to the selected set; another set's missing
    # directory must never block this launch.
    Assert-DevWSTerminalPaths -Config $Config -Set $target.Set -Source "ws launch"

    $terminals = @(Get-DevWSWindows -Config $Config -Type "terminal" -EnabledOnly -Set $target.Set)
    $apps      = @(Get-DevWSWindows -Config $Config -Type "app" -EnabledOnly -Set $target.Set)

    Assert-DevWSElevatedTerminals -Terminals $terminals

    if (($terminals.Count + $apps.Count) -eq 0) {
        return [pscustomobject]@{
            SetId          = $target.SetId
            NoEnabledItems = $true
            Status         = "completed"
            AppSummary     = $null
            LayoutSource   = $null
            ProfileId      = $null
            LayoutWarnings = @()
            TerminalRestored = $false
            AppFailureDetails = @()
            RestoredApps   = @()
        }
    }

    if ($apps.Count -gt 0) {
        Assert-DevWSAppInstanceModeExplicit -Apps $apps -SetId $target.SetId
    }

    # ---- Pass 5D lifecycle placement preflight (read-only, pre-lock) ------
    # The placement decision is frozen before ANY side effect: a precomputed
    # plan (warm coordinator pre-ack) is validated instead, and topology is
    # never re-sampled for it. An all-absolute profile-free set performs no
    # monitor access; a targeted relative item uses exactly one snapshot.
    $frozenPlan = $LayoutPlan

    if ($null -ne $frozenPlan) {
        Assert-DevWSLifecycleLayoutPlan -Plan $frozenPlan -SetId $target.SetId -Items (@($terminals) + @($apps))
    }
    else {
        $frozenPlan = New-DevWSLaunchLayoutPlan -Config $Config -SetId $target.SetId -Terminals $terminals -Apps $apps
    }

    $terminalPlacements = @(Get-DevWSLifecycleTerminalPlacementRecords -Plan $frozenPlan)
    $appPlacements = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($planItem in @($frozenPlan.Items)) {
        if ([string]$planItem.Type -ine "app" -and [string]$planItem.Type -ine "app-window") { continue }

        $appPlacements[[string]$planItem.ItemId] = [pscustomobject]@{
            ApplyGeometry = [bool]$planItem.ApplyGeometry
            Layout        = $planItem.Layout
        }
    }

    $fingerprintShort = [string]$frozenPlan.TopologyFingerprint

    if (-not [string]::IsNullOrWhiteSpace($fingerprintShort)) {
        $fingerprintShort = $fingerprintShort.Substring(0, [Math]::Min(12, $fingerprintShort.Length))
    }
    else {
        $fingerprintShort = $null
    }

    Write-DevWSLaunchTrace -Event "lifecycle-layout-plan" -Data ([ordered]@{
        set          = $target.SetId
        profileAware = [bool]$frozenPlan.ProfileAware
        source       = [string]$frozenPlan.Source
        profileId    = [string]$frozenPlan.ProfileId
        fingerprint  = $fingerprintShort
        skipped      = @($frozenPlan.Items | Where-Object { -not [bool]$_.ApplyGeometry } | ForEach-Object { [string]$_.ItemId })
    })

    $state = [pscustomobject]@{
        AppSummary         = $null
        AppFailures        = @()
        AppFailureDetails  = @()
        RestoredApps       = @()
        TerminalFailures   = @()
        TerminalRestored   = $false
        Status             = "completed"
        BrokerUsed         = $false
        BrokerUncertain    = $false
    }

    Write-DevWSLaunchTrace -Event "transaction-start" -Data ([ordered]@{
        set       = $target.SetId
        terminals = $terminals.Count
        apps      = $apps.Count
    })

    [void](Invoke-DevWSWithLifecycleLock -ScriptBlock {
        $requestId = New-DevWSLaunchRequestId
        $connection = $null
        $brokerReady = $null
        $goAck = $null
        $brokerUsable = $false

        # ---- Phase 1: initate the broker terminal plan (no wait) ----------
        if ($terminals.Count -gt 0) {
            try {
                if (-not (Test-DevWSElevatedBrokerAvailable)) {
                    [void](Request-DevWSElevatedBrokerRecovery -TimeoutSeconds 20)
                }

                $connection = New-DevWSElevatedBrokerPrepare -RequestId $requestId -SetId $target.SetId -TerminalPlacements $terminalPlacements
                $brokerUsable = $true

                Write-DevWSLaunchTrace -Event "stage2-broker-prepare-sent" -Data ([ordered]@{
                    set = $target.SetId
                })
            }
            catch {
                $connection = $null
                $brokerUsable = $false
            }
        }

        # ---- Phase 2: app prepare (concurrent with the broker plan) -------
        $appPlan = $null

        if ($apps.Count -gt 0) {
            try {
                $appPlan = New-DevWSAppLaunchPlan -Config $Config -SetId $target.SetId -Apps $apps -Placements $appPlacements -AllowGeometryBootstrap
            }
            catch {
                $message = [string]$_.Exception.Message
                $state.AppFailures = @($state.AppFailures) + @($message)
                $state.AppFailureDetails = @($state.AppFailureDetails) + @([pscustomobject]@{
                    Ref     = [string]$target.SetId
                    Kind    = "prepare"
                    Message = $message
                })
            }
        }

        # ---- Phase 3: settle broker READY --------------------------------
        if ($brokerUsable) {
            try {
                $brokerReady = Wait-DevWSElevatedBrokerPrepare -Connection $connection -TimeoutMilliseconds 30000
            }
            catch {
                $brokerReady = $null
            }

            if ($null -eq $brokerReady -or [string]$brokerReady.type -ne "ready") {
                if ($null -ne $brokerReady -and [string]$brokerReady.type -ne "prepare-failed") {
                    Write-DevWSLaunchTrace -Event "stage2-broker-declined" -Data ([ordered]@{
                        type = [string]$brokerReady.type
                    })
                }

                $brokerUsable = $false
            }
            else {
                Write-DevWSLaunchTrace -Event "stage2-broker-ready" -Data ([ordered]@{
                    planId    = [string]$brokerReady.planId
                    elapsedMs = [long]$brokerReady.elapsedMs
                    present   = [int]$brokerReady.plan.counts.present
                    missing   = [int]$brokerReady.plan.counts.missing
                    ambiguous = [int]$brokerReady.plan.counts.ambiguous
                    failed    = [int]$brokerReady.plan.counts.failed
                })
            }
        }

        # ---- Phase 4: app plan age guard (refresh exactly once) -----------
        if ($brokerUsable -and $null -ne $appPlan -and
            ([DateTimeOffset]::UtcNow - $appPlan.ReadyAtUtc).TotalMilliseconds -gt 500) {
            try {
                $appPlan = Update-DevWSAppLaunchPlan -Plan $appPlan -Config $Config -SetId $target.SetId -AllowGeometryBootstrap
            }
            catch {
                $message = [string]$_.Exception.Message
                $state.AppFailures = @($state.AppFailures) + @($message)
                $state.AppFailureDetails = @($state.AppFailureDetails) + @([pscustomobject]@{
                    Ref     = [string]$target.SetId
                    Kind    = "refresh"
                    Message = $message
                })
            }
        }

        # ---- Phase 5: GO barrier ------------------------------------------
        if ($brokerUsable) {
            try {
                $goAck = Send-DevWSElevatedBrokerGo -Connection $connection -RequestId $requestId -PlanId ([string]$brokerReady.planId)
            }
            catch {
                $goAck = $null
            }

            if ($null -ne $goAck -and [string]$goAck.type -eq "replan-required") {
                # One bounded re-prepare for a changed WT population.
                try { Close-DevWSElevatedBrokerConnection -Connection $connection } catch { }
                $connection = $null
                $brokerUsable = $false

                try {
                    if (Test-DevWSElevatedBrokerAvailable) {
                        $connection = New-DevWSElevatedBrokerPrepare -RequestId $requestId -SetId $target.SetId -TerminalPlacements $terminalPlacements
                        $retryReady = Wait-DevWSElevatedBrokerPrepare -Connection $connection -TimeoutMilliseconds 30000

                        if ($null -ne $retryReady -and [string]$retryReady.type -eq "ready") {
                            $goAck = Send-DevWSElevatedBrokerGo -Connection $connection -RequestId $requestId -PlanId ([string]$retryReady.planId)

                            if ($null -ne $goAck -and [string]$goAck.type -eq "go-ack") {
                                $brokerUsable = $true

                                Write-DevWSLaunchTrace -Event "stage2-broker-replanned" -Data ([ordered]@{
                                    planId = [string]$retryReady.planId
                                })
                            }
                        }
                    }
                }
                catch {
                    $brokerUsable = $false
                }
            }
        }

        if ($brokerUsable -and $null -ne $goAck -and [string]$goAck.type -eq "go-ack") {
            # ---- GO-ACK received: app kickoff starts immediately -----------
            $state.BrokerUsed = $true

            Write-DevWSLaunchTrace -Event "stage2-go-ack" -Data ([ordered]@{
                recheckMs = [long]$goAck.recheckMs
                ackAt     = [long]$goAck.ackAt
            })

            $startResult = $null
            $completeResult = $null

            if ($null -ne $appPlan) {
                $startResult = Start-DevWSAppLaunchPlan -Plan $appPlan -Config $Config
                $completeResult = Complete-DevWSAppLaunchPlan -Plan $appPlan -Config $Config -Kicks $startResult.Kicks
            }

            if ($null -ne $appPlan) {
                $appOutcome = Get-DevWSAppLaunchOutcome `
                    -SetId $target.SetId `
                    -Apps $apps `
                    -Failures (@($state.AppFailureDetails) + @($appPlan.Failures) + @($startResult.Failures) + @($completeResult.Failures)) `
                    -StartResult $startResult `
                    -CompleteResult $completeResult

                $state.AppSummary = $appOutcome.Summary
                $state.AppFailures = @($appOutcome.Messages)
                $state.AppFailureDetails = @($appOutcome.Details)
                $state.RestoredApps = @($appOutcome.Restored)
            }

            if ($null -ne $appPlan) {
                Write-DevWSLaunchTrace -Event "stage2-app-kicked" -Data ([ordered]@{
                    kicked = @($startResult.Kicks).Count
                })
            }

            # ---- Terminal FINAL (bounded; NO fallback after GO-ACK) --------
            $final = Read-DevWSElevatedBrokerFinal -Connection $connection -TimeoutMilliseconds 120000

            if ($null -eq $final -or [string]$final.type -ne "final") {
                $state.BrokerUncertain = $true
                $state.TerminalFailures = @("Terminal launch completion is uncertain: the elevated broker did not report FINAL after GO-ACK. No fallback was attempted and no terminal work will be repeated.")

                Write-DevWSLaunchTrace -Event "stage2-broker-uncertain" -Data ([ordered]@{})
            }
            else {
                if ($null -ne $final.kicked -and @($final.kicked).Count -gt 0) {
                    Write-DevWSLaunchTrace -Event "stage2-terminal-kick" -Data ([ordered]@{
                        count     = @($final.kicked).Count
                        firstAt   = [long]$final.kicked[0].startedAt
                        lastAt    = [long]$final.kicked[@($final.kicked).Count - 1].startedAt
                    })
                }

                $state.TerminalFailures = @($final.summary.failures)

                if (@($state.TerminalFailures).Count -eq 0 -and $terminals.Count -gt 0) {
                    $state.TerminalRestored = $true
                }

                Write-DevWSLaunchTrace -Event "stage2-terminal-final" -Data ([ordered]@{
                    finalized = @($final.summary.finalized).Count
                    failures  = @($final.summary.failures).Count
                })
            }

            if ($null -ne $appPlan) {
                Write-DevWSLaunchTrace -Event "stage2-app-finalized" -Data ([ordered]@{
                    finalized = @($completeResult.Finalized).Count
                })
            }
        }
        else {
            # ---- Pre-GO failure: Helper fallback remains permissible -------
            if ($null -ne $connection) {
                try { Close-DevWSElevatedBrokerConnection -Connection $connection } catch { }
                $connection = $null
            }

            Write-DevWSLaunchTrace -Event "stage2-helper-fallback" -Data ([ordered]@{
                set = $target.SetId
            })

            # Model A one-shot worker transport (Public Security Phase 2-D):
            # Start establishes the authenticated pipe transport and obtains
            # ACCEPTED before the app pipeline begins, so the High terminal
            # worker executes concurrently with the Medium application work.
            # Start-level NotTransmitted/Rejected/UncertainNoAck outcomes
            # propagate as state-tagged failures and are never retried or
            # replaced here.
            $workerRequest = $null
            $appException = $null

            if ($terminals.Count -gt 0) {
                $workerRequest = Start-DevWSWorkerRequest `
                    -Kind "launch" `
                    -TaskName "DevWorkspace-ElevatedHelper" `
                    -Payload @{ setId = $target.SetId; terminalPlacements = @($terminalPlacements) } `
                    -TimeoutSeconds 120

                Write-DevWSLaunchTrace -Event "worker-requested" -Data ([ordered]@{ set = $target.SetId })
            }

            try {
                $startResult = $null
                $completeResult = $null

                if ($null -ne $appPlan) {
                    $startResult = Start-DevWSAppLaunchPlan -Plan $appPlan -Config $Config
                    $completeResult = Complete-DevWSAppLaunchPlan -Plan $appPlan -Config $Config -Kicks $startResult.Kicks
                }

                if ($null -ne $appPlan) {
                    $appOutcome = Get-DevWSAppLaunchOutcome `
                        -SetId $target.SetId `
                        -Apps $apps `
                        -Failures (@($state.AppFailureDetails) + @($appPlan.Failures) + @($startResult.Failures) + @($completeResult.Failures)) `
                        -StartResult $startResult `
                        -CompleteResult $completeResult

                    $state.AppSummary = $appOutcome.Summary
                    $state.AppFailures = @($appOutcome.Messages)
                    $state.AppFailureDetails = @($appOutcome.Details)
                    $state.RestoredApps = @($appOutcome.Restored)
                }
            }
            catch {
                # The Helper operation was already accepted: settle the worker
                # inside this frame so the connection is never leaked and the
                # terminal outcome stays explicit (Completed or
                # UncertainAfterAccept), then rethrow the app failure.
                $appException = $_
            }

            if ($null -ne $workerRequest) {
                try {
                    [void](Complete-DevWSWorkerRequest -Request $workerRequest)

                    if ($terminals.Count -gt 0) {
                        $state.TerminalRestored = $true
                    }
                }
                catch {
                    $state.TerminalFailures = @($state.TerminalFailures) + @("Terminal worker failed: $($_.Exception.Message)")
                }

                Write-DevWSLaunchTrace -Event "worker-settled" -Data ([ordered]@{ set = $target.SetId })
            }

            if ($null -ne $appException) {
                throw $appException
            }
        }

        if ($null -ne $connection) {
            try { Close-DevWSElevatedBrokerConnection -Connection $connection } catch { }
            $connection = $null
        }

        $appFailureText = if (@($state.AppFailures).Count -gt 0) { @($state.AppFailures) -join " | " } else { $null }
        $terminalFailureText = if (@($state.TerminalFailures).Count -gt 0) { @($state.TerminalFailures) -join " | " } else { $null }

        if ($null -ne $appFailureText -and $null -ne $terminalFailureText) {
            throw "App launch failed: $appFailureText | Terminal launch failed: $terminalFailureText"
        }

        if ($null -ne $terminalFailureText) {
            throw $terminalFailureText
        }

        if ($null -ne $appFailureText) {
            $hasUnrelatedRestoration = (@($state.RestoredApps).Count -gt 0 -or [bool]$state.TerminalRestored)

            if ($hasUnrelatedRestoration) {
                $state.Status = "partial"

                if ($null -ne $state.AppSummary) {
                    $state.AppSummary | Add-Member -NotePropertyName "Status" -NotePropertyValue "partial" -Force
                }
            }
            else {
                throw $appFailureText
            }
        }
    })

    Write-DevWSLaunchTrace -Event "transaction-end" -Data ([ordered]@{
        set         = $target.SetId
        status      = [string]$state.Status
        broker      = [bool]$state.BrokerUsed
        uncertain   = [bool]$state.BrokerUncertain
        layoutSource = [string]$frozenPlan.Source
        profileId   = [string]$frozenPlan.ProfileId
        failures    = @($state.AppFailures) + @($state.TerminalFailures)
    })

    return [pscustomobject]@{
        SetId             = $target.SetId
        NoEnabledItems    = $false
        Status            = [string]$state.Status
        AppSummary        = $state.AppSummary
        AppFailureDetails = @($state.AppFailureDetails)
        RestoredApps      = @($state.RestoredApps)
        TerminalRestored  = [bool]$state.TerminalRestored
        LayoutSource      = [string]$frozenPlan.Source
        ProfileId         = $frozenPlan.ProfileId
        LayoutWarnings    = @($frozenPlan.Warnings)
    }
}
