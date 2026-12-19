# SPDX-License-Identifier: MIT
param([string]$Archive, [string]$ReleaseSha256, [ValidateSet('capture', 'write')][string]$BootProfile,
      [switch]$Preview, [string]$ResumeDirectory, [switch]$ResumeGpt)

$ErrorActionPreference = 'Stop'
if ($Preview -and $BootProfile) { throw 'Choose the capture or write provisioning profile without -Preview.' }
if ($ResumeGpt -and !$ResumeDirectory) { throw 'Specify -ResumeDirectory with -ResumeGpt.' }
if ($ResumeDirectory -and ($Preview -or $BootProfile)) { throw 'Resume the installation without -Preview or -BootProfile.' }
if (!$Archive) { $Archive = Read-Host 'Fedora Fastboot ZIP' }
if (!$ReleaseSha256) { $ReleaseSha256 = Read-Host 'SHA-256 from the trusted release receipt' }
if ($ReleaseSha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'A release SHA-256 is required.' }
$Archive = (Get-Item -LiteralPath $Archive).FullName
function Confirm-UkeArchiveSha256 {
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Archive).Hash -ne $ReleaseSha256) {
        throw 'ZIP digest differs from the release receipt.'
    }
}
Confirm-UkeArchiveSha256
if ($ResumeDirectory) {
    $mode = if ($ResumeGpt) { 'resume-gpt' } else { 'resume' }
    & (Join-Path $PSScriptRoot 'install-shared-fastboot.ps1') -Archive $Archive -ReleaseSha256 ($ReleaseSha256.ToLowerInvariant()) `
        -RequestDirectory (Get-Item -LiteralPath $ResumeDirectory).FullName -OriginalCapture '-' -ResumeAction $mode
    exit 0
}

function Get-SparseMemberBytes([string]$Member) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $entries = @($zip.Entries | Where-Object FullName -CEQ $Member)
        if ($entries.Count -ne 1 -or $entries[0].Length -lt 28) {
            throw "The ZIP does not contain a unique sparse image named $Member."
        }
        $reader = [IO.BinaryReader]::new($entries[0].Open())
        try {
            if (($reader.ReadBytes(16) -join ' ') -cne '58 255 38 237 1 0 0 0 28 0 12 0 0 16 0 0') {
                throw "Invalid sparse image header for $Member."
            }
            $blocks = $reader.ReadUInt32()
            $chunks = $reader.ReadUInt32()
            $null = $reader.ReadUInt32()
            if (!$blocks -or $blocks -gt (512GB / 4096) -or !$chunks) {
                throw "Invalid expanded sparse image capacity for $Member."
            }
            [long]$blocks * 4096
        } finally { $reader.Dispose() }
    } finally { $zip.Dispose() }
}

if (!$BootProfile) {
    Write-Host @'
1. Yalnızca Fedora
2. Android + Fedora
3. Stok düzene dön
'@
    $Mode = Read-Host 'Select installation mode'
    if ($Mode -notin '1', '2', '3') { throw 'Unknown installation mode.' }
}

$Fastboot = if ($env:FASTBOOT) { $env:FASTBOOT } else { 'fastboot' }
function Get-FastbootSerials {
    $devices = & $Fastboot devices
    if ($LASTEXITCODE -ne 0) { throw 'Fastboot device discovery failed.' }
    foreach ($line in $devices) {
        if ($line -match '^([A-Za-z0-9._-]{1,128})\s+fastboot\s*$') { $Matches[1] }
    }
}

function Get-UkeHostBackupInventory($Item, [string]$RelativePath) {
    if ($RelativePath -match '[\x00-\x1f]' -or
        ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Cannot verify the host entry $RelativePath."
    }
    if ($Item.PSIsContainer) {
        "D`t$RelativePath"
        foreach ($entry in Get-ChildItem -LiteralPath $Item.FullName -Force) {
            Get-UkeHostBackupInventory $entry "$RelativePath/$($entry.Name)"
        }
    } else {
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Item.FullName).Hash.ToLowerInvariant()
        "F`t$($Item.Length)`t$hash`t$RelativePath"
    }
}

