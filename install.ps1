#!/usr/bin/env pwsh
#Requires -Version 5.1
<#
.SYNOPSIS
  Install blood from GitHub Releases.
.DESCRIPTION
  Windows (PowerShell 5.1 and PowerShell 7+) downloads the zip over HTTPS
  (TLS 1.2 or newer), verifies it against SHA256SUMS.txt, calls
  Unblock-File on the verified archive (only after the hash passes), then
  installs the toolchain. Linux and macOS (PowerShell 7+) download the
  .tar.gz the same way and do not call Unblock-File or edit shell
  profiles. Blood needs std-store\sysroot.k2 beside the real blood
  binary, so the toolchain is unpacked into a versioned toolchain
  directory. On Windows the real blood.exe (and bdev.exe when present)
  is hard-linked into the bin directory beside a std-store junction,
  so native child-process spawning (CreateProcessW "blood", which
  cannot spawn a .cmd shim) works; on Unix symlinks are placed in the
  bin directory. Never installs into ~/.blood\bin.
#>
[CmdletBinding()]
param(
  [string]$Version,
  [string]$InstallDir,
  [switch]$Check,
  [switch]$SelfTest,
  [switch]$Help
)

$savedErrorActionPreference = $ErrorActionPreference
$savedProgressPreference = $ProgressPreference
$savedNativeCommandPreference = $null
$hasNativeCommandPreference = $null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)
if ($hasNativeCommandPreference) {
  $savedNativeCommandPreference = $PSNativeCommandUseErrorActionPreference
}

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($hasNativeCommandPreference) {
  $PSNativeCommandUseErrorActionPreference = $true
}

$UpstreamRepo = 'anomalyco/blood'
$ForkRepo = 'neotales/blood-lang'
$DefaultLatestUrl = 'https://raw.githubusercontent.com/neotales/blood-lang/dev/latest.txt'
$MaxTagLen = 80
$MaxLatestBytes = 128
$MaxSumsBytes = 1048576
$MaxArchiveBytes = 209715200
$MaxEntries = 2000
$MaxExtractedBytes = 268435456
$MaxDownloadSeconds = 300

function Write-Usage {
  Write-Host @'
Usage: install.ps1 [options]

Install blood from GitHub Releases into the shared user bin directory
(never $HOME\.blood\bin).
Windows: PowerShell 5.1 and PowerShell 7+. Linux and macOS: PowerShell 7+.
Downloads use HTTPS and TLS 1.2 or newer. Each archive is verified against
SHA256SUMS.txt before extraction. On Windows, Unblock-File runs only after
that match. Shell profiles are never modified.

Blood requires std-store\sysroot.k2 beside the real blood binary, so the
archive is unpacked into a versioned toolchain directory. On Windows
blood.exe (and bdev.exe / blood-dev.exe when the dev binary is present)
is hard-linked into the bin directory (Copy-Item fallback off-volume or
off-NTFS; no Admin or Developer Mode needed for a hard link) and the
toolchain std-store is junctioned in as <bin>\std-store (Copy-Item
fallback on non-NTFS). A real blood.exe is required because native
child-process spawning (CreateProcessW "blood", Rust
Command::new("blood"), neotales.exec) cannot spawn a .cmd shim, however
well & blood works in PowerShell. Stale blood.cmd / bdev.cmd /
blood-dev.cmd shims from earlier installs are removed. On Unix,
symlinks are placed in the bin directory.

Release routing (all six shipped platforms):
  Upstream anomalyco/blood: linux-x86_64, linux-arm64, macos-arm64
  This fork neotales/blood-lang: macos-x86_64, windows-x86_64, windows-arm64
  Both repositories ship SHA256SUMS.txt beside the archives.

Binary directory precedence (first match wins):
  1. -InstallDir / BLOOD_INSTALL_DIR
  2. XDG_BIN_HOME
  3. Platform default: %LOCALAPPDATA%\Programs\bin (Windows),
     $HOME/.local/bin (Linux/macOS)
Toolchain directory precedence:
  1. BLOOD_TOOLCHAIN_DIR (base directory; v<version> is appended)
  2. XDG_DATA_HOME\blood\toolchains\v<version>, else
     %LOCALAPPDATA%\blood\toolchains\v<version> (Windows) or
     $HOME/.local/share/blood/toolchains/v<version> (Unix)

Options:
  -Version <ver>       Release version, with or without leading v;
                       beats latest.txt. Default: latest.txt.
  -InstallDir <dir>    Directory that receives blood.exe (Windows
                       hard link) or the blood symlink (Unix).
  -Check               Print target, archive, URL, install dir, and
                       toolchain dir; exit 0. No download, no install.
                       An unpinned version with no sibling latest.txt
                       prints <latest>.
  -SelfTest            Offline checks: arch normalisation, version
                       validation, SHA-256 verify pass and tamper
                       rejection, and archive traversal rejection
                       (../evil, /etc/passwd, a/../../b). No network.
  -Help                Show this help and return

Environment:
  BLOOD_VERSION        Same as -Version
  BLOOD_INSTALL_DIR    Same as -InstallDir
  BLOOD_TOOLCHAIN_DIR  Toolchain base directory (see above)
  BLOOD_LATEST_URL     Version pointer URL (must be https://).
  BLOOD_RELEASE_BASE_URL
                       Release-download base override for mirrors
                       (must be https://). The download URL becomes
                       <base>/v<version>/<archive>.
  ARCH > BLOOD_ARCH    CPU override (amd64/x64/x86_64 -> x86_64,
                       aarch64/arm64 -> arm64), else host detection
  XDG_BIN_HOME         Shared user bin directory (see precedence above)
  XDG_DATA_HOME        Base for the toolchain directory

Examples:
  irm https://raw.githubusercontent.com/neotales/blood-lang/dev/install.ps1 | iex
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/neotales/blood-lang/dev/install.ps1))) -Version 0.0.19

Linux / macOS shell (also Windows Git Bash): see install.sh.
'@
}

function Test-OnWindows {
  if ($env:OS -eq 'Windows_NT') { return $true }
  if ($PSVersionTable.PSEdition -eq 'Desktop') { return $true }
  $isWindowsVar = Get-Variable -Name IsWindows -ErrorAction SilentlyContinue
  if ($null -ne $isWindowsVar -and $isWindowsVar.Value) { return $true }
  return $false
}

function Enable-Tls12 {
  $protocols = [Net.SecurityProtocolType]::Tls12
  foreach ($name in [enum]::GetNames([Net.SecurityProtocolType])) {
    if ($name -eq 'Tls13') {
      $protocols = $protocols -bor [Net.SecurityProtocolType]::Tls13
    }
  }
  [Net.ServicePointManager]::SecurityProtocol = $protocols
}

function ConvertTo-VersionNum {
  param([Parameter(Mandatory = $true)][string]$Value)
  if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -gt $MaxTagLen) {
    throw 'invalid version'
  }
  foreach ($ch in $Value.ToCharArray()) {
    $code = [int]$ch
    if ($code -lt 32 -or $code -eq 127) { throw 'invalid version' }
  }
  if ($Value.Contains('..') -or $Value.Contains('/')) { throw 'invalid version' }
  $num = $Value
  if ($num.StartsWith('v')) { $num = $num.Substring(1) }
  if ($num.Contains('\')) { throw 'invalid version' }
  $re = [regex]'^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'
  if (-not $re.IsMatch($num)) { throw 'invalid version' }
  return $num
}

function Assert-HttpsUrl {
  param([Parameter(Mandatory = $true)][string]$Url)
  $uri = $null
  if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) {
    throw 'invalid download URL'
  }
  if ($uri.Scheme -ne 'https') { throw 'refusing non-HTTPS URL' }
  if ([string]::IsNullOrEmpty($uri.Host)) { throw 'invalid download URL' }
  return $uri
}

