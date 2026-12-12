# Run with Windows PowerShell: powershell.exe -NoProfile -File tests\windows-installer.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('rmn-test-' + [guid]::NewGuid().ToString('N'))
# Construct non-ASCII characters without depending on Windows PowerShell 5.1's file encoding.
$unicode = -join @([char]0x0641, [char]0x0627, [char]0x0631, [char]0x0633, [char]0x06CC)
$package = Join-Path $root ("App's setup & (test) [brackets] !bang! 100% " + $unicode)
$temp = Join-Path $root 'temp'
$record = Join-Path $root 'record.txt'

function Assert-True($condition, $message) {
    if (-not $condition) { throw $message }
}

function Invoke-Launcher([int]$stubExitCode) {
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $env:ComSpec
    # A relative command avoids interpolating the special-character path into cmd source.
    $start.Arguments = '/d /v:on /c Install-RMN.bat'
    $start.WorkingDirectory = $package
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['TEMP'] = $temp
    $start.EnvironmentVariables['TMP'] = $temp
    $start.EnvironmentVariables['RMN_TEST_RECORD'] = $record
    $start.EnvironmentVariables['RMN_TEST_EXIT'] = [string]$stubExitCode
    $process = [Diagnostics.Process]::Start($start)
    $process.StandardInput.WriteLine('')
    $process.StandardInput.Close()
    $output = $process.StandardOutput.ReadToEnd() + $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    return @{ ExitCode = $process.ExitCode; Output = $output }
}

try {
    New-Item -ItemType Directory -Path $package, $temp -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'Install-RMN.bat') -Destination $package
    $stale = Join-Path $temp 'rmn_run.ps1'
    Set-Content -LiteralPath $stale -Value 'old temporary file'
    $stub = @'
param([switch]$Update)
Set-Content -LiteralPath $env:RMN_TEST_RECORD -Value @($MyInvocation.MyCommand.Path, $Update.IsPresent) -Encoding UTF8
exit [int]$env:RMN_TEST_EXIT
'@
    Set-Content -LiteralPath (Join-Path $package 'rmn-installer.ps1') -Value $stub -Encoding ASCII
    foreach ($code in @(0, 37)) {
        $result = Invoke-Launcher $code
        Assert-True ($result.ExitCode -eq $code) "Expected exit $code, got $($result.ExitCode): $($result.Output)"
        $lines = @(Get-Content -LiteralPath $record -Encoding UTF8)
        Assert-True ($lines[0] -ceq (Join-Path $package 'rmn-installer.ps1')) 'Installer path was not passed intact.'
        Assert-True ($lines[1] -eq 'True') 'The -Update switch was not passed.'
        if ($code -eq 0) {
            Assert-True ($result.Output -match 'Installation finished successfully') 'Missing success message.'
        } else {
            Assert-True ($result.Output -match 'Error code: 37') 'Missing failure code.'
        }
        Assert-True ((Get-Content -LiteralPath $stale -Raw).Trim() -eq 'old temporary file') 'Launcher modified a stale temporary script.'
    }

    # A missing installer must be reported as a failure, not a successful launch.
    Remove-Item -LiteralPath (Join-Path $package 'rmn-installer.ps1')
    $result = Invoke-Launcher 0
    Assert-True ($result.ExitCode -ne 0) 'Missing installer unexpectedly succeeded.'
    Assert-True ($result.Output -match 'Installation encountered errors') 'Missing failure message for absent installer.'

    # Exercise the actual installer's safe preflight, without changing the user profile.
    Copy-Item -LiteralPath (Join-Path $repo 'rmn-installer.ps1') -Destination $package -Force
    New-Item -ItemType Directory -Path (Join-Path $package 'player') -Force | Out-Null
    $result = Invoke-Launcher 0
    Assert-True ($result.ExitCode -eq 1) "Expected preflight failure: $($result.Output)"
    Assert-True ($result.Output -match 'mpv.exe not found in player folder') "Did not reach mpv preflight: $($result.Output)"
    Assert-True ($result.Output -notmatch 'Bundled player folder not found|ParserError') 'Special-character path was misinterpreted.'

    # Run the real copy functions in isolation, with fake files and no user-profile changes.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'rmn-installer.ps1'), [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) 'Installer has PowerShell syntax errors.'
    foreach ($name in @('Write-Status', 'Copy-PlayerFiles', 'Install-ConfigFiles')) {
        $definition = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | Where-Object Name -eq $name | Select-Object -First 1
        Assert-True ($null -ne $definition) "Missing function $name"
        Invoke-Expression $definition.Extent.Text
    }
    function Fix-ThumbfastConfig {}
    $ScriptDir = $package
    $BundledPlayerDir = Join-Path $package 'player'
    $PackageConfigDir = Join-Path $package 'config'
    $InstallDir = Join-Path $root 'install'
    $ConfigDir = Join-Path $root 'config-output'
    New-Item -ItemType Directory -Path (Join-Path $InstallDir 'portable_config'), (Join-Path $PackageConfigDir 'script-opts'), (Join-Path $PackageConfigDir 'fonts'), (Join-Path $PackageConfigDir 'scripts\uosc') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $BundledPlayerDir 'mpv.exe') -Value 'fake player'
    foreach ($file in @('mpv.conf', 'script-opts\test.conf', 'fonts\test.ttf', 'scripts\test.lua', 'scripts\uosc\test.lua')) {
        Set-Content -LiteralPath (Join-Path $PackageConfigDir $file) -Value 'test'
    }
    Set-Content -LiteralPath (Join-Path $ScriptDir 'update-rmn.ps1') -Value '# test'
    Assert-True (Copy-PlayerFiles) 'Player copy failed.'
    Install-ConfigFiles
    foreach ($file in @('mpv.conf', 'script-opts\test.conf', 'fonts\test.ttf', 'scripts\test.lua', 'scripts\uosc\test.lua', 'update-rmn.ps1')) {
        Assert-True (Test-Path -LiteralPath (Join-Path $ConfigDir $file)) "Configuration file not copied: $file"
    }
    Assert-True (Test-Path -LiteralPath (Join-Path $InstallDir 'mpv.exe')) 'Player not copied.'
    Write-Host 'Windows installer path tests passed.'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
