$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
$script:testDir=Join-Path $env:TEMP ('CloudCaptureTest-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $script:testDir | Out-Null
$script:CaptureCount=0; $script:UnmountCount=0
function Image-File($Title) { Join-Path $script:testDir 'fixture.vhdx' }
function Folder($Description) { $script:testDir }
function Read-Host($Prompt) { '' }
function Start-Transcript { param($LiteralPath) }
function Stop-Transcript {}
function Get-WindowsImage { param($ImagePath,$Index); [pscustomobject]@{ImageSize=1GB;Architecture=9} }
function Native($Exe,$Arguments) {
    if ($Arguments[0] -eq '/Mount-Image') {
        $mount=($Arguments | Where-Object { $_ -like '/MountDir:*' }).Substring(10)
        New-Item -ItemType Directory -Path (Join-Path $mount 'Windows\System32\Config'),(Join-Path $mount 'Users\测试\OneDrive - 示例') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $mount 'Windows\System32\Config\SYSTEM') -Value 'MOCK'
        $cloud=Join-Path $mount 'Users\测试\OneDrive - 示例\online.pdf'; Set-Content -LiteralPath $cloud -Value 'MOCK'
        [IO.File]::SetAttributes($cloud,[IO.FileAttributes]::Offline)
    } elseif ($Arguments[0] -eq '/Capture-Image') {
        $script:CaptureCount++
        $configPath=($Arguments | Where-Object { $_ -like '/ConfigFile:*' }).Substring(12)
        $text=Get-Content -LiteralPath $configPath -Raw -Encoding Unicode
        if (!$text.Contains('\Users\测试\OneDrive - 示例') -or !$text.Contains('\pagefile.sys') -or $text.Contains('[ExclusionException]')) { throw 'Exclusion config incorrect' }
        $out=($Arguments | Where-Object { $_ -like '/ImageFile:*' }).Substring(11); Set-Content -LiteralPath $out -Value 'MOCK WIM'
    } elseif ($Arguments[0] -eq '/Unmount-Image') { $script:UnmountCount++ }
    else { throw 'Unexpected native call' }
}
$script:Config=[pscustomobject]@{ExcludeOneDrive=$false}
$caught=$false; try { Prepare } catch { $caught=$_.Exception.Message -match 'OneDrive' }
if (!$caught -or $script:CaptureCount -ne 0 -or $script:UnmountCount -ne 1) { throw 'Default must block cloud placeholder and unmount' }
$script:Config=[pscustomobject]@{ExcludeOneDrive=$true}
Prepare
if ($script:CaptureCount -ne 1 -or $script:UnmountCount -ne 2) { throw 'Explicit exclusion did not capture/unmount' }
$packages=@(Get-ChildItem -LiteralPath $script:testDir -Filter deploy.json -Recurse | ForEach-Object { Json-Read $_.FullName })
$complete=@($packages | Where-Object Status -eq 'Complete')
if ($complete.Count -ne 1 -or @($complete[0].Exclusions).Count -ne 1 -or @($packages | Where-Object Status -eq 'Failed').Count -ne 1) { throw 'Manifest states/exclusions incorrect' }
Write-Host ('CLOUD PREFLIGHT MOCK PASS: default blocks before capture; explicit opt-in excludes exact directory and records manifest; both paths unmount. '+$script:testDir)