function Resolve-HttpsRedirect {
  param(
    [Parameter(Mandatory = $true)][Uri]$Current,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Location
  )
  $loc = ($Location -replace '\s+$', '').Trim()
  if ($loc.Length -eq 0) { throw 'refusing redirect without a Location' }
  $resolved = $null
  try {
    $resolved = New-Object Uri($Current, $loc)
  } catch {
    throw 'refusing malformed redirect Location'
  }
  if ($resolved.Scheme -ne 'https') { throw 'refusing non-HTTPS redirect' }
  return $resolved
}

function Save-HttpsFile {
  param(
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][string]$Destination,
    [Parameter(Mandatory = $true)][long]$MaxBytes
  )
  $uri = Assert-HttpsUrl $Url
  if (Test-Path -LiteralPath $Destination) {
    Remove-Item -LiteralPath $Destination -Force
  }
  # Manual redirect loop with auto-redirect OFF: validating every 3xx
  # Location as https (max 5 hops) closes the HTTPS -> HTTP downgrade
  # path that Windows PowerShell 5.1 would otherwise follow blindly.
  # The body is streamed with the byte limit enforced during download.
  Enable-Tls12
  $current = $uri
  $hops = 0
  $downloadWatch = [System.Diagnostics.Stopwatch]::StartNew()
  try {
    while ($true) {
      if ($downloadWatch.Elapsed.TotalSeconds -gt $MaxDownloadSeconds) {
        throw 'download exceeded the overall time limit'
      }
      $request = [Net.HttpWebRequest]::Create($current)
      $request.AllowAutoRedirect = $false
      $request.Method = 'GET'
      $remainingMs = [int][Math]::Floor(($MaxDownloadSeconds * 1000) - $downloadWatch.ElapsedMilliseconds)
      if ($remainingMs -le 0) { throw 'download exceeded the overall time limit' }
      $request.Timeout = $remainingMs
      $request.ReadWriteTimeout = $remainingMs
      $request.UserAgent = 'blood-installer'
      $response = $request.GetResponse()
      try {
        $statusCode = [int]$response.StatusCode
        if ($statusCode -ge 300 -and $statusCode -lt 400) {
          if ($hops -ge 5) { throw 'refusing redirect chain longer than 5 hops' }
          $location = $response.Headers['Location']
          $current = Resolve-HttpsRedirect -Current $current -Location $location
          $hops++
          continue
        }
        if ($statusCode -ne 200) { throw "download failed with HTTP $statusCode" }
        $input = $response.GetResponseStream()
        $output = [IO.File]::Create($Destination)
        try {
          $buffer = New-Object byte[] 65536
          $total = [int64]0
          while ($true) {
            $remainingMs = [int][Math]::Floor(($MaxDownloadSeconds * 1000) - $downloadWatch.ElapsedMilliseconds)
            if ($remainingMs -le 0) { throw 'download exceeded the overall time limit' }
            if ($input.CanTimeout) { $input.ReadTimeout = $remainingMs }
            $read = $input.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) {
              if ($downloadWatch.Elapsed.TotalSeconds -gt $MaxDownloadSeconds) {
                throw 'download exceeded the overall time limit'
              }
              break
            }
            $total += $read
            if ($total -gt $MaxBytes) { throw 'download size is outside the allowed range' }
            $output.Write($buffer, 0, $read)
          }
        } finally {
          $output.Dispose()
          $input.Dispose()
        }
        if ($total -le 0) { throw 'download size is outside the allowed range' }
        return
      } finally {
        $response.Dispose()
      }
    }
  } catch {
    if (Test-Path -LiteralPath $Destination) {
      Remove-Item -LiteralPath $Destination -Force
    }
    throw
  }
}

function Read-VersionFile {
  param([Parameter(Mandatory = $true)][string]$Path)
  $bytes = [IO.File]::ReadAllBytes($Path)
  if ($bytes.Length -lt 1 -or $bytes.Length -gt $MaxLatestBytes) {
    throw 'version pointer is an unexpected size'
  }
  foreach ($b in $bytes) {
    if ($b -eq 0) { throw 'version pointer contains NUL' }
  }
  $text = [Text.Encoding]::UTF8.GetString($bytes)
  $count = 0
  $candidate = $null
  foreach ($raw in ($text -split "`n")) {
    $line = $raw.TrimEnd("`r")
    if ($line.Length -eq 0) { continue }
    $count++
    if ($count -gt 1) { throw 'version pointer must be a single line' }
    $candidate = $line
  }
  if ($count -ne 1) { throw 'version pointer is empty' }
  return (ConvertTo-VersionNum $candidate)
}

function Get-ScriptDir {
  if (-not [string]::IsNullOrEmpty($PSCommandPath)) {
    return (Split-Path -Parent $PSCommandPath)
  }
  return ''
}

function Resolve-VersionNum {
  param(
    [Parameter(Mandatory = $true)][string]$Mode,
    [string]$TempRoot
  )
  if (-not [string]::IsNullOrWhiteSpace($Version)) {
    return (ConvertTo-VersionNum $Version.Trim())
  }
  if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_VERSION)) {
    return (ConvertTo-VersionNum $env:BLOOD_VERSION.Trim())
  }
  $scriptDir = Get-ScriptDir
  $sibling = ''
  if (-not [string]::IsNullOrEmpty($scriptDir)) {
    $sibling = Join-Path $scriptDir 'latest.txt'
  }
  if ($Mode -eq 'check') {
    if (-not [string]::IsNullOrEmpty($sibling) -and (Test-Path -LiteralPath $sibling -PathType Leaf)) {
      return (Read-VersionFile -Path $sibling)
    }
    return ''
  }
  $latestUrl = $DefaultLatestUrl
  if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_LATEST_URL)) {
    $latestUrl = $env:BLOOD_LATEST_URL.Trim()
  }
  [void](Assert-HttpsUrl $latestUrl)
  $dest = Join-Path $TempRoot ('latest-' + [guid]::NewGuid().ToString('n') + '.txt')
  try {
    Save-HttpsFile -Url $latestUrl -Destination $dest -MaxBytes $MaxLatestBytes
    return (Read-VersionFile -Path $dest)
  } catch {
    Write-Host "blood: version pointer unavailable: $latestUrl"
  } finally {
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
  }
  if (-not [string]::IsNullOrEmpty($sibling) -and (Test-Path -LiteralPath $sibling -PathType Leaf)) {
    Write-Host "blood: using sibling latest.txt: $sibling"
    return (Read-VersionFile -Path $sibling)
  }
  throw 'could not resolve a release version; pass -Version'
}

function ConvertTo-ArchSlug {
  param([Parameter(Mandatory = $true)][string]$Value)
  $lower = $Value.ToLowerInvariant()
  if ($lower -eq 'x86_64' -or $lower -eq 'amd64' -or $lower -eq 'x64') { return 'x86_64' }
  if ($lower -eq 'aarch64' -or $lower -eq 'arm64') { return 'arm64' }
  throw "unsupported architecture: $Value. Supported: x86_64, arm64 (aliases amd64/x64, aarch64)."
}