function Backup-UkeAndroidFolders([string]$Device, [string]$Directory, [string[]]$Folders) {
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $verification = Join-Path $Directory '.verification'
    $null = [IO.Directory]::CreateDirectory($verification)
    $helper = Join-Path $verification 'android-backup-manifest.sh'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $entries = @($zip.Entries | Where-Object { $_.FullName -ceq 'android-backup-manifest.sh' })
        if ($entries.Count -ne 1 -or $entries[0].Length -ne 1030) { throw 'Cannot read the backup verifier from the ZIP.' }
        $source = $entries[0].Open()
        try {
            $target = [IO.File]::Open($helper, [IO.FileMode]::CreateNew)
            try { $source.CopyTo($target) } finally { $target.Dispose() }
        } finally { $source.Dispose() }
    } finally { $zip.Dispose() }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $helper).Hash -ne '2883537a13b8106e65a35b5d733b0f9106e30a83ad8dc83ea7afd3c0688e1812') {
        throw 'Backup verifier digest differs from the installer.'
    }

    $script = [IO.File]::ReadAllText($helper, $encoding)
    $previousEncoding = [Console]::OutputEncoding
    $OutputEncoding = $encoding
    try {
        [Console]::OutputEncoding = $encoding
        $verified = foreach ($folder in $Folders) {
            [string[]]$android = @($script | & adb -s $Device shell -T -e none "cd /sdcard && sh -s -- $folder")
            if ($LASTEXITCODE -ne 0 -or $android.Count -eq 0) { throw "Cannot inventory Android $folder. Review the backup at $Directory." }
            [Array]::Sort($android, [StringComparer]::Ordinal)
            $androidPath = Join-Path $verification "$folder.android.tsv"
            $androidText = [string]::Join("`n", $android) + "`n"
            [IO.File]::WriteAllText($androidPath, $androidText, $encoding)
            $required = 1GB
            foreach ($line in $android) {
                if ($line -cmatch "^D`t[^`t]+$") { continue }
                if ($line -cnotmatch "^F`t([0-9]{1,16})`t[0-9a-f]{64}`t[^`t]+$") {
                    throw "Invalid Android inventory for $folder."
                }
                $required += [long]$Matches[1]
            }
            $available = (Get-Item -LiteralPath $Directory).PSDrive.Free
            if ($null -eq $available -or $available -lt $required) {
                throw "Insufficient space for the logical size of Android $folder and reserve."
            }
            $copy = Join-Path $Directory $folder
            & adb -s $Device pull -a "/sdcard/$folder" $copy | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "Backup interrupted. Inspect the partial copy at $Directory." }
            [string[]]$local = @(Get-UkeHostBackupInventory (Get-Item -LiteralPath $copy) $folder)
            [Array]::Sort($local, [StringComparer]::Ordinal)
            $localText = [string]::Join("`n", $local) + "`n"
            [IO.File]::WriteAllText((Join-Path $verification "$folder.host.tsv"), $localText, $encoding)
            if (![string]::Equals($androidText, $localText, [StringComparison]::Ordinal)) {
                throw "Backup contents differ for $folder. Inspect the copy at $Directory."
            }
            $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $androidPath).Hash.ToLowerInvariant()
            "$hash  $folder.android.tsv"
        }
        $manifestList = Join-Path $verification 'verified.sha256'
        [IO.File]::WriteAllText($manifestList, ([string]::Join("`n", $verified) + "`n"), $encoding)
        $receipt = [ordered]@{
            schema = 1
            format = 'uke-android-shared-files-backup'
            serial = $Device
            manifest_list_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $manifestList).Hash.ToLowerInvariant()
        }
        [IO.File]::WriteAllText((Join-Path $verification 'receipt.json'), ($receipt | ConvertTo-Json), $encoding)
    } finally { [Console]::OutputEncoding = $previousEncoding }
    Write-Host "Android shared files copied and verified at $Directory."
}

