$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
$temp=Join-Path $env:TEMP ('CaptureExclusionTest-'+[guid]::NewGuid().ToString('N')); $mount=Join-Path $temp 'mount'; New-Item -ItemType Directory -Path (Join-Path $mount 'RejectedInstallerFixture') -Force | Out-Null
$items=@(Resolve-CaptureExclusions $mount 'D' @('D:\RejectedInstallerFixture'))
if ($items.Count -ne 1 -or $items[0].OriginalPath -ne 'D:\RejectedInstallerFixture') { throw 'Explicit exclusion resolution failed' }
$config=Join-Path $temp 'capture.ini'; Write-CaptureConfig $mount @($items[0].MountedPath) $config
$content=Get-Content -LiteralPath $config -Raw -Encoding Unicode
if (!$content.Contains('\RejectedInstallerFixture') -or !$content.Contains('\pagefile.sys')) { throw 'Capture exclusion config failed' }
foreach ($path in @('D:\..\outside','D:\','D:\*.exe')) { $caught=$false; try { Resolve-CaptureExclusions $mount 'D' @($path) } catch { $caught=$true }; if (!$caught) { throw 'Unsafe or unsupported exclusion accepted' } }
$caught=$false; try { Resolve-CaptureExclusions $mount 'C' @('C:\Windows') } catch { $caught=$true }; if (!$caught) { throw 'Critical Windows exclusion accepted' }
if (@(Resolve-CaptureExclusions $mount 'C' @('D:\RejectedInstallerFixture')).Count -ne 0) { throw 'Wrong volume exclusion' }
Write-Host ('CAPTURE EXCLUSION TEST PASS: exact path, boundary, defaults, critical system protection. '+$temp)