function Get-WindowsArchSlug {
  $name = $null
  try {
    $riType = [Type]::GetType('System.Runtime.InteropServices.RuntimeInformation')
    if ($null -ne $riType) {
      $name = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    }
  } catch {
    $name = $null
  }
  if ($name -eq 'X64') { return 'x86_64' }
  if ($name -eq 'Arm64') { return 'arm64' }
  if (-not [string]::IsNullOrEmpty($name) -and $name -ne 'X86' -and $name -ne 'Arm') {
    throw "unsupported architecture: $name. Supported: windows-x86_64, windows-arm64."
  }
  $pa = $env:PROCESSOR_ARCHITECTURE
  if (-not [string]::IsNullOrEmpty($env:PROCESSOR_ARCHITEW6432)) {
    $pa = $env:PROCESSOR_ARCHITEW6432
  }
  if ($pa -eq 'AMD64' -or $pa -eq 'x86_64') { return 'x86_64' }
  if ($pa -eq 'ARM64' -or $pa -eq 'aarch64') { return 'arm64' }
  throw "unsupported architecture: $pa. Supported: windows-x86_64, windows-arm64."
}

function Get-NativeCommandPath {
  param([Parameter(Mandatory = $true)][string]$Name)
  $cmd = @(Get-Command -CommandType Application -Name $Name -ErrorAction SilentlyContinue) | Select-Object -First 1
  if ($null -eq $cmd) { return $null }
  return $cmd.Source
}

function Get-UnixOsSlug {
  $isLinuxVar = Get-Variable -Name IsLinux -ErrorAction SilentlyContinue
  if ($null -ne $isLinuxVar -and $isLinuxVar.Value) { return 'linux' }
  $isMacVar = Get-Variable -Name IsMacOS -ErrorAction SilentlyContinue
  if ($null -ne $isMacVar -and $isMacVar.Value) { return 'macos' }
  $unamePath = Get-NativeCommandPath -Name 'uname'
  $unameS = ''
  if ($null -ne $unamePath) {
    try { $unameS = (& $unamePath -s | Out-String).Trim() } catch { $unameS = '' }
  }
  if ($unameS -eq 'Linux') { return 'linux' }
  if ($unameS -eq 'Darwin') { return 'macos' }
  throw 'unsupported operating system. Supported: Windows, Linux, and macOS.'
}

function Get-UnixArchSlug {
  param([Parameter(Mandatory = $true)][string]$OsSlug)
  $arch = $null
  try {
    $riType = [Type]::GetType('System.Runtime.InteropServices.RuntimeInformation')
    if ($null -ne $riType) {
      $name = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
      if ($name -eq 'X64') { $arch = 'x86_64' }
      elseif ($name -eq 'Arm64') { $arch = 'arm64' }
    }
  } catch {
    $arch = $null
  }
  if ([string]::IsNullOrEmpty($arch)) {
    $unamePath = Get-NativeCommandPath -Name 'uname'
    if ($null -eq $unamePath) { throw 'unsupported architecture. Supported: x86_64, arm64.' }
    $unameM = (& $unamePath -m | Out-String).Trim()
    if ($unameM -eq 'x86_64' -or $unameM -eq 'amd64') { $arch = 'x86_64' }
    elseif ($unameM -eq 'aarch64' -or $unameM -eq 'arm64') { $arch = 'arm64' }
  }
  if ([string]::IsNullOrEmpty($arch)) { throw 'unsupported architecture. Supported: x86_64, arm64.' }
  if ($OsSlug -eq 'macos' -and $arch -eq 'x86_64') {
    $translated = '0'
    $sysctlPath = Get-NativeCommandPath -Name 'sysctl'
    if ($null -ne $sysctlPath) {
      try { $translated = (& $sysctlPath -n 'sysctl.proc_translated' | Out-String).Trim() } catch { $translated = '0' }
    }
    if ($translated -eq '1') { $arch = 'arm64' }
  }
  return $arch
}

function Get-HostArchSlug {
  param([Parameter(Mandatory = $true)][string]$OsSlug)
  # CPU selection: ARCH > BLOOD_ARCH > host detection.
  if (-not [string]::IsNullOrWhiteSpace($env:ARCH)) {
    return (ConvertTo-ArchSlug $env:ARCH.Trim())
  }
  if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_ARCH)) {
    return (ConvertTo-ArchSlug $env:BLOOD_ARCH.Trim())
  }
  if ($OsSlug -eq 'windows') { return (Get-WindowsArchSlug) }
  return (Get-UnixArchSlug -OsSlug $OsSlug)
}

function Get-ReleaseInfo {
  param(
    [Parameter(Mandatory = $true)][string]$Target,
    [Parameter(Mandatory = $true)][string]$Num
  )
  $repo = $null
  $ext = $null
  switch ($Target) {
    'linux-x86_64' { $repo = $UpstreamRepo; $ext = 'tar.gz' }
    'linux-arm64' { $repo = $UpstreamRepo; $ext = 'tar.gz' }
    'macos-arm64' { $repo = $UpstreamRepo; $ext = 'tar.gz' }
    'macos-x86_64' { $repo = $ForkRepo; $ext = 'tar.gz' }
    'windows-x86_64' { $repo = $ForkRepo; $ext = 'zip' }
    'windows-arm64' { $repo = $ForkRepo; $ext = 'zip' }
    default { throw "unsupported target: $Target" }
  }
  $archive = "blood-$Num-$Target.$ext"
  $base = "https://github.com/$repo/releases/download"
  if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_RELEASE_BASE_URL)) {
    $override = $env:BLOOD_RELEASE_BASE_URL.Trim()
    [void](Assert-HttpsUrl $override)
    $base = $override.TrimEnd('/')
  }
  return @{
    Archive = $archive
    Ext = $ext
    Repo = $repo
    BaseUrl = $base
    Url = "$base/v$Num/$archive"
    SumsUrl = "$base/v$Num/SHA256SUMS.txt"
  }
}

function Assert-NotBloodBinDir {
  param([Parameter(Mandatory = $true)][string]$Path)
  $normalized = $Path -replace '/', '\'
  if ($normalized -match '(^|\\)\.blood\\bin\\*$') {
    throw "refusing to install into ~/.blood\bin; pass -InstallDir, BLOOD_INSTALL_DIR, or XDG_BIN_HOME"
  }
}

function Get-InstallDirPath {
  $binDir = $null
  if (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
    $binDir = $InstallDir
  } elseif (-not [string]::IsNullOrWhiteSpace($env:BLOOD_INSTALL_DIR)) {
    $binDir = $env:BLOOD_INSTALL_DIR
  } elseif (-not [string]::IsNullOrWhiteSpace($env:XDG_BIN_HOME)) {
    $binDir = $env:XDG_BIN_HOME
  } elseif (Test-OnWindows) {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      $binDir = Join-Path $env:LOCALAPPDATA 'Programs\bin'
    } else {
      if ([string]::IsNullOrWhiteSpace($HOME)) { throw 'HOME is not set; pass -InstallDir or set XDG_BIN_HOME' }
      $binDir = Join-Path (Join-Path (Join-Path $HOME 'AppData') 'Local') 'Programs\bin'
    }
  } else {
    if ([string]::IsNullOrWhiteSpace($HOME)) { throw 'HOME is not set; pass -InstallDir or set XDG_BIN_HOME' }
    $binDir = Join-Path $HOME '.local/bin'
  }
  if ($binDir -match '[\x00-\x1F]') { throw 'install dir contains control characters' }
  Assert-NotBloodBinDir -Path $binDir
  if (-not [IO.Path]::IsPathRooted($binDir)) {
    $binDir = Join-Path (Get-Location).Path $binDir
  }
  $full = [IO.Path]::GetFullPath($binDir)
  $root = [IO.Path]::GetPathRoot($full)
  if ($full.TrimEnd('\', '/') -eq $root.TrimEnd('\', '/')) {
    throw "refusing to install into drive root $full"
  }
  return $full
}

