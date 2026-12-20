# DevWS app dispatch.
#
# Match kinds:   exe | processPathContains
# Launch kinds:  exe | appId
#
# Exact window resolution for the Phase 8 lifecycle lives in
# devws-app-window.ps1 (generic top-level window enumeration, bounded ownership
# classification, ambiguity-safe selection). This library keeps the configured
# launch command semantics and the single controlled launch invocation.

function ConvertTo-DevWSWindowsArgument {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    if ($Value -eq "") {
        return '""'
    }

    if ($Value -match '[\s"]') {
        $escaped = $Value -replace '(\\*)"', '$1$1\"'
        return '"' + $escaped + '"'
    }

    return $Value
}

function Get-DevWSAppMatchSummary {
    param(
        [Parameter(Mandatory)]
        $App
    )

    return "match=$($App.match.kind) '$($App.match.value)'"
}

function Get-DevWSAppLaunchSummary {
    param(
        [Parameter(Mandatory)]
        $App
    )

    $suffix = ""

    if (@($App.launch.args).Count -gt 0) {
        $suffix = " " + (@($App.launch.args) -join " ")
    }

    return "launch=$($App.launch.kind) '$($App.launch.value)'$suffix"
}

function Get-DevWSAppLaunchCommandLineForDefinition {
    param(
        [Parameter(Mandatory)]
        [string]$Id,
        [Parameter(Mandatory)]
        [string]$Kind,
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value,
        [AllowEmptyCollection()]
        [object[]]$Arguments = @()
    )

    $argumentList = @($Arguments)

    switch ($Kind) {
        "exe" {
            # Always quote the executable path, matching v1 behavior.
            $parts = @('"' + ($Value -replace '"', '\"') + '"')

            foreach ($argument in $argumentList) {
                $parts += ConvertTo-DevWSWindowsArgument ([string]$argument)
            }

            return ($parts -join " ")
        }

        "appId" {
            if ($argumentList.Count -gt 0) {
                throw "App '$Id': launch.kind 'appId' does not support launch args. Remove launch.args for this app, or use an executable (launch.kind 'exe') definition when arguments are required."
            }

            return "explorer.exe `"shell:AppsFolder\$Value`""
        }

        default {
            throw "App '$Id': unsupported launch.kind '$Kind' (supported: exe, appId)."
        }
    }
}

function Get-DevWSAppLaunchCommandLine {
    param(
        [Parameter(Mandatory)]
        $App
    )

    return (Get-DevWSAppLaunchCommandLineForDefinition `
        -Id ([string]$App.id) `
        -Kind ([string]$App.launch.kind) `
        -Value ([string]$App.launch.value) `
        -Arguments @($App.launch.args))
}

function Resolve-DevWSAppLaunchTarget {
    # Resolves the launch intent at invocation time.
    #
    # - appId: verify the stable AppsFolder identity against the currently
    #   installed package and manifest before Explorer is invoked.
    # - exe: ordinary paths are unchanged. A path inside a versioned
    #   WindowsApps package is recovered through its package family and the
    #   current registration: a bare executable whose manifest exposes exactly
    #   one launchable unparameterized application becomes that stable appId;
    #   otherwise the current package's executable path is used (preserving
    #   direct-executable arguments and semantics). Ambiguous manifest
    #   application identities are never guessed.
    param(
        [Parameter(Mandatory)]
        $App,
        [switch]$PreferExecutable
    )

    $id = [string]$App.id
    $kind = [string]$App.launch.kind
    $value = [string]$App.launch.value
    $arguments = @($App.launch.args)

    if ($kind -eq "appId") {
        if ($arguments.Count -gt 0) {
            $null = Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind $kind -Value $value -Arguments $arguments
        }

        try {
            $resolved = Resolve-DevWSPackageApplicationUserModelId -ApplicationUserModelId $value
        }
        catch {
            throw "App '$id': launch.appId '$value' is not available: $($_.Exception.Message)"
        }

        return [pscustomobject]@{
            Kind             = "appId"
            Value            = [string]$resolved.AppUserModelId
            Arguments        = @()
            ExecutablePath   = [string]$resolved.ExecutablePath
            Parameters       = [string]$resolved.Parameters
            Recovered        = $false
            OriginalKind     = "appId"
            OriginalValue    = $value
            CommandLine      = (Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind "appId" -Value ([string]$resolved.AppUserModelId) -Arguments @())
        }
    }

    if ($kind -ne "exe") {
        $null = Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind $kind -Value $value -Arguments $arguments
    }

    $packagePath = Get-DevWSWindowsAppsPackagePathInfo -Path $value

    if ($null -eq $packagePath) {
        return [pscustomobject]@{
            Kind             = "exe"
            Value            = $value
            Arguments        = $arguments
            ExecutablePath   = $value
            Recovered        = $false
            OriginalKind     = "exe"
            OriginalValue    = $value
            CommandLine      = (Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind "exe" -Value $value -Arguments $arguments)
        }
    }

    try {
        $record = Get-DevWSRegisteredPackageIdentity -PackageFamilyName $packagePath.PackageFamilyName
        $manifest = Get-DevWSPackageManifestApplications -PackageRecord $record
        $currentExecutable = Resolve-DevWSPackageChildPath -InstallLocation $record.InstallLocation -RelativePath $packagePath.RelativePath

        if (-not (Test-Path -LiteralPath $currentExecutable -PathType Leaf)) {
            throw "relative executable '$($packagePath.RelativePath)' no longer exists in the current package '$($record.PackageFullName)'"
        }

        if (-not $PreferExecutable -and $arguments.Count -eq 0) {
            $selection = Select-DevWSPackageManifestApplication `
                -Applications $manifest.Applications `
                -RelativeExecutable $packagePath.RelativePath `
                -AllowUnparameterizedFallback

            if ([string]$selection.Status -eq "ambiguous") {
                throw "the current package manifest has multiple matching application identities ($($selection.Reason))"
            }

            if ([string]$selection.Status -eq "resolved" -and
                [string]::IsNullOrWhiteSpace([string]$selection.Application.Parameters)) {
                $stableAppId = [string]$selection.Application.AppUserModelId

                return [pscustomobject]@{
                    Kind             = "appId"
                    Value            = $stableAppId
                    Arguments        = @()
                    ExecutablePath   = [string]$currentExecutable
                    Recovered        = $true
                    OriginalKind     = "exe"
                    OriginalValue    = $value
                    CommandLine      = (Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind "appId" -Value $stableAppId -Arguments @())
                }
            }
        }

        return [pscustomobject]@{
            Kind             = "exe"
            Value            = [string]$currentExecutable
            Arguments        = $arguments
            ExecutablePath   = [string]$currentExecutable
            Recovered        = ($currentExecutable -ine $value)
            OriginalKind     = "exe"
            OriginalValue    = $value
            CommandLine      = (Get-DevWSAppLaunchCommandLineForDefinition -Id $id -Kind "exe" -Value ([string]$currentExecutable) -Arguments $arguments)
        }
    }
    catch {
        throw "App '$id': saved packaged executable '$value' could not be resolved to the current package: $($_.Exception.Message). Set an explicit stable launch with 'ws set-launch $id appId <PackageFamilyName>!<ApplicationId>'."
    }
}

