param([switch]$Elevated,[switch]$TestUI)
$ErrorActionPreference='Stop'
$logDir=Join-Path $env:LOCALAPPDATA 'WindowsDiskSuite\Logs'
$logFile=$null; $started=$false
try {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $logFile=Join-Path $logDir ('startup-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6)+'.log')
    Start-Transcript -LiteralPath $logFile | Out-Null; $started=$true
    Write-Host "启动日志：$logFile"
    foreach ($name in @('BackupDeployUI.ps1','GuiWorker.ps1','DiskDeploy.ps1','FilteredVhdx.ps1','FastWim.ps1','WorkflowUX.ps1','SelectionUI.ps1','AutoDetectUI.ps1','DependencyScan.ps1')) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot $name))) { throw "缺少 $name，请先完整解压工具包，不要在压缩包内直接运行。" }
    }
    $id=[Security.Principal.WindowsIdentity]::GetCurrent()
    $admin=([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (!$admin -and !$TestUI) {
        if ($Elevated) { throw '未能取得管理员权限，请重新运行并允许 UAC 提权。' }
        $entry=Join-Path $PSScriptRoot 'Launch.ps1'
        # 此处启动用户需要看到的交互窗口，避免 Hidden 隐藏首个界面。
        $process=Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Verb RunAs -PassThru -Wait -ArgumentList @('-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',('"'+$entry+'"'),'-Elevated')
        if ($process.ExitCode -ne 0) { throw '提权后的程序异常退出，请查看最新的启动日志。' }
    } else {
        $ui=Join-Path $PSScriptRoot 'BackupDeployUI.ps1'
        if ($TestUI) { & $ui -StartupTest } else { & $ui }
    }
} catch {
    $message=$_.Exception.Message+"`r`n日志：$logFile"
    Write-Host $message -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
    try { Add-Type -AssemblyName System.Windows.Forms; [Windows.Forms.MessageBox]::Show($message,'备份部署工具启动失败','OK','Error') | Out-Null } catch {}
    if ($started) { Stop-Transcript | Out-Null; $started=$false }
    exit 1
} finally { if ($started) { Stop-Transcript | Out-Null } }
