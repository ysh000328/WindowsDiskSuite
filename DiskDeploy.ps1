param([ValidateSet('Menu','Prepare','Deploy','SelfTest','Library')][string]$Mode='Menu')
$ErrorActionPreference='Stop'
$HomeDir=$PSScriptRoot
function Json-Write($Value,$Path) { ConvertTo-Json -InputObject $Value -Depth 20 | Set-Content -LiteralPath $Path -Encoding UTF8 }
function Json-Read($Path) { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
function Is-Admin {
    $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Native($Exe,[string[]]$Arguments) {
    Write-Host ('> '+$Exe+' '+($Arguments -join ' ')) -ForegroundColor Cyan
    & $Exe @Arguments | Out-Host
    $code=$LASTEXITCODE
    if ($code -notin @(0,3010)) { throw "$Exe 失败，退出码 $code。停止后续操作，请查看日志。" }
    if ($code -eq 3010) { Write-Host '此操作提示需要重启，工具不会自动重启。' -ForegroundColor Yellow }
}
function Folder($Description) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog=[Windows.Forms.FolderBrowserDialog]::new(); $dialog.Description=$Description
    try { if ($dialog.ShowDialog() -ne 'OK') { throw '已取消选择。' }; return $dialog.SelectedPath } finally { $dialog.Dispose() }
}
function Image-File($Title) {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog=[Windows.Forms.OpenFileDialog]::new(); $dialog.Title=$Title
    $dialog.Filter='Windows 备份虚拟磁盘 (*.vhdx;*.vhd)|*.vhdx;*.vhd'
    try { if ($dialog.ShowDialog() -ne 'OK') { throw '已取消选择。' }; return $dialog.FileName } finally { $dialog.Dispose() }
}
function Absolute($Path) {
    if ($Path -notmatch '^[A-Za-z]:\\') { throw '本工具只接受有盘符的本地磁盘路径。' }
    [IO.Path]::GetFullPath($Path)
}
function Disk-ForPath($Path) {
    $full=Absolute $Path
    $cursor=$full
    while ($cursor) {
        if (Test-Path -LiteralPath $cursor) {
            $item=Get-Item -LiteralPath $cursor -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "来源路径包含链接或卷挂载点，无法安全判断所在磁盘：$cursor" }
        }
        $parent=Split-Path $cursor -Parent
        if ($parent -eq $cursor) { break }; $cursor=$parent
    }
    $partition=@(Get-Partition -DriveLetter $full.Substring(0,1) -ErrorAction Stop)
    if ($partition.Count -ne 1) { throw "无法唯一识别路径所在的物理硬盘：$Path" }
    return [int]$partition[0].DiskNumber
}
function Safe-ImagePath($Root,$Relative) {
    if ($Relative -notmatch '^volume-[0-9]{2}\.wim$') { throw '部署包文件名不合法。' }
    Join-Path $Root $Relative
}
function Write-PerfStage($Stage,[Diagnostics.Stopwatch]$Timer) {
    $Timer.Stop()
    Write-Host ('[耗时] {0}: {1:F2} 秒' -f $Stage,$Timer.Elapsed.TotalSeconds)
}
function Required-GB([long]$Bytes,[bool]$Windows) {
    $minimum=8; if ($Windows) { $minimum=64 }
    return [int][math]::Max($minimum,[math]::Ceiling(($Bytes*1.25+8GB)/1GB))
}
function Check-Disk($Disk,[int[]]$Protected) {
    if ($Disk.Number -in $Protected -or $Disk.IsBoot -or $Disk.IsSystem) { throw '禁止写入：这是系统、分页文件、源镜像、部署包或工具所在硬盘。' }
    if ($Disk.IsOffline -or $Disk.IsReadOnly) { throw '目标硬盘离线或只读，请先核实硬盘状态。' }
    if ([string]::IsNullOrWhiteSpace([string]$Disk.UniqueId)) { throw '目标硬盘没有可核对的唯一标识，拒绝写入。' }
    if ([string]$Disk.BusType -notin @('USB','SATA','NVMe','SAS','SCSI','ATA','RAID')) { throw '仅支持可识别的实体磁盘；虚拟磁盘、存储空间和未知类型不支持。' }
    if ($Disk.Size -lt 65GB) { throw '目标硬盘太小。' }
}
function Protected-Disks($Package) {
    $numbers=@((Disk-ForPath $env:SystemRoot),(Disk-ForPath $HomeDir),(Disk-ForPath $Package))
    foreach ($d in @(Get-Disk | Where-Object { $_.IsBoot -or $_.IsSystem })) { $numbers+=$d.Number }
    foreach ($p in @(Get-CimInstance Win32_PageFileUsage)) { if ($p.Name -match '^[A-Za-z]:\\') { $numbers+=Disk-ForPath $p.Name } }
    # Storage cmdlets 在 BitLocker 卷/挂载点方面存在限制；拒绝活动系统及来源所在整盘。
    @($numbers | Select-Object -Unique)
}
function Check-Package($Root) {
    $manifestFile=Join-Path $Root 'deploy.json'
    if ((Get-Item -LiteralPath $manifestFile -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '部署包清单不得是链接。' }
    $m=Json-Read $manifestFile
    if ($m.Schema -ne 1 -or $m.Status -ne 'Complete' -or @($m.Volumes).Count -lt 1 -or @($m.Volumes).Count -gt 12) { throw '部署包未完成或格式不支持。' }
    $letters=@{}; $files=@{}
    foreach ($v in $m.Volumes) {
        if ($v.Letter -notmatch '^[C-Z]$' -or $letters.ContainsKey($v.Letter)) { throw '部署包盘符配置无效或重复。' }
        $letters[$v.Letter]=$true
        $path=Safe-ImagePath $Root $v.File
        if ($files.ContainsKey($v.File)) { throw '同一 WIM 不得分配给多个卷。' }; $files[$v.File]=$true
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "缺少镜像：$path" }
        if ((Get-Item -LiteralPath $path -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "部署镜像不得是链接：$($v.File)" }
        Write-Host "校验 $($v.File)，大文件需要时间……"
        $verifyTimer=[Diagnostics.Stopwatch]::StartNew()
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $v.SHA256) { throw "镜像损坏：$($v.File)" }
        $info=Get-WindowsImage -ImagePath $path -Index 1
        if ([long]$info.ImageSize -ne [long]$v.ImageBytes) { throw 'WIM 大小信息与部署清单不符。' }
        if ($v.Letter -eq 'C' -and [string]$info.Architecture -notin @('9','amd64','x64')) { throw '当前工具仅支持 x64 Windows 镜像。' }
        $required=Required-GB ([long]$info.ImageSize) ($v.Letter -eq 'C')
        $v | Add-Member -NotePropertyName RequiredGB -NotePropertyValue $required -Force
        Write-PerfStage ('部署包 '+$v.Letter+' SHA256及元数据校验') $verifyTimer
    }
    if ($m.Volumes[0].Letter -ne 'C') { throw '第一项必须是 Windows 系统卷 C。' }
    return $m
}
function Find-OneDriveRoots($Mount) {
    $roots=@()
    $users=Join-Path $Mount 'Users'
    if (Test-Path -LiteralPath $users -PathType Container) {
        foreach ($user in @(Get-ChildItem -LiteralPath $users -Directory -Force -ErrorAction Stop)) {
            if ($user.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $roots+=@(Get-ChildItem -LiteralPath $user.FullName -Directory -Force -ErrorAction Stop | Where-Object Name -like 'OneDrive*' | ForEach-Object FullName)
        }
    }
    $roots+=@(Get-ChildItem -LiteralPath $Mount -Directory -Force -ErrorAction Stop | Where-Object Name -like 'OneDrive*' | ForEach-Object FullName)
    @($roots | Sort-Object -Unique)
}
function Check-CloudPlaceholders([string[]]$Roots) {
    $queue=[Collections.Generic.Queue[string]]::new(); foreach ($root in $Roots) { $queue.Enqueue($root) }
    $issues=@(); $count=0
    while ($queue.Count -and $count -lt 100000 -and $issues.Count -lt 200) {
        $dir=$queue.Dequeue()
        try {
            $rootItem=Get-Item -LiteralPath $dir -Force
            if (([long]$rootItem.Attributes -band 0x441000) -ne 0) { $issues+=@{Path=$dir;Reason='目录带离线/召回属性'}; continue }
            foreach ($item in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)) {
                $count++
                if (([long]$item.Attributes -band 0x441000) -ne 0) { $issues+=@{Path=$item.FullName;Reason='文件或目录带离线/召回属性'}; continue }
                if ($item.PSIsContainer) {
                    if ($item.LinkType -in @('Junction','SymbolicLink')) { continue }
                    $queue.Enqueue($item.FullName)
                }
                if ($count -ge 100000 -or $issues.Count -ge 200) { break }
            }
        } catch { $issues+=@{Path=$dir;Reason=('无法完成只读检查：'+$_.Exception.Message)} }
    }
    if ($queue.Count) { $issues+=@{Path='';Reason='检查达到数量限制，无法确认剩余内容'} }
    return @($issues)
}
function Write-CaptureConfig($Mount,[string[]]$Excluded,$Path,[bool]$ExcludeExcel=$false) {
    $base=[IO.Path]::GetFullPath($Mount).TrimEnd('\')
    $lines=@('[ExclusionList]','\$ntfs.log','\hiberfil.sys','\pagefile.sys','\swapfile.sys','\System Volume Information','\RECYCLER','\Windows\CSC')
    foreach ($dir in $Excluded) {
        $full=[IO.Path]::GetFullPath($dir)
        if (!$full.StartsWith($base+'\',[StringComparison]::OrdinalIgnoreCase) -or $full -match "[\r\n]") { throw '排除目录必须位于本次镜像内。' }
        $lines+='\'+$full.Substring($base.Length+1)
    }
    if ($ExcludeExcel) { $lines+=@('*.xls','*.xlsx','*.xlsm','*.xlsb','*.xlt','*.xltx','*.xltm','*.csv') }
    $lines+=@('','[CompressionExclusionList]','*.mp3','*.zip','*.cab','\WINDOWS\inf\*.pnf')
    # INI 使用 Unicode 编码，以保留用户和公司目录中的中文。
    $lines | Set-Content -LiteralPath $Path -Encoding Unicode
}
function Resolve-CaptureExclusions($Mount,$Letter,[string[]]$Paths) {
    $base=[IO.Path]::GetFullPath($Mount).TrimEnd('\'); $result=@()
    foreach ($path in @($Paths | Where-Object { $_ })) {
        $path=$path.Trim().Trim('"')
        if ($path -notmatch '^([A-Za-z]):\\(.+)$' -or $path -match '[\r\n*?]') { throw '排除项需为原卷中的完整文件或目录路径，不支持通配符。' }
        $drive=$matches[1].ToUpperInvariant(); $relative=$matches[2]
        if ($drive -ne $Letter) { continue }
        if ($Letter -eq 'C' -and $relative -match '^Windows(?:\\|$)') { throw '不能从系统部署包排除 Windows 系统目录。' }
        $full=[IO.Path]::GetFullPath((Join-Path $base $relative))
        if (!$full.StartsWith($base+'\',[StringComparison]::OrdinalIgnoreCase)) { throw '排除项超出镜像目录。' }
        if (!(Test-Path -LiteralPath $full)) { throw "源镜像中找不到排除项：$path，请核对原盘路径。" }
        $result+=[pscustomobject]@{OriginalPath=$path;MountedPath=$full}
    }
    return $result
}
function Initialize-MountApi {
    if ('DiskSuiteMountApi' -as [type]) { return }
    Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class DiskSuiteMountApi {
[DllImport("kernel32.dll",EntryPoint="SetVolumeMountPointW",CharSet=CharSet.Unicode,SetLastError=true)] public static extern bool SetMount(string path,string volume);
[DllImport("kernel32.dll",EntryPoint="DeleteVolumeMountPointW",CharSet=CharSet.Unicode,SetLastError=true)] public static extern bool DeleteMount(string path);
[DllImport("kernel32.dll",EntryPoint="GetVolumeNameForVolumeMountPointW",CharSet=CharSet.Unicode,SetLastError=true)] public static extern bool GetMount(string path,StringBuilder volume,int size);
}
"@
}
function Get-DataMountId($Mount) {
    Initialize-MountApi
    $buffer=[Text.StringBuilder]::new(1024)
    if (![DiskSuiteMountApi]::GetMount(($Mount.TrimEnd('\')+'\'),$buffer,$buffer.Capacity)) {
        $code=[Runtime.InteropServices.Marshal]::GetLastWin32Error(); throw "读取挂载点失败，Win32=$code：$(([ComponentModel.Win32Exception]::new($code)).Message)"
    }
    return $buffer.ToString()
}
function Set-DataMount($Mount,$Volume) {
    Initialize-MountApi
    if (!(Test-Path -LiteralPath $Mount -PathType Container)) { throw '临时挂载目录不存在。' }
    if ((Get-Item -LiteralPath $Mount -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '临时挂载目录已经是链接，拒绝替换。' }
    if (@(Get-ChildItem -LiteralPath $Mount -Force).Count) { throw '临时挂载目录非空，拒绝使用。' }
    Write-Host "使用 Unicode API 连接只读数据卷：$Mount"
    if (![DiskSuiteMountApi]::SetMount(($Mount.TrimEnd('\')+'\'),$Volume)) {
        $code=[Runtime.InteropServices.Marshal]::GetLastWin32Error(); throw "创建数据卷挂载点失败，Win32=$code：$(([ComponentModel.Win32Exception]::new($code)).Message)"
    }
    try { return Get-DataMountId $Mount }
    catch { $null=[DiskSuiteMountApi]::DeleteMount(($Mount.TrimEnd('\')+'\')); throw }
}
function Remove-DataMount($Mount,$ExpectedVolume) {
    $current=Get-DataMountId $Mount
    if (!$ExpectedVolume -or !$current.Equals($ExpectedVolume,[StringComparison]::OrdinalIgnoreCase)) { throw '挂载点身份变化，拒绝移除其他卷的挂载点。' }
    if (![DiskSuiteMountApi]::DeleteMount(($Mount.TrimEnd('\')+'\'))) {
        $code=[Runtime.InteropServices.Marshal]::GetLastWin32Error(); throw "移除数据卷挂载点失败，Win32=$code：$(([ComponentModel.Win32Exception]::new($code)).Message)"
    }
}
function Mount-DataVolume($Source,$Mount) {
    $existing=Get-DiskImage -ImagePath $Source -ErrorAction Stop
    if ($existing.Attached) { throw '数据卷镜像已被其他任务挂载，请先确认占用情况；不会卸载其他任务的镜像。' }
    $owned=$false; $linked=$false; $mountId=$null
    try {
        Mount-DiskImage -ImagePath $Source -Access ReadOnly -NoDriveLetter -PassThru -ErrorAction Stop | Out-Null
        $owned=$true
        $disk=Get-DiskImage -ImagePath $Source | Get-Disk
        if ($disk.IsBoot -or $disk.IsSystem -or !$disk.IsReadOnly) { throw '无法确认所挂载虚拟磁盘是非系统只读盘，停止。' }
        $candidates=@()
        foreach ($partition in @(Get-Partition -DiskNumber $disk.Number)) {
            $volumes=@($partition | Get-Volume -ErrorAction SilentlyContinue)
            foreach ($volume in $volumes) { if ($volume.FileSystem -eq 'NTFS') { $candidates+=$volume } }
        }
        if ($candidates.Count -ne 1) { throw '数据镜像中不能唯一识别 NTFS 卷，拒绝猜测。' }
        $id=[string]$candidates[0].Path
        if (!$id) { $id=[string]$candidates[0].UniqueId }
        if ($id -notmatch '^\\\\\?\\Volume\{[0-9A-Fa-f-]{36}\}\\$') { throw '数据卷的 GUID 路径不合法。' }
        $mountId=Set-DataMount $Mount $id
        $linked=$true
        [pscustomobject]@{Source=$Source;Mount=$Mount;VolumeId=$mountId;DiskNumber=$disk.Number;Owned=$owned;Linked=$linked}
    } catch {
        try { if ($linked) { Remove-DataMount $Mount $mountId } }
        finally { if ($owned) { Dismount-DiskImage -ImagePath $Source -ErrorAction Stop | Out-Null } }
        throw
    }
}
function Unmount-DataVolume($State) {
    try { if ($State.Linked) { Remove-DataMount $State.Mount $State.VolumeId } }
    finally { if ($State.Owned) { Dismount-DiskImage -ImagePath $State.Source -ErrorAction Stop | Out-Null } }
}
function Prepare {
    Write-Host '准备部署包：源 VHD/VHDX 只读挂载，不修改现有备份。' -ForegroundColor Green
    Write-Host '先选含 Windows 的镜像；通常位于 WindowsImageBackup\电脑名\Backup 日期。无法凭文件名区分时，选错后工具会拒绝，保留日志。'
    $sources=@([pscustomobject]@{Letter='C';Path=(Image-File '选择包含 Windows 的系统卷 VHDX')})
    while ((Read-Host '软件/数据在其他卷上？添加一个数据卷请输入 Y，否则直接回车') -ieq 'Y') {
        $letter=(Read-Host '该卷在原电脑上的盘符，例如 D（不含冒号）').Trim().ToUpperInvariant()
        if ($letter -notmatch '^[D-Z]$' -or $letter -in @($sources.Letter)) { throw '盘符无效或重复。' }
        if ($sources.Count -ge 12) { throw '最多支持 12 个卷。' }
        $source=Image-File "选择原 $letter 盘的数据卷 VHDX"
        if ($source -in @($sources.Path)) { throw '不能重复添加同一个镜像。' }
        $sources+=[pscustomobject]@{Letter=$letter;Path=$source}
    }
    $requestedExcludes=@($script:Config.CaptureExcludes | Where-Object { $_ })
    $filteredSources=@{}
    $excludeExcel=[bool]$script:Config.CaptureExcludeExcel
    foreach ($source in $sources) {
        $ancestor=Split-Path $source.Path -Parent
        while ($ancestor) {
            $backupManifest=Join-Path $ancestor 'backup.json'
            if (Test-Path -LiteralPath $backupManifest -PathType Leaf) {
                $backupSettings=Json-Read $backupManifest
                if ($backupSettings.FilteredVhdx) {
                    $filteredManifest=Join-Path (Split-Path $source.Path -Parent) 'filtered-images.json'
                    $filteredInfo=Json-Read $filteredManifest
                    if ($filteredInfo.Status -ne 'Complete') { throw '过滤 VHDX 备份未完成，不能准备部署包。' }
                    $record=@($filteredInfo.Volumes | Where-Object { $_.File -eq [IO.Path]::GetFileName($source.Path) -and $_.Letter -eq $source.Letter })
                    if ($record.Count -ne 1 -or (Get-FileHash -LiteralPath $source.Path).Hash -ne $record[0].SHA256) { throw '过滤 VHDX 卷对应关系或哈希校验失败。' }
                    $filteredSources[$source.Path]=$true
                    $alreadyExcluded=@($backupSettings.DataExcludes | Where-Object { $_ -like ($source.Letter+':\*') })
                    $requestedExcludes=@($requestedExcludes | Where-Object { $_ -notin $alreadyExcluded })
                    Write-Host '源 VHDX 已完成数据排除，不重复要求已排除的目录存在。'
                    break
                }
                $requestedExcludes+=@($backupSettings.DataExcludes | Where-Object { $_ })
                $excludeExcel=$excludeExcel -or [bool]$backupSettings.ExcludeExcel
                Write-Host "已加载原备份的数据排除设置：$backupManifest"
                break
            }
            $parent=Split-Path $ancestor -Parent
            if ($parent -eq $ancestor) { break }
            $ancestor=$parent
        }
    }
    $requestedExcludes=@($requestedExcludes | Sort-Object -Unique)
    $base=Folder '选择部署包保存位置：需要足够空间，不要选择待清空的新硬盘'
    $resume=($script:Config -and $script:Config.ResumePackage)
    if ($resume) {
        if (!$script:Config.ResumeConfirmed) { throw '续做前请确认选择的是同一批源镜像及相同的排除设置。' }
        $root=Absolute $script:Config.ResumePackage
        $m=Json-Read (Join-Path $root 'deploy.json')
        if ($m.Schema -ne 1 -or $m.Status -notin @('Failed','InProgress') -or @($m.Volumes).Count -gt $sources.Count) { throw '所选目录不是可续做的未完成部署包。' }
        if (@($m.Exclusions | Where-Object { $_.Reason -like '*OneDrive*' }).Count -and !$script:Config.ExcludeOneDrive) { throw '已完成卷排除了 OneDrive，续做时必须保持相同选择。' }
        if ([bool]$m.ExcludeExcel -ne $excludeExcel) { throw 'Excel 排除设置已改变，请新建部署包。' }
        for ($n=0;$n -lt @($m.Volumes).Count;$n++) {
            $v=$m.Volumes[$n]
            if ($v.Letter -ne $sources[$n].Letter) { throw '续做的卷顺序与原清单不一致。' }
            $newExclusions=@($requestedExcludes | Where-Object { $_ -like ($v.Letter+':\*') } | Sort-Object -Unique)
            $oldExclusions=@($m.Exclusions | Where-Object { $_.Letter -eq $v.Letter -and $_.OriginalPath } | ForEach-Object OriginalPath | Sort-Object -Unique)
            if (($newExclusions -join "`n") -ne ($oldExclusions -join "`n")) { throw '不能改变已完成卷的自定义排除项；需要新建部署包，或保持该卷原设置。' }
            if ($m.Sources -and $m.Sources[$n].Path -ne $sources[$n].Path) { throw '续做源镜像路径与原清单不一致。' }
            $wim=Safe-ImagePath $root $v.File
            Write-Host "正在校验已完成卷 $($v.Letter)，通过后不再重新捕获。"
            if (!(Test-Path -LiteralPath $wim -PathType Leaf) -or (Get-FileHash -LiteralPath $wim).Hash -ne $v.SHA256) { throw '已完成 WIM 缺失或校验失败，不能续做。' }
            $info=Get-WindowsImage -ImagePath $wim -Index 1
            if ([long]$info.ImageSize -ne [long]$v.ImageBytes) { throw '已完成 WIM 元数据不匹配。' }
        }
        Copy-Item -LiteralPath (Join-Path $root 'deploy.json') -Destination (Join-Path $root ('deploy-before-resume-'+[guid]::NewGuid().ToString('N')+'.json'))
        if (!$m.Sources) { Write-Host '旧版清单未记录源路径：按用户对同一批源镜像的明确确认续做。' -ForegroundColor Yellow }
        $m | Add-Member -NotePropertyName Sources -NotePropertyValue @($sources) -Force
        $m.Status='InProgress'
    } else {
        $root=Join-Path $base ('DeployPackage-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
        New-Item -ItemType Directory -Path $root | Out-Null
        $m=[ordered]@{Schema=1;Status='InProgress';Created=(Get-Date).ToString('o');Architecture='x64';Firmware='UEFI';Generalized='NotVerified';Sources=@($sources);Exclusions=@();ExcludeExcel=$excludeExcel;Volumes=@()}
    }
    Start-Transcript -LiteralPath (Join-Path $root 'prepare.log') | Out-Null
    Json-Write $m (Join-Path $root 'deploy.json')
    try {
        $i=0
        $completed=@($m.Volumes).Count
        foreach ($source in $sources) {
            $i++
            if ($i -le $completed) { Write-Host "复用已校验卷：$($source.Letter)"; continue }
            $out=Join-Path $root ('volume-{0:D2}.wim' -f $i)
            if (Test-Path -LiteralPath $out) { throw '该卷已有未完成 WIM，为避免覆盖，请先另存此 WIM 后再续做。' }
            $mount=Join-Path $root ('mount-'+$i+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
            New-Item -ItemType Directory -Path $mount | Out-Null
            $mounted=$false
            $dataMount=$null
            try {
                if ($i -eq 1 -and !$filteredSources.ContainsKey($source.Path)) {
                    Native 'dism.exe' @('/Mount-Image',('/ImageFile:'+$source.Path),'/Index:1',('/MountDir:'+$mount),'/ReadOnly')
                    $mounted=$true
                } else { $dataMount=Mount-DataVolume $source.Path $mount }
                $isWindows=Test-Path -LiteralPath (Join-Path $mount 'Windows\System32\Config\SYSTEM')
                if ($i -eq 1 -and !$isWindows) { throw '选中的系统镜像中没有 Windows，请重新选择正确的 VHDX。' }
                if ($i -gt 1 -and $isWindows) { throw '数据卷中也发现 Windows，拒绝自动判断，请检查镜像选择。' }
                $cloudRoots=@(Find-OneDriveRoots $mount)
                $customExclusions=@(Resolve-CaptureExclusions $mount $source.Letter $requestedExcludes)
                $excludeCloud=($script:Config -and $script:Config.ExcludeOneDrive -eq $true)
                $captureConfig=$null
                if ($excludeCloud -and $cloudRoots.Count) {
                    $captureConfig=Join-Path $root ('capture-exclusions-'+$i+'.ini')
                    Write-CaptureConfig $mount $cloudRoots $captureConfig
                    foreach ($dir in $cloudRoots) { $m.Exclusions+=@{Letter=$source.Letter;RelativePath=$dir.Substring($mount.Length);Reason='用户明确选择排除整个 OneDrive 目录（包括其中本地文件）'}; Write-Host "明确排除 OneDrive 目录：$dir" -ForegroundColor Yellow }
                    Json-Write $m (Join-Path $root 'deploy.json')
                } elseif ($cloudRoots.Count) {
                    Write-Host '正在检查 OneDrive 的离线/召回属性，仅检查元数据，不下载文件。'
                    $issues=@(Check-CloudPlaceholders $cloudRoots)
                    Json-Write $issues (Join-Path $root ('cloud-preflight-'+$i+'.json'))
                    if ($issues.Count) { throw "镜像内发现无法直接捕获的 OneDrive 云文件或检查未完成。详见 cloud-preflight-$i.json。未排除数据；如只需系统和程序，可在界面明确勾选排除 OneDrive 后重试。要保留全部数据，需先在源系统下载文件并重新备份。" }
                }
                if ($customExclusions.Count) {
                    if (!$captureConfig) { $captureConfig=Join-Path $root ('capture-exclusions-'+$i+'.ini') }
                    $combined=@($customExclusions | ForEach-Object MountedPath)
                    if ($excludeCloud) { $combined+=@($cloudRoots) }
                    Write-CaptureConfig $mount $combined $captureConfig
                    foreach ($exclude in $customExclusions) {
                        $m.Exclusions+=@{Letter=$source.Letter;OriginalPath=$exclude.OriginalPath;RelativePath=$exclude.MountedPath.Substring($mount.Length);Reason='用户指定排除，不复制到部署包；不修改源文件或安全防护设置'}
                        Write-Host "明确不纳入部署包：$($exclude.OriginalPath)" -ForegroundColor Yellow
                    }
                    Json-Write $m (Join-Path $root 'deploy.json')
                }
                if ($excludeExcel) {
                    $captureConfig=Join-Path $root ('capture-exclusions-'+$i+'.ini')
                    $combined=@($customExclusions | ForEach-Object MountedPath)
                    if ($excludeCloud) { $combined+=@($cloudRoots) }
                    Write-CaptureConfig $mount $combined $captureConfig $true
                    Write-Host '按原备份选择排除 Excel/CSV 文件，图片资源保留。'
                }
                $file='volume-{0:D2}.wim' -f $i; $out=Join-Path $root $file
                $captureLog=Join-Path $root ('capture-'+$i+'.log')
                $argsCapture=@('/Capture-Image',('/ImageFile:'+$out),('/CaptureDir:'+$mount),('/Name:Volume-'+$source.Letter),'/Compress:fast','/CheckIntegrity','/Verify','/EA',('/LogPath:'+$captureLog))
                if ($captureConfig) { $argsCapture+=('/ConfigFile:'+$captureConfig) }
                $captureTimer=[Diagnostics.Stopwatch]::StartNew()
                try { Native 'dism.exe' $argsCapture } catch {
                    $detail=''
                    if ($_.Exception.Message -match '退出码 225') { $detail='安全防护阻止读取被判定为病毒或潜在不受欢迎软件的文件。请查看日志定位文件，先处理或明确不纳入部署包；不要关闭防护或放行该文件。' }
                    throw "捕获卷 $($source.Letter) 失败：$($_.Exception.Message) $detail 专用日志：$captureLog。不能把失败包用于部署。"
                }
                Write-PerfStage ('准备部署包 '+$source.Letter+' 重新捕获WIM') $captureTimer
                $digestTimer=[Diagnostics.Stopwatch]::StartNew()
                $info=Get-WindowsImage -ImagePath $out -Index 1
                if ([string]$info.Architecture -notin @('9','amd64','x64') -and $i -eq 1) { throw '仅支持 x64 Windows。' }
                $m.Volumes+=[pscustomobject]@{Letter=$source.Letter;File=$file;ImageBytes=[long]$info.ImageSize;RequiredGB=(Required-GB $info.ImageSize ($i -eq 1));SHA256=(Get-FileHash -LiteralPath $out).Hash}
                Write-PerfStage ('准备部署包 '+$source.Letter+' 元数据及SHA256') $digestTimer
                Json-Write $m (Join-Path $root 'deploy.json')
            } finally {
                if ($dataMount) { Unmount-DataVolume $dataMount }
                if ($mounted) { Native 'dism.exe' @('/Unmount-Image',('/MountDir:'+$mount),'/Discard') }
                if ((Test-Path -LiteralPath $mount) -and @(Get-ChildItem -LiteralPath $mount -Force).Count -eq 0) { Remove-Item -LiteralPath $mount }
            }
        }
        $m.Status='Complete'; Json-Write $m (Join-Path $root 'deploy.json')
        $script:ReadyPackage=$root
        Write-Host "部署包准备完成：$root" -ForegroundColor Green
    } catch { $m.Status='Failed'; Json-Write $m (Join-Path $root 'deploy.json'); throw }
    finally { Stop-Transcript | Out-Null }
}
function Free-Letters([string[]]$Reserved) {
    $used=@(Get-Volume | Where-Object DriveLetter | ForEach-Object { [string]$_.DriveLetter })+@($Reserved)+@(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })+@([Environment]::GetLogicalDrives() | ForEach-Object { $_.Substring(0,1) })
    @('Z','Y','X','W','V','U','T','S','R','Q','P','O','N','M','L','K','J','I','H','G','F','E','D' | Where-Object { $_ -notin $used })
}
function Map-OfflineLetters($WindowsRoot,$Mappings) {
    $hive='DeployOffline_'+[guid]::NewGuid().ToString('N')
    Native 'reg.exe' @('load',('HKLM\'+$hive),(Join-Path $WindowsRoot 'Windows\System32\Config\SYSTEM'))
    $offline=$null; $live=$null
    try {
        $offline=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey(($hive+'\MountedDevices'),$true)
        $live=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\MountedDevices',$false)
        if ($null -eq $offline -or $null -eq $live) { throw '无法打开离线系统的盘符配置。' }
        $values=@{}
        foreach ($map in $Mappings) {
            $data=$live.GetValue(('\DosDevices\'+$map.Temporary+':'))
            if ($null -eq $data -or $data -isnot [byte[]]) { throw "无法读取新卷 $($map.Temporary): 的标识。" }
            $values[$map.Letter]=$data
        }
        # 仅修改新硬盘上离线 Windows 的注册表。使软件引用的 C/D 等盘符对应新分区。
        foreach ($name in @($offline.GetValueNames())) { $offline.DeleteValue($name,$false) }
        foreach ($letter in $values.Keys) { $offline.SetValue(('\DosDevices\'+$letter+':'),$values[$letter],[Microsoft.Win32.RegistryValueKind]::Binary) }
    } finally {
        if ($offline) { $offline.Dispose() }; if ($live) { $live.Dispose() }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        Native 'reg.exe' @('unload',('HKLM\'+$hive))
    }
}
function Deploy {
    $root=Folder '选择包含 deploy.json 和 volume-01.wim 的部署包文件夹'
    Write-Host '该工具仅生成 UEFI/GPT 的 x64 Windows 启动盘；不会通用化系统或保证跨硬件激活。' -ForegroundColor Yellow
    $protected=@(Protected-Disks $root)
    Get-Disk | Select-Object Number,FriendlyName,SerialNumber,BusType,IsBoot,IsSystem,@{n='GiB';e={[math]::Round($_.Size/1GB,1)}} | Format-Table -AutoSize | Out-Host
    $number=0; $answer=Read-Host '输入需要清空的目标磁盘 Number（不是盘符）'
    if (![int]::TryParse($answer,[ref]$number)) { throw '磁盘编号无效。' }
    $disk=Get-Disk -Number $number; Check-Disk $disk $protected
    foreach ($p in @(Get-Partition -DiskNumber $number)) { if ($p.IsBoot -or $p.IsSystem) { throw '目标含活动系统分区，拒绝清空。' } }
    # Cheap disk checks above reject invalid targets before the full image read.
    $m=Check-Package $root
    $letters=@(Free-Letters @($m.Volumes.Letter))
    if ($letters.Count -lt ($m.Volumes.Count+1)) { throw '空闲临时盘符不足。' }
    $needed=316MB+1GB
    foreach ($volume in $m.Volumes) { $needed+=[long]$volume.RequiredGB*1GB }
    if ($disk.Size -lt $needed) { throw ("目标至少需要约 {0} GiB，当前空间不足。" -f [math]::Ceiling($needed/1GB)) }
    $extraDrivers=$null
    if ((Read-Host '是否注入目标电脑厂商的额外 INF 驱动？需要输入 Y，否则回车') -ieq 'Y') {
        $extraDrivers=Folder '选择目标电脑的已解压 INF 驱动文件夹，不要直接使用其他电脑整套驱动'
        if ((Disk-ForPath $extraDrivers) -eq $number) { throw '驱动文件不能放在待清空目标盘。' }
        if (@(Get-ChildItem -LiteralPath $extraDrivers -Filter '*.inf' -File -Recurse).Count -eq 0) { throw '驱动目录没有 INF 文件。' }
    }
    $token='ERASE-'+$number+'-'+[guid]::NewGuid().ToString('N').Substring(0,6).ToUpperInvariant()
    $job=Join-Path $root ('Deployment-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,6))
    New-Item -ItemType Directory -Path $job | Out-Null
    $plan=[ordered]@{Status='Planned';TargetNumber=$number;TargetUniqueId=[string]$disk.UniqueId;TargetSerial=[string]$disk.SerialNumber;TargetSize=[long]$disk.Size;TargetModel=$disk.FriendlyName;Volumes=$m.Volumes;Firmware='UEFI';ExtraDrivers=$extraDrivers;Package=$root}
    Json-Write $plan (Join-Path $job 'plan.json')
    Write-Host "将清空磁盘 $number：$($disk.FriendlyName)，$([math]::Round($disk.Size/1GB,1)) GiB，序列号 $($disk.SerialNumber)" -ForegroundColor Red
    Get-Partition -DiskNumber $number | Select-Object PartitionNumber,DriveLetter,Type,Size | Format-Table | Out-Host
    Write-Host '计划：EFI 300MB + MSR 16MB + Windows C + 所选数据卷；最后一个卷使用剩余空间。'
    $m.Volumes | Select-Object Letter,RequiredGB,File | Format-Table | Out-Host
    Write-Host "部署计划已保存：$job\plan.json"
    if ((Read-Host "确认删除此盘全部分区及数据，请完整输入 $token；其他输入取消") -cne $token) { throw '已取消，目标盘未改动。' }
    # 确认之后重新核对盘身份，绝不只依赖可能变化的磁盘编号。
    $current=Get-Disk -Number $number
    Check-Disk $current @(Protected-Disks $root)
    if ($current.UniqueId -ne $plan.TargetUniqueId -or $current.Size -ne $plan.TargetSize -or [string]$current.SerialNumber -ne $plan.TargetSerial) { throw '磁盘身份发生变化，已停止。' }
    $mutex=[Threading.Mutex]::new($false,'Global\CodexDiskDeployment'); $locked=$false
    try {
        try { $locked=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked=$true }
        if (!$locked) { throw '已有部署任务运行。' }
        Start-Transcript -LiteralPath (Join-Path $job 'deploy.log') | Out-Null
        try {
            $plan.Status='Writing'; Json-Write $plan (Join-Path $job 'plan.json')
            # 以下清盘动作只有在上方核对和明确确认后才会执行。
            if ($current.PartitionStyle -ne 'RAW') { Clear-Disk -Number $number -RemoveData -RemoveOEM -Confirm:$false }
            Initialize-Disk -Number $number -PartitionStyle GPT | Out-Null
            $efi=New-Partition -DiskNumber $number -Size 300MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
            $efi | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'DEPLOY_EFI' -Confirm:$false | Out-Null
            $efi | Add-PartitionAccessPath -AccessPath ($letters[0]+':\')
            New-Partition -DiskNumber $number -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' | Out-Null
            $maps=@(); $index=0
            foreach ($volume in $m.Volumes) {
                $index++; $letter=$letters[$index]
                if ($index -eq $m.Volumes.Count) { $partition=New-Partition -DiskNumber $number -UseMaximumSize -DriveLetter $letter }
                else { $partition=New-Partition -DiskNumber $number -Size ([long]$volume.RequiredGB*1GB) -DriveLetter $letter }
                $partition | Format-Volume -FileSystem NTFS -NewFileSystemLabel ('DEPLOY_'+$volume.Letter) -Confirm:$false | Out-Null
                $apply=$letter+':\'
                $applyTimer=[Diagnostics.Stopwatch]::StartNew()
                Native 'dism.exe' @('/Apply-Image',('/ImageFile:'+(Safe-ImagePath $root $volume.File)),'/Index:1',('/ApplyDir:'+$apply),'/CheckIntegrity','/Verify','/EA')
                Write-PerfStage ('部署 '+$volume.Letter+' 写盘及DISM校验') $applyTimer
                $maps+=[pscustomobject]@{Letter=$volume.Letter;Temporary=$letter;PartitionNumber=$partition.PartitionNumber}
            }
            $windows=$maps[0].Temporary+':\'
            if (!(Test-Path -LiteralPath (Join-Path $windows 'Windows\System32\Config\SYSTEM'))) { throw '写入后缺少 Windows 注册表，停止。' }
            if ($extraDrivers) { Native 'dism.exe' @(('/Image:'+$windows),'/Add-Driver',('/Driver:'+$extraDrivers),'/Recurse') }
            Map-OfflineLetters $windows $maps
            Native 'bcdboot.exe' @((Join-Path $windows 'Windows'),'/s',($letters[0]+':'),'/f','UEFI')
            $efiRoot=$letters[0]+':\'
            if (!(Test-Path -LiteralPath (Join-Path $efiRoot 'EFI\Microsoft\Boot\BCD')) -or !(Test-Path -LiteralPath (Join-Path $efiRoot 'EFI\Boot\bootx64.efi'))) { throw '缺少 UEFI 启动文件，请检查目标引导。' }
            Json-Write $maps (Join-Path $job 'partitions.json')
            $plan.Status='WrittenNotBootTested'; Json-Write $plan (Join-Path $job 'plan.json')
            Write-Host '系统写入及引导文件检查完成，尚未测试开机。关闭电脑，将新盘安装为目标电脑内置系统盘。' -ForegroundColor Green
        } catch { $plan.Status='Failed'; Json-Write $plan (Join-Path $job 'plan.json'); throw }
        finally { Stop-Transcript | Out-Null }
    } finally { if ($locked) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
}
function SelfTest {
    $disk=[pscustomobject]@{Number=8;IsBoot=$false;IsSystem=$false;IsOffline=$false;IsReadOnly=$false;UniqueId='TEST';BusType='USB';Size=256GB}
    Check-Disk $disk @(0,1)
    $caught=$false; try { Check-Disk $disk @(8) } catch { $caught=$true }; if (!$caught) { throw '来源磁盘保护失败。' }
    $disk.IsBoot=$true; $caught=$false; try { Check-Disk $disk @() } catch { $caught=$true }; if (!$caught) { throw '启动盘保护失败。' }
    $disk.IsBoot=$false; $disk.UniqueId=''; $caught=$false; try { Check-Disk $disk @() } catch { $caught=$true }; if (!$caught) { throw '唯一标识保护失败。' }
    $caught=$false; try { Safe-ImagePath 'C:\test' '..\outside.wim' } catch { $caught=$true }; if (!$caught) { throw '包路径保护失败。' }
    if ((Required-GB 1GB $true) -ne 64 -or (Required-GB 100GB $false) -lt 125) { throw '容量计算失败。' }
    Write-Host 'SELFTEST PASS：系统/来源盘拒绝、无标识磁盘拒绝、路径边界及容量规则。没有挂载镜像、清盘或格式化。' -ForegroundColor Green
}
try {
    if ($Mode -eq 'Library') { return }
    if ($Mode -eq 'SelfTest') { SelfTest; return }
    if (!(Is-Admin)) { throw '需要管理员权限，请双击启动工具.cmd。' }
    if (![Environment]::Is64BitProcess) { throw '请使用 64 位 Windows PowerShell。' }
    foreach ($name in @('dism.exe','bcdboot.exe','Get-Disk','Get-WindowsImage')) { if (!(Get-Command $name -ErrorAction SilentlyContinue)) { throw "缺少组件：$name" } }
    if ($Mode -eq 'Menu') {
        Write-Host '硬盘部署工具：在当前 Windows 中准备和写入新硬盘' -ForegroundColor Green
        Write-Host '1. 从 WindowsImageBackup 的 VHDX 准备部署包（不清空硬盘）'
        Write-Host '2. 将部署包写入第三块硬盘（清空目标盘全部数据）'
        $choice=Read-Host '输入 1 或 2，其他输入退出'
        if ($choice -eq '1') { Prepare } elseif ($choice -eq '2') { Deploy }
    } elseif ($Mode -eq 'Prepare') { Prepare } elseif ($Mode -eq 'Deploy') { Deploy }
} catch { Write-Host $_.Exception.Message -ForegroundColor Red; Write-Host $_.ScriptStackTrace; exit 1 }
