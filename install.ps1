param(
  [string]$InstallDir = $env:GOS_HOME,
  [switch]$NoPath,
  [string]$PackagePath = $env:GOS_WINDOWS_PACKAGE_PATH,
  [string]$ExpectedSha256 = $env:GOS_WINDOWS_PACKAGE_SHA256
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# These values are patched by the release workflow when this script is shipped
# as a release asset. When unpatched, the script installs from main and warns
# that the release checksum path is not active.
$GosReleaseTag = 'UPDATE_ON_RELEASE'
$GosExpectedZipSha256 = 'UPDATE_ON_RELEASE'
$GosRepo = 'johnny4young/gos'
$GosSignerWorkflow = "$GosRepo/.github/workflows/release.yml"

function Write-Info {
  param([string]$Message)
  Write-Host $Message
}

function Resolve-InstallDir {
  param([string]$RequestedInstallDir)

  if (-not [string]::IsNullOrWhiteSpace($RequestedInstallDir)) {
    return $RequestedInstallDir
  }

  $localAppData = [Environment]::GetFolderPath('LocalApplicationData')
  if ([string]::IsNullOrWhiteSpace($localAppData)) {
    throw 'LOCALAPPDATA is not available. Set GOS_HOME to a writable install directory.'
  }

  return (Join-Path (Join-Path $localAppData 'Programs') 'gos')
}

function New-TempDir {
  $path = Join-Path ([IO.Path]::GetTempPath()) ("gos-" + [Guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $path -Force | Out-Null
  return $path
}

# HTTPS only, even across redirects, like curl --proto-redir in install.sh:
# Windows PowerShell's Invoke-WebRequest follows a redirect to plain HTTP.
function Open-HttpsResponse {
  param([Uri]$Uri)

  # People behind a proxy set it for this cmdlet in $PSDefaultParameterValues.
  # A local function with its name makes PowerShell apply those defaults here.
  function Invoke-WebRequest {
    [CmdletBinding()]
    param([Uri]$Proxy, [PSCredential]$ProxyCredential, [switch]$ProxyUseDefaultCredentials)
    if (-not $Proxy) { return }
    $webProxy = New-Object Net.WebProxy $Proxy
    if ($ProxyCredential) { $webProxy.Credentials = $ProxyCredential.GetNetworkCredential() }
    elseif ($ProxyUseDefaultCredentials) { $webProxy.UseDefaultCredentials = $true }
    return $webProxy
  }
  $proxy = Invoke-WebRequest

  for ($redirects = 0; $redirects -le 5; $redirects++) {
    if ($Uri.Scheme -ne 'https') { throw "Refusing a non-HTTPS download from $($Uri.Scheme)://$($Uri.Host)" }
    $request = [Net.WebRequest]::Create($Uri)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 60000
    if ($proxy) { $request.Proxy = $proxy }
    $response = $request.GetResponse()
    $status = [int]$response.StatusCode
    if ($status -lt 300) { return $response }
    $location = $response.Headers['Location']
    $response.Close()
    if (-not $location) { throw "HTTP $status without a Location header" }
    $Uri = New-Object Uri $Uri, $location
  }
  throw 'Too many redirects'
}

function Invoke-Download {
  param(
    [string]$Uri,
    [string]$OutFile
  )

  # Enforce a TLS 1.2 floor without downgrading runtimes that support TLS 1.3
  # (the Tls13 enum value is missing on older .NET Framework builds).
  $protocols = [Net.SecurityProtocolType]::Tls12
  try {
    $protocols = $protocols -bor [Net.SecurityProtocolType]::Tls13
  } catch {
    Write-Verbose 'TLS 1.3 is not available on this runtime; keeping the TLS 1.2 floor.'
  }
  [Net.ServicePointManager]::SecurityProtocol = $protocols
  # Bounded and retried like install.sh's curl invocation: without a timeout a
  # stalled connection blocks the installer indefinitely.
  $attempt = 0
  while ($true) {
    $attempt++
    try {
      $response = Open-HttpsResponse -Uri $Uri
      try {
        $file = [IO.File]::Create($OutFile)
        try {
          $response.GetResponseStream().CopyTo($file)
          # .NET Framework ends a cut transfer without an error.
          if ($response.ContentLength -ge 0 -and $file.Length -ne $response.ContentLength) { throw 'Incomplete download' }
        } finally { $file.Dispose() }
      } finally { $response.Close() }
      return
    } catch {
      if ($attempt -ge 3) {
        throw "Could not download $Uri after $attempt attempts: $($_.Exception.Message)"
      }
      Write-Warning "Download attempt $attempt failed ($($_.Exception.Message)); retrying."
      Start-Sleep -Seconds 2
    }
  }
}

# Git for Windows' bash, never the WSL launcher: on a machine with WSL
# enabled, C:\Windows\System32\bash.exe is the first bash.exe on PATH and it
# cannot run a Windows path, so gos.cmd probes the Git install locations
# first and skips System32. Mirror that here so the post-install warning is
# accurate on exactly those machines.
function Find-GitBash {
  # Join-Path throws on a null root under ErrorActionPreference=Stop. Some
  # valid systems omit one of these variables (notably ProgramFiles(x86) on
  # 32-bit Windows), so only construct candidates for roots that exist.
  $candidates = @()
  if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
    $candidates += (Join-Path $env:ProgramFiles 'Git\bin\bash.exe')
  }
  if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
    $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\bin\bash.exe')
  }
  if (-not [string]::IsNullOrWhiteSpace($env:LocalAppData)) {
    $candidates += (Join-Path $env:LocalAppData 'Programs\Git\bin\bash.exe')
  }
  foreach ($candidate in $candidates) {
    if ($candidate -and (Test-Path -LiteralPath $candidate)) {
      return $candidate
    }
  }
  $onPath = Get-Command bash.exe -All -ErrorAction SilentlyContinue
  foreach ($command in @($onPath)) {
    if ($command -and $command.Source -and ($command.Source -notmatch '\\System32\\')) {
      return $command.Source
    }
  }
  return $null
}

# Match the shell installers exactly; misspelled/case-variant policies must
# never silently turn a requested integrity check into an unverified install.
function Get-ChecksumPolicy {
  $policy = [string]$env:GOS_REQUIRE_CHECKSUM
  if (@('', '1', 'feed') -cnotcontains $policy) {
    throw "GOS_REQUIRE_CHECKSUM must be unset, '1', or 'feed'."
  }
  return $policy
}

function Assert-Sha256 {
  param(
    [string]$Path,
    [string]$ExpectedSha256
  )

  $policy = Get-ChecksumPolicy
  if ([string]::IsNullOrWhiteSpace($ExpectedSha256) -or $ExpectedSha256 -eq 'UPDATE_ON_RELEASE') {
    # Same policy knob as install.sh and gos: GOS_REQUIRE_CHECKSUM=1 (or feed)
    # refuses to install anything that cannot be verified.
    if ($policy -eq '1' -or $policy -eq 'feed') {
      throw 'GOS_REQUIRE_CHECKSUM is set but no checksum is available for this package: use the GitHub release install.ps1 asset, or pass -ExpectedSha256 with -PackagePath.'
    }
    Write-Warning 'No release checksum configured, skipping integrity check.'
    Write-Warning 'For a verified install use the GitHub release install.ps1 asset, or pass -ExpectedSha256 when installing from -PackagePath.'
    return
  }

  $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
  $expected = $ExpectedSha256.ToLowerInvariant()
  if ($actual -ne $expected) {
    throw "Checksum mismatch for downloaded Windows package. Expected $expected but got $actual."
  }

  Write-Info 'Checksum verified.'
}

function Get-AttestationPolicy {
  $policy = [string]$env:GOS_REQUIRE_ATTESTATION
  if (@('', '0', '1') -cnotcontains $policy) {
    throw "GOS_REQUIRE_ATTESTATION must be unset, '0', or '1'."
  }
  return $policy
}

# Prove that the release workflow built the package. The outcomes and error
# markers match _gos_verify_release_attestation in gos.sh.
function Assert-Attestation {
  param([string]$Path)

  $detail = 'gh CLI not installed'
  $state = 'unavailable'
  $gh = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -ne $gh) {
    Write-Info 'Verifying the release attestation...'
    $savedGhHost = $env:GH_HOST
    $savedExitCode = Get-Variable LASTEXITCODE -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    # A gh that cannot start leaves $LASTEXITCODE untouched.
    $global:LASTEXITCODE = -1
    try {
      $env:GH_HOST = 'github.com'
      $records = @(& {
          # Windows PowerShell turns redirected native stderr into a terminating error under Stop.
          $ErrorActionPreference = 'Continue'
          $PSNativeCommandUseErrorActionPreference = $false
          $null | & $gh.Source attestation verify --repo $GosRepo --signer-workflow $GosSignerWorkflow --deny-self-hosted-runners '--' $Path 2>&1
        })
      $exitCode = $LASTEXITCODE
    } catch {
      $records = @($_)
      $exitCode = -1
    } finally {
      $env:GH_HOST = $savedGhHost
      $global:LASTEXITCODE = $savedExitCode
    }
    if ($exitCode -eq 0) {
      Write-Info "Attestation verified ($GosSignerWorkflow)."
      return
    }

    # A blank stderr line stringifies to its exception type, so read the message.
    $lines = @($records | ForEach-Object {
        if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
      } | ForEach-Object { $_ -split '[\r\n]+' } | Where-Object { $_ })
    $detail = if ($lines.Count) { $lines[-1] } else { 'gh could not verify' }
    $diagnostic = ($lines -join "`n").ToLowerInvariant()
    # Failure markers win, and any unknown output fails closed.
    $failedMarkers = @('verifying with issuer', 'http 404', 'no attestations', 'verification failed', 'certificate identity', 'sigstore verifier')
    $unavailableMarkers = @(
      'unknown command "attestation"', 'unknown command "verify" for "gh attestation"', 'unknown flag: --',
      'gh auth login', 'http 401',
      'error connecting to', 'proxyconnect', 'dial tcp', 'no such host', 'connection reset',
      'i/o timeout', 'context deadline exceeded', 'client.timeout', 'tls: ', 'x509: ',
      'read tcp', '": eof', '": unexpected eof', 'rate limit exceeded'
    )
    $isUnavailable = $diagnostic -match 'http 5[0-9]{2}' -or @($unavailableMarkers | Where-Object { $diagnostic.Contains($_) }).Count
    if (@($failedMarkers | Where-Object { $diagnostic.Contains($_) }).Count -or -not $isUnavailable) {
      $state = 'failed'
    }
  }

  if ($state -eq 'failed') {
    $nextStep = ''
    if ($detail -match 'sigstore verifier|trusted root|verifier is not available') {
      $nextStep = " gh could not load Sigstore's trust root, so it checked nothing. Update gh, or allow access to tuf-repo-cdn.sigstore.dev and tuf-repo.github.com, then retry."
    }
    throw "Release attestation verification failed ($detail). Aborting.$nextStep"
  }
  if ((Get-AttestationPolicy) -eq '1') {
    throw "GOS_REQUIRE_ATTESTATION=1 but the release attestation could not be verified ($detail). Aborting."
  }
  Write-Warning "Release attestation not verified ($detail)."
}

