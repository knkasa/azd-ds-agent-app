#requires -Version 5.1
<#
Offline tests of the real setup AST, not a reimplementation of its control flow.
No common.ps1 is loaded. Each scenario gets a command-empty runspace containing
only strict mocks. In-memory execution also works under a Restricted policy;
neither the production #requires 7 script nor any executable is launched.
#>
[CmdletBinding()]
param([string]$SetupScriptPath = (Join-Path $PSScriptRoot '../setup-deployment.ps1'))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tokens = $null; $parseErrors = $null
$setupAst = [Management.Automation.Language.Parser]::ParseFile($SetupScriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors.Message -join '; ') }
if (-not $setupAst.ParamBlock -or $setupAst.BeginBlock -or $setupAst.ProcessBlock -or
    $setupAst.DynamicParamBlock -or $setupAst.EndBlock.Traps) {
    throw 'Unexpected setup AST structure; review the offline sandbox before executing it.'
}
$statements = @($setupAst.EndBlock.Statements)
if ($statements[0].Extent.Text -cne ". (Join-Path `$PSScriptRoot 'common.ps1')") {
    throw 'Only the exact common.ps1 dot-source may be removed from the real setup AST.'
}
$body = ($statements | Select-Object -Skip 1 | ForEach-Object { $_.Extent.Text }) -join "`n"
# A dynamically created scriptblock inherits the test's lexical script root,
# not the production file's directory. Inject it explicitly AFTER ParamBlock.
$setupSource = $setupAst.ParamBlock.Extent.Text + "`n" +
    '$PSScriptRoot = $script:SetupScriptRoot' + "`n" + $body
$checkedAst = [Management.Automation.Language.Parser]::ParseInput($setupSource, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors.Message -join '; ') }
$allowedCommands = @('Join-Path', 'Test-Path', 'Get-Command', 'Assert-Command', 'Invoke-Native',
    'Invoke-LocalTool', 'Push-Location', 'Pop-Location', 'Write-Host', 'Get-PythonEnvironmentPath')
foreach ($command in $checkedAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)) {
    if ($command.GetCommandName() -cnotin $allowedCommands -or
        $command.InvocationOperator -ne [Management.Automation.Language.TokenKind]::Unknown) {
        throw "Unmocked/dynamic command in setup AST: $($command.Extent.Text)"
    }
}
if ($checkedAst.FindAll({ param($node) $node -is [Management.Automation.Language.InvokeMemberExpressionAst] }, $true).Count) {
    throw 'Setup gained a method invocation; review it for unmocked I/O first.'
}

$script:setupAssertions = 0
$script:setupScenarios = 0
function Assert-SetupTest {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Deployment setup test failed: $Message" }
    $script:setupAssertions++
}

$sandbox = @'
param($Configuration, [string]$SetupSource, [string]$ActualScriptsRoot)
$ErrorActionPreference = 'Stop'
$ExecutionContext.SessionState.Applications.Clear()
$ExecutionContext.SessionState.Scripts.Clear()
$script:Configuration = $Configuration
$script:SetupScriptRoot = $ActualScriptsRoot
$script:RepositoryRoot = $Configuration.Root
$script:Events = [Collections.Generic.List[object]]::new()
$script:Messages = [Collections.Generic.List[string]]::new()
$script:LocationDepth = 0

