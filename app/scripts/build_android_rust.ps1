param(
    [string[]]$Abis = @("arm64-v8a"),
    [ValidateSet("release", "debug")]
    [string]$Profile = "release",
    [int]$ApiLevel = 24
)

$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$appDir = Split-Path -Parent $scriptDir
$repoRoot = Split-Path -Parent $appDir
$rustDir = Join-Path $repoRoot "rust"
$jniLibsRoot = Join-Path $appDir "android\app\src\main\jniLibs"

$cargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
if (Test-Path $cargoBin) {
    $env:PATH = "$cargoBin;$env:PATH"
}

function Resolve-AndroidNdk {
    foreach ($candidate in @($env:ANDROID_NDK_HOME, $env:ANDROID_NDK_ROOT, $env:NDK_HOME)) {
        if ($candidate -and (Test-Path $candidate)) {
            return $candidate
        }
    }
    $sdkRoots = @(
        $env:ANDROID_HOME,
        $env:ANDROID_SDK_ROOT,
        (Join-Path $env:LOCALAPPDATA "Android\Sdk")
    ) | Where-Object { $_ -and (Test-Path $_) }

    foreach ($sdk in $sdkRoots) {
        $ndkParent = Join-Path $sdk "ndk"
        if (Test-Path $ndkParent) {
            $versions = Get-ChildItem $ndkParent -Directory | Sort-Object Name -Descending
            if ($versions.Count -gt 0) {
                return $versions[0].FullName
            }
        }
    }
    throw "Android NDK not found. Install NDK via Android Studio SDK Manager or run Gradle once."
}

$ndkDir = Resolve-AndroidNdk
$toolchainBin = Join-Path $ndkDir "toolchains\llvm\prebuilt\windows-x86_64\bin"
if (-not (Test-Path $toolchainBin)) {
    throw "NDK LLVM toolchain not found at: $toolchainBin"
}

Write-Host "Using Android NDK: $ndkDir"
Write-Host "Toolchain bin:     $toolchainBin"

$abiMap = @{
    "arm64-v8a"   = @{ Triple = "aarch64-linux-android";  ClangPrefix = "aarch64-linux-android";  EnvKey = "AARCH64_LINUX_ANDROID" }
    "x86_64"      = @{ Triple = "x86_64-linux-android";   ClangPrefix = "x86_64-linux-android";   EnvKey = "X86_64_LINUX_ANDROID" }
    "armeabi-v7a" = @{ Triple = "armv7-linux-androideabi"; ClangPrefix = "armv7a-linux-androideabi"; EnvKey = "ARMV7_LINUX_ANDROIDEABI" }
}

$env:PATH = "$toolchainBin;$env:PATH"

Push-Location $rustDir
try {
    foreach ($abi in $Abis) {
        if (-not $abiMap.ContainsKey($abi)) {
            throw "Unsupported ABI '$abi'. Supported: $($abiMap.Keys -join ', ')"
        }
        $info = $abiMap[$abi]
        $triple = $info.Triple
        $envKey = $info.EnvKey
        $tripleUnder = $triple.Replace("-", "_")

        $clangCmd = Join-Path $toolchainBin "$($info.ClangPrefix)$ApiLevel-clang.cmd"
        $clangxxCmd = Join-Path $toolchainBin "$($info.ClangPrefix)$ApiLevel-clang++.cmd"
        $arExe = Join-Path $toolchainBin "llvm-ar.exe"
        $ranlibExe = Join-Path $toolchainBin "llvm-ranlib.exe"

        if (-not (Test-Path $clangCmd)) {
            throw "NDK clang wrapper not found: $clangCmd"
        }

        Set-Item -Path "Env:CARGO_TARGET_${envKey}_LINKER" -Value $clangCmd
        Set-Item -Path "Env:CC_${tripleUnder}" -Value $clangCmd
        Set-Item -Path "Env:CXX_${tripleUnder}" -Value $clangxxCmd
        Set-Item -Path "Env:AR_${tripleUnder}" -Value $arExe
        Set-Item -Path "Env:RANLIB_${tripleUnder}" -Value $ranlibExe
        if ($abi -eq "arm64-v8a" -or $abi -eq "x86_64") {
            # Ensure 16 KB page-size ELF alignment required on Android 15+/17.
            Set-Item -Path "Env:CARGO_TARGET_${envKey}_RUSTFLAGS" -Value "-C link-arg=-Wl,-z,max-page-size=16384"
        }

        Write-Host "=== Building orbit-ffi for $abi ($triple, $Profile) ==="
        $cargoArgs = @("build", "-p", "orbit-ffi", "--target", $triple)
        if ($Profile -eq "release") {
            $cargoArgs += "--release"
        }
        & cargo @cargoArgs
        if ($LASTEXITCODE -ne 0) {
            throw "cargo build failed for $triple with exit code $LASTEXITCODE"
        }

        $builtSo = Join-Path $rustDir "target\$triple\$Profile\liborbit_ffi.so"
        if (-not (Test-Path $builtSo)) {
            throw "Expected output library not found: $builtSo"
        }

        $destDir = Join-Path $jniLibsRoot $abi
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        $destSo = Join-Path $destDir "liborbit_ffi.so"
        Copy-Item -Force $builtSo $destSo
        $sizeMb = [Math]::Round((Get-Item $destSo).Length / 1MB, 2)
        Write-Host "Copied $destSo ($sizeMb MB)"
    }
} finally {
    Pop-Location
}
