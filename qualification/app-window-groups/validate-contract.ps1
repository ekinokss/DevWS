# Contract artifact validation only. This does NOT execute or qualify new DevWS behavior.
param([string]$Root = (Split-Path -Parent $MyInvocation.MyCommand.Path))
$ErrorActionPreference = "Stop"
$path = Join-Path $Root "contract-v1.json"
$contract = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 20
if ($contract.schema -cne "devws.app-window-group.contract-v1") { throw "Wrong contract schema" }
if ($contract.status -cne "proposed-not-implemented") { throw "Unexpected implementation status" }
$scenarios = @($contract.suite)
if ($scenarios.Count -lt 25) { throw "Too few contract scenarios: $($scenarios.Count)" }
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($s in $scenarios) {
    if ([string]::IsNullOrWhiteSpace([string]$s.id) -or
        [string]::IsNullOrWhiteSpace([string]$s.area) -or
        [string]::IsNullOrWhiteSpace([string]$s.case) -or
        [string]::IsNullOrWhiteSpace([string]$s.expected)) {
        throw "Missing required scenario field"
    }
    if (-not $seen.Add([string]$s.id)) { throw "Duplicate scenario ID: $($s.id)" }
}
$required = @("compatibility", "validation", "group", "launch", "capture", "focus", "ui", "desktop-preview", "hotkey", "regression")
foreach ($area in $required) {
    if (@($scenarios | Where-Object { $_.area -ceq $area }).Count -eq 0) {
        throw "Missing required coverage area: $area"
    }
}
Write-Output "CONTRACT MATRIX PASS: $($scenarios.Count) unique scenarios spanning $($required.Count) required areas."
Write-Output "WARNING: Design-vector validation ONLY; runtime launch/focus multi-window integration and desktop capture NOT IMPLEMENTED / NOT TESTED."
