param(
    [Parameter(Mandatory = $true)]
    [string]$AdbPath,

    [Parameter(Mandatory = $true)]
    [string]$RootDir
)

$ErrorActionPreference = "Stop"

# Threshold for prompting on massive partitions (256 MB)
$LargeThresholdBytes = 256MB
$LargeNameRegex = '^(system|super|userdata|vendor|product|odm|system_ext|cache|prism|optics)(_[ab])?$'

function Format-ByteSize {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Invoke-AdbShell {
    param([string]$Command)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbPath
    $escaped = $Command -replace '"', '\"'
    $psi.Arguments = "shell `"$escaped`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    $null = $stderrTask.Result

    return @{
        ExitCode = $proc.ExitCode
        Output   = $stdout.Trim()
    }
}

Write-Host ""
Write-Host "================ MediaTek Partition Backup ================" -ForegroundColor Cyan

# Verify MediaTek device
$propCmd = "getprop ro.board.platform; echo '|'; getprop ro.hardware; echo '|'; getprop ro.mediatek.platform; echo '|'; getprop ro.soc.manufacturer; echo '|'; getprop ro.product.model; echo '|'; getprop ro.boot.slot_suffix"
$propRes = Invoke-AdbShell -Command $propCmd
$rawProps = ($propRes.Output -replace "`r", "" -replace "`n", "").Split('|')

$platform    = if ($rawProps.Count -gt 0) { $rawProps[0].Trim() } else { "" }
$hardware    = if ($rawProps.Count -gt 1) { $rawProps[1].Trim() } else { "" }
$mtkPlatform = if ($rawProps.Count -gt 2) { $rawProps[2].Trim() } else { "" }
$socMfg      = if ($rawProps.Count -gt 3) { $rawProps[3].Trim() } else { "" }
$model       = if ($rawProps.Count -gt 4) { $rawProps[4].Trim() } else { "MediaTek_Device" }
$slotSuffix  = if ($rawProps.Count -gt 5) { $rawProps[5].Trim() } else { "" }

$isMediaTek = $false
foreach ($val in @($platform, $hardware, $mtkPlatform, $socMfg)) {
    if ($val -match '(?i)(^mt\d|mediatek|\bmtk\b)') {
        $isMediaTek = $true
        break
    }
}

if (-not $isMediaTek) {
    Write-Host "[ERROR] This feature is for MediaTek devices only." -ForegroundColor Red
    Write-Host "Detected platform='$platform', hardware='$hardware', soc='$socMfg'" -ForegroundColor DarkGray
    exit 1
}

Write-Host "Device:   $model"
Write-Host "Platform: $platform ($hardware)"
if ($slotSuffix) {
    Write-Host "Layout:   A/B (Active slot: $slotSuffix)"
} else {
    Write-Host "Layout:   A-only / Non-A/B"
}

# Check root access (direct root, su -c, or su 0)
$rootMode = $null
$idCheck = Invoke-AdbShell -Command "id -u"
if ($idCheck.Output -match '(?m)^0$') {
    $rootMode = "direct"
} else {
    $suCheck1 = Invoke-AdbShell -Command "su -c 'id -u' 2>/dev/null"
    if ($suCheck1.Output -match '(?m)^0$') {
        $rootMode = "su_c"
    } else {
        $suCheck2 = Invoke-AdbShell -Command "su 0 id -u 2>/dev/null"
        if ($suCheck2.Output -match '(?m)^0$') {
            $rootMode = "su_0"
        }
    }
}

if (-not $rootMode) {
    Write-Host "[ERROR] Root access (adb root or su) is required to read raw partitions." -ForegroundColor Red
    exit 1
}
Write-Host "Root:     OK ($rootMode)" -ForegroundColor Green

# Helper to wrap a shell command with the detected root method
function Wrap-RootCommand {
    param([string]$Cmd)
    switch ($rootMode) {
        "direct" { return $Cmd }
        "su_c"   { return "su -c '$Cmd'" }
        "su_0"   { return "su 0 sh -c '$Cmd'" }
    }
}

# 3Discover all partitions across any by-name layout 
Write-Host ""
Write-Host "[INFO] Scanning partition table..." -ForegroundColor Cyan

$scanScript = @'
BYNAME=""
if [ -d /dev/block/by-name ]; then
  BYNAME="/dev/block/by-name"
else
  BYNAME=$(find /dev/block -type d -name "by-name" 2>/dev/null | head -n 1)
fi
if [ -z "$BYNAME" ]; then
  echo "ERR_NO_BYNAME"
  exit 1
fi
for f in "$BYNAME"/*; do
  [ -e "$f" ] || continue
  name=$(basename "$f")
  real=$(readlink -f "$f" 2>/dev/null || echo "$f")
  size=$(blockdev --getsize64 "$real" 2>/dev/null)
  if [ -z "$size" ]; then
    bname=$(basename "$real")
    if [ -r "/sys/class/block/$bname/size" ]; then
      sec=$(cat "/sys/class/block/$bname/size")
      size=$((sec * 512))
    else
      size=0
    fi
  fi
  echo "$name|$real|$size"
done
'@

# Collapse newlines into semicolons/newlines safe for single-line sh -c
$oneLineScan = ($scanScript -replace "`r", "") -replace "`n", "; "
# Fix control keywords followed by semicolons that sh rejects
$oneLineScan = $oneLineScan -replace 'then; ', 'then ' -replace 'else; ', 'else ' -replace 'do; ', 'do '
$wrappedScan = Wrap-RootCommand -Cmd $oneLineScan
$scanRes = Invoke-AdbShell -Command $wrappedScan

if ($scanRes.Output -match 'ERR_NO_BYNAME' -or [string]::IsNullOrWhiteSpace($scanRes.Output)) {
    Write-Host "[ERROR] Could not locate a by-name partition directory on this device." -ForegroundColor Red
    exit 1
}

$partitions = @()
foreach ($line in ($scanRes.Output -split "`r?`n")) {
    $line = $line.Trim()
    if ($line -notmatch '^[^|]+\|[^|]+\|\d+$') { continue }
    $parts = $line.Split('|')
    $pName = $parts[0].Trim()
    $pReal = $parts[1].Trim()
    [long]$pSize = 0
    [void][long]::TryParse($parts[2].Trim(), [ref]$pSize)

    $isLarge = ($pSize -ge $LargeThresholdBytes) -or ($pName -match $LargeNameRegex)
    $partitions += [PSCustomObject]@{
        Name    = $pName
        Device  = $pReal
        Size    = $pSize
        IsLarge = $isLarge
        Include = $true
    }
}

if ($partitions.Count -eq 0) {
    Write-Host "[ERROR] No partitions found." -ForegroundColor Red
    exit 1
}

$partitions = $partitions | Sort-Object Name
$largeParts = $partitions | Where-Object { $_.IsLarge }

Write-Host ("Found {0} partitions ({1} massive partitions require confirmation)." -f $partitions.Count, $largeParts.Count)

# Prompt user to accept or ignore massive partitions
if ($largeParts.Count -gt 0) {
    Write-Host ""
    Write-Host "Massive partitions detected (press Enter to ignore, or 'y' to include):" -ForegroundColor Yellow
    foreach ($part in $largeParts) {
        $sizeStr = Format-ByteSize -Bytes $part.Size
        $ans = Read-Host ("  [LARGE] {0} ({1}) - Include? (y / Enter to skip)" -f $part.Name, $sizeStr)
        if ($ans.Trim().ToLower() -eq 'y') {
            $part.Include = $true
        } else {
            $part.Include = $false
        }
    }
}

$selected = $partitions | Where-Object { $_.Include -and $_.Size -gt 0 }
$skipped  = $partitions | Where-Object { -not $_.Include -or $_.Size -eq 0 }

if ($selected.Count -eq 0) {
    Write-Host ""
    Write-Host "[INFO] No partitions selected for backup. Cancelled." -ForegroundColor Yellow
    exit 0
}

[long]$totalBytes = 0
foreach ($s in $selected) { $totalBytes += $s.Size }

# Prepare output directory
$safeModel = ($model -replace '[^\w\-\.]', '_').Trim('_')
if ([string]::IsNullOrWhiteSpace($safeModel)) { $safeModel = "MediaTek_Device" }
$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$outDir = Join-Path $RootDir "partition_backups\${safeModel}_$timestamp"
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

Write-Host ""
Write-Host ("Backing up {0} partitions ({1}) to:" -f $selected.Count, (Format-ByteSize -Bytes $totalBytes)) -ForegroundColor Cyan
Write-Host "  $outDir"
Write-Host ""

# Write manifest of all discovered partitions
$manifestPath = Join-Path $outDir "partitions_info.txt"
$manifestLines = @(
    "Device: $model"
    "Platform: $platform ($hardware)"
    "Slot Suffix: $slotSuffix"
    "Timestamp: $timestamp"
    ""
    "Status | Name | Size (Bytes) | Human Size | Block Device"
    "--------------------------------------------------------"
)

# Stream each selected partition via adb exec-out
$index = 0
$successCount = 0
$failCount = 0
$buffer = New-Object byte[] (1024 * 1024)

foreach ($part in $selected) {
    $index++
    $sizeStr = Format-ByteSize -Bytes $part.Size
    $outFile = Join-Path $outDir "$($part.Name).img"
    Write-Host ("[{0}/{1}] Copying {2} ({3})..." -f $index, $selected.Count, $part.Name, $sizeStr) -NoNewline

    $ddCmd = "dd if=$($part.Device) bs=1048576 2>/dev/null"
    $remoteCmd = Wrap-RootCommand -Cmd $ddCmd

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbPath
    $escapedRemote = $remoteCmd -replace '"', '\"'
    $psi.Arguments = "exec-out `"$escapedRemote`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $copiedBytes = [long]0
    $proc = $null
    $fs = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $fs = [System.IO.File]::Create($outFile)
        $stdoutStream = $proc.StandardOutput.BaseStream

        while (($read = $stdoutStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $fs.Write($buffer, 0, $read)
            $copiedBytes += $read
        }
        $proc.WaitForExit()
        $null = $stderrTask.Result
    }
    finally {
        if ($fs) { $fs.Dispose() }
        if ($proc) { $proc.Dispose() }
    }

    if ($copiedBytes -eq $part.Size -and $copiedBytes -gt 0) {
        Write-Host " OK" -ForegroundColor Green
        $successCount++
        $manifestLines += ("BACKED_UP | {0} | {1} | {2} | {3}" -f $part.Name, $part.Size, $sizeStr, $part.Device)
    } elseif ($copiedBytes -gt 0) {
        $gotStr = Format-ByteSize -Bytes $copiedBytes
        Write-Host (" PARTIAL ({0} / {1})" -f $gotStr, $sizeStr) -ForegroundColor Yellow
        $failCount++
        $manifestLines += ("PARTIAL | {0} | {1}/{2} | {3} | {4}" -f $part.Name, $copiedBytes, $part.Size, $gotStr, $part.Device)
    } else {
        Write-Host " FAILED (0 bytes)" -ForegroundColor Red
        if (Test-Path $outFile) { Remove-Item $outFile -Force -ErrorAction SilentlyContinue }
        $failCount++
        $manifestLines += ("FAILED | {0} | {1} | {2} | {3}" -f $part.Name, $part.Size, $sizeStr, $part.Device)
    }
}

foreach ($sk in $skipped) {
    $manifestLines += ("SKIPPED | {0} | {1} | {2} | {3}" -f $sk.Name, $sk.Size, (Format-ByteSize -Bytes $sk.Size), $sk.Device)
}

$manifestLines | Set-Content -Path $manifestPath -Encoding UTF8

Write-Host ""
Write-Host "================ Backup Complete ================" -ForegroundColor Cyan
Write-Host "Succeeded: $successCount  |  Failed/Partial: $failCount  |  Skipped: $($skipped.Count)"
Write-Host "Saved to:  $outDir"
Write-Host "=================================================" -ForegroundColor Cyan
