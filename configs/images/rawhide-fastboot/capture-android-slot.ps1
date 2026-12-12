# SPDX-License-Identifier: MIT
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Port,
    [Parameter(Mandatory)][string]$GptCapture,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$GptSha256,
    [Parameter(Mandatory)][ValidateSet('a', 'b')][string]$Slot,
    [Parameter(Mandatory)][string]$AndroidCohort,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$CohortSha256,
    [Parameter(Mandatory)][string]$OutputPath,
    [switch]$BackupBootChain
)

$ErrorActionPreference = 'Stop'
$ascii = [Text.Encoding]::ASCII
$sha = [Security.Cryptography.SHA256]::Create()
$serial = $null
$random = [Security.Cryptography.RandomNumberGenerator]::Create()
$slot = $slot.ToLowerInvariant()
$work = $null

function ConvertTo-Hex([byte[]]$Bytes) {
    [BitConverter]::ToString($Bytes).Replace('-', '').ToLowerInvariant()
}

function Read-PinnedInput([string]$Path, [int]$Limit, [string]$Digest) {
    $file = Get-Item -LiteralPath $Path
    if ($file -isnot [IO.FileInfo] -or $file.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw 'A regular captured GPT or release inventory file is required.'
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
            throw 'The GPT capture or release inventory differs from its reviewed digest.'
        }
        return ,$bytes
    } finally { $stream.Dispose() }
}

function Read-SlotLine {
    $line = [Text.StringBuilder]::new()
    while ($line.Length -lt 160) {
        $byte = $serial.ReadByte()
        if ($byte -eq 10) { return $line.ToString() }
        if ($byte -lt 32 -or $byte -gt 126) { throw 'Unexpected Android slot capture byte.' }
        [void]$line.Append([char]$byte)
    }
    throw 'The Android slot capture line is too long.'
}

function Save-BootImage([string]$Member, [long]$Length, [string]$Digest) {
    $destination = Join-Path $work $Member
    $file = [IO.File]::Open($destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $buffer = [byte[]]::new(256KB)
        $remaining = $Length
        while ($remaining -gt 0 -and $clock.Elapsed.TotalSeconds -lt 100) {
            $count = $serial.Read($buffer, 0, [int][Math]::Min($remaining, $buffer.Length))
            if ($count -le 0) { throw "Android $Member backup was interrupted." }
            $file.Write($buffer, 0, $count)
            $remaining -= $count
        }
        if ($remaining -ne 0) { throw "Android $Member backup timed out." }
        $file.Flush($true)
        $file.Position = 0
        if ((ConvertTo-Hex ($sha.ComputeHash($file))) -cne $Digest) {
            throw "Android $Member backup bytes differed from the device digest."
        }
    } finally { $file.Dispose() }
}

