# GoModel installer for Windows.
#
#   irm https://gomodel.enterpilot.io/install.ps1 | iex
#
# Downloads the latest release from GitHub, verifies its SHA-256 checksum,
# and installs gomodel.exe to %LOCALAPPDATA%\Programs\gomodel (added to the
# user PATH when missing). No telemetry is sent by this script.
#
# Overrides (set before running):
#   $env:GOMODEL_VERSION      install a specific version (e.g. v0.1.50); default: latest
#   $env:GOMODEL_INSTALL_DIR  install directory; default: %LOCALAPPDATA%\Programs\gomodel

$ErrorActionPreference = 'Stop'

$Repo = 'ENTERPILOT/GoModel'
$Binary = 'gomodel'

# PROCESSOR_ARCHITEW6432 reports the real machine architecture when running
# in a 32-bit PowerShell on a 64-bit Windows.
$rawArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$arch = switch ($rawArch) {
    'AMD64' { 'amd64' }
    'ARM64' { 'arm64' }
    default { throw "unsupported architecture: $rawArch" }
}

$tag = $env:GOMODEL_VERSION
if (-not $tag) {
    # Resolve the latest tag from the releases/latest redirect, avoiding the
    # GitHub API and its per-IP rate limit (same approach as install.sh).
    $req = [System.Net.WebRequest]::Create("https://github.com/$Repo/releases/latest")
    $req.AllowAutoRedirect = $false
    $res = $req.GetResponse()
    try {
        $location = $res.Headers['Location']
    }
    finally {
        $res.Close()
    }
    if (-not $location) { throw 'could not resolve the latest release' }
    $tag = ($location -split '/')[-1]
}
if ($tag -notmatch '^v') { throw "unexpected release tag: $tag" }
$version = $tag.TrimStart('v')

$archive = "${Binary}_${version}_windows_${arch}.zip"
$baseUrl = "https://github.com/$Repo/releases/download/$tag"

$tmpDir = Join-Path ([IO.Path]::GetTempPath()) "gomodel-install-$([IO.Path]::GetRandomFileName())"
New-Item -ItemType Directory -Path $tmpDir | Out-Null
# Windows PowerShell 5.1 redraws the Invoke-WebRequest progress bar for every
# chunk it receives, which makes the download about ten times slower. `irm | iex`
# runs this script in the caller's session, so the old value is put back below.
$savedProgressPreference = $ProgressPreference
$ProgressPreference = 'SilentlyContinue'
try {
    Write-Host "Downloading $Binary $tag (windows/$arch)..."
    Invoke-WebRequest -Uri "$baseUrl/$archive" -OutFile (Join-Path $tmpDir $archive)
    Invoke-WebRequest -Uri "$baseUrl/checksums.txt" -OutFile (Join-Path $tmpDir 'checksums.txt')

    $expected = $null
    foreach ($line in Get-Content (Join-Path $tmpDir 'checksums.txt')) {
        $parts = $line.Trim() -split '\s+'
        if ($parts.Length -ge 2 -and $parts[1] -eq $archive) { $expected = $parts[0]; break }
    }
    if (-not $expected) { throw "no checksum for $archive in checksums.txt" }
    $actual = (Get-FileHash (Join-Path $tmpDir $archive) -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $expected.ToLower()) { throw "checksum mismatch for $archive" }
    Write-Host 'Checksum verified.'

    Expand-Archive -Path (Join-Path $tmpDir $archive) -DestinationPath $tmpDir -Force

    $installDir = $env:GOMODEL_INSTALL_DIR
    if (-not $installDir) { $installDir = Join-Path $env:LOCALAPPDATA 'Programs\gomodel' }
    # The PATH entry is stored as REG_EXPAND_SZ, where %VAR% text would point
    # somewhere other than the directory created here.
    if ([Environment]::ExpandEnvironmentVariables($installDir) -ne $installDir) {
        throw "GOMODEL_INSTALL_DIR contains an unexpanded variable: $installDir"
    }
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    Copy-Item (Join-Path $tmpDir "$Binary.exe") (Join-Path $installDir "$Binary.exe") -Force

    Write-Host ''
    Write-Host "Installed $Binary $tag to $installDir\$Binary.exe"

    # Edit the raw registry value. [Environment]::GetEnvironmentVariable returns
    # the user Path with every %VAR% expanded, and SetEnvironmentVariable writes
    # it back as REG_SZ, which would hard-code entries such as
    # %USERPROFILE%\AppData\Local\Microsoft\WindowsApps.
    $envKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $userPath = $envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kind = if ($envKey.GetValueNames() -contains 'Path') { $envKey.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        # Compare against what Windows resolves: %VAR% only expands in a
        # REG_EXPAND_SZ value, and one variable may hold several directories.
        $resolved = if ($kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) { [Environment]::ExpandEnvironmentVariables($userPath) } else { $userPath }
        if (($resolved -split ';') -notcontains $installDir) {
            $newPath = if ([string]::IsNullOrEmpty($userPath)) { $installDir } else { "$userPath;$installDir" }
            $envKey.SetValue('Path', $newPath, $kind)

            # SetEnvironmentVariable used to announce the change; do the same so
            # terminals started from Explorer see the new PATH.
            if (-not ('GoModelInstall.NativeMethods' -as [type])) {
                Add-Type -Namespace GoModelInstall -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
            }
            $result = [UIntPtr]::Zero
            # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG, 5 s timeout.
            [GoModelInstall.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x1a, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result) | Out-Null

            Write-Host "Added $installDir to your user PATH - restart your terminal to pick it up."
        }
    }
    finally {
        $envKey.Close()
    }

    Write-Host ''
    Write-Host 'Get started:'
    Write-Host '  $env:OPENAI_API_KEY = "sk-..."   # or any other provider key'
    Write-Host "  $Binary"
    Write-Host ''
    Write-Host 'Docs: https://gomodel.enterpilot.io'
}
finally {
    $ProgressPreference = $savedProgressPreference
    Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue
}
