$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'WorkflowUX.ps1')
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'GuiWorker.ps1'),[ref]$null,[ref]$null)
$fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Backup-SelectedFiles'},$true)
. ([scriptblock]::Create($fn.Extent.Text))
$temp=Join-Path $env:TEMP ('SelectedBackupTest-'+[guid]::NewGuid().ToString('N'))
$software=Join-Path $temp 'program'; $backup=Join-Path $temp 'backup'; New-Item -ItemType Directory -Path $software,$backup | Out-Null
Set-Content -LiteralPath (Join-Path $software '程序.exe') -Value 'TEST FIXTURE NOT EXECUTABLE'
$hidden=Join-Path $software 'qt.conf'; Set-Content -LiteralPath $hidden -Value '[Paths]'; [IO.File]::SetAttributes($hidden,[IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)
$installer=Join-Path $temp 'runtime-installer.msi'; Set-Content -LiteralPath $installer -Value 'TEST FIXTURE NOT INSTALLER'
$deep=('设备配置_'+('a'*52)+'\')*4
$longName=$deep+'GSDML-测试 [设备 01].xml'
$sourceLong='\\?\'+$software+'\'+$longName
$null=[IO.Directory]::CreateDirectory(('\\?\'+$software+'\'+$deep.TrimEnd('\')))
[IO.File]::WriteAllText($sourceLong,'<fixture/>')
$expectedHash=(Get-FileHash -LiteralPath $sourceLong -Algorithm SHA256).Hash
$script:Config=[pscustomobject]@{Software=@($software);RuntimeFiles=@($installer);RuntimeVersions=@(@{DisplayName='TEST Runtime';DisplayVersion='1'})}
Backup-SelectedFiles $backup
$mapping=Json-Read (Join-Path $backup 'selected-paths.json')
$hashes=Json-Read (Join-Path $backup 'selected-hashes.json')
if ($mapping.Count -ne 2 -or $hashes.Count -ne 4) { throw 'Selected payload manifest mismatch' }
$deepRow=@($hashes | Where-Object Path -eq ('SelectedFiles\001\'+$longName))
if ($deepRow.Count -ne 1 -or $deepRow[0].SHA256 -ne $expectedHash -or $deepRow[0].Length -ne 10) { throw 'Long file hash or relative path mismatch' }
Write-Host ('LONG PATH PASS: '+($backup.Length+1+$deepRow[0].Path.Length)+' characters, SHA256 and relative path verified')
$conf=Join-Path $backup 'SelectedFiles\001\qt.conf'
if ((Get-Item -LiteralPath $conf -Force).Length -ne (Get-Item -LiteralPath $hidden -Force).Length) { throw 'Hidden file missing' }
$caught=$false; try { Backup-SelectedFiles (Join-Path $software 'nested-backup') } catch { $caught=$true }; if (!$caught) { throw 'Recursive destination not rejected' }
Write-Host ('SELECTED FILE BACKUP PASS: software folder, hidden system config, runtime installer, hashes, recursion protection. '+$temp)