function Join-Path {
    param([string]$Path, [string]$ChildPath)
    return [IO.Path]::Combine($Path, $ChildPath).Replace('/', [IO.Path]::DirectorySeparatorChar)
}
function Get-PythonEnvironmentPath {
    # The real shared selector is covered by offline.tests.ps1; this sandbox tests setup only.
    return $Configuration.Venv
}
function Assert-Arguments {
    param([string[]]$Actual, [string[]]$Expected)
    if ($Actual.Count -ne $Expected.Count) { throw 'Unexpected argument count at mocked boundary.' }
    for ($index = 0; $index -lt $Expected.Count; $index++) {
        if ($Actual[$index] -cne $Expected[$index]) { throw "Unexpected argument at mocked boundary: $index" }
    }
}
function Add-Event {
    param([string]$Kind, [string]$Command, [string[]]$Arguments, [string]$Operation)
    $script:Events.Add([pscustomobject]@{ Kind = $Kind; Command = $Command; Arguments = $Arguments; Operation = $Operation })
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    if (-not $Configuration.Paths.ContainsKey($LiteralPath)) { throw "Unexpected filesystem query: $LiteralPath" }
    Add-Event 'path' $LiteralPath @($PathType) ''
    $kind = $Configuration.Paths[$LiteralPath]
    return $kind -ne 'Missing' -and (-not $PathType -or $kind -ceq $PathType)
}
function Get-Command {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -cnotin @('py', 'python3.12', 'python') -or $ErrorAction -cne 'SilentlyContinue') {
        throw 'Unexpected command discovery; no executable may be resolved.'
    }
    Add-Event 'discover' $Name @() ''
    if ($Name -cin $Configuration.Commands) { return [pscustomobject]@{ Name = $Name } }
}
function Assert-Command {
    param([string]$Name)
    if ($Name -cne $Configuration.ExplicitPython) { throw 'Unexpected explicit command check.' }
    Add-Event 'assert-command' $Name @() ''
    if (-not $Configuration.ExplicitAvailable) { throw 'Mock explicit interpreter missing' }
}
function Invoke-Native {
    param([string]$Command, [string[]]$Arguments, [string]$Operation, [switch]$AllowFailure)
    if (-not $AllowFailure) { throw 'Version/pip probing must explicitly allow a nonzero result.' }
    $expectedArguments = @('-c', 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)')
    if ($Operation -ceq 'Check installed Python 3.12 launcher') {
        if ($Command -cne $Configuration.Launcher) { throw 'Unexpected launcher process.' }
        $expectedArguments = $Configuration.LauncherPrefix + $expectedArguments
    }
    elseif ($Operation -cin @('Check existing deployment environment Python version', 'Verify created deployment Python environment')) {
        if ($Command -cne $Configuration.Python) { throw 'Unexpected environment interpreter.' }
    }
    elseif ($Operation -ceq 'Check deployment virtual environment pip') {
        if ($Command -cne $Configuration.Python) { throw 'Pip must be probed only through the selected interpreter.' }
        $expectedArguments = @('-m', 'pip', '--version')
    }
    else { throw 'Unexpected native operation; real processes are forbidden.' }
    Assert-Arguments $Arguments $expectedArguments
    Add-Event 'native' $Command $Arguments $Operation
    $exitCode = if ($Operation -ceq $Configuration.FailOperation) { 17 } else { 0 }
    return @{ ExitCode = $exitCode; Output = '' }
}
function Invoke-LocalTool {
    param([string]$Command, [string[]]$Arguments, [string]$Operation)
    if ($Operation -ceq 'Create repository-root deployment Python environment') {
        if ($Command -cne $Configuration.Launcher) { throw 'Unexpected creation launcher.' }
        $expected = $Configuration.LauncherPrefix + @('-m', 'venv', $Configuration.Venv)
    }
    else {
        if ($Command -cne $Configuration.Python) { throw 'Only the selected environment may receive packages/imports.' }
        if ($Operation -ceq 'Install deployment-only SDK dependencies') {
            $expected = @('-m', 'pip', '--isolated', '--require-virtualenv', 'install',
                '--disable-pip-version-check', '-r', $Configuration.Requirements)
        }
        elseif ($Operation -ceq 'Check installed deployment dependencies') { $expected = @('-m', 'pip', 'check') }
        elseif ($Operation -ceq 'Verify backend SDK imports without Azure access') {
            if ($script:LocationDepth -ne 1) { throw 'Import check must use the backend directory.' }
            $expected = @('-c', 'from src.clients import create_clients; assert callable(create_clients)')
        }
        else { throw 'Unexpected local tool; installs, authentication and Azure are forbidden.' }
    }
    Assert-Arguments $Arguments $expected
    Add-Event 'local' $Command $Arguments $Operation
    if ($Operation -ceq $Configuration.FailOperation) { throw "Mock failure: $Operation" }
}
function Push-Location {
    param([string]$Path)
    if ($Path -cne (Join-Path $script:RepositoryRoot 'apps/backend') -or $script:LocationDepth -ne 0) {
        throw 'Unexpected working directory change.'
    }
    $script:LocationDepth++
    Add-Event 'push' $Path @() ''
}
function Pop-Location {
    if ($script:LocationDepth -ne 1) { throw 'Unbalanced location cleanup.' }
    $script:LocationDepth--
    Add-Event 'pop' '' @() ''
}
function Write-Host {
    param([string]$Object)
    $script:Messages.Add($Object)
}
$failure = $null
try { & ([scriptblock]::Create($SetupSource)) -PythonExecutable $Configuration.ExplicitPython }
catch { $failure = $_.Exception.Message }
[pscustomobject]@{
    Error = $failure; Events = $script:Events.ToArray()
    Messages = $script:Messages.ToArray(); LocationDepth = $script:LocationDepth
}
'@

