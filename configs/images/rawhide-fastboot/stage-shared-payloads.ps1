# SPDX-License-Identifier: MIT
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Archive,
    [Parameter(Mandatory)][string]$BundlePath,
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ReviewedSha256,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false, $true)

function Get-RegularFile([string]$Path) {
    $item = Get-Item -LiteralPath $Path
    if ($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Expected a regular input file.'
    }
    $item
}

function Read-ReviewedMetadata([string]$Path, [string]$Expected) {
    $item = Get-RegularFile $Path
    $source = [IO.File]::OpenRead($item.FullName)
    try {
        if ($source.Length -le 0 -or $source.Length -gt 32768) { throw 'Unexpected install metadata size.' }
        $reader = [IO.BinaryReader]::new($source)
        try {
            $bytes = $reader.ReadBytes(32769)
            if ($bytes.Length -gt 32768) { throw 'Unexpected install metadata size.' }
        } finally { $reader.Dispose() }
    } finally { $source.Dispose() }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $actual = [BitConverter]::ToString($sha256.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    } finally { $sha256.Dispose() }
    if ($actual -cne $Expected) { throw 'The install metadata differs from the reviewed digest.' }
    $utf8.GetString($bytes) | ConvertFrom-Json
}

function Assert-Digest([string]$Digest) {
    if ($Digest -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid reviewed payload digest.' }
}

function Test-PositiveBytes($Bytes, [long]$Maximum) {
    ($Bytes -is [long] -or $Bytes -is [int]) -and $Bytes -gt 0 -and $Bytes -le $Maximum
}

function New-Selection($Image, [string]$Phase, [string]$Member) {
    Assert-Digest $Image.source.sha256
    if (!(Test-PositiveBytes $Image.source.stored_bytes 16GB)) { throw 'Invalid stored payload size.' }
    $file = if ($Image.partition -ceq 'linux') { 'linux.img' } else { $Member }
    [ordered]@{
        phase = $Phase; partition = $Image.partition; member = $Member; file = $file
        stored_bytes = [long]$Image.source.stored_bytes; sha256 = $Image.source.sha256
    }
}

$reviewSha = $ReviewedSha256.ToLowerInvariant()
$bundle = Read-ReviewedMetadata (Join-Path $BundlePath partition-bundle.json) $reviewSha
if ($bundle.schema -ne 1 -or $bundle.format -cne 'uke-pc-partition-bundle' -or $bundle.action -cne 'setup' -or
    $bundle.requires_live_identity_binding -cne $true -or $bundle.verified_on_regular_image -cne $true -or
    $bundle.applied_to_device -cne $false) { throw 'The bundle is not a reviewed dual-boot setup.' }
foreach ($digest in $bundle.archive_sha256, $bundle.payload_plan_sha256, $bundle.state_image_sha256) {
    Assert-Digest $digest
}
$plan = Read-ReviewedMetadata (Join-Path $BundlePath payload-plan.json) $bundle.payload_plan_sha256
if ($plan.schema -ne 1 -or $plan.format -cne 'uke-shared-fastboot-payload-plan' -or
    $plan.archive_sha256 -cne $bundle.archive_sha256 -or $plan.requires_post_gpt_readback -cne $true -or
    $plan.shared_boot.requires_installed_android_cohort -cne $true) {
    throw 'The payload plan differs from the reviewed partition bundle.'
}
Assert-Digest $plan.shared_boot.receipt_sha256

$fedora = @{linux = 'userdata.img'; linux_boot = 'linux_boot.img'; esp = 'esp.img'; fedora_rescue = 'fedora_rescue.img'; linux_swap = 'linux_swap.img'}
$capacities = @{}
foreach ($row in $bundle.new_rows) {
    $role = $row.role
    if ($role -cin $fedora.Keys -or $role -ceq 'uke_boot_state') {
        if ($role -cne $row.label -or $capacities.ContainsKey($role) -or !(Test-PositiveBytes $row.bytes 512GB)) {
            throw 'Invalid reviewed Fedora partition list.'
        }
        $capacities.Add($role, $row.bytes)
    }
}
if (!$capacities.ContainsKey('linux') -or $capacities.uke_boot_state -ne 4MB) { throw 'Required Fedora partitions are absent.' }
$files = [Collections.Generic.List[object]]::new()
$seen = @{}
foreach ($image in $plan.fedora) {
    $role = $image.partition
    if ($role -cnotin $fedora.Keys -or !$capacities.ContainsKey($role) -or $seen.ContainsKey($role) -or
        $image.operation -cne 'flash' -or $image.partition_bytes -ne $capacities[$role]) {
        throw 'The selected Fedora payload differs from the reviewed layout.'
    }
    if ($role -ceq 'linux_swap') {
        if ($image.source.kind -cne 'verified-bundle' -or $image.source.file -cne $fedora[$role] -or
            $image.source.stored_bytes -ne 4096 -or $capacities[$role] -lt 1GB) {
            throw 'The swap header differs from the reviewed layout.'
        }
    } elseif ($image.source.kind -cne 'zip-member' -or $image.source.member -cne $fedora[$role] -or
        !(Test-PositiveBytes $image.source.expanded_bytes $capacities[$role])) {
        throw 'The selected Fedora image differs from the reviewed layout.'
    }
    $seen.Add($role, $true)
    $files.Add((New-Selection $image 'fedora' $fedora[$role]))
}
if ($seen.Count -ne $capacities.Count - 1) { throw 'An image is absent for a selected Fedora partition.' }

$state = $plan.boot_state
if ($state.partition -cne 'uke_boot_state' -or $state.operation -cne 'flash' -or $state.source.kind -cne 'verified-bundle' -or
    $state.source.file -cne 'uke_boot_state.img' -or $state.source.sha256 -cne $bundle.state_image_sha256 -or
    $state.source.stored_bytes -ne 4MB -or $state.partition_bytes -ne 4MB) {
    throw 'The boot-state image differs from the partition bundle.'
}
$files.Add((New-Selection $state 'boot-state' 'uke_boot_state.img'))
$boot = @{boot = 'shared-boot.img'; vbmeta = 'shared-vbmeta.img'; vbmeta_system = 'shared-vbmeta_system.img'}
$seen.Clear()
foreach ($image in $plan.shared_boot.images) {
    $role = $image.partition
    if ($role -cnotin $boot.Keys -or $seen.ContainsKey($role) -or $image.operation -cne 'flash' -or
        $image.source.kind -cne 'zip-member' -or $image.source.member -cne $boot[$role]) {
        throw 'Invalid shared boot image selection.'
    }
    $entry = New-Selection $image 'shared-boot' $boot[$role]
    if (($role -ceq 'boot' -and $entry.stored_bytes -ne 96MB) -or
        ($role -cne 'boot' -and ($entry.stored_bytes -lt 256 -or $entry.stored_bytes -gt 8192))) {
        throw 'Invalid shared boot image size.'
    }
    $seen.Add($role, $true)
    $files.Add($entry)
}
if ($seen.Count -ne 3) { throw 'The reviewed shared boot set is incomplete.' }

function Get-ZipMember([string]$Name, [long]$ExpectedLength) {
    $entries = @($zip.Entries | Where-Object FullName -CEQ $Name)
    if ($entries.Count -ne 1 -or $entries[0].Length -le 0 -or
        ($entries[0].ExternalAttributes -band 0xf0000000) -ne 0x80000000 -or
        ($ExpectedLength -gt 0 -and $entries[0].Length -ne $ExpectedLength)) {
        throw "Missing, duplicated or invalid ZIP member $Name."
    }
    $entries[0]
}

function Write-VerifiedPayload([IO.Stream]$Source, [string]$File, [long]$Bytes, [string]$Digest) {
    $path = Join-Path $work $File
    try {
        $target = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $buffer = [byte[]]::new(1MB)
            $remaining = $Bytes
            while ($remaining -gt 0) {
                $count = $Source.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $remaining))
                if ($count -le 0) { throw "Incomplete payload $File." }
                $target.Write($buffer, 0, $count)
                $remaining -= $count
            }
            if ($Source.ReadByte() -ne -1) { throw "Unexpected extra bytes in $File." }
            $target.Flush($true)
        } finally { $target.Dispose() }
    } finally { $Source.Dispose() }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Digest) {
        throw "Extracted bytes differ for $File."
    }
}

