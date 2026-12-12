# SPDX-License-Identifier: MIT
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Port,
    [Parameter(Mandatory)][string]$GptCapture,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$GptSha256,
    [Parameter(Mandatory)][string]$TransferReceipt,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$TransferSha256,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$ascii = [Text.Encoding]::ASCII
$sha = [Security.Cryptography.SHA256]::Create()
$random = [Security.Cryptography.RandomNumberGenerator]::Create()
$serial = $null
$temporary = $null

function ConvertTo-Hex([byte[]]$Bytes) {
    [BitConverter]::ToString($Bytes).Replace('-', '').ToLowerInvariant()
}

function Read-PinnedInput([string]$Path, [int]$Limit, [string]$Digest) {
    $file = Get-Item -LiteralPath $Path
    if ($file -isnot [IO.FileInfo] -or $file.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw 'A regular GPT capture or transfer receipt file is required.'
    }
    $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($stream.Length -lt 1 -or $stream.Length -gt $Limit) { throw 'Verification input exceeds its size limit.' }
        $bytes = [byte[]]::new($stream.Length)
        $position = 0
        while ($position -lt $bytes.Length) {
            $count = $stream.Read($bytes, $position, $bytes.Length - $position)
            if ($count -le 0) { throw 'Verification input is incomplete.' }
            $position += $count
        }
        if ($stream.ReadByte() -ne -1 -or (ConvertTo-Hex ($sha.ComputeHash($bytes))) -cne $Digest) {
            throw 'The GPT capture or transfer receipt differs from its reviewed digest.'
        }
        return ,$bytes
    } finally { $stream.Dispose() }
}

function Read-BootChainLine([int]$TimeoutMs) {
    $line = [Text.StringBuilder]::new()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($line.Length -lt 160) {
        $remaining = $TimeoutMs - $clock.ElapsedMilliseconds
        if ($remaining -le 0) { break }
        $serial.ReadTimeout = [int]$remaining
        $byte = $serial.ReadByte()
        if ($byte -eq 10) { return $line.ToString() }
        if ($byte -lt 32 -or $byte -gt 126) { throw 'Unexpected boot chain capture byte.' }
        [void]$line.Append([char]$byte)
    }
    throw 'The provisioning profile did not return the complete boot chain readback.'
}

