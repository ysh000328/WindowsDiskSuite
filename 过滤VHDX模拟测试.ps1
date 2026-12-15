$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'FilteredVhdx.ps1')
$testRoot=Join-Path $env:TEMP ('FilteredVhdxTest-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$script:Config=[pscustomobject]@{DataExcludes=@('D:\business');ExcludeExcel=$true}
$script:UnsafeDisk=$false; $script:Initialized=0; $script:RemovedSnapshots=0; $script:Attached=$false
function Join-Path($Path,$ChildPath) {
    if ($ChildPath -like 'FilteredStage-*') { return Microsoft.PowerShell.Management\Join-Path $testRoot $ChildPath }
    Microsoft.PowerShell.Management\Join-Path $Path $ChildPath
}
function Invoke-CimMethod { [pscustomobject]@{ReturnValue=0;ShadowID='TEST-SHADOW'} }
function Get-CimInstance { [pscustomobject]@{ID='TEST-SHADOW';DeviceObject='TEST-ONLY'} }
function New-SnapshotLink($Path,$Target) { Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $Path | Out-Null }
function Remove-CimInstance { process { $script:RemovedSnapshots++ } }
function New-Item($ItemType,$Path,$Target) {
    # An empty real directory substitutes for the snapshot link in this synthetic test.
    Microsoft.PowerShell.Management\New-Item -ItemType Directory -Path $Path
}
function Resolve-CaptureExclusions { @() }
function Mount-DiskImage { $script:Attached=$true }
function Dismount-DiskImage { $script:Attached=$false }
function Get-DiskImage { [pscustomobject]@{ImagePath='SYNTHETIC'} }
function Get-Disk { process { [pscustomobject]@{Number=999;IsBoot=$false;IsSystem=$false;PartitionStyle='RAW';BusType=$(if ($script:UnsafeDisk) {'NVMe'} else {'FileBackedVirtual'})} } }
function Initialize-Disk { process { $script:Initialized++ } }
function New-Partition { [pscustomobject]@{DiskNumber=999;PartitionNumber=1} }
function Format-Volume { process {} }
function Add-PartitionAccessPath { process {} }
function Remove-PartitionAccessPath { process {} }
function Get-WindowsImage { [pscustomobject]@{ImageSize=1MB} }
function Get-Volume { [pscustomobject]@{SizeRemaining=1TB} }
function Native($Exe,$Arguments) {
    if ($Exe -eq 'diskpart.exe') {
        $lines=@(Get-Content -LiteralPath $Arguments[1])
        if ($lines.Count -ne 2 -or $lines[1] -ne 'exit' -or $lines[0] -notmatch '^create vdisk file="([^"]+)" maximum=\d+ type=expandable$') { throw 'Unsafe DiskPart script' }
        Set-Content -LiteralPath $matches[1] -Value 'FAKE VHDX'
    } elseif ($Arguments -contains '/Capture-Image') {
        if (@($Arguments | Where-Object { $_ -like '/ScratchDir:*' }).Count -ne 1) { throw 'Capture scratch path missing' }
        $configFile=($Arguments | Where-Object { $_ -like '/ConfigFile:*' }).Substring(12)
        if ((Get-Content -LiteralPath $configFile -Raw) -notmatch '\*\.xlsx') { throw 'Excel exclusion missing' }
        $path=($Arguments | Where-Object { $_ -like '/ImageFile:*' }).Substring(11)
        Set-Content -LiteralPath $path -Value 'FAKE FILTERED WIM'
    } elseif ($Arguments -contains '/Apply-Image') {
        if (@($Arguments | Where-Object { $_ -like '/ScratchDir:*' }).Count -ne 1) { throw 'Apply scratch path missing' }
    }
}
$first=Join-Path $testRoot 'success'; New-Item -ItemType Directory -Path $first | Out-Null
Backup-FilteredVhdx $first @('D:')
$manifest=Json-Read (Join-Path $first 'FilteredVhdx\filtered-images.json')
if ($manifest.Status -ne 'Complete' -or $script:Initialized -ne 1 -or $script:Attached -or $script:RemovedSnapshots -ne 1) { throw 'Synthetic success/cleanup failed' }
Backup-FilteredVhdx $first @('D:')
if ($script:Initialized -ne 1 -or $script:RemovedSnapshots -ne 1) { throw 'Completed VHDX was not reused' }
$second=Join-Path $testRoot 'reject'; New-Item -ItemType Directory -Path $second | Out-Null
$script:UnsafeDisk=$true; $caught=$false
try { Backup-FilteredVhdx $second @('D:') } catch { $caught=$true }
$manifest=Json-Read (Join-Path $second 'FilteredVhdx\filtered-images.json')
if (!$caught -or $manifest.Status -ne 'Failed' -or $script:Initialized -ne 1 -or $script:Attached -or $script:RemovedSnapshots -ne 2) { throw 'Disk identity rejection/cleanup failed' }
Write-Host 'PASS: filtered flow, DiskPart command boundary, Excel rules, final manifest/hash, cleanup, physical-disk identity rejection. All disk/VSS/DISM commands mocked.'
