. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
$testRoot=Join-Path ([IO.Path]::GetTempPath()) ('DeploySimulation-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$mockRoot=Join-Path $testRoot 'package'; New-Item -ItemType Directory -Path $mockRoot | Out-Null
foreach ($letter in @('Z','Y')) { if (@(Get-PSDrive | Where-Object Name -eq $letter).Count) { throw '测试盘符已占用' }; $dir=Join-Path $testRoot $letter; New-Item -ItemType Directory -Path $dir | Out-Null; New-PSDrive -Name $letter -PSProvider FileSystem -Root $dir -Scope Global | Out-Null }
$mockDisk=[pscustomobject]@{Number=8;FriendlyName='MOCK';SerialNumber='MOCKSERIAL';BusType='USB';PartitionStyle='GPT';IsBoot=$false;IsSystem=$false;IsOffline=$false;IsReadOnly=$false;UniqueId='MOCK-ID';Size=256GB}
$mockVolumes=@([pscustomobject]@{Letter='C';File='volume-01.wim';RequiredGB=64;ImageBytes=1GB;SHA256='MOCK'})
$script:clearCount=0; $script:getDiskCount=0; $script:scenario='Cancel'; $script:hashCalls=0
function Folder($Description) { $mockRoot }
function Check-Package($Root) { $script:hashCalls++; [pscustomobject]@{Volumes=$mockVolumes} }
function Protected-Disks($Package) { @(0,1) }
function Free-Letters($Reserved) { @('Z','Y') }
function Get-Disk { param($Number); if ($PSBoundParameters.ContainsKey('Number')) { $script:getDiskCount++; if ($script:scenario -eq 'Swap' -and $script:getDiskCount -gt 1) { $mockDisk.UniqueId='OTHER' } }; $mockDisk }
function Get-Partition { param($DiskNumber); [pscustomobject]@{PartitionNumber=1;DriveLetter='';Type='Basic';Size=1GB;IsBoot=$false;IsSystem=$false} }
function Read-Host($Prompt) { if ($Prompt -like '输入需要*') { '8' } elseif ($Prompt -like '是否注入*') { '' } elseif ($Prompt -like '*ERASE-*') { if ($script:scenario -eq 'Cancel') { 'CANCEL' } else { [regex]::Match($Prompt,'ERASE-8-[A-Z0-9]+').Value } } else { throw ('Unexpected prompt: '+$Prompt) } }
function Clear-Disk { param($Number,[switch]$RemoveData,[switch]$RemoveOEM,[switch]$Confirm); $script:clearCount++ }
function Initialize-Disk { param($Number,$PartitionStyle) }
function New-Partition { param($DiskNumber,$Size,$GptType,[switch]$UseMaximumSize,$DriveLetter); [pscustomobject]@{PartitionNumber=3} }
function Format-Volume { param([Parameter(ValueFromPipeline=$true)]$InputObject,$FileSystem,$NewFileSystemLabel,[switch]$Confirm); process {} }
function Add-PartitionAccessPath { param([Parameter(ValueFromPipeline=$true)]$InputObject,$AccessPath); process {} }
function Map-OfflineLetters($WindowsRoot,$Mappings) { if ($Mappings[0].Letter -ne 'C' -or $Mappings[0].Temporary -ne 'Y') { throw 'Wrong mapping' } }
function Native($Exe,$Arguments) {
    if ($Exe -eq 'dism.exe' -and '/Apply-Image' -in $Arguments) { New-Item -ItemType Directory -Path 'Y:\Windows\System32\Config' -Force | Out-Null; Set-Content -LiteralPath 'Y:\Windows\System32\Config\SYSTEM' -Value 'MOCK' }
    elseif ($Exe -eq 'bcdboot.exe') { New-Item -ItemType Directory -Path 'Z:\EFI\Microsoft\Boot','Z:\EFI\Boot' -Force | Out-Null; Set-Content -LiteralPath 'Z:\EFI\Microsoft\Boot\BCD' -Value 'MOCK'; Set-Content -LiteralPath 'Z:\EFI\Boot\bootx64.efi' -Value 'MOCK' }
    else { throw 'Unexpected native call' }
}
$mockDisk.IsOffline=$true
$invalid=$false; try { Deploy } catch { $invalid=$_.Exception.Message -like '*离线*' }
if (!$invalid -or $script:hashCalls -ne 0 -or $script:clearCount -ne 0) { throw 'Offline disk reached hash verification or write' }
$mockDisk.IsOffline=$false
$caught=$false; try { Deploy } catch { $caught=$_.Exception.Message -match '已取消' }; if (!$caught -or $script:clearCount -ne 0) { throw 'Cancellation safety failed' }
$script:scenario='Swap'; $script:getDiskCount=0
$caught=$false; try { Deploy } catch { $caught=$_.Exception.Message -match '身份发生变化' }; if (!$caught -or $script:clearCount -ne 0) { throw 'Identity swap safety failed' }
$script:scenario='Write'; $script:getDiskCount=0; $mockDisk.UniqueId='MOCK-ID'
Deploy
if ($script:clearCount -ne 1) { throw 'Mock clear count incorrect' }
$plans=@(Get-ChildItem -LiteralPath $mockRoot -Filter plan.json -Recurse | ForEach-Object { Json-Read $_.FullName })
if (@($plans | Where-Object Status -eq 'WrittenNotBootTested').Count -ne 1) { throw 'Deployment status incorrect' }
Write-Host ('MOCK WORKFLOW PASS: cancelled/swap blocked; fake deployment completed; NO physical disks touched. Evidence: '+$testRoot)
Remove-PSDrive -Name Z,Y