try {
    $gpt = $ascii.GetString((Read-PinnedInput $GptCapture 65536 $GptSha256)).Split([char]10, 8)
    $cohort = $ascii.GetString((Read-PinnedInput $AndroidCohort 32768 $CohortSha256)) | ConvertFrom-Json
    if ($gpt.Count -ne 8 -or $gpt[0] -cne 'UKE-GPT-CAPTURE 1' -or
        $gpt[1] -cnotmatch '^(512|4096) [1-9][0-9]{4,11} ([0-9a-f]{64})$') {
        throw 'A bound Uke GPT capture is required.'
    }
    $unit = $Matches[2]
    if ($cohort.schema_version -ne 1 -or $cohort.evidence_class -cne 'source-built' -or
        $cohort.boot_profile -cne 'systemd-shared-v1') { throw 'Invalid Android release inventory.' }
    $challenge = [byte[]]::new(32)
    $random.GetBytes($challenge)
    $nonce = ConvertTo-Hex $challenge
    $version = if ($BackupBootChain) { 2 } else { 1 }
    $expected = @("UKE-ANDROID-CAPTURE $version", "$slot $unit $nonce")
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    if (Test-Path -LiteralPath $destination) { throw 'Choose a new receipt or boot backup directory.' }
    if ($BackupBootChain) {
        $parent = [IO.Path]::GetDirectoryName($destination)
        if (![IO.Directory]::Exists($parent) -or
            [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destination)).AvailableFreeSpace -lt (1GB + 98MB)) {
            throw 'The local boot backup destination has insufficient free space.'
        }
        $work = Join-Path $parent ('.uke-boot-backup-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($work)
    }
    $regions = 'protective_mbr', 'primary_header', 'primary_table', 'backup_table', 'backup_header'
    for ($i = 0; $i -lt $regions.Length; $i++) {
        $region = $regions[$i]
        if ($gpt[2 + $i] -cnotmatch "^$region (0|[1-9][0-9]{0,11}) (512|4096|16384) ([0-9a-f]{64})$") {
            throw 'Unexpected GPT region stamp.'
        }
        $expected += "$region $($Matches[3])"
    }
    $roles = 'dtbo', 'init_boot', 'vendor_boot', 'recovery', 'vbmeta_system', 'odm', 'product', 'system',
             'system_dlkm', 'system_ext', 'vendor', 'vendor_dlkm'
    $lengths = foreach ($role in $roles) {
        $name = "$role.img"
        $length = $cohort.image_bytes.$name
        $digest = $cohort.images.$name
        if (($length -isnot [int] -and $length -isnot [long]) -or $length -lt 1 -or
            $length -gt 32GB -or $digest -cnotmatch '^[0-9a-f]{64}$') {
            throw "The exact Android image size or digest is missing for $role."
        }
        $expected += "$role $length $digest"
        $length
    }
    if (-not ('System.IO.Ports.SerialPort' -as [type])) { Add-Type -AssemblyName System.IO.Ports }
    $serial = [IO.Ports.SerialPort]::new($Port, 115200)
    $serial.ReadTimeout = 175000
    $serial.WriteTimeout = 5000
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $serial.DtrEnable = $true }
    $serial.Open()
    $serial.Write("GET ANDROID$version $slot $nonce $($lengths -join ' ')`n")
    [string[]]$actual = foreach ($line in $expected) {
        $observed = Read-SlotLine
        if ($observed -cne $line) { throw 'The installed Android images, slot or GPT differ from the release.' }
        $serial.ReadTimeout = 6000
        $observed
    }
    $bootChain = @()
    if ($BackupBootChain) {
        foreach ($role in 'boot', 'vbmeta', 'vbmeta_system') {
            $line = Read-SlotLine
            if ($line -cnotmatch "^$role ([1-9][0-9]{3,8}) ([0-9a-f]{64})$") { throw 'Invalid Android boot backup header.' }
            $length = [long]$Matches[1]
            if (($role -ceq 'boot' -and $length -ne 96MB) -or
                ($role -cne 'boot' -and ($length -lt 4096 -or $length -gt 1MB -or $length % 4096))) {
                throw "Unexpected Android $role partition size."
            }
            $bootChain += [ordered]@{ role=$role; member="$role.img"; sha256=$Matches[2]; bytes=$length }
            $actual += $line
        }
        $serial.ReadTimeout = 10000
        foreach ($image in $bootChain) { Save-BootImage $image.member $image.bytes $image.sha256 }
        $serial.ReadTimeout = 6000
    }
    $marker = Read-SlotLine
    if ($marker -cne "END ANDROID$version") { throw 'The device did not finish the Android slot capture.' }
    $actual += $marker
    $readback = $ascii.GetBytes(($actual -join "`n") + "`n")
    $capture = ConvertTo-Hex ($sha.ComputeHash($readback))
    $record = [ordered]@{
        schema = 1
        format = 'uke-installed-android-slot'
        slot = $slot
        unit_identity_sha256 = $unit
        challenge = $nonce
        gpt_capture_sha256 = $GptSha256
        cohort_sha256 = $CohortSha256
        capture_sha256 = $capture
        image_prefixes_verified = $true
    }
    $receiptPath = $destination
    if ($BackupBootChain) {
        $record['boot_chain'] = $bootChain
        $receiptPath = Join-Path $work 'receipt.json'
        [IO.File]::WriteAllBytes((Join-Path $work 'readback.txt'), $readback)
    }
    $bytes = $ascii.GetBytes(($record | ConvertTo-Json -Depth 4 -Compress) + "`n")
    $out = [IO.File]::Open($receiptPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $out.Write($bytes, 0, $bytes.Length)
        $out.Flush($true)
    } finally { $out.Dispose() }
    if ($BackupBootChain) { [IO.Directory]::Move($work, $destination) }
} finally {
    if ($serial) { $serial.Dispose() }
    if ($work -and [IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
    $sha.Dispose()
    $random.Dispose()
}
