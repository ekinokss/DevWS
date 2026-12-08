# HWND-based window operations.
#
# High-frequency operations (existence, process name, restore+move, rectangle
# capture, exact-title lookup) are implemented in-process with user32 P/Invoke,
# so no AutoHotkey helper process is spawned for them. The two retained
# helper-backed operations are focus (window-helper.ahk `focus-hwnd`) and
# close/reset (reset-window.ahk `close-hwnd`). Every operation targets a
# validated top-level HWND directly, so no visible top-level title transition
# is needed.
#
# The user32 declaration is tracked once in src\native\devws-window-ops.cs.
# Repository execution compiles every tracked native source once per process
# through src\lib\devws-native.ps1; installed execution byte-loads the
# installer-generated app\native\DevWS.Native.dll and never compiles.

function Initialize-DevWSWindowOpsNative {
    # Guarded subsystem access to the shared native runtime. Window operations
    # are deliberately independent of the app libraries; the shared loader
    # still brings up every native type in one assembly.
    if ($null -ne ([System.Management.Automation.PSTypeName]'DevWSWindowOpsNative').Type) {
        return
    }

    Initialize-DevWSNativeRuntime
}

function Get-DevWSWindowProcessId {
    # Exact single-HWND lookup; never a global process snapshot.
    param([Parameter(Mandatory)][long]$Hwnd)

    if ($Hwnd -le 0) {
        return 0
    }

    Initialize-DevWSWindowOpsNative
    $procId = [uint32]0
    [void][DevWSWindowOpsNative]::GetWindowThreadProcessId([IntPtr]$Hwnd, [ref]$procId)
    return [int]$procId
}

function Get-DevWSProcessNameById {
    # Single-process .NET lookup; returns $null when the process is gone or
    # cannot be inspected. Never uses CIM or a global process snapshot.
    param([Parameter(Mandatory)][int]$ProcessId)

    if ($ProcessId -le 0) {
        return $null
    }

    $process = $null

    try {
        $process = [System.Diagnostics.Process]::GetProcessById($ProcessId)
        return [string]$process.ProcessName
    }
    catch {
        return $null
    }
    finally {
        if ($null -ne $process) {
            $process.Dispose()
        }
    }
}

function Test-DevWSWindowHwnd {
    param([Parameter(Mandatory)][long]$Hwnd)

    if ($Hwnd -le 0) {
        return $false
    }

    Initialize-DevWSWindowOpsNative
    return [bool][DevWSWindowOpsNative]::IsWindow([IntPtr]$Hwnd)
}

function Get-DevWSWindowHwndProcessName {
    param([Parameter(Mandatory)][long]$Hwnd)

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $null
    }

    $procId = Get-DevWSWindowProcessId -Hwnd $Hwnd

    if ($procId -le 0) {
        return $null
    }

    return Get-DevWSProcessNameById -ProcessId $procId
}

function Get-DevWSWindowProcessIdentity {
    param([Parameter(Mandatory)][long]$Hwnd)

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $null
    }

    $procId = Get-DevWSWindowProcessId -Hwnd $Hwnd

    if ($procId -le 0) {
        return $null
    }

    try {
        $process = [System.Diagnostics.Process]::GetProcessById($procId)

        try {
            return [pscustomobject]@{
                ProcessId          = [int]$procId
                ProcessStartTimeUtc = $process.StartTime.ToUniversalTime().ToString("o")
            }
        }
        finally {
            $process.Dispose()
        }
    }
    catch {
        return $null
    }
}

function Test-DevWSWindowProcessIdentity {
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [Parameter(Mandatory)][int]$ProcessId,
        [AllowEmptyString()][string]$ProcessStartTimeUtc
    )

    if ($ProcessId -le 0 -or [string]::IsNullOrWhiteSpace($ProcessStartTimeUtc)) {
        return $false
    }

    $identity = Get-DevWSWindowProcessIdentity -Hwnd $Hwnd

    if ($null -eq $identity) {
        return $false
    }

    if ([int]$identity.ProcessId -ne [int]$ProcessId) {
        return $false
    }

    $expected = [DateTimeOffset]::MinValue
    $actual   = [DateTimeOffset]::MinValue

    if (-not [DateTimeOffset]::TryParse($ProcessStartTimeUtc, [ref]$expected) -or
        -not [DateTimeOffset]::TryParse([string]$identity.ProcessStartTimeUtc, [ref]$actual)) {
        return $false
    }

    return ([Math]::Abs(($expected - $actual).TotalSeconds) -lt 1)
}

