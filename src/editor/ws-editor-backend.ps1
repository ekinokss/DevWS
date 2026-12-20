# DevWS v0.4 P7 editor backend.
#
# Normal-integrity, stdin/stdout JSON Lines protocol host. This file deliberately
# loads only the approved DevWS libraries plus the local projection helper. It
# writes configuration only through explicit save/set-admin/shortcuts operations
# and never touches worker/broker/coordinator state or live windows.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Protocol = 'devws-editor/1'
$script:BackendVersion = '0.4.0-p7'
$script:MaxRequestBytes = 4194304
$script:MaxResponseBytes = 16777216
$script:MaxJsonDepth = 32
$script:MaxConfigBytes = 4194304
$script:SupportedOps = @('hello', 'inspect', 'read-config', 'project', 'validate', 'preview', 'convert', 'save', 'set-admin', 'item-admin', 'app-settings', 'profile-admin', 'shortcuts', 'reload-hotkeys', 'shutdown')
$script:UnsupportedOps = @()

[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding

$editorRoot = $PSScriptRoot
$libRoot = Join-Path (Split-Path $editorRoot -Parent) 'lib'

foreach ($library in @(
    'devws-paths.ps1',
    'devws-config.ps1',
    'devws-native.ps1',
    'devws-monitor.ps1',
    'devws-relative-layout.ps1',
    'devws-layout-profile.ps1',
    'devws-mutation.ps1',
    'devws-bindings.ps1'
)) {
    $libraryPath = Join-Path $libRoot $library

    if (-not (Test-Path -LiteralPath $libraryPath -PathType Leaf)) {
        throw "Required editor backend library is missing: $libraryPath"
    }

    . $libraryPath
}

. (Join-Path $editorRoot 'editor-projection.ps1')

$script:Stdin = [Console]::OpenStandardInput()
$script:ReadChunk = [byte[]]::new(65536)
$script:ReadChunkOffset = 0
$script:ReadChunkCount = 0
$script:SeenRequestIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

function New-EditorError {
    param(
        [Parameter(Mandatory)][string]$Code,
        [Parameter(Mandatory)][string]$Message,
        [bool]$Retryable = $false,
        $Details = $null
    )

    $errorObject = [ordered]@{
        code      = $Code
        message   = $Message
        retryable = $Retryable
    }

    if ($null -ne $Details) {
        $errorObject['details'] = $Details
    }

    return [pscustomobject]$errorObject
}

function Write-EditorResponse {
    param(
        $Id,
        $Op,
        [bool]$Ok,
        $Result = $null,
        [object[]]$Warnings = @(),
        $ErrorObject = $null
    )

    $response = [ordered]@{
        protocol = $script:Protocol
        id       = $Id
        ok       = $Ok
        op       = $Op
        result   = $Result
        warnings = @($Warnings)
        error    = $ErrorObject
    }

    $json = $response | ConvertTo-Json -Compress -Depth $script:MaxJsonDepth
    $byteCount = [System.Text.Encoding]::UTF8.GetByteCount($json)

    if ($byteCount -gt $script:MaxResponseBytes) {
        $fallback = [ordered]@{
            protocol = $script:Protocol
            id       = $Id
            ok       = $false
            op       = $Op
            result   = $null
            warnings = @()
            error    = New-EditorError -Code 'response-too-large' -Message "The response exceeded $($script:MaxResponseBytes) bytes." -Details ([ordered]@{ byteCount = $byteCount })
        }
        $json = $fallback | ConvertTo-Json -Compress -Depth 8
    }

    [Console]::Out.WriteLine($json)
    [Console]::Out.Flush()
}

function Read-EditorRequestLine {
    # Byte-bounded chunked line reader. The 4 MiB cap is enforced before a line
    # can be accumulated past the limit, and chunks keep maximum-size requests
    # well inside the protocol read-timeout budget.
    $line = [System.IO.MemoryStream]::new()
    $sawAny = $false

    while ($true) {
        if ($script:ReadChunkOffset -ge $script:ReadChunkCount) {
            $script:ReadChunkCount = $script:Stdin.Read($script:ReadChunk, 0, $script:ReadChunk.Length)
            $script:ReadChunkOffset = 0

            if ($script:ReadChunkCount -le 0) {
                if (-not $sawAny -and $line.Length -eq 0) {
                    $line.Dispose()
                    return $null
                }

                break
            }
        }

        $available = $script:ReadChunkCount - $script:ReadChunkOffset
        $newlineIndex = [System.Array]::IndexOf($script:ReadChunk, [byte]10, $script:ReadChunkOffset, $available)

        if ($newlineIndex -ge 0) {
            $take = $newlineIndex - $script:ReadChunkOffset
            $contentLength = $line.Length + $take

            # A CR immediately before LF is a line terminator, not content. The
            # CR may be in this chunk or at the end of the previous chunk.
            if ($take -gt 0) {
                if ($script:ReadChunk[$newlineIndex - 1] -eq 13) {
                    $contentLength--
                }
            }
            elseif ($line.Length -gt 0 -and $line.GetBuffer()[$line.Length - 1] -eq 13) {
                $contentLength--
            }

            if ($contentLength -gt $script:MaxRequestBytes) {
                $line.Dispose()
                return [pscustomobject]@{ TooLarge = $true; InvalidUtf8 = $false; Line = $null }
            }

            if ($take -gt 0) {
                $line.Write($script:ReadChunk, $script:ReadChunkOffset, $take)
            }

            $script:ReadChunkOffset = $newlineIndex + 1
            $sawAny = $true
            break
        }

        $take = $available
        $contentTake = $take

        # Allow one trailing CR to span a chunk boundary before its LF.
        if ($take -gt 0 -and $script:ReadChunk[$script:ReadChunkOffset + $take - 1] -eq 13) {
            $contentTake = $take - 1
        }

        if ($line.Length + $contentTake -gt $script:MaxRequestBytes) {
            $line.Dispose()
            return [pscustomobject]@{ TooLarge = $true; InvalidUtf8 = $false; Line = $null }
        }

        if ($take -gt 0) {
            $line.Write($script:ReadChunk, $script:ReadChunkOffset, $take)
        }

        $script:ReadChunkOffset = $script:ReadChunkCount
        $sawAny = $true
    }

    if ($line.Length -gt 0 -and $line.GetBuffer()[$line.Length - 1] -eq 13) {
        $line.SetLength($line.Length - 1)
    }

    $bytes = $line.ToArray()
    $line.Dispose()

    try {
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    }
    catch {
        return [pscustomobject]@{ TooLarge = $false; InvalidUtf8 = $true; Line = $null }
    }

    return [pscustomobject]@{ TooLarge = $false; InvalidUtf8 = $false; Line = $text }
}

function Test-EditorEnvelope {
    param($Request)

    if ($null -eq $Request -or $Request -isnot [System.Management.Automation.PSCustomObject]) {
        return New-EditorError -Code 'request-invalid' -Message 'The request must be a JSON object.'
    }

    $names = @($Request.PSObject.Properties.Name)
    $allowed = @('protocol', 'id', 'op', 'params')
    $unknown = @($names | Where-Object { $_ -notin $allowed })

    if ($unknown.Count -gt 0) {
        return New-EditorError -Code 'request-invalid' -Message "Unknown request field(s): $($unknown -join ', ')."
    }

    foreach ($required in $allowed) {
        if ($names -notcontains $required) {
            return New-EditorError -Code 'request-invalid' -Message "Missing request field '$required'."
        }
    }

    if ($Request.protocol -isnot [string] -or $Request.protocol -cne $script:Protocol) {
        return New-EditorError -Code 'protocol-version-unsupported' -Message "Unsupported protocol '$($Request.protocol)'; expected '$($script:Protocol)'."
    }

    if ($Request.id -isnot [string] -or $Request.id -notmatch '^[A-Za-z0-9._-]{1,64}$') {
        return New-EditorError -Code 'request-invalid' -Message "Request 'id' must be 1-64 characters from [A-Za-z0-9._-]."
    }

    if ($Request.op -isnot [string] -or [string]::IsNullOrWhiteSpace($Request.op)) {
        return New-EditorError -Code 'request-invalid' -Message "Request 'op' must be a non-empty string."
    }

    if ($null -eq $Request.params -or $Request.params -isnot [System.Management.Automation.PSCustomObject]) {
        return New-EditorError -Code 'request-invalid' -Message "Request 'params' must be a JSON object."
    }

    return $null
}

function Test-EditorParams {
    param(
        [string]$Op,
        $Params
    )

    $names = @($Params.PSObject.Properties | ForEach-Object { [string]$_.Name })

    if ($Op -in @('hello', 'inspect', 'shutdown', 'reload-hotkeys')) {
        if ($names.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Operation '$Op' does not accept parameters."
        }
        return $null
    }

    if ($Op -eq 'read-config') {
        $unknown = @($names | Where-Object { $_ -ne 'expectedSha256' })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown read-config parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'expectedSha256') {
            return New-EditorError -Code 'request-invalid' -Message "read-config requires 'expectedSha256'."
        }
        if ($Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "read-config 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        return $null
    }

    if ($Op -eq 'project') {
        $unknown = @($names | Where-Object { $_ -ne 'setId' })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown project parameter(s): $($unknown -join ', ')."
        }
        if ($names -contains 'setId' -and ($Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId))) {
            return New-EditorError -Code 'request-invalid' -Message "project 'setId' must be a non-empty string when supplied."
        }
        return $null
    }

    if ($Op -eq 'preview') {
        $unknown = @($names | Where-Object { $_ -notin @('draft', 'baseSha256', 'setId', 'baseTopologyFingerprint') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown preview parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'draft' -or $Params.draft -isnot [System.Management.Automation.PSCustomObject]) {
            return New-EditorError -Code 'request-invalid' -Message "preview requires a 'draft' JSON object."
        }
        if ($names -notcontains 'baseSha256' -or $Params.baseSha256 -isnot [string] -or $Params.baseSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "preview 'baseSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($names -contains 'setId' -and ($Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId))) {
            return New-EditorError -Code 'request-invalid' -Message "preview 'setId' must be a non-empty string when supplied."
        }
        if ($names -contains 'baseTopologyFingerprint' -and ($Params.baseTopologyFingerprint -isnot [string] -or $Params.baseTopologyFingerprint -notmatch '^[0-9A-Fa-f]{64}$')) {
            return New-EditorError -Code 'request-invalid' -Message "preview 'baseTopologyFingerprint' must be 64 hexadecimal characters."
        }

        $draftBytes = [System.Text.Encoding]::UTF8.GetByteCount(($Params.draft | ConvertTo-Json -Compress -Depth $script:MaxJsonDepth))
        if ($draftBytes -gt $script:MaxConfigBytes) {
            return New-EditorError -Code 'request-invalid' -Message "The preview draft is $draftBytes bytes; the limit is $($script:MaxConfigBytes) bytes." -Details ([ordered]@{ sizeBytes = $draftBytes })
        }

        return $null
    }

    if ($Op -eq 'save') {
        $unknown = @($names | Where-Object { $_ -notin @('draft', 'baseSha256', 'setId', 'topologyFingerprint', 'confirm', 'reviewToken') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown save parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'draft' -or $Params.draft -isnot [System.Management.Automation.PSCustomObject]) {
            return New-EditorError -Code 'request-invalid' -Message "save requires a 'draft' JSON object."
        }
        if ($names -notcontains 'baseSha256' -or $Params.baseSha256 -isnot [string] -or $Params.baseSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "save 'baseSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($names -contains 'setId' -and ($Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId))) {
            return New-EditorError -Code 'request-invalid' -Message "save 'setId' must be a non-empty string when supplied."
        }
        if ($names -contains 'topologyFingerprint' -and ($Params.topologyFingerprint -isnot [string] -or $Params.topologyFingerprint -notmatch '^[0-9A-Fa-f]{64}$')) {
            return New-EditorError -Code 'request-invalid' -Message "save 'topologyFingerprint' must be 64 hexadecimal characters."
        }
        if ($names -notcontains 'confirm' -or $Params.confirm -isnot [bool] -or -not [bool]$Params.confirm) {
            return New-EditorError -Code 'request-invalid' -Message "save requires 'confirm' to be exactly true."
        }
        if ($names -contains 'reviewToken' -and $null -ne $Params.reviewToken -and
            ($Params.reviewToken -isnot [string] -or $Params.reviewToken -notmatch '^[0-9a-f]{64}$')) {
            return New-EditorError -Code 'request-invalid' -Message "save 'reviewToken' must be null or 64 lowercase hexadecimal characters."
        }

        $draftBytes = [System.Text.Encoding]::UTF8.GetByteCount(($Params.draft | ConvertTo-Json -Compress -Depth $script:MaxJsonDepth))
        if ($draftBytes -gt $script:MaxConfigBytes) {
            return New-EditorError -Code 'request-invalid' -Message "The save draft is $draftBytes bytes; the limit is $($script:MaxConfigBytes) bytes." -Details ([ordered]@{ sizeBytes = $draftBytes })
        }

        return $null
    }

    if ($Op -eq 'validate') {
        $unknown = @($names | Where-Object { $_ -ne 'draft' })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown validate parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'draft' -or $Params.draft -isnot [System.Management.Automation.PSCustomObject]) {
            return New-EditorError -Code 'request-invalid' -Message "validate requires a 'draft' JSON object."
        }

        $draftBytes = [System.Text.Encoding]::UTF8.GetByteCount(($Params.draft | ConvertTo-Json -Compress -Depth $script:MaxJsonDepth))
        if ($draftBytes -gt $script:MaxConfigBytes) {
            return New-EditorError -Code 'request-invalid' -Message "The validate draft is $draftBytes bytes; the limit is $($script:MaxConfigBytes) bytes." -Details ([ordered]@{ sizeBytes = $draftBytes })
        }

        return $null
    }

    if ($Op -eq 'convert') {
        $unknown = @($names | Where-Object { $_ -notin @('rect', 'anchor', 'selectAnchor', 'basis', 'topologyFingerprint') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown convert parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'rect' -or $Params.rect -isnot [System.Management.Automation.PSCustomObject]) {
            return New-EditorError -Code 'request-invalid' -Message "convert requires a 'rect' JSON object."
        }

        $hasAnchor = $names -contains 'anchor'
        $hasSelectAnchor = $names -contains 'selectAnchor'

        if ($hasAnchor -eq $hasSelectAnchor) {
            return New-EditorError -Code 'request-invalid' -Message "convert requires exactly one of 'anchor' or 'selectAnchor'."
        }

        if ($hasAnchor) {
            if ($Params.anchor -isnot [System.Management.Automation.PSCustomObject]) {
                return New-EditorError -Code 'request-invalid' -Message "convert 'anchor' must be a JSON object with 'identity' and optional 'instance'."
            }
            $anchorNames = @($Params.anchor.PSObject.Properties.Name)
            $unknownAnchor = @($anchorNames | Where-Object { $_ -notin @('identity', 'instance') })
            if ($unknownAnchor.Count -gt 0) {
                return New-EditorError -Code 'request-invalid' -Message "Unknown convert anchor field(s): $($unknownAnchor -join ', ')."
            }
            if ($anchorNames -notcontains 'identity' -or $Params.anchor.identity -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.anchor.identity)) {
                return New-EditorError -Code 'request-invalid' -Message "convert 'anchor.identity' must be a non-empty string."
            }
            if ($anchorNames -contains 'instance' -and ($Params.anchor.instance -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.anchor.instance))) {
                return New-EditorError -Code 'request-invalid' -Message "convert 'anchor.instance' must be a non-empty string when supplied."
            }
        }
        elseif ($Params.selectAnchor -isnot [bool] -or -not [bool]$Params.selectAnchor) {
            return New-EditorError -Code 'request-invalid' -Message "convert 'selectAnchor' must be true when 'anchor' is omitted."
        }

        if ($names -notcontains 'basis' -or $Params.basis -isnot [string] -or $Params.basis -notin @('workArea', 'monitor')) {
            return New-EditorError -Code 'request-invalid' -Message "convert 'basis' must be 'workArea' or 'monitor'."
        }

        if ($names -contains 'topologyFingerprint' -and ($Params.topologyFingerprint -isnot [string] -or $Params.topologyFingerprint -notmatch '^[0-9A-Fa-f]{64}$')) {
            return New-EditorError -Code 'request-invalid' -Message "convert 'topologyFingerprint' must be 64 hexadecimal characters."
        }

        return $null
    }

    if ($Op -eq 'profile-admin') {
        $unknown = @($names | Where-Object { $_ -notin @('action', 'setId', 'profileId', 'newId', 'itemId', 'rect', 'expectedSha256') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown profile-admin parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'action' -or $Params.action -isnot [string] -or $Params.action -notin @('list', 'rename', 'remove', 'associate', 'set-entry', 'remove-entry', 'set-fallback')) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin 'action' must be list, rename, remove, associate, set-entry, remove-entry or set-fallback."
        }
        if ($names -notcontains 'setId' -or $Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId)) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin requires a non-empty 'setId'."
        }
        if ($names -notcontains 'expectedSha256' -or $Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($Params.action -ne 'list' -and ($names -notcontains 'profileId' -or $Params.profileId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.profileId))) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin '$($Params.action)' requires a non-empty 'profileId'."
        }
        if ($Params.action -eq 'rename' -and ($names -notcontains 'newId' -or $Params.newId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.newId))) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin 'rename' requires a non-empty 'newId'."
        }
        if ($Params.action -in @('set-entry', 'remove-entry', 'set-fallback') -and ($names -notcontains 'itemId' -or $Params.itemId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.itemId))) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin '$($Params.action)' requires a non-empty 'itemId'."
        }
        if ($Params.action -in @('set-entry', 'set-fallback') -and ($names -notcontains 'rect' -or $Params.rect -isnot [System.Management.Automation.PSCustomObject])) {
            return New-EditorError -Code 'request-invalid' -Message "profile-admin '$($Params.action)' requires a 'rect' object."
        }
        return $null
    }

    if ($Op -eq 'app-settings') {
        $unknown = @($names | Where-Object { $_ -notin @('setId', 'itemId', 'launchKind', 'launchValue', 'launchArgs', 'matchKind', 'matchValue', 'instanceMode', 'windowHandling', 'managedWindowAssignment', 'expectedSha256') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown app-settings parameter(s): $($unknown -join ', ')."
        }
        foreach ($required in @('setId', 'itemId', 'launchKind', 'launchValue', 'matchKind', 'matchValue', 'instanceMode', 'windowHandling')) {
            if ($names -notcontains $required -or $Params.$required -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.$required)) {
                return New-EditorError -Code 'request-invalid' -Message "app-settings requires a non-empty '$required' string."
            }
        }
        if ($names -contains 'managedWindowAssignment' -and ($Params.managedWindowAssignment -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.managedWindowAssignment) -or [string]$Params.managedWindowAssignment -notin @('strict', 'flexible'))) {
            return New-EditorError -Code 'request-invalid' -Message "app-settings 'managedWindowAssignment' must be 'strict' or 'flexible' when supplied."
        }
        if ($names -notcontains 'launchArgs' -or $null -eq $Params.launchArgs -or $Params.launchArgs -isnot [System.Array]) {
            return New-EditorError -Code 'request-invalid' -Message "app-settings requires a 'launchArgs' array."
        }
        if ($names -notcontains 'expectedSha256' -or $Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "app-settings 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        return $null
    }

    if ($Op -eq 'item-admin') {
        $unknown = @($names | Where-Object { $_ -notin @('action', 'setId', 'itemId', 'newId', 'terminal', 'app', 'enabled', 'expectedSha256') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown item-admin parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'action' -or $Params.action -isnot [string] -or $Params.action -notin @('add-terminal', 'add-app', 'rename', 'duplicate', 'set-enabled', 'remove')) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin 'action' must be add-terminal, add-app, rename, duplicate, set-enabled or remove."
        }
        if ($names -notcontains 'setId' -or $Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId)) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin requires a non-empty 'setId'."
        }
        if ($names -notcontains 'expectedSha256' -or $Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "item-admin 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($Params.action -ne 'add-terminal' -and $Params.action -ne 'add-app' -and
            ($names -notcontains 'itemId' -or $Params.itemId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.itemId))) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin '$($Params.action)' requires a non-empty 'itemId'."
        }
        if ($Params.action -in @('add-terminal', 'add-app', 'rename', 'duplicate') -and
            ($names -notcontains 'newId' -or $Params.newId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.newId))) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin '$($Params.action)' requires a non-empty 'newId'."
        }
        if ($Params.action -eq 'add-terminal' -and ($names -notcontains 'terminal' -or $Params.terminal -isnot [System.Management.Automation.PSCustomObject])) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin 'add-terminal' requires a 'terminal' object."
        }
        if ($Params.action -eq 'add-app' -and ($names -notcontains 'app' -or $Params.app -isnot [System.Management.Automation.PSCustomObject])) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin 'add-app' requires an 'app' object."
        }
        if ($Params.action -eq 'set-enabled' -and ($names -notcontains 'enabled' -or $Params.enabled -isnot [bool])) {
            return New-EditorError -Code 'request-invalid' -Message "item-admin 'set-enabled' requires a boolean 'enabled'."
        }
        return $null
    }

    if ($Op -eq 'set-admin') {
        $unknown = @($names | Where-Object { $_ -notin @('action', 'setId', 'newId', 'expectedSha256', 'replacementDefault', 'removeBindings') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown set-admin parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'action' -or $Params.action -isnot [string] -or $Params.action -notin @('create', 'duplicate', 'rename', 'delete', 'set-default')) {
            return New-EditorError -Code 'request-invalid' -Message "set-admin 'action' must be create, duplicate, rename, delete or set-default."
        }
        if ($names -notcontains 'expectedSha256' -or $Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "set-admin 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($Params.action -ne 'create' -and ($names -notcontains 'setId' -or $Params.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.setId))) {
            return New-EditorError -Code 'request-invalid' -Message "set-admin '$($Params.action)' requires a non-empty 'setId'."
        }
        if ($Params.action -in @('create', 'duplicate', 'rename') -and ($names -notcontains 'newId' -or $Params.newId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.newId))) {
            return New-EditorError -Code 'request-invalid' -Message "set-admin '$($Params.action)' requires a non-empty 'newId'."
        }
        if ($names -contains 'replacementDefault' -and ($Params.replacementDefault -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.replacementDefault))) {
            return New-EditorError -Code 'request-invalid' -Message "set-admin 'replacementDefault' must be a non-empty workspace id."
        }
        if ($names -contains 'removeBindings' -and $Params.removeBindings -isnot [bool]) {
            return New-EditorError -Code 'request-invalid' -Message "set-admin 'removeBindings' must be true or false."
        }
        return $null
    }

    if ($Op -eq 'shortcuts') {
        $unknown = @($names | Where-Object { $_ -notin @('bindings', 'defaultHotkey', 'expectedSha256') })
        if ($unknown.Count -gt 0) {
            return New-EditorError -Code 'request-invalid' -Message "Unknown shortcuts parameter(s): $($unknown -join ', ')."
        }
        if ($names -notcontains 'expectedSha256' -or $Params.expectedSha256 -isnot [string] -or $Params.expectedSha256 -notmatch '^[0-9a-f]{64}$') {
            return New-EditorError -Code 'request-invalid' -Message "shortcuts 'expectedSha256' must be 64 lowercase hexadecimal characters."
        }
        if ($names -notcontains 'bindings' -or $Params.bindings -isnot [System.Array]) {
            return New-EditorError -Code 'request-invalid' -Message "shortcuts requires a 'bindings' array."
        }
        if ($names -notcontains 'defaultHotkey' -or $Params.defaultHotkey -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Params.defaultHotkey)) {
            return New-EditorError -Code 'request-invalid' -Message "shortcuts requires a non-empty 'defaultHotkey' string."
        }
        return $null
    }

    return $null
}

