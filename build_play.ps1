#Requires -Version 5.1
<#
.SYNOPSIS
  Builds the Google Play channel (AAB) with the self-update gate off.

.DESCRIPTION
  The play flavor has no REQUEST_INSTALL_PACKAGES permission and no
  installer path, so it must be built with --dart-define=APP_CHANNEL=play.
  The Dart update gate reads that define at compile time; omitting it
  silently gives the play build the sideload default, which offers a
  download the flavor then refuses to install.

  flutter build appbundle --flavor play --release alone is therefore
  never sufficient: it is the command this script exists to replace.
#>
param(
    # App version to stamp into the build (pubspec.yaml's +buildNumber).
    [string] $BuildNumber = $null
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$phoneRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $phoneRoot

$args = @()
if ($PSBoundParameters.ContainsKey('BuildNumber')) {
    $args += @('--build-number', $BuildNumber)
}

# Exactly the two flags the play channel needs: flavor and channel.
& flutter build appbundle --flavor play --release --dart-define=APP_CHANNEL=play @args
if ($LASTEXITCODE -ne 0) {
    throw "flutter build appbundle failed (exit $LASTEXITCODE)."
}

Write-Host ''
Write-Host 'Play channel built with the self-update gate OFF.' -ForegroundColor Green
Write-Host 'Verify before upload:' -ForegroundColor Yellow
Write-Host '  REQUEST_INSTALL_PACKAGES absent, and hand_over/supportsSelfUpdate answers false:'
Write-Host '    aapt2 dump badging base.apk | findstr REQUEST_INSTALL_PACKAGES   (expect nothing)'
Write-Host '  The Settings card shows "Updates for this build are managed by Google Play." instead of an Update button.'