$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
$script:attached=$false; $script:detachCount=0; $script:nativeCalls=@(); $script:readOnly=$true
function Get-DiskImage { param($ImagePath,$ErrorAction); [pscustomobject]@{Attached=$script:attached} }
function Mount-DiskImage { param($ImagePath,$Access,[switch]$NoDriveLetter,[switch]$PassThru,$ErrorAction); if ($Access -ne 'ReadOnly' -or !$NoDriveLetter) { throw 'Source write access requested' }; $script:attached=$true }
function Get-Disk { param([Parameter(ValueFromPipeline=$true)]$InputObject); process { [pscustomobject]@{Number=77;IsBoot=$false;IsSystem=$false;IsReadOnly=$script:readOnly} } }
function Get-Partition { param($DiskNumber); [pscustomobject]@{PartitionNumber=1} }
function Get-Volume { param([Parameter(ValueFromPipeline=$true)]$InputObject); process { [pscustomobject]@{FileSystem='NTFS';UniqueId='\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\'} } }
function Dismount-DiskImage { param($ImagePath,$ErrorAction); $script:detachCount++; $script:attached=$false }
function Native($Exe,$Arguments) { $script:nativeCalls+=($Exe+' '+($Arguments -join ' ')) }
function Set-DataMount($Mount,$Volume) { $script:nativeCalls+='UnicodeSetMount'; return $Volume }
function Remove-DataMount($Mount,$ExpectedVolume) { $script:nativeCalls+='UnicodeDeleteMount /D' }
$state=Mount-DataVolume 'C:\test-only.vhdx' 'C:\test-mount-only'
if (!$state.Owned -or !$state.Linked -or $script:nativeCalls.Count -ne 1) { throw 'Data mount workflow failed' }
Unmount-DataVolume $state
if ($script:detachCount -ne 1 -or $script:nativeCalls[-1] -notlike '*/D') { throw 'Data unmount workflow failed' }
$script:attached=$true; $caught=$false; try { Mount-DataVolume 'C:\test-only.vhdx' 'C:\test-mount-only' } catch { $caught=$true }
if (!$caught -or $script:detachCount -ne 1) { throw 'Existing image ownership guard failed' }
$script:attached=$false; $script:readOnly=$false; $caught=$false; try { Mount-DataVolume 'C:\test-only.vhdx' 'C:\test-mount-only' } catch { $caught=$true }
if (!$caught -or $script:detachCount -ne 2) { throw 'Readonly assertion/cleanup failed' }
Write-Host 'READONLY DATA MOUNT MOCK PASS: explicit readonly, GUID link, cleanup, ownership guard'
$temp=Join-Path $env:TEMP ('ResumeDataTest-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $temp | Out-Null
$cWim=Join-Path $temp 'volume-01.wim'; Set-Content -LiteralPath $cWim -Value 'COMPLETED C FIXTURE'; $hash=(Get-FileHash -LiteralPath $cWim).Hash
Json-Write @{Schema=1;Status='Failed';Exclusions=@();Volumes=@(@{Letter='C';File='volume-01.wim';ImageBytes=2KB;RequiredGB=64;SHA256=$hash})} (Join-Path $temp 'deploy.json')
$script:Config=[pscustomobject]@{ResumePackage=$temp;ResumeConfirmed=$true;ExcludeOneDrive=$true}
$script:sourceIndex=0; $script:captureCount=0; $script:dataUnmountCount=0
function Folder($Description) { $temp }
function Image-File($Title) { $script:sourceIndex++; Join-Path $temp ('source-'+$script:sourceIndex+'.vhdx') }
function Read-Host($Prompt) { if ($Prompt -like '*添加一个数据卷*' -and $script:sourceIndex -eq 1) { 'Y' } elseif ($Prompt -like '该卷在原电脑*') { 'D' } else { '' } }
function Start-Transcript { param($LiteralPath) }
function Stop-Transcript {}
function Mount-DataVolume($Source,$Mount) { New-Item -ItemType Directory -Path (Join-Path $Mount 'Apps') | Out-Null; [pscustomobject]@{Source=$Source;Mount=$Mount} }
function Unmount-DataVolume($State) { $script:dataUnmountCount++ }
function Get-WindowsImage { param($ImagePath,$Index); $size=3KB; $arch=0; if ($ImagePath -like '*volume-01.wim') { $size=2KB; $arch=9 }; [pscustomobject]@{ImageSize=$size;Architecture=$arch} }
function Native($Exe,$Arguments) { if ($Arguments[0] -ne '/Capture-Image') { throw 'C must not be remounted or recaptured' }; $script:captureCount++; $out=($Arguments | Where-Object { $_ -like '/ImageFile:*' }).Substring(11); Set-Content -LiteralPath $out -Value 'DATA D FIXTURE' }
Prepare
$m=Json-Read (Join-Path $temp 'deploy.json')
if ($m.Status -ne 'Complete' -or @($m.Volumes).Count -ne 2 -or $script:captureCount -ne 1 -or $script:dataUnmountCount -ne 1 -or (Get-FileHash -LiteralPath $cWim).Hash -ne $hash) { throw 'Resume C + capture D workflow failed' }
$m.Status='Failed'; Json-Write $m (Join-Path $temp 'deploy.json'); Add-Content -LiteralPath $cWim -Value 'TAMPER'; $script:sourceIndex=0
$caught=$false; try { Prepare } catch { $caught=$_.Exception.Message -match '校验失败' }; if (!$caught -or $script:captureCount -ne 1) { throw 'Tampered completed volume must block resume' }
Write-Host ('RESUME MOCK PASS: C verified and reused, only D captured, original C unchanged, tamper blocks. '+$temp)