function Get-EditorHello {
    $configWritable = $false
    $topologyReadable = $false

    try {
        $location = Resolve-DevWSConfigLocation -StartPath $editorRoot
        $configWritable = [bool]$location.IsWritable
    }
    catch {
        $configWritable = $false
    }

    try {
        $topology = Get-DevWSMonitorTopology
        $topologyReadable = [bool]$topology.Available
    }
    catch {
        $topologyReadable = $false
    }

    return [pscustomobject][ordered]@{
        backendVersion = $script:BackendVersion
        protocol       = $script:Protocol
        supportedOps   = $script:SupportedOps
        limits         = [pscustomobject][ordered]@{
            maxRequestBytes  = $script:MaxRequestBytes
            maxResponseBytes = $script:MaxResponseBytes
            maxJsonDepth     = $script:MaxJsonDepth
            maxConfigBytes   = $script:MaxConfigBytes
            maxInflight      = 1
            readTimeoutMs    = 10000
            saveTimeoutMs    = 30000
        }
        capabilities   = [pscustomobject][ordered]@{
            configWritable    = $configWritable
            topologyReadable  = $topologyReadable
            readOnly          = $false
            saveSupported     = $true
            validateSupported = $true
            previewSupported  = $true
            convertSupported  = $true
        }
    }
}

