# Loaded by GuiWorker after DiskDeploy. Only newly-created file-backed disks are initialized.
function New-SnapshotLink($Path,$Target) {
    if ($Target -notmatch '^\\\\\?\\GLOBALROOT\\Device\\HarddiskVolumeShadowCopy\d+\\$') { throw '快照设备路径格式异常。' }
    if (Test-Path -LiteralPath $Path) { throw '快照链接位置已存在，拒绝覆盖。' }
    if (!('FilteredSnapshotLink' -as [type])) {
        Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class FilteredSnapshotLink {
 [DllImport("kernel32.dll", EntryPoint="CreateSymbolicLinkW", CharSet=CharSet.Unicode, SetLastError=true)]
 [return: MarshalAs(UnmanagedType.U1)]
 public static extern bool Create(string link, string target, int flags);
}
'@
    }
    if (![FilteredSnapshotLink]::Create($Path,$Target,1)) { throw ('创建快照链接失败，Win32='+[Runtime.InteropServices.Marshal]::GetLastWin32Error()) }
}
function Resume-FilteredBackup($Root) {
    $Root=Absolute $Root
    $info=Json-Read (Join-Path $Root 'backup.json')
    if (!$info.FilteredVhdx) { throw '该备份不是过滤 VHDX 模式。' }
    if ($info.Computer -ne $env:COMPUTERNAME) { throw "请回到原电脑 $($info.Computer) 续做，当前电脑为 $env:COMPUTERNAME，避免混入另一台电脑的系统。" }
    $script:BackupOutputRoot=$Root
    if ((Disk-ForPath $Root) -eq (Disk-ForPath $env:SystemRoot)) { throw '备份位置必须位于其他物理硬盘。' }
    foreach ($volume in $info.Volumes) {
        if ($volume -notmatch '^[A-Za-z]:$' -or (Disk-ForPath ($volume+'\')) -eq (Disk-ForPath $Root)) { throw '原卷配置或目标盘冲突，请检查盘符。' }
    }
    $script:Config | Add-Member -NotePropertyName DataExcludes -NotePropertyValue @($info.DataExcludes) -Force
    $script:Config | Add-Member -NotePropertyName ExcludeExcel -NotePropertyValue ([bool]$info.ExcludeExcel) -Force
    Copy-Item -LiteralPath (Join-Path $Root 'backup.json') -Destination (Join-Path $Root ('backup-before-resume-'+[guid]::NewGuid().ToString('N')+'.json'))
    $info.Status='InProgress'; $info.ImageRoot=Join-Path $Root 'FilteredVhdx'
    $info | Add-Member -NotePropertyName ResumeStarted -NotePropertyValue (Get-Date).ToString('o') -Force
    try {
        Write-Host '续做 VHDX：保留已备份的软件文件、驱动和环境清单，不重新复制。未完成卷将从原电脑的新快照生成。'
        Backup-FilteredVhdx $Root @($info.Volumes)
        $info.Status='Complete'
        if (!(Test-Path -LiteralPath (Join-Path $Root 'selected-hashes.json'))) {
            $info.Status='Partial'; $script:BackupHasWarnings=$true
            $info | Add-Member -NotePropertyName SelectedFileVerification -NotePropertyValue '未找到哈希清单，原独立文件备份未完成校验；本次仅续做镜像。' -Force
            Write-Host '警告：本次只续做镜像，独立文件备份没有哈希清单，驱动/环境导出可能尚未执行。' -ForegroundColor Yellow
        }
        if (@($info.SelectedFileFailures | Where-Object { $_ }).Count) { $info.Status='Partial'; $script:BackupHasWarnings=$true }
    } catch { $info.Status='Failed'; $info | Add-Member -NotePropertyName LastError -NotePropertyValue $_.Exception.Message -Force; throw }
    finally { Json-Write $info (Join-Path $Root 'backup.json') }
}
function Backup-FilteredVhdx($Root,[string[]]$Volumes) {
    foreach ($path in @($script:Config.DataExcludes | Where-Object { $_ })) {
        if ($path -notmatch '^[A-Za-z]:\\' -or $path.Substring(0,2).ToUpperInvariant() -notin @($Volumes | ForEach-Object { $_.ToUpperInvariant() })) { throw "数据排除路径不属于本次备份卷：$path" }
    }
    $imageRoot=Join-Path $Root 'FilteredVhdx'
    if (!(Test-Path -LiteralPath $imageRoot)) { New-Item -ItemType Directory -Path $imageRoot | Out-Null }
    # DiskPart script paths remain ASCII even when the chosen output folder contains Chinese.
    $stage=Join-Path ([IO.Path]::GetPathRoot($Root)) ('FilteredStage-'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage | Out-Null
    $manifest=[ordered]@{Schema=1;Status='InProgress';FilteredVhdx=$true;Volumes=@();Stage=$stage;ExcludedPaths=@($script:Config.DataExcludes);ExcludeExcel=[bool]$script:Config.ExcludeExcel}
    $manifestPath=Join-Path $imageRoot 'filtered-images.json'
    if (Test-Path -LiteralPath $manifestPath) {
        $old=Json-Read $manifestPath
        if (($old.ExcludedPaths -join "`n") -ne ($manifest.ExcludedPaths -join "`n") -or [bool]$old.ExcludeExcel -ne [bool]$manifest.ExcludeExcel) { throw '排除规则改变，请新建备份，避免混合不同规则的镜像。' }
        $manifest.Volumes=@($old.Volumes | Where-Object { $_ })
    }
    Json-Write $manifest $manifestPath
    try {
        foreach ($volume in $Volumes) {
            $letter=$volume.Substring(0,1).ToUpperInvariant()
            $completed=@($manifest.Volumes | Where-Object Letter -eq $letter)
            if ($completed.Count) {
                if ($completed.Count -ne 1 -or $completed[0].File -ne ('Volume-'+$letter+'.vhdx')) { throw '已完成卷清单异常。' }
                $saved=Join-Path $imageRoot $completed[0].File
                if (!(Test-Path -LiteralPath $saved) -or (Get-FileHash -LiteralPath $saved).Hash -ne $completed[0].SHA256) { throw '已完成 VHDX 校验失败，停止续做。' }
                Write-Host "复用已完成 VHDX：$saved"; continue
            }
            $snapshot=$null; $attached=$false; $linkCreated=$false; $accessAdded=$false
            $link=Join-Path $stage ('snapshot-'+$letter)
            $mount=Join-Path $stage ('target-'+$letter)
            $wim=Join-Path $stage ('filtered-'+$letter+'.wim')
            $vhdx=Join-Path $stage ('Volume-'+$letter+'.vhdx')
            $captureConfig=Join-Path $stage ('capture-'+$letter+'.ini')
            $scratch=Join-Path $stage ('scratch-'+$letter)
            try {
                $targetLetter=[IO.Path]::GetPathRoot($Root).Substring(0,1)
                if ((Get-Volume -DriveLetter $targetLetter).SizeRemaining -lt 8GB) { throw '备份盘剩余空间不足 8 GiB，请先准备更多空间。捕获、校验大文件及生成 VHDX 需要额外空间。' }
                New-Item -ItemType Directory -Path $scratch | Out-Null
                Write-Host "DISM 工作目录：$scratch（位于备份盘；大文件校验需额外空间）。"
                Write-Host "创建 $volume 的只读快照，按规则生成过滤后的 VHDX。"
                $created=Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{Volume=($volume+'\');Context='ClientAccessible'}
                if ($created.ReturnValue -ne 0 -or !$created.ShadowID) { throw "创建卷快照失败：$volume，返回码 $($created.ReturnValue)。" }
                $snapshot=Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $created.ShadowID
                if (@($snapshot).Count -ne 1 -or !$snapshot.DeviceObject) { throw '无法确定本次快照。' }
                New-SnapshotLink $link ($snapshot.DeviceObject+'\')
                $linkCreated=$true
                $exclusions=@(Resolve-CaptureExclusions $link $letter @($script:Config.DataExcludes))
                Write-CaptureConfig $link @($exclusions | ForEach-Object MountedPath) $captureConfig ([bool]$script:Config.ExcludeExcel)
                $captureLog=Join-Path $stage ('capture-'+$letter+'.log')
                $captureTimer=[Diagnostics.Stopwatch]::StartNew()
                try {
                    Native 'dism.exe' @('/Capture-Image',('/CaptureDir:'+$link+'\'),('/ImageFile:'+$wim),('/Name:Filtered-'+$letter),'/Compress:fast','/CheckIntegrity','/Verify','/EA',('/ScratchDir:'+$scratch),('/ConfigFile:'+$captureConfig),('/LogPath:'+$captureLog))
                } catch {
                    if ((Test-Path -LiteralPath $captureLog) -and (Select-String -LiteralPath $captureLog -Pattern '0x80070070|磁盘空间不足' -Quiet)) { throw "捕获卷 $letter 时磁盘空间不足。DISM 工作目录为 $scratch，请增加备份盘可用空间后续做。已完成卷保留。日志：$captureLog" }
                    throw
                }
                Write-PerfStage ('过滤VHDX '+$letter+' 捕获WIM') $captureTimer
                $image=Get-WindowsImage -ImagePath $wim -Index 1
                $targetLetter=[IO.Path]::GetPathRoot($Root).Substring(0,1)
                if ((Get-Volume -DriveLetter $targetLetter).SizeRemaining -lt ([long]$image.ImageSize+1GB)) { throw '捕获后剩余空间不足以生成 VHDX，请保留日志并更换空间充足的备份位置。' }
                $capacityGB=Required-GB ([long]$image.ImageSize) ($letter -eq $env:SystemDrive.Substring(0,1))
                $diskScript=Join-Path $stage ('create-'+$letter+'.txt')
                $createCommand='create vdisk file="'+$vhdx+'" maximum='+([long]$capacityGB*1024+64)+' type=expandable'
                @($createCommand,'exit') | Set-Content -LiteralPath $diskScript -Encoding ASCII
                Native 'diskpart.exe' @('/s',$diskScript)
                if (!(Test-Path -LiteralPath $vhdx -PathType Leaf)) { throw '没有生成 VHDX，停止处理。' }
                Mount-DiskImage -ImagePath $vhdx -Access ReadWrite -NoDriveLetter | Out-Null
                $attached=$true
                $disk=Get-DiskImage -ImagePath $vhdx | Get-Disk
                if (@($disk).Count -ne 1 -or $disk.IsBoot -or $disk.IsSystem -or $disk.PartitionStyle -ne 'RAW' -or [string]$disk.BusType -notin @('File Backed Virtual','FileBackedVirtual')) { throw '新建 VHDX 的磁盘身份或状态异常，拒绝初始化。' }
                # Never select physical disks by a user-provided number here.
                $disk | Initialize-Disk -PartitionStyle MBR -PassThru | Out-Null
                $partition=New-Partition -DiskNumber $disk.Number -UseMaximumSize
                $partition | Format-Volume -FileSystem NTFS -NewFileSystemLabel ('FILTERED_'+$letter) -Confirm:$false | Out-Null
                New-Item -ItemType Directory -Path $mount | Out-Null
                $partition | Add-PartitionAccessPath -AccessPath ($mount+'\')
                $accessAdded=$true
                $applyTimer=[Diagnostics.Stopwatch]::StartNew()
                Native 'dism.exe' @('/Apply-Image',('/ImageFile:'+$wim),'/Index:1',('/ApplyDir:'+$mount+'\'),'/CheckIntegrity','/Verify','/EA',('/ScratchDir:'+$scratch),('/LogPath:'+(Join-Path $stage ('apply-'+$letter+'.log'))))
                Write-PerfStage ('过滤VHDX '+$letter+' WIM应用到VHDX') $applyTimer
                if ($letter -eq $env:SystemDrive.Substring(0,1) -and !(Test-Path -LiteralPath (Join-Path $mount 'Windows\System32\Config\SYSTEM'))) { throw '生成的系统卷缺少 SYSTEM 注册表文件。' }
                foreach ($excluded in $exclusions) {
                    $relative=$excluded.MountedPath.Substring($link.Length).TrimStart('\')
                    if (Test-Path -LiteralPath (Join-Path $mount $relative)) { throw "排除验证失败：$($excluded.OriginalPath)" }
                }
                $partition | Remove-PartitionAccessPath -AccessPath ($mount+'\')
                $accessAdded=$false
                Dismount-DiskImage -ImagePath $vhdx
                $attached=$false
                $final=Join-Path $imageRoot ('Volume-'+$letter+'.vhdx')
                if (Test-Path -LiteralPath $final) { throw '输出 VHDX 已存在，拒绝覆盖。' }
                Move-Item -LiteralPath $vhdx -Destination $final
                $digestTimer=[Diagnostics.Stopwatch]::StartNew()
                $manifest.Volumes+=@{Letter=$letter;File=[IO.Path]::GetFileName($final);SHA256=(Get-FileHash -LiteralPath $final).Hash;ImageBytes=[long]$image.ImageSize;Status='Complete'}
                Write-PerfStage ('过滤VHDX '+$letter+' SHA256') $digestTimer
                Json-Write $manifest $manifestPath
                # This scratch WIM already excluded the data; remove only the exact task-owned file.
                Remove-Item -LiteralPath $wim -Force
                Write-Host "过滤 VHDX 已生成：$final" -ForegroundColor Green
            } finally {
                $cleanupErrors=@()
                if ($accessAdded) { try { $partition | Remove-PartitionAccessPath -AccessPath ($mount+'\') } catch { $cleanupErrors+=$_.Exception.Message } }
                if ($attached) { try { Dismount-DiskImage -ImagePath $vhdx } catch { $cleanupErrors+=$_.Exception.Message } }
                # Delete only the symbolic link itself, never its target or source volume.
                if ($linkCreated) { try { [IO.Directory]::Delete($link) } catch { $cleanupErrors+=$_.Exception.Message } }
                if ($snapshot) { try { $snapshot | Remove-CimInstance } catch { $cleanupErrors+=$_.Exception.Message } }
                if ($cleanupErrors.Count) { throw ('本次挂载/快照清理未完成，请保留日志：'+($cleanupErrors -join '；')) }
            }
        }
        $manifest.Status='Complete'
    } catch { $manifest.Status='Failed'; $manifest.Error=$_.Exception.Message; throw }
    finally { Json-Write $manifest $manifestPath }
    Write-Host "过滤镜像完成：$imageRoot。每卷为独立 VHDX，后续由本工具重建 UEFI 引导。"
}