function Get-ToolchainBasePath {
  param([Parameter(Mandatory = $true)][string]$OsSlug)
  $base = $null
  if (-not [string]::IsNullOrWhiteSpace($env:BLOOD_TOOLCHAIN_DIR)) {
    $base = $env:BLOOD_TOOLCHAIN_DIR
  } elseif (-not [string]::IsNullOrWhiteSpace($env:XDG_DATA_HOME)) {
    $base = Join-Path (Join-Path $env:XDG_DATA_HOME 'blood') 'toolchains'
  } elseif ($OsSlug -eq 'windows') {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      $base = Join-Path (Join-Path $env:LOCALAPPDATA 'blood') 'toolchains'
    } else {
      if ([string]::IsNullOrWhiteSpace($HOME)) { throw 'HOME is not set; pass -InstallDir or set BLOOD_TOOLCHAIN_DIR/XDG_DATA_HOME' }
      $base = Join-Path (Join-Path (Join-Path (Join-Path $HOME 'AppData') 'Local') 'blood') 'toolchains'
    }
  } else {
    if ([string]::IsNullOrWhiteSpace($HOME)) { throw 'HOME is not set; pass -InstallDir or set BLOOD_TOOLCHAIN_DIR/XDG_DATA_HOME' }
    $base = Join-Path (Join-Path (Join-Path (Join-Path $HOME '.local') 'share') 'blood') 'toolchains'
  }
  if ($base -match '[\x00-\x1F]') { throw 'toolchain dir contains control characters' }
  if (-not [IO.Path]::IsPathRooted($base)) {
    $base = Join-Path (Get-Location).Path $base
  }
  return [IO.Path]::GetFullPath($base)
}

function Test-EntryUnsafe {
  param([AllowEmptyString()][string]$Entry)
  if ([string]::IsNullOrEmpty($Entry)) { return $true }
  if ($Entry.Length -gt 1024) { return $true }
  if ($Entry -match '[\x00-\x1F\x7F]') { return $true }
  if ($Entry.StartsWith('/')) { return $true }
  if ($Entry.StartsWith('\')) { return $true }
  if ($Entry -cmatch '^[A-Za-z]:') { return $true }
  $normalized = $Entry -replace '\\', '/'
  foreach ($part in ($normalized -split '/')) {
    if ($part -eq '..') { return $true }
  }
  return $false
}

function Get-ExpectedHash {
  param(
    [Parameter(Mandatory = $true)][string]$SumsPath,
    [Parameter(Mandatory = $true)][string]$ArchiveName
  )
  $bytes = [IO.File]::ReadAllBytes($SumsPath)
  if ($bytes.Length -lt 1 -or $bytes.Length -gt $MaxSumsBytes) {
    throw 'SHA256SUMS.txt is an unexpected size'
  }
  foreach ($b in $bytes) {
    if ($b -eq 0) { throw 'SHA256SUMS.txt contains NUL' }
  }
  $re = [regex]'^([0-9a-fA-F]{64})[ \t]+(\S+)$'
  $hits = New-Object System.Collections.Generic.List[string]
  foreach ($raw in [IO.File]::ReadAllLines($SumsPath)) {
    $line = $raw.TrimEnd("`r")
    if ($line.Length -eq 0) { continue }
    $match = $re.Match($line)
    if (-not $match.Success) { throw 'SHA256SUMS.txt contains a malformed line' }
    $name = $match.Groups[2].Value
    if ($name.StartsWith('./')) { $name = $name.Substring(2) }
    if ($name -eq $ArchiveName) {
      [void]$hits.Add($match.Groups[1].Value.ToLowerInvariant())
    }
  }
  if ($hits.Count -ne 1) {
    throw "expected exactly one checksum for $ArchiveName, found $($hits.Count)"
  }
  return $hits[0]
}

function Assert-ExpectedChecksum {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Expected,
    [Parameter(Mandatory = $true)][string]$Label
  )
  $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
  $expectedNorm = $Expected.Trim().ToLowerInvariant()
  if ($expectedNorm.Length -ne 64 -or $actual.Length -ne 64 -or -not [string]::Equals($actual, $expectedNorm, [StringComparison]::Ordinal)) {
    throw "SHA-256 mismatch for $Label"
  }
}

function Test-PayloadLayout {
  param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$BinName
  )
  # Flat layout: blood[.exe] beside std-store\sysroot.k2.
  $flatBin = Join-Path $Root $BinName
  $flatStore = Join-Path (Join-Path $Root 'std-store') 'sysroot.k2'
  if ((Test-Path -LiteralPath $flatBin -PathType Leaf) -and (Test-Path -LiteralPath $flatStore -PathType Leaf)) {
    return $BinName
  }
  # Nested Windows layout: bin\blood.exe beside share\blood\std-store.
  $nestedBin = Join-Path (Join-Path $Root 'bin') $BinName
  $nestedStore = Join-Path (Join-Path (Join-Path (Join-Path $Root 'share') 'blood') 'std-store') 'sysroot.k2'
  if ((Test-Path -LiteralPath $nestedBin -PathType Leaf) -and (Test-Path -LiteralPath $nestedStore -PathType Leaf)) {
    return (Join-Path 'bin' $BinName)
  }
  return $null
}

function Get-DevFileName {
  param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$BinRel
  )
  $binDir = Split-Path -Parent $BinRel
  $dir = $Root
  if (-not [string]::IsNullOrEmpty($binDir)) {
    $dir = Join-Path $Root $binDir
  }
  $suffix = ''
  if ($BinRel -match '\.exe$') { $suffix = '.exe' }
  foreach ($candidate in @("blood-dev$suffix", "bdev$suffix")) {
    if (Test-Path -LiteralPath (Join-Path $dir $candidate) -PathType Leaf) {
      return $candidate
    }
  }
  return $null
}

function Find-PayloadRoot {
  param(
    [Parameter(Mandatory = $true)][string]$ExtractRoot,
    [Parameter(Mandatory = $true)][string]$BinName
  )
  if ($null -ne (Test-PayloadLayout -Root $ExtractRoot -BinName $BinName)) {
    return $ExtractRoot
  }
  $children = @(Get-ChildItem -LiteralPath $ExtractRoot -Directory -Force -ErrorAction SilentlyContinue)
  if ($children.Count -eq 1) {
    $child = $children[0].FullName
    if ($null -ne (Test-PayloadLayout -Root $child -BinName $BinName)) {
      return $child
    }
  }
  throw "archive did not unpack a blood binary beside std-store\sysroot.k2"
}

