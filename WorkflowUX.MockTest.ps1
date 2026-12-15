# Synthetic WIM and payload data only. Never runs a deployment or starts DISM.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'WorkflowUX.ps1')
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'FastWim.ps1')
function Assert-True($condition,$message) { if (!$condition) { throw $message } }
function Assert-Rejected([scriptblock]$Operation,[string]$Expected) {
    $caught=$null
    try { & $Operation | Out-Null } catch { $caught=$_.Exception.Message }
    if (!$caught -or $caught -notlike $Expected) { throw "Expected [$Expected], got [$caught]" }
}
$oldSystem=$env:SystemDrive; $env:SystemDrive='C:'
$temp=Join-Path ([IO.Path]::GetTempPath()) ('DiskUx-'+[guid]::NewGuid().ToString('N'))
try {
    $root=Join-Path $temp 'DeployPackage'
    New-Item -ItemType Directory -Path $root | Out-Null
    $wim=Join-Path $root 'volume-01.wim'; Set-Content -LiteralPath $wim -Value 'synthetic'
    $manifest=Join-Path $root 'deploy.json'
    $draft=@{Schema=1;Status='Complete';Volumes=@(@{Letter='C';File='volume-01.wim';ImageBytes=1MB;SHA256=(Get-FileHash -LiteralPath $wim).Hash})}
    Json-Write $draft $manifest
    Assert-True ((Resolve-DeployFolder $temp) -eq $root) 'Parent shortcut failed'
    Assert-True ((Resolve-DeployFolder $root) -eq $root) 'Existing direct package selection failed'
    $draft.Status='Failed'; Json-Write $draft $manifest
    Assert-Rejected { Resolve-DeployFolder $temp } '*未完成*'
    $draft.Status='Complete'; $draft.Volumes[0].File='..\fixture.wim'; Json-Write $draft $manifest
    Assert-Rejected { Resolve-DeployFolder $temp } '*无效文件名*'
    Assert-Rejected { Assert-DirectWimSelection @('C:') @('D:\work') } '*不属于*'
    Assert-DirectWimSelection @('C:','D:') @('D:\work')
    $draft.Volumes[0].File='volume-01.wim'; $draft.Volumes+=@{Letter='D';File='volume-01.wim';ImageBytes=1MB;SHA256=$draft.Volumes[0].SHA256}
    Json-Write $draft $manifest
    function Get-WindowsImage { param($ImagePath,$Index); [pscustomobject]@{ImageSize=1MB;Architecture=9} }
    Assert-Rejected { Check-Package $root } '*多个卷*'
    $draft.Volumes=@($draft.Volumes[0]); Json-Write $draft $manifest

    $payload=Join-Path $temp '程序 [配置].bin'; [IO.File]::WriteAllBytes($payload,[byte[]](0..255))
    $digest=(Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $payload -Algorithm SHA256).Hash
    $script:reads=0
    function Get-FileHash {
        param($LiteralPath,$InputStream,$Algorithm)
        $script:reads++
        if ($InputStream) { Microsoft.PowerShell.Utility\Get-FileHash -InputStream $InputStream -Algorithm $Algorithm }
        else { Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm }
    }
    Assert-True ((Get-SelectedPayloadDigest (Get-Item -LiteralPath $payload) $true) -eq $digest) 'Fast SHA mismatch'
    Assert-True ($script:reads -eq 1) 'Fast expected one read'
    $script:reads=0
    Assert-True ((Get-SelectedPayloadDigest (Get-Item -LiteralPath $payload) $false) -eq $digest) 'Strict SHA mismatch'
    Assert-True ($script:reads -eq 2) 'Strict expected two reads'
    $empty=Join-Path $temp 'empty.bin'; [IO.File]::WriteAllBytes($empty,[byte[]]@())
    Assert-True ((Get-SelectedPayloadDigest (Get-Item -LiteralPath $empty) $true) -eq (Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $empty).Hash) 'Empty file mismatch'
    $lock=[IO.File]::Open($payload,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try { Assert-Rejected { Get-SelectedPayloadDigest (Get-Item -LiteralPath $payload) $true } '*' } finally { $lock.Dispose() }
    Write-Host 'PASS: package folder shortcut, fail-closed status and file paths, duplicate WIM, early selection preflight, SHA count and matches, empty file, sharing lock.'
} finally {
    $env:SystemDrive=$oldSystem
    Remove-Item -LiteralPath $temp -Force -Recurse
}
