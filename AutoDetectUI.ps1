function Invoke-AutoDetection([string[]]$SeedExes,[switch]$RenderOnly) {
    $window=[Windows.Forms.Form]::new(); $window.Text='自动识别软件、EXE 与运行依赖'; $window.Size=[Drawing.Size]::new(1100,820); $window.MinimumSize=[Drawing.Size]::new(900,650); $window.StartPosition='CenterParent'; $window.Font=[Drawing.Font]::new('Microsoft YaHei UI',9)
    $layout=[Windows.Forms.TableLayoutPanel]::new(); $layout.Dock='Fill'; $layout.RowCount=6; $layout.ColumnCount=1
    foreach ($height in @(58,54,48,0,170,54)) { if (!$height) { $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Percent,100)) | Out-Null } else { $layout.RowStyles.Add([Windows.Forms.RowStyle]::new([Windows.Forms.SizeType]::Absolute,$height)) | Out-Null } }; $window.Controls.Add($layout)
    $notice=New-Label '先扫描并勾选软件，再识别依赖。将自动加入程序目录和找到的环境文件，未找到的依赖会列出；不会运行 EXE。'; $notice.Dock='Fill'; $layout.Controls.Add($notice,0,0)
    $bar=[Windows.Forms.FlowLayoutPanel]::new(); $bar.Dock='Fill'
    $scan=New-Button '自动扫描常用位置'; $scanFolder=New-Button '扫描指定目录'; $addExe=New-Button '选择自开发 EXE'; $analyze=New-Button '识别勾选软件的环境'
    $bar.Controls.AddRange(@($scan,$scanFolder,$addExe,$analyze)); $layout.Controls.Add($bar,0,1)
    $filterBar=[Windows.Forms.FlowLayoutPanel]::new(); $filterBar.Dock='Fill'
    $keyword=[Windows.Forms.TextBox]::new(); $keyword.Width=235; $keyword.Margin=[Windows.Forms.Padding]::new(4,10,4,4)
    $selectVisible=New-Button '全选当前结果'; $clearVisible=New-Button '取消当前勾选'
    $counts=New-Label ''
    $filterBar.Controls.AddRange(@((New-Label '筛选（名称、路径或依据）'),$keyword,$selectVisible,$clearVisible,$counts)); $layout.Controls.Add($filterBar,0,2)
    $programs=[Windows.Forms.ListView]::new(); $programs.Dock='Fill'; $programs.View='Details'; $programs.FullRowSelect=$true; $programs.CheckBoxes=$true
    $null=$programs.Columns.Add('软件/候选 EXE',260); $null=$programs.Columns.Add('EXE 路径',580); $null=$programs.Columns.Add('识别依据',180); $layout.Controls.Add($programs,0,3)
    $details=[Windows.Forms.TextBox]::new(); $details.Multiline=$true; $details.ReadOnly=$true; $details.ScrollBars='Both'; $details.Dock='Fill'; $details.Text='扫描有深度和数量限制；列表是候选程序，不代表检测到所有软件。'; $layout.Controls.Add($details,0,4)
    $bottom=[Windows.Forms.FlowLayoutPanel]::new(); $bottom.Dock='Fill'
    $apply=New-Button '将识别结果加入备份'; $apply.Enabled=$false; $apply.DialogResult='OK'; $activity=New-Label '等待扫描或选择 EXE'; $bottom.Controls.AddRange(@($apply,$activity)); $layout.Controls.Add($bottom,0,5)
    $state=@{Process=$null;Output=$null;Action=$null;Reports=@();Skipped=@();Result=$null;TaskDir=$null;Candidates=@();Refreshing=$false}
    $checkedExes=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    function Update-Counts {
        $counts.Text="显示 $($programs.Items.Count)/$($state.Candidates.Count) · 已选 $($checkedExes.Count)"
        $selectVisible.Enabled=$clearVisible.Enabled=($programs.Items.Count -gt 0)
    }
    function Update-ProgramList {
        $query=$keyword.Text.Trim()
        $state.Refreshing=$true
        $programs.BeginUpdate()
        try {
            $programs.Items.Clear()
            foreach ($candidate in $state.Candidates) {
                if ($query -and ($candidate.Name+' '+$candidate.Exe+' '+$candidate.FoundBy).IndexOf($query,[StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                $row=[Windows.Forms.ListViewItem]::new($candidate.Name)
                $null=$row.SubItems.Add($candidate.Exe)
                $null=$row.SubItems.Add($candidate.FoundBy)
                $row.Checked=$checkedExes.Contains($candidate.Exe)
                $null=$programs.Items.Add($row)
            }
        } finally { $programs.EndUpdate(); $state.Refreshing=$false }
        Update-Counts
    }
    $keyword.Add_TextChanged({ Update-ProgramList })
    $selectVisible.Add_Click({ foreach ($row in $programs.Items) { $row.Checked=$true } })
    $clearVisible.Add_Click({ foreach ($row in $programs.Items) { $row.Checked=$false } })
    Update-Counts
    $scanTimer=[Windows.Forms.Timer]::new(); $scanTimer.Interval=600
    function Start-Scanner($Action,$Settings) {
        if ($state.Process -and !$state.Process.HasExited) { return }
        $dir=Join-Path $env:TEMP ('DependencyScan-'+[guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $dir | Out-Null
        $inputFile=Join-Path $dir 'input.json'; $outputFile=Join-Path $dir 'output.json'
        ConvertTo-Json -InputObject $Settings -Depth 12 | Set-Content -LiteralPath $inputFile -Encoding UTF8
        $scriptFile=Join-Path $Root 'DependencyScan.ps1'
        $state.Process=Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$scriptFile+'"'),'-Action',$Action,'-InputPath',('"'+$inputFile+'"'),'-OutputPath',('"'+$outputFile+'"'))
        $state.Action=$Action; $state.Output=$outputFile; $state.TaskDir=$dir
        $bar.Enabled=$false; $filterBar.Enabled=$false; $programs.Enabled=$false; $apply.Enabled=$false; $activity.Text='识别中，请等待…'; $scanTimer.Start()
    }
    function Add-DetectedProgram($Exe) {
        if ($Exe -notin $state.Candidates.Exe) {
            $state.Candidates+= [pscustomobject]@{Name=[IO.Path]::GetFileNameWithoutExtension($Exe);Exe=$Exe;FoundBy='用户选择'}
        }
        $null=$checkedExes.Add($Exe)
        Update-ProgramList
    }
    $scan.Add_Click({ Start-Scanner 'Inventory' @{Roots=@()} })
    $scanFolder.Add_Click({ $pick=[Windows.Forms.FolderBrowserDialog]::new(); try { if ($pick.ShowDialog() -eq 'OK') { Start-Scanner 'Inventory' @{Roots=@($pick.SelectedPath)} } } finally { $pick.Dispose() } })
    $addExe.Add_Click({ $pick=[Windows.Forms.OpenFileDialog]::new(); $pick.Multiselect=$true; $pick.Filter='可执行程序|*.exe'; try { if ($pick.ShowDialog() -eq 'OK') { foreach ($exe in $pick.FileNames) { Add-DetectedProgram $exe }; $apply.Enabled=$false } } finally { $pick.Dispose() } })
    $analyze.Add_Click({
        $exes=@($state.Candidates | Where-Object { $checkedExes.Contains($_.Exe) } | ForEach-Object Exe)
        if (!$exes.Count) { [Windows.Forms.MessageBox]::Show('请先扫描或添加 EXE，并勾选要备份的软件。') | Out-Null; return }
        Start-Scanner 'Analyze' @{Exes=$exes}
    })
    $programs.Add_ItemChecked({
        param($sender,$eventArgs)
        if ($state.Refreshing) { return }
        $exe=$eventArgs.Item.SubItems[1].Text
        if ($eventArgs.Item.Checked) { $null=$checkedExes.Add($exe) } else { $null=$checkedExes.Remove($exe) }
        $apply.Enabled=$false
        Update-Counts
    })
    $scanTimer.Add_Tick({
        if (!$state.Process -or !$state.Process.HasExited) { return }
        $scanTimer.Stop(); $bar.Enabled=$true; $filterBar.Enabled=$true; $programs.Enabled=$true
        try {
            if (!(Test-Path -LiteralPath $state.Output)) { throw '识别进程未生成报告，请检查工具是否完整解压。' }
            $result=Get-Content -LiteralPath $state.Output -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($result.Status -notin @('Complete','Partial')) { throw $result.Error }
            if ($state.Action -eq 'Inventory') {
                $checkedExes.Clear()
                $state.Candidates=@($result.Programs | Where-Object { $_ })
                Update-ProgramList
                $activity.Text="识别到 $($state.Candidates.Count) 个候选，请勾选后分析环境。"; $details.Text=$result.Note
            } else {
                $state.Reports=@($result.Reports); $state.Skipped=@($result.Skipped | Where-Object { $_ }); $lines=@()
                if ($state.Skipped.Count) { $lines+='以下条目已跳过，其他软件继续处理：'; foreach ($skipped in $state.Skipped) { $lines+=($skipped.Exe+'：'+$skipped.Reason) }; $lines+='' }
                foreach ($report in $state.Reports) {
                    $lines+="程序：$($report.Exe)"; $lines+="软件目录：$($report.SoftwareFolder)"; $lines+='自动加入的环境路径：'; $lines+=@($report.RuntimeFiles)
                    $lines+='需要核对：'; $lines+=@($report.Warnings); $lines+=''
                }
                $details.Text=$lines -join "`r`n"; $activity.Text="成功分析 $($state.Reports.Count) 项，跳过 $($state.Skipped.Count) 项，请核对报告。"; $apply.Enabled=($state.Reports.Count -gt 0)
            }
        } catch { $activity.Text='识别未完成'; $details.Text=$_.Exception.Message; $apply.Enabled=$false }
    })
    $window.Add_FormClosing({ if ($state.Process -and !$state.Process.HasExited) { try { $state.Process.Kill() } catch {} } })
    $answer=$null
    try {
        if ($RenderOnly) {
            $window.StartPosition='Manual'; $window.Location=[Drawing.Point]::new(-4000,-4000); $window.Show(); [Windows.Forms.Application]::DoEvents(); $bitmap=[Drawing.Bitmap]::new($window.Width,$window.Height); $window.DrawToBitmap($bitmap,[Drawing.Rectangle]::new(0,0,$window.Width,$window.Height)); $bitmap.Save((Join-Path $Root '自动识别预览.png')); $bitmap.Dispose()
        } else {
            if ($SeedExes.Count) { foreach ($exe in $SeedExes) { Add-DetectedProgram $exe }; Start-Scanner 'Analyze' @{Exes=@($SeedExes)} }
            if ($window.ShowDialog() -eq 'OK') {
                $answer=@{Software=@($state.Reports | ForEach-Object SoftwareFolder | Where-Object { $_ } | Sort-Object -Unique);RuntimeFiles=@($state.Reports | ForEach-Object RuntimeFiles | Where-Object { $_ } | Sort-Object -Unique);RuntimeVersions=@($state.Reports | ForEach-Object RuntimeVersions | Where-Object { $_ } | Sort-Object DisplayName,DisplayVersion -Unique);DependencyReports=@($state.Reports)+@($state.Skipped)}
            }
        }
    } finally { $scanTimer.Stop(); $scanTimer.Dispose(); $window.Dispose() }
    return $answer
}
