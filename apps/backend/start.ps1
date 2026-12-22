param(
    [ValidateSet('Run', 'Test')][string]$Mode = 'Run',
    [switch]$ServiceOnly
)

$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    $rootPython = Join-Path $PSScriptRoot '../../.venv/Scripts/python.exe'
    $localPython = Join-Path $PSScriptRoot '.venv/Scripts/python.exe'
    $python = $localPython
    if (Test-Path $rootPython) {
        & $rootPython -c "import sys; raise SystemExit(sys.version_info[:2] != (3, 12))"
        if ($LASTEXITCODE -eq 0) { $python = $rootPython }
    }
    if (-not (Test-Path $python)) {
        if (Get-Command uv -ErrorAction SilentlyContinue) {
            & uv venv --python 3.12 --seed .venv
        } else {
            & py -3.12 -m venv .venv
        }
        if ($LASTEXITCODE -ne 0) { throw 'Python 3.12 environment creation failed.' }
    }
    & $python -c "import sys; raise SystemExit(sys.version_info[:2] != (3, 12))"
    if ($LASTEXITCODE -ne 0) { throw 'This backend requires Python 3.12.' }

    & $python -m ensurepip --upgrade
    if ($LASTEXITCODE -ne 0) { throw 'pip bootstrap failed.' }
    $requirements = if ($Mode -eq 'Test') { 'requirements-dev.txt' } else { 'requirements.txt' }
    & $python -m pip install --disable-pip-version-check -r $requirements
    if ($LASTEXITCODE -ne 0) { throw 'Dependency installation failed.' }
    if ($Mode -eq 'Test') {
        & $python -m ruff check .
        if ($LASTEXITCODE -ne 0) { throw 'Lint failed.' }
        & $python -m ruff format --check .
        if ($LASTEXITCODE -ne 0) { throw 'Formatting check failed.' }
        & $python -m pytest
        if ($LASTEXITCODE -ne 0) { throw 'Tests failed.' }
    } else {
        $application = if ($ServiceOnly) { 'src.preview:app' } else { 'src.main:app' }
        & $python -m uvicorn $application --host 127.0.0.1 --port 8000 --no-access-log
        if ($LASTEXITCODE -ne 0) { throw 'Backend exited with an error.' }
    }
} finally {
    Pop-Location
}