function Get-EditorInspectResult {
    param($Snapshot)

    try {
        $topology = Get-DevWSMonitorTopology
    }
    catch {
        $topology = $null
    }

    $configMetadata = Get-EditorConfigMetadata -Snapshot $Snapshot
    $sets = Get-EditorSetMetadata -Config $Snapshot.Config -DefaultSetId ([string]$Snapshot.Config.defaultSet)

    return [pscustomobject][ordered]@{
        config       = $configMetadata
        sets         = @($sets)
        topology     = Get-EditorTopologyProjection -Topology $topology
        capabilities = [pscustomobject][ordered]@{
            canSave      = [bool]$Snapshot.Location.IsWritable
            canProject   = $true
            canValidate  = $true
            canPreview   = $true
            canConvert   = $true
            readOnly     = $false
            reason       = if ($Snapshot.Location.IsWritable) { $null } else { 'config-not-writable' }
        }
    }
}

function ConvertTo-EditorRectArgument {
    # Convert a protocol rectangle object into the integer shape expected by the
    # existing relative-layout functions. Width/height must be greater than 0;
    # negative origins are valid.
    param($Value)

    if ($null -eq $Value -or $Value -isnot [System.Management.Automation.PSCustomObject]) {
        return [pscustomobject]@{ Ok = $false; Rect = $null; Message = "The rectangle must be a JSON object with 'x', 'y', 'w', and 'h'." }
    }

    $names = @($Value.PSObject.Properties.Name)

    if ($names.Count -ne 4 -or $names -notcontains 'x' -or $names -notcontains 'y' -or $names -notcontains 'w' -or $names -notcontains 'h') {
        return [pscustomobject]@{ Ok = $false; Rect = $null; Message = "The rectangle must contain exactly 'x', 'y', 'w', and 'h'." }
    }

    foreach ($field in @('x', 'y', 'w', 'h')) {
        $number = $Value.$field

        if (-not (Test-DevWSInteger -Value $number) -or $number -lt [int]::MinValue -or $number -gt [int]::MaxValue) {
            return [pscustomobject]@{ Ok = $false; Rect = $null; Message = "The rectangle field '$field' must be a 32-bit integer." }
        }
    }

    if ([long]$Value.w -le 0 -or [long]$Value.h -le 0) {
        return [pscustomobject]@{ Ok = $false; Rect = $null; Message = "The rectangle width and height must be greater than 0." }
    }

    return [pscustomobject][ordered]@{
        Ok      = $true
        Rect    = [pscustomobject][ordered]@{
            x = [int]$Value.x
            y = [int]$Value.y
            w = [int]$Value.w
            h = [int]$Value.h
        }
        Message = $null
    }
}

