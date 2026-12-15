# Opt-in deployment package. Runs on the source PC; never initializes or formats a disk.
function Assert-DirectWimSelection([string[]]$Volumes,[string[]]$Paths) {
    if ($Volumes.Count -lt 1 -or $Volumes.Count -gt 12 -or $Volumes[0] -ine 'C:' -or $env:SystemDrive -ine 'C:') { throw '直出 WIM 仅支持系统卷为 C: 的 x64 Windows，最多 12 卷。' }
    $seen=@{}
    foreach ($volume in $Volumes) {
        if ($volume -notmatch '^[C-Z]:$' -or $seen.ContainsKey($volume)) { throw '直出 WIM 卷配置无效或重复。' }
        $seen[$volume]=$true
    }
    foreach ($path in $Paths) {
        if ($path -notmatch '^[C-Z]:\\.+' -or !$seen.ContainsKey($path.Substring(0,2))) { throw "数据排除路径不属于本次备份卷：$path" }
    }
}
function Backup-DirectWim($Root,[string[]]$Volumes) {
    $selectedExcludes=@($script:Config.DataExcludes | Where-Object { $_ })
    Assert-DirectWimSelection $Volumes $selectedExcludes
    $package=Join-Path $Root 'DeployPackage'
    New-Item -ItemType Directory -Path $package -ErrorAction Stop | Out-Null
    $stage=Join-Path $package ('Work-'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -ErrorAction Stop | Out-Null
    $manifestFile=Join-Path $package 'deploy.json'
    $m=[ordered]@{Schema=1;Status='InProgress';Created=(Get-Date).ToString('o');Architecture='x64';Firmware='UEFI';Generalized='NotVerified';CaptureMode='DirectSnapshotWim';Exclusions=@();ExcludeExcel=[bool]$script:Config.ExcludeExcel;Volumes=@()}
    Json-Write $m $manifestFile
    try {
        $i=0
        foreach ($volume in $Volumes) {
            $i++; $letter=$volume.Substring(0,1).ToUpperInvariant()
            $snapshot=$null; $linked=$false
            $link=Join-Path $stage ('snapshot-'+$letter)
            $file='volume-{0:D2}.wim' -f $i
            $final=Safe-ImagePath $package $file
            $pending=Join-Path $stage $file
            $verifyMount=Join-Path $stage ('verify-'+$letter)
            $wimMounted=$false
            $captureConfig=Join-Path $package ('capture-exclusions-'+$letter+'.ini')
            $captureLog=Join-Path $package ('capture-'+$letter+'.log')
            $finalRecord=$null; $created=$null
            try {
                $destLetter=[IO.Path]::GetPathRoot($Root).Substring(0,1)
                if ((Get-Volume -DriveLetter $destLetter).SizeRemaining -lt 8GB) { throw '备份盘剩余不足 8 GiB；直出 WIM 也需要足够的备份与 DISM 工作空间。' }
                $sw=[Diagnostics.Stopwatch]::StartNew()
                $created=Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{Volume=($volume+'\');Context='ClientAccessible'}
                if ($created.ReturnValue -ne 0 -or !$created.ShadowID) { throw "创建卷快照失败：$volume，返回码 $($created.ReturnValue)。" }
                $snapshot=@(Get-CimInstance Win32_ShadowCopy -ErrorAction Stop | Where-Object ID -eq $created.ShadowID)
                if ($snapshot.Count -ne 1 -or !$snapshot[0].DeviceObject) { throw '无法确定唯一的本次快照。' }
                New-SnapshotLink $link ($snapshot[0].DeviceObject+'\')
                $linked=$true
                Write-PerfStage ('直出WIM '+$letter+' 快照') $sw
                $containsWindows=Test-Path -LiteralPath (Join-Path $link 'Windows\System32\Config\SYSTEM') -PathType Leaf
                if (($i -eq 1) -ne $containsWindows) { throw "卷 $volume 与系统卷/数据卷预期不符。" }
                $sw=[Diagnostics.Stopwatch]::StartNew()
                $exclusions=@(Resolve-CaptureExclusions $link $letter $selectedExcludes)
                $cloudRoots=@(Find-OneDriveRoots $link | Where-Object {
                    $cloud=$_
                    !(@($exclusions | Where-Object { $cloud.Equals($_.MountedPath,[StringComparison]::OrdinalIgnoreCase) -or $cloud.StartsWith($_.MountedPath.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) }).Count)
                })
                if ($cloudRoots.Count) {
                    $issues=@(Check-CloudPlaceholders $cloudRoots)
                    Json-Write $issues (Join-Path $package ('cloud-preflight-'+$letter+'.json'))
                    if ($issues.Count) { throw '存在 OneDrive 离线占位或检查未完成。请下载文件后重新备份，或明确选择排除相关 OneDrive 目录。未自动排除。' }
                }
                Write-CaptureConfig $link @($exclusions | ForEach-Object MountedPath) $captureConfig ([bool]$script:Config.ExcludeExcel)
                foreach ($exclude in $exclusions) {
                    $m.Exclusions+=@{Letter=$letter;OriginalPath=$exclude.OriginalPath;RelativePath=$exclude.MountedPath.Substring($link.Length);Reason='用户指定数据排除'}
                }
                Write-PerfStage ('直出WIM '+$letter+' 预检查') $sw
                $sw=[Diagnostics.Stopwatch]::StartNew()
                Native 'dism.exe' @('/Capture-Image',('/CaptureDir:'+$link+'\'),('/ImageFile:'+$pending),('/Name:Volume-'+$letter),'/Compress:fast','/CheckIntegrity','/Verify','/EA',('/ScratchDir:'+$stage),('/ConfigFile:'+$captureConfig),('/LogPath:'+$captureLog))
                Write-PerfStage ('直出WIM '+$letter+' 捕获') $sw
                $sw=[Diagnostics.Stopwatch]::StartNew()
                $info=Get-WindowsImage -ImagePath $pending -Index 1 -ErrorAction Stop
                if ([long]$info.ImageSize -le 0 -or ($i -eq 1 -and [string]$info.Architecture -notin @('9','amd64','x64'))) { throw 'WIM 大小或系统卷体系结构无法验证。' }
                New-Item -ItemType Directory -Path $verifyMount -ErrorAction Stop | Out-Null
                Native 'dism.exe' @('/Mount-Image',('/ImageFile:'+$pending),'/Index:1',('/MountDir:'+$verifyMount),'/ReadOnly',('/ScratchDir:'+$stage),('/LogPath:'+(Join-Path $package ('verify-'+$letter+'.log'))))
                $wimMounted=$true
                $capturedWindows=Test-Path -LiteralPath (Join-Path $verifyMount 'Windows\System32\Config\SYSTEM') -PathType Leaf
                if (($i -eq 1) -ne $capturedWindows) { throw 'WIM 回读发现系统卷标志不符。' }
                foreach ($exclude in $exclusions) {
                    $relative=$exclude.MountedPath.Substring($link.Length).TrimStart('\','/')
                    if (Test-Path -LiteralPath (Join-Path $verifyMount $relative)) { throw "WIM 排除验证失败：$($exclude.OriginalPath)" }
                }
                Native 'dism.exe' @('/Unmount-Image',('/MountDir:'+$verifyMount),'/Discard',('/ScratchDir:'+$stage))
                $wimMounted=$false
                $digest=(Get-FileHash -LiteralPath $pending -Algorithm SHA256 -ErrorAction Stop).Hash
                if ($digest -notmatch '^[A-Fa-f0-9]{64}$') { throw '未生成有效的 WIM SHA256。' }
                $finalRecord=[pscustomobject]@{Letter=$letter;File=$file;ImageBytes=[long]$info.ImageSize;RequiredGB=(Required-GB $info.ImageSize ($i -eq 1));SHA256=$digest}
                Write-PerfStage ('直出WIM '+$letter+' WIM只读核验及SHA256') $sw
            } finally {
                $cleanup=@()
                if ($wimMounted) {
                    try { Native 'dism.exe' @('/Unmount-Image',('/MountDir:'+$verifyMount),'/Discard',('/ScratchDir:'+$stage)) }
                    catch { $cleanup+=$_.Exception.Message }
                }
                if ($linked) { try { [IO.Directory]::Delete($link) } catch { $cleanup+=$_.Exception.Message } }
                if ($created -and $created.ReturnValue -eq 0 -and $created.ShadowID) {
                    try {
                        if (@($snapshot | Where-Object { $_ }).Count -ne 1) { $snapshot=@(Get-CimInstance Win32_ShadowCopy -ErrorAction Stop | Where-Object ID -eq $created.ShadowID) }
                        if (@($snapshot | Where-Object { $_ }).Count -ne 1) { throw "未能定位待清理的快照：$($created.ShadowID)" }
                        $snapshot[0] | Remove-CimInstance -ErrorAction Stop
                    } catch { $cleanup+=$_.Exception.Message }
                }
                if ($cleanup.Count) { throw ('直出 WIM 清理失败：'+($cleanup -join '；')) }
            }
            if (Test-Path -LiteralPath $final) { throw '部署包的目标 WIM 已存在，拒绝覆盖。' }
            [IO.File]::Move($pending,$final)
            $m.Volumes+=$finalRecord
            Json-Write $m $manifestFile
        }
        $m.Status='Complete'
        Json-Write $m $manifestFile
    } catch {
        $m.Status='Failed'; $m.Error=$_.Exception.Message
        Json-Write $m $manifestFile
        throw
    }
    $script:ReadyPackage=$package
    Write-Host "WIM 部署包已生成：$package。可跳过“② 准备部署包”，到“③ 写入新硬盘”选择此目录；尚未测试开机。"
}
