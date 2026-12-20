param(
    [string]$Version,
    [string]$FlutterSdk,
    [string]$UpdateRepo
)

$ErrorActionPreference = 'Stop'

function Invoke-BuildCommand {
    param([string]$Executable, [string[]]$Arguments)

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable failed with exit code $LASTEXITCODE."
    }
}

function Assert-DllHash {
    param([string]$Path, [string]$ExpectedHash)

    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $ExpectedHash) {
        throw "The packaged Rust library does not match the Release build: $Path"
    }
}

function Assert-MsiShortcuts {
    param([string]$DecompiledWxsPath)

    [xml]$doc = Get-Content -LiteralPath $DecompiledWxsPath -Raw
    $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('w', $doc.DocumentElement.NamespaceURI)

    $expected = @(
        @{ Id = 'OrbitStartMenu'; Directory = 'ProgramMenuFolder' },
        @{ Id = 'OrbitDesktop'; Directory = 'DesktopFolder' }
    )
    foreach ($item in $expected) {
        $node = $doc.SelectSingleNode("//w:Shortcut[@Id='$($item.Id)']", $ns)
        if (-not $node) {
            throw "Expected MSI shortcut '$($item.Id)' was not found in $DecompiledWxsPath"
        }
        if ($node.GetAttribute('Directory') -ne $item.Directory) {
            throw "MSI shortcut '$($item.Id)' must target directory '$($item.Directory)'."
        }
        if ($node.GetAttribute('Advertise') -eq 'yes' -or $node.GetAttribute('Target') -ne '[#OrbitExecutable]') {
            throw "MSI shortcut '$($item.Id)' must be non-advertised with Target='[#OrbitExecutable]' for taskbar pinning."
        }
        $aumid = $node.SelectSingleNode("w:ShortcutProperty[@Key='System.AppUserModel.ID']", $ns)
        if (-not $aumid -or $aumid.GetAttribute('Value') -ne 'com.graphite.orbit.GraphiteOrbit') {
            throw "MSI shortcut '$($item.Id)' must declare System.AppUserModel.ID='com.graphite.orbit.GraphiteOrbit'."
        }
    }
}

function Test-IsWindowsX64 {
    if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
        return $false
    }
    # Load RuntimeInformation explicitly from mscorlib so PSReadLine 2.0's internal
    # polyfill in interactive Windows PowerShell 5.1 does not shadow OSArchitecture.
    $runtimeInfo = [type]::GetType('System.Runtime.InteropServices.RuntimeInformation, mscorlib')
    if ($runtimeInfo -and $runtimeInfo.GetProperty('OSArchitecture')) {
        return "$($runtimeInfo::OSArchitecture)" -eq 'X64'
    }
    $osArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    return [Environment]::Is64BitOperatingSystem -and $osArch -eq 'AMD64'
}

if (-not (Test-IsWindowsX64)) {
    throw 'This script builds the Windows x64 installer and must run on x64 Windows.'
}

$appDir = Split-Path -Parent $PSScriptRoot
$rustDir = Join-Path (Split-Path -Parent $appDir) 'rust'
$buildDir = Join-Path $appDir 'build'
$outputDir = Join-Path $buildDir 'installers'
$target = 'x86_64-pc-windows-msvc'

$versionEntry = Select-String -LiteralPath (Join-Path $appDir 'pubspec.yaml') -Pattern '^version:\s*(\d+\.\d+\.\d+)(?:\+(\d+))?\s*$'
if (-not $versionEntry -and (Select-String -LiteralPath (Join-Path $appDir 'pubspec.yaml') -Pattern '^version:\s*')) {
    throw 'pubspec version must use major.minor.patch or major.minor.patch+build with a numeric build.'
}
$buildNumber = if ($versionEntry -and $versionEntry.Matches[0].Groups[2].Success) {
    [int]$versionEntry.Matches[0].Groups[2].Value
} else {
    0
}
if ($buildNumber -lt 0 -or $buildNumber -gt 65535) {
    throw 'Windows executable build number must be between 0 and 65535.'
}
if (-not $Version) {
    if (-not $versionEntry) { throw 'Set version in pubspec.yaml or pass -Version major.minor.patch.' }
    $Version = $versionEntry.Matches[0].Groups[1].Value
}
if ($Version -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,5}$') {
    throw 'MSI version must use three numeric parts, such as 1.2.3.'
}
$msiVersion = [version]$Version
if ($msiVersion.Major -gt 255 -or $msiVersion.Minor -gt 255 -or $msiVersion.Build -gt 65535) {
    throw 'MSI version fields must fit within 255.255.65535.'
}
$Version = $msiVersion.ToString(3)

