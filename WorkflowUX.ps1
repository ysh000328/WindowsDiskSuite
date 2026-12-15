# Shared read-only package picker and optional selected-file hash path.
function Resolve-DeployFolder([string]$Path) {
    if (![IO.Path]::IsPathRooted($Path) -or !(Test-Path -LiteralPath $Path -PathType Container)) { throw '请选择可访问的部署包目录。' }
    $root=(Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName
    $file=Join-Path $root 'deploy.json'
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) {
        $root=Join-Path $root 'DeployPackage'
        $file=Join-Path $root 'deploy.json'
    }
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw '未找到 deploy.json。请选择部署包，或直出 WIM 时生成的 SystemBackup 目录。' }
    $m=Get-Content -LiteralPath $file -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $volumes=@($m.Volumes)
    if ($m.Schema -ne 1 -or $m.Status -ne 'Complete' -or $volumes.Count -lt 1 -or $volumes.Count -gt 12 -or $volumes[0].Letter -cne 'C') { throw '此包未完成或格式不支持，不能用于部署。' }
    foreach ($v in $volumes) {
        if ([string]$v.File -notmatch '^volume-[0-9]{2}\.wim$' -or !(Test-Path -LiteralPath (Join-Path $root $v.File) -PathType Leaf)) { throw '部署包包含无效文件名或缺少 WIM。' }
    }
    return $root
}
function Get-SelectedPayloadDigest([IO.FileInfo]$File,[bool]$Fast) {
    # Avoid assuming the .NET Framework FileStream handles extended path names like the original PowerShell cmdlets.
    $path=$File.FullName
    $plain=$path
    if ($plain -match '^\\\\\?\\[A-Za-z]:\\') { $plain=$plain.Substring(4) }
    $ordinaryName=$plain -notmatch '[ .](?:\\|$)' -and $plain -notmatch '(?:^|\\)(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\\|\.|$)'
    if ($Fast -and $ordinaryName -and $plain.Length -le 240 -and ($plain -match '^[A-Za-z]:\\' -or ($PSVersionTable.PSEdition -eq 'Core' -and !$IsWindows))) {
        $handle=[IO.File]::Open($plain,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try {
            $length=$File.Length
            if ($handle.Length -ne $length) { throw "备份文件长度发生变化：$path" }
            $digest=(Get-FileHash -InputStream $handle -Algorithm SHA256 -ErrorAction Stop).Hash
            if ($digest -notmatch '^[A-Fa-f0-9]{64}$' -or $handle.Length -ne $length) { throw "文件备份校验失败：$path" }
            return $digest
        } finally { $handle.Dispose() }
    }
    # Compatibility/strict mode retains both original reads; never bypass a failed sharing lock.
    $digest=(Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
    if (!$digest -or (Get-Item -LiteralPath $path -Force -ErrorAction Stop).Length -ne $File.Length -or (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $digest) { throw "文件备份校验失败：$path" }
    return $digest
}
