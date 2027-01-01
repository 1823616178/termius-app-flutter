# Build the Windows x64 MSI on a self-hosted CNB Windows runner.
# Version comes from the tag (vX.Y.Z) when building a tag, otherwise from app/pubspec.yaml;
# the heavy lifting is done by app/scripts/build_windows_msi.ps1 (same script GitHub Actions uses).
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$pubspec = Join-Path $repoRoot 'app\pubspec.yaml'
$builder = Join-Path $repoRoot 'app\scripts\build_windows_msi.ps1'
if (-not (Test-Path -LiteralPath $builder)) { throw "Missing $builder" }

$version = $env:BUILD_VERSION
if (-not $version -and $env:CNB_IS_TAG -eq 'true' -and $env:CNB_BRANCH) {
    $tag = $env:CNB_BRANCH.Trim()
    if ($tag.StartsWith('v')) { $tag = $tag.Substring(1) }
    if ($tag -match '^\d+\.\d+\.\d+$') { $version = $tag }
}
if (-not $version) {
    $m = [regex]::Match((Get-Content -LiteralPath $pubspec -Raw), '(?m)^version:\s*(\d+\.\d+\.\d+)')
    if ($m.Success) { $version = $m.Groups[1].Value }
}
if (-not $version) { throw "Cannot resolve version from $pubspec" }

# The in-app updater talks to GitHub Releases, so keep pointing packaged builds
# at the repository that actually publishes them.
$updateRepo = $env:ORBIT_UPDATE_REPO
if (-not $updateRepo) { $updateRepo = '1823616178/termius-app-flutter' }

Write-Host "Building Windows MSI for version $version (updates from $updateRepo)"
& $builder -Version $version -UpdateRepo $updateRepo
if ($LASTEXITCODE -ne 0) { throw "build_windows_msi.ps1 failed with exit code $LASTEXITCODE" }

$msi = Join-Path $repoRoot "app\build\installers\Graphite-Orbit-$version-x64.msi"
if (-not (Test-Path -LiteralPath $msi)) { throw "Expected MSI not found: $msi" }
Write-Host "MSI ready: $msi"
