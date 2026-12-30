param(
    [string]$Repo = "RMNO21/RMN_Player"
)

$ErrorActionPreference = "Stop"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}
$ConfigDir = "$env:APPDATA\RMN-Player"
$LocalVersionFile = Join-Path $ConfigDir "version.json"
$ManifestFile = Join-Path $ConfigDir ".update-manifest.json"
$StatusFile = Join-Path $ConfigDir "update-status.txt"
$RemoteUrl = "https://raw.githubusercontent.com/$Repo/main/version.json"
$TreeUrl = "https://api.github.com/repos/$Repo/git/trees/main?recursive=1"
$RawBase = "https://raw.githubusercontent.com/$Repo/main/"
$ZipUrl = "https://github.com/$Repo/archive/refs/heads/main.zip"

function Set-UpdateStatus([string]$text) {
    try {
        if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }
        Set-Content -Path $StatusFile -Value $text -Encoding UTF8 -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Should-IncludeFile([string]$path) {
    $low = $path.ToLower()
    $base = [System.IO.Path]::GetFileName($low)
    # IRONCLAD: Never download, touch, overwrite, or delete stream sources or local hooks!
    if ($base.StartsWith("archive-sources.json") -or $base -eq "local-battery-hook.sh") { return $false }
    # Skip opposite-OS binaries & scripts
    if ($low.EndsWith(".sh") -or $base -eq "ziggy-linux" -or $base -eq "ziggy-darwin") { return $false }
    if ($path -eq "update-rmn.ps1") { return $true }
    if ($path -in @("config/input.conf", "config/mpv.conf", "config/rmn-icon.png", "config/version.json")) { return $true }
    foreach ($prefix in @("config/scripts/", "config/script-modules/", "config/shaders/", "config/script-opts/", "config/fonts/")) {
        if ($path.StartsWith($prefix)) { return $true }
    }
    return $false
}

function Get-DestPath([string]$path) {
    if ($path -eq "update-rmn.ps1") { return (Join-Path $ConfigDir "update-rmn.ps1") }
    $rel = $path.Substring("config/".Length).Replace('/', '\')
    return (Join-Path $ConfigDir $rel)
}

Set-UpdateStatus "Checking..."

# Read local version
$localVersion = "1.0.0"
if (Test-Path $LocalVersionFile) {
    try {
        $local = Get-Content $LocalVersionFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($local.version) { $localVersion = $local.version }
    } catch {}
}

# Fetch remote version.json
try {
    $remoteRaw = (Invoke-WebRequest -Uri $RemoteUrl -Headers @{"User-Agent"="RMN-Player"} -TimeoutSec 12 -UseBasicParsing).Content
    $remote = $remoteRaw | ConvertFrom-Json
    $remoteVersion = $remote.version
} catch {
    Write-Output ("ERROR: Connection failed (" + $_.Exception.Message + ")")
    exit 1
}

if (-not $remoteVersion) {
    Write-Output "ERROR: Remote version not found"
    exit 1
}

# Compare versions
$v1 = ($localVersion -replace '[^\d\.]','').Split('.') | ForEach-Object { [int]$_ }
$v2 = ($remoteVersion -replace '[^\d\.]','').Split('.') | ForEach-Object { [int]$_ }
$maxLen = [Math]::Max($v1.Length, $v2.Length)
$isNewer = $false
for ($i = 0; $i -lt $maxLen; $i++) {
    $p1 = if ($i -lt $v1.Length) { $v1[$i] } else { 0 }
    $p2 = if ($i -lt $v2.Length) { $v2[$i] } else { 0 }
    if ($p2 -gt $p1) { $isNewer = $true; break }
    if ($p2 -lt $p1) { break }
}

if (-not $isNewer) {
    Write-Output "UP_TO_DATE:$localVersion"
    exit 0
}

if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }

# ============================================================================
# Fast Path: GitHub Git Tree SHA Delta Sync (Downloads ONLY changed files!)
# ============================================================================
$deltaOk = $false
try {
    Set-UpdateStatus "Checking delta for v$remoteVersion..."
    $treeResp = Invoke-RestMethod -Uri $TreeUrl -Headers @{
        "User-Agent" = "RMN-Player-Updater"
        "Accept" = "application/vnd.github+json"
    } -TimeoutSec 15 -UseBasicParsing

    if ($treeResp -and $treeResp.tree) {
        $manifest = @{}
        if (Test-Path $ManifestFile) {
            try {
                $mObj = Get-Content $ManifestFile -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($prop in $mObj.PSObject.Properties) { $manifest[$prop.Name] = [string]$prop.Value }
            } catch {}
        }

        function Get-GitBlobSha1([string]$filePath) {
            $bytes = [System.IO.File]::ReadAllBytes($filePath)
            $hdr = [System.Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)`0")
            $all = New-Object byte[] ($hdr.Length + $bytes.Length)
            [System.Buffer]::BlockCopy($hdr, 0, $all, 0, $hdr.Length)
            [System.Buffer]::BlockCopy($bytes, 0, $all, $hdr.Length, $bytes.Length)
            $sha1 = [System.Security.Cryptography.SHA1]::Create()
            try {
                $hash = $sha1.ComputeHash($all)
                return ([System.BitConverter]::ToString($hash)).Replace("-", "").ToLower()
            } finally {
                $sha1.Dispose()
            }
        }

        $newManifest = @{}
        $toDownload = New-Object System.Collections.Generic.List[object]
        $totalBytes = 0L
        foreach ($entry in $treeResp.tree) {
            if ($entry.type -ne "blob") { continue }
            $p = [string]$entry.path
            $sha = [string]$entry.sha
            if (-not (Should-IncludeFile $p)) { continue }
            $newManifest[$p] = $sha
            $dst = Get-DestPath $p
            if ($manifest[$p] -ne $sha -or -not (Test-Path $dst)) {
                if (Test-Path $dst) {
                    try {
                        if ((Get-GitBlobSha1 $dst) -eq $sha) { continue }
                    } catch {}
                }
                $sz = [int64]($entry.size)
                $totalBytes += $sz
                $toDownload.Add(@{ path = $p; dst = $dst })
            }
        }

        if ($toDownload.Count -gt 0) {
            $sizeStr = if ($totalBytes -lt 1048576) { "$([Math]::Max(1, [Math]::Round($totalBytes / 1024))) KB" } else { "$([Math]::Round($totalBytes / 1048576, 1)) MB" }
            Set-UpdateStatus "Updating $($toDownload.Count) files ($sizeStr)..."
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add("User-Agent", "RMN-Player-Updater")
            $done = 0
            foreach ($item in $toDownload) {
                $dir = [System.IO.Path]::GetDirectoryName($item.dst)
                if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $encoded = ($item.path.Split('/') | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join '/'
                $tmp = $item.dst + ".rmntmp"
                $wc.DownloadFile($RawBase + $encoded, $tmp)
                Move-Item -Path $tmp -Destination $item.dst -Force
                $done++
                if ($done % 4 -eq 0 -or $done -eq $toDownload.Count) {
                    Set-UpdateStatus "Updating $done/$($toDownload.Count) files ($sizeStr)..."
                }
            }
        }

        $newManifest | ConvertTo-Json -Depth 2 | Set-Content -Path "$ManifestFile.tmp" -Encoding UTF8 -Force
        Move-Item -Path "$ManifestFile.tmp" -Destination $ManifestFile -Force
        $deltaOk = $true
    }
} catch {
    $deltaOk = $false
}

# ============================================================================
# Automatic ZIP Fallback (NEVER overwrites or deletes archive-sources.json!)
# ============================================================================
if (-not $deltaOk) {
    $tempZip = Join-Path $env:TEMP "rmn_update_$([System.IO.Path]::GetRandomFileName()).zip"
    $tempDir = Join-Path $env:TEMP "rmn_ext_$([System.IO.Path]::GetRandomFileName())"
    try {
        Set-UpdateStatus "Downloading v$remoteVersion..."
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add("User-Agent", "RMN-Player")
        $wc.DownloadFile($ZipUrl, $tempZip)

        Set-UpdateStatus "Extracting..."
        Expand-Archive -Path $tempZip -DestinationPath $tempDir -Force
        $root = Get-ChildItem -Path $tempDir -Directory | Select-Object -First 1
        $srcConfig = Join-Path $root.FullName "config"

        Set-UpdateStatus "Installing..."
        if (Test-Path $srcConfig) {
            foreach ($sub in @("scripts", "script-modules", "shaders", "fonts", "script-opts")) {
                $srcSub = Join-Path $srcConfig $sub
                if (Test-Path $srcSub) {
                    $dstSub = Join-Path $ConfigDir $sub
                    New-Item -ItemType Directory -Path $dstSub -Force | Out-Null
                    Copy-Item "$srcSub\*" $dstSub -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path "$srcConfig\input.conf") { Copy-Item "$srcConfig\input.conf" "$ConfigDir\input.conf" -Force }
            if (Test-Path "$srcConfig\mpv.conf") { Copy-Item "$srcConfig\mpv.conf" "$ConfigDir\mpv.conf" -Force }
            # IRONCLAD: NEVER overwrite or delete archive-sources.json!
            if (Test-Path "$srcConfig\rmn-icon.png") { Copy-Item "$srcConfig\rmn-icon.png" "$ConfigDir\rmn-icon.png" -Force -ErrorAction SilentlyContinue }
        }
        if (Test-Path (Join-Path $root.FullName "update-rmn.ps1")) {
            Copy-Item (Join-Path $root.FullName "update-rmn.ps1") "$ConfigDir\update-rmn.ps1" -Force
        }
    } catch {
        Write-Output "ERROR: $($_.Exception.Message)"
        exit 1
    } finally {
        if (Test-Path $tempZip) { Remove-Item $tempZip -Force -ErrorAction SilentlyContinue }
        if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Set-Content -Path $LocalVersionFile -Value $remoteRaw -Encoding UTF8 -Force
Write-Output "UPDATED:$remoteVersion"