$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$parent = Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($destination))
if ($parent -isnot [IO.DirectoryInfo] -or (Test-Path -LiteralPath $destination)) {
    throw 'Choose a new staging directory in an existing local directory.'
}
$archiveFile = Get-RegularFile $Archive
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archiveStream = [IO.File]::OpenRead($archiveFile.FullName)
try {
    if ((Get-FileHash -InputStream $archiveStream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $bundle.archive_sha256) {
        throw 'The ZIP differs from the reviewed install plan.'
    }
    $archiveStream.Position = 0
    $zip = [IO.Compression.ZipArchive]::new($archiveStream, [IO.Compression.ZipArchiveMode]::Read, $true)
    try {
        $receipt = Get-ZipMember 'shared-android-cohort.json' 0
        if ($receipt.Length -gt 32768) { throw 'Unexpected Android cohort receipt size.' }
        $needed = 1GB + 65536 + $receipt.Length + ($files | Measure-Object -Property stored_bytes -Sum).Sum
        if ($null -eq $parent.PSDrive.Free -or $parent.PSDrive.Free -lt $needed) {
            throw 'Insufficient space for selected images and the local reserve.'
        }
        $work = Join-Path $parent.FullName ".uke-payloads-$([Guid]::NewGuid().ToString('N'))"
        if (Test-Path -LiteralPath $work) { throw 'The private staging directory already exists.' }
        $null = [IO.Directory]::CreateDirectory($work)
        try {
            foreach ($entry in $files) {
                if ($entry.phase -ceq 'boot-state' -or $entry.partition -ceq 'linux_swap') {
                    $member = Get-RegularFile (Join-Path $BundlePath $entry.member)
                    $source = [IO.File]::OpenRead($member.FullName)
                } else {
                    $member = Get-ZipMember $entry.member $entry.stored_bytes
                    $source = $member.Open()
                }
                Write-VerifiedPayload $source $entry.file $entry.stored_bytes $entry.sha256
            }
            Write-VerifiedPayload $receipt.Open() $receipt.FullName $receipt.Length $plan.shared_boot.receipt_sha256
            $result = [ordered]@{
                schema = 1; format = 'uke-shared-payload-staging'
                reviewed_bundle_sha256 = $reviewSha; payload_plan_sha256 = $bundle.payload_plan_sha256
                requires_post_gpt_readback = $true; requires_installed_android_cohort = $true
                archive_sha256 = $bundle.archive_sha256; receipt_sha256 = $plan.shared_boot.receipt_sha256
                files = $files.ToArray()
            }
            [IO.File]::WriteAllText((Join-Path $work 'staged-payloads.json'), ($result | ConvertTo-Json -Depth 5), $utf8)
            [IO.Directory]::Move($work, $destination)
        } finally {
            if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
        }
    } finally { $zip.Dispose() }
} finally { $archiveStream.Dispose() }
Write-Output $destination