function Restore-DevWSWindowHwnd {
    # WinRestore-equivalent for the move path: only minimized or maximized
    # targets are restored; normal windows are never touched and restoring
    # does not change the z-order.
    param([Parameter(Mandatory)][long]$Hwnd)

    Initialize-DevWSWindowOpsNative
    $ptr = [IntPtr]$Hwnd

    if ([DevWSWindowOpsNative]::IsIconic($ptr) -or [DevWSWindowOpsNative]::IsZoomed($ptr)) {
        [void][DevWSWindowOpsNative]::ShowWindow($ptr, [DevWSWindowOpsNative]::SW_RESTORE)
    }
}

function Set-DevWSWindowHwndPos {
    # Exact-HWND outer-rectangle placement: no z-order change, no activation.
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [Parameter(Mandatory)][int]$X,
        [Parameter(Mandatory)][int]$Y,
        [Parameter(Mandatory)][int]$Width,
        [Parameter(Mandatory)][int]$Height,
        [uint32]$Flags = 0
    )

    Initialize-DevWSWindowOpsNative
    $effectiveFlags = [uint32]([DevWSWindowOpsNative]::SWP_NOZORDER -bor [DevWSWindowOpsNative]::SWP_NOACTIVATE)

    if ($Flags -ne 0) {
        $effectiveFlags = [uint32]($effectiveFlags -bor $Flags)
    }

    $moved = [DevWSWindowOpsNative]::SetWindowPos([IntPtr]$Hwnd, [IntPtr]::Zero, $X, $Y, $Width, $Height, $effectiveFlags)

    if (-not $moved) {
        $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPos failed for HWND $Hwnd (Win32 error $code)."
    }
}

