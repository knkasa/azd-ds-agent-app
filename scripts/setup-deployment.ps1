#requires -Version 7.0
<#
.SYNOPSIS
Prepare only the local Python SDK dependencies required by deploy.ps1.
.DESCRIPTION
Uses the activated virtual environment (VIRTUAL_ENV), regardless of its directory name.
With none active, creates/reuses the repository-root .venv using installed Python 3.12.
Does not install Python itself, Node.js, FastAPI, test tools, or global packages.
Does not sign in, create an azd environment, configure an agent, or contact Azure.
Existing environments are never deleted/recreated. Run setup-local.ps1 separately
if you later want frontend/backend development dependencies and full validation.
.PARAMETER PythonExecutable
Optional path/command for installed Python 3.12 when creating the default .venv.
Without it, tries py -3.12, python3.12, then python (only if it is already 3.12).
The selected launcher never overrides an active or existing environment.
#>
[CmdletBinding()]
param([string]$PythonExecutable)
. (Join-Path $PSScriptRoot 'common.ps1')

$requirements = Join-Path $PSScriptRoot 'requirements-deployment.txt'
if (-not (Test-Path -LiteralPath $requirements -PathType Leaf)) {
    throw 'Deployment requirements are missing; nothing was installed.'
}
$venv = Get-PythonEnvironmentPath
$versionCheck = 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)'
if ($env:VIRTUAL_ENV -or (Test-Path -LiteralPath $venv)) {
    if (-not (Test-Path -LiteralPath $venv -PathType Container) -or
        -not (Test-Path -LiteralPath (Join-Path $venv 'pyvenv.cfg') -PathType Leaf)) {
        throw "Selected environment '$venv' is missing or not a complete Python environment. Review or deactivate it manually; it will not be created or overwritten."
    }
    $python = $null
    foreach ($relative in @('Scripts/python.exe', 'bin/python')) {
        $candidate = Join-Path $venv $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $python = $candidate; break }
    }
    if (-not $python) { throw "Selected environment '$venv' has no Python executable. Repair or deactivate it manually; it will not be overwritten." }
    $check = Invoke-Native -Command $python -Arguments @('-c', $versionCheck) -Operation 'Check existing deployment environment Python version' -AllowFailure
    if ($check.ExitCode -ne 0) {
        throw "Selected environment '$venv' must use Python 3.12. Python 3.14 is not accepted. No packages were installed; activate a Python 3.12 environment or migrate the selected environment manually, then rerun."
    }
    Write-Host "Reusing the selected Python 3.12 environment: $venv"
}
else {
    $launcherArguments = @()
    if ($PythonExecutable) { $launcher = $PythonExecutable; Assert-Command $launcher }
    elseif (Get-Command py -ErrorAction SilentlyContinue) { $launcher = 'py'; $launcherArguments = @('-3.12') }
    elseif (Get-Command python3.12 -ErrorAction SilentlyContinue) { $launcher = 'python3.12' }
    elseif (Get-Command python -ErrorAction SilentlyContinue) { $launcher = 'python' }
    else { throw 'Install Python 3.12 first, or supply -PythonExecutable with its path. This script does not install Python.' }
    $check = Invoke-Native -Command $launcher -Arguments ($launcherArguments + @('-c', $versionCheck)) -Operation 'Check installed Python 3.12 launcher' -AllowFailure
    if ($check.ExitCode -ne 0) {
        throw 'An installed Python 3.12 interpreter is required. Your default may be 3.14; install 3.12 alongside it or specify -PythonExecutable. No environment was created or packages installed.'
    }
    Invoke-LocalTool $launcher ($launcherArguments + @('-m', 'venv', $venv)) 'Create repository-root deployment Python environment'
    $python = $null
    foreach ($relative in @('Scripts/python.exe', 'bin/python')) {
        $candidate = Join-Path $venv $relative
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $python = $candidate; break }
    }
    if (-not $python -or -not (Test-Path -LiteralPath (Join-Path $venv 'pyvenv.cfg') -PathType Leaf)) {
        throw 'Environment creation did not produce a complete root .venv. No backend/global fallback or package installation was attempted.'
    }
    $check = Invoke-Native -Command $python -Arguments @('-c', $versionCheck) -Operation 'Verify created deployment Python environment' -AllowFailure
    if ($check.ExitCode -ne 0) { throw 'Created environment did not pass the Python 3.12 check. No packages were installed.' }
}

$pipCheck = Invoke-Native -Command $python -Arguments @('-m', 'pip', '--version') -Operation 'Check deployment virtual environment pip' -AllowFailure
if ($pipCheck.ExitCode -ne 0) {
    throw "The selected Python 3.12 environment '$venv' has no working pip. Review/repair it manually before setup; no package installation was attempted."
}
Invoke-LocalTool $python @('-m', 'pip', '--isolated', '--require-virtualenv', 'install', '--disable-pip-version-check', '-r', $requirements) 'Install deployment-only SDK dependencies'
Invoke-LocalTool $python @('-m', 'pip', 'check') 'Check installed deployment dependencies'
# Import only; do NOT call main(), construct cloud clients, or obtain credentials.
Push-Location (Join-Path $script:RepositoryRoot 'apps/backend')
try {
    Invoke-LocalTool $python @('-c', 'from src.clients import create_clients; assert callable(create_clients)') 'Verify backend SDK imports without Azure access'
}
finally { Pop-Location }
Write-Host "Deployment SDK setup complete. Python environment: $venv"
Write-Host 'Only SDK/support dependencies were requested; existing additional packages were not removed.'
Write-Host 'No Node.js/npm, FastAPI, server, or test tools were requested. No Azure authentication, agent creation, deployment, or resource changes were performed.'