$Serials = @(Get-FastbootSerials)
if ($env:UKE_EXPECTED_FASTBOOT_SERIAL -and ($Serials.Length -ne 1 -or $Serials[0] -cne $env:UKE_EXPECTED_FASTBOOT_SERIAL)) {
    throw 'Connect the enrolled tablet in bootloader Fastboot mode.'
}
if ($Serials.Length -eq 0) {
    $devices = & adb devices
    if ($LASTEXITCODE -ne 0) { throw 'ADB device discovery failed.' }
    $Serials = @(foreach ($line in $devices) {
        if ($line -match '^([A-Za-z0-9._-]{1,128})\s+device\s*$') { $Matches[1] }
    })
    if ($Serials.Length -ne 1) { throw 'Connect exactly one authorized device in ADB or Fastboot mode.' }
    $product = & adb -s $Serials[0] shell getprop ro.product.device
    if ($LASTEXITCODE -ne 0 -or "$product".Trim() -cne 'uke') { throw 'ADB did not identify this device as Uke.' }
    $backupFolders = @(switch (Read-Host 'Copy Android shared files before reboot? 1. DCIM  2. Download  3. Both  4. Skip  5. Documents') {
        '1' { 'DCIM' }
        '2' { 'Download' }
        '3' { 'DCIM'; 'Download' }
        '4' {}
        '5' { 'Documents' }
        default { throw 'Invalid backup choice.' }
    })
    if ($backupFolders.Length -gt 0) {
        $parent = Get-Item -LiteralPath (Read-Host 'Existing backup destination directory')
        if (!$parent.PSIsContainer -or $parent.PSProvider.Name -ne 'FileSystem' -or $null -eq $parent.PSDrive.Free) {
            throw 'Choose an existing local backup directory.'
        }
        $required = 1GB
        foreach ($folder in $backupFolders) {
            $usage = & adb -s $Serials[0] shell du -sk "/sdcard/$folder"
            if ($LASTEXITCODE -ne 0 -or "$usage" -notmatch '^(\d{1,12})\s+') {
                throw "Cannot measure Android $folder."
            }
            $required += ([long]$Matches[1] * 1KB)
        }
        if ($parent.PSDrive.Free -lt $required) { throw 'Insufficient backup space and reserve.' }
        $backup = Join-Path $parent.FullName "uke-android-backup-$([guid]::NewGuid().ToString('N'))"
        $null = [IO.Directory]::CreateDirectory($backup)
        Backup-UkeAndroidFolders $Serials[0] $backup $backupFolders
    }
    if ((Read-Host 'Reboot the ADB device into bootloader Fastboot? Type YES') -cne 'YES') { throw 'Cancelled.' }
    & adb -s $Serials[0] reboot bootloader
    if ($LASTEXITCODE -ne 0) { throw 'ADB reboot failed.' }
    $null = Read-Host 'Press Enter when the device shows the Fastboot screen.'
    $Reconnected = @(Get-FastbootSerials)
    if ($Reconnected.Length -ne 1 -or $Reconnected[0] -cne $Serials[0]) {
        throw 'Fastboot did not report the same device serial.'
    }
}
if ($Serials.Length -ne 1) { throw 'Connect exactly one Fastboot device.' }
$Serial = $Serials[0]

function Get-FastbootVariable([string]$Key) {
    $escapedKey = [regex]::Escape($Key)
    # Fastboot prints successful getvar responses on stderr.
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = & $Fastboot -s $Serial getvar $Key 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Fastboot did not provide $Key." }
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    $values = @(foreach ($line in $lines) {
        if ("$line" -match "^(?:\(bootloader\) )?${escapedKey}:\s*(.+)$") { $Matches[1].Trim() }
    })
    if ($values.Length -ne 1) { throw "Missing or ambiguous Fastboot value for $Key." }
    $values[0]
}

function Assert-UkeBootloader {
    $observed = @(Get-FastbootSerials)
    if ($observed.Length -ne 1 -or $observed[0] -cne $Serial -or
        (Get-FastbootVariable 'product') -cne 'uke' -or (Get-FastbootVariable 'is-userspace') -cne 'no' -or
        (Get-FastbootVariable 'slot-count') -cne '2' -or (Get-FastbootVariable 'snapshot-update-status') -cne 'none') {
        throw 'Expected the same Uke bootloader with two slots and no pending Android snapshot.'
    }
}

