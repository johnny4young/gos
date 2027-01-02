$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

function Fail {
  param([string]$Message)
  Write-Error "not ok - $Message"
  exit 1
}

function Pass {
  param([string]$Message)
  Write-Host "ok - $Message"
}

function Assert-File {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    Fail "missing file $Path"
  }
}

function Import-InstallerFunction {
  param([string]$Path, [string[]]$Names)
  $tokens = $null
  $parseErrors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
  if (@($parseErrors).Count -ne 0) { Fail "could not parse $Path" }
  $blocks = @()
  foreach ($fnName in $Names) {
    $node = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true)
    if ($null -eq $node) { Fail "could not load $fnName from $Path" }
    $blocks += [scriptblock]::Create($node.Extent.Text)
  }
  return $blocks
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("gos-install-ps1-" + [Guid]::NewGuid().ToString('N'))
$payloadRoot = Join-Path $tmpRoot 'payload'
$payloadDir = Join-Path $payloadRoot 'gos'
$installDir = Join-Path $tmpRoot 'install with spaces\gos'
$zipPath = Join-Path $tmpRoot 'gos-windows.zip'
$isWindowsHost = [Environment]::OSVersion.Platform -eq 'Win32NT'
$savedEnv = @{}
foreach ($name in @('GOS_HOME', 'GOS_REQUIRE_CHECKSUM', 'GOS_REQUIRE_ATTESTATION', 'GH_HOST', 'GOS_WINDOWS_PACKAGE_PATH', 'GOS_WINDOWS_PACKAGE_SHA256')) {
  $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
  [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}

try {
  New-Item -ItemType Directory -Path $payloadDir -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $repoRoot 'gos.sh') -Destination (Join-Path $payloadDir 'gos.sh') -Force
  Copy-Item -LiteralPath (Join-Path $repoRoot 'packaging/windows/gos.cmd') -Destination (Join-Path $payloadDir 'gos.cmd') -Force
  Copy-Item -LiteralPath (Join-Path $repoRoot 'packaging/windows/uninstall.ps1') -Destination (Join-Path $payloadDir 'uninstall.ps1') -Force
  Copy-Item -LiteralPath (Join-Path $repoRoot 'LICENSE') -Destination (Join-Path $payloadDir 'LICENSE') -Force
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [System.IO.Compression.ZipFile]::CreateFromDirectory($payloadRoot, $zipPath)

  $zipSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
  $installer = Join-Path $repoRoot 'install.ps1'

  # Exercise the real finder without running the installer or depending on
  # this runner's Git/WSL layout. In particular, 32-bit Windows has no x86 root.
  foreach ($finderSource in @($installer, (Join-Path $repoRoot 'packaging/chocolatey/tools/chocolateyInstall.ps1'))) {
    & {
      $tokens = $null
      $parseErrors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($finderSource, [ref]$tokens, [ref]$parseErrors)
      $finder = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Find-GitBash' }, $true)
      if (@($parseErrors).Count -ne 0 -or $null -eq $finder) { Fail "could not load Find-GitBash from $finderSource" }
      . ([scriptblock]::Create($finder.Extent.Text))
      $roots = @('ProgramFiles', 'ProgramFiles(x86)', 'LocalAppData')
      $saved = @{}
      foreach ($root in $roots) { $saved[$root] = [Environment]::GetEnvironmentVariable($root, 'Process') }
      $commandsOnPath = @()
      function Get-Command {
        param($Name, [switch]$All, $ErrorAction)
        return $commandsOnPath
      }
      try {
        foreach ($root in $roots) { [Environment]::SetEnvironmentVariable($root, $null, 'Process') }
        if ($null -ne (Find-GitBash)) { Fail 'empty roots and PATH must return no Git Bash' }
        foreach ($root in $roots) {
          $candidateRoot = Join-Path $tmpRoot $root
          $relative = if ($root -eq 'LocalAppData') { 'Programs\Git\bin\bash.exe' } else { 'Git\bin\bash.exe' }
          $candidate = Join-Path $candidateRoot $relative
          New-Item -ItemType Directory -Path (Split-Path -Parent $candidate) -Force | Out-Null
          New-Item -ItemType File -Path $candidate -Force | Out-Null
          [Environment]::SetEnvironmentVariable($root, $candidateRoot, 'Process')
          if ((Find-GitBash) -ne $candidate) { Fail "Git Bash not found with only $root set" }
          [Environment]::SetEnvironmentVariable($root, $null, 'Process')
        }
        $commandsOnPath = @([pscustomobject]@{ Source = 'C:\Windows\System32\bash.exe' })
        if ($null -ne (Find-GitBash)) { Fail 'WSL launcher must not be accepted as Git Bash' }
        $commandsOnPath += [pscustomobject]@{ Source = 'D:\CustomGit\bin\bash.exe' }
        if ((Find-GitBash) -ne 'D:\CustomGit\bin\bash.exe') { Fail 'custom Git Bash PATH fallback was not found' }
        Pass 'Git Bash finder handles absent roots, each install location, and WSL PATH entries'
      } finally {
        foreach ($root in $roots) { [Environment]::SetEnvironmentVariable($root, $saved[$root], 'Process') }
      }
    }

  }

  # Run the actual entrypoint, not just the hash helper. Mock all network
  # access so a policy regression fails hermetically instead of downloading.
  & {
    $network = @{ Calls = 0 }
    function Invoke-WebRequest {
      $network.Calls++
      throw 'Unexpected network access in offline installer tests'
    }
    function Invoke-OfflineHttpRequest {
      param([Uri]$Uri, [string]$OutFile, [int]$TimeoutSec)
      $network.Calls++
      throw 'Unexpected network access in offline installer tests'
    }
    Set-Alias Invoke-HttpRequest Invoke-OfflineHttpRequest
    function Start-Sleep { param($Seconds) }
    function Assert-InstallerRejected {
      param([string]$Policy, [string]$Package, [string]$Digest, [string]$ExpectedError)
      $env:GOS_REQUIRE_CHECKSUM = $Policy
      $target = Join-Path $tmpRoot 'rejected install'
      $caught = $null
      try {
        & $installer -InstallDir $target -NoPath -PackagePath $Package -ExpectedSha256 $Digest
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike "*$ExpectedError*") {
        Fail "expected rejection '$ExpectedError' for policy '$Policy', got '$caught'"
      }
      if (Test-Path -LiteralPath $target) { Fail 'rejected installer created the destination' }
      if ($network.Calls -ne 0) { Fail 'rejected installer attempted a network request' }
    }
    try {
      foreach ($policy in @('1', 'feed')) {
        Assert-InstallerRejected $policy $zipPath '' 'no checksum is available'
        Assert-InstallerRejected $policy $zipPath 'UPDATE_ON_RELEASE' 'no checksum is available'
        Assert-InstallerRejected $policy '' '' 'main has no release-pinned checksum'
        Assert-InstallerRejected $policy $zipPath ('0' * 64) 'Checksum mismatch'
        $env:GOS_REQUIRE_CHECKSUM = $policy
        $verifiedDir = Join-Path $tmpRoot "verified-$policy"
        & $installer -InstallDir $verifiedDir -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256
        Assert-File (Join-Path $verifiedDir 'gos.sh')
        Remove-Item -LiteralPath $verifiedDir -Recurse -Force
        Pass "checksum policy $policy rejects missing/mismatched hashes and main, accepts a verified local package"
      }
      foreach ($policy in @('true', '0', 'FEED', ' feed', ' ')) {
        Assert-InstallerRejected $policy $zipPath '' 'must be unset'
        Assert-InstallerRejected $policy $zipPath $zipSha256 'must be unset'
        Assert-InstallerRejected $policy '' '' 'must be unset'
      }
      $env:GOS_REQUIRE_CHECKSUM = $null
      Assert-InstallerRejected '' $zipPath ('0' * 64) 'Checksum mismatch'
      $unverifiedDir = Join-Path $tmpRoot 'unverified-local'
      & $installer -InstallDir $unverifiedDir -NoPath -PackagePath $zipPath -ExpectedSha256 ''
      Assert-File (Join-Path $unverifiedDir 'gos.sh')
      Remove-Item -LiteralPath $unverifiedDir -Recurse -Force
      Pass 'invalid checksum policies fail closed, while an unset policy permits a local unverified package'
    } finally {
      Remove-Item -LiteralPath Alias:Invoke-HttpRequest -ErrorAction SilentlyContinue
    }
  }

  # Run the release path end to end with a mocked download and a fake gh, off
  # any real gh this machine ships.
  & {
    $pinned = Join-Path $tmpRoot 'install-pinned.ps1'
    $pinnedSource = [IO.File]::ReadAllText($installer)
    $pinnedSource = [regex]::Replace($pinnedSource, "(?m)^\`$GosReleaseTag = '[^']*'", "`$GosReleaseTag = 'v9.9.9'")
    $badPinnedSource = [regex]::Replace($pinnedSource, "(?m)^\`$GosExpectedZipSha256 = '[^']*'", "`$GosExpectedZipSha256 = '$('0' * 64)'")
    $pinnedSource = [regex]::Replace($pinnedSource, "(?m)^\`$GosExpectedZipSha256 = '[^']*'", "`$GosExpectedZipSha256 = '$zipSha256'")
    Set-Content -LiteralPath $pinned -Value $pinnedSource -Encoding ASCII
    $badPinned = Join-Path $tmpRoot 'install-pinned-bad.ps1'
    Set-Content -LiteralPath $badPinned -Value $badPinnedSource -Encoding ASCII

    # Names the installer does not use: its variables shadow ours inside the mock.
    $network = @{ Calls = 0; Package = $zipPath; Payload = $payloadDir }
    function Invoke-WebRequest {
      throw 'Unexpected Invoke-WebRequest call in mocked installer tests'
    }
    function Invoke-MockHttpRequest {
      param([Uri]$Uri, [string]$OutFile, [int]$TimeoutSec)
      $network.Calls++
      $leaf = $Uri.AbsoluteUri.Split('/')[-1]
      $source = if ($leaf -eq 'gos-windows.zip') { $network.Package } else { Join-Path $network.Payload $leaf }
      Copy-Item -LiteralPath $source -Destination $OutFile
      return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
    }
    Set-Alias Invoke-HttpRequest Invoke-MockHttpRequest

    $ghLog = Join-Path $tmpRoot 'gh.log'
    $ghOutputFile = Join-Path $tmpRoot 'gh-output.txt'
    $savedPath = [Environment]::GetEnvironmentVariable('PATH', 'Process')
    $separator = [string][IO.Path]::PathSeparator
    $noGhPath = @($savedPath.Split([IO.Path]::PathSeparator) | Where-Object {
        $directory = $_
        $directory -and -not (@('gh', 'gh.exe', 'gh.cmd', 'gh.bat', 'gh.com') | Where-Object { Test-Path -LiteralPath (Join-Path $directory $_) })
      }) -join $separator

    function New-FakeGh {
      param([string]$Directory)
      New-Item -ItemType Directory -Path $Directory -Force | Out-Null
      if ($isWindowsHost) {
        Set-Content -LiteralPath (Join-Path $Directory 'gh.cmd') -Encoding ASCII -Value @(
          '@echo off'
          '>>"%GOS_TEST_GH_LOG%" echo GH_HOST=%GH_HOST% %*'
          'type "%GOS_TEST_GH_OUTPUT%" 1>&2'
          'exit /b %GOS_TEST_GH_EXIT%'
        )
      } else {
        $path = Join-Path $Directory 'gh'
        $lines = @(
          '#!/bin/sh'
          'printf ''GH_HOST=%s %s\n'' "${GH_HOST-}" "$*" >>"$GOS_TEST_GH_LOG"'
          'PATH=/usr/bin:/bin'
          'cat "$GOS_TEST_GH_OUTPUT" >&2'
          'exit "$GOS_TEST_GH_EXIT"'
        )
        [IO.File]::WriteAllText($path, ($lines -join "`n") + "`n")
        & /bin/chmod +x $path
      }
    }
    $ghDir = Join-Path $tmpRoot 'fake gh'
    $secondGhDir = Join-Path $tmpRoot 'second gh'
    New-FakeGh $ghDir
    New-FakeGh $secondGhDir
    $ghPath = $ghDir + $separator + $noGhPath
    $expectedGhCall = '^GH_HOST=github\.com attestation verify --repo johnny4young/gos --signer-workflow johnny4young/gos/\.github/workflows/release\.yml --deny-self-hosted-runners "?--"? .*gos-windows\.zip"?\s*$'

    # Runs one installer and reports what it printed, threw and installed.
    function Invoke-AttestedInstall {
      param(
        [string]$Script = $pinned, [string]$Policy, [string]$SearchPath = $ghPath,
        [string]$GhOutput = '', [int]$GhExit = 0, [string]$Target = (Join-Path $tmpRoot 'attested install'),
        [hashtable]$Arguments = @{}
      )
      Set-Content -LiteralPath $ghLog -Value $null
      [IO.File]::WriteAllText($ghOutputFile, $GhOutput)
      $network.Calls = 0
      $env:GOS_TEST_GH_LOG = $ghLog
      $env:GOS_TEST_GH_OUTPUT = $ghOutputFile
      $env:GOS_TEST_GH_EXIT = [string]$GhExit
      [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', $(if ($Policy) { $Policy } else { $null }), 'Process')
      [Environment]::SetEnvironmentVariable('PATH', $SearchPath, 'Process')
      $caught = ''
      $lines = @()
      try {
        & $Script -InstallDir $Target -NoPath @Arguments *>&1 | ForEach-Object { $lines += "$_" }
      } catch {
        $caught = $_.Exception.Message
      } finally {
        [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      }
      $calls = @(Get-Content -LiteralPath $ghLog | Where-Object { $_ })
      $installed = Test-Path -LiteralPath (Join-Path $Target 'gos.sh')
      return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $caught; GhCalls = $calls; Installed = $installed; Target = $Target }
    }
    function Assert-AttestedInstall {
      param($Result, [string]$Name, [bool]$Installed, [int]$GhCalls, [string]$ErrorText = '', [string]$OutputText = '')
      if ($ErrorText) {
        if (-not $Result.Error.Contains($ErrorText)) { Fail "${Name}: expected error '$ErrorText', got '$($Result.Error)'" }
      } elseif ($Result.Error) { Fail "${Name}: unexpected error '$($Result.Error)'" }
      if ($Result.Installed -ne $Installed) { Fail "${Name}: installed=$($Result.Installed), expected $Installed" }
      if ($Result.GhCalls.Count -ne $GhCalls) { Fail "${Name}: gh ran $($Result.GhCalls.Count) times, expected ${GhCalls}" }
      if ($OutputText -and -not $Result.Output.Contains($OutputText)) { Fail "${Name}: missing '$OutputText' in: $($Result.Output)" }
      if (Test-Path -LiteralPath $Result.Target) { Remove-Item -LiteralPath $Result.Target -Recurse -Force }
    }

    $verifiedText = 'Attestation verified (johnny4young/gos/.github/workflows/release.yml).'
    $api = 'https://api.github.com/repos/johnny4young/gos/attestations/sha256:aaaa'
    try {
      foreach ($policy in @('', '0', '1')) {
        foreach ($callerHost in @($null, 'github.corp.example')) {
          $env:GH_HOST = $callerHost
          $global:LASTEXITCODE = 7
          $result = Invoke-AttestedInstall -Policy $policy
          if ($LASTEXITCODE -ne 7) { Fail 'the installer must restore LASTEXITCODE' }
          if ($result.GhCalls.Count -ne 1 -or $result.GhCalls[0] -notmatch $expectedGhCall) { Fail ("unexpected gh call: " + ($result.GhCalls -join "; ") + " error=" + $result.Error + " output=" + $result.Output) }
          Assert-AttestedInstall $result "verified, policy '$policy'" $true 1 -OutputText $verifiedText
          if ($env:GH_HOST -ne $callerHost -or (Test-Path Env:GH_HOST) -ne ($null -ne $callerHost)) { Fail 'the installer must restore GH_HOST' }
        }
      }
      $env:GH_HOST = $null
      $twoGhPath = $ghDir + $separator + $secondGhDir + $separator + $noGhPath
      Assert-AttestedInstall (Invoke-AttestedInstall -SearchPath $twoGhPath) 'two gh on PATH' $true 1 -OutputText "Verifying the release attestation...`n$verifiedText"
      Pass 'PowerShell installer verifies the build attestation with the pinned signer workflow'

      $failedModes = @{
        'not found'        = "`nError: HTTP 404: Not Found ($api)`n"
        'wrong signer'     = "`nError: verifying with issuer `"sigstore.dev`"`n"
        'crlf'             = "`r`nError: verifying with issuer `"sigstore.dev`"`r`n`r`n"
        'unknown'          = "Error: unexpected stuff from the rate service`n"
        'no trusted root'  = "error creating Sigstore verifier: no valid Sigstore verifiers could be initialized`n"
        'tuf blocked'      = "error creating Sigstore verifier: failed to create TUF client: proxyconnect tcp: dial tcp 127.0.0.1:9: connect: connection refused`n"
        'failure and network' = "Error: verifying with issuer `"sigstore.dev`"`ndial tcp 127.0.0.1:9`n"
      }
      foreach ($mode in $failedModes.Keys) {
        $lastLine = @($failedModes[$mode] -split "[\r\n]+" | Where-Object { $_ })[-1]
        Assert-AttestedInstall (Invoke-AttestedInstall -GhOutput $failedModes[$mode] -GhExit 1) "failed: $mode" $false 1 `
          -ErrorText "Release attestation verification failed ($lastLine). Aborting.$(if ($mode -in @('no trusted root', 'tuf blocked')) { ' gh could not load' })"
      }

      $previous = Join-Path $tmpRoot 'attested upgrade'
      Assert-File (Join-Path $payloadDir 'gos.sh')
      & $installer -InstallDir $previous -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256
      Add-Content -LiteralPath (Join-Path $previous 'gos.sh') -Value '# previous install'
      $before = (Get-FileHash -LiteralPath (Join-Path $previous 'gos.sh') -Algorithm SHA256).Hash
      $result = Invoke-AttestedInstall -GhOutput $failedModes['wrong signer'] -GhExit 1 -Target $previous
      if ((Get-FileHash -LiteralPath (Join-Path $previous 'gos.sh') -Algorithm SHA256).Hash -ne $before) { Fail 'a failed attestation changed the previous install' }
      Assert-AttestedInstall $result 'failed upgrade' $true 1 -ErrorText 'Release attestation verification failed'

      # A gh that cannot start leaves no exit code; an earlier success must not count.
      $brokenGhDir = Join-Path $tmpRoot 'broken gh'
      New-Item -ItemType Directory -Path $brokenGhDir -Force | Out-Null
      if ($isWindowsHost) {
        [IO.File]::WriteAllText((Join-Path $brokenGhDir 'gh.exe'), 'not an executable')
      } else {
        $brokenGh = Join-Path $brokenGhDir 'gh'
        [IO.File]::WriteAllText($brokenGh, "#!/nonexistent/gos-interp`n")
        & /bin/chmod +x $brokenGh
      }
      $brokenPath = $brokenGhDir + $separator + $noGhPath
      [Environment]::SetEnvironmentVariable('PATH', $brokenPath, 'Process')
      $resolvedGh = @(Get-Command gh -CommandType Application -ErrorAction SilentlyContinue)
      [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      if ($resolvedGh.Count -ne 1) { Fail 'the unlaunchable gh fixture must resolve as an application' }
      $global:LASTEXITCODE = 0
      Assert-AttestedInstall (Invoke-AttestedInstall -SearchPath $brokenPath) 'unlaunchable gh' $false 0 -ErrorText 'Release attestation verification failed'
      Pass 'PowerShell installer aborts on a failed attestation and keeps the previous install'

      $unavailableModes = @{
        'unauthenticated' = "To get started with GitHub CLI, please run:  gh auth login`n"
        'unsupported'     = "unknown command `"attestation`" for `"gh`"`n"
        'unknown flag'    = "unknown flag: --deny-self-hosted-runners`n"
        'network'         = "Error: Get `"$api`": proxyconnect tcp: dial tcp 127.0.0.1:9: connect: connection refused`n"
        'offline'         = "error connecting to api.github.com`ncheck your internet connection or https://githubstatus.com`n"
        'tls'             = "Error: Get `"$api`": tls: failed to verify certificate: x509: certificate signed by unknown authority`n"
        'reset'           = "Error: Get `"$api`": read tcp 10.0.0.2:50000->140.82.112.5:443: wsarecv: An existing connection was forcibly closed by the remote host.`n"
        'eof'             = "Error: Get `"$api`": EOF`n"
        'unexpected eof'  = "Error: Get `"$api`": unexpected EOF`n"
        'server error'    = "Error: HTTP 503: Service Unavailable ($api)`n"
        'missing'         = ''
      }
      foreach ($mode in $unavailableModes.Keys) {
        $arguments = @{ GhOutput = $unavailableModes[$mode]; GhExit = 1 }
        $ghCalls = 1
        $lastLine = @($unavailableModes[$mode] -split "[\r\n]+" | Where-Object { $_ }) | Select-Object -Last 1
        if ($mode -eq 'missing') {
          $arguments['SearchPath'] = $noGhPath
          $ghCalls = 0
          $lastLine = 'gh CLI not installed'
        }
        foreach ($policy in @('', '0')) {
          $global:LASTEXITCODE = 0
          Assert-AttestedInstall (Invoke-AttestedInstall -Policy $policy @arguments) "unavailable: $mode" $true $ghCalls `
            -OutputText "Release attestation not verified ($lastLine)."
          # A CI step that runs irm | iex ends with exit $LASTEXITCODE.
          if ($LASTEXITCODE -ne 0) { Fail "unavailable: $mode left exit code $LASTEXITCODE after installing" }
        }
        Assert-AttestedInstall (Invoke-AttestedInstall -Policy '1' @arguments) "required: $mode" $false $ghCalls `
          -ErrorText "GOS_REQUIRE_ATTESTATION=1 but the release attestation could not be verified ($lastLine). Aborting."
      }
      Pass 'PowerShell installer warns when the attestation is unavailable, and aborts when it is required'

      foreach ($policy in @('true', 'yes', ' 1', '1 ', ' ')) {
        $result = Invoke-AttestedInstall -Policy $policy
        if ($network.Calls -ne 0) { Fail 'an invalid attestation policy must fail before downloading' }
        Assert-AttestedInstall $result "invalid policy '$policy'" $false 0 -ErrorText "GOS_REQUIRE_ATTESTATION must be unset, '0', or '1'."
      }
      Assert-AttestedInstall (Invoke-AttestedInstall -Script $badPinned) 'checksum mismatch' $false 0 -ErrorText 'Checksum mismatch'

      foreach ($policy in @('', '0')) {
        $result = Invoke-AttestedInstall -Script $installer -Policy $policy
        if ($result.Output -match 'attestation') { Fail "main must not mention the attestation: $($result.Output)" }
        Assert-AttestedInstall $result "main, policy '$policy'" $true 0
      }
      $result = Invoke-AttestedInstall -Script $installer -Policy '1'
      if ($network.Calls -ne 0) { Fail 'main must refuse a required attestation before downloading' }
      Assert-AttestedInstall $result 'main, required' $false 0 -ErrorText 'main has no release attestation'

      $localPackage = @{ PackagePath = $zipPath; ExpectedSha256 = $zipSha256 }
      foreach ($policy in @('', '0')) {
        Assert-AttestedInstall (Invoke-AttestedInstall -Policy $policy -Arguments $localPackage -GhExit 1) "local package, policy '$policy'" $true 0
      }
      Assert-AttestedInstall (Invoke-AttestedInstall -Policy '1' -Arguments $localPackage) 'local package, required' $true 1 -OutputText $verifiedText
      Assert-AttestedInstall (Invoke-AttestedInstall -Policy '1' -Arguments $localPackage -GhOutput $failedModes['not found'] -GhExit 1) `
        'local package, required and failed' $false 1 -ErrorText 'Release attestation verification failed'
      Pass 'PowerShell installer applies the attestation policy to main and local packages'
    } finally {
      Remove-Item -LiteralPath Alias:Invoke-HttpRequest -ErrorAction SilentlyContinue
      [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      foreach ($name in @('GOS_REQUIRE_ATTESTATION', 'GH_HOST', 'GOS_TEST_GH_LOG', 'GOS_TEST_GH_OUTPUT', 'GOS_TEST_GH_EXIT')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
      }
    }
  }

  # Exercise the real Invoke-HttpRequest body against a loopback TcpListener:
  # verifies AllowAutoRedirect=$false, 200, 302, 308 WebException unwrapping,
  # missing/multiple Location headers, 404 rethrow, truncated-body cleanup, and
  # direct non-HTTPS rejection.
  & {
    foreach ($block in @(Import-InstallerFunction -Path $installer -Names @('Format-SafeUri', 'New-HttpRequest', 'Invoke-HttpRequest'))) {
      . $block
    }

    $wireDir = Join-Path $tmpRoot 'wire-http'
    New-Item -ItemType Directory -Path $wireDir -Force | Out-Null

    $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([Net.IPEndPoint]$listener.LocalEndpoint).Port

    $trapListener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $trapListener.Start()
    $trapPort = ([Net.IPEndPoint]$trapListener.LocalEndpoint).Port

    $payloads = @(
      "HTTP/1.1 200 OK`r`nContent-Length: 11`r`nConnection: close`r`n`r`nhello world",
      "HTTP/1.1 302 Found`r`nLocation: http://127.0.0.1:$trapPort/downgraded`r`nContent-Length: 0`r`nConnection: close`r`n`r`n",
      "HTTP/1.1 308 Permanent Redirect`r`nLocation: https://example.com/moved`r`nContent-Length: 0`r`nConnection: close`r`n`r`n",
      "HTTP/1.1 302 Found`r`nContent-Length: 0`r`nConnection: close`r`n`r`n",
      "HTTP/1.1 302 Found`r`nLocation: https://a.example/1`r`nLocation: https://b.example/2`r`nContent-Length: 0`r`nConnection: close`r`n`r`n",
      "HTTP/1.1 404 Not Found`r`nContent-Length: 9`r`nConnection: close`r`n`r`nnot found",
      "HTTP/1.1 200 OK`r`nContent-Length: 100`r`nConnection: close`r`n`r`nshort"
    )

    $server = [powershell]::Create()
    [void]$server.AddScript({
      param([Net.Sockets.TcpListener]$ServerListener, [string[]]$ServerPayloads)
      foreach ($resp in $ServerPayloads) {
        $client = $null
        try {
          $client = $ServerListener.AcceptTcpClient()
          $client.ReceiveTimeout = 5000
          $client.SendTimeout = 5000
          $stream = $client.GetStream()
          $reqBuf = New-Object byte[] 4096
          $reqText = ''
          while (-not $reqText.Contains("`r`n`r`n")) {
            $n = $stream.Read($reqBuf, 0, $reqBuf.Length)
            if ($n -le 0) { break }
            $reqText += [Text.Encoding]::ASCII.GetString($reqBuf, 0, $n)
          }
          $bytes = [Text.Encoding]::ASCII.GetBytes($resp)
          $stream.Write($bytes, 0, $bytes.Length)
          $stream.Flush()
        } catch {
          break
        } finally {
          if ($null -ne $client) { $client.Close() }
        }
      }
    }).AddArgument($listener).AddArgument($payloads)
    $async = $server.BeginInvoke()

    $wireState = @{ Calls = 0; Port = $port }
    function New-LoopbackHttpRequest {
      param([Uri]$Uri)
      $wireState.Calls++
      $wireUri = [Uri]("http://127.0.0.1:$($wireState.Port)" + $Uri.PathAndQuery)
      $req = [Net.WebRequest]::CreateHttp($wireUri)
      $req.Proxy = $null
      return $req
    }
    Set-Alias New-HttpRequest New-LoopbackHttpRequest

    try {
      # Direct non-HTTPS call must fail before New-HttpRequest is called.
      $caught = $null
      try {
        [void](Invoke-HttpRequest -Uri ([Uri]'http://127.0.0.1/file') -OutFile (Join-Path $wireDir 'non-https.bin') -TimeoutSec 5)
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS URL*') {
        Fail "Invoke-HttpRequest did not reject direct HTTP URI: $caught"
      }
      if ($wireState.Calls -ne 0) { Fail 'Invoke-HttpRequest called New-HttpRequest on non-HTTPS URI' }

      # 200 OK writes exact bytes.
      $okOut = Join-Path $wireDir 'ok.bin'
      $okRes = Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/ok') -OutFile $okOut -TimeoutSec 5
      if ($okRes.StatusCode -ne 200 -or ([IO.File]::ReadAllText($okOut) -cne 'hello world')) {
        Fail "wire 200 OK failed: status=$($okRes.StatusCode)"
      }

      # 302 returns Location without creating OutFile or contacting redirect target.
      $redirOut = Join-Path $wireDir 'redir.bin'
      $redirRes = Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/redir') -OutFile $redirOut -TimeoutSec 5
      if ($redirRes.StatusCode -ne 302 -or $redirRes.Location -cne "http://127.0.0.1:$trapPort/downgraded" -or $redirRes.MultipleLocations) {
        Fail "wire 302 failed: status=$($redirRes.StatusCode) loc=$($redirRes.Location)"
      }
      if (Test-Path -LiteralPath $redirOut) { Fail 'wire 302 created OutFile' }
      if ($trapListener.Pending()) { Fail 'AllowAutoRedirect was not disabled: trap listener received a connection' }

      # 308 exercises .NET Framework WebException unwrapping.
      $redir308Out = Join-Path $wireDir 'redir308.bin'
      $redir308Res = Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/redir308') -OutFile $redir308Out -TimeoutSec 5
      if ($redir308Res.StatusCode -ne 308 -or $redir308Res.Location -cne 'https://example.com/moved' -or $redir308Res.MultipleLocations) {
        Fail "wire 308 failed: status=$($redir308Res.StatusCode) loc=$($redir308Res.Location)"
      }
      if (Test-Path -LiteralPath $redir308Out) { Fail 'wire 308 created OutFile' }

      # 302 with missing Location returns null Location cleanly.
      $noLocRes = Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/noloc') -OutFile (Join-Path $wireDir 'noloc.bin') -TimeoutSec 5
      if ($noLocRes.StatusCode -ne 302 -or $null -ne $noLocRes.Location -or $noLocRes.MultipleLocations) {
        Fail "wire 302 missing Location failed: status=$($noLocRes.StatusCode) loc=$($noLocRes.Location)"
      }

      # 302 with multiple Location headers flags MultipleLocations.
      $multiLocRes = Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/multiloc') -OutFile (Join-Path $wireDir 'multiloc.bin') -TimeoutSec 5
      if ($multiLocRes.StatusCode -ne 302 -or $null -ne $multiLocRes.Location -or -not $multiLocRes.MultipleLocations) {
        Fail "wire 302 multiple Location failed: status=$($multiLocRes.StatusCode) multi=$($multiLocRes.MultipleLocations)"
      }

      # 404 rethrows cleanly under StrictMode 2.0 without creating OutFile.
      $notFoundOut = Join-Path $wireDir '404.bin'
      $caught = $null
      try {
        [void](Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/404') -OutFile $notFoundOut -TimeoutSec 5)
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*404*') {
        Fail "wire 404 did not rethrow WebException: $caught"
      }
      if (Test-Path -LiteralPath $notFoundOut) { Fail 'wire 404 created OutFile' }

      # Truncated 200 throws and cleans up partial file after stream disposal.
      $truncOut = Join-Path $wireDir 'trunc.bin'
      $caught = $null
      try {
        [void](Invoke-HttpRequest -Uri ([Uri]'https://example.invalid/trunc') -OutFile $truncOut -TimeoutSec 5)
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught) { Fail 'wire truncated 200 did not throw' }
      if ($caught -like '*being used by another process*') {
        Fail "wire truncated 200 hit a file sharing violation: $caught"
      }
      if (Test-Path -LiteralPath $truncOut) { Fail 'wire truncated 200 left a partial file behind' }

      Pass 'real Invoke-HttpRequest enforces HTTPS, disables auto-redirect, handles 302/308/404, and cleans up truncated files'
    } finally {
      Remove-Item -LiteralPath Alias:New-HttpRequest -ErrorAction SilentlyContinue
      $listener.Stop()
      $trapListener.Stop()
      try { [void]$server.EndInvoke($async) } catch { Write-Verbose 'Loopback server stopped.' }
      $server.Dispose()
    }
  }

  # Verify HTTPS-only URL validation, redirect policy, query redaction, retry
  # semantics, and end-to-end installer behavior on redirects.
  & {
    foreach ($block in @(Import-InstallerFunction -Path $installer -Names @('Format-SafeUri', 'Assert-HttpsUri', 'Invoke-HttpRequest', 'Invoke-Download'))) {
      . $block
    }

    $redirDir = Join-Path $tmpRoot 'redirect-policy'
    New-Item -ItemType Directory -Path $redirDir -Force | Out-Null
    $redirectMock = @{ Calls = @(); Sleeps = 0; Warnings = @(); Handler = $null; Package = $zipPath; Payload = $payloadDir }
    function Start-Sleep {
      param($Seconds)
      $redirectMock.Sleeps++
    }
    function Write-Warning {
      param([string]$Message)
      $redirectMock.Warnings += $Message
    }
    function Invoke-RedirectMock {
      param([Uri]$Uri, [string]$OutFile, [int]$TimeoutSec)
      $redirectMock.Calls += $Uri.AbsoluteUri
      return (& $redirectMock.Handler $Uri $OutFile $TimeoutSec)
    }
    Set-Alias Invoke-HttpRequest Invoke-RedirectMock

    $savedPath = [Environment]::GetEnvironmentVariable('PATH', 'Process')
    $separator = [string][IO.Path]::PathSeparator
    $noGhPath = @($savedPath.Split([IO.Path]::PathSeparator) | Where-Object {
        $directory = $_
        $directory -and -not (@('gh', 'gh.exe', 'gh.cmd', 'gh.bat', 'gh.com') | Where-Object { Test-Path -LiteralPath (Join-Path $directory $_) })
      }) -join $separator

    try {
      # Non-HTTPS initial URLs fail immediately with userinfo and query stripped.
      foreach ($badUrl in @(
        'http://alice:redacted-cred@github.com/a?q=redacted-query',
        'ftp://alice:redacted-cred@example.com/a?q=redacted-query',
        'ssh://alice:redacted-cred@example.com/a?q=redacted-query',
        'http://alice:redacted-cred@[bad/a?q=redacted-query',
        "`nhttps://alice:redacted-cred@github.com/a",
        '//alice:redacted-cred@github.com/a?q=redacted-query',
        'file:///C:/a',
        'https:///missing-host',
        'not-a-uri'
      )) {
        $redirectMock.Calls = @()
        $redirectMock.Sleeps = 0
        $caught = $null
        try {
          Invoke-Download -Uri $badUrl -OutFile (Join-Path $redirDir 'bad.bin')
        } catch {
          $caught = $_.Exception.Message
        }
        if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS URL*') {
          Fail "expected non-HTTPS rejection for '$badUrl', got '$caught'"
        }
        if ($caught -like '*redacted-query*' -or $caught -like '*redacted-cred*' -or $caught -like '*alice*') {
          Fail "query or userinfo leaked in error: $caught"
        }
        if ($redirectMock.Calls.Count -ne 0 -or $redirectMock.Sleeps -ne 0) {
          Fail "non-HTTPS initial URL '$badUrl' attempted calls=$($redirectMock.Calls.Count) sleeps=$($redirectMock.Sleeps)"
        }
      }

      # Redirect downgrades for 301/302/303/307/308 to http/ftp/file fail fast with userinfo and query stripped.
      foreach ($code in @(301, 302, 303, 307, 308)) {
        foreach ($targetLoc in @(
          'http://bob:redacted-target-cred@downgrade.example/file?q=redacted-target',
          'ftp://bob:redacted-target-cred@example.com/a?q=redacted-target',
          'file:///C:/a'
        )) {
          $redirectMock.Calls = @()
          $redirectMock.Sleeps = 0
          $redirectMock.Handler = {
            param([Uri]$u, [string]$out, [int]$t)
            return [pscustomobject]@{ StatusCode = $code; Location = $targetLoc; MultipleLocations = $false }
          }
          $caught = $null
          try {
            Invoke-Download -Uri 'https://alice:redacted-origin-cred@github.com/a?q=redacted-origin' -OutFile (Join-Path $redirDir 'downgrade.bin')
          } catch {
            $caught = $_.Exception.Message
          }
          if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS redirect*') {
            Fail "expected non-HTTPS redirect rejection for $code -> $targetLoc, got '$caught'"
          }
          if ($caught -like '*redacted-origin*' -or $caught -like '*redacted-target*' -or $caught -like '*alice*' -or $caught -like '*bob*') {
            Fail "query or userinfo leaked in redirect error: $caught"
          }
          if ($redirectMock.Calls.Count -ne 1 -or $redirectMock.Sleeps -ne 0) {
            Fail "redirect downgrade $code -> $targetLoc retried: calls=$($redirectMock.Calls.Count) sleeps=$($redirectMock.Sleeps)"
          }
        }
      }

      # Multi-hop https -> https -> http aborts on hop 2 without contacting hop 3.
      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        if ($u.Host -ceq 'a.example') {
          return [pscustomobject]@{ StatusCode = 302; Location = 'https://b.example/2'; MultipleLocations = $false }
        }
        return [pscustomobject]@{ StatusCode = 307; Location = 'http://c.example/3'; MultipleLocations = $false }
      }
      $caught = $null
      try {
        Invoke-Download -Uri 'https://a.example/1' -OutFile (Join-Path $redirDir 'multihop.bin')
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS redirect*') {
        Fail "multi-hop downgrade was not rejected: $caught"
      }
      if ($redirectMock.Calls.Count -ne 2 -or $redirectMock.Sleeps -ne 0 -or ($redirectMock.Calls -contains 'http://c.example/3')) {
        Fail "multi-hop downgrade made unexpected calls: $($redirectMock.Calls -join ', ')"
      }

      # Valid absolute, OWS-padded, path-relative, and scheme-relative HTTPS redirects succeed.
      $validCases = @(
        @{ Start = 'https://a.example/dir/1'; Location = 'https://b.example/2'; Expected = 'https://b.example/2' },
        @{ Start = 'https://a.example/dir/1'; Location = " `thttps://b.example/ows "; Expected = 'https://b.example/ows' },
        @{ Start = 'https://a.example/dir/1'; Location = '/download/file'; Expected = 'https://a.example/download/file' },
        @{ Start = 'https://a.example/dir/1'; Location = '//cdn.example.com/file'; Expected = 'https://cdn.example.com/file' }
      )
      foreach ($vc in $validCases) {
        $redirectMock.Calls = @()
        $redirectMock.Sleeps = 0
        $redirectMock.Handler = {
          param([Uri]$u, [string]$out, [int]$t)
          if ($redirectMock.Calls.Count -eq 1) {
            return [pscustomobject]@{ StatusCode = 302; Location = $vc.Location; MultipleLocations = $false }
          }
          [IO.File]::WriteAllText($out, 'ok')
          return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
        }
        $dest = Join-Path $redirDir 'valid-redir.bin'
        Invoke-Download -Uri $vc.Start -OutFile $dest
        if ($redirectMock.Calls.Count -ne 2 -or $redirectMock.Calls[1] -cne $vc.Expected) {
          Fail "valid redirect '$($vc.Location)' resolved to '$($redirectMock.Calls -join ' -> ')'"
        }
        Remove-Item -LiteralPath $dest -Force
      }

      # Missing, blank, multiple, invalid, and control-whitespace Location fail fast.
      $malformedCases = @(
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = $null; MultipleLocations = $false }; Expected = 'missing a Location header' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = " `t "; MultipleLocations = $false }; Expected = 'missing a Location header' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = $null; MultipleLocations = $true }; Expected = 'multiple Location headers' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = 'https:///missing-host?q=redacted-loc'; MultipleLocations = $false }; Expected = 'Invalid redirect Location' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = "https://example.com/ok`r`n"; MultipleLocations = $false }; Expected = 'Invalid redirect Location' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = "`vhttps://example.com/ok"; MultipleLocations = $false }; Expected = 'Invalid redirect Location' },
        @{ Response = [pscustomobject]@{ StatusCode = 302; Location = "https://example.com/ok`f"; MultipleLocations = $false }; Expected = 'Invalid redirect Location' }
      )
      foreach ($mc in $malformedCases) {
        $redirectMock.Calls = @()
        $redirectMock.Sleeps = 0
        $redirectMock.Handler = {
          param([Uri]$u, [string]$out, [int]$t)
          return $mc.Response
        }
        $caught = $null
        try {
          Invoke-Download -Uri 'https://a.example/start' -OutFile (Join-Path $redirDir 'malformed.bin')
        } catch {
          $caught = $_.Exception.Message
        }
        if ($null -eq $caught -or $caught -notlike "*$($mc.Expected)*") {
          Fail "malformed redirect expected '$($mc.Expected)', got '$caught'"
        }
        if ($caught -like '*redacted-loc*') { Fail "raw invalid Location leaked in error: $caught" }
        if ($redirectMock.Calls.Count -ne 1 -or $redirectMock.Sleeps -ne 0) {
          Fail "malformed redirect retried: calls=$($redirectMock.Calls.Count) sleeps=$($redirectMock.Sleeps)"
        }
      }

      # Exactly 5 redirects succeed; a 6th redirect fails fast with no retries.
      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        if ($redirectMock.Calls.Count -le 5) {
          return [pscustomobject]@{ StatusCode = 302; Location = "https://hop.example/$($redirectMock.Calls.Count)"; MultipleLocations = $false }
        }
        [IO.File]::WriteAllText($out, 'five-hops-ok')
        return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
      }
      $fiveHopOut = Join-Path $redirDir 'five-hops.bin'
      Invoke-Download -Uri 'https://hop.example/0' -OutFile $fiveHopOut
      if ($redirectMock.Calls.Count -ne 6 -or ([IO.File]::ReadAllText($fiveHopOut) -cne 'five-hops-ok')) {
        Fail "5-hop redirect should succeed: calls=$($redirectMock.Calls.Count)"
      }
      Remove-Item -LiteralPath $fiveHopOut -Force

      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        return [pscustomobject]@{ StatusCode = 302; Location = "https://hop.example/$($redirectMock.Calls.Count)"; MultipleLocations = $false }
      }
      $caught = $null
      try {
        Invoke-Download -Uri 'https://hop.example/0' -OutFile (Join-Path $redirDir 'six-hops.bin')
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Exceeded maximum redirection count (5)*') {
        Fail "6th redirect did not fail with redirect limit: $caught"
      }
      if ($redirectMock.Calls.Count -ne 6 -or $redirectMock.Sleeps -ne 0) {
        Fail "6th redirect retried: calls=$($redirectMock.Calls.Count) sleeps=$($redirectMock.Sleeps)"
      }

      # Transient and truncated errors retry and succeed on attempt 2.
      foreach ($transientMsg in @('simulated transient failure', 'Incomplete download from https://a.example/1: expected 100 bytes, got 5.')) {
        $redirectMock.Calls = @()
        $redirectMock.Sleeps = 0
        $redirectMock.Handler = {
          param([Uri]$u, [string]$out, [int]$t)
          if ($redirectMock.Calls.Count -eq 1) { throw $transientMsg }
          [IO.File]::WriteAllText($out, 'recovered')
          return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
        }
        $retryOut = Join-Path $redirDir 'retry.bin'
        Invoke-Download -Uri 'https://a.example/1' -OutFile $retryOut
        if ($redirectMock.Calls.Count -ne 2 -or $redirectMock.Sleeps -ne 1 -or ([IO.File]::ReadAllText($retryOut) -cne 'recovered')) {
          Fail "retry recovery failed for '$transientMsg': calls=$($redirectMock.Calls.Count) sleeps=$($redirectMock.Sleeps)"
        }
        Remove-Item -LiteralPath $retryOut -Force
      }

      # Exhausted retries strip userinfo and query from warnings and final error.
      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Warnings = @()
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        throw 'simulated persistent failure'
      }
      $caught = $null
      try {
        Invoke-Download -Uri 'https://alice:redacted-retry-cred@a.example/1?q=redacted-retry' -OutFile (Join-Path $redirDir 'exhausted.bin')
      } catch {
        $caught = $_.Exception.Message
      }
      $allDiag = ($redirectMock.Warnings -join "`n") + "`n" + $caught
      if ($null -eq $caught -or $caught -notlike '*after 3 attempts*') {
        Fail "exhausted retry did not fail after 3 attempts: $caught"
      }
      if ($allDiag -like '*redacted-retry*' -or $allDiag -like '*alice*') {
        Fail "userinfo or query leaked in retry diagnostics: $allDiag"
      }

      # End-to-end: main and release paths abort on HTTP downgrade and succeed on HTTPS redirect.
      $pinnedRedir = Join-Path $tmpRoot 'install-pinned-redir.ps1'
      $pinnedRedirSource = [IO.File]::ReadAllText($installer)
      $pinnedRedirSource = [regex]::Replace($pinnedRedirSource, "(?m)^\`$GosReleaseTag = '[^']*'", "`$GosReleaseTag = 'v9.9.9'")
      $pinnedRedirSource = [regex]::Replace($pinnedRedirSource, "(?m)^\`$GosExpectedZipSha256 = '[^']*'", "`$GosExpectedZipSha256 = '$zipSha256'")
      Set-Content -LiteralPath $pinnedRedir -Value $pinnedRedirSource -Encoding ASCII

      $mainTarget = Join-Path $redirDir 'main-downgrade'
      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        return [pscustomobject]@{ StatusCode = 302; Location = 'http://downgrade.example/gos.sh'; MultipleLocations = $false }
      }
      $caught = $null
      try {
        & $installer -InstallDir $mainTarget -NoPath
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS redirect*' -or (Test-Path -LiteralPath $mainTarget)) {
        Fail "main E2E did not abort cleanly on HTTP redirect: $caught"
      }

      $mainOkTarget = Join-Path $redirDir 'main-https-redir'
      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        if ($u.Host -ceq 'raw.githubusercontent.com') {
          $leaf = $u.AbsoluteUri.Split('/')[-1]
          return [pscustomobject]@{ StatusCode = 302; Location = "https://cdn.example.com/$leaf"; MultipleLocations = $false }
        }
        $leaf = $u.AbsoluteUri.Split('/')[-1]
        Copy-Item -LiteralPath (Join-Path $redirectMock.Payload $leaf) -Destination $out
        return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
      }
      & $installer -InstallDir $mainOkTarget -NoPath
      Assert-File (Join-Path $mainOkTarget 'gos.sh')
      Remove-Item -LiteralPath $mainOkTarget -Recurse -Force

      [Environment]::SetEnvironmentVariable('PATH', $noGhPath, 'Process')
      [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', '0', 'Process')
      $relTarget = Join-Path $redirDir 'release-redir'
      & $installer -InstallDir $relTarget -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256
      Add-Content -LiteralPath (Join-Path $relTarget 'gos.sh') -Value '# sentinel-before-downgrade'
      $beforeHash = (Get-FileHash -LiteralPath (Join-Path $relTarget 'gos.sh') -Algorithm SHA256).Hash

      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        return [pscustomobject]@{ StatusCode = 302; Location = 'http://downgrade.example/gos-windows.zip'; MultipleLocations = $false }
      }
      $caught = $null
      try {
        & $pinnedRedir -InstallDir $relTarget -NoPath
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Refusing non-HTTPS redirect*') {
        Fail "release E2E did not abort on HTTP redirect: $caught"
      }
      if ((Get-FileHash -LiteralPath (Join-Path $relTarget 'gos.sh') -Algorithm SHA256).Hash -ne $beforeHash) {
        Fail 'release E2E HTTP redirect mutated existing install'
      }

      $redirectMock.Calls = @()
      $redirectMock.Sleeps = 0
      $redirectMock.Handler = {
        param([Uri]$u, [string]$out, [int]$t)
        if ($u.Host -ceq 'github.com') {
          return [pscustomobject]@{ StatusCode = 302; Location = 'https://objects.githubusercontent.com/gos-windows.zip'; MultipleLocations = $false }
        }
        Copy-Item -LiteralPath $redirectMock.Package -Destination $out
        return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
      }
      & $pinnedRedir -InstallDir $relTarget -NoPath
      $expectedShHash = (Get-FileHash -LiteralPath (Join-Path $payloadDir 'gos.sh') -Algorithm SHA256).Hash
      if ((Get-FileHash -LiteralPath (Join-Path $relTarget 'gos.sh') -Algorithm SHA256).Hash -ne $expectedShHash) {
        Fail 'release E2E HTTPS redirect did not update install'
      }
      Remove-Item -LiteralPath $relTarget -Recurse -Force

      Pass 'Invoke-Download enforces HTTPS-only URLs and redirects, redacts queries, and retries transient failures'
    } finally {
      Remove-Item -LiteralPath Alias:Invoke-HttpRequest -ErrorAction SilentlyContinue
      [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', $null, 'Process')
    }
  }

  # Verify pre-extraction ZipSlip, symlink, duplicate, and size-limit checks on
  # both -PackagePath (unverified and hash-verified) and the release path.
  & {
    foreach ($block in @(Import-InstallerFunction -Path $installer -Names @('Assert-SafeZipEntries'))) {
      . $block
    }

    $zipTestDir = Join-Path $tmpRoot 'zip-safety'
    New-Item -ItemType Directory -Path $zipTestDir -Force | Out-Null
    $baseGosSh = [IO.File]::ReadAllText((Join-Path $payloadDir 'gos.sh'))
    $baseGosCmd = [IO.File]::ReadAllText((Join-Path $payloadDir 'gos.cmd'))
    $baseUninstall = [IO.File]::ReadAllText((Join-Path $payloadDir 'uninstall.ps1'))
    $baseLicense = [IO.File]::ReadAllText((Join-Path $payloadDir 'LICENSE'))

    function New-CraftedZip {
      param([string]$Path, [hashtable[]]$Entries)
      if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
      $patches = @()
      $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
      try {
        foreach ($spec in $Entries) {
          $entry = $archive.CreateEntry($spec.Name)
          if ($spec.ContainsKey('ExternalAttributes')) {
            $entry.ExternalAttributes = [int]$spec.ExternalAttributes
          }
          if ($spec.ContainsKey('Content')) {
            $bytes = [Text.Encoding]::UTF8.GetBytes([string]$spec.Content)
            $stream = $entry.Open()
            try {
              $stream.Write($bytes, 0, $bytes.Length)
            } finally {
              $stream.Dispose()
            }
          }
          if ($spec.ContainsKey('PatchFrom') -and $spec.ContainsKey('PatchTo')) {
            $patches += @{ From = [string]$spec.PatchFrom; To = [string]$spec.PatchTo }
          }
        }
      } finally {
        $archive.Dispose()
      }

      if (@($patches).Count -gt 0) {
        $raw = [IO.File]::ReadAllBytes($Path)
        foreach ($patch in $patches) {
          $needle = [Text.Encoding]::UTF8.GetBytes($patch.From)
          $replacement = [Text.Encoding]::UTF8.GetBytes($patch.To)
          if ($needle.Length -ne $replacement.Length) {
            Fail "zip binary patch requires equal UTF-8 byte lengths: '$($patch.From)'"
          }
          $localPatched = 0
          $cdPatched = 0
          for ($i = 0; $i -le ($raw.Length - 4); $i++) {
            if ($raw[$i] -ne 0x50 -or $raw[$i + 1] -ne 0x4B) { continue }
            if ($raw[$i + 2] -eq 0x03 -and $raw[$i + 3] -eq 0x04 -and ($i + 30 + $needle.Length) -le $raw.Length) {
              $nameLen = ([int]$raw[$i + 26] -bor ([int]$raw[$i + 27] -shl 8))
              if ($nameLen -eq $needle.Length) {
                $matched = $true
                for ($j = 0; $j -lt $needle.Length; $j++) {
                  if ($raw[$i + 30 + $j] -ne $needle[$j]) { $matched = $false; break }
                }
                if ($matched) {
                  for ($j = 0; $j -lt $replacement.Length; $j++) { $raw[$i + 30 + $j] = $replacement[$j] }
                  $localPatched++
                }
              }
            } elseif ($raw[$i + 2] -eq 0x01 -and $raw[$i + 3] -eq 0x02 -and ($i + 46 + $needle.Length) -le $raw.Length) {
              $nameLen = ([int]$raw[$i + 28] -bor ([int]$raw[$i + 29] -shl 8))
              if ($nameLen -eq $needle.Length) {
                $matched = $true
                for ($j = 0; $j -lt $needle.Length; $j++) {
                  if ($raw[$i + 46 + $j] -ne $needle[$j]) { $matched = $false; break }
                }
                if ($matched) {
                  for ($j = 0; $j -lt $replacement.Length; $j++) { $raw[$i + 46 + $j] = $replacement[$j] }
                  # Mark central directory host OS as Unix (3) so .NET Framework
                  # ZipFile::OpenRead does not reject control chars before Assert-SafeZipEntries.
                  $raw[$i + 5] = [byte]3
                  $cdPatched++
                }
              }
            }
          }
          if ($localPatched -ne 1 -or $cdPatched -ne 1) {
            Fail "zip binary patch expected 1 local and 1 central header for '$($patch.From)', got local=$localPatched cd=$cdPatched"
          }
        }
        [IO.File]::WriteAllBytes($Path, $raw)
      }
    }

    $baseEntries = @(
      @{ Name = 'gos/gos.sh'; Content = $baseGosSh },
      @{ Name = 'gos/gos.cmd'; Content = $baseGosCmd },
      @{ Name = 'gos/uninstall.ps1'; Content = $baseUninstall }
    )

    $extractSpy = @{ Calls = 0 }
    function Expand-Archive {
      param([string]$LiteralPath, [string]$DestinationPath, [switch]$Force)
      $extractSpy.Calls++
      Microsoft.PowerShell.Archive\Expand-Archive -LiteralPath $LiteralPath -DestinationPath $DestinationPath -Force:$Force
    }

    $tempDirSpy = @{ LastDir = '' }
    function New-TrackedTempDir {
      $dir = Join-Path ([IO.Path]::GetTempPath()) ('gos-' + [Guid]::NewGuid().ToString('N'))
      New-Item -ItemType Directory -Path $dir -Force | Out-Null
      $tempDirSpy.LastDir = $dir
      return $dir
    }
    Set-Alias New-TempDir New-TrackedTempDir

    $savedPath = [Environment]::GetEnvironmentVariable('PATH', 'Process')
    $separator = [string][IO.Path]::PathSeparator
    $noGhPath = @($savedPath.Split([IO.Path]::PathSeparator) | Where-Object {
        $directory = $_
        $directory -and -not (@('gh', 'gh.exe', 'gh.cmd', 'gh.bat', 'gh.com') | Where-Object { Test-Path -LiteralPath (Join-Path $directory $_) })
      }) -join $separator

    try {
      $rejectedCases = @(
        @{ Label = 'empty zip'; Entries = @(); Expected = 'Archive is empty' },
        @{ Label = 'parent traversal'; Entries = ($baseEntries + @(@{ Name = '../evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'nested parent traversal'; Entries = ($baseEntries + @(@{ Name = 'gos/../../evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'backslash parent traversal'; Entries = ($baseEntries + @(@{ Name = 'gos\..\..\evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'unix absolute'; Entries = ($baseEntries + @(@{ Name = '/etc/passwd'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'unc/rooted backslash'; Entries = ($baseEntries + @(@{ Name = '\windows\evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'drive path'; Entries = ($baseEntries + @(@{ Name = 'C:\evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'dot-slash drive path'; Entries = ($baseEntries + @(@{ Name = './C:/evil.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'ntfs ads colon'; Entries = ($baseEntries + @(@{ Name = 'gos/gos.sh:stream'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'double slash'; Entries = ($baseEntries + @(@{ Name = 'gos//extra.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'dot segment'; Entries = ($baseEntries + @(@{ Name = 'gos/./extra.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'trailing dot dir'; Entries = ($baseEntries + @(@{ Name = 'gos/.'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'win32 trailing dot'; Entries = ($baseEntries + @(@{ Name = 'gos/gos.sh.'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'win32 trailing space'; Entries = ($baseEntries + @(@{ Name = 'gos/gos.sh '; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'win32 trailing dot segment'; Entries = ($baseEntries + @(@{ Name = 'gos/sub./extra.txt'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'control char in name (LF)'; Entries = ($baseEntries + @(@{ Name = 'gos/badXname.txt'; Content = 'x'; PatchFrom = 'gos/badXname.txt'; PatchTo = "gos/bad`nname.txt" })); Expected = 'Unsafe archive entry' },
        @{ Label = 'control char in name (DEL)'; Entries = ($baseEntries + @(@{ Name = "gos/bad$([char]0x7F)name.txt"; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'other root'; Entries = ($baseEntries + @(@{ Name = 'other/gos.sh'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'prefix confusion root'; Entries = ($baseEntries + @(@{ Name = 'gos2/gos.sh'; Content = 'x' })); Expected = 'Unsafe archive entry' },
        @{ Label = 'flat root'; Entries = @(@{ Name = 'gos.sh'; Content = $baseGosSh }, @{ Name = 'gos.cmd'; Content = $baseGosCmd }, @{ Name = 'uninstall.ps1'; Content = $baseUninstall }); Expected = 'Unsafe archive entry' },
        @{ Label = 'wrong case root'; Entries = @(@{ Name = 'GOS/gos.sh'; Content = $baseGosSh }, @{ Name = 'GOS/gos.cmd'; Content = $baseGosCmd }, @{ Name = 'GOS/uninstall.ps1'; Content = $baseUninstall }); Expected = 'Unsafe archive entry' },
        @{ Label = 'case-insensitive duplicate'; Entries = ($baseEntries + @(@{ Name = 'gos/GOS.SH'; Content = 'dup' })); Expected = 'duplicate entry' },
        @{ Label = 'separator duplicate'; Entries = ($baseEntries + @(@{ Name = 'gos\gos.sh'; Content = 'dup' })); Expected = 'duplicate entry' },
        @{ Label = 'file and dir duplicate'; Entries = ($baseEntries + @(@{ Name = 'gos/gos.sh/'; Content = '' })); Expected = 'duplicate entry' },
        @{ Label = 'unix symlink entry'; Entries = ($baseEntries + @(@{ Name = 'gos/link.txt'; Content = '/etc/passwd'; ExternalAttributes = ([int]0xA1FF -shl 16) })); Expected = 'symlink' }
      )

      $caseIndex = 0
      foreach ($rc in $rejectedCases) {
        $caseIndex++
        $badZip = Join-Path $zipTestDir "bad-$caseIndex.zip"
        New-CraftedZip -Path $badZip -Entries $rc.Entries
        $extractSpy.Calls = 0
        $tempDirSpy.LastDir = ''
        $target = Join-Path $zipTestDir "target-$caseIndex"
        $caught = $null
        try {
          & $installer -InstallDir $target -NoPath -PackagePath $badZip
        } catch {
          $caught = $_.Exception.Message
        }
        if ($null -eq $caught -or $caught -notlike "*$($rc.Expected)*") {
          Fail "zip case '$($rc.Label)' expected '$($rc.Expected)', got '$caught'"
        }
        if ($rc.Label -eq 'control char in name (LF)' -and ($caught -match "[\r\n]")) {
          Fail "control char LF leaked unescaped in zip error: $caught"
        }
        if ($rc.Label -eq 'control char in name (DEL)' -and (($caught -match '[\x00-\x1F\x7F]') -or ($caught -notlike '*gos/bad?name.txt*'))) {
          Fail "control char DEL was not sanitized in zip error: $caught"
        }
        if ($extractSpy.Calls -ne 0) { Fail "zip case '$($rc.Label)' invoked Expand-Archive before rejection" }
        if (Test-Path -LiteralPath $target) { Fail "zip case '$($rc.Label)' created target directory" }
        if ($tempDirSpy.LastDir -eq '' -or (Test-Path -LiteralPath $tempDirSpy.LastDir)) {
          Fail "zip case '$($rc.Label)' leaked temp staging directory"
        }
        Remove-Item -LiteralPath $badZip -Force
      }

      # Verified -PackagePath (matching SHA256) and release path also reject unsafe zips
      # before Expand-Archive while keeping existing installs untouched.
      $evilZip = Join-Path $zipTestDir 'verified-evil.zip'
      New-CraftedZip -Path $evilZip -Entries ($baseEntries + @(@{ Name = 'gos/../../escape.txt'; Content = 'evil' }))
      $evilSha = (Get-FileHash -LiteralPath $evilZip -Algorithm SHA256).Hash.ToLowerInvariant()
      $existingInstall = Join-Path $zipTestDir 'existing-install'
      & $installer -InstallDir $existingInstall -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256
      Add-Content -LiteralPath (Join-Path $existingInstall 'gos.sh') -Value '# keep-existing'
      $existingHash = (Get-FileHash -LiteralPath (Join-Path $existingInstall 'gos.sh') -Algorithm SHA256).Hash

      $extractSpy.Calls = 0
      $tempDirSpy.LastDir = ''
      $caught = $null
      try {
        & $installer -InstallDir $existingInstall -NoPath -PackagePath $evilZip -ExpectedSha256 $evilSha
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*Unsafe archive entry*' -or $extractSpy.Calls -ne 0) {
        Fail "verified -PackagePath did not block traversal zip before Expand-Archive: $caught"
      }
      if ((Get-FileHash -LiteralPath (Join-Path $existingInstall 'gos.sh') -Algorithm SHA256).Hash -ne $existingHash) {
        Fail 'verified -PackagePath unsafe zip modified existing install'
      }
      if ($tempDirSpy.LastDir -eq '' -or (Test-Path -LiteralPath $tempDirSpy.LastDir)) {
        Fail 'verified -PackagePath unsafe zip leaked temp staging'
      }

      $pinnedEvil = Join-Path $zipTestDir 'install-pinned-evil.ps1'
      $pinnedEvilSource = [IO.File]::ReadAllText($installer)
      $pinnedEvilSource = [regex]::Replace($pinnedEvilSource, "(?m)^\`$GosReleaseTag = '[^']*'", "`$GosReleaseTag = 'v9.9.9'")
      $pinnedEvilSource = [regex]::Replace($pinnedEvilSource, "(?m)^\`$GosExpectedZipSha256 = '[^']*'", "`$GosExpectedZipSha256 = '$evilSha'")
      Set-Content -LiteralPath $pinnedEvil -Value $pinnedEvilSource -Encoding ASCII

      $zipMock = @{ Zip = $evilZip }
      function Invoke-ZipReleaseMock {
        param([Uri]$Uri, [string]$OutFile, [int]$TimeoutSec)
        Copy-Item -LiteralPath $zipMock.Zip -Destination $OutFile
        return [pscustomobject]@{ StatusCode = 200; Location = $null; MultipleLocations = $false }
      }
      Set-Alias Invoke-HttpRequest Invoke-ZipReleaseMock
      try {
        [Environment]::SetEnvironmentVariable('PATH', $noGhPath, 'Process')
        [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', '0', 'Process')
        $extractSpy.Calls = 0
        $tempDirSpy.LastDir = ''
        $caught = $null
        try {
          & $pinnedEvil -InstallDir $existingInstall -NoPath
        } catch {
          $caught = $_.Exception.Message
        }
        if ($null -eq $caught -or $caught -notlike '*Unsafe archive entry*' -or $extractSpy.Calls -ne 0) {
          Fail "release path did not block traversal zip before Expand-Archive: $caught"
        }
        if ((Get-FileHash -LiteralPath (Join-Path $existingInstall 'gos.sh') -Algorithm SHA256).Hash -ne $existingHash) {
          Fail 'release path unsafe zip modified existing install'
        }
        if ($tempDirSpy.LastDir -eq '' -or (Test-Path -LiteralPath $tempDirSpy.LastDir)) {
          Fail 'release path unsafe zip leaked temp staging'
        }
      } finally {
        Remove-Item -LiteralPath Alias:Invoke-HttpRequest -ErrorAction SilentlyContinue
        [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
        [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', $null, 'Process')
      }

      # Zip-bomb size cap throws and disposes ZipFile immediately.
      $bombZip = Join-Path $zipTestDir 'bomb.zip'
      New-CraftedZip -Path $bombZip -Entries @(@{ Name = 'gos/big.txt'; Content = ('a' * 128) })
      $caught = $null
      try {
        Assert-SafeZipEntries -Path $bombZip -MaxUncompressedBytes 64
      } catch {
        $caught = $_.Exception.Message
      }
      if ($null -eq $caught -or $caught -notlike '*exceeds limit*') {
        Fail "zip-bomb size limit did not reject archive: $caught"
      }
      Remove-Item -LiteralPath $bombZip -Force

      # Valid archives with Unix forward-slash modes (bit 31 set) and backslash paths install cleanly.
      $unixZip = Join-Path $zipTestDir 'valid-unix.zip'
      New-CraftedZip -Path $unixZip -Entries @(
        @{ Name = 'gos/'; ExternalAttributes = (([int]0x41ED -shl 16) -bor 0x10) },
        @{ Name = 'gos/LICENSE'; Content = $baseLicense; ExternalAttributes = ([int]0x81A4 -shl 16) },
        @{ Name = 'gos/gos.cmd'; Content = $baseGosCmd; ExternalAttributes = ([int]0x81A4 -shl 16) },
        @{ Name = 'gos/gos.sh'; Content = $baseGosSh; ExternalAttributes = ([int]0x81ED -shl 16) },
        @{ Name = 'gos/uninstall.ps1'; Content = $baseUninstall; ExternalAttributes = ([int]0x81A4 -shl 16) }
      )
      $unixTarget = Join-Path $zipTestDir 'install-unix'
      & $installer -InstallDir $unixTarget -NoPath -PackagePath $unixZip
      Assert-File (Join-Path $unixTarget 'gos.sh')
      Assert-File (Join-Path $unixTarget 'LICENSE')
      Remove-Item -LiteralPath $unixTarget -Recurse -Force

      $winZip = Join-Path $zipTestDir 'valid-backslash.zip'
      New-CraftedZip -Path $winZip -Entries @(
        @{ Name = 'gos\LICENSE'; Content = $baseLicense },
        @{ Name = 'gos\gos.cmd'; Content = $baseGosCmd },
        @{ Name = 'gos\gos.sh'; Content = $baseGosSh },
        @{ Name = 'gos\uninstall.ps1'; Content = $baseUninstall }
      )
      $winTarget = Join-Path $zipTestDir 'install-backslash'
      & $installer -InstallDir $winTarget -NoPath -PackagePath $winZip
      Assert-File (Join-Path $winTarget 'gos.sh')
      Assert-File (Join-Path $winTarget 'LICENSE')
      Remove-Item -LiteralPath $winTarget -Recurse -Force

      Pass 'Assert-SafeZipEntries rejects traversal, symlinks, duplicates, and zip bombs while accepting valid packages'
    } finally {
      Remove-Item -LiteralPath Alias:New-TempDir -ErrorAction SilentlyContinue
      [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      [Environment]::SetEnvironmentVariable('GOS_REQUIRE_ATTESTATION', $null, 'Process')
    }
  }

  # Replace the caller's archive immediately after a real hash calculation.
  # Hashing and extraction must use the same private copy, not that mutable path.
  & {
    $sourceZip = Join-Path $tmpRoot 'local package [snapshot].zip'
    $replacementZip = Join-Path $tmpRoot 'replacement.zip'
    $replacementRoot = Join-Path $tmpRoot 'replacement'
    $replacementPayload = Join-Path $replacementRoot 'gos'
    New-Item -ItemType Directory -Path $replacementPayload -Force | Out-Null
    foreach ($file in @('gos.sh', 'gos.cmd', 'uninstall.ps1')) {
      Copy-Item -LiteralPath (Join-Path $payloadDir $file) -Destination (Join-Path $replacementPayload $file)
    }
    Set-Content -LiteralPath (Join-Path $replacementPayload 'gos.sh') -Value 'unapproved replacement'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($replacementRoot, $replacementZip)
    Copy-Item -LiteralPath $zipPath -Destination $sourceZip
    $snapshotDir = Join-Path $tmpRoot 'snapshot install'
    $probe = @{ HashPath = ''; ExtractPath = ''; HashCalls = 0; ExtractCalls = 0 }
    function Get-FileHash {
      param([string]$LiteralPath, [string]$Algorithm)
      $result = Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
      $probe.HashPath = $LiteralPath
      $probe.HashCalls++
      Copy-Item -LiteralPath $replacementZip -Destination $sourceZip -Force
      return $result
    }
    function Expand-Archive {
      param([string]$LiteralPath, [string]$DestinationPath, [switch]$Force)
      $probe.ExtractPath = $LiteralPath
      $probe.ExtractCalls++
      Microsoft.PowerShell.Archive\Expand-Archive -LiteralPath $LiteralPath -DestinationPath $DestinationPath -Force:$Force
    }
    & $installer -InstallDir $snapshotDir -NoPath -PackagePath $sourceZip -ExpectedSha256 $zipSha256
    $expectedPayloadHash = (Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath (Join-Path $payloadDir 'gos.sh') -Algorithm SHA256).Hash
    $installedPayloadHash = (Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath (Join-Path $snapshotDir 'gos.sh') -Algorithm SHA256).Hash
    if ($installedPayloadHash -ne $expectedPayloadHash) { Fail 'source replacement after hashing changed the installed Windows payload' }
    if ($probe.HashCalls -ne 1 -or $probe.ExtractCalls -ne 1) { Fail 'snapshot regression did not exercise real hashing and extraction' }
    if ($probe.HashPath -eq $sourceZip -or $probe.HashPath -ne $probe.ExtractPath) { Fail 'local package hash and extraction must use the same private snapshot' }
    if (Test-Path -LiteralPath (Split-Path -Parent $probe.HashPath)) { Fail 'successful local install leaked its private snapshot directory' }
    Assert-File $sourceZip
    Pass 'PowerShell local packages install verified snapshot bytes despite source replacement after hashing'

    # A partial or corrupted copy must fail before extraction and preserve an
    # existing installation. The installer finally block must remove staging.
    foreach ($mode in @('copy-failure', 'corrupt-copy')) {
      Microsoft.PowerShell.Management\Copy-Item -LiteralPath $zipPath -Destination $sourceZip -Force
      $probe.HashPath = ''
      $probe.ExtractPath = ''
      $probe.HashCalls = 0
      $probe.ExtractCalls = 0
      $probe.CopyPath = ''
      function Copy-Item {
        param([string]$LiteralPath, [string]$Destination, [switch]$Force)
        if ($LiteralPath -eq $sourceZip) {
          $probe.CopyPath = $Destination
          if ($mode -eq 'copy-failure') {
            Set-Content -LiteralPath $Destination -Value 'incomplete copy'
            throw 'simulated snapshot copy failure'
          }
          Microsoft.PowerShell.Management\Copy-Item -LiteralPath $replacementZip -Destination $Destination -Force:$Force
          return
        }
        Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination -Force:$Force
      }
      $caught = $null
      try {
        & $installer -InstallDir $snapshotDir -NoPath -PackagePath $sourceZip -ExpectedSha256 $zipSha256
      } catch {
        $caught = $_.Exception.Message
      }
      $expectedError = if ($mode -eq 'copy-failure') { 'simulated snapshot copy failure' } else { 'Checksum mismatch' }
      if ($null -eq $caught -or $caught -notlike "*$expectedError*") { Fail "$mode did not reject the local package: $caught" }
      if ($probe.CopyPath -eq '' -or $probe.ExtractCalls -ne 0) { Fail "$mode must fail after snapshotting and before extraction" }
      if ($mode -eq 'copy-failure' -and $probe.HashCalls -ne 0) { Fail 'a failed copy must not be hashed' }
      if ($mode -eq 'corrupt-copy' -and $probe.HashPath -ne $probe.CopyPath) { Fail 'the copied snapshot must be hashed' }
      if (Test-Path -LiteralPath (Split-Path -Parent $probe.CopyPath)) { Fail "$mode leaked the private snapshot directory" }
      $installedPayloadHash = (Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath (Join-Path $snapshotDir 'gos.sh') -Algorithm SHA256).Hash
      if ($installedPayloadHash -ne $expectedPayloadHash) { Fail "$mode changed the previous installation" }
      Assert-File $sourceZip
      Pass "PowerShell local package $mode preserves the previous install and cleans private staging"
    }
  }

  & $installer -InstallDir $installDir -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256

  Assert-File (Join-Path $installDir 'gos.sh')
  Assert-File (Join-Path $installDir 'gos.cmd')
  Assert-File (Join-Path $installDir 'uninstall.ps1')
  Assert-File (Join-Path $installDir 'LICENSE')

  if (Test-Path -LiteralPath (Join-Path $installDir 'go')) {
    Fail 'PowerShell installer must not install Go by default'
  }

  & $installer -InstallDir $installDir -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256

  if ($isWindowsHost) {
    if (-not (Get-Command bash.exe -ErrorAction SilentlyContinue)) {
      Fail 'Git Bash must be available on the Windows CI runner'
    }

    $versionOutput = & (Join-Path $installDir 'gos.cmd') version
    if ($LASTEXITCODE -ne 0) {
      Fail 'gos.cmd version failed'
    }
    if (($versionOutput -join "`n") -notmatch '^gos v[0-9]+\.[0-9]+\.[0-9]+') {
      Fail "unexpected gos.cmd version output: $versionOutput"
    }

    # Force the cmd launcher's PATH fallback: ignore a WSL-named executable
    # before a real Git Bash path containing spaces and a cmd metacharacter.
    $gitBash = Get-Command bash.exe -All | Where-Object { $_.Source -notmatch '\\System32\\' } | Select-Object -First 1
    $fallbackBin = Join-Path $tmpRoot 'custom & Git'
    $fakeWslBin = Join-Path $tmpRoot 'System32'
    New-Item -ItemType Junction -Path $fallbackBin -Target (Split-Path -Parent $gitBash.Source) | Out-Null
    New-Item -ItemType Directory -Path $fakeWslBin | Out-Null
    New-Item -ItemType File -Path (Join-Path $fakeWslBin 'bash.exe') | Out-Null
    $launcherEnv = @{}
    foreach ($name in @('ProgramFiles', 'ProgramFiles(x86)', 'LocalAppData', 'Path')) {
      $launcherEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }
    try {
      foreach ($name in @('ProgramFiles', 'ProgramFiles(x86)', 'LocalAppData')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
      }
      $env:Path = "$fakeWslBin;$env:SystemRoot\System32;$fallbackBin"
      $fallbackOutput = & (Join-Path $installDir 'gos.cmd') version
      if ($LASTEXITCODE -ne 0 -or ($fallbackOutput -join "`n") -notmatch '^gos v[0-9]+\.[0-9]+\.[0-9]+') {
        Fail "gos.cmd did not skip WSL and preserve a metacharacter Git path: $fallbackOutput"
      }
      Pass 'gos.cmd skips WSL and quotes custom Git Bash paths'
    } finally {
      foreach ($name in $launcherEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $launcherEnv[$name], 'Process') }
      # Remove just the junction, never its Git installation target.
      [IO.Directory]::Delete($fallbackBin)
    }
  }

  & (Join-Path $installDir 'uninstall.ps1') -InstallDir $installDir -KeepPath
  if (Test-Path -LiteralPath $installDir) {
    Fail 'PowerShell uninstaller left install directory behind'
  }

  # A new process has no installer function scope, no GOS_HOME, and receives
  # no -InstallDir. The installed script must discover its own custom path.
  & $installer -InstallDir $installDir -NoPath -PackagePath $zipPath -ExpectedSha256 $zipSha256
  $env:GOS_HOME = $null
  $shellExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
  & $shellExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $installDir 'uninstall.ps1') -KeepPath
  if ($LASTEXITCODE -ne 0 -or (Test-Path -LiteralPath $installDir)) {
    Fail 'fresh-shell uninstaller did not remove its own custom directory'
  }
  Assert-File $zipPath
  Pass 'fresh-shell uninstaller finds its custom install directory without GOS_HOME or InstallDir'
  Pass 'PowerShell installer installs, updates, and uninstalls gos only'
} finally {
  foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process') }
  if (Test-Path -LiteralPath $tmpRoot) {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force
  }
}

& (Join-Path $PSScriptRoot 'windows-lifecycle.ps1')
