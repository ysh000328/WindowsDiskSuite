param([switch]$Preview,[switch]$StartupTest)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$Root=$PSScriptRoot
. (Join-Path $Root 'SelectionUI.ps1')
. (Join-Path $Root 'AutoDetectUI.ps1')
. (Join-Path $Root 'WorkflowUX.ps1')
$script:Selections=@{Software=@();RuntimeFiles=@();RuntimeVersions=@()}
$script:Task=$null; $script:LogPath=$null; $script:StatusPath=$null; $script:LastText=''; $script:DiskItems=@()
$script:TaskStarted=$null; $script:TaskFinished=$null; $script:LastReadyPackage=$null
function Update-TaskTiming {
    if (!$script:TaskStarted) { $timing.Text='开始时间：—    结束时间：—    耗时：—'; return }
    $end=[DateTimeOffset]::Now
    $endText='进行中'
    if ($script:TaskFinished) { $end=$script:TaskFinished; $endText=$end.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') }
    $elapsed=$end-$script:TaskStarted
    $duration='{0:00}:{1:00}:{2:00}' -f [math]::Floor([math]::Max(0,$elapsed.TotalHours)),$elapsed.Minutes,$elapsed.Seconds
    $timing.Text='开始时间：'+$script:TaskStarted.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')+'    结束时间：'+$endText+'    耗时：'+$duration
}
function New-Label($Text) { $o=[Windows.Forms.Label]::new(); $o.Text=$Text; $o.AutoSize=$true; $o.MaximumSize=[Drawing.Size]::new(980,0); $o.Margin=[Windows.Forms.Padding]::new(8); return $o }
function New-Button($Text) { $o=[Windows.Forms.Button]::new(); $o.Text=$Text; $o.AutoSize=$true; $o.MinimumSize=[Drawing.Size]::new(120,34); $o.Margin=[Windows.Forms.Padding]::new(6); return $o }
function New-Check($Text,$Checked=$false) { $o=[Windows.Forms.CheckBox]::new(); $o.Text=$Text; $o.AutoSize=$true; $o.Checked=$Checked; $o.Margin=[Windows.Forms.Padding]::new(8); return $o }
function Select-Folder($Box,$Description) {
    $d=[Windows.Forms.FolderBrowserDialog]::new(); $d.Description=$Description
    try { if ($d.ShowDialog() -eq 'OK') { $Box.Text=$d.SelectedPath } } finally { $d.Dispose() }
}
function Assert-FolderSelection($Box,$Caption,$Hint) {
    $path=$Box.Text.Trim()
    if (!$path) {
        $reason="尚未填写「$Caption」。"
    } elseif (!(Test-Path -LiteralPath $path -PathType Container -ErrorAction SilentlyContinue)) {
        $reason="「$Caption」文件夹不存在或无法访问：$path"
    } else {
        $Box.Text=$path
        return
    }
    $null=$Box.Focus()
    $Box.SelectAll()
    throw ($reason+"`r`n请点击「选择文件夹」，"+$Hint)
}
function Select-VHD {
    $d=[Windows.Forms.OpenFileDialog]::new(); $d.Title='选择系统备份中的 VHDX/VHD'; $d.Filter='系统备份虚拟磁盘|*.vhdx;*.vhd'
    try { if ($d.ShowDialog() -eq 'OK') { return $d.FileName }; return $null } finally { $d.Dispose() }
}
function Add-Row($Panel,$Control) {
    $row=$Panel.RowCount; $Panel.RowCount++
    $Panel.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::AutoSize)) | Out-Null
    $Panel.Controls.Add($Control,0,$row)
}
function New-Page($Title) {
    $page=[Windows.Forms.TabPage]::new($Title); $page.AutoScroll=$true
    $panel=[Windows.Forms.TableLayoutPanel]::new(); $panel.Dock='Top'; $panel.AutoSize=$true; $panel.ColumnCount=1; $panel.RowCount=0; $panel.Padding=[Windows.Forms.Padding]::new(10)
    $panel.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null
    $page.Controls.Add($panel); $tabs.TabPages.Add($page); return $panel
}
function Path-Row($Caption) {
    $panel=[Windows.Forms.TableLayoutPanel]::new(); $panel.Dock='Top'; $panel.AutoSize=$true; $panel.ColumnCount=3
    $panel.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Absolute,145)) | Out-Null
    $panel.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null
    $panel.ColumnStyles.Add([Windows.Forms.ColumnStyle]::new([Windows.Forms.SizeType]::Absolute,140)) | Out-Null
    $label=New-Label $Caption; $box=[Windows.Forms.TextBox]::new(); $box.Dock='Fill'; $box.Margin=[Windows.Forms.Padding]::new(6,12,6,6)
    $button=New-Button '选择文件夹'; $panel.Controls.Add($label,0,0); $panel.Controls.Add($box,1,0); $panel.Controls.Add($button,2,0)
    return @{Panel=$panel;Box=$box;Button=$button}
}
function Error-Box($Message) { [Windows.Forms.MessageBox]::Show([string]$Message,'无法开始任务','OK','Warning') | Out-Null }
function Start-JobUI($Action,$Settings) {
    if ($script:Task -and !$script:Task.HasExited) { throw '请等待当前任务完成。' }
    if (!$Preview) {
        $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
        if (!([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '请通过启动工具.cmd 以管理员权限运行。' }
    }
    $dir=Join-Path ([IO.Path]::GetTempPath()) ('DiskSuiteJob-'+[guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $Settings.Action=$Action; $Settings.LogPath=Join-Path $dir 'job.log'; $Settings.StatusPath=Join-Path $dir 'status.json'
    $launchTime=[DateTimeOffset]::Now
    $Settings.Started=$launchTime.ToString('o')
    $config=Join-Path $dir 'config.json'; ConvertTo-Json -InputObject $Settings -Depth 15 | Set-Content -LiteralPath $config -Encoding UTF8
    $script:LogPath=$Settings.LogPath; $script:StatusPath=$Settings.StatusPath; $script:LastText=''
    $script:LastLogStamp=''
    $log.Clear(); $log.AppendText("任务启动：$Action`r`n日志：$($script:LogPath)`r`n")
    $worker=Join-Path $Root 'GuiWorker.ps1'
    # 部署工作进程会显示最终确认窗，不能继承隐藏窗口启动状态。
    $workerWindowStyle=if ($Action -eq 'Deploy') { 'Normal' } else { 'Hidden' }
    $script:Task=Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle $workerWindowStyle -PassThru -ArgumentList @('-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',('"'+$worker+'"'),'-ConfigPath',('"'+$config+'"'))
    $script:TaskStarted=$launchTime; $script:TaskFinished=$null; Update-TaskTiming
    $useReady.Enabled=$false; $openOutput.Enabled=$false
    $tabs.Enabled=$false; $progress.Style='Marquee'; $status.Text=if ($Action -eq 'Deploy') { '正在校验，请勿拔盘。校验通过后才会弹出最终确认。' } else { '正在运行，请勿关闭窗口或拔出硬盘。' }
    $timer.Start()
}
$form=[Windows.Forms.Form]::new(); $form.Text='系统备份与硬盘部署'; $form.Size=[Drawing.Size]::new(1130,940); $form.MinimumSize=[Drawing.Size]::new(920,700); $form.StartPosition='CenterScreen'; $form.Font=[Drawing.Font]::new('Microsoft YaHei UI',9)
$form.Add_Shown({ $form.WindowState='Normal'; $form.BringToFront(); $form.Activate() })
$layout=[Windows.Forms.TableLayoutPanel]::new(); $layout.Dock='Fill'; $layout.ColumnCount=1; $layout.RowCount=7
foreach ($height in @(46,0,32,190,40,40,45)) { if ($height -eq 0) { $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null } else { $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,$height)) | Out-Null } }
$form.Controls.Add($layout)
$header=New-Label '① 系统备份    ② 准备部署包（直出 WIM 可跳过）    ③ 只读验包 / 人工确认后写入新硬盘'
$layout.Controls.Add($header,0,0)
$tabs=[Windows.Forms.TabControl]::new(); $tabs.Dock='Fill'; $layout.Controls.Add($tabs,0,1)
$progress=[Windows.Forms.ProgressBar]::new(); $progress.Dock='Fill'; $layout.Controls.Add($progress,0,2)
$log=[Windows.Forms.TextBox]::new(); $log.Dock='Fill'; $log.Multiline=$true; $log.ReadOnly=$true; $log.ScrollBars='Both'; $log.WordWrap=$false; $log.Font=[Drawing.Font]::new('Consolas',9); $layout.Controls.Add($log,0,3)
$status=New-Label '就绪。日志显示实际工具进度；进度条表示任务正在运行，不代表整体百分比。'; $layout.Controls.Add($status,0,4)
$timing=New-Label ''; $timing.Dock='Fill'; $layout.Controls.Add($timing,0,5); Update-TaskTiming
$actions=[Windows.Forms.FlowLayoutPanel]::new(); $actions.Dock='Fill'; $actions.WrapContents=$false
$useReady=New-Button '把本次部署包带入③'; $useReady.Enabled=$false
$openOutput=New-Button '打开本次输出目录'; $openOutput.Enabled=$false
$actions.Controls.AddRange(@($useReady,$openOutput)); $layout.Controls.Add($actions,0,6)

$b=New-Page '① 系统备份'
Add-Row $b (New-Label '可单独备份选定软件和环境文件；若需要生成可启动系统部署包，还需勾选完整系统镜像。备份前请关闭软件。')
$backupPath=Path-Row '备份保存位置'; Add-Row $b $backupPath.Panel
$backupPath.Button.Add_Click({ Select-Folder $backupPath.Box '选择另一块物理硬盘上的备份文件夹（NTFS）' })
$selectSoftware=New-Button '选择需要备份的软件和运行环境…'; Add-Row $b $selectSoftware
$selectionSummary=New-Label '尚未选择软件或运行环境文件。'; Add-Row $b $selectionSummary
$selectSoftware.Add_Click({
    $selection=Edit-SoftwareSelection $script:Selections
    if ($selection) {
        $script:Selections=$selection
        $selectionSummary.Text=('已选：{0} 个软件/配置目录，{1} 项环境文件，排除 {2} 个数据路径。' -f $selection.Software.Count,$selection.RuntimeFiles.Count,$selection.DataExcludes.Count)
        if ($selection.ExcludeExcel) { $selectionSummary.Text+=' 已启用全局 Excel / CSV 排除。' }
        if ($selection.SoftwareOnly) { $image.Checked=$false }
        $image.Enabled=$true
    }
})
$image=New-Check '同时创建完整系统镜像（生成可启动部署包时需要，包含整个系统卷）' $false; Add-Row $b $image
$filteredVhdx=New-Check '生成过滤后的 VHDX（排除指定数据目录和已勾选的表格类型）' $true; Add-Row $b $filteredVhdx
$directWim=New-Check '加速：从快照直出 WIM 部署包（跳过第②步，不生成 VHDX）'; Add-Row $b $directWim
$directWim.Enabled=$image.Checked; $filteredVhdx.Enabled=$image.Checked
$directWim.Add_CheckedChanged({ if ($directWim.Checked) { $filteredVhdx.Checked=$false } })
$filteredVhdx.Add_CheckedChanged({ if ($filteredVhdx.Checked) { $directWim.Checked=$false } })
Add-Row $b (New-Label '以下仅用于完整镜像的额外卷，不代表逐个选择软件。软件在 D 盘时请包含 D；目标盘不能同时备份。')
$volumes=[Windows.Forms.CheckedListBox]::new(); $volumes.Dock='Top'; $volumes.Height=72; $volumes.CheckOnClick=$true; $volumes.Enabled=$image.Checked; Add-Row $b $volumes
$image.Add_CheckedChanged({ $volumes.Enabled=$image.Checked; $directWim.Enabled=$image.Checked; $filteredVhdx.Enabled=$image.Checked })
$drivers=New-Check '单独导出第三方 INF 驱动' $false; Add-Row $b $drivers
$fastHash=New-Check '加快独立文件校验：普通路径锁定后计算一次 SHA256（不影响镜像校验）' $false; Add-Row $b $fastHash
$environment=New-Check '单独保存环境变量与 Windows 功能清单（变量可能含密钥，请保护备份盘）' $true; Add-Row $b $environment
Add-Row $b (New-Label '过滤 VHDX 从只读快照筛选生成，程序图片保留；输出每卷独立 VHDX，使用本工具准备部署包。仅当两种格式均不勾选时，使用原有 WindowsImageBackup 流程。直出 WIM 仍按所选卷、数据排除和表格设置捕获。')
$backupButton=New-Button '开始备份'; Add-Row $b $backupButton
$resumeBackup=New-Button '选择已有备份，继续生成 VHDX（跳过文件复制）'; Add-Row $b $resumeBackup
$resumeBackup.Add_Click({
    $pick=[Windows.Forms.FolderBrowserDialog]::new(); $pick.Description='选择含 backup.json 的 SystemBackup 目录，需在原电脑运行'
    try {
        if ($pick.ShowDialog() -eq 'OK') {
            if (!(Test-Path -LiteralPath (Join-Path $pick.SelectedPath 'backup.json'))) { throw '请选择含 backup.json 的备份目录。' }
            Start-JobUI 'ResumeBackup' @{ResumeBackup=$pick.SelectedPath}
        }
    } catch { Error-Box $_.Exception.Message } finally { $pick.Dispose() }
})
$backupButton.Add_Click({ try {
    Assert-FolderSelection $backupPath.Box '备份保存位置' '选择 NTFS 备份盘上的已有文件夹。创建系统镜像时，备份盘须与所有待备份卷分属不同物理硬盘。'
    Start-JobUI 'Backup' @{Destination=$backupPath.Box.Text;SystemImage=$image.Checked;FilteredVhdx=$filteredVhdx.Checked;DirectWim=$directWim.Checked;FastSelectedHash=$fastHash.Checked;Drivers=$drivers.Checked;Environment=$environment.Checked;Volumes=@($volumes.CheckedItems | ForEach-Object { ([string]$_).Substring(0,2) });Software=$script:Selections.Software;RuntimeFiles=$script:Selections.RuntimeFiles;RuntimeVersions=$script:Selections.RuntimeVersions;DependencyReports=$script:Selections.DependencyReports;DataExcludes=$script:Selections.DataExcludes;SoftwareOnly=(!$image.Checked -and $script:Selections.SoftwareOnly);ExcludeExcel=$script:Selections.ExcludeExcel}
} catch { Error-Box $_.Exception.Message } })

$p=New-Page '② 准备部署包'
Add-Row $p (New-Label '从已有 WindowsImageBackup 读取系统卷 VHDX，并转换成可重复使用的 WIM 部署包。源镜像只读，不修改。')
$sourceRow=[Windows.Forms.FlowLayoutPanel]::new(); $sourceRow.Dock='Top'; $sourceRow.AutoSize=$true
$addSystem=New-Button '选择系统卷 C 镜像'; $addData=New-Button '添加数据卷镜像'; $remove=New-Button '移除所选'
$dataLetter=[Windows.Forms.ComboBox]::new(); $dataLetter.DropDownStyle='DropDownList'; $dataLetter.Width=60
foreach ($l in [char[]](68..90)) { $null=$dataLetter.Items.Add([string]$l) }; $dataLetter.SelectedIndex=0
$sourceRow.Controls.AddRange(@($addSystem,$dataLetter,$addData,$remove)); Add-Row $p $sourceRow
$sources=[Windows.Forms.ListView]::new(); $sources.Dock='Top'; $sources.Height=120; $sources.View='Details'; $sources.FullRowSelect=$true; $sources.MultiSelect=$false
$null=$sources.Columns.Add('原盘符',75); $null=$sources.Columns.Add('VHDX / VHD 路径',830); Add-Row $p $sources
$addSystem.Add_Click({ $file=Select-VHD; if ($file) { foreach ($row in @($sources.Items)) { if ($row.Text -eq 'C') { $sources.Items.Remove($row) } }; $row=[Windows.Forms.ListViewItem]::new('C'); $null=$row.SubItems.Add($file); $sources.Items.Insert(0,$row) } })
$addData.Add_Click({ $letter=[string]$dataLetter.SelectedItem; foreach ($row in $sources.Items) { if ($row.Text -eq $letter) { Error-Box '该盘符已添加，请先移除再更换。'; return } }; $file=Select-VHD; if ($file) { $row=[Windows.Forms.ListViewItem]::new($letter); $null=$row.SubItems.Add($file); $null=$sources.Items.Add($row) } })
$remove.Add_Click({ if ($sources.SelectedItems.Count) { $sources.Items.Remove($sources.SelectedItems[0]) } })
$packagePath=Path-Row '部署包保存位置'; Add-Row $p $packagePath.Panel
$packagePath.Button.Add_Click({ Select-Folder $packagePath.Box '选择有足够空间的部署包保存位置（不要选待清空新盘）' })
$excludeOneDrive=New-Check '排除所有用户 OneDrive 目录（其中已下载的本地文件也不进入部署包，请另存云盘数据）' $false; Add-Row $p $excludeOneDrive
$script:CaptureExcludes=@()
$exclusionRow=[Windows.Forms.FlowLayoutPanel]::new(); $exclusionRow.Dock='Top'; $exclusionRow.AutoSize=$true
$editExclusions=New-Button '设置不纳入部署包的路径…'; $exclusionCount=New-Label '自定义排除：0 项'; $exclusionRow.Controls.AddRange(@($editExclusions,$exclusionCount)); Add-Row $p $exclusionRow
 $reuseDataExclusions=New-Button '沿用本次数据排除设置'
 $exclusionRow.Controls.Add($reuseDataExclusions)
 $captureExcludeExcel=New-Check '部署镜像排除 Excel/CSV 表格（含模板，确认软件不依赖这些文件）' $false
 Add-Row $p $captureExcludeExcel
 $reuseDataExclusions.Add_Click({
     $script:CaptureExcludes=@(@($script:CaptureExcludes)+@($script:Selections.DataExcludes) | Where-Object { $_ } | Sort-Object -Unique)
     $captureExcludeExcel.Checked=[bool]$script:Selections.ExcludeExcel
     $exclusionCount.Text='自定义排除：'+$script:CaptureExcludes.Count+' 项'
 })
 Add-Row $p (New-Label '最终 WIM 按排除设置生成；原始 VHDX 仍含全部数据。读取源备份 backup.json 时也会沿用其中的排除设置。')
$editExclusions.Add_Click({
    $picker=[Windows.Forms.Form]::new(); $picker.Text='明确排除文件或目录（不修改原镜像和安全防护）'; $picker.Size=[Drawing.Size]::new(900,420); $picker.StartPosition='CenterParent'
    $table=[Windows.Forms.TableLayoutPanel]::new(); $table.Dock='Fill'; $table.RowCount=3; $table.ColumnCount=1
    $table.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,80)) | Out-Null; $table.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null; $table.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,50)) | Out-Null
    $hint=New-Label '每行输入一个原卷路径，例如 D:\软件安装包\不需要的安装包目录。这些内容不会写入部署包。不是安全软件白名单，不放行被拦截文件，也不修改原镜像。'; $hint.Dock='Fill'
    $entry=[Windows.Forms.TextBox]::new(); $entry.Multiline=$true; $entry.ScrollBars='Both'; $entry.Dock='Fill'; $entry.Text=$script:CaptureExcludes -join "`r`n"
    $save=New-Button '确认排除范围'; $save.DialogResult='OK'; $save.Dock='Right'; $table.Controls.Add($hint,0,0); $table.Controls.Add($entry,0,1); $table.Controls.Add($save,0,2); $picker.Controls.Add($table)
    try { if ($picker.ShowDialog() -eq 'OK') { $script:CaptureExcludes=@($entry.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object -Unique); $exclusionCount.Text='自定义排除：'+$script:CaptureExcludes.Count+' 项' } } finally { $picker.Dispose() }
})
$resumePath=Path-Row '可选：续做失败包'; Add-Row $p $resumePath.Panel
$resumePath.Button.Add_Click({ Select-Folder $resumePath.Box '选择上次失败且已生成部分 WIM 的 DeployPackage 目录，不是上级部署包目录' })
$resumeConfirm=New-Check '续做时确认：所选 C/D 源镜像与之前相同，OneDrive 排除设置一致' $false; Add-Row $p $resumeConfirm
Add-Row $p (New-Label '第一项必须是包含 Windows 的 C 卷；软件在 D 盘时也需添加其镜像。选错系统卷会停止，不会清空任何硬盘。')
$prepareButton=New-Button '开始准备部署包'; Add-Row $p $prepareButton
$prepareButton.Add_Click({ try {
    if (!$sources.Items.Count -or $sources.Items[0].Text -ne 'C') { throw '请先选择系统卷 C 镜像。' }
    Assert-FolderSelection $packagePath.Box '部署包保存位置' '选择用于保存部署包的已有文件夹。'
    $items=@($sources.Items | ForEach-Object { @{Letter=$_.Text;Path=$_.SubItems[1].Text} })
    if ($resumePath.Box.Text -and !$resumeConfirm.Checked) { throw '续做前请勾选相同源镜像及排除设置的确认。' }
    Start-JobUI 'Prepare' @{Sources=$items;Destination=$packagePath.Box.Text;ExcludeOneDrive=$excludeOneDrive.Checked;CaptureExcludes=$script:CaptureExcludes;CaptureExcludeExcel=$captureExcludeExcel.Checked;ResumePackage=$resumePath.Box.Text;ResumeConfirmed=$resumeConfirm.Checked}
} catch { Error-Box $_.Exception.Message } })