Assert-UkeBootloader
if ($BootProfile) {
    if ((Get-FastbootVariable 'unlocked') -cne 'yes') { throw 'The provisioning image requires an unlocked bootloader.' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $profileName = $BootProfile.ToLowerInvariant()
    $member = "provision-$profileName.img"
    $receipt = "provision-$profileName.json"
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        foreach ($name in 'manifest.json', $receipt, $member) {
            $entries = @($zip.Entries | Where-Object FullName -CEQ $name)
            if ($entries.Count -ne 1) { throw 'The ZIP does not contain a unique provisioning image and receipt.' }
            if ($name -ceq $member) { $imageEntry = $entries[0]; continue }
            if ($entries[0].Length -gt 128KB) { throw 'The provisioning metadata exceeds its size limit.' }
            $reader = [IO.StreamReader]::new($entries[0].Open())
            try { $record = ConvertFrom-Json -InputObject $reader.ReadToEnd() } finally { $reader.Dispose() }
            if ($name -ceq $receipt) { $imageReceipt = $record } else { $manifest = $record }
        }
        $release = $manifest.kernel_release
        $asset = $manifest.shared_install_assets.provisioning.$profileName
        if ($release -cnotmatch '^[0-9]+[.][0-9]+[.][0-9]+-[1-9][0-9]*-unstable$' -or
            $asset.boot -cne $member -or $asset.receipt -cne $receipt -or
            $imageReceipt.schema_version -ne 1 -or $imageReceipt.profile -cne $profileName -or
            $imageReceipt.release -cne $release -or $imageReceipt.sha256 -cnotmatch '^[0-9a-f]{64}$' -or
            $imageReceipt.bytes -ne 96MB -or $imageEntry.Length -ne 96MB) {
            throw 'The provisioning image differs from its release receipt.'
        }
        $temp = [IO.Path]::GetTempPath()
        if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($temp)).AvailableFreeSpace -lt (1GB + 96MB)) {
            throw 'Insufficient space for the provisioning image and reserve.'
        }
        $path = Join-Path $temp ('uke-provision-' + [Guid]::NewGuid().ToString('N') + '.img')
        $target = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $source = $imageEntry.Open()
            try { $source.CopyTo($target) } finally { $source.Dispose() }
        } finally { $target.Dispose() }
        if ((Get-Item -LiteralPath $path).Length -ne 96MB -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash -ine $imageReceipt.sha256) {
            throw 'The provisioning image differs from its release receipt.'
        }
        Assert-UkeBootloader
        if ((Get-FastbootVariable 'unlocked') -cne 'yes') { throw 'The provisioning image requires an unlocked bootloader.' }
        & $Fastboot -s $Serial boot $path
        if ($LASTEXITCODE -ne 0) { throw 'Fastboot could not start the provisioning image.' }
    } finally {
        $zip.Dispose()
        if ($path -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    exit
}
function Get-PartitionBytes([string]$Label) {
    $hex = [regex]::Match((Get-FastbootVariable "partition-size:$Label"), '^0[xX]0*([0-9a-fA-F]{1,12})$')
    if (!$hex.Success) { throw "Invalid capacity for $Label." }
    $bytes = [Convert]::ToInt64($hex.Groups[1].Value, 16)
    if ($bytes -le 0 -or $bytes -gt 512GB) { throw "Invalid capacity for $Label." }
    $bytes
}

$StockCapacities = @(0x73d7700000, 0x37d7700000, 0x1a767fb000)
$UserdataBytes = Get-PartitionBytes userdata
if ($Mode -ne '3' -and $UserdataBytes -notin $StockCapacities) {
    throw 'This userdata capacity does not match a supported stock layout.'
}

function Add-TentativePartition([string]$Label, [string]$Filesystem, [string]$Prompt,
                                [long]$MinimumMiB, [long]$MaximumMiB, [ref]$Budget) {
    $entered = if ($Label -eq 'esp') { '512' } else { Read-Host "$Prompt ($($Budget.Value) MiB available)" }
    if (!$entered) { $entered = '0' }
    if ($entered -cnotmatch '^(0|[1-9][0-9]{0,5})$') { throw "Invalid MiB value for $Label." }
    $size = [long]$entered
    if ($size -eq 0 -and $Label -ne 'linux') { return }
    if ($size -lt $MinimumMiB -or $size -gt $MaximumMiB -or $size -gt $Budget.Value) {
        throw "$Label must use $MinimumMiB to $MaximumMiB MiB and fit the space remaining for Fedora."
    }
    if ($Label -in 'linux_boot', 'esp', 'fedora_rescue' -and (Get-SparseMemberBytes "$Label.img") -gt ($size * 1MB)) {
        throw "The $Label image exceeds the selected partition size."
    }
    $Budget.Value -= $size
    Write-Host "  ${Label}: $size MiB"
    [ordered]@{ role = $Label; size = [string]$size; unit = 'MiB'; filesystem = $Filesystem }
}

if ($Mode -ne '1') {
    Write-Host 'Temiz kurulum Android userdata içeriğini siler.'
    $Partitions = @()
    $StockManifestHash = ''
    $OriginalCapture = '-'
    if ($Mode -eq '2') {
        $Action = 'setup'
        $RootMinimumMiB = [long][math]::Max(40960, [math]::Ceiling((Get-SparseMemberBytes 'userdata.img') / 1MB))
        $UserdataMiB = [long][math]::Floor($UserdataBytes / 1MB)
        $OriginalBudget = $UserdataMiB - 65536 - 4
        $Budget = $OriginalBudget
        if ($Budget -lt ($RootMinimumMiB + 512)) { throw 'Not enough space for the Fedora ZIP and Android userdata.' }
        Write-Host "Fedora ve ek bölümler için en çok $Budget MiB. Android için en az 64 GiB kalır."
        Write-Host '  uke_boot_state: 4 MiB (açılış tercihleri ve güncelleme kaydı)'
        $Partitions = @(Add-TentativePartition linux ext4 "Fedora kökü (sistem ve dosyalar), MiB [en az $RootMinimumMiB]" $RootMinimumMiB ($Budget - 512) ([ref]$Budget))
        $Partitions += @(Add-TentativePartition esp fat32 'Required EFI system partition' 512 512 ([ref]$Budget))
        switch (Read-Host 'İsteğe bağlı ek bölümleri ayarlamak ister misiniz? [e/H]') {
            'e' {
                $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
                try { $archiveNames = @($zip.Entries.FullName) } finally { $zip.Dispose() }
                $Partitions += @(
                    if (@($archiveNames -ceq 'linux_boot.img').Count -eq 1) {
                        Add-TentativePartition linux_boot ext4 'Ayrı /boot (Fedora boot dosyaları), MiB [boş: atla]' 512 $Budget ([ref]$Budget)
                    }
                    Add-TentativePartition linux_swap linux-swap 'Ayrı swap (sabit takas alanı), MiB [boş: Fedora swap dosyası]' 1024 $Budget ([ref]$Budget)
                    if (@($archiveNames -ceq 'fedora_rescue.img').Count -eq 1) {
                        Add-TentativePartition fedora_rescue raw 'Fedora kurtarma (bağımsız kurtarma imajı), MiB [boş: atla]' 1 $Budget ([ref]$Budget)
                    }
                )
            }
            'h' {}
            '' {}
            default { throw 'E veya H girin.' }
        }
        $ProjectedUserdataMiB = $UserdataMiB - ($OriginalBudget - $Budget + 4)
        if (($ProjectedUserdataMiB * 1MB) -in $StockCapacities) {
            throw 'Choose a size that does not leave a stock userdata capacity.'
        }
        Write-Host "Android userdata için yaklaşık $ProjectedUserdataMiB MiB kalır."
    } else {
        $Action = 'restore-default'
        if ($UserdataBytes -in $StockCapacities) { throw 'Stock userdata capacity is already present.' }
        if ((Get-PartitionBytes uke_boot_state) -ne 4MB) { throw 'Unexpected shared boot state capacity.' }
        $null = Get-PartitionBytes linux
        $OriginalBackup = Get-Item -LiteralPath (Read-Host 'Orijinal Uke GPT yedeğinin dizini')
        if (!$OriginalBackup.PSIsContainer -or $OriginalBackup.PSProvider.Name -ne 'FileSystem') {
            throw 'A native original GPT backup is required for the stock restore preview.'
        }
        $OriginalCapture = $OriginalBackup.FullName
        if ((Test-Path -LiteralPath (Join-Path $OriginalBackup.FullName 'capture.json') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $OriginalBackup.FullName 'gpt') -PathType Container)) {
            $OriginalBackup = Get-Item -LiteralPath (Join-Path $OriginalBackup.FullName 'gpt')
        } elseif ($OriginalBackup.Name -ceq 'gpt' -and $OriginalBackup.Parent -and
                  (Test-Path -LiteralPath (Join-Path $OriginalBackup.Parent.FullName 'capture.json') -PathType Leaf)) {
            $OriginalCapture = $OriginalBackup.Parent.FullName
        }
        foreach ($file in 'manifest.json', 'partition-table.json', 'SHA256SUMS') {
            $entry = Get-Item -LiteralPath (Join-Path $OriginalBackup.FullName $file)
            if ($entry.PSIsContainer -or !$entry.Length) { throw 'The original GPT backup is incomplete.' }
        }
        $StockManifestHash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $OriginalBackup.FullName 'manifest.json')).Hash.ToLowerInvariant()
    }
    $Destination = Get-Item -LiteralPath (Read-Host 'İstek ve doğrulama kaydı için mevcut dizin')
    if (!$Destination.PSIsContainer -or $Destination.PSProvider.Name -ne 'FileSystem') { throw 'Choose an existing local directory.' }
    Assert-UkeBootloader
    if ((Get-PartitionBytes userdata) -ne $UserdataBytes) { throw 'Userdata capacity changed while preparing the request.' }
    Confirm-UkeArchiveSha256
    $Record = Join-Path $Destination.FullName "uke-partition-request-$([guid]::NewGuid().ToString('N'))"
    $null = [IO.Directory]::CreateDirectory($Record)
    $RequestPath = Join-Path $Record 'request.json'
    $Utf8 = New-Object System.Text.UTF8Encoding($false)
    $Request = [ordered]@{
        schema = 1; format = 'uke-android-fedora-request'; action = $Action
        advanced = $false; keep_userdata = $true; userdata_filesystem = 'f2fs'; partitions = $Partitions
    }
    [IO.File]::WriteAllText($RequestPath, ($Request | ConvertTo-Json -Depth 4), $Utf8)
    $Receipt = [ordered]@{
        schema = 1; format = 'uke-fastboot-partition-request-receipt'; serial = $Serial
        archive_sha256 = $ReleaseSha256.ToLowerInvariant()
        request_sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $RequestPath).Hash.ToLowerInvariant()
        observed_userdata_bytes = $UserdataBytes; stock_gpt_manifest_sha256 = $StockManifestHash
    }
    [IO.File]::WriteAllText((Join-Path $Record 'receipt.json'), ($Receipt | ConvertTo-Json -Depth 3), $Utf8)
    Write-Host "Bölüm isteği kaydedildi: $Record"
    if (!$Preview) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
        try { $hasProfiles = $null -ne $zip.GetEntry('provision-capture.img') -and $null -ne $zip.GetEntry('provision-write.img') }
        finally { $zip.Dispose() }
        if ($hasProfiles) {
            & (Join-Path $PSScriptRoot 'install-shared-fastboot.ps1') -Archive $Archive -ReleaseSha256 ($ReleaseSha256.ToLowerInvariant()) `
                -RequestDirectory $Record -OriginalCapture $OriginalCapture
            exit 0
        }
    }
    Write-Host 'Bu adım önizlemedir. Uygulama için PC aracının gerçek GPT ve yedeği doğrulaması gerekir.'
    exit 0
}
if ($Preview) {
    Write-Host 'Yalnızca Fedora kurulumu stok bölüm düzenini kullanır.'
    exit 0
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($Archive)
$BothSlots = $false
try {
    $entry = $zip.GetEntry('fastboot-info.txt')
    if ($null -ne $entry -and $entry.Length -lt 4096) {
        $reader = [IO.StreamReader]::new($entry.Open())
        try {
            $plan = $reader.ReadToEnd().TrimEnd() -replace "`r`n", "`n"
            $BothSlots = $plan -ceq (@('version 1', 'flash super super.img', 'flash userdata userdata.img',
                'flash dtbo_a dtbo.img', 'flash dtbo_b dtbo.img', 'flash boot_a boot-a.img', 'flash boot_b boot-b.img') -join "`n")
        } finally { $reader.Dispose() }
    }
} finally { $zip.Dispose() }
Write-Host "Target $Serial. The Fedora installation replaces super and userdata."
if ($BothSlots) { Write-Host 'Both boot and DTBO slots will also be replaced.' }
if ((Read-Host 'Verify your backups, then type ERASE USERDATA to install') -cne 'ERASE USERDATA') { throw 'Cancelled.' }
Assert-UkeBootloader
if ((Get-PartitionBytes userdata) -ne $UserdataBytes) { throw 'Userdata capacity changed while preparing the installation.' }
Confirm-UkeArchiveSha256
if ($BothSlots) {
    & $Fastboot -s $Serial --skip-reboot update $Archive
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & $Fastboot -s $Serial set_active b
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & $Fastboot -s $Serial set_active a
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & $Fastboot -s $Serial reboot
} else {
    & $Fastboot -s $Serial update $Archive
}
exit $LASTEXITCODE
