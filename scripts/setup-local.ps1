#requires -Version 7.0
<#
.SYNOPSIS
Explicit LOCAL dependency installation only; no sign-in, Azure deployment or configuration.
.DESCRIPTION
Uses the activated Python 3.12 virtual environment, or creates/reuses the root .venv
when none is active. Installs pinned backend development requirements,
and runs npm ci against the committed frontend lockfile. Never silently generates a lockfile.
#>
[CmdletBinding()]
param([string]$PythonExecutable)
. (Join-Path $PSScriptRoot 'common.ps1')
Assert-Command node
Assert-Command npm
$node = Invoke-Native -Command node -Arguments @('--version') -Operation 'Read Node.js version'
$version = [version]$node.Output.Trim().TrimStart('v')
if ($version -lt [version]'22.12.0') { throw 'Node.js >=22.12.0 is required. Install the runtime manually.' }
$lock = Join-Path $script:RepositoryRoot 'apps/frontend/package-lock.json'
if (-not (Test-Path -LiteralPath $lock)) { throw 'Frontend package-lock.json is required for npm ci; ask the app owner to supply it.' }
$venv = Get-PythonEnvironmentPath
if (-not $env:VIRTUAL_ENV -and -not (Test-Path -LiteralPath $venv)) {
	$launcherArguments = @()
	if ($PythonExecutable) { Assert-Command $PythonExecutable; $launcher = $PythonExecutable }
	elseif (Get-Command py -ErrorAction SilentlyContinue) { $launcher = 'py'; $launcherArguments = @('-3.12') }
	elseif (Get-Command python3.12 -ErrorAction SilentlyContinue) { $launcher = 'python3.12' }
	else { throw 'Python 3.12 is required. Provide -PythonExecutable with an installed interpreter path.' }
	$null = Invoke-Native -Command $launcher -Arguments ($launcherArguments + @('-c', 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)')) -Operation 'Verify selected Python 3.12 runtime'
	Invoke-LocalTool $launcher ($launcherArguments + @('-m', 'venv', $venv)) 'Create local root virtual environment'
}
$python = Get-RootPython -EnvironmentPath $venv
$null = Invoke-Native -Command $python -Arguments @('-c', 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)') -Operation "Verify selected virtual environment uses Python 3.12: $venv"
Invoke-LocalTool $python @('-m', 'pip', 'install', '--disable-pip-version-check', '-r', (Join-Path $script:RepositoryRoot 'apps/backend/requirements-dev.txt')) 'Install pinned local backend dependencies'
Push-Location (Join-Path $script:RepositoryRoot 'apps/frontend')
try { Invoke-LocalTool npm @('ci', '--no-audit', '--no-fund') 'Install locked local frontend dependencies' }
finally { Pop-Location }
Write-Host 'Local dependencies installed. No Azure commands, deployment, document upload, agent configuration or authentication changes were performed.'
Write-Host 'Before deploy: sign in manually using az login and azd auth login with the same user and tenant. See scripts/README.md for optional existing-CLI authentication setup.'