$d=New-Page '③ 写入新硬盘'
$warning=New-Label '本页将删除目标硬盘全部分区和数据。只支持 UEFI/GPT x64；不保证跨硬件启动和软件激活。'; $warning.ForeColor=[Drawing.Color]::DarkRed; Add-Row $d $warning
$deployPath=Path-Row '选择部署包'; Add-Row $d $deployPath.Panel
$deployPath.Button.Add_Click({ Select-Folder $deployPath.Box '选择部署包或直出 WIM 的 SystemBackup 目录' })
$useReady.Add_Click({ try {
    $deployPath.Box.Text=Resolve-DeployFolder $script:LastReadyPackage
    foreach ($item in @($diskList.SelectedItems)) { $item.Selected=$false }
    $tabs.SelectedIndex=2
} catch { Error-Box $_.Exception.Message } })
$openOutput.Add_Click({ try {
    $path=$script:LastOutputFolder
    if (!(Test-Path -LiteralPath $path -PathType Container)) { throw '输出目录已移动或备份盘未连接。' }
    Start-Process -FilePath explorer.exe -ArgumentList ('"'+$path+'"') | Out-Null
} catch { Error-Box $_.Exception.Message } })
$verifyButton=New-Button '只读校验部署包（不选择、不写入硬盘）'; Add-Row $d $verifyButton
$verifyButton.Add_Click({ try {
    Assert-FolderSelection $deployPath.Box '选择部署包' '选择部署包或直出 WIM 的 SystemBackup 目录。'
    $package=Resolve-DeployFolder $deployPath.Box.Text
    $deployPath.Box.Text=$package
    Start-JobUI 'Verify' @{Package=$package}
} catch { Error-Box $_.Exception.Message } })
$diskRow=[Windows.Forms.FlowLayoutPanel]::new(); $diskRow.Dock='Top'; $diskRow.AutoSize=$true
$refresh=New-Button '刷新磁盘列表'; $diskRow.Controls.Add($refresh); Add-Row $d $diskRow
$diskList=[Windows.Forms.ListView]::new(); $diskList.Dock='Top'; $diskList.Height=140; $diskList.View='Details'; $diskList.FullRowSelect=$true; $diskList.MultiSelect=$false
foreach ($col in @(@('编号',60),@('型号',260),@('GiB',85),@('接口',80),@('序列号',245),@('系统/启动盘',110))) { $null=$diskList.Columns.Add([string]$col[0],[int]$col[1]) }; Add-Row $d $diskList
$driverPath=Path-Row '可选目标电脑驱动'; Add-Row $d $driverPath.Panel
$driverPath.Button.Add_Click({ Select-Folder $driverPath.Box '选择新电脑厂商已解压 INF 驱动；不需要时保持空白' })
Add-Row $d (New-Label '系统盘、工具盘、部署包盘会被保护。点击后先校验镜像，再弹出目标分区和部署计划；只有输入随机确认码才会清盘。')
$deployButton=New-Button '校验并查看部署计划…'; Add-Row $d $deployButton
$deployButton.Add_Click({ try {
    if ($diskList.SelectedItems.Count -ne 1) { throw '请选择目标物理硬盘。' }
    Assert-FolderSelection $deployPath.Box '选择部署包' '选择包含 deploy.json 和 WIM 文件的部署包目录。'
    $package=Resolve-DeployFolder $deployPath.Box.Text
    $deployPath.Box.Text=$package
    $disk=$diskList.SelectedItems[0].Tag
    if ($disk.IsBoot -or $disk.IsSystem) { throw '不能选择当前系统/启动盘。' }
    Start-JobUI 'Deploy' @{Package=$package;TargetNumber=[int]$disk.Number;TargetUniqueId=[string]$disk.UniqueId;TargetSize=[long]$disk.Size;ExtraDrivers=$driverPath.Box.Text}
} catch { Error-Box $_.Exception.Message } })
function Refresh-Inventory {
    $diskList.Items.Clear(); $volumes.Items.Clear()
    foreach ($disk in @(Get-Disk)) {
        $row=[Windows.Forms.ListViewItem]::new([string]$disk.Number)
        foreach ($value in @($disk.FriendlyName,([math]::Round($disk.Size/1GB,1)),([string]$disk.BusType),$disk.SerialNumber,([string]($disk.IsBoot -or $disk.IsSystem)))) { $null=$row.SubItems.Add([string]$value) }
        $row.Tag=$disk; if ($disk.IsBoot -or $disk.IsSystem) { $row.ForeColor=[Drawing.Color]::DarkRed }; $null=$diskList.Items.Add($row)
    }
    foreach ($volume in @(Get-Volume | Where-Object { $_.DriveLetter -and $_.FileSystem -eq 'NTFS' } | Sort-Object DriveLetter)) {
        $id=[string]$volume.DriveLetter+':'
        if ($id -ne $env:SystemDrive) { $null=$volumes.Items.Add(('{0}  {1}  {2} GiB' -f $id,$volume.FileSystemLabel,[math]::Round($volume.Size/1GB,1))) }
    }
}
$refresh.Add_Click({ try { Refresh-Inventory } catch { Error-Box $_.Exception.Message } })
$timer=[Windows.Forms.Timer]::new(); $timer.Interval=3000
$timer.Add_Tick({
    Update-TaskTiming
    try {
        if ($script:LogPath -and (Test-Path -LiteralPath $script:LogPath)) {
            $logInfo=Get-Item -LiteralPath $script:LogPath
            $logStamp=[string]$logInfo.Length+'|'+[string]$logInfo.LastWriteTimeUtc.Ticks
            $new=$script:LastText
            if ($logStamp -ne $script:LastLogStamp) {
                $new=((Get-Content -LiteralPath $script:LogPath -Tail 1500 -Encoding UTF8) -join "`r`n") -replace "`0",''
                $script:LastLogStamp=$logStamp
            }
            if ($new -ne $script:LastText) { $log.Text=$new; $log.SelectionStart=$log.TextLength; $log.ScrollToCaret(); $script:LastText=$new }
            if ($new -like '*等待最终确认：*' -and $new -notlike '*最终确认窗口已关闭。*') { $status.Text='等待最终确认：请切换到“最后确认：清空目标硬盘”窗口。未输入正确确认码不会开始清空。' }
            elseif ($new -like '*最终确认窗口已关闭。*') { $status.Text='最终确认窗口已关闭，正在处理结果。请等待任务结束。' }
        }
        if ($script:Task -and $script:Task.HasExited) {
            $script:TaskFinished=[DateTimeOffset]$script:Task.ExitTime
            Update-TaskTiming
            $timer.Stop(); $tabs.Enabled=$true; $progress.Style='Blocks'; $progress.Value=0
            $result=$null; if (Test-Path -LiteralPath $script:StatusPath) { $result=Get-Content -LiteralPath $script:StatusPath -Raw -Encoding UTF8 | ConvertFrom-Json }
            if ($result -and $result.Finished) { $script:TaskFinished=[DateTimeOffset]::Parse($result.Finished); Update-TaskTiming }
            $script:LastReadyPackage=$null; $script:LastOutputFolder=$null
            if ($result -and $result.Status -in @('Complete','Partial')) {
                if ($result.PackageFolder) {
                    try { $script:LastReadyPackage=Resolve-DeployFolder $result.PackageFolder }
                    catch { $log.AppendText(("`r`n部署包暂不可用："+$_.Exception.Message)) }
                }
                if ($result.BackupFolder -and (Test-Path -LiteralPath $result.BackupFolder -PathType Container)) { $script:LastOutputFolder=$result.BackupFolder }
                elseif ($script:LastReadyPackage) { $script:LastOutputFolder=$script:LastReadyPackage }
            }
            $useReady.Enabled=[bool]$script:LastReadyPackage
            $openOutput.Enabled=[bool]$script:LastOutputFolder
            if ($result -and $result.Status -eq 'Complete') {
                if ($result.Action -eq 'Verify') { $status.Text='只读校验通过。没有写入硬盘。' }
                elseif ($result.Action -eq 'Deploy') { $status.Text='写入完成，仍需装机或在隔离环境验证启动。' }
                elseif ($script:LastReadyPackage) { $status.Text='部署包已就绪。可点「把本次部署包带入③」，不会开始写盘。' }
                else { $status.Text='任务完成。可点「打开本次输出目录」。' }
            }
            elseif ($result -and $result.Status -eq 'Partial') { $status.Text='镜像步骤完成，但独立文件备份存在失败或未完成校验。请查看 backup.json 及任务日志。' }
            else { $status.Text='任务未完成或已取消，请查看日志。'; if ($result.Error) { $log.AppendText("`r`n错误：$($result.Error)") } }
        }
    } catch { $status.Text='正在等待日志更新…' }
})
$form.Add_FormClosing({ param($sender,$e) if ($script:Task -and !$script:Task.HasExited) { $e.Cancel=$true; [Windows.Forms.MessageBox]::Show('任务仍在运行。请等待完成；部署确认窗口中可以取消尚未开始的写入。','任务运行中') | Out-Null } })
try { Refresh-Inventory } catch { $status.Text='磁盘读取失败：'+$_.Exception.Message }
if ($Preview) {
    $null=Invoke-AutoDetection -RenderOnly
    $null=Edit-SoftwareSelection $script:Selections -RenderOnly
    $form.StartPosition='Manual'; $form.Location=[Drawing.Point]::new(-4000,-4000); $form.Show(); [Windows.Forms.Application]::DoEvents()
    foreach ($index in @(0,1,2)) { $tabs.SelectedIndex=$index; [Windows.Forms.Application]::DoEvents(); $bitmap=[Drawing.Bitmap]::new($form.Width,$form.Height); $form.DrawToBitmap($bitmap,[Drawing.Rectangle]::new(0,0,$form.Width,$form.Height)); $bitmap.Save((Join-Path $Root ('界面预览-'+($index+1)+'.png'))); $bitmap.Dispose() }
    Write-Host 'GUI PREVIEW PASS：三个页面已渲染，未启动任务。'; $form.Dispose()
} else {
    $startupTimer=$null
    if ($StartupTest) {
        $startupTimer=[Windows.Forms.Timer]::new(); $startupTimer.Interval=1200
        $startupTimer.Add_Tick({ $startupTimer.Stop(); Write-Host ('GUI STARTUP PASS: Visible='+$form.Visible+'; WindowState='+$form.WindowState); $form.Close() })
        $startupTimer.Start()
    }
    $null=$form.ShowDialog(); $form.Dispose()
    if ($startupTimer) { $startupTimer.Dispose() }
}
$timer.Dispose()