function Write-EditorBindingsState {
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        $Location,
        [switch]$ForceReload
    )

    $result = [ordered]@{
        Written  = $false
        Current  = $false
        Path     = $null
        Reloaded = $false
        Warning  = $null
        OldPid   = $null
        NewPid   = $null
    }

    if (-not [bool]$Location.IsWritable) {
        $result.Warning = "The configuration is read-only; hotkeys were not written."
        return [pscustomobject]$result
    }

    if ([string]$Location.Source -ne 'user') {
        $result.Warning = "Temporary configuration: production hotkeys were not changed."
        return [pscustomobject]$result
    }

    try {
        $appScriptPath = Join-Path (Split-Path $editorRoot -Parent) 'ws.ps1'
        $defaultHotkey = "alt+shift+t"
        $property = $Config.PSObject.Properties["defaultHotkey"]

        if ($null -ne $property -and $property.Value -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) {
            $defaultHotkey = [string]$property.Value
        }

        $content = New-DevWSBindingsAhkContent `
            -Bindings @(Get-DevWSBindings -Config $Config) `
            -AppScriptPath $appScriptPath `
            -DefaultHotkey $defaultHotkey

        $path = Get-DevWSBindingsAhkPath
        $result.Path = $path

        $current = $null
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $current = Get-Content -LiteralPath $path -Raw
        }

        if ($current -ceq $content) {
            $result.Current = $true
        }
        else {
            $directory = [System.IO.Path]::GetDirectoryName($path)
            if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
                New-Item -ItemType Directory -Path $directory -Force | Out-Null
            }

            $tempPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"

            try {
                [System.IO.File]::WriteAllText($tempPath, $content, [System.Text.UTF8Encoding]::new($false))
                [System.IO.File]::Move($tempPath, $path, $true)
            }
            finally {
                if (Test-Path -LiteralPath $tempPath) {
                    Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
                }
            }

            $result.Written = $true
        }

        if ($result.Written -or $ForceReload) {
            $reload = Restart-EditorTerminalShortcut
            $result.Reloaded = [bool]$reload.Reloaded
            $result.OldPid = $reload.OldPid
            $result.NewPid = $reload.NewPid

            if (-not [string]::IsNullOrWhiteSpace([string]$reload.Warning)) {
                $result.Warning = [string]$reload.Warning
            }
        }
    }
    catch {
        $result.Warning = "Configuration was saved, but generated hotkeys could not be updated: $($_.Exception.Message)"
    }

    return [pscustomobject]$result
}

function Restart-EditorTerminalShortcut {
    $result = [ordered]@{
        Reloaded = $false
        Warning  = $null
        OldPid   = $null
        NewPid   = $null
    }

    try {
        $candidates = @(Get-CimInstance Win32_Process -Filter "Name='AutoHotkey64.exe' OR Name='AutoHotkey32.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -match 'TerminalShortcut\.ahk' })

        if ($candidates.Count -eq 0) {
            $result.Warning = "No running TerminalShortcut.ahk process was found; the disabled Startup script was not started."
            return [pscustomobject]$result
        }

        if ($candidates.Count -gt 1) {
            $result.Warning = "Multiple TerminalShortcut.ahk processes are running, so no automatic reload was attempted."
            return [pscustomobject]$result
        }

        $process = $candidates[0]
        $result.OldPid = [int]$process.ProcessId
        $scriptPath = $null

        if ([string]$process.CommandLine -match '"([^"]+\.ahk)"') {
            $scriptPath = $Matches[1]
        }
        else {
            $tokens = @(([string]$process.CommandLine -split '\s+') | Where-Object { $_ -match '\.ahk$' })
            if ($tokens.Count -gt 0) {
                $scriptPath = $tokens[0].Trim('"')
            }
        }

        if ([string]::IsNullOrWhiteSpace($scriptPath) -or -not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
            $result.Warning = "The running TerminalShortcut.ahk script path could not be determined."
            return [pscustomobject]$result
        }

        $exePath = [string]$process.ExecutablePath
        if ([string]::IsNullOrWhiteSpace($exePath) -or -not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
            $result.Warning = "The AutoHotkey executable path could not be determined."
            return [pscustomobject]$result
        }

        # #SingleInstance Force in the script replaces the existing instance.
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = $exePath
        $startInfo.Arguments = "`"$scriptPath`""
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        [void][System.Diagnostics.Process]::Start($startInfo)

        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 300
            $after = @(Get-CimInstance Win32_Process -Filter "Name='AutoHotkey64.exe' OR Name='AutoHotkey32.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.CommandLine -match 'TerminalShortcut\.ahk' })

            if ($after.Count -eq 1 -and [int]$after[0].ProcessId -ne [int]$result.OldPid) {
                $result.NewPid = [int]$after[0].ProcessId
                $result.Reloaded = $true
                return [pscustomobject]$result
            }
        }

        $result.Warning = "AutoHotkey was started, but a replacement TerminalShortcut.ahk process was not confirmed."
    }
    catch {
        $result.Warning = "TerminalShortcut.ahk could not be reloaded: $($_.Exception.Message)"
    }

    return [pscustomobject]$result
}

function Set-EditorDefaultHotkey {
    param(
        [Parameter(Mandatory)]
        $Config,
        [Parameter(Mandatory)]
        [string]$CanonicalHotkey
    )

    if ($CanonicalHotkey -ceq 'alt+shift+t') {
        if ($null -ne $Config.PSObject.Properties['defaultHotkey']) {
            $Config.PSObject.Properties.Remove('defaultHotkey')
        }
        return
    }

    if ($null -ne $Config.PSObject.Properties['defaultHotkey']) {
        $Config.defaultHotkey = $CanonicalHotkey
    }
    else {
        $Config | Add-Member -NotePropertyName 'defaultHotkey' -NotePropertyValue $CanonicalHotkey
    }
}