$actualScriptsRoot = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($SetupScriptPath))
# Deliberately contains spaces and does not need to exist. Nothing touches it.
$fakeRoot = [IO.Path]::Combine($actualScriptsRoot, 'not-created deployment sandbox')
function New-SetupConfiguration {
    param([string]$EnvironmentName = '.venv', [switch]$Active)
    $venv = [IO.Path]::Combine($fakeRoot, $EnvironmentName)
    $requirements = [IO.Path]::Combine($actualScriptsRoot, 'requirements-deployment.txt')
    $python = [IO.Path]::Combine($venv, 'Scripts', 'python.exe')
    $posixPython = [IO.Path]::Combine($venv, 'bin', 'python')
    $paths = @{}
    $paths[$requirements] = 'Leaf'; $paths[$venv] = 'Missing'
    if ($Active) { $paths[$venv] = 'Container' }
    $paths[[IO.Path]::Combine($venv, 'pyvenv.cfg')] = 'Leaf'
    $paths[$python] = 'Leaf'; $paths[$posixPython] = 'Missing'
    return @{
        Root = $fakeRoot; Venv = $venv; Requirements = $requirements; Python = $python
        Paths = $paths; Commands = @('py', 'python3.12', 'python')
        Launcher = 'py'; LauncherPrefix = @('-3.12'); ExplicitPython = ''
        ExplicitAvailable = $true; FailOperation = ''
        ActiveEnvironment = $(if ($Active) { $venv } else { '' })
    }
}
function Invoke-SetupScenario {
    param([hashtable]$Configuration)
    $initialState = [Management.Automation.Runspaces.InitialSessionState]::Create()
    $initialState.LanguageMode = [Management.Automation.PSLanguageMode]::FullLanguage
    # Expose only the environment provider so the real setup can inspect VIRTUAL_ENV.
    $initialState.Providers.Add([Management.Automation.Runspaces.SessionStateProviderEntry]::new(
        'Environment', [Microsoft.PowerShell.Commands.EnvironmentProvider], $null))
    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($initialState)
    $pipeline = [Management.Automation.PowerShell]::Create()
    $previousVirtualEnvironment = [Environment]::GetEnvironmentVariable('VIRTUAL_ENV')
    try {
        [Environment]::SetEnvironmentVariable('VIRTUAL_ENV', $Configuration.ActiveEnvironment)
        $runspace.Open(); $pipeline.Runspace = $runspace
        $null = $pipeline.AddScript($sandbox).AddArgument($Configuration).AddArgument($setupSource).AddArgument($actualScriptsRoot)
        $results = @($pipeline.Invoke())
        # HadErrors also records terminating exceptions caught by the sandbox:
        # expected failure scenarios therefore use the unhandled error stream.
        if ($pipeline.Streams.Error.Count -gt 0 -or $results.Count -ne 1) {
            throw ('Sandbox failed: ' + ($pipeline.Streams.Error -join '; '))
        }
        $script:setupScenarios++
        return $results[0]
    }
    finally {
        [Environment]::SetEnvironmentVariable('VIRTUAL_ENV', $previousVirtualEnvironment)
        $pipeline.Dispose(); $runspace.Dispose()
    }
}
function Assert-SetupSuccess {
    param($Result, [bool]$CreatesEnvironment)
    Assert-SetupTest (-not $Result.Error) "success path: $($Result.Error)"
    $expected = @('Check existing deployment environment Python version')
    if ($CreatesEnvironment) {
        $expected = @('Check installed Python 3.12 launcher', 'Create repository-root deployment Python environment',
            'Verify created deployment Python environment')
    }
    $expected += @('Check deployment virtual environment pip',
        'Install deployment-only SDK dependencies', 'Check installed deployment dependencies',
        'Verify backend SDK imports without Azure access')
    $actual = @($Result.Events | Where-Object { $_.Kind -cin @('native', 'local') } | ForEach-Object { $_.Operation })
    Assert-SetupTest (($actual -join '|') -ceq ($expected -join '|')) 'exact version/create/root-version/pip/install/check/import order'
    Assert-SetupTest (@($Result.Messages | Where-Object { $_ -like 'Deployment SDK setup complete.*' }).Count -eq 1) 'completion is reported once'
    Assert-SetupTest ($Result.LocationDepth -eq 0) 'working directory restored'
    Assert-SetupTest (@($Result.Events | Where-Object { $_.Kind -ceq 'push' }).Count -eq 1) 'backend directory entered once'
    Assert-SetupTest (@($Result.Events | Where-Object { $_.Kind -ceq 'pop' }).Count -eq 1) 'backend directory left once'
}
function Assert-SetupFailure {
    param($Result, [string]$Pattern, [string[]]$ExpectedLocalOperations = @())
    Assert-SetupTest ($Result.Error -like $Pattern) "expected failure '$Pattern', got '$($Result.Error)'"
    Assert-SetupTest (@($Result.Messages | Where-Object { $_ -like 'Deployment SDK setup complete.*' }).Count -eq 0) 'failure never reports success'
    $actual = @($Result.Events | Where-Object { $_.Kind -ceq 'local' } | ForEach-Object { $_.Operation })
    Assert-SetupTest (($actual -join '|') -ceq ($ExpectedLocalOperations -join '|')) 'failure stops subsequent tool calls'
    Assert-SetupTest ($Result.LocationDepth -eq 0) 'failure leaves no working directory change'
}

