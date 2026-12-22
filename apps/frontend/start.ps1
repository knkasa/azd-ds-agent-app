$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    if (-not (Test-Path 'node_modules')) {
        & npm.cmd ci
        if ($LASTEXITCODE -ne 0) { throw 'Dependency installation failed.' }
    }
    & npm.cmd run dev -- @args
    if ($LASTEXITCODE -ne 0) { throw 'Frontend startup failed.' }
}
finally {
    Pop-Location
}