function Invoke-EditorOperation {
    param(
        [string]$Op,
        $Params
    )

    switch ($Op) {
        'hello' {
            return [pscustomobject]@{ Ok = $true; Result = (Get-EditorHello); Warnings = @(); ErrorObject = $null }
        }

        'inspect' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                $details = [ordered]@{
                    code      = [string]$snapshot.Code
                    sizeBytes = if ($null -ne $snapshot.PSObject.Properties['SizeBytes']) { $snapshot.SizeBytes } else { $null }
                }
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message -Details $details
                }
            }

            if (-not $snapshot.Valid) {
                $details = [ordered]@{
                    config           = Get-EditorConfigMetadata -Snapshot $snapshot
                    validationErrors = @($snapshot.ValidationError)
                }
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError -Details $details
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = (Get-EditorInspectResult -Snapshot $snapshot)
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'read-config' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                $details = [ordered]@{
                    config           = Get-EditorConfigMetadata -Snapshot $snapshot
                    validationErrors = @($snapshot.ValidationError)
                }
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError -Details $details
                }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The effective configuration changed since it was inspected. Nothing was returned.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.expectedSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    sha256    = [string]$snapshot.Sha256
                    sizeBytes = [int]$snapshot.SizeBytes
                    document  = $snapshot.Config
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'project' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            try {
                $setReference = if ($Params.PSObject.Properties.Name -contains 'setId') { [string]$Params.setId } else { $null }
                $target = Resolve-DevWSTargetSet -Config $snapshot.Config -Set $setReference
            }
            catch {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'set-not-found' -Message $_.Exception.Message -Details ([ordered]@{ setId = [string]$Params.setId })
                }
            }

            try {
                $topology = Get-DevWSMonitorTopology
            }
            catch {
                $topology = $null
            }

            $projection = Get-EditorProjection `
                -Config $snapshot.Config `
                -Set $target `
                -Topology $topology `
                -ConfigRevision ([string]$snapshot.Sha256)

            $projectionResult = [pscustomobject][ordered]@{
                configRevision = $projection.configRevision
                setId          = $projection.setId
                set            = $projection.set
                topology       = $projection.topology
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = $projectionResult
                Warnings    = @($projection.warnings)
                ErrorObject = $null
            }
        }

        'preview' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            if ([string]$Params.baseSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed since the draft was created.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.baseSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            $draftValidation = Get-EditorDraftValidation -Draft $Params.draft -StartPath $editorRoot

            if (-not [bool]$draftValidation.valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message 'The proposed draft is not structurally valid.' -Details ([ordered]@{
                        validationErrors = @($draftValidation.errors)
                    })
                }
            }

            $setId = if ($null -ne $Params.PSObject.Properties['setId']) {
                [string]$Params.setId
            } else {
                [string]$snapshot.Config.defaultSet
            }

            $topology = $null
            try {
                $topology = Get-DevWSMonitorTopology
            }
            catch {
                $topology = $null
            }

            $baseTopologyFingerprint = if ($null -ne $Params.PSObject.Properties['baseTopologyFingerprint']) {
                [string]$Params.baseTopologyFingerprint
            } else {
                $null
            }

            $preview = Get-EditorPreviewCore `
                -CanonicalConfig $snapshot.Config `
                -DraftConfig $Params.draft `
                -SetId $setId `
                -Topology $topology `
                -BaseSha256 ([string]$Params.baseSha256) `
                -CurrentSha256 ([string]$snapshot.Sha256) `
                -BaseTopologyFingerprint $baseTopologyFingerprint

            if (-not [bool]$preview.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code ([string]$preview.Code) -Message ([string]$preview.Message) -Details $preview.Details
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = $preview.Result
                Warnings    = @($preview.Warnings)
                ErrorObject = $null
            }
        }

        'save' {
            $draftValidation = Get-EditorDraftValidation -Draft $Params.draft -StartPath $editorRoot

            if (-not [bool]$draftValidation.valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message 'The proposed draft is not structurally valid.' -Details ([ordered]@{
                        validationErrors = @($draftValidation.errors)
                    })
                }
            }

            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable."
                }
            }

            if ([string]$Params.baseSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed since the draft was created.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.baseSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            $setId = if ($null -ne $Params.PSObject.Properties['setId']) {
                [string]$Params.setId
            } else {
                [string]$snapshot.Config.defaultSet
            }

            $topology = $null
            try {
                $topology = Get-DevWSMonitorTopology
            }
            catch {
                $topology = $null
            }

            $suppliedTopologyFingerprint = if ($null -ne $Params.PSObject.Properties['topologyFingerprint']) {
                [string]$Params.topologyFingerprint
            } else {
                $null
            }

            $topologyAvailable = $null -ne $topology -and [bool]$topology.Available

            if (-not [string]::IsNullOrWhiteSpace($suppliedTopologyFingerprint) -and -not $topologyAvailable) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'topology-unavailable' -Message 'A topology fingerprint was supplied, but the monitor topology is unavailable.'
                }
            }

            $preview = Get-EditorPreviewCore `
                -CanonicalConfig $snapshot.Config `
                -DraftConfig $Params.draft `
                -SetId $setId `
                -Topology $topology `
                -BaseSha256 ([string]$Params.baseSha256) `
                -CurrentSha256 ([string]$snapshot.Sha256) `
                -BaseTopologyFingerprint $suppliedTopologyFingerprint

            if (-not [bool]$preview.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code ([string]$preview.Code) -Message ([string]$preview.Message) -Details $preview.Details
                }
            }

            $changed = @($preview.Result.diff).Count -gt 0

            if (-not $changed) {
                return [pscustomobject]@{
                    Ok          = $true
                    Result      = [pscustomobject][ordered]@{
                        saved         = $true
                        changed       = $false
                        previousSha256 = [string]$snapshot.Sha256
                        newSha256      = [string]$snapshot.Sha256
                        canonicalPath  = [string]$snapshot.Location.Path
                    }
                    Warnings    = @($preview.Warnings)
                    ErrorObject = $null
                }
            }

            $review = $preview.Result.review
            $reviewToken = if ($null -ne $Params.PSObject.Properties['reviewToken']) {
                [string]$Params.reviewToken
            } else {
                $null
            }

            if ([bool]$review.requiresAcknowledgement) {
                if ([string]::IsNullOrWhiteSpace($reviewToken)) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'warnings-not-acknowledged' -Message 'This draft has acknowledgement-required warnings; review them in preview and provide the returned reviewToken.' -Details ([ordered]@{
                            requiresAcknowledgement = $true
                            warningIds              = @($review.warningIds)
                        })
                    }
                }

                if ($reviewToken -cne [string]$review.reviewToken) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'review-stale' -Message 'The warning review token no longer matches the current revision, topology, and warning context.'
                    }
                }
            }

            $writtenSha256 = $null

            try {
                Save-DevWSConfig -Config $Params.draft -Location $snapshot.Location -ExpectedSha256 ([string]$Params.baseSha256) -WrittenSha256 ([ref]$writtenSha256)
            }
            catch {
                $saveCode = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) {
                    [string]$_.Exception.Data['DevWSCode']
                } else {
                    'save-failed'
                }

                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $saveCode -Message ([string]$_.Exception.Message)
                }
            }

            $after = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes
            $confirmation = Get-EditorSaveConfirmation -Snapshot $snapshot -AfterSnapshot $after -Changed $true -WrittenSha256 ([string]$writtenSha256)

            if (-not [bool]$confirmation.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code ([string]$confirmation.Code) -Message ([string]$confirmation.Message) -Details $confirmation.Details
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = $confirmation.Result
                Warnings    = @($preview.Warnings)
                ErrorObject = $null
            }
        }

        'profile-admin' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed before the layout profile action could be applied.' -Details ([ordered]@{ expectedSha256 = [string]$Params.expectedSha256; actualSha256 = [string]$snapshot.Sha256 }) }
            }

            try {
                $target = Resolve-DevWSTargetSet -Config $snapshot.Config -Set ([string]$Params.setId)
            }
            catch {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'set-not-found' -Message $_.Exception.Message }
            }

            if ([string]$Params.action -eq 'list') {
                $topology = $null
                try { $topology = Get-DevWSMonitorTopology } catch { $topology = $null }

                $eligibility = Test-DevWSLayoutTopologyMatchable -Topology $topology
                $selection = Resolve-DevWSLayoutProfile -Set $target -Topology $topology
                $topologyTokens = @()

                if ($eligibility.Eligible) {
                    $topologyTokens = @(Get-DevWSLayoutTopologyTokens -Topology $topology)
                }

                $profileRows = [System.Collections.Generic.List[object]]::new()

                foreach ($profileObject in @(Get-DevWSLayoutProfiles -Set $target)) {
                    $monitors = @()
                    if ($null -ne $profileObject -and $null -ne $profileObject.match -and $null -ne $profileObject.match.monitors) {
                        $monitors = @($profileObject.match.monitors)
                    }

                    $layouts = if ($null -ne $profileObject) { Get-DevWSProperty -Object $profileObject -Name "layouts" } else { $null }
                    $overrideCount = 0
                    if ($null -ne $layouts -and $layouts -is [System.Management.Automation.PSCustomObject]) {
                        $overrideCount = @($layouts.PSObject.Properties).Count
                    }

                    $profileRows.Add([pscustomobject][ordered]@{
                        id             = [string]$profileObject.id
                        monitorTokens  = @($monitors)
                        overrideCount  = $overrideCount
                        matchesCurrent = ($selection.Status -eq 'matched' -and ([string]$profileObject.id) -ieq ([string]$selection.ProfileId))
                    }) | Out-Null
                }

                $fingerprint = if ($null -ne $topology) { [string](Get-DevWSProperty -Object $topology -Name "Fingerprint") } else { $null }

                return [pscustomobject]@{
                    Ok          = $true
                    Result      = [pscustomobject][ordered]@{
                        setId             = [string]$target.id
                        topologyAvailable = [bool]$eligibility.Eligible
                        topologyReason    = [string]$eligibility.Reason
                        topologyTokens    = @($topologyTokens)
                        topologyFingerprint = $fingerprint
                        selectionStatus   = [string]$selection.Status
                        selectionReason   = [string]$selection.Reason
                        matchedProfileId  = $selection.ProfileId
                        profiles          = @($profileRows.ToArray())
                    }
                    Warnings    = @()
                    ErrorObject = $null
                }
            }

            $profileId = [string]$Params.profileId
            $resultProfileId = $profileId
            $message = ""

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable." }
            }

            try {
                $profileObject = Get-DevWSLayoutProfile -Set $target -Id $profileId

                if ($null -eq $profileObject) {
                    throw "Layout profile '$profileId' does not exist in set '$([string]$target.id)'."
                }

                switch ([string]$Params.action) {
                    'rename' {
                        $newId = [string]$Params.newId

                        if (-not (Test-DevWSStableIdSyntax -Id $newId) -or (Test-DevWSLayoutProfileIdReserved -Id $newId)) {
                            throw "Profile id '$newId' is invalid. Use letters, digits, '.', '_' and '-' ('fallback' is reserved)."
                        }

                        foreach ($other in @(Get-DevWSLayoutProfiles -Set $target)) {
                            if (-not [object]::ReferenceEquals($other, $profileObject) -and ([string]$other.id) -ieq $newId) {
                                throw "Layout profile '$newId' already exists in set '$([string]$target.id)'."
                            }
                        }

                        $profileObject.id = $newId
                        $resultProfileId = $newId
                        $message = "Renamed layout profile '$profileId' to '$newId'."
                    }
                    'remove' {
                        Remove-DevWSLayoutProfile -Set $target -ProfileId $profileId
                        $resultProfileId = $profileId
                        $message = "Removed layout profile '$profileId'."
                    }
                    'associate' {
                        $topology = Get-DevWSMonitorTopology
                        $eligibility = Test-DevWSLayoutTopologyMatchable -Topology $topology

                        if (-not $eligibility.Eligible) {
                            throw "The current monitor topology is not safely matchable ($($eligibility.Reason)); no profile was re-keyed."
                        }

                        $signature = [string]$topology.Signature

                        foreach ($other in @(Get-DevWSLayoutProfiles -Set $target)) {
                            if ([object]::ReferenceEquals($other, $profileObject)) { continue }

                            $otherSignature = Get-DevWSLayoutProfileMatcherSignature -Profile $other
                            if ($null -ne $otherSignature -and [string]::Equals($otherSignature, $signature, [System.StringComparison]::Ordinal)) {
                                throw "The current topology is already matched by profile '$([string]$other.id)'. Two profiles in one set cannot share a matcher."
                            }
                        }

                        Set-DevWSLayoutProfileMatcher -Profile $profileObject -MonitorTokens (Get-DevWSLayoutTopologyTokens -Topology $topology)
                        $message = "Associated layout profile '$profileId' with the current topology. Stored overrides were preserved."
                    }
                    'set-entry' {
                        $item = Resolve-DevWSItemById -Config $snapshot.Config -Reference ([string]$Params.itemId) -CommandName "editor profile entry" -Set $target

                        if ([string]$item.type -eq "app" -and (Get-DevWSAppWindowHandling -Item $item) -eq "externalSession") {
                            throw "Application '$($item.id)' is application-managed; its profile geometry is compatibility data and cannot be edited."
                        }

                        $rect = [pscustomobject][ordered]@{
                            x = [int]$Params.rect.x
                            y = [int]$Params.rect.y
                            w = [int]$Params.rect.w
                            h = [int]$Params.rect.h
                        }

                        if ($rect.w -le 0 -or $rect.h -le 0) {
                            throw "Profile geometry width and height must be greater than 0."
                        }

                        Set-DevWSLayoutProfileRect -Profile $profileObject -ItemId ([string]$item.id) -Rect $rect
                        $message = "Updated profile '$profileId' geometry for item '$($item.id)'."
                    }
                    'remove-entry' {
                        $item = Resolve-DevWSItemById -Config $snapshot.Config -Reference ([string]$Params.itemId) -CommandName "editor profile entry" -Set $target
                        Remove-DevWSLayoutProfileEntry -Profile $profileObject -ItemId ([string]$item.id)
                        $message = "Removed profile '$profileId' override for item '$($item.id)'; the fallback applies."
                    }
                    'set-fallback' {
                        $item = Resolve-DevWSItemById -Config $snapshot.Config -Reference ([string]$Params.itemId) -CommandName "editor fallback geometry" -Set $target

                        if ([string]$item.type -eq "app" -and (Get-DevWSAppWindowHandling -Item $item) -eq "externalSession") {
                            throw "Application '$($item.id)' is application-managed; its fallback geometry is compatibility data and cannot be edited."
                        }

                        [void](Set-DevWSItemGeometry -Config $snapshot.Config -Item $item -X ([int]$Params.rect.x) -Y ([int]$Params.rect.y) -W ([int]$Params.rect.w) -H ([int]$Params.rect.h))
                        $message = "Updated fallback geometry for item '$($item.id)'."
                    }
                }

                Assert-DevWSConfig -Config $snapshot.Config -Source "layout profile mutation"
                $newSha256 = [string]$snapshot.Sha256
                Save-DevWSConfig -Config $snapshot.Config -Location $snapshot.Location -ExpectedSha256 ([string]$Params.expectedSha256) -WrittenSha256 ([ref]$newSha256)
            }
            catch {
                $code = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) { [string]$_.Exception.Data['DevWSCode'] } else { 'profile-admin-failed' }
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code $code -Message ([string]$_.Exception.Message) }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved     = $true
                    changed   = $true
                    action    = [string]$Params.action
                    setId     = [string]$target.id
                    profileId = $resultProfileId
                    newSha256 = $newSha256
                    message   = $message
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'app-settings' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError }
            }

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable." }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed before the application settings could be applied.' -Details ([ordered]@{ expectedSha256 = [string]$Params.expectedSha256; actualSha256 = [string]$snapshot.Sha256 }) }
            }

            try {
                $target = Resolve-DevWSTargetSet -Config $snapshot.Config -Set ([string]$Params.setId)
                $app = Resolve-DevWSAppById -Config $snapshot.Config -Reference ([string]$Params.itemId) -CommandName "editor app settings" -Set $target

                $launchKind = [string]$Params.launchKind
                $launchValue = [string]$Params.launchValue
                $args = @($Params.launchArgs | ForEach-Object {
                    if ($_ -is [string]) { [string]$_ }
                    elseif (Test-DevWSInteger $_) { [string]$_ }
                    else { throw "Application startup arguments must be strings or numbers." }
                })

                if ((Resolve-DevWSAppLaunchKind -Kind $launchKind) -eq "appId" -and $args.Count -gt 0) {
                    throw "Application ID launches do not support startup arguments."
                }

                if ((Resolve-DevWSAppLaunchKind -Kind $launchKind) -eq "appId") {
                    [void](Set-DevWSAppArguments -Config $snapshot.Config -App $app -Arguments @())
                }

                [void](Set-DevWSAppLaunch -Config $snapshot.Config -App $app -Kind $launchKind -Value $launchValue)
                [void](Set-DevWSAppMatch -Config $snapshot.Config -App $app -Kind ([string]$Params.matchKind) -Value ([string]$Params.matchValue))
                [void](Set-DevWSAppArguments -Config $snapshot.Config -App $app -Arguments $args)

                $canonicalMode = Resolve-DevWSInstanceModeValue -Mode ([string]$Params.instanceMode)
                $appId = [string]$app.id

                foreach ($set in @(Get-DevWSSets -Config $snapshot.Config)) {
                    if ($null -eq $set) { continue }

                    foreach ($candidate in @($set.windows)) {
                        if ($null -eq $candidate -or [string]$candidate.type -ne "app" -or ([string]$candidate.id) -ine $appId) {
                            continue
                        }

                        $candidate | Add-Member -NotePropertyName "instanceMode" -NotePropertyValue $canonicalMode -Force
                    }
                }

                $handling = [string]$Params.windowHandling
                $wasManagedWindows = ((Get-DevWSAppWindowHandling -Item $app) -eq "managedWindows")
                $existingManagedAssignment = Get-DevWSManagedWindowAssignment -Item $app
                $requestedManagedAssignment = $null

                if ($null -ne $Params.PSObject.Properties['managedWindowAssignment'] -and -not [string]::IsNullOrWhiteSpace([string]$Params.managedWindowAssignment)) {
                    $requestedManagedAssignment = Resolve-DevWSManagedWindowAssignmentValue -Value ([string]$Params.managedWindowAssignment)
                }

                if ($handling -eq "externalSession") {
                    if ($canonicalMode -ne "shared") {
                        throw "Application-managed external sessions require shared instance mode."
                    }

                    $app | Add-Member -NotePropertyName "windowHandling" -NotePropertyValue "externalSession" -Force

                    foreach ($propertyName in @('managedWindows', 'managedWindowAssignment', 'newWindowArgs')) {
                        if ($null -ne $app.PSObject.Properties[$propertyName]) {
                            $app.PSObject.Properties.Remove($propertyName)
                        }
                    }
                }
                elseif ($handling -eq "managedWindows") {
                    if ($canonicalMode -ne "shared") {
                        throw "Managed application windows require shared instance mode."
                    }

                    $app | Add-Member -NotePropertyName "windowHandling" -NotePropertyValue "managedWindows" -Force

                    $managed = @(Get-DevWSManagedWindows -Item $app)

                    if ($managed.Count -eq 0) {
                        $layout = Get-DevWSProperty -Object $app -Name "layout"
                        $app | Add-Member -NotePropertyName "managedWindows" -NotePropertyValue @(
                            [pscustomobject][ordered]@{
                                id      = "window-1"
                                name    = "Window 1"
                                enabled = $true
                                layout  = [pscustomobject][ordered]@{
                                    x = [int]$layout.x
                                    y = [int]$layout.y
                                    w = [int]$layout.w
                                    h = [int]$layout.h
                                }
                            }
                        ) -Force
                    }

                    if ($null -eq $requestedManagedAssignment -and -not $wasManagedWindows) {
                        $requestedManagedAssignment = "flexible"
                    }

                    if ($null -ne $requestedManagedAssignment) {
                        if (-not $wasManagedWindows -or $requestedManagedAssignment -cne $existingManagedAssignment) {
                            $app | Add-Member -NotePropertyName "managedWindowAssignment" -NotePropertyValue $requestedManagedAssignment -Force
                        }
                    }
                }
                else {
                    if ($handling -ne "single") {
                        throw "windowHandling must be 'single', 'externalSession' or 'managedWindows'."
                    }

                    foreach ($propertyName in @('windowHandling', 'managedWindows', 'managedWindowAssignment', 'newWindowArgs')) {
                        if ($null -ne $app.PSObject.Properties[$propertyName]) {
                            $app.PSObject.Properties.Remove($propertyName)
                        }
                    }
                }

                Assert-DevWSConfig -Config $snapshot.Config -Source "application settings"
                $newSha256 = [string]$snapshot.Sha256
                Save-DevWSConfig `
                    -Config $snapshot.Config `
                    -Location $snapshot.Location `
                    -ExpectedSha256 ([string]$Params.expectedSha256) `
                    -WrittenSha256 ([ref]$newSha256)
            }
            catch {
                $code = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) { [string]$_.Exception.Data['DevWSCode'] } else { 'app-settings-failed' }

                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code $code -Message ([string]$_.Exception.Message) }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved     = $true
                    changed   = $true
                    setId     = [string]$Params.setId
                    itemId    = [string]$app.id
                    newSha256 = $newSha256
                    message   = "Application settings saved for '$($app.id)'."
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'item-admin' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable."
                }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed before the item action could be applied.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.expectedSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            $action = [string]$Params.action
            $setId = [string]$Params.setId
            $itemId = if ($null -ne $Params.PSObject.Properties['itemId']) { [string]$Params.itemId } else { $null }
            $newId = if ($null -ne $Params.PSObject.Properties['newId']) { [string]$Params.newId } else { $null }
            $changed = $true
            $resultItemId = $newId
            $message = ""

            try {
                $target = Resolve-DevWSTargetSet -Config $snapshot.Config -Set $setId

                switch ($action) {
                    'add-terminal' {
                        $path = [string]$Params.terminal.path

                        if ([string]::IsNullOrWhiteSpace($path)) {
                            throw "A terminal working directory is required."
                        }

                        if ($null -eq $Params.terminal.PSObject.Properties['tabs'] -or $Params.terminal.tabs -isnot [System.Array] -or @($Params.terminal.tabs).Count -eq 0) {
                            throw "A terminal requires at least one tab."
                        }

                        $item = Add-DevWSTerminal -Config $snapshot.Config -Id $newId -Path $path -Command "" -Arguments @() -Set $target
                        $tabList = [System.Collections.Generic.List[object]]::new()

                        foreach ($tab in @($Params.terminal.tabs)) {
                            if ($null -eq $tab -or $tab -isnot [System.Management.Automation.PSCustomObject]) {
                                throw "Each terminal tab must be an object."
                            }

                            $command = $null
                            if ($null -ne $tab.PSObject.Properties['command'] -and $tab.command -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$tab.command)) {
                                $command = [string]$tab.command
                            }

                            $arguments = @()
                            if ($null -ne $tab.PSObject.Properties['args'] -and $null -ne $tab.args) {
                                if ($tab.args -isnot [System.Array]) {
                                    throw "Terminal tab arguments must be an array."
                                }

                                $arguments = @($tab.args | ForEach-Object {
                                    if ($_ -is [string]) { [string]$_ }
                                    elseif (Test-DevWSInteger $_) { [string]$_ }
                                    else { throw "Terminal tab arguments must be strings or numbers." }
                                })
                            }

                            $definition = [ordered]@{
                                command = $command
                                args    = @($arguments)
                            }

                            if ($null -ne $tab.PSObject.Properties['path'] -and $tab.path -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$tab.path)) {
                                $definition['path'] = [string]$tab.path
                            }

                            if ($null -ne $tab.PSObject.Properties['titleMode'] -and $tab.titleMode -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$tab.titleMode)) {
                                $definition['titleMode'] = ([string]$tab.titleMode).ToLowerInvariant()
                            }

                            if ($null -ne $tab.PSObject.Properties['title'] -and $tab.title -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$tab.title)) {
                                $definition['title'] = [string]$tab.title
                            }

                            $tabList.Add([pscustomobject]$definition) | Out-Null
                        }

                        if ($tabList.Count -eq 0) {
                            throw "A terminal requires at least one tab."
                        }

                        $activeTab = 0
                        if ($null -ne $Params.terminal.PSObject.Properties['activeTab'] -and (Test-DevWSInteger $Params.terminal.activeTab)) {
                            $activeTab = [int]$Params.terminal.activeTab
                        }

                        if ($activeTab -lt 0 -or $activeTab -ge $tabList.Count) {
                            throw "Terminal activeTab $activeTab does not address an existing tab."
                        }

                        $item.tabs = @($tabList.ToArray())
                        $item.activeTab = $activeTab
                        Assert-DevWSConfig -Config $snapshot.Config -Source "item mutation"
                        $resultItemId = [string]$item.id
                        $message = "Added terminal '$resultItemId'."
                    }
                    'add-app' {
                        $app = $Params.app
                        $args = @()

                        if ($null -ne $app.PSObject.Properties['args'] -and $null -ne $app.args) {
                            if ($app.args -isnot [System.Array]) {
                                throw "Application startup arguments must be an array."
                            }

                            $args = @($app.args | ForEach-Object {
                                if ($_ -is [string]) { [string]$_ }
                                elseif (Test-DevWSInteger $_) { [string]$_ }
                                else { throw "Application startup arguments must be strings or numbers." }
                            })
                        }

                        $handling = "single"
                        if ($null -ne $app.PSObject.Properties['windowHandling'] -and $app.windowHandling -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$app.windowHandling)) {
                            $handling = [string]$app.windowHandling
                        }

                        $managedAssignment = ""
                        if ($null -ne $app.PSObject.Properties['managedWindowAssignment'] -and $app.managedWindowAssignment -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$app.managedWindowAssignment)) {
                            $managedAssignment = [string]$app.managedWindowAssignment
                        }

                        $item = Add-DevWSApp `
                            -Config $snapshot.Config `
                            -Id $newId `
                            -LaunchKind ([string]$app.launchKind) `
                            -LaunchValue ([string]$app.launchValue) `
                            -MatchKind ([string]$app.matchKind) `
                            -MatchValue ([string]$app.matchValue) `
                            -InstanceMode ([string]$app.instanceMode) `
                            -WindowHandling $handling `
                            -ManagedWindowAssignment $managedAssignment `
                            -Set $target

                        if ($args.Count -gt 0) {
                            [void](Set-DevWSAppArguments -Config $snapshot.Config -App $item -Arguments $args)
                        }

                        $resultItemId = [string]$item.id
                        $message = "Added application '$resultItemId'."
                    }
                    'rename' {
                        $rename = Rename-DevWSItem -Config $snapshot.Config -Reference $itemId -NewId $newId -CommandName "editor rename" -Set $target
                        $resultItemId = [string]$rename.NewId
                        $message = "Renamed item '$($rename.OldId)' to '$($rename.NewId)'."
                    }
                    'duplicate' {
                        $source = Resolve-DevWSItemById -Config $snapshot.Config -Reference $itemId -CommandName "editor duplicate" -Set $target

                        if ([string]$source.type -eq "terminal") {
                            $clone = Clone-DevWSTerminal -Config $snapshot.Config -SourceId $itemId -NewId $newId -CommandName "editor duplicate" -Set $target
                        }
                        else {
                            $clone = Clone-DevWSApp -Config $snapshot.Config -SourceId $itemId -NewId $newId -CommandName "editor duplicate" -Set $target
                        }

                        $resultItemId = [string]$clone.Clone.id
                        $message = "Duplicated item '$itemId' as '$resultItemId'."
                    }
                    'set-enabled' {
                        $enabled = [bool]$Params.enabled
                        $toggle = Set-DevWSItemEnabled -Config $snapshot.Config -Reference $itemId -Enabled $enabled -CommandName "editor enable/disable" -Set $target
                        $changed = [bool]$toggle.Changed
                        $resultItemId = [string]$toggle.Item.id
                        $message = if ($enabled) { "Enabled item '$resultItemId'." } else { "Disabled item '$resultItemId'." }
                    }
                    'remove' {
                        $removed = Remove-DevWSItem -Config $snapshot.Config -Reference $itemId -CommandName "editor remove" -Set $target
                        $resultItemId = [string]$removed.id
                        $message = "Removed item '$resultItemId'. Running windows were not closed."
                    }
                }

                $newSha256 = [string]$snapshot.Sha256

                if ($changed) {
                    Save-DevWSConfig `
                        -Config $snapshot.Config `
                        -Location $snapshot.Location `
                        -ExpectedSha256 ([string]$Params.expectedSha256) `
                        -WrittenSha256 ([ref]$newSha256)
                }
            }
            catch {
                $code = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) {
                    [string]$_.Exception.Data['DevWSCode']
                }
                else {
                    'item-admin-failed'
                }

                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $code -Message ([string]$_.Exception.Message)
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved     = $true
                    changed   = $changed
                    action    = $action
                    setId     = $setId
                    itemId    = $resultItemId
                    newSha256 = $newSha256
                    message   = $message
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'set-admin' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable."
                }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed before the workspace action could be applied.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.expectedSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            $action = [string]$Params.action
            $reference = if ($null -ne $Params.PSObject.Properties['setId']) { [string]$Params.setId } else { $null }
            $newId = if ($null -ne $Params.PSObject.Properties['newId']) { [string]$Params.newId } else { $null }
            $replacementDefault = if ($null -ne $Params.PSObject.Properties['replacementDefault']) { [string]$Params.replacementDefault } else { $null }
            $removeBindings = ($null -ne $Params.PSObject.Properties['removeBindings'] -and [bool]$Params.removeBindings)
            $selectSetId = $null
            $message = ""
            $changed = $true
            $removedBindings = @()

            try {
                switch ($action) {
                    'create' {
                        $set = Add-DevWSSet -Config $snapshot.Config -Id $newId
                        $selectSetId = [string]$set.id
                        $message = "Created empty workspace '$selectSetId'."
                    }
                    'duplicate' {
                        $clone = Clone-DevWSSet -Config $snapshot.Config -SourceId $reference -NewId $newId
                        $selectSetId = [string]$clone.Clone.id
                        $message = "Duplicated workspace '$reference' as '$selectSetId'."
                    }
                    'rename' {
                        $rename = Rename-DevWSSet -Config $snapshot.Config -OldReference $reference -NewId $newId
                        $selectSetId = [string]$rename.NewId
                        $changed = [bool]$rename.Changed

                        if ($changed) {
                            $message = "Renamed workspace '$($rename.OldId)' to '$($rename.NewId)'."
                        }
                        else {
                            $message = "Workspace '$($rename.NewId)' already has that name."
                        }
                    }
                    'delete' {
                        $targetSet = Resolve-DevWSSet -Config $snapshot.Config -Reference $reference
                        $targetSetId = [string]$targetSet.id
                        $isDefault = $targetSetId -ieq [string]$snapshot.Config.defaultSet

                        if ($isDefault) {
                            if ([string]::IsNullOrWhiteSpace($replacementDefault)) {
                                throw "Workspace '$targetSetId' is the default. Choose a replacement default workspace before deleting it."
                            }

                            if ($replacementDefault -ieq $targetSetId) {
                                throw "The replacement default must be a different workspace."
                            }

                            $null = Set-DevWSDefaultSet -Config $snapshot.Config -Reference $replacementDefault
                        }

                        $removedBindings = @(
                            foreach ($binding in @(Get-DevWSBindings -Config $snapshot.Config)) {
                                if ($null -eq $binding) { continue }

                                $bindingSetId = Get-DevWSProperty -Object $binding -Name "setId"

                                if ($bindingSetId -is [string] -and $bindingSetId -ieq $targetSetId) {
                                    [string](Get-DevWSProperty -Object $binding -Name "hotkey")
                                }
                            }
                        )

                        if ($removedBindings.Count -gt 0 -and -not $removeBindings) {
                            throw "Workspace '$targetSetId' still has shortcut assignments: $($removedBindings -join ', '). Confirm that they should be removed with the workspace."
                        }

                        if ($removedBindings.Count -gt 0) {
                            $snapshot.Config.bindings = @(
                                $snapshot.Config.bindings | Where-Object {
                                    $bindingSetId = Get-DevWSProperty -Object $_ -Name "setId"

                                    if ($bindingSetId -is [string] -and $bindingSetId -ieq $targetSetId) {
                                        return $false
                                    }

                                    return $true
                                }
                            )
                        }

                        $removed = Remove-DevWSSet -Config $snapshot.Config -Reference $targetSetId
                        $selectSetId = [string]$snapshot.Config.defaultSet
                        $message = "Deleted workspace '$($removed.id)'. Running windows were not closed."

                        if ($isDefault) {
                            $message += " Default workspace is now '$selectSetId'."
                        }

                        if ($removedBindings.Count -gt 0) {
                            $message += " Removed $($removedBindings.Count) shortcut assignment(s): $($removedBindings -join ', ')."
                        }
                    }
                    'set-default' {
                        $default = Set-DevWSDefaultSet -Config $snapshot.Config -Reference $reference
                        $selectSetId = [string]$default.Set.id
                        $changed = [bool]$default.Changed
                        $message = if ($changed) {
                            "Default workspace is now '$selectSetId'."
                        }
                        else {
                            "'$selectSetId' is already the default workspace."
                        }
                    }
                }

                $newSha256 = [string]$snapshot.Sha256
                $bindingsState = $null

                if ($changed) {
                    Save-DevWSConfig `
                        -Config $snapshot.Config `
                        -Location $snapshot.Location `
                        -ExpectedSha256 ([string]$Params.expectedSha256) `
                        -WrittenSha256 ([ref]$newSha256)

                    if ($action -eq 'rename' -or ($action -eq 'delete' -and $removedBindings.Count -gt 0)) {
                        $bindingsState = Write-EditorBindingsState -Config $snapshot.Config -Location $snapshot.Location
                    }
                }
            }
            catch {
                $code = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) {
                    [string]$_.Exception.Data['DevWSCode']
                }
                else {
                    'set-admin-failed'
                }

                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $code -Message ([string]$_.Exception.Message)
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved             = $true
                    changed           = $changed
                    action            = $action
                    setId             = $selectSetId
                    newSha256         = $newSha256
                    message           = $message
                    bindingsChanged   = ($null -ne $bindingsState -and [bool]$bindingsState.Written)
                    hotkeysReloaded   = ($null -ne $bindingsState -and [bool]$bindingsState.Reloaded)
                    bindingsWarning   = if ($null -ne $bindingsState) { [string]$bindingsState.Warning } else { "" }
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'shortcuts' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message
                }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError
                }
            }

            if (-not [bool]$snapshot.Location.IsWritable) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'config-not-writable' -Message "The effective configuration '$($snapshot.Location.Path)' is not writable."
                }
            }

            if ([string]$Params.expectedSha256 -cne [string]$snapshot.Sha256) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'external-change' -Message 'The canonical configuration changed before the shortcuts could be applied.' -Details ([ordered]@{
                        expectedSha256 = [string]$Params.expectedSha256
                        actualSha256   = [string]$snapshot.Sha256
                    })
                }
            }

            $knownSetIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($set in @(Get-DevWSSets -Config $snapshot.Config)) {
                if ($null -ne $set -and -not [string]::IsNullOrWhiteSpace([string]$set.id)) {
                    [void]$knownSetIds.Add([string]$set.id)
                }
            }

            $normalized = [System.Collections.Generic.List[object]]::new()
            $seenHotkeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

            foreach ($binding in @($Params.bindings)) {
                if ($null -eq $binding -or $binding -isnot [System.Management.Automation.PSCustomObject]) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message 'Each shortcut must be an object with hotkey and workspace.'
                    }
                }

                $bindingNames = @($binding.PSObject.Properties.Name)
                if ($bindingNames.Count -ne 2 -or $bindingNames -notcontains 'hotkey' -or $bindingNames -notcontains 'setId') {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message 'Each shortcut must contain exactly hotkey and setId.'
                    }
                }

                if ($binding.hotkey -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$binding.hotkey)) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message 'A shortcut hotkey must be a non-empty string.'
                    }
                }

                if ($binding.setId -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$binding.setId)) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message 'A shortcut must name a workspace.'
                    }
                }

                try {
                    $canonical = ConvertTo-DevWSBindingHotkey -Hotkey ([string]$binding.hotkey)
                }
                catch {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message $_.Exception.Message
                    }
                }

                if (Test-DevWSReservedBindingHotkey -Hotkey $canonical) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-reserved' -Message "$canonical is reserved for the default workspace shortcut."
                    }
                }

                if (-not $seenHotkeys.Add($canonical)) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'shortcut-duplicate' -Message "Shortcut '$canonical' is assigned more than once."
                    }
                }

                if (-not $knownSetIds.Contains([string]$binding.setId)) {
                    return [pscustomobject]@{
                        Ok          = $false
                        Result      = $null
                        Warnings    = @()
                        ErrorObject = New-EditorError -Code 'set-not-found' -Message "Workspace '$($binding.setId)' does not exist."
                    }
                }

                $normalized.Add([pscustomobject][ordered]@{
                    hotkey = $canonical
                    setId  = [string]$binding.setId
                })
            }

            try {
                $defaultCanonical = ConvertTo-DevWSBindingHotkey -Hotkey ([string]$Params.defaultHotkey)
            }
            catch {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'shortcut-invalid' -Message $_.Exception.Message
                }
            }

            if ($seenHotkeys.Contains($defaultCanonical)) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'shortcut-duplicate' -Message "Shortcut '$defaultCanonical' is also assigned to a workspace."
                }
            }

            $snapshot.Config.bindings = @($normalized.ToArray())
            Set-EditorDefaultHotkey -Config $snapshot.Config -CanonicalHotkey $defaultCanonical

            try {
                Assert-DevWSConfig -Config $snapshot.Config -Source "editor shortcuts"
                $newSha256 = [string]$snapshot.Sha256
                Save-DevWSConfig `
                    -Config $snapshot.Config `
                    -Location $snapshot.Location `
                    -ExpectedSha256 ([string]$Params.expectedSha256) `
                    -WrittenSha256 ([ref]$newSha256)
            }
            catch {
                $code = if ($null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DevWSCode')) {
                    [string]$_.Exception.Data['DevWSCode']
                }
                else {
                    'shortcuts-failed'
                }

                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code $code -Message ([string]$_.Exception.Message)
                }
            }

            $bindingsState = Write-EditorBindingsState -Config $snapshot.Config -Location $snapshot.Location

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved           = $true
                    changed         = $true
                    newSha256       = $newSha256
                    defaultHotkey   = $defaultCanonical
                    bindings        = @($normalized.ToArray())
                    bindingsChanged = [bool]$bindingsState.Written
                    bindingsPath    = [string]$bindingsState.Path
                    hotkeysReloaded = [bool]$bindingsState.Reloaded
                    warning         = [string]$bindingsState.Warning
                    message         = "Shortcuts saved."
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'reload-hotkeys' {
            $snapshot = Read-EditorConfigSnapshot -StartPath $editorRoot -MaxBytes $script:MaxConfigBytes

            if (-not $snapshot.Ok) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code $snapshot.Code -Message $snapshot.Message }
            }

            if (-not $snapshot.Valid) {
                return [pscustomobject]@{ Ok = $false; Result = $null; Warnings = @(); ErrorObject = New-EditorError -Code 'config-invalid' -Message $snapshot.ValidationError }
            }

            $state = Write-EditorBindingsState -Config $snapshot.Config -Location $snapshot.Location -ForceReload

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    saved           = $false
                    bindingsChanged = [bool]$state.Written
                    bindingsPath    = [string]$state.Path
                    hotkeysReloaded = [bool]$state.Reloaded
                    oldPid          = $state.OldPid
                    newPid          = $state.NewPid
                    warning         = [string]$state.Warning
                    message         = if ($state.Reloaded) { "Shortcuts reloaded and the replacement AutoHotkey process was confirmed." } else { "Shortcut reload was not confirmed." }
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'validate' {
            $validation = Get-EditorDraftValidation -Draft $Params.draft -StartPath $editorRoot

            return [pscustomobject]@{
                Ok          = $true
                Result      = [pscustomobject][ordered]@{
                    valid        = [bool]$validation.valid
                    saveEligible = [bool]$validation.saveEligible
                    errors       = @($validation.errors)
                }
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'convert' {
            $rectArgument = ConvertTo-EditorRectArgument -Value $Params.rect

            if (-not [bool]$rectArgument.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code 'invalid-rect' -Message ([string]$rectArgument.Message)
                }
            }

            try {
                $topology = Get-DevWSMonitorTopology
            }
            catch {
                $topology = $null
            }

            $selectAnchor = $false
            if ($null -ne $Params.PSObject.Properties['selectAnchor']) {
                $selectAnchor = [bool]$Params.selectAnchor
            }

            $fingerprint = if ($null -ne $Params.PSObject.Properties['topologyFingerprint']) {
                [string]$Params.topologyFingerprint
            } else {
                $null
            }

            $converted = Get-EditorConvert `
                -Rect $rectArgument.Rect `
                -Anchor $(if ($null -ne $Params.PSObject.Properties['anchor']) { $Params.anchor } else { $null }) `
                -SelectAnchor $selectAnchor `
                -Basis ([string]$Params.basis) `
                -TopologyFingerprint $fingerprint `
                -Topology $topology

            if (-not [bool]$converted.Ok) {
                return [pscustomobject]@{
                    Ok          = $false
                    Result      = $null
                    Warnings    = @()
                    ErrorObject = New-EditorError -Code ([string]$converted.Code) -Message ([string]$converted.Message) -Details $converted.Details
                }
            }

            return [pscustomobject]@{
                Ok          = $true
                Result      = $converted.Result
                Warnings    = @()
                ErrorObject = $null
            }
        }

        'shutdown' {
            return [pscustomobject]@{ Ok = $true; Result = [pscustomobject]@{ stopped = $true }; Warnings = @(); ErrorObject = $null }
        }

        default {
            return [pscustomobject]@{
                Ok          = $false
                Result      = $null
                Warnings    = @()
                ErrorObject = New-EditorError -Code 'unsupported-operation' -Message "Operation '$Op' is not implemented in P6." -Details ([ordered]@{
                    operation    = $Op
                    phase        = 'P6'
                    supportedOps = $script:SupportedOps
                })
            }
        }
    }
}

