#requires -Version 5.1
<#
.SYNOPSIS
Offline repository validation. Never deploys, uploads, configures, signs in or installs dependencies.
.DESCRIPTION
Default: parse all authored PowerShell/JSON, check configuration contracts, run pure offline
script tests, frontend tests/build, backend pytest/ruff, and compile Bicep to stdout. Requires
preinstalled dependencies (setup-local.ps1 is a separate explicit action). -StaticOnly skips
application tools and Bicep. -ScriptsOnly limits validation to scripts and their pure tests.
-SyntaxOnly is a read-only parser bootstrap supported even in Windows PowerShell 5.1.
All other modes require PowerShell 7; no other script is executed by -SyntaxOnly.
#>
[CmdletBinding()]
param([switch]$StaticOnly, [switch]$ScriptsOnly, [switch]$SyntaxOnly)
if ($SyntaxOnly) {
    $root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $ErrorActionPreference = 'Stop'
    $parseFailures = @()
    $parsedCount = 0
    $skipNames = @('.git', '.azure', '.azd', '.venv', 'venv', 'node_modules', 'dist', 'build', 'coverage',
        '__pycache__', '.pytest_cache', '.ruff_cache', '.vscode', 'generated', 'tmp', 'temp')
    function Test-DirectorySyntax {
        param([string]$Directory)
        foreach ($item in @(Get-ChildItem -LiteralPath $Directory -Force)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($item.PSIsContainer) {
                if ($item.Name -notin $skipNames) { Test-DirectorySyntax $item.FullName }
            }
            elseif ($item.Extension -in @('.ps1', '.psm1', '.psd1')) {
                $tokens = $null; $errors = $null
                $null = [Management.Automation.Language.Parser]::ParseFile($item.FullName, [ref]$tokens, [ref]$errors)
                $script:parsedCount++
                foreach ($error in $errors) { $script:parseFailures += "$($item.FullName):$($error.Extent.StartLineNumber): $($error.Message)" }
            }
        }
    }
    Test-DirectorySyntax $(if ($ScriptsOnly) { $PSScriptRoot } else { $root })
    if ($parseFailures.Count) { throw ($parseFailures -join "`n") }
    Write-Host "Syntax validation passed: $parsedCount PowerShell files. No scripts were executed or files written."
    return
}
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 is required. Windows PowerShell 5.1 supports -SyntaxOnly only.' }
. (Join-Path $PSScriptRoot 'common.ps1')
$failures = [Collections.Generic.List[string]]::new()
$excludedDirectories = @('.git', '.azure', '.azd', '.venv', 'venv', 'node_modules', 'dist', 'build',
    'coverage', '__pycache__', '.pytest_cache', '.ruff_cache', '.vscode', 'generated', 'tmp', 'temp')