# New root: launcher selection, argument boundaries (including spaces), no backend fallback.
foreach ($layout in @('windows', 'posix')) {
    $config = New-SetupConfiguration
    if ($layout -ceq 'posix') {
        $config.Paths[$config.Python] = 'Missing'
        $config.Python = [IO.Path]::Combine($config.Venv, 'bin', 'python'); $config.Paths[$config.Python] = 'Leaf'
    }
    $result = Invoke-SetupScenario $config
    Assert-SetupSuccess $result $true
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'discover' }).Count -eq 1) 'py is preferred without probing other launchers'
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'native' }).Count -eq 3) 'launcher/root versions and root pip are checked'
    $executables = @($result.Events | Where-Object { $_.Kind -ceq 'path' -and $_.Command -match '(python\.exe|[/\\]python)$' } | ForEach-Object { $_.Command })
    $expected = @([IO.Path]::Combine($config.Venv, 'Scripts', 'python.exe'))
    if ($layout -ceq 'posix') { $expected += $config.Python }
    Assert-SetupTest (($executables -join '|') -ceq ($expected -join '|')) 'created interpreter is scanned only at exact root paths, Windows before POSIX'
}
foreach ($explicit in @('C:\Installed Python 3.12\python.exe', 'custom-python312')) {
    $config = New-SetupConfiguration
    $config.ExplicitPython = $explicit; $config.Launcher = $explicit; $config.LauncherPrefix = @()
    $result = Invoke-SetupScenario $config
    Assert-SetupSuccess $result $true
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'discover' }).Count -eq 0) 'explicit interpreter never falls back to command discovery'
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'assert-command' }).Count -eq 1) 'explicit interpreter checked as a single command'
}
foreach ($launcher in @('python3.12', 'python')) {
    $config = New-SetupConfiguration
    $config.Commands = @($launcher); $config.Launcher = $launcher; $config.LauncherPrefix = @()
    $result = Invoke-SetupScenario $config
    Assert-SetupSuccess $result $true
    $discovered = @($result.Events | Where-Object { $_.Kind -ceq 'discover' } | ForEach-Object { $_.Command })
    $expectedDiscovery = if ($launcher -ceq 'python3.12') { 'py|python3.12' } else { 'py|python3.12|python' }
    Assert-SetupTest (($discovered -join '|') -ceq $expectedDiscovery) 'fallback discovery order'
}
foreach ($launcher in @('py', 'python3.12', 'python')) {
    $config = New-SetupConfiguration
    $config.Commands = @($launcher); $config.Launcher = $launcher
    if ($launcher -cne 'py') { $config.LauncherPrefix = @() }
    $config.FailOperation = 'Check installed Python 3.12 launcher'
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result '*installed Python 3.12 interpreter is required*'
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'native' }).Count -eq 1) '3.14/unavailable 3.12 stops before root version or pip checks'
}
$config = New-SetupConfiguration; $config.Commands = @()
$result = Invoke-SetupScenario $config
Assert-SetupFailure $result '*Install Python 3.12 first*'
Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'native' }).Count -eq 0) 'no interpreter means no probe'
$config = New-SetupConfiguration; $config.ExplicitPython = 'missing python'; $config.ExplicitAvailable = $false
Assert-SetupFailure (Invoke-SetupScenario $config) '*Mock explicit interpreter missing*'