$previousPath = $env:Path
$previousFfiPath = $env:ORBIT_WINDOWS_FFI_DLL
$previousBundleDir = $env:ORBIT_WINDOWS_BUNDLE_DIR
New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
$workDir = Join-Path (Resolve-Path -LiteralPath $buildDir).Path ".msi-$([System.IO.Path]::GetRandomFileName())"
$buildLock = [System.IO.File]::Open(
    (Join-Path $outputDir '.build.lock'),
    [System.IO.FileMode]::OpenOrCreate,
    [System.IO.FileAccess]::Write,
    [System.IO.FileShare]::None
)

Push-Location $appDir
try {
    $env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
    $cargo = (Get-Command cargo.exe).Source
    $flutter = if ($FlutterSdk) {
        (Resolve-Path -LiteralPath (Join-Path $FlutterSdk 'bin\flutter.bat')).Path
    } else {
        (Get-Command flutter.bat).Source
    }

    $rustTargetDir = Join-Path $rustDir 'target'
    $rustDll = Join-Path $rustTargetDir "$target\release\orbit_ffi.dll"
    Write-Host '[1/3] Building the Rust Release DLL'
    Set-Location -LiteralPath $rustDir
    Invoke-BuildCommand $cargo @(
        'build', '-p', 'orbit-ffi', '--release', '--target', $target,
        '--manifest-path', (Join-Path $rustDir 'Cargo.toml'), '--target-dir', $rustTargetDir
    )
    $rustHash = (Get-FileHash -LiteralPath $rustDll -Algorithm SHA256).Hash
    $env:ORBIT_WINDOWS_FFI_DLL = $rustDll
    $payload = Join-Path $workDir 'payload'
    New-Item -ItemType Directory -Path $payload | Out-Null
    $env:ORBIT_WINDOWS_BUNDLE_DIR = $payload

    Write-Host '[2/3] Building Flutter Windows Release'
    Set-Location -LiteralPath $appDir
    $resolvedUpdateRepo = if ($UpdateRepo) { $UpdateRepo } else { $env:GITHUB_REPOSITORY }
    $flutterArgs = @(
        'build', 'windows', '--release',
        '--build-name', $Version,
        '--build-number', $buildNumber,
        "--dart-define=ORBIT_APP_VERSION=$Version"
    )
    if ($resolvedUpdateRepo) {
        $flutterArgs += "--dart-define=ORBIT_UPDATE_REPO=$resolvedUpdateRepo"
    }
    Invoke-BuildCommand $flutter $flutterArgs
    $expectedExeVersion = "$Version.$buildNumber"
    $exeVersion = (Get-Item -LiteralPath (Join-Path $buildDir 'windows\x64\runner\Release\graphite_orbit.exe')).VersionInfo
    $actualExeVersion = "$($exeVersion.FileMajorPart).$($exeVersion.FileMinorPart).$($exeVersion.FileBuildPart).$($exeVersion.FilePrivatePart)"
    if ($actualExeVersion -ne $expectedExeVersion) {
        throw "The Windows executable version does not match ${expectedExeVersion}: $actualExeVersion"
    }
    Assert-DllHash (Join-Path $payload 'orbit_ffi.dll') $rustHash

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $vs = & $vswhere -latest -products '*' `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 Microsoft.VisualStudio.Component.VC.CMake.Project `
        -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $vs) {
        throw 'Visual Studio with the x64 C++ toolchain and CMake is required.'
    }
    # Keep the Visual C++ runtime beside the executable for app-local deployment.
    $redistVersion = (Get-Content -LiteralPath (Join-Path $vs 'VC\Auxiliary\Build\Microsoft.VCRedistVersion.default.txt') -Raw).Trim()
    $redistX64 = Join-Path $vs "VC\Redist\MSVC\$redistVersion\x64"
    $crt = Get-ChildItem -LiteralPath $redistX64 -Directory -Filter 'Microsoft.VC*.CRT' | Select-Object -First 1
    if (-not $crt) { throw "Visual C++ x64 redistributable files were not found in $redistX64." }
    Get-ChildItem -LiteralPath $crt.FullName -File -Filter '*.dll' | Copy-Item -Destination $payload

    Write-Host '[3/3] Building and checking the MSI'
    $wixVersion = '5.0.2'
    $wixDir = Join-Path $buildDir "msi-tools\wix-$wixVersion"
    $wix = Join-Path $wixDir 'wix.exe'
    if (-not (Test-Path -LiteralPath $wix -PathType Leaf)) {
        $dotnet = (Get-Command dotnet.exe).Source
        Invoke-BuildCommand $dotnet @('tool', 'install', 'wix', '--version', $wixVersion, '--tool-path', $wixDir)
    }
    $uiExt = "WixToolset.UI.wixext/$wixVersion"
    $installedExts = & $wix extension list -g
    if ($LASTEXITCODE -ne 0 -or -not ($installedExts | Where-Object { $_ -match "^WixToolset\.UI\.wixext\s+$([regex]::Escape($wixVersion))$" })) {
        Invoke-BuildCommand $wix @('extension', 'add', '-g', $uiExt)
    }
    $installerDir = Join-Path $appDir 'windows\installer'
    $msiName = "Graphite-Orbit-$Version-x64.msi"
    $stageMsi = Join-Path $workDir $msiName
    Invoke-BuildCommand $wix @(
        'build', '-arch', 'x64', '-ext', $uiExt, '-culture', 'zh-cn',
        '-d', "ProductVersion=$Version",
        '-b', "payload=$payload", '-b', "installer=$installerDir",
        '-o', $stageMsi, (Join-Path $installerDir 'GraphiteOrbit.wxs')
    )

    $extracted = Join-Path $workDir 'extracted'
    $verifyWxs = Join-Path $workDir 'verify.wxs'
    Invoke-BuildCommand $wix @(
        'msi', 'decompile', $stageMsi, '-x', $extracted, '-o', $verifyWxs
    )
    Assert-DllHash (Join-Path $extracted 'File\OrbitRustDll') $rustHash
    Assert-MsiShortcuts $verifyWxs

    $outputMsi = Join-Path $outputDir $msiName
    Move-Item -LiteralPath $stageMsi -Destination $outputMsi -Force
    $msiSha256 = (Get-FileHash -LiteralPath $outputMsi -Algorithm SHA256).Hash.ToLowerInvariant()
    $outputSha256 = "$outputMsi.sha256"
    [System.IO.File]::WriteAllText($outputSha256, "$msiSha256  $msiName`n", [System.Text.UTF8Encoding]::new($false))
    Write-Host "MSI: $outputMsi"
    Write-Host "MSI SHA-256: $msiSha256"
    Write-Host "Checksum file: $outputSha256"
    Write-Host "Verified Rust DLL SHA-256: $rustHash"
} finally {
    $env:ORBIT_WINDOWS_FFI_DLL = $previousFfiPath
    $env:ORBIT_WINDOWS_BUNDLE_DIR = $previousBundleDir
    $env:Path = $previousPath
    Pop-Location
    $buildLock.Dispose()
    if ((Test-Path -LiteralPath $workDir) -and (Resolve-Path -LiteralPath $workDir).Path -eq $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force
    }
}
