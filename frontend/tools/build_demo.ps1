# Wholesale POS - CLIENT DEMO build recipe
#
# Produces an isolated demo APK that:
#   * installs alongside the production app (applicationId
#     com.umer.wholesale_pos_demo, label "Wholesale POS DEMO"),
#   * runs fully offline - NO cloud/sync defines are passed, so the sync
#     gateway resolves to the no-op backend and no production Supabase
#     project, license server, or API credential is embedded,
#   * bypasses license activation via WHOLESALE_POS_DEV_UNLICENSED. This is
#     the documented dev escape hatch - acceptable ONLY because this is a
#     demo build under a distinct package ID with no production data path.
#     Never use this script for a customer/production build.
#
# The demo identity is applied by TEMPORARILY patching
# android/app/build.gradle.kts, AndroidManifest.xml and
# android/settings.gradle.kts for the duration of the build; all files are
# restored afterwards, so the working tree keeps the production identity.
#
# Usage (from anywhere):
#   powershell -File tools\build_demo.ps1 apk
#
# Regenerate the seed first if the schema or seed data changed:
#   $env:UPDATE_DEMO_SEED="1"; flutter test test\tools\generate_demo_seed_test.dart; Remove-Item Env:UPDATE_DEMO_SEED
#
# The finished APK is copied to ..\..\demo_app\dist\Wholesale_POS_Full_Demo.apk.

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('apk', 'windows')]
    [string]$Platform
)

$ErrorActionPreference = 'Stop'

$AppDir = Split-Path -Parent $PSScriptRoot
Set-Location $AppDir

$gradleFile = 'android\app\build.gradle.kts'
$manifestFile = 'android\app\src\main\AndroidManifest.xml'
$settingsFile = 'android\settings.gradle.kts'
$gradleBackup = "$gradleFile.demo-bak"
$manifestBackup = "$manifestFile.demo-bak"
$settingsBackup = "$settingsFile.demo-bak"

$defines = @(
    '--dart-define=WHOLESALE_POS_DEV_UNLICENSED=true'
)
. (Join-Path $PSScriptRoot 'drive_defines.ps1')
$defines += Get-DriveDefines $AppDir

function Restore-DemoPatch {
    if (Test-Path $gradleBackup) {
        Move-Item -Force $gradleBackup $gradleFile
    }
    if (Test-Path $manifestBackup) {
        Move-Item -Force $manifestBackup $manifestFile
    }
    if (Test-Path $settingsBackup) {
        Move-Item -Force $settingsBackup $settingsFile
    }
}

# A build that was killed leaves its .demo-bak files behind. Put them back
# first, or the demo identity would be backed up as the production one.
Restore-DemoPatch
try {
    # --- Apply the demo identity patch -------------------------------------
    Copy-Item $gradleFile $gradleBackup
    Copy-Item $manifestFile $manifestBackup
    Copy-Item $settingsFile $settingsBackup

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $gradleText = [IO.File]::ReadAllText(
        (Resolve-Path $gradleFile), $utf8NoBom)
    $gradleText = $gradleText.Replace(
        'applicationId = "com.umer.wholesale_pos_app"',
        'applicationId = "com.umer.wholesale_pos_demo"')
    [IO.File]::WriteAllText(
        (Resolve-Path $gradleFile), $gradleText, $utf8NoBom)

    $manifestText = [IO.File]::ReadAllText(
        (Resolve-Path $manifestFile), $utf8NoBom)
    $manifestText = $manifestText.Replace(
        'android:label="Wholesale POS"',
        'android:label="Wholesale POS DEMO"')
    [IO.File]::WriteAllText(
        (Resolve-Path $manifestFile), $manifestText, $utf8NoBom)

    # Flutter's minimum AGP is 9.1.1; the tree pins 9.1.0. Bump it for the
    # demo build only.
    $settingsText = [IO.File]::ReadAllText(
        (Resolve-Path $settingsFile), $utf8NoBom)
    $settingsText = $settingsText.Replace(
        'id("com.android.application") version "9.1.0" apply false',
        'id("com.android.application") version "9.1.1" apply false')
    [IO.File]::WriteAllText(
        (Resolve-Path $settingsFile), $settingsText, $utf8NoBom)

    Write-Host "Building CLIENT DEMO ($Platform) - offline, unlicensed dev build." -ForegroundColor Yellow
    Write-Host "Package ID: com.umer.wholesale_pos_demo / Wholesale POS DEMO" -ForegroundColor Yellow

    switch ($Platform) {
        'apk' {
            $apk = 'build\app\outputs\flutter-apk\app-release.apk'
            # A failed build must never hand over an older APK.
            if (Test-Path $apk) { Remove-Item $apk -Force }
            flutter build apk --release @defines
            if ($LASTEXITCODE -ne 0) { throw "flutter build apk failed (exit $LASTEXITCODE)." }
            if (Test-Path $apk) {
                $distDir = Join-Path $AppDir '..\demo_app\dist'
                New-Item -ItemType Directory -Force $distDir | Out-Null
                $dest = Join-Path $distDir 'Wholesale_POS_Full_Demo.apk'
                Copy-Item $apk $dest -Force
                Write-Host "`nDemo APK: $dest" -ForegroundColor Green
                Write-Host "Installs alongside the shop app - it is a separate package." -ForegroundColor Green
            }
        }
        'windows' {
            flutter build windows --release @defines
            Write-Host "`nDemo exe: build\windows\x64\runner\Release\wholesale_pos_demo.exe" -ForegroundColor Green
        }
    }
}
finally {
    Restore-DemoPatch
    Write-Host "Demo identity patch reverted - production config restored." -ForegroundColor DarkGray
}