try {
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    if ((Test-Path -LiteralPath $destination) -or ![IO.Directory]::Exists([IO.Path]::GetDirectoryName($destination))) {
        throw 'Choose a new readback receipt in an existing directory.'
    }
    $gpt = $ascii.GetString((Read-PinnedInput $GptCapture 65536 $GptSha256)).Split([char]10, 8)
    $journal = $ascii.GetString((Read-PinnedInput $TransferReceipt 8192 $TransferSha256)).Split([char]10)
    if ($journal.Count -ne 7 -or $journal[6] -cne '') { throw 'The shared boot transfer did not finish for this GPT capture.' }
    $events = @(foreach ($line in $journal[0..5]) { ConvertFrom-Json -InputObject $line })
    $start = $events[0]
    if ($events.Count -ne 6 -or $start.schema -ne 1 -or $start.format -cne 'uke-shared-boot-fastboot-write' -or
        $start.event -cne 'started' -or $start.action -cnotin @('install', 'restore') -or $start.slot -cnotin @('a', 'b') -or
        $start.gpt_capture_sha256 -cne $GptSha256 -or $start.reviewed_bundle_sha256 -cnotmatch '^[0-9a-f]{64}$' -or
        $start.android_backup_sha256 -cnotmatch '^[0-9a-f]{64}$' -or $start.boot_chain.Count -ne 3 -or
        $events[5].event -cne 'transfers_complete' -or $events[5].device_bytes_verified -isnot [bool] -or
        $events[5].device_bytes_verified -or $events[5].PSObject.Properties.Name.Count -ne 2) {
        throw 'The shared boot transfer did not finish for this GPT capture.'
    }
    $slot = $start.slot
    if ($gpt.Count -ne 8 -or $gpt[0] -cne 'UKE-GPT-CAPTURE 1' -or
        $gpt[1] -cnotmatch '^(512|4096) [1-9][0-9]{4,11} ([0-9a-f]{64})$') {
        throw 'A bound Uke GPT capture is required.'
    }
    $unit = $Matches[2]
    $challenge = [byte[]]::new(32)
    $random.GetBytes($challenge)
    $nonce = ConvertTo-Hex $challenge
    $expected = @('UKE-BOOTCHAIN-CAPTURE 1', "$slot $unit $nonce")
    $regions = 'protective_mbr', 'primary_header', 'primary_table', 'backup_table', 'backup_header'
    for ($i = 0; $i -lt $regions.Length; $i++) {
        $region = $regions[$i]
        if ($gpt[2 + $i] -cnotmatch "^$region (0|[1-9][0-9]{0,11}) (512|4096|16384) ([0-9a-f]{64})$") {
            throw 'Unexpected GPT region stamp.'
        }
        $expected += "$region $($Matches[3])"
    }
    $roles = 'boot', 'vbmeta', 'vbmeta_system'
    for ($i = 0; $i -lt $roles.Length; $i++) {
        $role = $roles[$i]
        $image = $start.boot_chain[$i]
        if ($image.role -cne $role -or $image.sha256 -cnotmatch '^[0-9a-f]{64}$' -or
            ($image.bytes -isnot [int] -and $image.bytes -isnot [long]) -or
            ($i -eq 0 -and $image.bytes -ne 96MB) -or
            ($i -ne 0 -and ($image.bytes -lt 256 -or $image.bytes -gt 1MB))) {
            throw 'Unexpected boot chain role, size or digest.'
        }
        if ($i -lt 2) {
            $attempt = $events[1 + 2 * $i]
            $ack = $events[2 + 2 * $i]
            $partition = "${role}_$slot"
            if ($attempt.event -cne 'attempt' -or $attempt.partition -cne $partition -or $attempt.sha256 -cne $image.sha256 -or
                $attempt.PSObject.Properties.Name.Count -ne 3 -or $ack.event -cne 'fastboot_acknowledged' -or
                $ack.partition -cne $partition -or $ack.sha256 -cne $image.sha256 -or
                $ack.device_bytes_verified -isnot [bool] -or $ack.device_bytes_verified -or $ack.PSObject.Properties.Name.Count -ne 4) {
                throw 'The transfer receipt lacks the expected Fastboot acknowledgements.'
            }
        }
        $expected += "$role $($image.bytes) $($image.sha256)"
    }
    $expected += 'END BOOTCHAIN1'

    if (-not ('System.IO.Ports.SerialPort' -as [type])) { Add-Type -AssemblyName System.IO.Ports }
    $serial = [IO.Ports.SerialPort]::new($Port, 115200)
    $serial.WriteTimeout = 5000
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $serial.DtrEnable = $true }
    $serial.Open()
    $sizes = $start.boot_chain.bytes -join ' '
    $serial.Write("GET BOOTCHAIN1 $slot $nonce $sizes`n")
    for ($i = 0; $i -lt $expected.Count; $i++) {
        $timeout = if ($i -eq 0) { 170000 } else { 6000 }
        if ((Read-BootChainLine $timeout) -cne $expected[$i]) {
            throw 'The physical boot chain bytes, slot or GPT differ from the verified transfer.'
        }
    }

    $readback = $ascii.GetBytes(($expected -join "`n") + "`n")
    $receipt = [ordered]@{
        schema = 1
        format = 'uke-shared-boot-device-readback'
        action = $start.action
        slot = $slot
        reviewed_bundle_sha256 = $start.reviewed_bundle_sha256
        gpt_capture_sha256 = $GptSha256
        android_backup_sha256 = $start.android_backup_sha256
        unit_identity_sha256 = $unit
        transfer_receipt_sha256 = $TransferSha256
        challenge = $nonce
        readback_sha256 = ConvertTo-Hex ($sha.ComputeHash($readback))
        boot_chain = $start.boot_chain
        device_bytes_verified = $true
    }
    $temporary = "$destination.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes = $ascii.GetBytes(($receipt | ConvertTo-Json -Depth 5 -Compress) + "`n")
    $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    [IO.File]::Move($temporary, $destination)
    $destination
} finally {
    if ($serial) { $serial.Dispose() }
    if ($temporary -and [IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    $sha.Dispose()
    $random.Dispose()
}
