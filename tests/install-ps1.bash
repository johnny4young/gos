#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.bash
. "${repo_root}/tests/lib.bash"
cd "$repo_root"

assert_file install.ps1
assert_file packaging/windows/gos.cmd
assert_file packaging/windows/uninstall.ps1
assert_file packaging/chocolatey/tools/chocolateyInstall.ps1
assert_file packaging/chocolatey/tools/chocolateyUninstall.ps1

assert_file_contains install.ps1 "\$ErrorActionPreference = 'Stop'"
assert_file_contains install.ps1 "Set-StrictMode -Version 2.0"
assert_file_contains install.ps1 "\$GosReleaseTag = 'UPDATE_ON_RELEASE'"
assert_file_contains install.ps1 "\$GosExpectedZipSha256 = 'UPDATE_ON_RELEASE'"
# shellcheck disable=SC2016
assert_file_contains install.ps1 '[string]$PackagePath = $env:GOS_WINDOWS_PACKAGE_PATH'
# shellcheck disable=SC2016
assert_file_contains install.ps1 '[string]$ExpectedSha256 = $env:GOS_WINDOWS_PACKAGE_SHA256'
assert_file_contains install.ps1 "releases/download/\$GosReleaseTag/gos-windows.zip"
assert_file_contains install.ps1 "raw.githubusercontent.com/\$GosRepo/main"
assert_file_contains install.ps1 "Get-FileHash -LiteralPath"
assert_file_contains install.ps1 "Expand-Archive -LiteralPath"
# PATH edits must go through the registry API so REG_EXPAND_SZ values keep
# their kind; [Environment]::SetEnvironmentVariable would flatten them.
# shellcheck disable=SC2016
assert_file_contains install.ps1 '$envKey.SetValue('"'"'Path'"'"''
assert_file_contains install.ps1 "DoNotExpandEnvironmentNames"
assert_file_not_contains install.ps1 "SetEnvironmentVariable('Path'"
assert_file_contains install.ps1 "Git Bash was not found on PATH"
assert_file_not_contains install.ps1 "Invoke-Expression"

# The shim must prefer Git for Windows' bash and never the WSL launcher in
# System32, which "where bash.exe" alone returns first on WSL-enabled machines.
assert_file_contains packaging/windows/gos.cmd '%ProgramFiles%\Git\bin\bash.exe'
assert_file_contains packaging/windows/gos.cmd 'echo "%%~B" | findstr /I /L /C:"\System32\bash.exe"'
assert_file_contains packaging/windows/gos.cmd '"%GOS_BASH%" "%~dp0gos.sh" %*'
assert_file_contains packaging/windows/gos.cmd '1>&2'
assert_file_contains install.ps1 'function Find-GitBash'
assert_file_contains install.ps1 "IsNullOrWhiteSpace(\$env:ProgramFiles)"
assert_file_contains install.ps1 "IsNullOrWhiteSpace(\${env:ProgramFiles(x86)})"
assert_file_contains install.ps1 "IsNullOrWhiteSpace(\$env:LocalAppData)"
assert_file_contains install.ps1 '-TimeoutSec 60'
assert_file_contains install.ps1 'function Assert-HttpsUri'
# shellcheck disable=SC2016
assert_file_contains install.ps1 'AllowAutoRedirect = $false'
assert_file_contains install.ps1 'function Assert-SafeZipEntries'
assert_file_contains install.ps1 'ZipFile]::OpenRead'
# shellcheck disable=SC2016
assert_file_contains install.ps1 'Assert-SafeZipEntries -Path $zipPath'
# shellcheck disable=SC2016
assert_file_contains install.ps1 'Assert-SafeZipEntries -Path $snapshotPath'
assert_file_not_contains install.ps1 'Invoke-WebRequest'
# Uninstall ownership and preservation are exercised by windows-lifecycle.ps1.
# The uninstaller lives inside the directory it removes; it must find it from
# there so a GOS_HOME install is removable from a fresh shell.
# shellcheck disable=SC2016
assert_file_contains packaging/windows/uninstall.ps1 'Join-Path $PSScriptRoot '"'"'gos.sh'"'"''
assert_file_contains install.ps1 'GOS_REQUIRE_CHECKSUM'
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 'Git Bash was not found'
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "notmatch '\\\\System32\\\\'"
# shellcheck disable=SC2016
assert_file_contains packaging/windows/uninstall.ps1 '$envKey.SetValue('"'"'Path'"'"''
assert_file_contains packaging/windows/uninstall.ps1 "DoNotExpandEnvironmentNames"
assert_file_not_contains packaging/windows/uninstall.ps1 "SetEnvironmentVariable('Path'"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "\$ErrorActionPreference = 'Stop'"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "Set-StrictMode -Version 2.0"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "Get-ChocolateyWebFile"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "-ChecksumType 'sha256'"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "Get-ChocolateyUnzip"
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "Install-BinFile -Name 'gos'"
# shellcheck disable=SC2016
assert_file_contains packaging/chocolatey/tools/chocolateyInstall.ps1 'Remove-Item -LiteralPath $zipPath -Force'
assert_file_not_contains packaging/chocolatey/tools/chocolateyInstall.ps1 "Invoke-Expression"
assert_file_contains packaging/chocolatey/tools/chocolateyUninstall.ps1 "\$ErrorActionPreference = 'Stop'"
assert_file_contains packaging/chocolatey/tools/chocolateyUninstall.ps1 "Set-StrictMode -Version 2.0"
assert_file_contains packaging/chocolatey/tools/chocolateyUninstall.ps1 "Uninstall-BinFile -Name 'gos'"
# shellcheck disable=SC2016
assert_file_contains packaging/chocolatey/tools/chocolateyUninstall.ps1 'Remove-Item -LiteralPath $installDir -Recurse -Force'
assert_file_not_contains packaging/chocolatey/tools/chocolateyUninstall.ps1 "Invoke-Expression"
assert_file tests/install-ps1.ps1

pass "PowerShell installer and package files are present and guarded"

# The bootstrap and the shipped uninstaller each carry a copy of the ownership
# and registry helpers; a receipt written by one must be accepted by the other.
for function_name in Get-GosOwnedFiles Open-UserEnvironmentKey; do
  installer_copy=$(sed -n "/^function ${function_name} {/,/^}/p" install.ps1)
  uninstaller_copy=$(sed -n "/^function ${function_name} {/,/^}/p" packaging/windows/uninstall.ps1)
  [ -n "$installer_copy" ] || fail "install.ps1 must define ${function_name}"
  [ "$installer_copy" = "$uninstaller_copy" ] || fail "${function_name} differs between install.ps1 and uninstall.ps1"
done
pass "install.ps1 and uninstall.ps1 share identical ownership and registry helpers"
