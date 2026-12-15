$ErrorActionPreference='Stop'
 $tool=$PSScriptRoot
. (Join-Path $tool 'DiskDeploy.ps1') -Mode Library
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $tool 'GuiWorker.ps1'),[ref]$null,[ref]$null)
foreach ($name in @('Move-ImageFolder','Backup-SelectedFiles','Backup-System','Image-File','Folder','Read-Host')) {
    $function=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($function.Extent.Text))
}
$script:SourceIndex=0
$script:Config=[pscustomobject]@{Action='Prepare';Destination='C:\TEST';Sources=@(@{Letter='C';Path='system.vhdx'},@{Letter='D';Path='data.vhdx'})}
if ((Image-File 'system') -ne 'system.vhdx' -or (Read-Host '添加一个数据卷') -ne 'Y' -or (Read-Host '该卷在原电脑') -ne 'D' -or (Image-File 'data') -ne 'data.vhdx' -or (Read-Host '添加一个数据卷') -ne '') { throw 'GUI source queue failed' }
if (Get-PSDrive -Name Q -ErrorAction SilentlyContinue) { throw 'Q occupied' }
$temp=Join-Path $env:TEMP ('BackupGuiMock-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $temp | Out-Null
New-PSDrive -Name Q -PSProvider FileSystem -Root $temp | Out-Null
function Disk-ForPath($Path) { if ($Path -eq $env:SystemRoot -or $Path -eq ($env:SystemDrive+'\')) { return 0 }; return 1 }
function Get-Volume { param($DriveLetter); [pscustomobject]@{FileSystem='NTFS';Size=2TB;SizeRemaining=1TB} }
$script:calls=@(); $script:FailBackup=$false
function Native($Exe,$Arguments) { $script:calls+=($Exe+' '+($Arguments -join ' ')); if ($script:FailBackup -and $Arguments[0] -eq 'start') { New-Item -ItemType Directory -Path 'Q:\WindowsImageBackup' | Out-Null; Set-Content -LiteralPath 'Q:\WindowsImageBackup\partial-test.bin' -Value 'PARTIAL FIXTURE'; throw 'SIMULATED FAILURE' }; if ($Arguments[0] -eq 'start') { New-Item -ItemType Directory -Path 'Q:\WindowsImageBackup' | Out-Null; Set-Content -LiteralPath 'Q:\WindowsImageBackup\new-test.bin' -Value 'NEW MIRROR FIXTURE' } }
$originalMove=(Get-Command Move-ImageFolder).ScriptBlock
function Move-ImageFolder($Source,$Destination,$AllowedRoot) {
    $src=$Source.Replace('Q:\',($temp+'\')); $dst=$Destination.Replace('Q:\',($temp+'\')); $allowed=$AllowedRoot.Replace('Q:\',($temp+'\'))
    & $originalMove $src $dst $allowed
}
New-Item -ItemType Directory -Path 'Q:\WindowsImageBackup' | Out-Null
Set-Content -LiteralPath 'Q:\WindowsImageBackup\old-test.bin' -Value 'OLD MIRROR FIXTURE'
$oldHash=(Get-FileHash -LiteralPath 'Q:\WindowsImageBackup\old-test.bin').Hash
$script:Config=[pscustomobject]@{Action='Backup';Destination='Q:\';Volumes=@();SystemImage=$true;Drivers=$true;Environment=$false}
Backup-System
$reports=@(Get-ChildItem -LiteralPath $temp -Filter backup.json -Recurse | ForEach-Object { Json-Read $_.FullName })
if ($reports.Count -ne 1 -or $reports[0].Status -ne 'Complete' -or $script:calls.Count -ne 3) { throw 'Mock backup success flow failed' }
$script:FailBackup=$true; $caught=$false; try { Backup-System } catch { $caught=$_.Exception.Message -eq 'SIMULATED FAILURE' }
$reports=@(Get-ChildItem -LiteralPath $temp -Filter backup.json -Recurse | ForEach-Object { Json-Read $_.FullName })
if (!$caught -or @($reports | Where-Object Status -eq 'Failed').Count -ne 1) { throw 'Mock backup failure flow failed' }
$archived=@(Get-ChildItem -LiteralPath $temp -Filter old-test.bin -File -Recurse)
if ($archived.Count -ne 1 -or (Get-FileHash -LiteralPath $archived[0].FullName).Hash -ne $oldHash -or (Test-Path -LiteralPath 'Q:\WindowsImageBackup')) { throw 'Old image preservation or new image isolation failed' }
if (@(Get-ChildItem -LiteralPath $temp -Filter new-test.bin -File -Recurse).Count -ne 1) { throw 'New image not archived' }
if (@(Get-ChildItem -LiteralPath $temp -Filter partial-test.bin -File -Recurse).Count -ne 1) { throw 'Partial mirror was not retained' }; Write-Host 'MULTI-IMAGE BACKUP MOCK PASS: previous image preserved, new image separate, root slot clear'
Remove-PSDrive -Name Q
Write-Host ('GUI WORKER MOCK PASS: source mapping; backup success/failure states. No real backup or disk writes. Evidence: '+$temp)