function Get-DevWSManagedWindowDefaultNewArguments {
    # Existing managed-window definitions may predate the automatic
    # newWindowArgs emitted by capture. A managed Firefox window cannot be
    # created by launching the executable normally (that only activates an
    # existing window), so use Firefox's supported new-window invocation as a
    # runtime default. The configuration is never rewritten here.
    param([Parameter(Mandatory)]$App)

    if ((Get-DevWSAppWindowHandling -Item $App) -ne "managedWindows") {
        return @()
    }

    $match = Get-DevWSProperty -Object $App -Name "match"

    if ([string]$match.kind -ieq "exe" -and [string]$match.value -ieq "firefox.exe") {
        return @("-new-window", "about:blank")
    }

    return @()
}

function Invoke-DevWSManagedWindowLaunchCommand {
    param(
        [Parameter(Mandatory)]
        $App,
        [AllowEmptyString()][string]$SetId = "",
        [AllowEmptyString()][string]$ItemId = "",
        [AllowEmptyString()][string]$WindowId = "",
        [AllowEmptyCollection()][long[]]$PreHwnds = @()
    )

    # Create one additional application window through the application's
    # supported command-line mechanism. The configured launch definition stays
    # the normal application start; newWindowArgs is used only for managed
    # child creation. Applications that cannot express new-window creation
    # remain fully supported for reuse of already-open windows.
    $newWindowArgs = @(Get-DevWSAppNewWindowArguments -Item $App)

    if ($newWindowArgs.Count -eq 0) {
        $newWindowArgs = @(Get-DevWSManagedWindowDefaultNewArguments -App $App)
    }

    if ($newWindowArgs.Count -eq 0) {
        Invoke-DevWSAppLaunchCommand -App $App
        return 0
    }

    $null = Get-DevWSAppLaunchCommandLine -App $App
    $target = Resolve-DevWSAppLaunchTarget -App $App -PreferExecutable

    if ([string]$target.Kind -eq "appId") {
        throw "App '$([string]$App.id)' uses an application-id launch and cannot receive new-window arguments. Configure an executable launch or open the missing window manually."
    }

    $value = [string]$target.Value
    $argumentString = (@($newWindowArgs | ForEach-Object { ConvertTo-DevWSWindowsArgument ([string]$_) }) -join " ")
    Start-Process -FilePath $value -ArgumentList $argumentString | Out-Null

    # A newly created application window has no durable title marker yet. If
    # exactly one matching window appeared, attach the scoped managed-window
    # identity property immediately so the next resolution is exact even for
    # a shared browser process with several otherwise identical windows.
    if ([string]::IsNullOrWhiteSpace($SetId) -or
        [string]::IsNullOrWhiteSpace($ItemId) -or
        [string]::IsNullOrWhiteSpace($WindowId) -or
        $null -eq (Get-Command Get-DevWSAppWindowCandidates -ErrorAction SilentlyContinue)) {
        return 0
    }

    $preSet = [System.Collections.Generic.HashSet[long]]::new()
    foreach ($entry in @($PreHwnds)) { [void]$preSet.Add([long]$entry) }
    $deadline = (Get-Date).AddSeconds(8)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200

        $newWindows = @(
            Get-DevWSAppWindowCandidates |
                Where-Object {
                    -not $preSet.Contains([long]$_.hwnd) -and
                    [bool]$_.visible -and
                    (Test-DevWSAppWindowMatch -Candidate $_ -Match $App.match)
                }
        )

        if ($newWindows.Count -eq 1) {
            try {
                $null = Set-DevWSManagedWindowIdentity `
                    -Hwnd ([long]$newWindows[0].hwnd) `
                    -SetId $SetId `
                    -ItemId $ItemId `
                    -WindowId $WindowId

                return [long]$newWindows[0].hwnd
            }
            catch {
                return 0
            }
        }

        if ($newWindows.Count -gt 1) {
            return 0
        }
    }

    return 0
}

function Invoke-DevWSAppLaunchCommand {
    param(
        [Parameter(Mandatory)]
        $App
    )

    # One controlled launch invocation. Resolution validates the definition
    # first (including unsupported kinds, appId arguments and packaged launch
    # identities) before any process starts. Exact-window acquisition is the
    # caller's job.
    $target = Resolve-DevWSAppLaunchTarget -App $App

    if ([string]$target.Kind -eq "appId") {
        Start-Process `
            -FilePath "explorer.exe" `
            -ArgumentList ('"shell:AppsFolder\{0}"' -f [string]$target.Value) | Out-Null

        return
    }

    $value     = [string]$target.Value
    $arguments = @($target.Arguments)

    if ($arguments.Count -eq 0) {
        Start-Process -FilePath $value | Out-Null
        return
    }

    $argumentString = (@($arguments | ForEach-Object { ConvertTo-DevWSWindowsArgument ([string]$_) }) -join " ")
    Start-Process -FilePath $value -ArgumentList $argumentString | Out-Null
}
