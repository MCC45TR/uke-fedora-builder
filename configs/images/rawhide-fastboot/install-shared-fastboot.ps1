# SPDX-License-Identifier: MIT
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Archive,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$ReleaseSha256,
    [Parameter(Mandatory)][string]$RequestDirectory,
    [Parameter(Mandatory)][string]$OriginalCapture,
    [ValidateSet('resume', 'resume-gpt')][string]$ResumeAction
)

$ErrorActionPreference = 'Stop'
$windowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$client = if ($env:FASTBOOT) { $env:FASTBOOT } else { 'fastboot' }
$gptTool = if ($env:UKE_GPT_TOOL) { $env:UKE_GPT_TOOL } else { 'auto' }
$stateTool = '-'

function Get-Digest([string]$Path) {
    (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Get-PlannerPath([string]$Path) {
    $fullName = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if (!$windowsHost) { return $fullName }
    $mapped = & wsl.exe --exec wslpath -a -u $fullName
    if ($LASTEXITCODE -ne 0 -or $mapped -isnot [string] -or !$mapped.StartsWith('/')) {
        throw "WSL cannot open the installer path $fullName."
    }
    $mapped
}

function Invoke-Planner([string]$Action, [string[]]$Paths) {
    $helper = Get-PlannerPath (Join-Path $PSScriptRoot 'plan-host-gpt.sh')
    $inputs = @(foreach ($path in $Paths) { Get-PlannerPath $path })
    if ($windowsHost) {
        & wsl.exe --exec bash $helper $gptTool $stateTool $Action @inputs
    } else {
        & bash $helper $gptTool $stateTool $Action @inputs
    }
    if ($LASTEXITCODE -ne 0) { throw 'The PC GPT planner did not complete.' }
}

function Get-InstallCheckpoint([string]$Capture) {
    $helper = Get-PlannerPath (Join-Path $PSScriptRoot 'check-shared-install.sh')
    $record = Get-PlannerPath $RequestDirectory
    if ($Capture -cne '-') { $Capture = Get-PlannerPath $Capture }
    $reply = if ($windowsHost) {
        & wsl.exe --exec bash $helper $record $ReleaseSha256 $slot $Capture
    } else { & bash $helper $record $ReleaseSha256 $slot $Capture }
    if ($LASTEXITCODE -ne 0) { throw 'The saved installation checkpoint did not pass verification.' }
    ($reply -join "`n") | ConvertFrom-Json
}

function Test-EnrolledFastboot {
    $devices = & $client devices
    if ($LASTEXITCODE -ne 0) { throw 'Fastboot device discovery failed.' }
    $found = @(foreach ($line in $devices) {
        if ($line -cmatch '^([A-Za-z0-9._-]{1,128})\s+fastboot\s*$') { $Matches[1] }
    })
    $found.Count -eq 1 -and $found[0] -ceq $serial
}

function Wait-EnrolledFastboot {
    if (!(Test-EnrolledFastboot)) {
        $null = Read-Host 'Tableti bootloader Fastboot ekranına alın, ardından Enter tuşuna basın'
        if (!(Test-EnrolledFastboot)) { throw 'The enrolled Uke did not return to Fastboot.' }
    }
}

function Get-UsbLocationPaths([string]$InstanceId) {
    $property = Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_LocationPaths' -ErrorAction Stop
    @($property.Data | Where-Object { $_ -match '(?:^|#)USB\([0-9]+\)$' })
}

function Get-FastbootUsbLocation {
    if (!$windowsHost -or @(Get-Command Get-PnpDevice,Get-PnpDeviceProperty -ErrorAction SilentlyContinue).Count -ne 2) { return }
    $pattern = '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}\\' + [regex]::Escape($serial) + '$'
    try {
        $devices = @(Get-PnpDevice -PresentOnly -ErrorAction Stop | Where-Object InstanceId -Match $pattern)
        if ($devices.Count -eq 1) { Get-UsbLocationPaths $devices[0].InstanceId }
    } catch { return }
}

function Get-ProvisioningComPort([string[]]$LocationPaths) {
    try {
        $ports = @(foreach ($device in Get-PnpDevice -PresentOnly -Class Ports -ErrorAction Stop) {
            $id = $device.InstanceId
            if ($id -notmatch '^USB\\VID_1D6B&PID_0104(?:&MI_[0-9A-F]{2})?\\[A-Z0-9&._-]+$') { continue }
            $parent = $id
            if ($id -match '&MI_[0-9A-F]{2}\\') {
                $parent = (Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
            }
            if ($parent -notmatch '^USB\\VID_1D6B&PID_0104\\[A-Z0-9&._-]+$') { continue }
            $paths = @(Get-UsbLocationPaths $parent)
            if (!($paths | Where-Object { $_ -in $LocationPaths })) { continue }
            $settings = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$id\Device Parameters"
            $name = Get-ItemPropertyValue -LiteralPath $settings -Name PortName -ErrorAction Stop
            if ($name -cmatch '^COM[1-9][0-9]*$') { $name }
        })
        if ($ports.Count -eq 1) { $ports[0] }
    } catch { return }
}

function Start-ProvisioningProfile([string]$Profile) {
    Wait-EnrolledFastboot
    if ((Get-EnrolledSlot) -cne $slot) { throw 'The enrolled Android slot changed before starting the provisioning profile.' }
    $location = @(Get-FastbootUsbLocation)
    & (Join-Path $PSScriptRoot 'install.ps1') -Archive $Archive -ReleaseSha256 $ReleaseSha256 -BootProfile $Profile | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Fastboot could not start the provisioning profile.' }
    if ($location.Count) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($timer.Elapsed.TotalSeconds -lt 25) {
            $detected = Get-ProvisioningComPort $location
            if ($detected) {
                Write-Host "Hazırlama profili için $detected kullanılıyor."
                return $detected
            }
            Start-Sleep -Seconds 1
        }
    }
    $port = Read-Host 'Hazırlama profili açıldığında seri aygıtı girin (ör. COM5)'
    if ($windowsHost -and $port -notmatch '^COM[1-9][0-9]*$') { throw 'Select the tablet provisioning COM port.' }
    $port
}

function Get-EnrolledSlot {
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $reply = & $client -s $serial getvar current-slot 2>&1
        if ($LASTEXITCODE -ne 0) { throw 'Fastboot did not provide the active slot.' }
    } finally { $ErrorActionPreference = $previous }
    $slots = @(foreach ($line in $reply) {
        if ("$line" -cmatch '^(?:\(bootloader\) )?current-slot:\s*([ab])\s*$') { $Matches[1] }
    })
    if ($slots.Count -ne 1) { throw 'Missing or ambiguous active slot.' }
    $slots[0]
}

function Save-Layout([string]$Name, [string]$Directory = $RequestDirectory) {
    $port = Start-ProvisioningProfile 'capture'
    $raw = Join-Path $Directory "$Name.bin"
    & (Join-Path $PSScriptRoot 'capture-gpt.ps1') -Port $port -OutputPath $raw
    $destination = Join-Path $Directory $Name
    Invoke-Planner capture @($raw, $destination) | Out-Host
    $destination
}

$requestFile = Join-Path $RequestDirectory 'request.json'
$request = Get-Content -LiteralPath $requestFile -Raw | ConvertFrom-Json
$requestReceipt = Get-Content -LiteralPath (Join-Path $RequestDirectory 'receipt.json') -Raw | ConvertFrom-Json
$serial = $requestReceipt.serial
if ($request.action -cnotin 'setup', 'restore-default' -or $serial -cnotmatch '^[A-Za-z0-9._-]{1,128}$' -or
    $requestReceipt.request_sha256 -cne (Get-Digest $requestFile) -or
    $requestReceipt.archive_sha256 -cne $ReleaseSha256 -or (Get-Digest $Archive) -cne $ReleaseSha256) {
    throw 'The request or ZIP differs from the enrolled installation.'
}
$setup = $request.action -ceq 'setup'
if ($setup) {
    if ($OriginalCapture -cne '-') { throw 'A new installation captures its own stock GPT.' }
    $stateTool = if ($env:UKE_BOOT_STATE_TOOL) { $env:UKE_BOOT_STATE_TOOL } else { 'bundled' }
} elseif (!$ResumeAction -and (!(Test-Path -LiteralPath (Join-Path $OriginalCapture 'capture.json') -PathType Leaf) -or
          !(Test-Path -LiteralPath (Join-Path $OriginalCapture 'capture.bin') -PathType Leaf))) {
    throw 'Choose the original capture directory containing capture.bin and capture.json.'
}
if ($windowsHost -and !(Get-Command wsl.exe -ErrorAction SilentlyContinue)) { throw 'Install WSL for the offline GPT planner.' }
$planner = Get-PlannerPath (Join-Path $PSScriptRoot 'plan-host-gpt.sh')
$plannerArchive = Get-PlannerPath $Archive
$located = if ($windowsHost) {
    & wsl.exe --exec bash $planner $gptTool '-' locate $plannerArchive $ReleaseSha256
} else {
    & bash $planner $gptTool '-' locate $plannerArchive $ReleaseSha256
}
if ($LASTEXITCODE -ne 0 -or $located -isnot [string] -or !$located) { throw 'The PC GPT tool could not be prepared.' }
$gptTool = $located

$lockPath = Join-Path $RequestDirectory '.install.lock'
if ((Test-Path -LiteralPath $lockPath) -and (Get-Item -LiteralPath $lockPath).LinkType) {
    throw 'The installation lock must be a local file.'
}
try { $installLock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
catch [IO.IOException] { throw 'This installation is already running or its lock cannot be opened.' }
$previousSerial = $env:UKE_EXPECTED_FASTBOOT_SERIAL
$env:UKE_EXPECTED_FASTBOOT_SERIAL = $serial
try {
    Wait-EnrolledFastboot
    $slot = Get-EnrolledSlot
    $bundle = Join-Path $RequestDirectory 'gpt-bundle'
    $attempt = $RequestDirectory
    $done = @{ backup=$false; fedora=$false; erase=$false; boot=$false }
    if ($ResumeAction) {
        $saved = Get-InstallCheckpoint '-'
        $reviewed = $saved.reviewed_bundle_sha256
        $canReboot = $saved.can_reboot
        if ($ResumeAction -ceq 'resume-gpt' -and $saved.started) {
            throw 'A payload operation already started. Use -ResumeDirectory without -ResumeGpt to verify the existing GPT.'
        }
        $attempt = Join-Path $RequestDirectory "resume.$([guid]::NewGuid().ToString('N'))"
        [void][IO.Directory]::CreateDirectory($attempt)
    } else {
        $canReboot = $true
        if ($setup) {
            $current = Save-Layout 'original-gpt'
            $OriginalCapture = $current
        } else { $current = Save-Layout 'before-restore' }
        Invoke-Planner bundle @($RequestDirectory, $current, $OriginalCapture, $Archive, $bundle)
        $manifestPath = Join-Path $bundle 'partition-bundle.json'
        $reviewed = Get-Digest $manifestPath
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        foreach ($row in $manifest.new_rows) { Write-Host "  $($row.label)  $($row.bytes / 1MB) MiB" }
        $currentCapture = Join-Path $current 'capture.bin'
        $currentSha = Get-Digest $currentCapture
    }
    $apply = Join-Path $PSScriptRoot 'apply-gpt.ps1'
    $captureAndroid = Join-Path $PSScriptRoot 'capture-android-slot.ps1'
    $verifyBoot = Join-Path $PSScriptRoot 'verify-bootchain.ps1'

    if ($setup) {
        $staged = Join-Path $RequestDirectory 'staged'
        if (!$ResumeAction) {
            & (Join-Path $PSScriptRoot 'stage-shared-payloads.ps1') -Archive $Archive -BundlePath $bundle -ReviewedSha256 $reviewed -OutputPath $staged
        }
        $cohort = Join-Path $staged 'shared-android-cohort.json'
        $cohortSha = Get-Digest $cohort
        if (!$ResumeAction) {
            $port = Start-ProvisioningProfile 'capture'
            & $captureAndroid -Port $port -GptCapture $currentCapture -GptSha256 $currentSha -Slot $slot `
                -AndroidCohort $cohort -CohortSha256 $cohortSha -OutputPath (Join-Path $RequestDirectory 'android-preflight.json')
        }
    } elseif (!$ResumeAction) {
        $prior = [IO.DirectoryInfo]::new($OriginalCapture).Parent.FullName
        $priorBundle = Join-Path $prior 'gpt-bundle'
        $backup = Join-Path $prior 'android-boot'
        if ((Test-Path -LiteralPath (Join-Path $priorBundle 'partition-bundle.json') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $backup 'receipt.json') -PathType Leaf)) {
            $priorSha = Get-Digest (Join-Path $priorBundle 'partition-bundle.json')
            $transfer = Join-Path $RequestDirectory 'restore-boot.jsonl'
            Wait-EnrolledFastboot
            & $apply -VerifyReadback $currentCapture -BundlePath $priorBundle -ReviewedSha256 $priorSha `
                -RestoreSharedBoot -AndroidBootBackup $backup -BootReceipt $transfer
            $port = Start-ProvisioningProfile 'capture'
            & $verifyBoot -Port $port -GptCapture $currentCapture -GptSha256 $currentSha -TransferReceipt $transfer `
                -TransferSha256 (Get-Digest $transfer) -OutputPath (Join-Path $RequestDirectory 'restored-boot.json')
        } else {
            $canReboot = $false
            Write-Host 'Yalnızca stok GPT geri yüklenecek. Android açılış imajlarını yüklemek için tablet Fastboot ekranında kalacak.'
        }
    }

    if (!$ResumeAction) {
        $checkpoint = Join-Path $RequestDirectory 'install-checkpoint.json'
        $binding = @{
            schema=1; format='uke-pc-install-checkpoint'; action=$request.action; serial=$serial; slot=$slot
            reviewed_bundle_sha256=$reviewed; can_reboot=$canReboot
        } | ConvertTo-Json -Compress
        $bytes = [Text.Encoding]::ASCII.GetBytes($binding + "`n")
        $file = [IO.File]::Open($checkpoint, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $file.Write($bytes, 0, $bytes.Length)
            $file.Flush($true)
        } finally { $file.Dispose() }
        $port = Start-ProvisioningProfile 'write'
        & $apply -Port $port -BundlePath $bundle -ReviewedSha256 $reviewed
    } elseif ($ResumeAction -ceq 'resume-gpt') {
        $port = Start-ProvisioningProfile 'write'
        & $apply -Port $port -BundlePath $bundle -ReviewedSha256 $reviewed -Resume
    }
    $result = Save-Layout 'applied-gpt' $attempt
    $capture = Join-Path $result 'capture.bin'
    $captureSha = Get-Digest $capture
    $readback = @{ VerifyReadback = $capture; BundlePath = $bundle; ReviewedSha256 = $reviewed }
    Wait-EnrolledFastboot
    if ((Get-EnrolledSlot) -cne $slot) { throw 'The enrolled Android slot changed during the installation.' }
    & $apply @readback
    if ($ResumeAction) { $done = Get-InstallCheckpoint $capture }
    if ($setup) {
        $backup = Join-Path $RequestDirectory 'android-boot'
        if (!$done.backup) {
            $port = Start-ProvisioningProfile 'capture'
            & $captureAndroid -Port $port -GptCapture $capture -GptSha256 $captureSha -Slot $slot -AndroidCohort $cohort `
                -CohortSha256 $cohortSha -OutputPath $backup -BackupBootChain
        }
        Wait-EnrolledFastboot
        if ((Get-EnrolledSlot) -cne $slot) { throw 'The enrolled Android slot changed before the Fastboot transfers.' }
        if (!$done.fedora) { & $apply @readback -WriteFedora $staged -WriteReceipt (Join-Path $RequestDirectory 'write-fedora.jsonl') }
    }
    if (!$done.erase) { & $apply @readback -CleanAndroid (Join-Path $RequestDirectory 'erase-android.jsonl') }
    if ($setup) {
        $transfer = Join-Path $RequestDirectory 'write-boot.jsonl'
        if (!$done.boot) { & $apply @readback -WriteSharedBoot $staged -AndroidBootBackup $backup -BootReceipt $transfer }
        $port = Start-ProvisioningProfile 'capture'
        & $verifyBoot -Port $port -GptCapture $capture -GptSha256 $captureSha -TransferReceipt $transfer `
            -TransferSha256 (Get-Digest $transfer) -OutputPath (Join-Path $attempt 'verified-boot.json')
    }
    Wait-EnrolledFastboot
    if ((Get-EnrolledSlot) -cne $slot) { throw 'The enrolled Android slot changed before reboot.' }
    Write-Host "Kurulum kayıtları ve yedekler $RequestDirectory dizininde."
    if ($canReboot -and (Read-Host 'Tableti normal açılışa yeniden başlatmak için REBOOT yazın') -ceq 'REBOOT') {
        & $client -s $serial reboot
        if ($LASTEXITCODE -ne 0) { throw 'Fastboot reboot failed.' }
    }
} finally {
    $env:UKE_EXPECTED_FASTBOOT_SERIAL = $previousSerial
    $installLock.Dispose()
}
