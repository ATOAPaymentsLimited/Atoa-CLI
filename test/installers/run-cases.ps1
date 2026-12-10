#Requires -Version 5.1
# Runs the BUD-219 installer cases for install.ps1 on Windows. Each case runs the installer
# in a fresh powershell / pwsh process, the way `irm ... | iex` runs for a customer, with its
# own TEMP, LOCALAPPDATA and install directory. The User PATH is put back after every case.
#
#   -Fixtures    URL of the make-fixtures.sh output (on 127.0.0.1); -FixtureDir is the same
#                folder on disk, where this script adds the sets that change what is inside the
#                .zip (N5 unsigned, N6 another publisher, N7 modified after signing, N12 no atoa.exe)
#   -Tag         the release under test
#   -Base        where P1-P6 install from (https://cli.atoa.me on release runs); default: the
#                fixture's good/ tree. Every other case uses the fixtures.
#   -Shell       powershell (5.1) or pwsh (7) for the installer runs
#   -Require     cases that must not skip ('all', or case ids); a skipped required case fails
#
# Runs P1-P15 (P11: the shadow warning; reusing a real npm install's credentials is a manual
# QA check), N1, N5-N7, N9, N11-N14, N18 and N19. The Linux / macOS cases are in run-cases.sh;
# N15 and N17 are checked by binaries.yml. N6 needs an elevated session, to trust its
# throwaway certificate machine-wide; the certificate and its key are removed after.
# Prints PASS / FAIL / SKIP per case and exits 1 if any case fails, 0 otherwise.
param(
  [Parameter(Mandatory = $true)][string]$Fixtures,
  [Parameter(Mandatory = $true)][string]$FixtureDir,
  [Parameter(Mandatory = $true)][string]$Tag,
  [string]$Base = '',
  [ValidateSet('powershell', 'pwsh')][string]$Shell = 'powershell',
  [string[]]$Require = @()
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$good = "$Fixtures/good"
if (-not $Base) { $Base = $good }
$PrevTag = "$(Invoke-RestMethod "$Fixtures/second-version")".Trim() # the fixture's second version
$asset = 'atoa-windows-x64.zip'
$expected = ($Tag.TrimStart('v') -split '-')[0] # the binary reports package.json's version, without -rc.N
$work = Join-Path ([IO.Path]::GetTempPath()) ('atoa-cases-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
$savedPath = $envKey.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
$savedKind = if ($null -ne $savedPath) { $envKey.GetValueKind('Path') } else { $null }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator)
$script:failed = 0
$script:r = $null

# Maps a file the way Windows maps a running .exe: it can be renamed but not overwritten or deleted.
Add-Type -Namespace AtoaTest -Name Image -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
[DllImport("kernel32.dll")]
public static extern bool FreeLibrary(IntPtr module);
'@

function Get-UserPath { $envKey.GetValue('Path', '', 'DoNotExpandEnvironmentNames') }
function Set-UserPath([string]$Value) { $envKey.SetValue('Path', $Value, 'ExpandString') }
# Puts the User PATH back, then sets and clears a User variable so Windows broadcasts
# WM_SETTINGCHANGE and nothing keeps a test PATH.
function Restore-UserPath {
  if ($null -eq $savedPath) { $envKey.DeleteValue('Path', $false) } else { $envKey.SetValue('Path', $savedPath, $savedKind) }
  [Environment]::SetEnvironmentVariable('ATOA_TEST_PATH_REFRESH', '1', 'User')
  [Environment]::SetEnvironmentVariable('ATOA_TEST_PATH_REFRESH', $null, 'User')
}

# Everything in the case folder, PATH left alone, the release's own installer from the fixtures.
function Get-CaseEnv {
  @{ TEMP = "$C\tmp"; TMP = "$C\tmp"; LOCALAPPDATA = "$C\lad"; ATOA_DOWNLOAD_URL = $good; ATOA_INSTALL_DIR = "$C\bin"; ATOA_NO_MODIFY_PATH = '1' }
}

# Runs the installer at $Url in a new process: `irm | iex`, or with -Arguments the documented
# scriptblock form. -Prefix runs first in that process; -Wrap wraps the run ({run} marks where).
# stdout and stderr are read raw from the process, errors rendered as plain NormalView text
# (pwsh 7 otherwise uses ConciseView and ANSI colour), and checks match single-spaced text.
function Invoke-Install([string]$Url, [hashtable]$Vars, [string]$Arguments = '', [string]$Prefix = '', [string]$Wrap = '{run}') {
  $render = '$ErrorView = ''NormalView''; if (Get-Variable PSStyle -ErrorAction SilentlyContinue) { $PSStyle.OutputRendering = ''PlainText'' }'
  $sets = foreach ($name in $Vars.Keys) { "`$env:$name = '$($Vars[$name] -replace "'", "''")'" }
  $run = if ($Arguments) { "& ([scriptblock]::Create((irm '$Url'))) $Arguments" } else { "irm '$Url' | iex" }
  $command = (@($render) + @($sets) + @($Prefix, $Wrap.Replace('{run}', $run)) | Where-Object { $_ }) -join '; '
  if ($command.Contains('"')) { throw "test bug: a double quote in the child command would break its quoting: $command" }
  $start = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoProfile -NonInteractive -Command `"$command`""
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  $child = [Diagnostics.Process]::Start($start)
  $stderr = $child.StandardError.ReadToEndAsync()
  $stdout = $child.StandardOutput.ReadToEnd()
  $child.WaitForExit()
  $text = ($stdout + "`n" + $stderr.Result) -replace "$([char]27)\[[0-9;?]*[A-Za-z]", ''
  $script:r = [pscustomobject]@{ Exit = $child.ExitCode; Out = ($text -replace '\s+', ' ') }
}

function Test-Output([string]$Text) { if (-not $r.Out.Contains($Text)) { "output lacks '$Text'" } }
function Test-Downloaded([string]$Version) { Test-Output "($Version)" }
function Test-Installed([string]$Exe) {
  $v = (& $Exe --version | Out-String).Trim()
  if ($v -ne $expected) { return "$Exe --version printed '$v', expected $expected" }
  & $Exe --help | Out-Null
  if ($LASTEXITCODE -ne 0) { return "$Exe --help failed" }
}
function Add-Existing { Set-Content -Path "$C\bin\atoa.exe" -Value 'sentinel' }

# Every negative case: non-zero exit, the expected message, the existing install untouched and
# no temporary download folder left behind.
function Test-Refused([string]$Text = '') {
  if ($r.Exit -eq 0) { return 'exit 0' }
  if ($Text -and -not $r.Out.Contains($Text)) { return "output lacks '$Text'" }
  if ((Get-Content -Path "$C\bin\atoa.exe" -Raw).Trim() -ne 'sentinel') { return 'existing install changed' }
  if (Get-ChildItem -Path "$C\tmp" -Filter 'atoa-install-*') { return 'temporary files left in TEMP' }
}

function Test-Case([string]$Id, [string]$Title, [scriptblock]$Body) {
  $script:C = Join-Path $work $Id
  foreach ($sub in 'tmp', 'lad', 'bin') { New-Item -ItemType Directory -Path "$C\$sub" | Out-Null }
  $script:r = $null
  try { $verdict = & $Body } catch { $verdict = "error: $($_.Exception.Message)" } finally { Restore-UserPath }
  $verdict = @($verdict | Where-Object { $_ }) -join '; '
  if ($verdict.StartsWith('SKIP ') -and ($Require -contains 'all' -or $Require -contains $Id)) {
    $verdict = "required case skipped: $($verdict.Substring(5))"
  }
  if (-not $verdict) { Write-Output "PASS $Id $Title" }
  elseif ($verdict.StartsWith('SKIP ')) { Write-Output "SKIP $Id $($Title): $($verdict.Substring(5))" }
  else {
    Write-Output "FAIL $Id $($Title): $verdict"
    if ($r) { Write-Output "    | exit $($r.Exit): $($r.Out)" }
    $script:failed++
  }
}

# Removes the Authenticode signature: truncate the certificate table, clear its PE directory entry.
function Remove-Signature([string]$Exe) {
  $bytes = [IO.File]::ReadAllBytes($Exe)
  $pe = [BitConverter]::ToInt32($bytes, 0x3C)
  $dataDirs = $pe + 24 + $(if ([BitConverter]::ToUInt16($bytes, $pe + 24) -eq 0x20B) { 112 } else { 96 })
  $security = $dataDirs + 4 * 8
  $offset = [BitConverter]::ToInt32($bytes, $security)
  [Array]::Clear($bytes, $security, 8)
  [IO.File]::WriteAllBytes($Exe, $bytes)
  $stream = [IO.File]::Open($Exe, 'Open')
  try { $stream.SetLength($offset) } finally { $stream.Close() }
}

# A copy of the release's .zip under <FixtureDir>\<Name>\<Tag>, changed by $Change (given the
# unpacked atoa.exe), with a SHA256SUMS that matches it.
function New-ZipFixture([string]$Name, [scriptblock]$Change) {
  $dir = Join-Path $FixtureDir "$Name\$Tag"
  $stage = Join-Path $work "stage-$Name"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Expand-Archive -Path (Join-Path $FixtureDir "good\$Tag\$asset") -DestinationPath $stage
  & $Change (Join-Path $stage 'atoa.exe')
  Compress-Archive -Path "$stage\*" -DestinationPath "$dir\$asset" -Force
  $hash = (Get-FileHash "$dir\$asset" -Algorithm SHA256).Hash.ToLower()
  [IO.File]::WriteAllText("$dir\SHA256SUMS", "$hash  $asset`n")
}

$cert = $null
New-Item -ItemType Directory -Path $work | Out-Null
try {
  New-ZipFixture w5 { param($exe) Remove-Signature $exe }
  New-ZipFixture w7 { param($exe)
    $bytes = [IO.File]::ReadAllBytes($exe)
    $bytes[[int]($bytes.Length / 2)] = $bytes[[int]($bytes.Length / 2)] -bxor 1
    [IO.File]::WriteAllBytes($exe, $bytes)
  }
  New-ZipFixture w12 { param($exe) Remove-Item $exe; Set-Content -Path (Join-Path (Split-Path $exe) 'README.txt') -Value 'no binary' }
  if ($isAdmin) {
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Atoa Test Publisher, O=Not Atoa' `
      -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddHours(1) -KeyExportPolicy NonExportable
    foreach ($storeName in 'Root', 'TrustedPublisher') {
      $store = New-Object Security.Cryptography.X509Certificates.X509Store $storeName, 'LocalMachine'
      $store.Open('ReadWrite'); $store.Add($cert); $store.Close()
    }
    New-ZipFixture w6 { param($exe) Remove-Signature $exe; Set-AuthenticodeSignature -FilePath $exe -Certificate $cert | Out-Null }
  }

  Write-Output "install.ps1 cases: $Tag (P1-P6 from $Base) in $Shell"
  $url = "$good/$Tag/install.ps1"
  $latestUrl = "$good/latest/install.ps1"
  # P1-P6: the installer and files from -Base.
  $baseUrl = "$Base/$Tag/install.ps1"
  function Get-BaseEnv { $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = $Base; $vars }

  Test-Case P1 'fresh install, default location' {
    $vars = Get-BaseEnv; $vars.Remove('ATOA_INSTALL_DIR'); $vars.Remove('ATOA_NO_MODIFY_PATH')
    Invoke-Install $baseUrl $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Installed "$C\lad\Atoa\bin\atoa.exe"
  }
  Test-Case P2 're-run upgrades in place, one PATH entry' {
    $vars = Get-BaseEnv; $vars.Remove('ATOA_NO_MODIFY_PATH')
    foreach ($run in 1, 2) { Invoke-Install $baseUrl $vars; if ($r.Exit -ne 0) { return "run $($run): exit $($r.Exit)" } }
    $n = @((Get-UserPath) -split ';' | Where-Object { $_ -eq "$C\bin" }).Count
    if ($n -ne 1) { return "User PATH has $n entries for $C\bin" }
  }
  Test-Case P3 'ATOA_VERSION pinned to the release' {
    $vars = Get-BaseEnv; $vars.ATOA_VERSION = $Tag
    Invoke-Install $baseUrl $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Downloaded $Tag
    Test-Installed "$C\bin\atoa.exe"
  }
  Test-Case P4 'install dir with a space' {
    $vars = Get-BaseEnv; $vars.Remove('ATOA_NO_MODIFY_PATH'); $vars.ATOA_INSTALL_DIR = "$C\my tools\bin"
    Invoke-Install $baseUrl $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    if (((Get-UserPath) -split ';') -notcontains "$C\my tools\bin") { return 'install dir not in User PATH' }
    Test-Installed "$C\my tools\bin\atoa.exe"
  }
  Test-Case P5 'ATOA_NO_MODIFY_PATH=1' {
    $before = Get-UserPath
    Invoke-Install $baseUrl (Get-BaseEnv)
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    if ((Get-UserPath) -ne $before) { return 'User PATH changed' }
    Test-Output "Installed atoa -> $C\bin\atoa.exe"
  }
  Test-Case P6 'new terminal finds atoa' {
    $vars = Get-BaseEnv; $vars.Remove('ATOA_NO_MODIFY_PATH')
    Invoke-Install $baseUrl $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    $probe = '$env:Path = [Environment]::GetEnvironmentVariable(''Path'', ''Machine'') + '';'' + [Environment]::GetEnvironmentVariable(''Path'', ''User''); (Get-Command atoa -CommandType Application | Select-Object -First 1).Source'
    $found = (& $Shell -NoProfile -NonInteractive -Command $probe | Out-String).Trim()
    if ($found -ne "$C\bin\atoa.exe") { return "a new terminal resolves atoa to '$found'" }
  }
  Test-Case P7 'attestation verifies on the installed binary' {
    if (-not $env:GH_TOKEN) { return 'SKIP needs GH_TOKEN' }
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { return 'SKIP needs gh' }
    $ErrorActionPreference = 'Continue'
    Invoke-Install $url (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    $repo = if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { 'ATOAPaymentsLimited/Atoa-CLI' }
    $verify = gh attestation verify "$C\bin\atoa.exe" -R $repo --signer-workflow "$repo/.github/workflows/binaries.yml" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return "gh attestation verify failed: $verify" }
  }
  Test-Case P8 'upgrade while atoa.exe is running' {
    Invoke-Install $url (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "first run: exit $($r.Exit)" }
    $image = [AtoaTest.Image]::LoadLibraryExW("$C\bin\atoa.exe", [IntPtr]::Zero, 0x20) # LOAD_LIBRARY_AS_IMAGE_RESOURCE
    if ($image -eq [IntPtr]::Zero) { return 'SKIP could not map atoa.exe like a running process' }
    try {
      Invoke-Install $url (Get-CaseEnv)
      if ($r.Exit -ne 0) { return "upgrade while in use: exit $($r.Exit)" }
      if (-not (Get-ChildItem -Path "$C\bin" -Filter 'atoa.exe.old-*')) { return 'in-use copy was not renamed aside' }
    } finally { [AtoaTest.Image]::FreeLibrary($image) | Out-Null }
    Invoke-Install $url (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "next run: exit $($r.Exit)" }
    if (Get-ChildItem -Path "$C\bin" -Filter 'atoa.exe.old-*') { return 'old copy not removed by the next run' }
  }
  Test-Case P9 '%VAR% entry in the User PATH kept' {
    $entry = '%USERPROFILE%\atoa-var-test'
    Set-UserPath ("$entry;" + (Get-UserPath))
    $vars = Get-CaseEnv; $vars.Remove('ATOA_NO_MODIFY_PATH')
    Invoke-Install $url $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    if ($envKey.GetValueKind('Path') -ne 'ExpandString') { return "User PATH is now $($envKey.GetValueKind('Path'))" }
    if (((Get-UserPath) -split ';') -notcontains $entry) { return "$entry was expanded or dropped" }
    if (((Get-UserPath) -split ';') -notcontains "$C\bin") { return "$C\bin was not added to the User PATH" }
  }
  Test-Case P10 'irm | iex failure: exit 1, caller session continues' {
    $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = 'http://example.com'
    Invoke-Install $url $vars
    if ($r.Exit -ne 1) { return "powershell -c exited $($r.Exit), expected 1" }
    Invoke-Install $url $vars -Wrap 'try { {run} } catch { }; ''still-alive'''
    Test-Output 'still-alive'
  }
  Test-Case P11 'npm-installed atoa first on PATH: warning' {
    New-Item -ItemType Directory -Path "$C\npm" | Out-Null
    Set-Content -Path "$C\npm\atoa.cmd" -Value '@echo 0.3.0'
    Set-UserPath ("$C\npm;" + (Get-UserPath))
    Invoke-Install $url (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Output "new terminals will run $C\npm\atoa.cmd first"
  }
  Test-Case P12 'downgrade, then back to latest' {
    $latest = "$(Invoke-RestMethod "$good/latest/VERSION")".Trim()
    $vars = Get-CaseEnv; $vars.ATOA_VERSION = $PrevTag
    Invoke-Install $url $vars
    if ($r.Exit -ne 0) { return "downgrade: exit $($r.Exit)" }
    Test-Downloaded $PrevTag
    Invoke-Install $latestUrl (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "back to latest: exit $($r.Exit)" }
    Test-Downloaded $latest
  }
  Test-Case P13 'versioned installer, no arguments' {
    Invoke-Install "$good/$PrevTag/install.ps1" (Get-CaseEnv)
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Downloaded $PrevTag
  }
  Test-Case P14 'latest installer with -Version' {
    foreach ($given in $PrevTag.TrimStart('v'), $PrevTag) {
      Invoke-Install $latestUrl (Get-CaseEnv) -Arguments "-Version $given"
      if ($r.Exit -ne 0) { return "-Version $($given): exit $($r.Exit)" }
      Test-Downloaded $PrevTag
    }
  }
  Test-Case P15 '-Version > ATOA_VERSION > stamped tag' {
    $vars = Get-CaseEnv; $vars.ATOA_VERSION = $Tag
    Invoke-Install $latestUrl $vars -Arguments "-Version $PrevTag"
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Downloaded $PrevTag
    Invoke-Install "$good/$PrevTag/install.ps1" $vars
    if ($r.Exit -ne 0) { return "exit $($r.Exit)" }
    Test-Downloaded $Tag
  }

  # Negative cases install the pinned release from a tampered tree over an existing install.
  function Invoke-Tampered([string]$Name, [string]$Prefix = '') {
    Add-Existing
    $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = "$Fixtures/$Name"; $vars.ATOA_VERSION = $Tag
    Invoke-Install $url $vars -Prefix $Prefix
  }
  Test-Case N1 'archive byte flipped' { Invoke-Tampered n1; Test-Refused 'checksum verification failed' }
  Test-Case N5 'unsigned atoa.exe' { Invoke-Tampered w5; Test-Refused 'Authenticode signature not valid (status: NotSigned)' }
  Test-Case N6 'atoa.exe signed by another publisher' {
    if (-not $isAdmin) { return 'SKIP needs an elevated session to trust the test certificate' }
    Invoke-Tampered w6; Test-Refused "signed by 'CN=Atoa Test Publisher, O=Not Atoa', not Atoa Payments Limited"
  }
  Test-Case N7 'atoa.exe modified after signing' { Invoke-Tampered w7; Test-Refused 'Authenticode signature not valid (status: HashMismatch)' }
  Test-Case N9 'plain HTTP mirror' {
    Add-Existing
    $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = 'http://example.com'
    Invoke-Install $url $vars
    Test-Refused 'must be an https:// URL'
  }
  Test-Case N11 'archive not in SHA256SUMS' { Invoke-Tampered n11; Test-Refused "$asset not listed in SHA256SUMS" }
  Test-Case N12 'zip without atoa.exe' { Invoke-Tampered w12; Test-Refused "atoa.exe not found in $asset" }
  Test-Case N13 'install dir not writable' {
    # Refused after verification, with the existing atoa.exe kept: nothing may be written,
    # renamed or deleted in the install dir.
    Add-Existing
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    icacls "$C\bin" /deny "$($me):(DE,DC,WD,AD)" | Out-Null
    icacls "$C\bin\atoa.exe" /deny "$($me):(D,WD)" | Out-Null
    try {
      Invoke-Install $url (Get-CaseEnv)
    } finally {
      icacls "$C\bin\atoa.exe" /remove:d $me | Out-Null
      icacls "$C\bin" /remove:d $me | Out-Null
    }
    Test-Output 'Checksum OK.'
    Test-Refused 'atoa install: could not install'
  }
  Test-Case N14 'Constrained Language Mode' {
    Invoke-Tampered n1 -Prefix '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'''
    Test-Refused 'PowerShell is in ConstrainedLanguage mode'
  }
  Test-Case N18 'bad version or option' {
    Add-Existing
    $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = 'http://127.0.0.1:9' # nothing listens: any download would fail differently
    foreach ($bad in '1.2', '1.0.0/../x') {
      $vars.ATOA_VERSION = $bad
      Invoke-Install $url $vars
      $why = Test-Refused "invalid version '$bad'"
      if ($why) { return "ATOA_VERSION=$($bad): $why" }
    }
    $vars.Remove('ATOA_VERSION')
    foreach ($bad in '-Bogus 1', '-Version') {
      Invoke-Install $latestUrl $vars -Arguments $bad
      $why = Test-Refused
      if (-not $why -and $r.Out.Contains('Downloading')) { $why = 'started a download' }
      if ($why) { return "$($bad): $why" }
    }
  }
  Test-Case N19 'latest/VERSION missing or malformed' {
    Add-Existing
    foreach ($name in 'n19-missing', 'n19-bad') {
      $vars = Get-CaseEnv; $vars.ATOA_DOWNLOAD_URL = "$Fixtures/$name"; $vars.ATOA_VERSION = 'latest'
      Invoke-Install $url $vars
      $why = Test-Refused "$Fixtures/$name/latest/VERSION"
      if ($why) { return "$($name): $why" }
    }
  }
} finally {
  Restore-UserPath
  $envKey.Close()
  if ($cert) { # each removal on its own, so one failure doesn't leave the others trusted
    foreach ($storeName in 'Root', 'TrustedPublisher') {
      try {
        $store = New-Object Security.Cryptography.X509Certificates.X509Store $storeName, 'LocalMachine'
        $store.Open('ReadWrite'); $store.Remove($cert); $store.Close()
      } catch { Write-Output "WARNING could not remove the N6 test certificate from LocalMachine\$($storeName): $_" }
    }
    try { Remove-Item -Path "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey }
    catch { Write-Output "WARNING could not delete the N6 test certificate and key: $_" }
  }
  Remove-Item -Recurse -Force -Path $work -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Output "$($script:failed) case(s) failed" }
# Explicit: the Actions powershell wrapper exits with $LASTEXITCODE, still set by the last child.
exit [int]($script:failed -gt 0)
