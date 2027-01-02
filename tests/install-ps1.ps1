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

# Sends https://gos.test/ requests to a loopback port, so the real HTTP stack
# answers without a certificate.
class LoopbackRequest : Net.IWebRequestCreate {
  [int]$Port
  static [Net.WebRequest]$Last
  [Net.WebRequest] Create([Uri]$Uri) {
    [LoopbackRequest]::Last = [Net.WebRequest]::Create("http://127.0.0.1:$($this.Port)$($Uri.PathAndQuery)")
    return [LoopbackRequest]::Last
  }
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

  & {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$null)
    foreach ($name in @('Open-HttpsResponse', 'Invoke-Download')) {
      $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
      if ($null -eq $definition) { Fail "could not load $name" }
      . ([scriptblock]::Create($definition.Extent.Text))
    }
    function Start-Sleep { param($Seconds) }

    $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $routes = @{
      '/file'      = '200 OK', 'Content-Length: 7', 'payload'
      '/hop1'      = '302 Found', 'Location: /file', ''
      '/downgrade' = '302 Found', "Location: http://127.0.0.1:$port/file", ''
      '/cut'       = '200 OK', 'Content-Length: 99', 'payload'
    }
    # The same file as asked for through a proxy.
    $routes["http://127.0.0.1:$port/file"] = $routes['/file']
    foreach ($hop in 2..6) { $routes["/hop$hop"] = '302 Found', "Location: /hop$($hop - 1)", '' }
    $server = [PowerShell]::Create().AddScript({
        param($Listener, $Routes)
        while ($true) {
          $client = $Listener.AcceptTcpClient()
          $reader = New-Object IO.StreamReader $client.GetStream()
          $status, $header, $body = $Routes[$reader.ReadLine().Split(' ')[1]]
          while ($reader.ReadLine()) { }
          $bytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`n$header`r`nConnection: close`r`n`r`n$body")
          $client.GetStream().Write($bytes, 0, $bytes.Length)
          $client.Close()
        }
      }).AddArgument($listener).AddArgument($routes)
    try {
      [void]$server.BeginInvoke()
      [void][Net.WebRequest]::RegisterPrefix('https://gos.test/', [LoopbackRequest]@{ Port = $port })
      $download = Join-Path $tmpRoot 'download'
      Invoke-Download -Uri 'https://gos.test/hop5' -OutFile $download
      if ([IO.File]::ReadAllText($download) -cne 'payload') { Fail 'five HTTPS redirects were not followed' }
      $refused = [ordered]@{
        "http://127.0.0.1:$port/file" = 'Refusing a non-HTTPS download'
        'https://gos.test/downgrade'  = 'Refusing a non-HTTPS download'
        'https://gos.test/hop6'       = 'Too many redirects'
        # PowerShell 7 reports a cut transfer itself, in its own words.
        'https://gos.test/cut'        = $(if ($PSVersionTable.PSVersion.Major -lt 6) { 'Incomplete download' } else { '' })
      }
      foreach ($uri in $refused.Keys) {
        $caught = $null
        try { Invoke-Download -Uri $uri -OutFile $download 3>$null } catch { $caught = $_.Exception.Message }
        if ($null -eq $caught -or -not $caught.Contains($refused[$uri])) { Fail "${uri}: expected '$($refused[$uri])', got '$caught'" }
      }
      Pass 'downloads follow up to five HTTPS redirects and refuse plain HTTP and cut transfers'

      # Inspect the request, not the wire: .NET versions differ on a proxy for loopback.
      $password = (New-Object Net.NetworkCredential '', 'pass').SecurePassword
      $credential = New-Object PSCredential 'user', $password
      foreach ($default in @(@('ProxyUseDefaultCredentials', $true), @('ProxyCredential', $credential))) {
        $PSDefaultParameterValues = @{ '*:Proxy' = "http://127.0.0.1:$port"; "Invoke-WebRequest:$($default[0])" = $default[1] }
        (Open-HttpsResponse -Uri 'https://gos.test/file').Close()
        $proxy = [LoopbackRequest]::Last.Proxy
        if ("$($proxy.GetProxy([Uri]'https://gos.test/'))" -cne "http://127.0.0.1:$port/") { Fail 'the Invoke-WebRequest proxy default was ignored' }
        $applied = if ($default[1] -is [PSCredential]) { $proxy.Credentials.UserName -ceq 'user' -and $proxy.Credentials.Password -ceq 'pass' } else { $proxy.UseDefaultCredentials }
        if (-not $applied) { Fail "the Invoke-WebRequest default $($default[0]) was ignored" }
      }
      Pass 'downloads use the proxy set for Invoke-WebRequest in PSDefaultParameterValues'
    } finally {
      $listener.Stop()
      $server.Dispose()
    }
  }

  # Expand-Archive itself refuses an entry outside its destination, so
  # install.ps1 has no check of its own for an unverified -PackagePath.
  & {
    $escapeName = 'gos-escape-' + [Guid]::NewGuid().ToString('N')
    $escaped = Join-Path ([IO.Path]::GetTempPath()) $escapeName
    $escapeZip = Join-Path $tmpRoot 'escape.zip'
    Copy-Item -LiteralPath $zipPath -Destination $escapeZip
    Add-Type -AssemblyName System.IO.Compression
    $zip = [IO.Compression.ZipFile]::Open($escapeZip, 'Update')
    $zip.CreateEntry("../../$escapeName").Open().Dispose()
    $zip.Dispose()
    try {
      & $installer -InstallDir (Join-Path $tmpRoot 'escape') -NoPath -PackagePath $escapeZip *>$null
    } catch { Write-Verbose 'Refusing the whole archive is fine too.' }
    if (Test-Path -LiteralPath $escaped) {
      Remove-Item -LiteralPath $escaped
      Fail 'a zip entry was extracted outside the staging directory'
    }
    Pass 'a zip entry cannot leave the staging directory'
  }

  # Run the actual entrypoint, not just the hash helper. Mock all network
  # access so a policy regression fails hermetically instead of downloading.
  & {
    $network = @{ Calls = 0 }
    function Invoke-MockDownload {
      $network.Calls++
      throw 'Unexpected network access in offline installer tests'
    }
    # An alias wins over the function that install.ps1 defines.
    Set-Alias Invoke-Download Invoke-MockDownload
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
    Set-Alias Invoke-Download Invoke-MockDownload
    function Invoke-MockDownload {
      param([string]$Uri, [string]$OutFile)
      $network.Calls++
      $leaf = $Uri.Split('/')[-1]
      $source = if ($leaf -eq 'gos-windows.zip') { $network.Package } else { Join-Path $network.Payload $leaf }
      Copy-Item -LiteralPath $source -Destination $OutFile
    }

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
      [Environment]::SetEnvironmentVariable('PATH', $savedPath, 'Process')
      foreach ($name in @('GOS_REQUIRE_ATTESTATION', 'GH_HOST', 'GOS_TEST_GH_LOG', 'GOS_TEST_GH_OUTPUT', 'GOS_TEST_GH_EXIT')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
      }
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