# With nothing active, reuse the existing root; never replace it for an explicit launcher.
foreach ($layout in @('windows', 'posix', 'explicit-ignored')) {
    $config = New-SetupConfiguration; $config.Paths[$config.Venv] = 'Container'
    if ($layout -ceq 'posix') {
        $config.Paths[$config.Python] = 'Missing'
        $config.Python = [IO.Path]::Combine($config.Venv, 'bin', 'python'); $config.Paths[$config.Python] = 'Leaf'
    }
    if ($layout -ceq 'explicit-ignored') { $config.ExplicitPython = 'must-not-be-resolved'; $config.ExplicitAvailable = $false }
    $result = Invoke-SetupScenario $config
    Assert-SetupSuccess $result $false
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -cin @('discover', 'assert-command') }).Count -eq 0) 'existing root reused directly without launcher/backend fallback'
}
$config = New-SetupConfiguration; $config.Paths[$config.Venv] = 'Container'
$config.FailOperation = 'Check existing deployment environment Python version'
Assert-SetupFailure (Invoke-SetupScenario $config) '*Selected environment*must use Python 3.12*'
foreach ($damage in @('file', 'missing-config', 'missing-python')) {
    $config = New-SetupConfiguration; $config.Paths[$config.Venv] = 'Container'
    $pattern = '*not a complete Python environment*not be created or overwritten*'
    if ($damage -ceq 'file') { $config.Paths[$config.Venv] = 'Leaf' }
    elseif ($damage -ceq 'missing-config') { $config.Paths[[IO.Path]::Combine($config.Venv, 'pyvenv.cfg')] = 'Missing' }
    else { $config.Paths[$config.Python] = 'Missing'; $pattern = '*no Python executable*not be overwritten*' }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result $pattern
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -cin @('native', 'discover') }).Count -eq 0) 'incomplete environments are not touched'
}

# Any activated name wins over the default root, even when an explicit launcher is supplied.
foreach ($name in @('venv', 'venv312', 'custom Python environment')) {
    foreach ($layout in @('windows', 'posix')) {
        $config = New-SetupConfiguration -EnvironmentName $name -Active
        $defaultRoot = [IO.Path]::Combine($config.Root, '.venv')
        $config.Paths[$defaultRoot] = 'Container'
        $config.ExplicitPython = 'must-not-be-resolved'; $config.ExplicitAvailable = $false
        if ($layout -ceq 'posix') {
            $config.Paths[$config.Python] = 'Missing'
            $config.Python = [IO.Path]::Combine($config.Venv, 'bin', 'python'); $config.Paths[$config.Python] = 'Leaf'
        }
        $result = Invoke-SetupScenario $config
        Assert-SetupSuccess $result $false
        Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -cin @('discover', 'assert-command') }).Count -eq 0) 'active environment ignores launcher discovery and overrides'
        Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'path' -and $_.Command.StartsWith($defaultRoot) }).Count -eq 0) 'active environment never probes the default root'
    }
}
$config = New-SetupConfiguration -EnvironmentName 'active Python 3.14' -Active
$config.FailOperation = 'Check existing deployment environment Python version'
$result = Invoke-SetupScenario $config
Assert-SetupFailure $result '*Selected environment*must use Python 3.12*'
Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'native' }).Count -eq 1) 'wrong active version fails before pip or package installation'
foreach ($damage in @('missing-directory', 'file', 'missing-config', 'missing-python')) {
    $config = New-SetupConfiguration -EnvironmentName 'broken active environment' -Active
    $pattern = '*not a complete Python environment*not be created or overwritten*'
    if ($damage -ceq 'missing-directory') { $config.Paths[$config.Venv] = 'Missing' }
    elseif ($damage -ceq 'file') { $config.Paths[$config.Venv] = 'Leaf' }
    elseif ($damage -ceq 'missing-config') { $config.Paths[[IO.Path]::Combine($config.Venv, 'pyvenv.cfg')] = 'Missing' }
    else { $config.Paths[$config.Python] = 'Missing'; $pattern = '*no Python executable*not be overwritten*' }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result $pattern
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -cin @('native', 'discover') }).Count -eq 0) 'broken active environment is neither created nor bypassed'
}
$config = New-SetupConfiguration -EnvironmentName 'active without pip' -Active
$config.FailOperation = 'Check deployment virtual environment pip'
Assert-SetupFailure (Invoke-SetupScenario $config) '*selected Python 3.12 environment*has no working pip*no package installation was attempted*'