function Move-DevWSWindowHwnd {
    # Windows Terminal (and some XAML applications) constrain a combined
    # position+size SetWindowPos when the requested outer rectangle crosses a
    # monitor edge: the application can answer with a much larger minimum size
    # (observed live as a two-monitor-tall terminal). A plain Win32 window
    # accepts the same rectangle, so the correction is to separate the phases:
    #
    #   1. move to a safe anchor while preserving the current size;
    #   2. resize at that anchor;
    #   3. move to the requested position while preserving the size.
    #
    # The final rectangle is then observed until it is stable. A successful
    # SetWindowPos call alone is not accepted as proof: application-driven
    # resizing and Windows Terminal state restoration can still change it.
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [Parameter(Mandatory)]$Layout,
        [string]$Context = "window"
    )

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        throw "Could not position $Context by HWND $Hwnd (window does not exist)."
    }

    $x = [int]$Layout.x
    $y = [int]$Layout.y
    $w = [int]$Layout.w
    $h = [int]$Layout.h

    if ($w -le 0 -or $h -le 0) {
        throw "Could not position $Context by HWND $Hwnd (invalid geometry)."
    }

    $flagsNoSize = [uint32]0x0001
    $flagsNoMove = [uint32]0x0002
    $tolerance = 1
    $lastRect = $null
    $originalRect = Get-DevWSWindowHwndRectRaw -Hwnd $Hwnd

    Restore-DevWSWindowHwnd -Hwnd $Hwnd

    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            # The anchor is the primary desktop origin. It is guaranteed to be
            # a normal, non-edge position for the resize phase.
            Set-DevWSWindowHwndPos -Hwnd $Hwnd -X 0 -Y 0 -Width 0 -Height 0 -Flags $flagsNoSize
            Set-DevWSWindowHwndPos -Hwnd $Hwnd -X 0 -Y 0 -Width $w -Height $h -Flags $flagsNoMove
            Set-DevWSWindowHwndPos -Hwnd $Hwnd -X $x -Y $y -Width 0 -Height 0 -Flags $flagsNoSize
        }
        catch {
            throw "Could not position $Context by HWND $Hwnd ($($_.Exception.Message))."
        }

        $stable = 0

        for ($sample = 0; $sample -lt 16; $sample++) {
            Start-Sleep -Milliseconds 100
            $rect = Get-DevWSWindowHwndRectRaw -Hwnd $Hwnd

            if ($null -eq $rect) {
                $stable = 0
                continue
            }

            $lastRect = $rect
            $matches = (
                [Math]::Abs([int]$rect.x - $x) -le $tolerance -and
                [Math]::Abs([int]$rect.y - $y) -le $tolerance -and
                [Math]::Abs([int]$rect.w - $w) -le $tolerance -and
                [Math]::Abs([int]$rect.h - $h) -le $tolerance
            )

            if ($matches) {
                $stable++

                if ($stable -ge 3) {
                    return
                }
            }
            else {
                $stable = 0
            }
        }

        Restore-DevWSWindowHwnd -Hwnd $Hwnd
    }

    $actual = if ($null -ne $lastRect) {
        "x=$([int]$lastRect.x) y=$([int]$lastRect.y) w=$([int]$lastRect.w) h=$([int]$lastRect.h)"
    }
    else {
        "unavailable"
    }

    if ($null -ne $originalRect) {
        try {
            Set-DevWSWindowHwndPos `
                -Hwnd $Hwnd `
                -X ([int]$originalRect.x) `
                -Y ([int]$originalRect.y) `
                -Width ([int]$originalRect.w) `
                -Height ([int]$originalRect.h)
        }
        catch { }
    }

    throw "Could not settle $Context by HWND $Hwnd at x=$x y=$y w=$w h=$h (final $actual)."
}

function Find-DevWSVisibleWindowHwndByExactTitle {
    # Native exact-title top-level lookup used by the temporary locator tab.
    # Returns 0 when the title does not resolve to a visible window. The
    # visibility check preserves the former AHK WinExist semantics: hidden
    # helper windows are not valid locator targets. Locator titles are
    # GUID-unique, so a single exact match is expected.
    param([Parameter(Mandatory)][string]$Title)

    Initialize-DevWSWindowOpsNative

    $hwnd = [DevWSWindowOpsNative]::FindWindowByExactTitle($Title)

    if ($hwnd -eq [IntPtr]::Zero) {
        return 0
    }

    if (-not [DevWSWindowOpsNative]::IsWindowVisible($hwnd)) {
        return 0
    }

    return [long]$hwnd
}

function Get-DevWSWindowHwndRectRaw {
    # Geometry-only rectangle for placement verification. Unlike
    # Get-DevWSWindowHwndRect (a capture API that deliberately rejects hidden,
    # minimized and off-screen windows), this reads the current outer rectangle
    # for any live top-level window so a placement can be observed even while
    # the application is temporarily hidden during a state transition.
    param([Parameter(Mandatory)][long]$Hwnd)

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $null
    }

    Initialize-DevWSWindowOpsNative
    $rect = New-Object 'DevWSWindowOpsNative+RECT'

    if (-not [DevWSWindowOpsNative]::GetWindowRect([IntPtr]$Hwnd, [ref]$rect)) {
        return $null
    }

    $x = $rect.Left
    $y = $rect.Top
    $w = $rect.Right - $rect.Left
    $h = $rect.Bottom - $rect.Top

    if ($w -le 0 -or $h -le 0) {
        return $null
    }

    return [pscustomobject]@{
        Valid = $true
        x     = $x
        y     = $y
        w     = $w
        h     = $h
    }
}

function Get-DevWSWindowHwndRect {
    # Native rectangle capture. Mirrors the former AHK rectangle-capture
    # semantics: a missing, hidden, minimized, or invalid-geometry window
    # returns $null.
    param([Parameter(Mandatory)][long]$Hwnd)

    if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
        return $null
    }

    Initialize-DevWSWindowOpsNative

    $handle = [IntPtr]$Hwnd

    if (-not [DevWSWindowOpsNative]::IsWindowVisible($handle)) {
        return $null
    }

    if ([DevWSWindowOpsNative]::IsIconic($handle)) {
        return $null
    }

    $rect = New-Object 'DevWSWindowOpsNative+RECT'

    if (-not [DevWSWindowOpsNative]::GetWindowRect($handle, [ref]$rect)) {
        return $null
    }

    $x = $rect.Left
    $y = $rect.Top
    $w = $rect.Right - $rect.Left
    $h = $rect.Bottom - $rect.Top

    if ($x -le -30000 -or $y -le -30000 -or $w -le 0 -or $h -le 0) {
        return $null
    }

    return [pscustomobject]@{
        Valid = $true
        x     = $x
        y     = $y
        w     = $w
        h     = $h
    }
}

function Focus-DevWSWindowHwnd {
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [string]$Context = "window"
    )

    $result = Invoke-DevWSWindowHelper -Arguments @("focus-hwnd", [string]$Hwnd)

    if ($result.ExitCode -ne 0) {
        throw "Could not focus $Context by HWND $Hwnd (exit code $($result.ExitCode))."
    }
}

function Close-DevWSWindowHwnd {
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [string]$Context = "window"
    )

    $result = Invoke-DevWSResetWindowHelper -Arguments @("close-hwnd", [string]$Hwnd)

    if ($result.ExitCode -ne 0) {
        throw "Could not close $Context (HWND $Hwnd); exit code $($result.ExitCode)."
    }
}

function Wait-DevWSWindowHwndGone {
    param(
        [Parameter(Mandatory)][long]$Hwnd,
        [int]$TimeoutSeconds = 10
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        if (-not (Test-DevWSWindowHwnd -Hwnd $Hwnd)) {
            return $true
        }

        Start-Sleep -Milliseconds 200
    }

    return $false
}
