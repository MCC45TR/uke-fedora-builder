# SPDX-License-Identifier: MIT
[CmdletBinding(DefaultParameterSetName = 'Apply')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Apply')][string]$Port,
    [Parameter(Mandatory, ParameterSetName = 'VerifyReadback')][string]$VerifyReadback,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$StageArchive,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$StageDestination,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$WriteFedora,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$WriteReceipt,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$CleanAndroid,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$WriteSharedBoot,
    [Parameter(ParameterSetName = 'VerifyReadback')][switch]$RestoreSharedBoot,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$AndroidBootBackup,
    [Parameter(ParameterSetName = 'VerifyReadback')][string]$BootReceipt,
    [Parameter(Mandatory)][string]$BundlePath,
    [Parameter(Mandatory)][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ReviewedSha256,
    [Parameter(ParameterSetName = 'Apply')][switch]$Resume
)

$ErrorActionPreference = 'Stop'
$encoding = [Text.Encoding]::ASCII

function Read-BoundedFile([string]$Path, [int]$Limit) {
    $item = Get-Item -LiteralPath $Path
    if ($item.PSIsContainer -or $item.LinkType) { throw 'Expected a regular transaction file.' }
    $source = [IO.File]::OpenRead($item.FullName)
    try {
        if ($source.Length -le 0 -or $source.Length -gt $Limit) { throw 'Unexpected transaction file size.' }
        $data = [byte[]]::new([int]$source.Length)
        $offset = 0
        while ($offset -lt $data.Length) {
            $count = $source.Read($data, $offset, $data.Length - $offset)
            if ($count -le 0) { throw 'Incomplete transaction file.' }
            $offset += $count
        }
        if ($source.ReadByte() -ne -1) { throw 'The transaction file changed while reading.' }
        return ,$data
    } finally { $source.Dispose() }
}

function Get-Digest([byte[]]$Data, [int]$Offset = 0, [int]$Length = -1) {
    if ($Length -lt 0) { $Length = $Data.Length - $Offset }
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha256.ComputeHash($Data, $Offset, $Length)).Replace('-', '').ToLowerInvariant()
    } finally { $sha256.Dispose() }
}

$manifestBytes = Read-BoundedFile (Join-Path $BundlePath partition-bundle.json) 32768
if ((Get-Digest $manifestBytes) -cne $ReviewedSha256.ToLowerInvariant()) {
    throw 'The transaction bundle differs from the reviewed digest.'
}
$manifest = [Text.Encoding]::UTF8.GetString($manifestBytes) | ConvertFrom-Json
if ($manifest.schema -ne 1 -or $manifest.format -cne 'uke-pc-partition-bundle' -or
    $manifest.verified_on_regular_image -cne $true -or $manifest.requires_live_identity_binding -cne $true -or
    $manifest.applied_to_device -cne $false -or
    $manifest.action -cnotin 'setup', 'restore-default' -or
    $manifest.gpt_transaction_sha256 -cnotmatch '^[0-9a-f]{64}$') {
    throw 'The transaction manifest is invalid.'
}
$packet = Read-BoundedFile (Join-Path $BundlePath gpt-transaction.bin) (3 * (32768 + 3 * 4096) + 192)
$sha = Get-Digest $packet
if ($sha -cne $manifest.gpt_transaction_sha256) { throw 'The packet differs from the reviewed manifest.' }
$header = $encoding.GetString($packet, 0, [Math]::Min(160, $packet.Length))
$packetHeader = [regex]::Match($header, '\AUKE-GPT-APPLY 1\n(512|4096) ([1-9][0-9]{4,11}) (setup|restore-default) ([0-9a-f]{64})\n')
if (!$packetHeader.Success -or $packetHeader.Groups[3].Value -cne $manifest.action) {
    throw 'The packet does not identify a fitted Uke UFS unit.'
}
$sector = [int]$packetHeader.Groups[1].Value
$capacity = [long]$packetHeader.Groups[2].Value
$unit = $packetHeader.Groups[4].Value
$snapshotSize = 32768 + 3 * $sector
if ($capacity -gt 512GB -or $capacity % $sector -or $capacity / $sector -lt 128 -or
    $packet.Length -ne $packetHeader.Length + 3 * $snapshotSize) {
    throw 'Invalid GPT packet geometry.'
}