function Assert-TarMembers {
  param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$BinName
  )
  $tarPath = Get-NativeCommandPath -Name 'tar'
  if ($null -eq $tarPath) { throw 'tar is required' }
  $savedNative = $null
  $hadNative = $null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)
  if ($hadNative) {
    $savedNative = $PSNativeCommandUseErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
  }
  try {
    $namesRaw = & $tarPath -tzf $ArchivePath
    $namesCode = $LASTEXITCODE
    $verboseRaw = & $tarPath -tvzf $ArchivePath
    $verboseCode = $LASTEXITCODE
  } finally {
    if ($hadNative) { $PSNativeCommandUseErrorActionPreference = $savedNative }
  }
  if ($namesCode -ne 0) { throw 'refusing archive: cannot list members' }
  if ($verboseCode -ne 0) { throw 'refusing archive: cannot list member types' }
  foreach ($raw in @($verboseRaw)) {
    $vline = ([string]$raw).Trim()
    if ($vline.Length -eq 0) { continue }
    $modeType = $vline.Substring(0, 1)
    if ($modeType -ne '-' -and $modeType -ne 'd') {
      throw 'refusing archive member that is not a regular file or directory'
    }
  }
  $hasFlatBin = $false; $hasNestedBin = $false; $hasFlatStore = $false; $hasNestedStore = $false
  $count = 0
  foreach ($raw in @($namesRaw)) {
    if ($null -eq $raw) { continue }
    $entry = ([string]$raw).TrimEnd("`r")
    if ($entry.Length -eq 0) { continue }
    $count++
    if ($count -gt $MaxEntries) { throw 'refusing archive: too many entries' }
    if (Test-EntryUnsafe -Entry $entry) { throw "refusing archive entry: $entry" }
    $normalized = ($entry -replace '\\', '/')
    if ($normalized.StartsWith('./')) { $normalized = $normalized.Substring(2) }
    $normalized = $normalized.TrimEnd('/')
    if ($normalized -eq $BinName) { $hasFlatBin = $true }
    elseif ($normalized -eq "bin/$BinName") { $hasNestedBin = $true }
    elseif ($normalized -eq 'std-store/sysroot.k2') { $hasFlatStore = $true }
    elseif ($normalized -eq 'share/blood/std-store/sysroot.k2') { $hasNestedStore = $true }
  }
  if ($count -lt 1) { throw 'refusing archive: no entries' }
  if (-not (($hasFlatBin -and $hasFlatStore) -or ($hasNestedBin -and $hasNestedStore))) {
    throw 'archive is missing the blood binary beside std-store\sysroot.k2'
  }
}

function Ensure-ZipAssembly {
  try {
    [void][System.IO.Compression.ZipFile]
  } catch {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
  }
}

function Assert-ZipMembers {
  param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$BinName
  )
  Ensure-ZipAssembly
  $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
  try {
    if ($zip.Entries.Count -lt 1 -or $zip.Entries.Count -gt $MaxEntries) {
      throw 'refusing archive: too many entries or no entries'
    }
    $hasFlatBin = $false; $hasNestedBin = $false; $hasFlatStore = $false; $hasNestedStore = $false
    $total = [int64]0
    foreach ($entry in $zip.Entries) {
      $name = $entry.FullName
      if (Test-EntryUnsafe -Entry $name) { throw "refusing archive entry: $name" }
      $total += [int64]$entry.Length
      if ($total -gt $MaxExtractedBytes) { throw 'archive expands beyond the size limit' }
      try {
        $mode = ([int]$entry.ExternalAttributes -shr 16) -band 0xF000
        if ($mode -eq 0xA000) { throw 'refusing archive that contains a symlink' }
      } catch {
        if ($_.Exception.Message -like 'refusing archive*') { throw }
      }
      $normalized = ($name -replace '\\', '/')
      if ($normalized.StartsWith('./')) { $normalized = $normalized.Substring(2) }
      $normalized = $normalized.TrimEnd('/')
      if ($normalized -eq $BinName) { $hasFlatBin = $true }
      elseif ($normalized -eq "bin/$BinName") { $hasNestedBin = $true }
      elseif ($normalized -eq 'std-store/sysroot.k2') { $hasFlatStore = $true }
      elseif ($normalized -eq 'share/blood/std-store/sysroot.k2') { $hasNestedStore = $true }
    }
    if (-not (($hasFlatBin -and $hasFlatStore) -or ($hasNestedBin -and $hasNestedStore))) {
      throw 'archive is missing the blood binary beside std-store\sysroot.k2'
    }
  } finally {
    $zip.Dispose()
  }
}

function Get-SafeExtractPath {
  param(
    [Parameter(Mandatory = $true)][string]$ExtractRoot,
    [Parameter(Mandatory = $true)][string]$EntryName
  )
  if (Test-EntryUnsafe -Entry $EntryName) { throw "refusing zip entry: $EntryName" }
  $name = $EntryName -replace '\\', '/'
  if ($name.StartsWith('./')) { $name = $name.Substring(2) }
  $rootFull = [IO.Path]::GetFullPath($ExtractRoot)
  $destFull = [IO.Path]::GetFullPath((Join-Path $rootFull $name))
  $rootPrefix = $rootFull.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
  if (-not $destFull.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "refusing zip entry outside extract directory: $EntryName"
  }
  return $destFull
}

function Expand-ZipArchive {
  param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$ExtractDir
  )
  Ensure-ZipAssembly
  New-Item -ItemType Directory -Force -Path $ExtractDir | Out-Null
  $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
  try {
    foreach ($entry in $zip.Entries) {
      $destPath = Get-SafeExtractPath -ExtractRoot $ExtractDir -EntryName $entry.FullName
      if ($entry.FullName.EndsWith('/')) {
        New-Item -ItemType Directory -Force -Path $destPath | Out-Null
        continue
      }
      $parent = Split-Path -Parent $destPath
      if (-not [string]::IsNullOrEmpty($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
      }
      [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $false)
    }
  } finally {
    $zip.Dispose()
  }
}

function Expand-TarArchive {
  param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$ExtractDir
  )
  $tarPath = Get-NativeCommandPath -Name 'tar'
  if ($null -eq $tarPath) { throw 'tar is required' }
  New-Item -ItemType Directory -Force -Path $ExtractDir | Out-Null
  $versionText = & $tarPath --version
  $isGnu = $false
  foreach ($line in @($versionText)) {
    if (([string]$line) -match 'GNU tar') { $isGnu = $true }
  }
  if ($isGnu) {
    & $tarPath --no-same-owner --no-same-permissions -xzf $ArchivePath -C $ExtractDir
  } else {
    & $tarPath -xzf $ArchivePath -C $ExtractDir
  }
  if ($LASTEXITCODE -ne 0) { throw 'failed to extract archive' }
}

function Copy-TreeContents {
  param(
    [Parameter(Mandatory = $true)][string]$Source,
    [Parameter(Mandatory = $true)][string]$Destination
  )
  New-Item -ItemType Directory -Force -Path $Destination | Out-Null
  $items = @(Get-ChildItem -LiteralPath $Source -Force)
  foreach ($item in $items) {
    Copy-Item -LiteralPath $item.FullName -Destination $Destination -Recurse -Force
  }
}

function Get-ToolchainStdStoreDir {
  param(
    [Parameter(Mandatory = $true)][string]$Root
  )
  # Nested layout first: share\blood\std-store beside bin\blood.exe.
  $nestedStore = Join-Path (Join-Path (Join-Path $Root 'share') 'blood') 'std-store'
  if (Test-Path -LiteralPath (Join-Path $nestedStore 'sysroot.k2') -PathType Leaf) {
    return $nestedStore
  }
  # Flat layout: std-store beside blood[.exe].
  $flatStore = Join-Path $Root 'std-store'
  if (Test-Path -LiteralPath (Join-Path $flatStore 'sysroot.k2') -PathType Leaf) {
    return $flatStore
  }
  return $null
}

function Remove-StaleCmdShims {
  param(
    [Parameter(Mandatory = $true)][string]$Dir
  )
  # Earlier installs placed .cmd shims here. A stale blood.cmd next to
  # the real blood.exe would shadow it for some resolvers, and native
  # spawning cannot run it anyway, so delete the shims we used to write.
  foreach ($shimName in @('blood.cmd', 'bdev.cmd', 'blood-dev.cmd')) {
    $shimPath = Join-Path $Dir $shimName
    if (Test-Path -LiteralPath $shimPath) {
      Remove-Item -LiteralPath $shimPath -Force
    }
  }
}

