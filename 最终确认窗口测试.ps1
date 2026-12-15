$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'GuiWorker.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw 'Worker parse failed' }
$functionAst=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Read-Host'},$true)
Invoke-Expression $functionAst.Extent.Text
# Only load the confirmation function. Never load or call Deploy or disk-writing commands.
$script:Config=[pscustomobject]@{TargetNumber=999}
function Get-Partition { param($DiskNumber) [pscustomobject]@{PartitionNumber=1;DriveLetter=[char]0;Type='Reserved';Size=16777216} }
$plan=@{Status='Planned';TargetNumber=999;TargetModel='SYNTHETIC TEST ONLY'}; $job='TEST ONLY'
$script:Observed=$false
$watch=[Windows.Forms.Timer]::new(); $watch.Interval=300
$watch.Add_Tick({
    foreach ($window in @([Windows.Forms.Application]::OpenForms)) {
        if ($window.Text -eq '最后确认：清空目标硬盘') {
            $script:Observed=$window.Visible -and $window.TopMost -and $window.ShowInTaskbar
            $watch.Stop(); $window.Close()
        }
    }
})
try {
    $watch.Start()
    $answer=Read-Host 'TEST ONLY: ERASE-999-TEST，关闭窗口测试取消'
    if (!$script:Observed -or $answer -ne '') { throw 'Confirmation visibility/cancel test failed' }
    Write-Host 'PASS: confirmation visible, in taskbar, topmost; closing returns cancellation. No disk writes.'
} finally { $watch.Stop(); $watch.Dispose() }
