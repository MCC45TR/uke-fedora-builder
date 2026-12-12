# SPDX-License-Identifier: MIT
[CmdletBinding(DefaultParameterSetName = 'Serial')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Serial')][string]$Port,
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$CaptureFile,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$serial = $null
$source = $null
$packet = [IO.MemoryStream]::new()
$sha256 = [Security.Cryptography.SHA256]::Create()
$encoding = [Text.Encoding]::ASCII
$clock = [Diagnostics.Stopwatch]::StartNew()

function Read-UkeLine {
    $line = [Text.StringBuilder]::new()
    while ($line.Length -lt 128 -and $clock.Elapsed.TotalSeconds -lt 20) {
        $byte = $source.ReadByte()
        if ($byte -eq 10) {
            $value = $line.ToString()
            $encoded = $encoding.GetBytes($value + "`n")
            $packet.Write($encoded, 0, $encoded.Length)
            return $value
        }
        if ($byte -lt 32 -or $byte -gt 126) { throw 'Invalid or incomplete GPT capture header.' }
        [void]$line.Append([char]$byte)
    }
    throw 'GPT capture header exceeded the length or time limit.'
}

try {
    if ($PSCmdlet.ParameterSetName -eq 'Serial') {
        Add-Type -AssemblyName System.IO.Ports
        $serial = [IO.Ports.SerialPort]::new($Port, 115200)
        $serial.ReadTimeout = 5000
        $serial.WriteTimeout = 5000
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { $serial.DtrEnable = $true }
        $serial.Open()
        $source = $serial.BaseStream
        $request = $encoding.GetBytes("GET GPT1`n")
        $source.Write($request, 0, $request.Length)
    } else {
        $source = [IO.File]::OpenRead((Get-Item -LiteralPath $CaptureFile).FullName)
        if ($source.Length -gt 65536) { throw 'GPT capture exceeds the size limit.' }
    }

    if ((Read-UkeLine) -cne 'UKE-GPT-CAPTURE 1') { throw 'Unsupported GPT capture protocol.' }
    $geometry = Read-UkeLine
    if ($geometry -cnotmatch '^(512|4096) ([1-9][0-9]{4,11}) (-|[0-9a-f]{64})$') {
        throw 'Invalid GPT capture geometry or unit identity.'
    }
    $sector = [int]$Matches[1]
    $capacity = [long]$Matches[2]
    if ($capacity -gt 512GB -or $capacity % $sector -or $capacity / $sector -lt 128) {
        throw 'GPT capture capacity is out of range.'
    }
    $names = 'protective_mbr', 'primary_header', 'primary_table', 'backup_table', 'backup_header'
    $offsets = 0, $sector, (2 * $sector), ($capacity - $sector - 16384), ($capacity - $sector)
    $lengths = $sector, $sector, 16384, 16384, $sector
    $hashes = @()
    for ($i = 0; $i -lt 5; $i++) {
        $region = (Read-UkeLine).Split(' ')
        if ($region.Count -ne 4 -or $region[0] -cne $names[$i] -or
            $region[1] -cne [string]$offsets[$i] -or $region[2] -cne [string]$lengths[$i] -or
            $region[3] -cnotmatch '^[0-9a-f]{64}$') {
            throw 'Unexpected GPT capture region.'
        }
        $hashes += $region[3]
    }
    for ($i = 0; $i -lt 5; $i++) {
        $data = [byte[]]::new($lengths[$i])
        $offset = 0
        while ($offset -lt $data.Length) {
            if ($clock.Elapsed.TotalSeconds -ge 20) { throw 'GPT capture timed out.' }
            $count = $source.Read($data, $offset, $data.Length - $offset)
            if ($count -le 0) { throw 'Incomplete GPT capture region.' }
            $offset += $count
        }
        $actual = [BitConverter]::ToString($sha256.ComputeHash($data)).Replace('-', '').ToLowerInvariant()
        if ($actual -cne $hashes[$i]) { throw 'Captured GPT bytes differ from the declared checksum.' }
        $packet.Write($data, 0, $data.Length)
    }
    if ($PSCmdlet.ParameterSetName -eq 'File' -and $source.ReadByte() -ne -1) { throw 'Extra GPT capture bytes.' }
    $destination = [IO.File]::Open($OutputPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $packet.WriteTo($destination)
        $destination.Flush($true)
    } finally { $destination.Dispose() }
} finally {
    if ($source) { $source.Dispose() }
    if ($serial) { $serial.Dispose() }
    $packet.Dispose()
    $sha256.Dispose()
}
