# Read-only Linux+Android preflight.
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]{1,128}$')][string]$Serial,
    [Parameter(Mandatory)][ValidateRange(1,999999999999)][long]$EspRawBytes,
    [Parameter(Mandatory)][ValidateRange(1,999999999999)][long]$LinuxRawBytes
)
$ErrorActionPreference = 'Stop'
function Read-BootVariable([string]$Name) {
    $ErrorActionPreference = 'Continue'
    $lines = @(& fastboot -s $Serial getvar $Name 2>&1)
    if ($LASTEXITCODE -ne 0) { return '' }
    $pattern = '^(?:\(bootloader\)\s*)?' + [regex]::Escape($Name) + ': (\S+)\s*$'
    $values = @($lines | ForEach-Object { if ("$_" -cmatch $pattern) { $Matches[1] } })
    if ($values.Count -eq 1) { return $values[0] }
    return ''
}
if ((Read-BootVariable product) -cne 'uke' -or (Read-BootVariable is-userspace) -cne 'no' -or
    (Read-BootVariable slot-count) -cne '2' -or (Read-BootVariable current-slot) -cnotmatch '^[ab]$' -or
    (Read-BootVariable snapshot-update-status) -cne 'none') { throw 'Unverified Uke bootloader state.' }
foreach ($label in 'esp','linux') {
    $size = Read-BootVariable "partition-size:$label"
    if ($size -cnotmatch '^0x[0-9a-fA-F]{1,16}$' -or [Convert]::ToInt64($size,16) -le 0) {
        throw @"
ERROR: Required Linux partitions were not found.

This installation requires the 'esp' and 'linux' partitions.
Please use the Uke installation script to create the required
partitions before running fastboot update.

No partitions have been modified.
"@
    }
    $capacity = [Convert]::ToInt64($size,16)
    $needed = if ($label -eq 'esp') { $EspRawBytes } else { $LinuxRawBytes }
    if ($capacity -lt $needed -or $capacity % 4096 -ne 0) { throw 'Invalid or insufficient partition capacity. No partitions have been modified.' }
}
Write-Output 'Existing esp and linux partitions fit. No changes made.'
