param([ValidateSet('Inventory','Analyze','Library')][string]$Action='Library',[string]$InputPath,[string]$OutputPath)
$ErrorActionPreference='Stop'
function Scan-Runtimes {
    $keys=@('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    @(Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'Visual C\+\+|\.NET|Python|Java|JDK|JRE|Node\.js|CUDA|Runtime|SDK|Conda' } | Select-Object DisplayName,DisplayVersion,InstallLocation | Sort-Object DisplayName,DisplayVersion -Unique)
}
function Scan-IsUnder($Path,$Root) {
    $p=[IO.Path]::GetFullPath($Path).TrimEnd('\'); $r=[IO.Path]::GetFullPath($Root).TrimEnd('\')
    $p.Equals($r,[StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($r+'\',[StringComparison]::OrdinalIgnoreCase)
}
function Scan-Files($Root,[int]$Depth=3,[int]$Limit=5000) {
    if (!(Test-Path -LiteralPath $Root -PathType Container)) { return }
    $queue=[Collections.Generic.Queue[object]]::new(); $queue.Enqueue(@($Root,0)); $count=0
    while ($queue.Count -and $count -lt $Limit) {
        $next=$queue.Dequeue()
        foreach ($item in @(Get-ChildItem -LiteralPath $next[0] -Force -ErrorAction SilentlyContinue)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($item.PSIsContainer) {
                if ($next[1] -lt $Depth -and $item.Name -notmatch '^(Windows|WindowsImageBackup|System Volume Information|\$RECYCLE.BIN|SelectedFiles|node_modules|\.git|\.cache|SystemBackup-|DeployPackage-|PCBackup-)') { $queue.Enqueue(@($item.FullName,($next[1]+1))) }
            } else { $count++; $item; if ($count -ge $Limit) { break } }
        }
    }
}
function Find-Programs([string[]]$Roots) {
    $programs=@{}; $locations=@{}
    $keys=@('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    if (!$Roots.Count) {
        foreach ($app in @(Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object DisplayName)) {
            if ($app.InstallLocation -and (Test-Path -LiteralPath $app.InstallLocation -PathType Container)) { $locations[$app.InstallLocation]=$app.DisplayName }
            if ($app.DisplayIcon) {
                $icon=([string]$app.DisplayIcon).Trim() -replace ',\s*-?\d+$',''; $icon=$icon.Trim('"')
                if ($icon -match '\.exe$' -and (Test-Path -LiteralPath $icon -PathType Leaf)) { $programs[$icon]=[pscustomobject]@{Name=$app.DisplayName;Exe=$icon;FoundBy='安装记录'} }
            }
        }
        foreach ($dir in @($env:ProgramFiles,${env:ProgramFiles(x86)},(Join-Path $env:LOCALAPPDATA 'Programs'),[Environment]::GetFolderPath('Desktop'))) { if ($dir) { $locations[$dir]='' } }
        foreach ($v in @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.FileSystem -eq 'NTFS' })) { if (($v.DriveLetter+':') -ne $env:SystemDrive) { $locations[($v.DriveLetter+':\')]='' } }
    } else { foreach ($dir in $Roots) { $locations[$dir]='' } }
    foreach ($dir in $locations.Keys) {
        foreach ($file in @(Scan-Files $dir 3 7000 | Where-Object { $_.Extension -ieq '.exe' })) {
            if ($file.Name -match '^(unins|uninstall|setup|crash|update|helper|maintenancetool)' -or $programs.ContainsKey($file.FullName)) { continue }
            $name=$file.BaseName
            try { $product=[Diagnostics.FileVersionInfo]::GetVersionInfo($file.FullName).ProductName; if ($product) { $name=$product } } catch {}
            $programs[$file.FullName]=[pscustomobject]@{Name=$name;Exe=$file.FullName;FoundBy='目录扫描（候选 EXE）'}
            if ($programs.Count -ge 2500) { break }
        }
        if ($programs.Count -ge 2500) { break }
    }
    @($programs.Values | Where-Object { !(Scan-IsUnder $_.Exe $env:windir) } | Sort-Object Name,Exe)
}
function Read-PeInfo($Path) {
    # 只读取 PE 头和字符串；不加载、不运行所选程序或 DLL。
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader=[IO.BinaryReader]::new($stream)
    try {
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5A4D) { throw '不是有效的 PE 文件。' }
        $stream.Position=60; $pe=[long]$reader.ReadUInt32()
        if ($pe+24 -gt $stream.Length) { throw 'PE 头越界。' }
        $stream.Position=$pe; if ($reader.ReadUInt32() -ne 0x4550) { throw 'PE 签名无效。' }
        $machine=$reader.ReadUInt16(); $sectionCount=$reader.ReadUInt16()
        if ($sectionCount -gt 96) { throw 'PE 节数量超出扫描限制。' }
        $stream.Position=$pe+20; $optSize=$reader.ReadUInt16(); $optional=$pe+24
        $stream.Position=$optional; $magic=$reader.ReadUInt16()
        $dataOffset=96; $imageBase=0L
        if ($magic -eq 0x20b) { $dataOffset=112; $stream.Position=$optional+24; $imageBase=$reader.ReadUInt64() }
        elseif ($magic -eq 0x10b) { $stream.Position=$optional+28; $imageBase=$reader.ReadUInt32() } else { throw 'PE OptionalHeader 不支持。' }
        $stream.Position=$optional+60; $headerSize=$reader.ReadUInt32()
        $stream.Position=$optional+$dataOffset-4; $dirCount=$reader.ReadUInt32()
        $sections=@()
        for ($i=0;$i -lt $sectionCount;$i++) {
            $stream.Position=$optional+$optSize+$i*40+8
            if ($stream.Position+16 -gt $stream.Length) { throw 'PE 节表越界。' }
            $virtualSize=$reader.ReadUInt32(); $rva=$reader.ReadUInt32(); $rawSize=$reader.ReadUInt32(); $raw=$reader.ReadUInt32()
            $sections+=@{Rva=[long]$rva;Size=[math]::Max([long]$virtualSize,[long]$rawSize);Raw=[long]$raw;RawSize=[long]$rawSize}
        }
        function Rva-Offset([long]$Rva) {
            if ($Rva -lt $headerSize -and $Rva -lt $stream.Length) { return $Rva }
            foreach ($sec in $sections) { if ($Rva -ge $sec.Rva -and $Rva -lt $sec.Rva+$sec.Size -and $Rva-$sec.Rva -lt $sec.RawSize) { return ($sec.Raw+$Rva-$sec.Rva) } }
            throw '依赖表 RVA 不在可读取节内。'
        }
        function Pe-String([long]$Rva) {
            $stream.Position=Rva-Offset $Rva; $bytes=[Collections.Generic.List[byte]]::new()
            while ($stream.Position -lt $stream.Length -and $bytes.Count -lt 512) { $b=$reader.ReadByte(); if (!$b) { break }; $bytes.Add($b) }
            [Text.Encoding]::ASCII.GetString($bytes.ToArray())
        }
        $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); $managed=$false
        foreach ($kind in @(1,13,14)) {
            if ($dirCount -le $kind -or $dataOffset+$kind*8+8 -gt $optSize) { continue }
            $stream.Position=$optional+$dataOffset+$kind*8; $rva=$reader.ReadUInt32(); $size=$reader.ReadUInt32()
            if (!$rva -or !$size) { continue }
            if ($kind -eq 14) { $managed=$true; continue }
            $offset=Rva-Offset $rva; $stride=20; if ($kind -eq 13) { $stride=32 }
            $limit=[math]::Min(2048,[math]::Floor($size/$stride))
            for ($i=0;$i -lt $limit;$i++) {
                $position=$offset+$i*$stride; if ($position+$stride -gt $stream.Length) { throw '依赖描述符越界。' }
                $stream.Position=$position; $first=$reader.ReadUInt32()
                if ($kind -eq 1) { $stream.Position=$position+12; $nameRva=$reader.ReadUInt32() }
                else { $nameRva=$reader.ReadUInt32(); if (!($first -band 1) -and $nameRva) { $nameRva=[long]$nameRva-[long]$imageBase } }
                if (!$nameRva) { break }
                $name=Pe-String $nameRva
                if ($name -match '^[A-Za-z0-9_.+-]+\.dll$') { $null=$names.Add($name) }
            }
        }
        $arch='Unknown'; if ($machine -eq 0x8664) { $arch='x64' } elseif ($machine -eq 0x14c) { $arch='x86' } elseif ($machine -eq 0xaa64) { $arch='ARM64' }
        [pscustomobject]@{Architecture=$arch;Managed=$managed;Imports=@($names)}
    } finally { $reader.Dispose(); $stream.Dispose() }
}
function Analyze-Program($Exe) {
    $Exe=[IO.Path]::GetFullPath($Exe); $folder=Split-Path $Exe -Parent
    if (!(Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "文件不存在或无法读取：$Exe" }
    if (Scan-IsUnder $folder $env:windir) { throw "这是 Windows 目录中的组件/服务：$Exe。请使用完整系统镜像保留服务及注册配置，普通软件文件备份跳过此项。" }
    if ($folder.TrimEnd('\') -eq ([IO.Path]::GetPathRoot($folder)).TrimEnd('\')) { throw 'EXE 位于盘根目录，请先整理到独立程序文件夹。' }
    # 有可靠安装目录记录时，备份整个安装目录，而不仅是其中的 bin 子目录。
    $installRoots=@()
    foreach ($key in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        foreach ($app in @(Get-ItemProperty $key -ErrorAction SilentlyContinue | Where-Object InstallLocation)) {
            try {
                $candidate=[IO.Path]::GetFullPath($app.InstallLocation).TrimEnd('\')
                if ($candidate -ne $env:ProgramFiles -and $candidate -ne ${env:ProgramFiles(x86)} -and $candidate -match '^[A-Za-z]:\\.+' -and !(Scan-IsUnder $candidate $env:windir) -and (Scan-IsUnder $Exe $candidate)) { $installRoots+=$candidate }
            } catch {}
        }
    }
    if ($installRoots.Count) { $folder=$installRoots | Sort-Object Length -Descending | Select-Object -First 1 }
    $dependencies=[Collections.Generic.List[object]]::new(); $warnings=[Collections.Generic.List[string]]::new()
    $runtimePaths=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $families=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $queue=[Collections.Generic.Queue[string]]::new(); $queue.Enqueue($Exe)
    $files=@(Scan-Files $folder 4 12000); $byName=@{}
    foreach ($f in $files) { if ($f.Extension -ieq '.dll' -and !$byName.ContainsKey($f.Name)) { $byName[$f.Name]=$f.FullName } }
    $visited=@{}; $scanCount=0
    while ($queue.Count -and $scanCount -lt 400) {
        $binary=$queue.Dequeue(); if ($visited.ContainsKey($binary)) { continue }; $visited[$binary]=$true; $scanCount++
        try { $info=Read-PeInfo $binary } catch { $warnings.Add("无法完整读取 $binary：$($_.Exception.Message)"); continue }
        if ($info.Managed) { $null=$families.Add('.NET') }
        foreach ($name in $info.Imports) {
            if ($name -match '^(vcruntime|msvcp|msvcr|concrt|vcomp)') { $null=$families.Add('Visual C\+\+') }
            if ($name -match '^python[0-9]+') { $null=$families.Add('Python') }
            $path=$null; $status='Missing'; $search=@((Join-Path (Split-Path $binary -Parent) $name),(Join-Path $folder $name))
            if ($name -match '^(api-ms-|ext-ms-)') { $status='WindowsApiSet' }
            else {
                if ($byName.ContainsKey($name)) { $search+=$byName[$name] }
                $systemDir=Join-Path $env:windir 'System32'; if ($info.Architecture -eq 'x86' -and [Environment]::Is64BitOperatingSystem) { $systemDir=Join-Path $env:windir 'SysWOW64' }
                $search+=(Join-Path $systemDir $name)
                foreach ($dir in @($env:PATH -split ';' | Where-Object { $_ -match '^[A-Za-z]:\\' })) { $search+=(Join-Path $dir.Trim('"') $name) }
                foreach ($candidate in $search) {
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                        try { $candidateInfo=Read-PeInfo $candidate; if ($candidateInfo.Architecture -ne $info.Architecture) { continue } } catch { continue }
                        $path=[IO.Path]::GetFullPath($candidate); break
                    }
                }
                if ($path) {
                    if (Scan-IsUnder $path $folder) { $status='AppLocal'; $queue.Enqueue($path) }
                    elseif (Scan-IsUnder $path $env:windir) { $status='WindowsComponent'; if ($name -match '^(vcruntime|msvcp|msvcr|concrt|vcomp)') { $null=$runtimePaths.Add($path) } }
                    else { $status='ExternalFile'; $null=$runtimePaths.Add($path); $queue.Enqueue($path); if ($name -match '^python\d+\.dll$' -and (Test-Path -LiteralPath (Join-Path (Split-Path $path -Parent) 'python.exe'))) { $null=$runtimePaths.Add((Split-Path $path -Parent)) } }
                } else { $warnings.Add("未找到静态依赖：$name（来自 $binary）") }
            }
            $dependencies.Add([pscustomobject]@{Binary=$binary;Name=$name;Path=$path;Status=$status})
        }
    }
    if ($queue.Count) { $warnings.Add('达到 400 个二进制扫描上限，报告不完整。') }
    foreach ($config in @($files | Where-Object { $_.Name -like '*.runtimeconfig.json' })) {
        $null=$families.Add('.NET')
        try {
            $json=Get-Content -LiteralPath $config.FullName -Raw | ConvertFrom-Json
            $frameworks=@(@($json.runtimeOptions.framework)+@($json.runtimeOptions.frameworks) | Where-Object { $_ })
            foreach ($framework in $frameworks) {
                if ($framework.name -notmatch '^Microsoft\.[A-Za-z0-9.]+$' -or $framework.version -notmatch '^\d+\.\d+\.\d+[A-Za-z0-9.+-]*$') { continue }
                $found=$false
                foreach ($base in @($env:ProgramFiles,${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
                    $runtime=Join-Path $base ('dotnet\shared\'+$framework.name+'\'+$framework.version)
                    if (Test-Path -LiteralPath $runtime -PathType Container) { $null=$runtimePaths.Add($runtime); $runtimeHost=Join-Path $base 'dotnet\host'; if (Test-Path $runtimeHost) { $null=$runtimePaths.Add($runtimeHost) }; $found=$true }
                }
                if (!$found) { $warnings.Add(".NET 请求 $($framework.name) $($framework.version)，未找到相同版本目录；可能使用版本滚动策略，需要保存对应安装包。") }
            }
        } catch { $warnings.Add("无法解析运行配置 $($config.FullName)") }
    }
    foreach ($cfg in @($files | Where-Object Name -eq 'pyvenv.cfg')) {
        $null=$families.Add('Python')
        foreach ($line in Get-Content -LiteralPath $cfg.FullName) {
            if ($line -match '^home\s*=\s*(.+)$') { $homePath=$matches[1].Trim(); if ($homePath -match '^[A-Za-z]:\\.+' -and (Test-Path -LiteralPath (Join-Path $homePath 'python.exe') -PathType Leaf) -and !(Scan-IsUnder $homePath $env:windir)) { $null=$runtimePaths.Add($homePath) } }
        }
        $warnings.Add('检测到 Python venv：已收集解释器候选目录，但虚拟环境可能绑定原绝对路径，换路径后仍可能需要重建。')
    }
    if (@($files | Where-Object Name -eq 'package.json').Count) {
        $null=$families.Add('Node\.js')
        $node=Get-Command node.exe -ErrorAction SilentlyContinue
        if ($node -and !(Scan-IsUnder $node.Source $folder)) { $null=$runtimePaths.Add((Split-Path $node.Source -Parent)); $warnings.Add('Node 项目标记匹配了当前 PATH 中的 Node，不能确认一定是该软件实际使用的版本。') }
    }
    if (@($files | Where-Object Extension -eq '.jar').Count) {
        $null=$families.Add('Java|JDK|JRE')
        if ($env:JAVA_HOME -and (Test-Path -LiteralPath (Join-Path $env:JAVA_HOME 'bin\java.exe'))) { $null=$runtimePaths.Add($env:JAVA_HOME); $warnings.Add('Java 标记匹配了 JAVA_HOME 候选目录，需要核对软件实际使用的 Java 版本。') }
    }
    $safePaths=@($runtimePaths | Where-Object {
        $p=$_; $root=[IO.Path]::GetPathRoot($p)
        $p.TrimEnd('\') -ne $root.TrimEnd('\') -and $p -ne $env:ProgramFiles -and $p -ne ${env:ProgramFiles(x86)} -and !(Scan-IsUnder $p $folder)
    })
    $patterns=@($families); $versions=@()
    foreach ($runtime in @(Scan-Runtimes)) { foreach ($pattern in $patterns) { if ($runtime.DisplayName -match $pattern) { $versions+=$runtime; break } } }
    if ('Visual C\+\+' -in $patterns) { $warnings.Add('检测到 VC++ 动态运行库。外部运行库 DLL 会保存作迁移参考，但新机应安装匹配的运行库安装包，不要直接覆盖 Windows 系统目录。版本记录按运行库家族匹配，不能证明是唯一实际使用版本。') }
    $warnings.Add('DLL 定位是静态候选匹配，未模拟所有 SxS/自定义搜索规则。未运行软件，无法穷尽动态插件、延迟业务路径、服务、COM、外部数据库和授权；Windows 系统 DLL 不单独移植。')
    [pscustomobject]@{Exe=$Exe;SoftwareFolder=$folder;RuntimeFiles=$safePaths;RuntimeVersions=$versions;Dependencies=@($dependencies);Warnings=@($warnings);Method='StaticPEAndConfig';ScanLimit=400}
}
if ($Action -ne 'Library') {
    try {
        $config=Get-Content -LiteralPath $InputPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($Action -eq 'Inventory') { $result=@{Status='Complete';Programs=@(Find-Programs @($config.Roots));Note='候选识别：目录深度 3，每个根目录最多 7000 文件，总候选最多 2500；不代表全盘完整扫描。Windows 目录中的组件/服务已过滤，建议通过完整系统镜像备份。'} }
        else {
            $reports=@(); $skipped=@()
            foreach ($exe in $config.Exes) {
                try { $reports+=Analyze-Program $exe }
                catch { $skipped+=[pscustomobject]@{Exe=$exe;Status='Skipped';Reason=$_.Exception.Message} }
            }
            $state='Complete'; if ($skipped.Count) { $state='Partial' }; if (!$reports.Count) { $state='Failed' }
            $result=@{Status=$state;Reports=$reports;Skipped=$skipped;Error=($skipped | ForEach-Object { $_.Exe+': '+$_.Reason }) -join "`r`n"}
        }
    } catch { $result=@{Status='Failed';Error=$_.Exception.Message} }
    ConvertTo-Json -InputObject $result -Depth 20 | Set-Content -LiteralPath $OutputPath -Encoding UTF8
}
