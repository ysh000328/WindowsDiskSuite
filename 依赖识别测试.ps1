$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'DependencyScan.ps1') -Action Library
$temp=Join-Path $env:TEMP ('DependencyFixture-'+[guid]::NewGuid().ToString('N'))
$app=Join-Path $temp 'app'; $runtime=Join-Path $temp 'runtime'; New-Item -ItemType Directory -Path $app,$runtime | Out-Null
function Make-Pe($Path,[switch]$Imports) {
    $bytes=New-Object byte[] 2048
    function U16($Offset,$Value) { [BitConverter]::GetBytes([uint16]$Value).CopyTo($bytes,$Offset) }
    function U32($Offset,$Value) { [BitConverter]::GetBytes([uint32]$Value).CopyTo($bytes,$Offset) }
    U16 0 0x5a4d; U32 60 128; U32 128 0x4550; U16 132 0x14c; U16 134 1; U16 148 224
    U16 152 0x10b; U32 180 0x400000; U32 212 512; U32 244 16
    U32 384 1536; U32 388 0x1000; U32 392 1536; U32 396 512
    if ($Imports) {
        U32 256 0x1000; U32 260 40; U32 512 1; U32 524 0x1080
        [Text.Encoding]::ASCII.GetBytes('customdep.dll').CopyTo($bytes,640)
        U32 352 0x1100; U32 356 64; U32 768 1; U32 772 0x1180
        [Text.Encoding]::ASCII.GetBytes('missing.dll').CopyTo($bytes,896)
    }
    [IO.File]::WriteAllBytes($Path,$bytes)
}
$exe=Join-Path $app '自开发.exe'; Make-Pe $exe -Imports
$dep=Join-Path $runtime 'customdep.dll'; Make-Pe $dep
$info=Read-PeInfo $exe
if ($info.Architecture -ne 'x86' -or 'customdep.dll' -notin $info.Imports -or 'missing.dll' -notin $info.Imports) { throw 'PE normal/delay import parsing failed' }
$oldPath=$env:PATH; $env:PATH=$runtime
try { $report=Analyze-Program $exe } finally { $env:PATH=$oldPath }
if ($dep -notin $report.RuntimeFiles -or @($report.Dependencies | Where-Object { $_.Name -eq 'missing.dll' -and $_.Status -eq 'Missing' }).Count -ne 1) { throw 'Dependency resolve/missing reporting failed' }
$programs=@(Find-Programs @($app))
if (@($programs | Where-Object Exe -eq $exe).Count -ne 1) { throw 'Custom exe discovery failed' }
$bad=Join-Path $app 'bad.exe'; Set-Content -LiteralPath $bad -Value 'not PE'; $caught=$false; try { Read-PeInfo $bad } catch { $caught=$true }; if (!$caught) { throw 'Malformed PE accepted' }
Write-Host ('DEPENDENCY TEST PASS: bounded discovery, x86 PE normal/delay imports, external DLL resolution, missing dependency and malformed file reporting. No EXE executed. '+$temp)