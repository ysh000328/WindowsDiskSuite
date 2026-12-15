function Get-RuntimeInventory {
    $keys=@('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    @(Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'Visual C\+\+|\.NET|Python|Java|JDK|JRE|Node\.js|CUDA|Runtime|SDK|Conda' } | Select-Object DisplayName,DisplayVersion,InstallLocation | Sort-Object DisplayName,DisplayVersion -Unique)
}
function Edit-SoftwareSelection($Current,[switch]$RenderOnly) {
    $dialog=[Windows.Forms.Form]::new(); $dialog.Text='选择软件和运行环境'; $dialog.Size=[Drawing.Size]::new(1020,740); $dialog.MinimumSize=[Drawing.Size]::new(850,600); $dialog.StartPosition='CenterParent'; $dialog.Font=[Drawing.Font]::new('Microsoft YaHei UI',9)
    $outer=[Windows.Forms.TableLayoutPanel]::new(); $outer.Dock='Fill'; $outer.RowCount=4; $outer.ColumnCount=1
    $outer.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,60)) | Out-Null
    $outer.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,96)) | Out-Null
    $outer.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null
    $outer.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,52)) | Out-Null
    $dialog.Controls.Add($outer)
    $tip=New-Label '程序备份会保存 EXE 所在整个文件夹。运行环境请添加实际文件夹或安装包；运行库版本勾选仅保存清单，不能代替安装。'; $tip.Dock='Fill'; $outer.Controls.Add($tip,0,0)
    $selectionBar=[Windows.Forms.FlowLayoutPanel]::new(); $selectionBar.Dock='Fill'; $outer.Controls.Add($selectionBar,0,1)
    $autoButton=New-Button '自动识别软件、EXE 与运行依赖…'
    $softwareOnly=New-Check '仅备份软件（关闭完整系统镜像）' ([bool]$Current.SoftwareOnly)
    $selectionBar.Controls.AddRange(@($autoButton,$softwareOnly))
    $selectionBar.SetFlowBreak($softwareOnly,$true)
    $pictureHint=New-Label '图片数据请在「不备份的数据」页按文件夹排除，保留程序图片资源。'
    $excludeExcel=New-Check '排除 Excel 表格' ([bool]$Current.ExcludeExcel)
    $selectionBar.Controls.AddRange(@($excludeExcel,$pictureHint))
    $excludeExcel.Add_CheckedChanged({ if ($excludeExcel.Checked) { $softwareOnly.Checked=$true } })
    $inner=[Windows.Forms.TabControl]::new(); $inner.Dock='Fill'; $outer.Controls.Add($inner,0,2)
    $lists=@{}
    foreach ($kind in @('Software','RuntimeFiles','DataExcludes')) {
        $title='程序及配置目录'; if ($kind -eq 'RuntimeFiles') { $title='运行环境文件 / 安装包' }
        if ($kind -eq 'DataExcludes') { $title='不备份的数据（排除路径）' }
        $page=[Windows.Forms.TabPage]::new($title); $inner.TabPages.Add($page)
        $panel=[Windows.Forms.TableLayoutPanel]::new(); $panel.Dock='Fill'; $panel.ColumnCount=1; $panel.RowCount=2
        $panel.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,54)) | Out-Null; $panel.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null
        $page.Controls.Add($panel)
        $bar=[Windows.Forms.FlowLayoutPanel]::new(); $bar.Dock='Fill'
        $folder=New-Button '添加文件夹'; $file=New-Button '添加 EXE'; if ($kind -eq 'RuntimeFiles') { $file.Text='添加安装包 / 文件' }
        if ($kind -eq 'DataExcludes') { $file.Text='添加数据文件'; $folder.Text='添加数据文件夹' }
        $removeItem=New-Button '移除所选'; $bar.Controls.AddRange(@($folder,$file,$removeItem)); $panel.Controls.Add($bar,0,0)
        $list=[Windows.Forms.ListBox]::new(); $list.Dock='Fill'; $list.HorizontalScrollbar=$true; $list.SelectionMode='MultiExtended'; $panel.Controls.Add($list,0,1)
        foreach ($path in @($Current[$kind] | Where-Object { $_ })) { $null=$list.Items.Add([string]$path) }; $lists[$kind]=$list
        $folder.Tag=$list; $folder.Add_Click({
            $pick=[Windows.Forms.FolderBrowserDialog]::new(); $pick.Description='选择软件、配置或运行环境所在文件夹'
            try { if ($pick.ShowDialog() -eq 'OK' -and !$this.Tag.Items.Contains($pick.SelectedPath)) { $null=$this.Tag.Items.Add($pick.SelectedPath) } } finally { $pick.Dispose() }
        })
        $file.Tag=@{List=$list;Kind=$kind}; $file.Add_Click({
            $pick=[Windows.Forms.OpenFileDialog]::new(); $pick.Multiselect=$true
            if ($this.Tag.Kind -eq 'Software') { $pick.Filter='可执行程序|*.exe'; $pick.Title='选择 EXE，将备份其整个目录' } else { $pick.Filter='所有文件|*.*'; $pick.Title='选择运行库安装包、依赖清单或配置文件' }
            try { if ($pick.ShowDialog() -eq 'OK') {
                if ($this.Tag.Kind -eq 'Software') { $result=Invoke-AutoDetection -SeedExes @($pick.FileNames); if ($result) { Merge-DetectedSelection $result } }
                else { foreach ($path in $pick.FileNames) { if (!$this.Tag.List.Items.Contains($path)) { $null=$this.Tag.List.Items.Add($path) } } }
            } } finally { $pick.Dispose() }
        })
        $removeItem.Tag=$list; $removeItem.Add_Click({ foreach ($item in @($this.Tag.SelectedItems)) { $this.Tag.Items.Remove($item) } })
    }
    $versionsPage=[Windows.Forms.TabPage]::new('运行库版本清单（不含安装包）'); $inner.TabPages.Add($versionsPage)
    $versions=[Windows.Forms.CheckedListBox]::new(); $versions.Dock='Fill'; $versions.CheckOnClick=$true; $versions.HorizontalScrollbar=$true; $versionsPage.Controls.Add($versions)
    $inventory=@(Get-RuntimeInventory)
    foreach ($item in $inventory) { $name=$item.DisplayName+'  '+$item.DisplayVersion; $index=$versions.Items.Add($name); if (@($Current.RuntimeVersions | Where-Object { $_.DisplayName -eq $item.DisplayName -and $_.DisplayVersion -eq $item.DisplayVersion }).Count) { $versions.SetItemChecked($index,$true) } }
    $autoState=@{Reports=@($Current.DependencyReports | Where-Object { $_ });Versions=@($Current.RuntimeVersions | Where-Object { $_ })}
    function Merge-DetectedSelection($Result) {
        foreach ($kind in @('Software','RuntimeFiles')) { foreach ($path in $Result[$kind]) { if (!$lists[$kind].Items.Contains($path)) { $null=$lists[$kind].Items.Add($path) } } }
        $autoState.Reports+=@($Result.DependencyReports); $autoState.Versions+=@($Result.RuntimeVersions)
        foreach ($i in 0..($inventory.Count-1)) { if ($i -ge 0 -and $i -lt $inventory.Count -and @($autoState.Versions | Where-Object { $_.DisplayName -eq $inventory[$i].DisplayName -and $_.DisplayVersion -eq $inventory[$i].DisplayVersion }).Count) { $versions.SetItemChecked($i,$true) } }
    }
    $autoButton.Add_Click({ $result=Invoke-AutoDetection; if ($result) { Merge-DetectedSelection $result } })
    $save=New-Button '保存选择'; $save.Dock='Right'; $save.DialogResult='OK'; $outer.Controls.Add($save,0,3)
    $answer=$null
    try {
        if ($RenderOnly) {
            $dialog.StartPosition='Manual'; $dialog.Location=[Drawing.Point]::new(-4000,-4000); $dialog.Show(); [Windows.Forms.Application]::DoEvents()
            $bitmap=[Drawing.Bitmap]::new($dialog.Width,$dialog.Height); $dialog.DrawToBitmap($bitmap,[Drawing.Rectangle]::new(0,0,$dialog.Width,$dialog.Height)); $bitmap.Save((Join-Path $Root '软件选择预览.png')); $bitmap.Dispose()
        } elseif ($dialog.ShowDialog() -eq 'OK') {
            $selectedVersions=@(); foreach ($index in $versions.CheckedIndices) { $selectedVersions+=$inventory[$index] }
            $answer=@{Software=@($lists.Software.Items | ForEach-Object { [string]$_ });RuntimeFiles=@($lists.RuntimeFiles.Items | ForEach-Object { [string]$_ });DataExcludes=@($lists.DataExcludes.Items | ForEach-Object { [string]$_ });SoftwareOnly=$softwareOnly.Checked;ExcludeExcel=$excludeExcel.Checked;RuntimeVersions=$selectedVersions;DependencyReports=@($autoState.Reports)}
        }
    } finally { $dialog.Dispose() }
    return $answer
}