$exitCode = 0

try {
    while ($true) {
        $script:CurrentRequestId = $null
        $script:CurrentRequestOp = $null
        $read = Read-EditorRequestLine

        if ($null -eq $read) {
            break
        }

        if ($read.TooLarge) {
            Write-EditorResponse -Id $null -Op $null -Ok $false -ErrorObject (New-EditorError -Code 'request-too-large' -Message "The request exceeded $($script:MaxRequestBytes) bytes; the connection will close.")
            break
        }

        if ($read.InvalidUtf8) {
            Write-EditorResponse -Id $null -Op $null -Ok $false -ErrorObject (New-EditorError -Code 'request-invalid' -Message 'The request is not valid UTF-8.')
            continue
        }

        if ([string]::IsNullOrWhiteSpace($read.Line)) {
            continue
        }

        $request = $null

        try {
            $request = $read.Line | ConvertFrom-Json -Depth $script:MaxJsonDepth -ErrorAction Stop
        }
        catch {
            Write-EditorResponse -Id $null -Op $null -Ok $false -ErrorObject (New-EditorError -Code 'request-invalid' -Message "Malformed JSON request: $($_.Exception.Message)")
            continue
        }

        $envelopeError = Test-EditorEnvelope -Request $request

        if ($null -ne $envelopeError) {
            Write-EditorResponse -Id $(if ($null -ne $request -and $null -ne $request.PSObject.Properties['id']) { $request.id } else { $null }) `
                -Op $(if ($null -ne $request -and $null -ne $request.PSObject.Properties['op']) { $request.op } else { $null }) `
                -Ok $false `
                -ErrorObject $envelopeError
            continue
        }

        $op = [string]$request.op
        $params = $request.params
        $script:CurrentRequestId = [string]$request.id
        $script:CurrentRequestOp = $op

        if (-not $script:SeenRequestIds.Add([string]$request.id)) {
            Write-EditorResponse -Id $request.id -Op $op -Ok $false -ErrorObject (New-EditorError -Code 'request-invalid' -Message "Request id '$($request.id)' was already used on this connection." -Details ([ordered]@{
                reason = 'duplicate-request-id'
            }))
            continue
        }

        if ($op -in $script:UnsupportedOps) {
            Write-EditorResponse -Id $request.id -Op $op -Ok $false -ErrorObject (New-EditorError -Code 'unsupported-operation' -Message "Operation '$op' is not implemented in P6." -Details ([ordered]@{
                operation    = $op
                phase        = 'P6'
                supportedOps = $script:SupportedOps
            }))
            continue
        }

        if ($op -notin $script:SupportedOps) {
            Write-EditorResponse -Id $request.id -Op $op -Ok $false -ErrorObject (New-EditorError -Code 'unsupported-operation' -Message "Operation '$op' is not implemented." -Details ([ordered]@{
                operation    = $op
                phase        = 'P6'
                supportedOps = $script:SupportedOps
            }))
            continue
        }

        $paramError = Test-EditorParams -Op $op -Params $params

        if ($null -ne $paramError) {
            Write-EditorResponse -Id $request.id -Op $op -Ok $false -ErrorObject $paramError
            continue
        }

        $outcome = Invoke-EditorOperation -Op $op -Params $params

        Write-EditorResponse -Id $request.id -Op $op -Ok ([bool]$outcome.Ok) -Result $outcome.Result -Warnings @($outcome.Warnings) -ErrorObject $outcome.ErrorObject

        if ($op -eq 'shutdown') {
            break
        }
    }
}
catch {
    [Console]::Error.WriteLine("editor backend failure: $($_.Exception.Message)")
    Write-EditorResponse -Id $script:CurrentRequestId -Op $script:CurrentRequestOp -Ok $false -ErrorObject (New-EditorError -Code 'backend-internal' -Message 'The editor backend encountered an internal error.')
    $exitCode = 1
}

exit $exitCode
