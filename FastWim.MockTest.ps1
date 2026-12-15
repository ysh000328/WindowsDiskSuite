# Synthetic files only. Every VSS, DISM and storage operation is mocked.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'FastWim.ps1')
$oldSystem=$env:SystemDrive
$env:SystemDrive='C:'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('FastWimMock-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
$script:Config=[pscustomobject]@{DataExcludes=@('D:\data.xlsx');ExcludeExcel=$true}
$script:active=''; $script:captures=0; $script:mounts=0; $script:unmounts=0; $script:removed=0; $script:fault=''; $script:captured=@{}
function Get-Volume { param($DriveLetter); [pscustomobject]@{SizeRemaining=1TB} }
function Invoke-CimMethod { param($ClassName,$MethodName,$Arguments); $script:active=$Arguments.Volume.Substring(0,1); [pscustomobject]@{ReturnValue=0;ShadowID=('Mock-'+$script:active)} }
function Get-CimInstance { param($ClassName); [pscustomobject]@{ID=('Mock-'+$script:active);DeviceObject='MOCK'} }
function Remove-CimInstance { param([Parameter(ValueFromPipeline)]$InputObject); process { $script:removed++ } }
function Put-SystemMark($Path) {
    $mark=Join-Path $Path 'Windows/System32/Config'
    New-Item -ItemType Directory -Path $mark -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $mark 'SYSTEM') -Value 'synthetic'
}
function New-SnapshotLink($Path,$Target) {
    $backing=$Path+'-fixture'
    New-Item -ItemType Directory -Path $backing | Out-Null
    if ($script:active -eq 'C') { Put-SystemMark $backing }
    if ($script:active -eq 'D') { Set-Content -LiteralPath (Join-Path $backing 'data.xlsx') -Value 'synthetic' }
    New-Item -ItemType SymbolicLink -Path $Path -Target $backing | Out-Null
}
# Reuse the production NTFS path rules in Windows; mock only the Windows path spelling on Linux.
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    function Resolve-CaptureExclusions($Mount,$Letter,[string[]]$Paths) {
        foreach ($original in $Paths) {
            if (!$original.StartsWith($Letter+':')) { continue }
            $full=Join-Path $Mount $original.Substring(3)
            if (!(Test-Path -LiteralPath $full -PathType Leaf)) { throw 'Fixture exclusion not found' }
            [pscustomobject]@{OriginalPath=$original;MountedPath=$full}
        }
    }
    function Write-CaptureConfig($Mount,[string[]]$Excluded,$Path,[bool]$ExcludeExcel=$false) {
        $lines=@('[ExclusionList]')+@($Excluded)
        if ($ExcludeExcel) { $lines+='*.xlsx' }
        $lines | Set-Content -LiteralPath $Path
    }
}
function Get-WindowsImage { param($ImagePath,$Index); [pscustomobject]@{ImageSize=12345;Architecture=9} }
function Native($Exe,[string[]]$Arguments) {
    if ($Exe -ne 'dism.exe') { throw "Unexpected executable: $Exe" }
    switch ($Arguments[0]) {
        '/Capture-Image' {
            foreach ($flag in @('/Compress:fast','/CheckIntegrity','/Verify','/EA')) { if ($flag -notin $Arguments) { throw "Missing DISM flag: $flag" } }
            $script:captures++
            if ($script:fault -eq 'capture') { throw 'SIMULATED CAPTURE FAILURE' }
            $config=($Arguments | Where-Object { $_ -like '/ConfigFile:*' }).Substring(12)
            if ((Get-Content -LiteralPath $config -Raw) -notmatch '\*\.xlsx') { throw 'Expected spreadsheet exclusions' }
            $image=($Arguments | Where-Object { $_ -like '/ImageFile:*' }).Substring(11)
            $script:captured[$image]=$script:active
            Set-Content -LiteralPath $image -Value ('WIM-FIXTURE-'+$script:active)
        }
        '/Mount-Image' {
            if ('/ReadOnly' -notin $Arguments) { throw 'Verification must be read-only' }
            $script:mounts++
            $mount=($Arguments | Where-Object { $_ -like '/MountDir:*' }).Substring(10)
            $image=($Arguments | Where-Object { $_ -like '/ImageFile:*' }).Substring(11)
            if ($script:captured[$image] -eq 'C') { Put-SystemMark $mount }
            if ($script:fault -eq 'exclusion' -and $script:captured[$image] -eq 'D') { Set-Content -LiteralPath (Join-Path $mount 'data.xlsx') -Value 'leak' }
        }
        '/Unmount-Image' { if ('/Discard' -notin $Arguments) { throw 'Unexpected write'; }; $script:unmounts++ }
        default { throw ('Unexpected DISM action: '+$Arguments[0]) }
    }
}
try {
    $good=Join-Path $temp 'good'; New-Item -ItemType Directory -Path $good | Out-Null
    Backup-DirectWim $good @('C:','D:')
    $package=Join-Path $good 'DeployPackage'
    $manifest=Check-Package $package
    if (($manifest.Volumes.Letter -join ',') -ne 'C,D' -or $manifest.Exclusions.OriginalPath -ne 'D:\data.xlsx') { throw 'Wrong volumes/exclusions' }
    if ($script:captures -ne 2 -or $script:mounts -ne 2 -or $script:unmounts -ne 2 -or $script:removed -ne 2) { throw 'Missing or extra simulated operations' }
    Add-Content -LiteralPath (Join-Path $package 'volume-02.wim') -Value 'tampered'
    $rejected=$false; try { $null=Check-Package $package } catch { $rejected=$_.Exception.Message -like '*镜像损坏*' }
    if (!$rejected) { throw 'SHA256 mismatch did not reject a changed WIM' }
    foreach ($script:faultCase in @('capture','exclusion')) {
        $script:fault=$script:faultCase
        $bad=Join-Path $temp ('bad-'+$script:fault); New-Item -ItemType Directory -Path $bad | Out-Null
        $package=Join-Path $bad 'DeployPackage'
        $expected=@{capture='*SIMULATED CAPTURE FAILURE*';exclusion='*WIM 排除验证失败*'}
        $failed=$false; try { Backup-DirectWim $bad @('C:','D:') } catch { $failed=$_.Exception.Message -like $expected[$script:fault] }
        if (!$failed) { throw 'Expected capture or exclusion failure did not surface' }
        $m=Json-Read (Join-Path $package 'deploy.json')
        if ($m.Status -ne 'Failed' -or (Test-Path -LiteralPath (Join-Path $package 'volume-02.wim'))) { throw 'Failed WIM was published' }
        $rejected=$false; try { $null=Check-Package $package } catch { $rejected=$_.Exception.Message -like '*部署包未完成*' }
        if (!$rejected) { throw 'Failed manifest was not rejected' }
    }
    if ($script:removed -ne 5 -or $script:mounts -ne $script:unmounts) { throw 'Cleanup was not attempted after failure' }
    Write-Host 'PASS: C+D compatible package, exclusions and exact SHA256, invalid WIM rejected, capture failure, exclusion failure, cleanup, no physical disk operations.'
} finally {
    $env:SystemDrive=$oldSystem
    Remove-Item -LiteralPath $temp -Recurse -Force
}