function Get-AuthoredFiles {
    param([string]$Directory)
    foreach ($item in @(Get-ChildItem -LiteralPath $Directory -Force)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        if ($item.PSIsContainer) {
            if ($item.Name -notin $excludedDirectories) { Get-AuthoredFiles $item.FullName }
        }
        else { $item }
    }
}
function Invoke-ValidationCheck {
    param([string]$Name, [scriptblock]$Check)
    try { & $Check; Write-Host "PASS: $Name" }
    catch { $failures.Add("$Name`: $($_.Exception.Message)"); Write-Warning "FAIL: $Name" }
}
$scanRoot = if ($ScriptsOnly) { $PSScriptRoot } else { $script:RepositoryRoot }
$files = @(Get-AuthoredFiles $scanRoot)
Invoke-ValidationCheck 'PowerShell syntax (all authored ps1/psm1/psd1)' {
    $syntaxFailures = @()
    foreach ($file in @($files | Where-Object { $_.Extension -in @('.ps1', '.psm1', '.psd1') })) {
        $tokens = $null
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        foreach ($error in $errors) {
            $relative = [IO.Path]::GetRelativePath($script:RepositoryRoot, $file.FullName)
            $syntaxFailures += "$relative`:$($error.Extent.StartLineNumber): $($error.Message)"
        }
    }
    if ($syntaxFailures.Count) { throw ($syntaxFailures -join "`n") }
}
Invoke-ValidationCheck 'JSON syntax (all authored JSON, excluding generated/dependency state)' {
    foreach ($file in @($files | Where-Object { $_.Extension -eq '.json' })) {
        try { $null = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable }
        catch { throw "Invalid JSON: $([IO.Path]::GetRelativePath($script:RepositoryRoot, $file.FullName))." }
    }
}
Invoke-ValidationCheck 'Required scripts' {
    foreach ($name in @('deploy.ps1', 'upload-documents.ps1', 'configure-search.ps1', 'validate.ps1', 'teardown.ps1',
        'destroy.ps1', 'setup-local.ps1', 'setup-deployment.ps1', 'requirements-deployment.txt',
        'common.ps1', 'deploy-config.ps1', 'health-checks.ps1', 'search/definitions.ps1', 'tests/offline.tests.ps1', 'tests/shopping-health.tests.ps1', 'tests/tag-transport.tests.ps1',
        'tests/setup-deployment.tests.ps1', 'tests/deploy-config.tests.ps1', 'tests/frontend-auth.tests.ps1', 'tests/oidc-auth.tests.ps1', 'tests/workflow-oidc.tests.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $name) -PathType Leaf)) { throw "Required script missing: $name" }
    }
}
if (-not $ScriptsOnly) {
    Invoke-ValidationCheck 'Required app/infrastructure files and analysis CSVs' {
        foreach ($path in @('azure.yaml', 'infra/main.bicep', 'infra/main.parameters.json', 'infra/resources.bicep',
            'infra/environments/poc/config.example.json', 'apps/backend/src/clients.py', 'apps/backend/requirements-dev.txt',
            'apps/backend/pyproject.toml', 'apps/backend/Dockerfile.preview', 'apps/backend/src/preview.py',
            'apps/backend/src/service_agent.py', 'apps/backend/src/service_mcp.py',
            'apps/backend/src/analysis_worker.py', 'sample-data/dim_dates.csv',
            'sample-data/dim_products.csv', 'sample-data/fact_sales.csv',
            'sample-data/powerbi_test_ontology_filled.json',
            'apps/frontend/package.json', 'apps/frontend/package-lock.json')) {
            if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot $path) -PathType Leaf)) { throw "Required file missing: $path" }
        }
    }
    Invoke-ValidationCheck 'Exact config example/environment/ARM parameter mapping' {
        $config = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/environments/poc/config.example.json') -Raw | ConvertFrom-Json -AsHashtable
        $difference = @(Compare-Object @($script:ConfigEnvironmentMap.Keys | Where-Object { $_ -ne 'searchSku' }) @($config.Keys))
        if ($difference.Count) { throw 'Configuration example keys differ from the agreed mapping in common.ps1.' }
        foreach ($key in @('chatModelName', 'chatModelVersion', 'allowedFrontendIpCidr')) {
            if (-not [string]::IsNullOrWhiteSpace([string]$config[$key])) { throw "$key must remain an explicit operator choice in the example (empty)." }
        }
        $parameters = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/main.parameters.json') -Raw | ConvertFrom-Json -AsHashtable
        $mapping = @{
            environmentName = 'environmentName'; location = 'location'; resourceGroupName = 'resourceGroupName'
            allowedFrontendIpCidr = 'allowedFrontendIpCidr'; chatModelName = 'chatModelName'; chatModelVersion = 'chatModelVersion'
            chatModelDeploymentName = 'chatDeploymentName'; chatModelSku = 'chatModelSku'; chatModelCapacity = 'chatModelCapacity'
            embeddingModelName = 'embeddingModelName'; embeddingModelVersion = 'embeddingModelVersion'; embeddingModelDeploymentName = 'embeddingDeploymentName'
            embeddingModelCapacity = 'embeddingModelCapacity'; embeddingDimensions = 'embeddingDimensions'
            containerMinReplicas = 'containerMinReplicas'; containerMaxReplicas = 'containerMaxReplicas'
        }
        foreach ($key in $mapping.Keys) {
            $name = $mapping[$key]
            if (-not $parameters.parameters.Contains($name) -or
                [string]$parameters.parameters[$name].value -notmatch ('^\$\{' + [regex]::Escape($script:ConfigEnvironmentMap[$key]) + '(=([^}]*))?\}$')) {
                throw "ARM parameter/environment mapping is inconsistent for $key."
            }
        }
        if ($parameters.parameters.principalId.value -cne '${AZURE_PRINCIPAL_ID}') { throw 'principalId must use the signed-in user object ID.' }
        $yaml = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'azure.yaml') -Raw
        if (@([regex]::Matches($yaml, 'remoteBuild:\s*true')).Count -lt 2 -or $yaml -match '(?m)^\s*hooks\s*:') {
            throw 'Both services require remote builds with no duplicate orchestration hooks.'
        }
    }
}
Invoke-ValidationCheck 'Native process wrappers (local Node exit codes; no Azure calls)' {
    & (Join-Path $PSScriptRoot 'tests/wrappers.tests.ps1')
}
Invoke-ValidationCheck 'Offline scripts contract and pure helper tests (no Azure calls)' {
    & (Join-Path $PSScriptRoot 'tests/offline.tests.ps1')
}
Invoke-ValidationCheck 'Deployment-only setup with all installation/process boundaries mocked' {
    & (Join-Path $PSScriptRoot 'tests/setup-deployment.tests.ps1')
}
Invoke-ValidationCheck 'Deployment configuration and mocked orchestration (no Azure or Python)' {
    & (Join-Path $PSScriptRoot 'tests/deploy-config.tests.ps1')
}
Invoke-ValidationCheck 'Shopping readiness and configuration (all Azure/HTTP boundaries mocked)' {
    & (Join-Path $PSScriptRoot 'tests/shopping-health.tests.ps1')
}
Invoke-ValidationCheck 'Resource-group tag transport survives azd JSON substitution (offline)' {
    & (Join-Path $PSScriptRoot 'tests/tag-transport.tests.ps1')
}
Invoke-ValidationCheck 'Frontend authentication strict offline tests (no Node dependency or cloud calls)' {
    & (Join-Path $PSScriptRoot 'tests/frontend-auth.tests.ps1')
}
Invoke-ValidationCheck 'OIDC authentication strict offline tests (all process, HTTP, clock and log boundaries mocked)' {
    & (Join-Path $PSScriptRoot 'tests/oidc-auth.tests.ps1')
}
Invoke-ValidationCheck 'Workflow OIDC and retry security offline tests (no compiler, processes or network)' {
    & (Join-Path $PSScriptRoot 'tests/workflow-oidc.tests.ps1')
}
if (-not $StaticOnly -and -not $ScriptsOnly) {
    Invoke-ValidationCheck 'Frontend installed dependencies, test and build' {
        if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot 'apps/frontend/node_modules/.bin/vitest'))) {
            throw 'Frontend dependencies are missing. Run setup-local.ps1 explicitly; validation never installs packages.'
        }
        Push-Location (Join-Path $script:RepositoryRoot 'apps/frontend')
        try {
            Invoke-LocalTool npm @('test') 'Frontend tests'
            Invoke-LocalTool npm @('run', 'build') 'Frontend build'
        }
        finally { Pop-Location }
    }
    Invoke-ValidationCheck 'Backend selected virtual environment, pytest and ruff lint/format' {
        $python = Get-RootPython
        $null = Invoke-Native -Command $python -Arguments @('-c', 'import sys; sys.exit(0 if sys.version_info[:2] == (3, 12) else 1)') -Operation 'Verify selected validation environment uses Python 3.12'
        Push-Location (Join-Path $script:RepositoryRoot 'apps/backend')
        try {
            # Keep cache/bytecode and build output local; no external service credentials are needed.
            $oldBytecode = $env:PYTHONDONTWRITEBYTECODE
            $env:PYTHONDONTWRITEBYTECODE = '1'
            Invoke-LocalTool $python @('-m', 'pytest', '-p', 'no:cacheprovider') 'Backend pytest (install dev requirements explicitly if unavailable)'
            Invoke-LocalTool $python @('-m', 'ruff', 'check', '--no-cache', 'src', 'tests') 'Backend ruff'
            Invoke-LocalTool $python @('-m', 'ruff', 'format', '--check', '--no-cache', 'src', 'tests') 'Backend ruff formatting (check only)'
        }
        finally { $env:PYTHONDONTWRITEBYTECODE = $oldBytecode; Pop-Location }
    }
    Invoke-ValidationCheck 'Local Bicep compilation (stdout only; no Azure account required)' {
        # Invoke the discovered executable itself, including azd's preexisting compiler.
        # Never ask az to bootstrap/download a compiler or change global CLI settings.
        $compiler = Get-BicepCompiler
        $null = Invoke-Native -Command $compiler -Arguments @('--version') -Operation 'Check preinstalled Bicep compiler'
        $result = Invoke-Native -Command $compiler -Arguments @('build', (Join-Path $script:RepositoryRoot 'infra/main.bicep'), '--stdout') -Operation 'Compile Bicep locally to stdout'
        $template = ConvertFrom-Json -InputObject $result.Output -AsHashtable
        if (-not $template.Contains('resources') -or @($template.resources).Count -eq 0) { throw 'Bicep compiled without infrastructure resources (placeholder entrypoint is not deployable).' }
    }
}
if ($failures.Count) { throw ("Validation failed ($($failures.Count) checks):`n" + ($failures -join "`n")) }
Write-Host 'Validation passed. No cloud resources, documents, search pipelines, agents, authentication settings or provider registrations were changed.'