# Tell running processes (Explorer in particular) that the environment
# changed, so new terminals pick up the PATH edit without a re-login.
function Send-EnvironmentChange {
  try {
    $signature = '[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);'
    $type = Add-Type -MemberDefinition $signature -Name 'GosEnvBroadcast' -Namespace 'GosInstaller' -PassThru
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST (0xffff), WM_SETTINGCHANGE (0x1A), SMTO_ABORTIFHUNG (0x2)
    [void]$type::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
  } catch {
    Write-Verbose 'Could not broadcast the environment change; open a new terminal to pick it up.'
  }
}

function Open-UserEnvironmentKey {
  return [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
}

function Add-UserPath {
  param([string]$Directory)

  # Read and write through the registry API: [Environment]::SetEnvironmentVariable
  # can flatten a REG_EXPAND_SZ user Path to REG_SZ, breaking %VAR% entries.
  $envKey = Open-UserEnvironmentKey
  if ($null -eq $envKey) {
    throw 'Unable to open the HKCU\Environment registry key.'
  }

  $normalizedDirectory = $Directory.TrimEnd('\')
  $pathChanged = $false
  try {
    $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
    $currentPath = ''
    if (@($envKey.GetValueNames()) -contains 'Path') {
      $currentPath = [string]$envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      $kind = $envKey.GetValueKind('Path')
    }

    if ([string]::IsNullOrWhiteSpace($currentPath)) {
      $entries = @()
    } else {
      $entries = @($currentPath -split ';')
    }

    $alreadyPresent = $false
    foreach ($entry in $entries) {
      $expanded = [Environment]::ExpandEnvironmentVariables($entry)
      if ($entry.TrimEnd('\') -ieq $normalizedDirectory -or $expanded.TrimEnd('\') -ieq $normalizedDirectory) {
        $alreadyPresent = $true
      }
    }

    if (-not $alreadyPresent) {
      $entries += $Directory
      $envKey.SetValue('Path', ($entries -join ';'), $kind)
      $pathChanged = $true
    }
  } finally {
    $envKey.Close()
  }

  if ($pathChanged) { Send-EnvironmentChange }

  # A terminal can predate the registry edit. Refresh it even when no registry
  # write is needed, and compare expanded entries just as above.
  if (($env:Path -split ';' | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') }) -notcontains $normalizedDirectory) {
    $env:Path = if ([string]::IsNullOrEmpty($env:Path)) { $Directory } else { "$env:Path;$Directory" }
  }

  return $pathChanged
}

# A receipt records only a fixed allowlist, never arbitrary paths from a file.
# Older packages predate receipts; recognize their three gos files, but leave
# their LICENSE alone because ownership of that generic filename is unknown.
function Get-GosOwnedFiles {
  param([string]$Directory)

  $item = Get-Item -LiteralPath $Directory -Force
  if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Refusing an unowned or linked gos directory: $Directory"
  }
  $required = @('gos.sh', 'gos.cmd', 'uninstall.ps1')
  $receiptName = '.gos-owned-files'
  $receiptPath = Join-Path $Directory $receiptName
  $receipt = Get-Item -LiteralPath $receiptPath -Force -ErrorAction SilentlyContinue
  if ($null -ne $receipt) {
    if ($receipt.PSIsContainer -or ($receipt.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Invalid gos ownership receipt: $receiptPath"
    }
    $lines = @(Get-Content -LiteralPath $receiptPath)
    if ($lines.Count -lt 4 -or $lines[0] -cne 'gos-windows-install-v1') {
      throw "Invalid gos ownership receipt: $receiptPath"
    }
    $files = @($lines | Select-Object -Skip 1)
    if (@($files | Sort-Object -Unique).Count -ne $files.Count) {
      throw "Invalid gos ownership receipt: $receiptPath"
    }
    foreach ($file in $files) {
      if (@('gos.sh', 'gos.cmd', 'uninstall.ps1', 'LICENSE') -cnotcontains $file) {
        throw "Invalid gos ownership receipt: $receiptPath"
      }
    }
    foreach ($file in $required) {
      if ($files -cnotcontains $file) { throw "Invalid gos ownership receipt: $receiptPath" }
    }
    $files += $receiptName
  } else {
    foreach ($file in $required) {
      $path = Join-Path $Directory $file
      $entry = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
      if ($null -eq $entry -or $entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing an unowned gos directory: $Directory"
      }
    }
    if (-not (Select-String -LiteralPath (Join-Path $Directory 'gos.sh') -Pattern '^GOS_VERSION="[0-9]' -Quiet) -or
        -not (Select-String -LiteralPath (Join-Path $Directory 'gos.cmd') -SimpleMatch '%~dp0gos.sh' -Quiet) -or
        -not (Select-String -LiteralPath (Join-Path $Directory 'uninstall.ps1') -Pattern '^function Remove-UserPath' -Quiet)) {
      throw "Refusing an unowned gos directory: $Directory"
    }
    $files = $required
  }
  # A missing owned file is repairable/removable, but never recurse into an
  # unexpected directory or follow a link occupying an owned filename.
  foreach ($file in $files) {
    $entry = Get-Item -LiteralPath (Join-Path $Directory $file) -Force -ErrorAction SilentlyContinue
    if ($null -ne $entry -and ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
      throw "Refusing a linked or non-file gos entry: $file"
    }
  }
  return $files
}

function Install-Payload {
  param(
    [string]$PayloadDir,
    [string]$TargetDir
  )

  $requiredFiles = @('gos.sh', 'gos.cmd', 'uninstall.ps1')
  foreach ($file in $requiredFiles) {
    $source = Join-Path $PayloadDir $file
    $entry = Get-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
    if ($null -eq $entry -or $entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Windows package is missing a regular $file."
    }
  }

  $targetExisted = Test-Path -LiteralPath $TargetDir
  $ownedFiles = @()
  if ($targetExisted) {
    $target = Get-Item -LiteralPath $TargetDir -Force
    if (-not $target.PSIsContainer -or ($target.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Refusing an unowned or linked gos directory: $TargetDir"
    }
    foreach ($file in @('gos.sh', 'gos.cmd', 'uninstall.ps1', '.gos-owned-files')) {
      if ($null -ne (Get-Item -LiteralPath (Join-Path $TargetDir $file) -Force -ErrorAction SilentlyContinue)) {
        $ownedFiles = @(Get-GosOwnedFiles -Directory $TargetDir)
        break
      }
    }
  }

  $filesToCopy = @($requiredFiles)
  $newOwnedFiles = @($requiredFiles)
  $licensePath = Join-Path $PayloadDir 'LICENSE'
  $targetLicense = Get-Item -LiteralPath (Join-Path $TargetDir 'LICENSE') -Force -ErrorAction SilentlyContinue
  # Never claim/overwrite an unrelated LICENSE in a shared or legacy directory.
  if ($ownedFiles -contains 'LICENSE') { $newOwnedFiles += 'LICENSE' }
  if ((Test-Path -LiteralPath $licensePath -PathType Leaf) -and
      ($null -eq $targetLicense -or $ownedFiles -contains 'LICENSE')) {
    $filesToCopy += 'LICENSE'
    if ($newOwnedFiles -notcontains 'LICENSE') { $newOwnedFiles += 'LICENSE' }
  }

  # Stage on the destination filesystem so publication/restoration use renames.
  # The receipt is published last. Retain recovery copies if restoration fails.
  $parent = Split-Path -Parent $TargetDir
  New-Item -ItemType Directory -Path $parent -Force | Out-Null
  $transactionDir = Join-Path $parent ('.gos-install-' + [Guid]::NewGuid().ToString('N'))
  $incomingDir = Join-Path $transactionDir 'incoming'
  $backupDir = Join-Path $transactionDir 'backup'
  $activationStarted = $false
  $keepRecovery = $false
  $originalFiles = @()
  $publishFiles = @($filesToCopy) + @('.gos-owned-files')
  try {
    New-Item -ItemType Directory -Path $incomingDir, $backupDir -Force | Out-Null
    foreach ($file in $filesToCopy) {
      Copy-Item -LiteralPath (Join-Path $PayloadDir $file) -Destination (Join-Path $incomingDir $file)
    }
    @('gos-windows-install-v1') + $newOwnedFiles | Set-Content -LiteralPath (Join-Path $incomingDir '.gos-owned-files') -Encoding ASCII
    foreach ($file in $publishFiles) {
      if (Test-Path -LiteralPath (Join-Path $TargetDir $file)) { $originalFiles += $file }
    }
    New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    $activationStarted = $true
    foreach ($file in $publishFiles) {
      $destination = Join-Path $TargetDir $file
      if ($originalFiles -contains $file) {
        Move-Item -LiteralPath $destination -Destination (Join-Path $backupDir $file)
      }
      Move-Item -LiteralPath (Join-Path $incomingDir $file) -Destination $destination
    }
  } catch {
    $installError = $_
    if ($activationStarted) {
      $restoreErrors = @()
      foreach ($file in $publishFiles) {
        $destination = Join-Path $TargetDir $file
        $backup = Join-Path $backupDir $file
        try {
          if (Test-Path -LiteralPath $backup) {
            # No recursive deletion, including if a foreign directory appeared.
            $entry = Get-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
            if ($null -ne $entry) {
              if ($entry.PSIsContainer) { throw "Cannot restore over directory $destination" }
              Remove-Item -LiteralPath $destination -Force
            }
            Move-Item -LiteralPath $backup -Destination $destination
          } elseif ($originalFiles -notcontains $file) {
            $entry = Get-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
            if ($null -ne $entry) {
              if ($entry.PSIsContainer) { throw "Cannot remove unexpected directory $destination" }
              Remove-Item -LiteralPath $destination -Force
            }
          }
        } catch {
          $restoreErrors += $_.Exception.Message
        }
      }
      if ($restoreErrors.Count) {
        $keepRecovery = $true
        throw "Installation failed: $($installError.Exception.Message). Recovery files retained at ${transactionDir}: $($restoreErrors -join '; ')"
      }
    }
    throw $installError
  } finally {
    if (-not $keepRecovery -and (Test-Path -LiteralPath $transactionDir)) {
      try { Remove-Item -LiteralPath $transactionDir -Recurse -Force } catch {
        Write-Warning "Could not remove transaction files at ${transactionDir}: $($_.Exception.Message)"
      }
    }
    if (-not $targetExisted -and (Test-Path -LiteralPath $TargetDir) -and
        @(Get-ChildItem -LiteralPath $TargetDir -Force).Count -eq 0) {
      try { [IO.Directory]::Delete($TargetDir) } catch {
        Write-Warning "Could not remove empty install directory ${TargetDir}: $($_.Exception.Message)"
      }
    }
  }
}

function Get-PayloadFromRelease {
  param(
    [string]$TempDir,
    [string]$StageDir
  )

  $zipPath = Join-Path $TempDir 'gos-windows.zip'
  $zipUrl = "https://github.com/$GosRepo/releases/download/$GosReleaseTag/gos-windows.zip"

  Write-Info 'Downloading gos for Windows...'
  Invoke-Download -Uri $zipUrl -OutFile $zipPath
  Assert-Sha256 -Path $zipPath -ExpectedSha256 $GosExpectedZipSha256
  Assert-Attestation -Path $zipPath
  Expand-Archive -LiteralPath $zipPath -DestinationPath $StageDir -Force

  $payloadDir = Join-Path $StageDir 'gos'
  if (Test-Path -LiteralPath (Join-Path $payloadDir 'gos.sh') -PathType Leaf) {
    return $payloadDir
  }

  return $StageDir
}

function Get-PayloadFromLocalPackage {
  param(
    [string]$LocalPackagePath,
    [string]$ExpectedPackageSha256,
    [string]$TempDir,
    [string]$StageDir
  )

  $resolvedPackagePath = (Resolve-Path -LiteralPath $LocalPackagePath).Path
  # Hash and extract the same private copy: the caller may replace or edit the
  # original archive at any time. The entrypoint's finally removes this copy
  # along with staging on success, checksum rejection, or a failed copy.
  $snapshotPath = Join-Path $TempDir 'gos-windows.zip'
  Copy-Item -LiteralPath $resolvedPackagePath -Destination $snapshotPath
  Assert-Sha256 -Path $snapshotPath -ExpectedSha256 $ExpectedPackageSha256
  # A local package can be an unattested development build.
  if ((Get-AttestationPolicy) -eq '1') { Assert-Attestation -Path $snapshotPath }
  Expand-Archive -LiteralPath $snapshotPath -DestinationPath $StageDir -Force

  $payloadDir = Join-Path $StageDir 'gos'
  if (Test-Path -LiteralPath (Join-Path $payloadDir 'gos.sh') -PathType Leaf) {
    return $payloadDir
  }

  return $StageDir
}

function Get-PayloadFromMain {
  param([string]$StageDir)

  if ((Get-ChecksumPolicy) -ne '') {
    throw 'GOS_REQUIRE_CHECKSUM is set but main has no release-pinned checksum. Use the GitHub release install.ps1 asset, or pass -ExpectedSha256 with -PackagePath.'
  }

  if ((Get-AttestationPolicy) -eq '1') {
    throw 'GOS_REQUIRE_ATTESTATION=1 but main has no release attestation. Use the GitHub release install.ps1 asset.'
  }

  Write-Warning 'Installing from main without a release-pinned checksum. Use this only for development testing.'
  New-Item -ItemType Directory -Path $StageDir -Force | Out-Null

  $baseUrl = "https://raw.githubusercontent.com/$GosRepo/main"
  Invoke-Download -Uri "$baseUrl/gos.sh" -OutFile (Join-Path $StageDir 'gos.sh')
  Invoke-Download -Uri "$baseUrl/packaging/windows/gos.cmd" -OutFile (Join-Path $StageDir 'gos.cmd')
  Invoke-Download -Uri "$baseUrl/packaging/windows/uninstall.ps1" -OutFile (Join-Path $StageDir 'uninstall.ps1')

  return $StageDir
}

# Validate before creating temporary directories or accessing any payload.
[void](Get-ChecksumPolicy)
[void](Get-AttestationPolicy)
$installProvider = $null
$installDrive = $null
$resolvedInstallDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath((Resolve-InstallDir -RequestedInstallDir $InstallDir), [ref]$installProvider, [ref]$installDrive)
if ($installProvider.Name -ne 'FileSystem') { throw 'InstallDir must be a filesystem directory.' }
if ($resolvedInstallDir.Length -gt [IO.Path]::GetPathRoot($resolvedInstallDir).Length) {
  $resolvedInstallDir = $resolvedInstallDir.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
}
$tempDir = New-TempDir
$stageDir = Join-Path $tempDir 'stage'

try {
  if (-not [string]::IsNullOrWhiteSpace($PackagePath)) {
    $payloadDir = Get-PayloadFromLocalPackage -LocalPackagePath $PackagePath -ExpectedPackageSha256 $ExpectedSha256 -TempDir $tempDir -StageDir $stageDir
  } elseif ($GosReleaseTag -ne 'UPDATE_ON_RELEASE') {
    $payloadDir = Get-PayloadFromRelease -TempDir $tempDir -StageDir $stageDir
  } else {
    $payloadDir = Get-PayloadFromMain -StageDir $stageDir
  }

  Install-Payload -PayloadDir $payloadDir -TargetDir $resolvedInstallDir

  if (-not $NoPath) {
    $pathChanged = Add-UserPath -Directory $resolvedInstallDir
  } else {
    $pathChanged = $false
  }

  Write-Info "gos installed to $resolvedInstallDir"
  if ($pathChanged) {
    Write-Info 'Added gos to your user PATH. Open a new terminal before running gos.'
  }

  if (-not (Find-GitBash)) {
    Write-Warning 'Git Bash was not found on PATH. Install Git for Windows or use WSL before running gos.'
  }

  Write-Info "Run 'gos help' to get started."
} finally {
  if (Test-Path -LiteralPath $tempDir) {
    Remove-Item -LiteralPath $tempDir -Recurse -Force
  }
}