function Remove-InstallPath {
  param(
    [Parameter(Mandatory = $true)][string]$Path
  )
  # Remove one install-dir entry: delete a reparse point (junction)
  # itself without recursing into its target; recurse only into a
  # plain directory we (or an earlier copy fallback) really own.
  if (-not (Test-Path -LiteralPath $Path)) { return }
  $item = Get-Item -LiteralPath $Path -Force
  $isReparse = (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
  if ($isReparse -and $item.PSIsContainer) {
    [IO.Directory]::Delete($Path, $false)
  } elseif ($isReparse) {
    Remove-Item -LiteralPath $Path -Force
  } elseif ($item.PSIsContainer) {
    Remove-Item -LiteralPath $Path -Recurse -Force
  } else {
    Remove-Item -LiteralPath $Path -Force
  }
}

function Set-WindowsExeLink {
  param(
    [Parameter(Mandatory = $true)][string]$LinkPath,
    [Parameter(Mandatory = $true)][string]$TargetExe
  )
  # Place a real <name>.exe in the install dir. A hard link shares the
  # toolchain binary's storage (0 extra disk, no Admin / Developer Mode
  # on the same NTFS volume); Copy-Item is the cross-volume / non-NTFS
  # fallback. Idempotent: re-running replaces the previous link/copy.
  $targetFull = [IO.Path]::GetFullPath($TargetExe)
  $linkFull = [IO.Path]::GetFullPath($LinkPath)
  if ([string]::Equals($targetFull, $linkFull, [StringComparison]::OrdinalIgnoreCase)) {
    return
  }
  if (-not (Test-Path -LiteralPath $targetFull -PathType Leaf)) {
    throw "toolchain binary is missing: $targetFull"
  }
  Remove-InstallPath -Path $linkFull
  try {
    New-Item -ItemType HardLink -Path $linkFull -Target $targetFull -ErrorAction Stop | Out-Null
  } catch {
    Copy-Item -LiteralPath $targetFull -Destination $linkFull -Force
  }
  if (-not (Test-Path -LiteralPath $linkFull -PathType Leaf)) {
    throw "failed to place executable: $linkFull"
  }
}

function Set-WindowsStdStoreLink {
  param(
    [Parameter(Mandatory = $true)][string]$LinkPath,
    [Parameter(Mandatory = $true)][string]$TargetDir
  )
  # blood.exe looks for std-store\sysroot.k2 beside itself, so expose
  # the toolchain std-store as <install_dir>\std-store. A junction
  # needs no Admin / Developer Mode on NTFS and shares storage; a
  # recursive copy is the non-NTFS fallback.
  $targetFull = [IO.Path]::GetFullPath($TargetDir)
  $linkFull = [IO.Path]::GetFullPath($LinkPath)
  if ([string]::Equals($targetFull, $linkFull, [StringComparison]::OrdinalIgnoreCase)) {
    return
  }
  if (-not (Test-Path -LiteralPath (Join-Path $targetFull 'sysroot.k2') -PathType Leaf)) {
    throw "toolchain std-store is missing sysroot.k2: $targetFull"
  }
  Remove-InstallPath -Path $linkFull
  $linked = $false
  try {
    New-Item -ItemType Junction -Path $linkFull -Target $targetFull -ErrorAction Stop | Out-Null
    $linked = Test-Path -LiteralPath (Join-Path $linkFull 'sysroot.k2') -PathType Leaf
  } catch {
    $linked = $false
  }
  if (-not $linked) {
    Remove-InstallPath -Path $linkFull
    Copy-Item -LiteralPath $targetFull -Destination $linkFull -Recurse -Force
  }
  if (-not (Test-Path -LiteralPath (Join-Path $linkFull 'sysroot.k2') -PathType Leaf)) {
    throw "failed to place std-store: $linkFull"
  }
}

function Set-UnixSymlink {
  param(
    [Parameter(Mandatory = $true)][string]$LinkPath,
    [Parameter(Mandatory = $true)][string]$Target
  )
  if (Test-Path -LiteralPath $LinkPath) {
    $existing = Get-Item -LiteralPath $LinkPath -Force
    $isReparse = (($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    if (-not $isReparse) {
      throw "refusing to overwrite existing non-symlink file: $LinkPath"
    }
    Remove-Item -LiteralPath $LinkPath -Force
  }
  $lnPath = Get-NativeCommandPath -Name 'ln'
  if ($null -ne $lnPath) {
    & $lnPath -s -- $Target $LinkPath
    if ($LASTEXITCODE -ne 0) { throw "failed to create symlink: $LinkPath" }
  } else {
    New-Item -ItemType SymbolicLink -Path $LinkPath -Target $Target | Out-Null
  }
}

function Invoke-SelfTest {
  $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('blood-selftest-' + [guid]::NewGuid().ToString('n'))
  New-Item -ItemType Directory -Path $tempRoot | Out-Null
  try {
    if ((ConvertTo-ArchSlug 'x64') -ne 'x86_64') { throw 'self-test: x64 normalisation failed' }
    if ((ConvertTo-ArchSlug 'amd64') -ne 'x86_64') { throw 'self-test: amd64 normalisation failed' }
    if ((ConvertTo-ArchSlug 'aarch64') -ne 'arm64') { throw 'self-test: aarch64 normalisation failed' }
    $badThrew = $false
    try { ConvertTo-ArchSlug 'bogus' | Out-Null } catch { $badThrew = $true }
    if (-not $badThrew) { throw 'self-test: accepted bogus arch' }
    Write-Output 'self-test: arch normalisation ok'

    if ((ConvertTo-VersionNum '0.0.19') -ne '0.0.19') { throw 'self-test: version normalisation failed' }
    if ((ConvertTo-VersionNum 'v0.0.19') -ne '0.0.19') { throw 'self-test: v-prefixed version normalisation failed' }
    $badThrew = $false
    try { ConvertTo-VersionNum '0.0' | Out-Null } catch { $badThrew = $true }
    if (-not $badThrew) { throw 'self-test: accepted malformed version' }
    $badThrew = $false
    try { ConvertTo-VersionNum '../evil' | Out-Null } catch { $badThrew = $true }
    if (-not $badThrew) { throw 'self-test: accepted traversal version' }
    Write-Output 'self-test: version validation ok'

    $payload = Join-Path $tempRoot 'payload.bin'
    [IO.File]::WriteAllText($payload, "blood-self-test`n")
    $actual = (Get-FileHash -LiteralPath $payload -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual.Length -ne 64) { throw 'self-test: sha256 hashing failed' }
    Assert-ExpectedChecksum -Path $payload -Expected $actual -Label 'selftest-payload'
    Write-Output 'self-test: sha256 verify ok'
    $wrongThrew = $false
    try {
      Assert-ExpectedChecksum -Path $payload -Expected ('0' * 64) -Label 'selftest-payload'
    } catch {
      $wrongThrew = $true
    }
    if (-not $wrongThrew) { throw 'self-test: sha256 accepted a wrong checksum' }
    Write-Output 'self-test: sha256 mismatch rejected ok'

    $sums = Join-Path $tempRoot 'SHA256SUMS.txt'
    [IO.File]::WriteAllText($sums, ("$actual  payload.bin`n"))
    $got = Get-ExpectedHash -SumsPath $sums -ArchiveName 'payload.bin'
    if ($got -ne $actual) { throw 'self-test: checksum lookup mismatch' }
    $missingThrew = $false
    try { Get-ExpectedHash -SumsPath $sums -ArchiveName 'missing.tar.gz' | Out-Null } catch { $missingThrew = $true }
    if (-not $missingThrew) { throw 'self-test: checksum lookup accepted a missing entry' }
    Write-Output 'self-test: SHA256SUMS lookup ok'

    foreach ($evil in @('../evil', '/etc/passwd', 'a/../../b', '\evil', 'C:\evil', 'C:/evil', 'a\..\..\b')) {
      if (-not (Test-EntryUnsafe -Entry $evil)) { throw "self-test: accepted unsafe entry: $evil" }
    }
    foreach ($safe in @('blood', 'blood.exe', 'bin/blood.exe', 'std-store/sysroot.k2', 'share/blood/std-store/sysroot.k2', './blood')) {
      if (Test-EntryUnsafe -Entry $safe) { throw "self-test: rejected safe entry: $safe" }
    }
    Write-Output 'self-test: archive traversal rejection ok'

    $nestedRoot = Join-Path $tempRoot 'toolchain-nested'
    $nestedStore = Join-Path (Join-Path (Join-Path $nestedRoot 'share') 'blood') 'std-store'
    New-Item -ItemType Directory -Force -Path $nestedStore | Out-Null
    [IO.File]::WriteAllText((Join-Path $nestedStore 'sysroot.k2'), "self-test`n")
    if ((Get-ToolchainStdStoreDir -Root $nestedRoot) -ne $nestedStore) {
      throw 'self-test: nested std-store lookup failed'
    }
    $flatRoot = Join-Path $tempRoot 'toolchain-flat'
    $flatStore = Join-Path $flatRoot 'std-store'
    New-Item -ItemType Directory -Force -Path $flatStore | Out-Null
    [IO.File]::WriteAllText((Join-Path $flatStore 'sysroot.k2'), "self-test`n")
    if ((Get-ToolchainStdStoreDir -Root $flatRoot) -ne $flatStore) {
      throw 'self-test: flat std-store lookup failed'
    }
    if ($null -ne (Get-ToolchainStdStoreDir -Root $tempRoot)) {
      throw 'self-test: std-store lookup accepted a tree without a store'
    }
    Write-Output 'self-test: std-store layout lookup ok'

    $shimDir = Join-Path $tempRoot 'bin'
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    foreach ($shimName in @('blood.cmd', 'bdev.cmd', 'blood-dev.cmd', 'keep.txt', 'blood.exe')) {
      [IO.File]::WriteAllText((Join-Path $shimDir $shimName), "self-test`n")
    }
    Remove-StaleCmdShims -Dir $shimDir
    foreach ($shimName in @('blood.cmd', 'bdev.cmd', 'blood-dev.cmd')) {
      if (Test-Path -LiteralPath (Join-Path $shimDir $shimName)) {
        throw "self-test: stale .cmd shim survived: $shimName"
      }
    }
    foreach ($keepName in @('keep.txt', 'blood.exe')) {
      if (-not (Test-Path -LiteralPath (Join-Path $shimDir $keepName))) {
        throw "self-test: stale-shim removal deleted unrelated file: $keepName"
      }
    }
    Write-Output 'self-test: stale .cmd shim removal ok'

    if (Test-OnWindows) {
      $winBin = Join-Path $tempRoot 'win-bin'
      New-Item -ItemType Directory -Force -Path $winBin | Out-Null
      $fakeExe = Join-Path $nestedRoot 'bin\blood.exe'
      New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fakeExe) | Out-Null
      [IO.File]::WriteAllText($fakeExe, "fake-blood`n")
      [IO.File]::WriteAllText((Join-Path $winBin 'blood.exe'), "stale`n")
      Set-WindowsExeLink -LinkPath (Join-Path $winBin 'blood.exe') -TargetExe $fakeExe
      if (([IO.File]::ReadAllText((Join-Path $winBin 'blood.exe')).Trim()) -ne 'fake-blood') {
        throw 'self-test: windows exe link did not replace the stale file'
      }
      Set-WindowsExeLink -LinkPath (Join-Path $winBin 'blood.exe') -TargetExe $fakeExe
      if (-not (Test-Path -LiteralPath (Join-Path $winBin 'blood.exe') -PathType Leaf)) {
        throw 'self-test: windows exe link was not idempotent'
      }
      Set-WindowsStdStoreLink -LinkPath (Join-Path $winBin 'std-store') -TargetDir $nestedStore
      if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $winBin 'std-store') 'sysroot.k2') -PathType Leaf)) {
        throw 'self-test: windows std-store link lost sysroot.k2'
      }
      Set-WindowsStdStoreLink -LinkPath (Join-Path $winBin 'std-store') -TargetDir $nestedStore
      if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $winBin 'std-store') 'sysroot.k2') -PathType Leaf)) {
        throw 'self-test: windows std-store link was not idempotent'
      }
      Remove-InstallPath -Path (Join-Path $winBin 'std-store')
      if (-not (Test-Path -LiteralPath (Join-Path $nestedStore 'sysroot.k2') -PathType Leaf)) {
        throw 'self-test: removing the std-store link deleted the toolchain store'
      }
      Write-Output 'self-test: windows exe hard-link and std-store junction ok'
    }

    $extractRoot = Join-Path $tempRoot 'extract'
    New-Item -ItemType Directory -Path $extractRoot | Out-Null
    $evilThrew = $false
    try { Get-SafeExtractPath -ExtractRoot $extractRoot -EntryName '../evil' | Out-Null } catch { $evilThrew = $true }
    if (-not $evilThrew) { throw 'self-test: zip extract path accepted ../evil' }
    $safeDest = Get-SafeExtractPath -ExtractRoot $extractRoot -EntryName 'bin/blood.exe'
    if (-not $safeDest.EndsWith('bin/blood.exe') -and -not $safeDest.EndsWith('bin\blood.exe')) {
      throw 'self-test: zip extract path mangled a safe entry'
    }
    Write-Output 'self-test: zip extract path traversal rejected ok'
    Write-Output 'self-test: ok (no network)'
  } finally {
    if (Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
  }
}