foreach ($existing in @($false, $true)) {
    $config = New-SetupConfiguration; $config.Paths[$config.Requirements] = 'Missing'
    if ($existing) { $config.Paths[$config.Venv] = 'Container' }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result '*Deployment requirements are missing*'
    Assert-SetupTest ($result.Events.Count -eq 1 -and $result.Events[0].Command -ceq $config.Requirements) 'actual scripts root requirements checked before any environment or interpreter'
}
$create = 'Create repository-root deployment Python environment'
$install = 'Install deployment-only SDK dependencies'
$check = 'Check installed deployment dependencies'
$import = 'Verify backend SDK imports without Azure access'
# A backend environment exists only in the fake filesystem: it cannot rescue
# incomplete creation. Get-RootPython is deliberately absent from the allowlist
# and command-empty sandbox, so production may never delegate to its fallback.
foreach ($damage in @('missing-root-executable', 'missing-root-config')) {
    $config = New-SetupConfiguration
    $backendVenv = [IO.Path]::Combine($config.Root, 'apps', 'backend', '.venv')
    $config.Paths[$backendVenv] = 'Container'
    $config.Paths[[IO.Path]::Combine($backendVenv, 'pyvenv.cfg')] = 'Leaf'
    $config.Paths[[IO.Path]::Combine($backendVenv, 'Scripts', 'python.exe')] = 'Leaf'
    $config.Paths[[IO.Path]::Combine($backendVenv, 'bin', 'python')] = 'Leaf'
    if ($damage -ceq 'missing-root-executable') { $config.Paths[$config.Python] = 'Missing' }
    else { $config.Paths[[IO.Path]::Combine($config.Venv, 'pyvenv.cfg')] = 'Missing' }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result '*Environment creation did not produce a complete root .venv*No backend/global fallback or package installation was attempted*' @($create)
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'native' }).Count -eq 1) 'incomplete creation stops before root version, pip and install'
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'path' -and $_.Command.StartsWith($backendVenv) }).Count -eq 0) 'present backend environment is never queried'
}
foreach ($existing in @($false, $true)) {
    $config = New-SetupConfiguration; $config.FailOperation = 'Check deployment virtual environment pip'
    $expected = @()
    if ($existing) { $config.Paths[$config.Venv] = 'Container' }
    else { $expected += $create }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result '*selected Python 3.12 environment*has no working pip*no package installation was attempted*' $expected
    Assert-SetupTest ($result.Events[-1].Operation -ceq $config.FailOperation) 'missing pip stops immediately before install/check/import'
    Assert-SetupTest (@($result.Events | Where-Object { $_.Operation -ceq $config.FailOperation }).Count -eq 1) 'root pip is checked exactly once'
}
foreach ($failure in @($create, 'Verify created deployment Python environment', $install, $check, $import)) {
    $config = New-SetupConfiguration; $config.FailOperation = $failure
    $expected = @($create)
    if ($failure -cin @($install, $check, $import)) { $expected += $install }
    if ($failure -cin @($check, $import)) { $expected += $check }
    if ($failure -ceq $import) { $expected += $import }
    $pattern = '*Mock failure*'
    if ($failure -ceq 'Verify created deployment Python environment') { $pattern = '*Created environment did not pass the Python 3.12 check*' }
    $result = Invoke-SetupScenario $config
    Assert-SetupFailure $result $pattern $expected
    $expectedCleanup = if ($failure -ceq $import) { 1 } else { 0 }
    Assert-SetupTest (@($result.Events | Where-Object { $_.Kind -ceq 'pop' }).Count -eq $expectedCleanup) 'import failure runs finally; earlier failures do not change directory'
}
Write-Output "Deployment setup offline tests passed: $script:setupScenarios scenarios, $script:setupAssertions assertions. No processes, installs, environments, authentication or Azure calls."