function Assert-PayloadPlan {
    if ($manifest.payload_plan_sha256 -cnotmatch '^[a-f0-9]{64}$' -or
        $manifest.state_image_sha256 -cnotmatch '^[a-f0-9]{64}$') {
        throw 'A dual-boot setup requires a verified install payload plan.'
    }
    $payload = Read-BoundedFile (Join-Path $BundlePath payload-plan.json) 32768
    $state = Read-BoundedFile (Join-Path $BundlePath uke_boot_state.img) 4MB
    if ($state.Length -ne 4MB -or (Get-Digest $payload) -cne $manifest.payload_plan_sha256 -or
        (Get-Digest $state) -cne $manifest.state_image_sha256) {
        throw 'The payload plan or boot-state image differs from the reviewed bundle.'
    }
    $plan = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
    if ($plan.schema -ne 1 -or $plan.format -cne 'uke-shared-fastboot-payload-plan' -or
        $plan.archive_sha256 -cne $manifest.archive_sha256 -or
        $plan.boot_state.source.sha256 -cne $manifest.state_image_sha256 -or
        $plan.requires_post_gpt_readback -cne $true -or $plan.shared_boot.requires_installed_android_cohort -cne $true) {
        throw 'The payload plan does not match the reviewed setup.'
    }
    $plan
}

if ($WriteFedora -and $manifest.action -cne 'setup') { throw 'Fedora writes require a reviewed dual-boot setup.' }
$sharedTransfer = $WriteSharedBoot -or $RestoreSharedBoot
if ($sharedTransfer -and $manifest.action -cne 'setup') { throw 'Shared boot transfers require the reviewed split layout.' }
if ($manifest.action -ceq 'setup' -and
    ($sharedTransfer -or $WriteFedora -or $CleanAndroid -or $PSCmdlet.ParameterSetName -eq 'Apply' -or $manifest.payload_plan_sha256)) {
    $payloadPlan = Assert-PayloadPlan
}

function Assert-Capture {
    $observed = Read-BoundedFile $VerifyReadback 65536
    $names = 'protective_mbr', 'primary_header', 'primary_table', 'backup_table', 'backup_header'
    $offsets = 0, $sector, (2 * $sector), ($capacity - $sector - 16384), ($capacity - $sector)
    $lengths = $sector, $sector, 16384, 16384, $sector
    $bodyStart = $packet.Length - $snapshotSize
    $offset = $bodyStart
    $expectedHeader = [Text.StringBuilder]::new("UKE-GPT-CAPTURE 1`n$sector $capacity $unit`n")
    for ($i = 0; $i -lt 5; $i++) {
        $checksum = Get-Digest $packet $offset $lengths[$i]
        [void]$expectedHeader.Append("$($names[$i]) $($offsets[$i]) $($lengths[$i]) $checksum`n")
        $offset += $lengths[$i]
    }
    $headerBytes = $encoding.GetBytes($expectedHeader.ToString())
    $expected = [byte[]]::new($headerBytes.Length + $snapshotSize)
    [Array]::Copy($headerBytes, 0, $expected, 0, $headerBytes.Length)
    [Array]::Copy($packet, $bodyStart, $expected, $headerBytes.Length, $snapshotSize)
    if ($observed.Length -ne $expected.Length -or (Get-Digest $observed) -cne (Get-Digest $expected)) {
        throw 'The post-write UFS capture differs from the reviewed target GPT or unit identity.'
    }
    Get-Digest $observed
}

function Invoke-FastbootQuery([string[]]$Words) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $client
    # These read-only commands use literal keys and the validated Fastboot serial.
    $info.Arguments = $Words -join ' '
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.CreateNoWindow = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(10000)) {
            try { $process.Kill() } catch [InvalidOperationException] {}
            throw 'Fastboot readback timed out.'
        }
        if ($process.ExitCode -ne 0) { throw 'Fastboot readback failed.' }
        ($stdout.Result + "`n" + $stderr.Result) -split '\r?\n'
    } finally { $process.Dispose() }
}

function Read-FastbootVariable([string]$Key) {
    $escapedKey = [regex]::Escape($Key)
    $lines = Invoke-FastbootQuery @('-s', $enrolledSerial, 'getvar', $Key)
    $values = @(foreach ($line in $lines) {
        if ("$line" -cmatch "^(?:\(bootloader\) )?${escapedKey}:\s*(.+)$") { $Matches[1].Trim() }
    })
    if ($values.Length -ne 1) { throw "Missing or ambiguous Fastboot value for $Key." }
    $values[0]
}

function Assert-Bootloader {
    $devices = Invoke-FastbootQuery @('devices')
    $observed = @(foreach ($line in $devices) {
        if ("$line" -cmatch '^(\S+)\s+fastboot(?:\s|$)') { $Matches[1] }
    })
    if ($observed.Length -ne 1 -or $observed[0] -cne $enrolledSerial -or
        (Read-FastbootVariable product) -cne 'uke' -or (Read-FastbootVariable is-userspace) -cne 'no' -or
        (Read-FastbootVariable unlocked) -cne 'yes' -or (Read-FastbootVariable slot-count) -cne '2' -or
        (Read-FastbootVariable snapshot-update-status) -cne 'none') {
        throw 'Expected the enrolled unlocked Uke bootloader with no pending Android snapshot.'
    }
}