$tempRoot = $null
try {
  if ($Help) {
    Write-Usage
    return
  }

  if ($SelfTest) {
    Invoke-SelfTest
    return
  }

  $onWindows = Test-OnWindows
  $osSlug = 'linux'
  if ($onWindows) {
    $osSlug = 'windows'
  } else {
    $osSlug = Get-UnixOsSlug
  }
  $archSlug = Get-HostArchSlug -OsSlug $osSlug
  $target = "$osSlug-$archSlug"
  $binName = 'blood'
  if ($onWindows) { $binName = 'blood.exe' }

  if ($Check) {
    $checkNum = Resolve-VersionNum -Mode 'check'
    $displayNum = '<latest>'
    $displayTag = '<latest>'
    if (-not [string]::IsNullOrEmpty($checkNum)) {
      $displayNum = $checkNum
      $displayTag = 'v' + $checkNum
    }
    $checkRelease = Get-ReleaseInfo -Target $target -Num $displayNum
    $checkInstallDir = Get-InstallDirPath
    $checkToolchainDir = Join-Path (Get-ToolchainBasePath -OsSlug $osSlug) $displayTag
    Write-Output "target: $target"
    Write-Output "version: $displayTag"
    Write-Output "archive: $($checkRelease.Archive)"
    Write-Output "url: $($checkRelease.Url)"
    Write-Output "install_dir: $checkInstallDir"
    Write-Output "toolchain_dir: $checkToolchainDir"
    return
  }

  $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('blood-install-' + [guid]::NewGuid().ToString('n'))
  New-Item -ItemType Directory -Path $tempRoot | Out-Null

  $num = Resolve-VersionNum -Mode 'install' -TempRoot $tempRoot
  $tag = 'v' + $num
  $release = Get-ReleaseInfo -Target $target -Num $num
  $installDir = Get-InstallDirPath
  $toolchainBase = Get-ToolchainBasePath -OsSlug $osSlug
  $toolchainDir = Join-Path $toolchainBase $tag

  $existingBinRel = Test-PayloadLayout -Root $toolchainDir -BinName $binName
  if ($null -ne $existingBinRel) {
    Write-Host "blood: $tag is already installed at $toolchainDir"
  } else {
    $sumsPath = Join-Path $tempRoot 'SHA256SUMS.txt'
    $archivePath = Join-Path $tempRoot $release.Archive
    $extractDir = Join-Path $tempRoot 'extract'
    Write-Host "blood: downloading blood $num ($target) from $($release.Repo)"
    Save-HttpsFile -Url $release.SumsUrl -Destination $sumsPath -MaxBytes $MaxSumsBytes
    $expectedHash = Get-ExpectedHash -SumsPath $sumsPath -ArchiveName $release.Archive
    Save-HttpsFile -Url $release.Url -Destination $archivePath -MaxBytes $MaxArchiveBytes
    Assert-ExpectedChecksum -Path $archivePath -Expected $expectedHash -Label $release.Archive
    # Unblock-File runs ONLY AFTER the SHA-256 above passes, never before.
    if ($onWindows) {
      try { Unblock-File -LiteralPath $archivePath } catch { Write-Warning "Unblock-File skipped for archive: $($_.Exception.Message)" }
    }
    if ($release.Ext -eq 'zip') {
      Assert-ZipMembers -ArchivePath $archivePath -BinName $binName
      Expand-ZipArchive -ArchivePath $archivePath -ExtractDir $extractDir
    } else {
      Assert-TarMembers -ArchivePath $archivePath -BinName $binName
      Expand-TarArchive -ArchivePath $archivePath -ExtractDir $extractDir
    }
    $payloadRoot = Find-PayloadRoot -ExtractRoot $extractDir -BinName $binName
    $payloadBinRel = Test-PayloadLayout -Root $payloadRoot -BinName $binName
    if ($null -eq $payloadBinRel) { throw 'archive is missing the blood binary beside std-store\sysroot.k2' }
    $payloadBin = Join-Path $payloadRoot $payloadBinRel
    if ($onWindows) {
      try { Unblock-File -LiteralPath $payloadBin } catch { Write-Warning "Unblock-File skipped for binary: $($_.Exception.Message)" }
    }
    $stagedVer = (& $payloadBin --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'staged blood --version failed; refusing to install' }
    Write-Host "blood: staged blood --version: $stagedVer"

    New-Item -ItemType Directory -Force -Path $toolchainBase | Out-Null
    $stageDir = Join-Path $toolchainBase ('.stage-' + [guid]::NewGuid().ToString('n'))
    Copy-TreeContents -Source $payloadRoot -Destination $stageDir
    if (Test-Path -LiteralPath $toolchainDir) {
      $oldDir = Join-Path $toolchainBase ('.old-' + [guid]::NewGuid().ToString('n'))
      Move-Item -LiteralPath $toolchainDir -Destination $oldDir
      try {
        Move-Item -LiteralPath $stageDir -Destination $toolchainDir
      } catch {
        Move-Item -LiteralPath $oldDir -Destination $toolchainDir -ErrorAction SilentlyContinue
        throw
      }
      Remove-Item -LiteralPath $oldDir -Recurse -Force
    } else {
      Move-Item -LiteralPath $stageDir -Destination $toolchainDir
    }
    Write-Host "blood: installed blood $num toolchain at $toolchainDir"
  }

  $binRel = Test-PayloadLayout -Root $toolchainDir -BinName $binName
  if ($null -eq $binRel) { throw "installed toolchain is missing $binName beside std-store\sysroot.k2" }
  $toolchainBin = Join-Path $toolchainDir $binRel
  $devFileName = Get-DevFileName -Root $toolchainDir -BinRel $binRel
  $devBin = $null
  if (-not [string]::IsNullOrEmpty($devFileName)) {
    $devDir = Split-Path -Parent $toolchainBin
    $devBin = Join-Path $devDir $devFileName
  }

  New-Item -ItemType Directory -Force -Path $installDir | Out-Null
  if ($onWindows) {
    # Native child-process spawning (CreateProcessW "blood", even with
    # no extension) cannot spawn a .cmd shim, so the install dir gets
    # the real blood.exe: hard-linked (0 extra disk, no Admin /
    # Developer Mode on the same NTFS volume; Copy-Item fallback
    # cross-volume / off-NTFS) beside a std-store junction to the
    # toolchain store (Copy-Item fallback off-NTFS).
    Remove-StaleCmdShims -Dir $installDir
    Set-WindowsExeLink -LinkPath (Join-Path $installDir 'blood.exe') -TargetExe $toolchainBin
    if ($null -ne $devBin -and (Test-Path -LiteralPath $devBin -PathType Leaf)) {
      Set-WindowsExeLink -LinkPath (Join-Path $installDir 'bdev.exe') -TargetExe $devBin
      Set-WindowsExeLink -LinkPath (Join-Path $installDir 'blood-dev.exe') -TargetExe $devBin
    }
    $toolchainStore = Get-ToolchainStdStoreDir -Root $toolchainDir
    if ([string]::IsNullOrEmpty($toolchainStore)) {
      throw "installed toolchain is missing std-store\sysroot.k2: $toolchainDir"
    }
    Set-WindowsStdStoreLink -LinkPath (Join-Path $installDir 'std-store') -TargetDir $toolchainStore
    try { Unblock-File -LiteralPath $toolchainBin } catch { Write-Warning "Unblock-File skipped for installed binary: $($_.Exception.Message)" }
    if (-not (Test-Path -LiteralPath (Join-Path $installDir 'blood.exe') -PathType Leaf)) {
      throw 'installed blood.exe is missing from the install dir'
    }
    if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $installDir 'std-store') 'sysroot.k2') -PathType Leaf)) {
      throw 'installed std-store\sysroot.k2 is missing from the install dir'
    }
    $verifyOutput = (& (Join-Path $installDir 'blood.exe') --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'installed blood.exe --version failed' }
  } else {
    Set-UnixSymlink -LinkPath (Join-Path $installDir 'blood') -Target $toolchainBin
    if ($null -ne $devBin -and (Test-Path -LiteralPath $devBin -PathType Leaf)) {
      Set-UnixSymlink -LinkPath (Join-Path $installDir 'blood-dev') -Target $devBin
      Set-UnixSymlink -LinkPath (Join-Path $installDir 'bdev') -Target $devBin
    }
    $installedBin = Join-Path $installDir 'blood'
    $verifyOutput = (& $installedBin --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'installed blood --version failed' }
  }
  # Keep only the first line for display.
  $verifyFirst = ($verifyOutput -split "`n")[0].Trim()
  Write-Host "blood: blood --version: $verifyFirst"
  Write-Host "blood $num installed to $installDir (toolchain: $toolchainDir)"
} finally {
  if (-not [string]::IsNullOrEmpty($tempRoot) -and (Test-Path -LiteralPath $tempRoot)) {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  $ErrorActionPreference = $savedErrorActionPreference
  $ProgressPreference = $savedProgressPreference
  if ($hasNativeCommandPreference) {
    $PSNativeCommandUseErrorActionPreference = $savedNativeCommandPreference
  }
}
