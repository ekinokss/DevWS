# Read-only legacy contract smoke. No installed DevWS, OS windows or config are touched.
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
. (Join-Path $repo "src\lib\devws-app-window.ps1")
$match = [pscustomobject]@{kind="exe";value="firefox.exe"}
function New-Probe([long]$hwnd,[bool]$visible=$true,[string]$ownerKey="") {
    [pscustomobject]@{
        hwnd=$hwnd
        pid=[uint32]20240
        processName="firefox.exe"
        processPath="C:\Program Files\Mozilla Firefox\firefox.exe"
        visible=$visible
        ownerKey=$ownerKey
        ownerError=$null
        class="MozillaWindowClass"
        title="Synthetic Firefox window"
    }
}
$two = @((New-Probe 101),(New-Probe 102))
foreach($mode in @("dedicated","shared")) {
    $result = Resolve-DevWSAppWindowSelection -Probed $two -SetId "main" -ItemId "firefox" -Match $match -Mode $mode
    if($result.Status -cne "ambiguous") { throw "Legacy $mode with two matches must refuse ambiguity; got $($result.Status)" }
    Write-Output "PASS legacy $mode two matching unowned Firefox windows => ambiguous"
}
$one = @((New-Probe 101))
$dedicated = Resolve-DevWSAppWindowSelection -Probed $one -SetId "main" -ItemId "firefox" -Match $match -Mode dedicated
$shared = Resolve-DevWSAppWindowSelection -Probed $one -SetId "main" -ItemId "firefox" -Match $match -Mode shared
if ($dedicated.Status -cne "adopt" -or $shared.Status -cne "resolved") {
    throw "Legacy single-match contract changed"
}
Write-Output "PASS legacy one matching Firefox window => dedicated adopt / shared resolved"
$hidden = Resolve-DevWSAppWindowSelection -Probed @((New-Probe 101 $false)) -SetId "main" -ItemId "firefox" -Match $match -Mode shared
if ($hidden.Status -cne "missing") { throw "Legacy invisible window must be ineligible" }
Write-Output "PASS invisible helper excluded"
$owned = Resolve-DevWSAppWindowSelection -Probed @((New-Probe 101 $true "main/firefox"),(New-Probe 102)) -SetId "main" -ItemId "firefox" -Match $match -Mode dedicated
if ($owned.Status -cne "resolved" -or [long]$owned.Hwnd -ne 101) { throw "Existing dedicated owner must beat unowned match" }
Write-Output "PASS exact owner retained when unowned other matching window exists"
Write-Output "LEGACY SMOKE PASS. External-session configuration, classification, status/capture and launch/focus are covered by tests\run-tests.ps1 -Group window-groups,window-group-integration,window-group-lifecycle."
