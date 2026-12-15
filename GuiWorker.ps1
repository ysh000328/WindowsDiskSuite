param([Parameter(Mandatory=$true)][string]$ConfigPath)
$ErrorActionPreference='Stop'
$config=Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
. (Join-Path $PSScriptRoot 'DiskDeploy.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'FilteredVhdx.ps1')
. (Join-Path $PSScriptRoot 'FastWim.ps1')
. (Join-Path $PSScriptRoot 'WorkflowUX.ps1')
$script:Config=$config; $script:SourceIndex=0
$taskStarted=[DateTimeOffset]::Now
if ($config.Started) { $taskStarted=[DateTimeOffset]::Parse($config.Started) }
$originalCheck=(Get-Command Check-Disk).ScriptBlock
function Check-Disk($Disk,[int[]]$Protected) {
    & $originalCheck $Disk $Protected
    if ($script:Config.Action -eq 'Deploy' -and ($Disk.UniqueId -ne $script:Config.TargetUniqueId -or $Disk.Size -ne $script:Config.TargetSize)) { throw '磁盘身份与界面选择时不一致，请刷新后重试。' }
}
function Folder($Description) {
    switch ($script:Config.Action) {
        'Prepare' { return $script:Config.Destination }
        'Deploy' { if ($Description -like '*INF*') { return $script:Config.ExtraDrivers }; return $script:Config.Package }
    }
    throw '任务未提供文件夹参数。'
}
function Image-File($Title) {
    $source=$script:Config.Sources[$script:SourceIndex]; $script:SourceIndex++
    return $source.Path
}
function Read-Host($Prompt) {
    if ($Prompt -like '*添加一个数据卷*') { if ($script:SourceIndex -lt $script:Config.Sources.Count) { return 'Y' }; return '' }
    if ($Prompt -like '该卷在原电脑*') { return $script:Config.Sources[$script:SourceIndex].Letter }
    if ($Prompt -like '输入需要清空*') { return [string]$script:Config.TargetNumber }
    if ($Prompt -like '是否注入*') { if ($script:Config.ExtraDrivers) { return 'Y' }; return '' }
    if ($Prompt -like '*ERASE-*') {
        Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing
        $dialog=[Windows.Forms.Form]::new(); $dialog.Text='最后确认：清空目标硬盘'; $dialog.Size=[Drawing.Size]::new(900,650); $dialog.StartPosition='CenterScreen'
        $dialog.ShowInTaskbar=$true; $dialog.TopMost=$true
        $dialog.Add_Shown({ $this.WindowState='Normal'; $this.BringToFront(); $this.Activate() })
        $layout=[Windows.Forms.TableLayoutPanel]::new(); $layout.Dock='Fill'; $layout.RowCount=4; $layout.ColumnCount=1
        $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null
        foreach ($h in @(64,40,52)) { $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,$h)) | Out-Null }
        $text=[Windows.Forms.TextBox]::new(); $text.Multiline=$true; $text.ReadOnly=$true; $text.ScrollBars='Both'; $text.Dock='Fill'
        # $plan/$job 来自部署函数的调用作用域，内容与已保存的 plan.json 相同。
        $text.Text=(($plan | ConvertTo-Json -Depth 10)+"`r`n现有分区：`r`n"+(Get-Partition -DiskNumber $script:Config.TargetNumber | Format-Table PartitionNumber,DriveLetter,Type,Size | Out-String)+"`r`n计划文件：$job\plan.json") -replace "`0",''
        $label=[Windows.Forms.Label]::new(); $label.Dock='Fill'; $label.Text=$Prompt; $label.ForeColor=[Drawing.Color]::DarkRed
        $entry=[Windows.Forms.TextBox]::new(); $entry.Dock='Fill'
        $ok=[Windows.Forms.Button]::new(); $ok.Text='确认清空并部署'; $ok.Dock='Fill'; $ok.DialogResult='OK'
        $layout.Controls.Add($text,0,0); $layout.Controls.Add($label,0,1); $layout.Controls.Add($entry,0,2); $layout.Controls.Add($ok,0,3); $dialog.Controls.Add($layout)
        Write-Host '等待最终确认：请在“最后确认：清空目标硬盘”窗口核对目标硬盘。关闭该窗口可取消；尚未清空硬盘。'
        try { if ($dialog.ShowDialog() -eq 'OK') { return $entry.Text }; return '' } finally { Write-Host '最终确认窗口已关闭。'; $dialog.Dispose() }
    }
    throw "未支持的交互：$Prompt"
}
function Backup-SelectedFiles($Root) {
    $copyTimer=[Diagnostics.Stopwatch]::StartNew()
    $script:SelectedFileFailures=@()
    $excludedExtensions=@()
    if ($script:Config.ExcludePictures) { throw '旧版全局图片排除已停用。请用新版界面指定业务图片数据文件夹，以保留程序资源。' }
    if ($script:Config.ExcludeExcel) { $excludedExtensions+=@('.xls','.xlsx','.xlsm','.xlsb','.xlt','.xltx','.xltm','.csv') }
    $excludedFolders=@(); $excludedFiles=@()
    foreach ($excluded in @($script:Config.DataExcludes | Where-Object { $_ })) {
        if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($excluded)) { throw '数据排除路径必须为完整文件或目录，不能含通配符。' }
        $excludedItem=Get-Item -LiteralPath $excluded -Force
        if ($excludedItem.PSIsContainer) { $excludedFolders+=$excludedItem.FullName.TrimEnd('\') } else { $excludedFiles+=$excludedItem.FullName }
    }
    Json-Write @{Folders=$excludedFolders;Files=$excludedFiles;Extensions=$excludedExtensions} (Join-Path $Root 'selected-exclusions.json')
    $mapping=@(); $index=0
    foreach ($kind in @('Software','RuntimeFiles')) {
        foreach ($source in @($script:Config.$kind | Where-Object { $_ })) {
            $index++; $source=[IO.Path]::GetFullPath($source)
            $skipSource=$source -in $excludedFiles
            foreach ($excludedFolder in $excludedFolders) {
                if ($source.Equals($excludedFolder,[StringComparison]::OrdinalIgnoreCase) -or $source.StartsWith($excludedFolder+'\',[StringComparison]::OrdinalIgnoreCase)) { $skipSource=$true }
            }
            if ($skipSource) { Write-Host "按选择排除数据路径：$source"; continue }
            if (!(Test-Path -LiteralPath $source)) { throw "选定文件不存在：$source" }
            $item=Get-Item -LiteralPath $source -Force
            if (!$item.PSIsContainer -and $item.Extension -in $excludedExtensions) { Write-Host "按文件类型排除：$source"; continue }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "不能直接备份链接路径：$source" }
            $sourcePrefix=$source.TrimEnd('\')+'\'
            if ($item.PSIsContainer -and ($Root+'\').StartsWith($sourcePrefix,[StringComparison]::OrdinalIgnoreCase)) { throw '备份目标位于选定源文件夹内部，请更换备份位置。' }
            $relative='SelectedFiles\{0:D3}' -f $index; $destination=Join-Path $Root $relative
            New-Item -ItemType Directory -Path $destination -Force | Out-Null
            try {
                if ($item.PSIsContainer) {
                    $copyLog=Join-Path $Root ('selected-copy-{0:D3}.log' -f $index)
                    $copyArguments=@($source,$destination,'/E','/XJ','/XJD','/XJF','/COPY:DAT','/DCOPY:DAT','/R:1','/W:1','/MT:8','/NP','/NFL','/NDL',('/UNILOG:'+$copyLog))
                    if ($excludedFolders.Count) { $copyArguments+=@('/XD')+$excludedFolders }
                    $fileExclusions=@($excludedFiles)+@($excludedExtensions | ForEach-Object { '*'+$_ })
                    if ($fileExclusions.Count) { $copyArguments+=@('/XF')+$fileExclusions }
                    & robocopy.exe @copyArguments | Out-Host
                    if ($LASTEXITCODE -gt 7) { throw "选定文件复制失败：$source，退出码 $LASTEXITCODE。详细日志：$copyLog" }
                } else { Copy-Item -LiteralPath $source -Destination $destination -Force }
            } catch {
                $script:SelectedFileFailures+=[pscustomobject]@{Kind=$kind;Source=$source;PartialPayload=$relative;Error=$_.Exception.Message}
                Json-Write @($script:SelectedFileFailures) (Join-Path $Root 'selected-failures.json')
                if (!$script:Config.SystemImage) { throw }
                Write-Host ("警告：该项独立文件备份不完整，将继续其他项目及完整系统镜像。"+$_.Exception.Message) -ForegroundColor Yellow
                continue
            }
            $mapping+=[pscustomobject]@{Kind=$kind;Source=$source;Directory=[bool]$item.PSIsContainer;Payload=$relative}
        }
    }
    Json-Write $mapping (Join-Path $Root 'selected-paths.json')
    Json-Write @($script:Config.RuntimeVersions | Where-Object { $_ }) (Join-Path $Root 'runtime-versions.json')
    Json-Write @($script:Config.DependencyReports | Where-Object { $_ }) (Join-Path $Root 'dependency-report.json')
    Write-PerfStage '所选软件及环境文件复制' $copyTimer
    $hashTimer=[Diagnostics.Stopwatch]::StartNew()
    # Stream enumeration and JSON output so large small-file sets stay bounded in memory.
    $nativeRoot=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root)
    $hashPath=Join-Path $nativeRoot 'selected-hashes.json'
    $partialPath=$hashPath+'.partial'
    # Windows PowerShell 5.1 的 Resolve-Path 会把部分长路径误报为不存在。
    # 从枚举到两次读取都使用扩展路径，清单仍只记录相对路径。
    $readRoot=$nativeRoot.TrimEnd('\')
    if ($PSVersionTable.PSVersion.Major -eq 5 -and $readRoot -match '^[A-Za-z]:\\') {
        $readRoot='\\?\'+$readRoot
    }
    $readPrefix=$readRoot+'\'
    $writer=[IO.StreamWriter]::new($partialPath,$false,[Text.UTF8Encoding]::new($true))
    $counter=@{Count=0}
    try {
        $writer.Write('[')
        foreach ($row in $mapping) {
            Get-ChildItem -LiteralPath ($readPrefix+$row.Payload) -Recurse -File -Force -ErrorAction Stop | ForEach-Object {
                $file=$_
                if (!$file.FullName.StartsWith($readPrefix,[StringComparison]::OrdinalIgnoreCase)) { throw "校验文件路径与备份目录不符：$($file.FullName)" }
                $digest=Get-SelectedPayloadDigest $file ([bool]$script:Config.FastSelectedHash)
                $record=[pscustomobject]@{Path=$file.FullName.Substring($readPrefix.Length);Length=$file.Length;SHA256=$digest}
                if ($counter.Count) { $writer.Write(',') }
                $writer.WriteLine()
                $writer.Write((ConvertTo-Json -InputObject $record -Compress))
                $counter.Count++
                if ($counter.Count % 1000 -eq 0) { $writer.Flush(); Write-Host ("已校验文件："+$counter.Count) }
            }
        }
        $writer.WriteLine(); $writer.Write(']')
    } finally { $writer.Dispose() }
    Move-Item -LiteralPath $partialPath -Destination $hashPath -Force
    Write-PerfStage '所选文件清单及完整性校验' $hashTimer
    Write-Host "选定的软件/环境文件备份并校验完成：$($counter.Count) 个文件。路径对照见 selected-paths.json。"
    if ($script:SelectedFileFailures.Count) { Write-Host "另有 $($script:SelectedFileFailures.Count) 项独立文件备份失败，部分副本未列入已校验清单，详见 selected-failures.json。" -ForegroundColor Yellow }
}
function Move-ImageFolder($Source,$Destination,$AllowedRoot) {
    $src=[IO.Path]::GetFullPath($Source).TrimEnd('\'); $dst=[IO.Path]::GetFullPath($Destination).TrimEnd('\')
    $allowed=[IO.Path]::GetFullPath($AllowedRoot).TrimEnd('\')+'\'
    foreach ($path in @($src,$dst)) {
        if (!$path.StartsWith($allowed,[StringComparison]::OrdinalIgnoreCase)) { throw '镜像归档路径超出目标备份盘。' }
        $cursor=$path
        while ($cursor) {
            if (Test-Path -LiteralPath $cursor) { if ((Get-Item -LiteralPath $cursor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '镜像归档路径不能包含链接或卷挂载点。' } }
            $parent=Split-Path $cursor -Parent; if ($parent -eq $cursor) { break }; $cursor=$parent
        }
    }
    if (!(Test-Path -LiteralPath $src -PathType Container)) { throw "待归档镜像目录不存在：$src" }
    if ((Test-Path -LiteralPath $dst) -or $dst.Equals($src,[StringComparison]::OrdinalIgnoreCase) -or $dst.StartsWith($src+'\',[StringComparison]::OrdinalIgnoreCase)) { throw '镜像归档目标已存在或位于源镜像内部，拒绝覆盖。' }
    if ([IO.Path]::GetPathRoot($src) -ne [IO.Path]::GetPathRoot($dst)) { throw '镜像归档仅允许同卷移动。' }
    $parent=Split-Path $dst -Parent; if (!(Test-Path -LiteralPath $parent -PathType Container)) { throw '镜像归档父目录不存在。' }
    Write-Host "完整归档镜像：$src → $dst"
    [IO.Directory]::Move($src,$dst)
}
function Backup-System {
    $direct=[bool]($script:Config.SystemImage -and $script:Config.DirectWim)
    if ($direct -and $script:Config.FilteredVhdx) { throw '请选择直出 WIM 或过滤 VHDX，不能同时使用。' }
    if ($script:Config.SystemImage -and $script:Config.SoftwareOnly) { throw '仅软件模式与完整镜像设置冲突。请重新选择。' }
    if ($script:Config.SystemImage -and !$script:Config.FilteredVhdx -and !$direct -and ($script:Config.ExcludeExcel -or @($script:Config.DataExcludes | Where-Object { $_ }).Count)) { throw '已选择数据排除，请选择过滤 VHDX 或直出 WIM，确保镜像排除这些内容。' }
    $destination=Absolute $script:Config.Destination
    if (!(Test-Path -LiteralPath $destination -PathType Container)) { throw '备份位置不存在。' }
    $targetNumber=Disk-ForPath $destination
    if ($script:Config.SystemImage -and $targetNumber -eq (Disk-ForPath $env:SystemRoot)) { throw '系统镜像目标必须在另一块物理硬盘上。' }
    $letter=([IO.Path]::GetPathRoot($destination)).Substring(0,1); $target=$letter+':'
    if ((Get-Volume -DriveLetter $letter).FileSystem -ne 'NTFS') { throw '备份目标需要 NTFS 格式。' }
    $volumes=@(@($env:SystemDrive)+@($script:Config.Volumes) | Select-Object -Unique); $used=0L
    foreach ($volume in @($volumes | Where-Object { $script:Config.SystemImage })) {
        if ($volume -notmatch '^[A-Za-z]:$') { throw '卷配置不合法。' }
        if ((Disk-ForPath ($volume+'\')) -eq $targetNumber) { throw '备份目标硬盘不能包含待备份卷。' }
        $v=Get-Volume -DriveLetter $volume.Substring(0,1); $used+=$v.Size-$v.SizeRemaining
    }
    if ($direct) { Assert-DirectWimSelection $volumes @($script:Config.DataExcludes | Where-Object { $_ }) }
    $activeImage=$target+'\WindowsImageBackup'
    if ($script:Config.SystemImage -and ($destination.TrimEnd('\')+'\').StartsWith($activeImage+'\',[StringComparison]::OrdinalIgnoreCase)) { throw '备份保存位置不能位于正在使用的 WindowsImageBackup 目录内部。' }
    if ($script:Config.SystemImage -and !$script:Config.FilteredVhdx -and !$direct -and (Get-Volume -DriveLetter $letter).SizeRemaining -lt $used) { throw '目标剩余空间不足，请更换备份盘。' }
    $selectedCount=@($script:Config.Software | Where-Object { $_ }).Count+@($script:Config.RuntimeFiles | Where-Object { $_ }).Count+@($script:Config.RuntimeVersions | Where-Object { $_ }).Count
    if (!$script:Config.SystemImage -and !$script:Config.Drivers -and !$script:Config.Environment -and !$selectedCount) { throw '请至少选择一种备份内容。' }
    $root=Join-Path $destination ('SystemBackup-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
    New-Item -ItemType Directory -Path $root | Out-Null
    $script:BackupOutputRoot=$root
    $info=[ordered]@{Status='InProgress';Created=(Get-Date).ToString('o');Computer=$env:COMPUTERNAME;Volumes=$volumes;ImageRoot=(Join-Path $root 'WindowsImageBackup');PreviousImageArchive=$null;PendingImageRoot=$null;Drivers=[bool]$script:Config.Drivers;Environment=[bool]$script:Config.Environment}
    $info.FilteredVhdx=[bool]($script:Config.SystemImage -and $script:Config.FilteredVhdx)
    if ($info.FilteredVhdx) { $info.ImageRoot=Join-Path $root 'FilteredVhdx' }
    if ($direct) { $info.DirectWim=$true; $info.ImageRoot=Join-Path $root 'DeployPackage' }
    Json-Write $info (Join-Path $root 'backup.json')
    $imageAttempted=$false
    try {
        $info.DataExcludes=@($script:Config.DataExcludes | Where-Object { $_ }); $info.ExcludeExcel=[bool]$script:Config.ExcludeExcel
        Json-Write $info (Join-Path $root 'backup.json')
        Backup-SelectedFiles $root
        $info.SelectedFileFailures=@($script:SelectedFileFailures)
        Json-Write $info (Join-Path $root 'backup.json')
        if ($script:Config.Environment) {
            Json-Write @{User=[Environment]::GetEnvironmentVariables('User');Machine=[Environment]::GetEnvironmentVariables('Machine')} (Join-Path $root 'environment.json')
            Get-WindowsOptionalFeature -Online | Select-Object FeatureName,State | Export-Csv -LiteralPath (Join-Path $root 'windows-features.csv') -Encoding UTF8 -NoTypeInformation
        }
        if ($script:Config.Drivers) {
            $drivers=Join-Path $root 'Drivers'; New-Item -ItemType Directory -Path $drivers | Out-Null
            Native 'dism.exe' @('/Online','/Export-Driver',('/Destination:'+$drivers))
        }
        if ($script:Config.SystemImage) {
            if ($direct) { Backup-DirectWim $root $volumes }
            elseif ($info.FilteredVhdx) { Backup-FilteredVhdx $root $volumes }
            else {
            if (Test-Path -LiteralPath $activeImage) {
                $archive=Join-Path $destination ('ArchivedImage-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
                New-Item -ItemType Directory -Path $archive | Out-Null
                $archivedImage=Join-Path $archive 'WindowsImageBackup'
                Json-Write @{Status='Planned';Original=$activeImage;Archive=$archivedImage;Note='原镜像归档，不代表重新验证旧镜像有效性。'} (Join-Path $archive 'archive.json')
                $mediaId=Join-Path ($target+'\') 'MediaID.bin'
                if (Test-Path -LiteralPath $mediaId -PathType Leaf) { Copy-Item -LiteralPath $mediaId -Destination $archive -Force }
                Move-ImageFolder $activeImage $archivedImage ($target+'\')
                $info.PreviousImageArchive=$archivedImage; Json-Write $info (Join-Path $root 'backup.json')
                Json-Write @{Status='Archived';Original=$activeImage;Archive=$archivedImage;Note='完整同卷移动，未覆盖或合并旧镜像。'} (Join-Path $archive 'archive.json')
            }
            if (Test-Path -LiteralPath $activeImage) { throw '盘根目录仍存在活动镜像，拒绝启动新备份。' }
            $imageAttempted=$true; $info.PendingImageRoot=$activeImage; Json-Write $info (Join-Path $root 'backup.json')
            Native 'wbadmin.exe' @('start','backup',('-backupTarget:'+$target),('-include:'+($volumes -join ',')),'-allCritical','-vssCopy','-quiet')
            Native 'wbadmin.exe' @('get','versions',('-backupTarget:'+$target))
            if (!(Test-Path -LiteralPath $activeImage -PathType Container)) { throw '系统命令结束但没有找到新镜像目录，请检查日志。' }
            Move-ImageFolder $activeImage $info.ImageRoot ($target+'\')
            $info.PendingImageRoot=$null
            if (Test-Path -LiteralPath (Join-Path ($target+'\') 'MediaID.bin') -PathType Leaf) { Copy-Item -LiteralPath (Join-Path ($target+'\') 'MediaID.bin') -Destination $root -Force }
            }
        }
        $info.Status='Complete'
        if ($script:SelectedFileFailures.Count) { $info.Status='Partial'; $script:BackupHasWarnings=$true }
        Json-Write $info (Join-Path $root 'backup.json')
        if ($info.Status -eq 'Partial') { Write-Host "备份完成但含警告：$root。独立软件文件存在失败项，请查看 selected-failures.json；系统镜像步骤已完成。" -ForegroundColor Yellow }
        else { Write-Host "备份完成：$root" -ForegroundColor Green }
        if ($script:Config.SystemImage -and !$direct) { Write-Host "系统镜像位置：$($info.ImageRoot)。下一步选择 VHDX 准备部署包。" }
        Write-Host '所选软件/环境文件在 SelectedFiles 内；runtime-versions.json 只是版本记录。单独文件备份不生成可启动系统。'
    } catch {
        $failure=$_
        $info.Status='Failed'
        $info.LastError=$failure.Exception.Message
        $info.ErrorLocation=$failure.ScriptStackTrace
        if ($imageAttempted -and (Test-Path -LiteralPath $activeImage -PathType Container) -and !(Test-Path -LiteralPath $info.ImageRoot)) {
            try { Move-ImageFolder $activeImage $info.ImageRoot ($target+'\'); $info.PendingImageRoot=$null }
            catch { Write-Host "本次残留镜像仍在 $activeImage，未删除。归档失败：$($_.Exception.Message)" -ForegroundColor Yellow }
        }
        Json-Write $info (Join-Path $root 'backup.json'); throw $failure
    }
}
$status='Failed'; $errorMessage=$null; $started=$false; $mutex=$null; $locked=$false
try {
    if (!(Is-Admin)) { throw '任务需要管理员权限。' }
    if (![Environment]::Is64BitProcess) { throw '需要 64 位 Windows PowerShell。' }
    $mutex=[Threading.Mutex]::new($false,'Global\CodexDiskDeployment')
    try { $locked=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked=$true }
    if (!$locked) { throw '已有任务运行，请等待完成。' }
    Microsoft.PowerShell.Host\Start-Transcript -LiteralPath $script:Config.LogPath | Out-Null; $started=$true
    # 核心函数的内层日志由本任务统一捕获，避免嵌套 Transcript。
    function Start-Transcript { param($LiteralPath) }
    function Stop-Transcript {}
    Write-Host "开始任务：$($script:Config.Action)"
    Write-Host ('开始时间：'+$taskStarted.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))
    switch ($script:Config.Action) {
        'Backup' { Backup-System }
        'ResumeBackup' { Resume-FilteredBackup $script:Config.ResumeBackup }
        'Prepare' {
            $sources=@($script:Config.Sources)
            if ($sources.Count -lt 1 -or $sources.Count -gt 12 -or $sources[0].Letter -ne 'C') { throw '第一项应为系统卷 C，最多 12 卷。' }
            Prepare
        }
        'Verify' {
            $package=Resolve-DeployFolder $script:Config.Package
            $m=Check-Package $package
            Write-Host ('只读校验通过：'+$package+'；卷：'+($m.Volumes.Letter -join ', '))
        }
        'Deploy' { Deploy }
        default { throw '任务类型无效。' }
    }
    $status='Complete'
    if ($script:BackupHasWarnings) { $status='Partial' }
} catch { $errorMessage=$_.Exception.Message; Write-Host $errorMessage -ForegroundColor Red; Write-Host $_.ScriptStackTrace }
finally {
    $taskFinished=[DateTimeOffset]::Now
    $durationSeconds=[math]::Max(0,($taskFinished-$taskStarted).TotalSeconds)
    if ($started) {
        Write-Host ('结束时间：'+$taskFinished.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))
        Write-Host ('总耗时：'+[TimeSpan]::FromSeconds($durationSeconds).ToString())
    }
    if ($started) { Microsoft.PowerShell.Host\Stop-Transcript | Out-Null }
    if ($script:BackupOutputRoot -and (Test-Path -LiteralPath $script:Config.LogPath)) {
        try { Copy-Item -LiteralPath $script:Config.LogPath -Destination (Join-Path $script:BackupOutputRoot ('task-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6)+'.log')) } catch { Write-Host ('任务日志留存失败：'+$_.Exception.Message) }
    }
    Json-Write @{Status=$status;Error=$errorMessage;Started=$taskStarted.ToString('o');Finished=$taskFinished.ToString('o');DurationSeconds=$durationSeconds;Action=$script:Config.Action;PackageFolder=$script:ReadyPackage;BackupFolder=$script:BackupOutputRoot} $script:Config.StatusPath
    if ($locked) { $mutex.ReleaseMutex() }; if ($mutex) { $mutex.Dispose() }
}
if ($status -notin @('Complete','Partial')) { exit 1 }