function Assert-PartitionSize([string]$Label, [long]$Capacity) {
    $size = [regex]::Match((Read-FastbootVariable "partition-size:$Label"), '^0[xX]0*([0-9a-fA-F]{1,12})$')
    if (!$size.Success -or [Convert]::ToInt64($size.Groups[1].Value, 16) -ne $Capacity) {
        throw "Fastboot reported a different capacity for $Label."
    }
}

function Clear-AndroidUserdata([long]$Capacity) {
    if ($manifest.action -ceq 'setup') {
        $data = $payloadPlan.android_userdata
        if ($data.partition -cne 'userdata' -or $data.operation -cne 'recreate' -or
            $data.filesystem -cne 'f2fs' -or $data.partition_bytes -ne $Capacity) {
            throw 'The reviewed Android userdata operation is missing.'
        }
    }
    if ((Read-FastbootVariable 'has-slot:userdata') -cne 'no') { throw 'Fastboot userdata must be unslotted.' }
    Write-Host 'Bu işlem Android userdata bölümündeki dosyaları ve uygulama verilerini siler.'
    if ((Read-Host 'Yedekleri doğruladıktan sonra ERASE ANDROID USERDATA yazın') -cne 'ERASE ANDROID USERDATA') {
        throw 'Cancelled.'
    }
    Assert-Bootloader
    if ((Read-FastbootVariable current-slot) -cne $slot -or (Read-FastbootVariable 'has-slot:userdata') -cne 'no') {
        throw 'The bootloader or Android userdata target changed before the erase.'
    }
    Assert-PartitionSize userdata $Capacity
    $receipt = [IO.File]::Open($CleanAndroid, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        function Save-EraseEvent($Entry) {
            $text = ($Entry | ConvertTo-Json -Compress) + "`n"
            $bytes = $encoding.GetBytes($text)
            $receipt.Write($bytes, 0, $bytes.Length)
            $receipt.Flush($true)
        }
        Save-EraseEvent @{
            schema=1; format='uke-android-userdata-erase'; reviewed_bundle_sha256=$ReviewedSha256.ToLowerInvariant()
            gpt_capture_sha256=$captureDigest; partition='userdata'; partition_bytes=$Capacity
            active_slot=$slot; event='erase_started'
        }
        try {
            $info = [Diagnostics.ProcessStartInfo]::new()
            $info.FileName = $client
            $info.Arguments = "-s $enrolledSerial erase userdata"
            $info.UseShellExecute = $false
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $info.CreateNoWindow = $true
            $process = [Diagnostics.Process]::Start($info)
            try {
                $stdout = $process.StandardOutput.ReadToEndAsync()
                $stderr = $process.StandardError.ReadToEndAsync()
                if (!$process.WaitForExit(300000)) {
                    try { $process.Kill() } catch [InvalidOperationException] {}
                    throw 'Fastboot Android erase timed out.'
                }
                $reply = $stdout.Result + "`n" + $stderr.Result
                if ($process.ExitCode -ne 0 -or $reply -cnotmatch "(?m)^Erasing\s+'userdata'\s+OKAY") {
                    throw "Fastboot did not acknowledge erasing Android userdata.`n$reply"
                }
            } finally { $process.Dispose() }
        } catch {
            Save-EraseEvent @{event='erase_not_acknowledged'}
            throw
        }
        Save-EraseEvent @{event='fastboot_acknowledged'; device_bytes_verified=$false}
    } finally { $receipt.Dispose() }
    Assert-Bootloader
    if ((Read-FastbootVariable current-slot) -cne $slot) { throw 'Lost the enrolled Uke after the erase.' }
    Write-Host "Android userdata silindi. Yazma kaydı: $CleanAndroid"
}

function Send-SharedBoot {
    $action = if ($RestoreSharedBoot) { 'restore' } else { 'install' }
    $cohortSha = $payloadPlan.shared_boot.receipt_sha256
    $backup = Get-Item -LiteralPath $AndroidBootBackup
    if (!$backup.PSIsContainer -or $backup.LinkType -or $cohortSha -cnotmatch '^[0-9a-f]{64}$') {
        throw 'A verified Android boot backup is required.'
    }
    $backupBytes = Read-BoundedFile (Join-Path $backup.FullName receipt.json) 8192
    $backupDigest = Get-Digest $backupBytes
    $record = $encoding.GetString($backupBytes) | ConvertFrom-Json
    $text = Read-BoundedFile (Join-Path $backup.FullName readback.txt) 8192
    $lines = $encoding.GetString($text).Split([char]10)
    $roles = 'boot', 'vbmeta', 'vbmeta_system'
    if ($record.schema -ne 1 -or $record.format -cne 'uke-installed-android-slot' -or
        $record.image_prefixes_verified -cne $true -or $record.slot -cne $slot -or
        $record.unit_identity_sha256 -cne $unit -or $record.gpt_capture_sha256 -cne $captureDigest -or
        $record.cohort_sha256 -cne $cohortSha -or $record.capture_sha256 -cne (Get-Digest $text) -or
        $record.challenge -cnotmatch '^[0-9a-f]{64}$' -or
        ($record.boot_chain.role -join ',') -cne ($roles -join ',') -or
        $lines.Count -ne 24 -or $lines[0] -cne 'UKE-ANDROID-CAPTURE 2' -or
        $lines[1] -cne "$slot $unit $($record.challenge)" -or $lines[-2] -cne 'END ANDROID2' -or $lines[-1] -cne '') {
        throw 'The Android boot backup belongs to a different installation or slot.'
    }
    $stage = $null
    if ($WriteSharedBoot) {
        $stage = Get-Item -LiteralPath $WriteSharedBoot
        if (!$stage.PSIsContainer -or $stage.LinkType) { throw 'Reviewed shared boot staging is required.' }
        $cohortBytes = Read-BoundedFile (Join-Path $stage.FullName shared-android-cohort.json) 32768
        if ((Get-Digest $cohortBytes) -cne $cohortSha) { throw 'The staged Android cohort differs from the reviewed release.' }
        $cohort = $encoding.GetString($cohortBytes) | ConvertFrom-Json
        $stagedBytes = Read-BoundedFile (Join-Path $stage.FullName staged-payloads.json) 32768
        $staged = $encoding.GetString($stagedBytes) | ConvertFrom-Json
        $shared = @($staged.files | Where-Object { $_.phase -ceq 'shared-boot' })
        if ($staged.schema -ne 1 -or $staged.format -cne 'uke-shared-payload-staging' -or
            $staged.reviewed_bundle_sha256 -cne $ReviewedSha256.ToLowerInvariant() -or
            $staged.payload_plan_sha256 -cne $manifest.payload_plan_sha256 -or
            $staged.archive_sha256 -cne $manifest.archive_sha256 -or $staged.receipt_sha256 -cne $cohortSha -or
            $staged.requires_post_gpt_readback -cne $true -or $staged.requires_installed_android_cohort -cne $true -or
            $cohort.schema_version -ne 1 -or $cohort.evidence_class -cne 'source-built' -or
            $cohort.boot_profile -cne 'systemd-shared-v1' -or $shared.Count -ne 3 -or
            @($payloadPlan.shared_boot.images).Count -ne 3) {
            throw 'The staged shared boot images differ from the reviewed plan.'
        }
    }

    $opened = @()
    $bootChain = @()
    try {
        for ($i = 0; $i -lt $roles.Length; $i++) {
            $role = $roles[$i]
            $old = $record.boot_chain[$i]
            $bytes = $old.bytes
            if (($bytes -isnot [int] -and $bytes -isnot [long]) -or
                ($role -ceq 'boot' -and $bytes -ne 96MB) -or
                ($role -cne 'boot' -and ($bytes -lt 4096 -or $bytes -gt 1MB -or $bytes % 4096)) -or
                $old.member -cne "$role.img" -or $old.sha256 -cnotmatch '^[0-9a-f]{64}$' -or
                $lines[$lines.Count - 5 + $i] -cne "$role $bytes $($old.sha256)") {
                throw "Invalid Android backup record for $role."
            }
            $target = "${role}_$slot"
            if ((Read-FastbootVariable "has-slot:$role") -cne 'yes') { throw "Expected a slotted $role partition." }
            Assert-PartitionSize $target $bytes
            $oldFile = Get-Item -LiteralPath (Join-Path $backup.FullName $old.member)
            if ($oldFile -isnot [IO.FileInfo] -or $oldFile.LinkType -or $oldFile.Length -ne $bytes -or
                (Get-FileHash -LiteralPath $oldFile.FullName -Algorithm SHA256).Hash.ToLowerInvariant() -cne $old.sha256) {
                throw "The Android backup differs for $role."
            }
            $file = $oldFile
            $length = $bytes
            $digest = $old.sha256
            if ($stage) {
                $member = "shared-$role.img"
                $planEntries = @($payloadPlan.shared_boot.images | Where-Object { $_.partition -ceq $role })
                $stageEntries = @($shared | Where-Object { $_.partition -ceq $role })
                if ($planEntries.Count -ne 1 -or $stageEntries.Count -ne 1) { throw "Unexpected staged role $role." }
                $plan = $planEntries[0]
                $entry = $stageEntries[0]
                $roleImage = "$role.img"
                $length = $plan.source.stored_bytes
                $digest = $plan.source.sha256
                if ($plan.operation -cne 'flash' -or $plan.source.kind -cne 'zip-member' -or
                    $plan.source.member -cne $member -or $entry.member -cne $member -or $entry.file -cne $member -or
                    $entry.sha256 -cne $digest -or $entry.stored_bytes -ne $length -or
                    $digest -cnotmatch '^[0-9a-f]{64}$' -or $cohort.images.$roleImage -cne $digest -or
                    $cohort.image_bytes.$roleImage -ne $length -or ($length -isnot [int] -and $length -isnot [long]) -or
                    ($role -ceq 'boot' -and $length -ne 96MB) -or
                    ($role -cne 'boot' -and ($length -lt 256 -or $length -gt 8192))) {
                    throw "The staged image differs from the reviewed plan for $role."
                }
                if ($role -ceq 'vbmeta_system' -and $lines[11] -cne "$role $length $digest") {
                    throw 'The installed Android child does not match the signed shared boot.'
                }
                $file = Get-Item -LiteralPath (Join-Path $stage.FullName $member)
            }
            if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $length -gt $bytes) {
                throw "Invalid image file for $role."
            }
            $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $opened += @{ Role=$role; Target=$target; Capacity=$bytes; File=$file.FullName; Stream=$stream; Digest=$digest }
            if ($stream.Length -ne $length -or
                (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $digest) {
                throw "The selected image differs for $role."
            }
            if ($role -ceq 'vbmeta_system') {
                $length = $old.bytes
                $digest = $old.sha256
            }
            $bootChain += @{role=$role; bytes=$length; sha256=$digest}
        }
        # The capture already verified the installed child. Transfer the boot image and its root metadata.
        $targets = @($opened | Where-Object { $_.Role -cne 'vbmeta_system' })
        $phrase = if ($RestoreSharedBoot) { 'RESTORE ANDROID BOOT' } else { 'WRITE SHARED BOOT' }
        Write-Host "Fastboot yazma hedefleri: $($targets.Target -join ', ')"
        if ((Read-Host "Onaylamak için $phrase yazın") -cne $phrase) { throw 'Cancelled.' }
        $log = [IO.File]::Open($BootReceipt, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            function Save-BootEvent($Record) {
                $entry = $encoding.GetBytes(($Record | ConvertTo-Json -Compress) + "`n")
                $log.Write($entry, 0, $entry.Length)
                $log.Flush($true)
            }
            Save-BootEvent @{
                schema=1; format='uke-shared-boot-fastboot-write'; action=$action; slot=$slot
                reviewed_bundle_sha256=$ReviewedSha256.ToLowerInvariant()
                gpt_capture_sha256=$captureDigest; android_backup_sha256=$backupDigest; boot_chain=$bootChain; event='started'
            }
            foreach ($image in $targets) {
                Assert-Bootloader
                if ((Read-FastbootVariable current-slot) -cne $slot -or
                    (Read-FastbootVariable "has-slot:$($image.Role)") -cne 'yes') {
                    throw "The bootloader or slot changed before writing $($image.Target)."
                }
                Assert-PartitionSize $image.Target $image.Capacity
                $image.Stream.Position = 0
                if ((Get-FileHash -InputStream $image.Stream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $image.Digest) {
                    throw "The selected image changed for $($image.Target)."
                }
                Save-BootEvent @{event='attempt'; partition=$image.Target; sha256=$image.Digest}
                try {
                    & $client -s $enrolledSerial flash $image.Target $image.File
                    if ($LASTEXITCODE -ne 0) {
                        throw "Fastboot did not acknowledge $($image.Target). Use the verified Android boot backup before rebooting."
                    }
                } catch {
                    Save-BootEvent @{event='write_failed'; partition=$image.Target}
                    throw
                }
                Save-BootEvent @{event='fastboot_acknowledged'; partition=$image.Target; sha256=$image.Digest; device_bytes_verified=$false}
            }
            Assert-Bootloader
            if ((Read-FastbootVariable current-slot) -cne $slot) { throw 'The bootloader changed after the shared boot transfers.' }
            Save-BootEvent @{event='transfers_complete'; device_bytes_verified=$false}
        } finally { $log.Dispose() }
        Write-Host "Fastboot açılış yazımlarını onayladı. Yazma kaydı: $BootReceipt"
    } finally {
        foreach ($image in $opened) { $image.Stream.Dispose() }
    }
}

function Write-FedoraImages {
    $dir = Get-Item -LiteralPath $WriteFedora
    if (!$dir.PSIsContainer -or $dir.LinkType -or (Test-Path -LiteralPath $WriteReceipt)) {
        throw 'Choose existing staged images and a new Fedora write receipt.'
    }
    $raw = Read-BoundedFile (Join-Path $dir.FullName staged-payloads.json) 32768
    $staged = [Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json
    if ($staged.schema -ne 1 -or $staged.format -cne 'uke-shared-payload-staging' -or
        $staged.reviewed_bundle_sha256 -cne $ReviewedSha256.ToLowerInvariant() -or
        $staged.payload_plan_sha256 -cne $manifest.payload_plan_sha256 -or
        $staged.archive_sha256 -cne $manifest.archive_sha256 -or $staged.requires_post_gpt_readback -cne $true -or
        $staged.requires_installed_android_cohort -cne $true) {
        throw 'The staged payload receipt differs from the reviewed setup.'
    }

    $fedora = @{linux = 'userdata.img'; linux_boot = 'linux_boot.img'; esp = 'esp.img'; fedora_rescue = 'fedora_rescue.img'; linux_swap = 'linux_swap.img'}
    $expectedRoles = @($reviewed.Keys | Where-Object { $_ -cin $fedora.Keys })
    $items = @($payloadPlan.fedora) + @($payloadPlan.boot_state)
    $assets = @($staged.files | Where-Object phase -CIn 'fedora', 'boot-state')
    if ($items.Count -ne ($expectedRoles.Count + 1) -or $assets.Count -ne $items.Count) {
        throw 'The Fedora payload set differs from the reviewed partition layout.'
    }

    $opened = [Collections.Generic.List[object]]::new()
    $used = @{}
    try {
        foreach ($item in $items) {
            $label = $item.partition
            if ($label -ceq 'uke_boot_state') {
                if ($item.source.kind -cne 'verified-bundle' -or $item.source.file -cne 'uke_boot_state.img' -or
                    $item.source.stored_bytes -ne 4MB -or $item.source.sha256 -cne $manifest.state_image_sha256) {
                    throw 'The boot-state image differs from the reviewed bundle.'
                }
                $member = 'uke_boot_state.img'
                $file = $member
                $phase = 'boot-state'
            } elseif ($label -ceq 'linux_swap') {
                $member = $fedora[$label]
                if ($label -cnotin $expectedRoles -or $item.source.kind -cne 'verified-bundle' -or
                    $item.source.file -cne $member -or $item.source.stored_bytes -ne 4096 -or $reviewed[$label] -lt 1GB) {
                    throw 'The swap header differs from the reviewed bundle.'
                }
                $file = $member
                $phase = 'fedora'
            } else {
                if ($label -cnotin $expectedRoles -or $item.source.kind -cne 'zip-member' -or
                    $item.source.member -cne $fedora[$label] -or
                    ($item.source.expanded_bytes -isnot [int] -and $item.source.expanded_bytes -isnot [long]) -or
                    $item.source.expanded_bytes -le 0 -or $item.source.expanded_bytes -gt $reviewed[$label]) {
                    throw 'The staged Fedora file differs from the reviewed partition layout.'
                }
                $member = $fedora[$label]
                $file = if ($label -ceq 'linux') { 'linux.img' } else { $member }
                $phase = 'fedora'
            }
            if ($used.ContainsKey($label) -or $item.operation -cne 'flash' -or
                $item.partition_bytes -ne $reviewed[$label] -or $item.source.sha256 -cnotmatch '^[a-f0-9]{64}$' -or
                ($item.source.stored_bytes -isnot [int] -and $item.source.stored_bytes -isnot [long]) -or
                $item.source.stored_bytes -le 0 -or $item.source.stored_bytes -gt 16GB) {
                throw 'Invalid Fedora write target or image size.'
            }
            $used.Add($label, $true)
            $stage = @($assets | Where-Object partition -CEQ $label)
            if ($stage.Count -ne 1 -or $stage[0].phase -cne $phase -or $stage[0].member -cne $member -or
                $stage[0].file -cne $file -or $stage[0].stored_bytes -ne $item.source.stored_bytes -or
                $stage[0].sha256 -cne $item.source.sha256) {
                throw "The staged payload receipt differs for $label."
            }

            $entry = Get-Item -LiteralPath (Join-Path $dir.FullName $file)
            if ($entry.PSIsContainer -or $entry.LinkType) { throw "Missing staged image for $label." }
            $stream = [IO.File]::Open($entry.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $path = if ($IsLinux) { "/proc/$PID/fd/$($stream.SafeFileHandle.DangerousGetHandle().ToInt64())" } else { $entry.FullName }
            $opened.Add(@{Label=$label; Stream=$stream; Path=$path; Sha=$item.source.sha256; Capacity=$reviewed[$label]})
            if ($stream.Length -ne $item.source.stored_bytes -or
                (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $item.source.sha256) {
                throw "The staged image differs for $label."
            }
            if ((Read-FastbootVariable "has-slot:$label") -cne 'no') {
                throw "Fastboot did not identify $label as an unslotted partition."
            }
            Assert-PartitionSize $label $reviewed[$label]
        }

        Write-Host "Fastboot yazma hedefleri: $($opened.Label -join ', ')"
        if ((Read-Host 'Onaylamak için WRITE FEDORA yazın') -cne 'WRITE FEDORA') { throw 'Cancelled.' }
        Assert-Bootloader
        if ((Read-FastbootVariable current-slot) -cne $slot) { throw 'The bootloader changed before writing.' }
        $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WriteReceipt)
        $receipt = [IO.File]::Open($destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            $writer = [IO.StreamWriter]::new($receipt, [Text.UTF8Encoding]::new($false), 1024, $true)
            try {
                function Add-WriteEvent($Entry) {
                    $writer.WriteLine(($Entry | ConvertTo-Json -Depth 4 -Compress))
                    $writer.Flush()
                    $receipt.Flush($true)
                }
                Add-WriteEvent @{
                    schema=1; format='uke-fedora-fastboot-write'; reviewed_bundle_sha256=$ReviewedSha256.ToLowerInvariant()
                    gpt_transaction_sha256=$sha; gpt_capture_sha256=$captureDigest; active_slot=$slot; event='started'
                }
                foreach ($image in $opened) {
                    $label = $image.Label
                    Assert-Bootloader
                    if ((Read-FastbootVariable current-slot) -cne $slot -or
                        (Read-FastbootVariable "has-slot:$label") -cne 'no') {
                        throw "The bootloader or the target changed before writing $label."
                    }
                    Assert-PartitionSize $label $image.Capacity
                    $image.Stream.Position = 0
                    if ((Get-FileHash -InputStream $image.Stream -Algorithm SHA256).Hash.ToLowerInvariant() -cne $image.Sha) {
                        throw "The staged image changed before writing $label."
                    }
                    Add-WriteEvent @{event='attempt'; partition=$label; sha256=$image.Sha}
                    try {
                        & $client -s $enrolledSerial flash $label $image.Path
                        if ($LASTEXITCODE -ne 0) { throw "Fastboot did not acknowledge the write to $label." }
                    } catch {
                        Add-WriteEvent @{event='write_failed'; partition=$label}
                        throw
                    }
                    Add-WriteEvent @{event='fastboot_acknowledged'; partition=$label; sha256=$image.Sha; device_bytes_verified=$false}
                }
                Assert-Bootloader
                if ((Read-FastbootVariable current-slot) -cne $slot) { throw 'The bootloader changed after the Fedora writes.' }
                Add-WriteEvent @{event='transfers_complete'; device_bytes_verified=$false}
            } finally { $writer.Dispose() }
        } finally { $receipt.Dispose() }
        Write-Host "Fastboot Fedora yazımlarını onayladı. Yazma kaydı: $destination"
    } finally {
        foreach ($image in $opened) { $image.Stream.Dispose() }
    }
}

function Assert-Fastboot {
    $client = if ($env:FASTBOOT) { $env:FASTBOOT } else { 'fastboot' }
    $client = (Get-Command -Name $client -CommandType Application | Select-Object -First 1).Path
    $enrolledSerial = $manifest.serial
    if ($enrolledSerial -cnotmatch '^[A-Za-z0-9._-]{1,128}$') { throw 'Invalid enrolled Fastboot serial.' }
    $reviewed = @{}
    foreach ($row in $manifest.new_rows) {
        if ($row.role -cnotin 'userdata', 'linux', 'uke_boot_state', 'linux_boot', 'esp', 'linux_swap', 'fedora_rescue' -or
            $row.role -cne $row.label -or $reviewed.ContainsKey($row.label) -or
            ($row.bytes -isnot [long] -and $row.bytes -isnot [int]) -or $row.bytes -le 0 -or $row.bytes -gt 512GB) {
            throw 'Invalid reviewed GPT partition list.'
        }
        $reviewed.Add($row.label, $row.bytes)
    }
    if (!$reviewed.ContainsKey('userdata') -or
        ($manifest.action -ceq 'setup' -and (!$reviewed.ContainsKey('linux') -or $reviewed.uke_boot_state -ne 4MB)) -or
        ($manifest.action -ceq 'restore-default' -and $reviewed.Count -ne 1)) {
        throw 'Invalid reviewed GPT partition list.'
    }
    Assert-Bootloader
    $slot = Read-FastbootVariable current-slot
    if ($slot -cnotin 'a', 'b') { throw 'Unexpected Fastboot slot.' }
    foreach ($label in $reviewed.Keys) { Assert-PartitionSize $label $reviewed[$label] }
    Assert-Bootloader
    if ((Read-FastbootVariable current-slot) -cne $slot) { throw 'The bootloader slot changed during verification.' }
    Write-Host "GPT okuması ve Fastboot bölüm boyutları doğrulandı ($sha)."
    if ($CleanAndroid) { Clear-AndroidUserdata $reviewed.userdata }
    if ($WriteFedora) { Write-FedoraImages }
    if ($sharedTransfer) { Send-SharedBoot }
}

if ($PSCmdlet.ParameterSetName -eq 'VerifyReadback') {
    if ([bool]$StageArchive -ne [bool]$StageDestination) { throw 'Choose the reviewed ZIP and a new staging directory.' }
    if ([bool]$WriteFedora -ne [bool]$WriteReceipt -or ($WriteFedora -and $StageArchive)) {
        throw 'Choose the staged images and a new Fedora write receipt.'
    }
    if ($CleanAndroid -and ($WriteFedora -or $StageArchive -or (Test-Path -LiteralPath $CleanAndroid))) {
        throw 'Choose a new Android userdata erase receipt.'
    }
    if (($sharedTransfer -and (!$AndroidBootBackup -or !$BootReceipt -or $CleanAndroid -or $WriteFedora -or $StageArchive -or
        ($WriteSharedBoot -and $RestoreSharedBoot) -or (Test-Path -LiteralPath $BootReceipt))) -or
        (!$sharedTransfer -and ($AndroidBootBackup -or $BootReceipt))) {
        throw 'Choose a verified Android boot backup and a new shared boot transfer receipt.'
    }
    $captureDigest = Assert-Capture
    Assert-Fastboot
    if ($StageArchive) {
        & (Join-Path $PSScriptRoot stage-shared-payloads.ps1) -Archive $StageArchive -BundlePath $BundlePath `
            -ReviewedSha256 $ReviewedSha256 -OutputPath $StageDestination
    }
    return
}

$phrase = if ($manifest.action -ceq 'setup') { 'ERASE USERDATA' } else { 'RESTORE DEFAULT' }
$command = if ($Resume) { 'RESUME' } else { 'APPLY' }
Write-Host 'Bu işlem bölüm tablosunu değiştirir. Android userdata silinecektir.'
if ((Read-Host "Yedekleri doğruladıktan sonra onay için $phrase yazın") -cne $phrase) { throw 'Cancelled.' }

if ($PSVersionTable.PSEdition -eq 'Core') { Add-Type -AssemblyName System.IO.Ports }
$serial = [IO.Ports.SerialPort]::new($Port, 115200)
try {
    $serial.ReadTimeout = 180000
    $serial.WriteTimeout = 15000
    $serial.DtrEnable = $true
    $serial.Open()
    $stream = $serial.BaseStream
    $request = $encoding.GetBytes("$command GPT1 $sha $($packet.Length)`n$phrase`n")
    $stream.Write($request, 0, $request.Length)
    $stream.Write($packet, 0, $packet.Length)
    $response = [Text.StringBuilder]::new()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        if ($timer.Elapsed.TotalSeconds -ge 180) { throw 'Timed out waiting for the GPT result.' }
        $serial.ReadTimeout = [Math]::Max(1, 180000 - [int]$timer.ElapsedMilliseconds)
        $byte = $serial.ReadByte()
        if ($byte -eq 10) { break }
        if ($byte -lt 32 -or $byte -gt 126 -or $response.Length -ge 240) { throw 'Invalid GPT response.' }
        [void]$response.Append([char]$byte)
    }
    if ($response.ToString() -cne "OK GPT1 $sha") { throw "GPT application was not verified: $response" }
    Write-Host "GPT yazıldı ve iki kopya tablette doğrulandı ($sha)."
} catch {
    throw "$($_.Exception.Message) Verify the tablet GPT before retrying."
} finally { $serial.Dispose() }
