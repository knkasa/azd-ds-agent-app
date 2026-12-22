#requires -Version 7.0
# Execute the real updater with only its final native-command boundary mocked.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$deploy = Join-Path $PSScriptRoot '..\deploy-service-search.ps1'
$parameters = @{
    SubscriptionId = '11111111-1111-1111-1111-111111111111'
    ResourceGroupName = 'preview-rg'
    RegistryName = 'previewregistry'
    BackendAppName = 'preview-backend'
    FrontendAppName = 'preview-frontend'
    ImageTag = 'ptest1'
}
$state = @{ Calls = [Collections.Generic.List[object]]::new(); Scenario = 'success' }
$diagnosticsFixture = @{
    Secret = 'diagnostics-admin:$2b$12$' + ('Q' * 53)
    Workspace = '11111111-aaaa-bbbb-cccc-222222222222'
    ClientId = '33333333-aaaa-bbbb-cccc-444444444444'
    Storage = 'diagstore'
}
$previousDiagnosticsSecret = [Environment]::GetEnvironmentVariable('DIAGNOSTICS_BASIC_AUTH_SECRET', 'Process')
function Assert-PreviewMockCommand {
    param([string]$Name)
    if ($Name -ne 'az') { throw 'Unexpected command assertion.' }
}
$mockNative = {
    param([string]$Command, [string[]]$Arguments, [string]$Operation, [switch]$SuppressDiagnostics, [switch]$AllowFailure)
    if ($Command -ne 'az') { throw 'Unexpected native command.' }
    $state.Calls.Add($Arguments)
    $subscriptionIndex = [array]::IndexOf($Arguments, '--subscription')
    if ($subscriptionIndex -lt 0 -or $Arguments[$subscriptionIndex + 1] -ne $parameters.SubscriptionId) {
        throw 'Every Azure operation must specify the selected subscription.'
    }
    $operationName = $Arguments[0..1] -join ' '
    if ($operationName -eq 'containerapp secret') {
        if (-not $SuppressDiagnostics -or -not $AllowFailure) { throw 'The credential command must suppress diagnostics so the secret cannot be echoed.' }
        $exit = if ($state.Scenario -eq 'diag-secret-failure') { 1 } else { 0 }
        return @{ ExitCode = $exit; Output = '' }
    }
    if ($operationName -eq 'containerapp env') {
        if ($state.Scenario -eq 'diag-no-workspace') { return @{ ExitCode = 0; Output = 'null' } }
        return @{ ExitCode = 0; Output = ('"' + $diagnosticsFixture.Workspace + '"') }
    }
    if ($operationName -eq 'acr build') {
        $fileIndex = [array]::IndexOf($Arguments, '--file')
        $file = $Arguments[$fileIndex + 1]
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
            throw 'The Dockerfile must resolve from the build working directory.'
        }
        $context = (Resolve-Path -LiteralPath $Arguments[$fileIndex + 2]).Path.TrimEnd([IO.Path]::DirectorySeparatorChar) +
            [IO.Path]::DirectorySeparatorChar
        if (-not (Resolve-Path -LiteralPath $file).Path.StartsWith($context, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The Dockerfile must resolve inside its build context.'
        }
        if ($state.Scenario -eq 'build-failure') { throw 'Synthetic build failure' }
        return @{ ExitCode = 0; Output = '' }
    }
    if ($operationName -eq 'containerapp update') { return @{ ExitCode = 0; Output = '' } }
    if ($operationName -eq 'acr show') {
        return @{ ExitCode = 0; Output = '{"server":"previewregistry.azurecr.io"}' }
    }
    if ($operationName -ne 'containerapp show') { throw "Forbidden/unexpected operation: $operationName" }
    $name = $Arguments[[array]::IndexOf($Arguments, '--name') + 1]
    $query = $Arguments[[array]::IndexOf($Arguments, '--query') + 1]
    if ($query.Contains('latestRevisionName')) {
        if ($state.Scenario -eq 'revision-failure') {
            return @{ ExitCode = 0; Output = '{"latest":"failed","ready":"old","state":"Failed"}' }
        }
        $revision = "$name--$($parameters.ImageTag)"
        return @{ ExitCode = 0; Output = (@{ latest = $revision; ready = $revision; state = 'Succeeded' } | ConvertTo-Json) }
    }
    if ($query.Contains('identities:')) {
        if ($name -ne $parameters.BackendAppName -or $query -match 'secretNames|secrets') { throw 'Diagnostics preflight may read only non-secret backend settings.' }
        $details = @{
            identities = @($diagnosticsFixture.ClientId)
            names = @('SERVICE_SEARCH_DATA_PATH', 'AZURE_AI_PROJECT_ENDPOINT', 'CHAT_MODEL_DEPLOYMENT_NAME')
            project = 'https://foundry.services.ai.azure.com/api/projects/preview'
            model = 'chat'
        }
        switch ($state.Scenario) {
            'diag-no-project' { $details.project = $null }
            'diag-no-model' { $details.model = '' }
            'diag-two-identities' { $details.identities = @($diagnosticsFixture.ClientId, '99999999-8888-7777-6666-555555555555') }
        }
        return @{ ExitCode = 0; Output = ($details | ConvertTo-Json -Depth 5) }
    }
    if ($query.Contains('secretNames:') -ne $true -or $query -match '\bvalue\b') {
        throw 'Preflight must query secret names/references only, never secret values.'
    }
    $isBackend = $name -eq $parameters.BackendAppName
    $app = @{
        environment = '/subscriptions/test/resourceGroups/preview-rg/providers/Microsoft.App/managedEnvironments/shared'
        mode = 'Single'
        ingress = @{ targetPort = $(if ($isBackend) { 8000 } else { 8080 }); external = -not $isBackend
            allowInsecure = $false; fqdn = "$name.internal.test.azurecontainerapps.io" }
        registries = @('previewregistry.azurecr.io')
        secretNames = @('frontend-auth')
        containers = @(@{ name = 'app'; image = "previewregistry.azurecr.io/previous-${name}:old"
            command = $null; args = $null; authSecretRefs = $(if ($isBackend) { @() } else { @('frontend-auth') }) })
    }
    if (-not $isBackend) {
        switch ($state.Scenario) {
            'wrong-port' { $app.ingress.targetPort = 80 }
            'missing-auth' { $app.containers[0].authSecretRefs = @() }
            'missing-secret' { $app.secretNames = @() }
            'wrong-environment' { $app.environment = '/other/environment' }
            'multiple-revisions' { $app.mode = 'Multiple' }
            'command-override' { $app.containers[0].command = @('legacy-server') }
            'insecure-ingress' { $app.ingress.allowInsecure = $true }
            'missing-registry' { $app.registries = @() }
        }
    }
    elseif ($state.Scenario -eq 'external-backend') { $app.ingress.external = $true }
    return @{ ExitCode = 0; Output = ($app | ConvertTo-Json -Depth 10) }
}.GetNewClosure()
Set-Item Function:Invoke-PreviewMockNative -Value $mockNative
Set-Alias -Name Assert-Command -Value Assert-PreviewMockCommand
Set-Alias -Name Invoke-Native -Value Invoke-PreviewMockNative
try {
    & $deploy @parameters
    if ($state.Calls.Count -ne 0) { throw 'Local validation made an Azure call.' }
    & $deploy @parameters -Apply
    $mutations = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -in @('acr build', 'containerapp update') })
    if ($mutations.Count -ne 4 -or ($mutations[0][0..1] -join ' ') -ne 'acr build' -or
        ($mutations[1][0..1] -join ' ') -ne 'acr build') { throw 'Both images must build before either app is updated.' }
    $backendUpdate = $mutations[2]
    $frontendUpdate = $mutations[3]
    if ($backendUpdate -notcontains 'SERVICE_SEARCH_DATA_PATH=/app/data/services.csv' -or
        $frontendUpdate -notcontains 'BACKEND_ORIGIN=https://preview-backend.internal.test.azurecontainerapps.io' -or
        $frontendUpdate -notcontains 'DIAGNOSTICS_ENABLED=false' -or
        $frontendUpdate -match 'FRONTEND_BASIC_AUTH_SECRET|--replace-env-vars|--yaml') {
        throw 'CSV/proxy configuration was lost or existing authentication/env was overwritten.'
    }
    foreach ($scenario in @('wrong-port', 'missing-auth', 'missing-secret', 'wrong-environment',
        'multiple-revisions', 'command-override', 'insecure-ingress', 'missing-registry', 'external-backend',
        'build-failure', 'revision-failure')) {
        $state.Scenario = $scenario
        $state.Calls.Clear()
        $failed = $false
        try { & $deploy @parameters -Apply } catch { $failed = $true }
        if (-not $failed) { throw "Unsafe/failing scenario was accepted: $scenario" }
        $updates = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -eq 'containerapp update' })
        if ($scenario -eq 'revision-failure') {
            if ($updates.Count -ne 1 -or $updates[0] -notcontains $parameters.BackendAppName) {
                throw 'Frontend was updated after the backend revision failed.'
            }
        }
        elseif ($updates.Count -ne 0) { throw "An app was updated despite failed preflight/build: $scenario" }
    }

    # Diagnostics mode: opt-in, credential-safe and fully verified before any build or update.
    $state.Scenario = 'success'
    $env:DIAGNOSTICS_BASIC_AUTH_SECRET = $diagnosticsFixture.Secret
    $diagnosticsParameters = $parameters + @{ EnableDiagnostics = $true; DiagnosticsStorageAccountName = $diagnosticsFixture.Storage }
    $state.Calls.Clear()
    & $deploy @diagnosticsParameters
    if ($state.Calls.Count -ne 0) { throw 'Local diagnostics validation made an Azure call.' }
    & $deploy @diagnosticsParameters -Apply
    $sequence = @($state.Calls | ForEach-Object { ($_ | Select-Object -First 2) -join ' ' } |
        Where-Object { $_ -in @('acr build', 'containerapp secret', 'containerapp update') }) -join '|'
    if ($sequence -ne 'acr build|acr build|containerapp secret|containerapp secret|containerapp update|containerapp update') {
        throw 'Images must build, then the credential is stored on both apps, then backend and frontend update in order.'
    }
    $secretCalls = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -eq 'containerapp secret' })
    $diagnosticsUpdates = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -eq 'containerapp update' })
    foreach ($secretCall in $secretCalls) {
        if ($secretCall -notcontains "diagnostics-basic-auth=$($diagnosticsFixture.Secret)" -or
            $secretCall -notcontains '--output' -or $secretCall -contains 'secretref:diagnostics-basic-auth') {
            throw 'The diagnostics credential must be stored only through the suppressed secret command.'
        }
    }
    if (($secretCalls | ForEach-Object { $_[[array]::IndexOf($_, '--name') + 1] }) -join '|' -ne
        "$($parameters.BackendAppName)|$($parameters.FrontendAppName)") { throw 'The credential must be stored on both apps.' }
    $diagnosticsBackend, $diagnosticsFrontend = $diagnosticsUpdates
    foreach ($expected in @('DIAGNOSTICS_ENABLED=true', 'LOCAL_DIAGNOSTICS_ENABLED=false',
        'DIAGNOSTICS_BASIC_AUTH_SECRET=secretref:diagnostics-basic-auth',
        "DIAGNOSTICS_WORKSPACE_ID=$($diagnosticsFixture.Workspace)", "DIAGNOSTICS_BACKEND_NAME=$($parameters.BackendAppName)",
        "AZURE_STORAGE_ACCOUNT_NAME=$($diagnosticsFixture.Storage)", "AZURE_CLIENT_ID=$($diagnosticsFixture.ClientId)",
        'SERVICE_SEARCH_DATA_PATH=/app/data/services.csv', '--min-replicas')) {
        if ($diagnosticsBackend -notcontains $expected) { throw "Backend diagnostics setting is missing: $expected" }
    }
    if ($diagnosticsBackend[[array]::IndexOf($diagnosticsBackend, '--min-replicas') + 1] -ne '1') { throw 'The diagnostics worker needs one always-on backend replica.' }
    foreach ($expected in @('DIAGNOSTICS_ENABLED=true', 'DIAGNOSTICS_BASIC_AUTH_SECRET=secretref:diagnostics-basic-auth',
        'BACKEND_ORIGIN=https://preview-backend.internal.test.azurecontainerapps.io')) {
        if ($diagnosticsFrontend -notcontains $expected) { throw "Frontend diagnostics setting is missing: $expected" }
    }
    foreach ($update in $diagnosticsUpdates) {
        if (($update -join ' ').Contains($diagnosticsFixture.Secret) -or $update -match 'FRONTEND_BASIC_AUTH_SECRET|--replace-env-vars|--yaml') {
            throw 'Updates must reference the stored secret and must not overwrite the existing frontend authentication.'
        }
    }
    foreach ($scenario in @('diag-no-project', 'diag-no-model', 'diag-two-identities', 'diag-no-workspace', 'diag-secret-failure')) {
        $state.Scenario = $scenario
        $state.Calls.Clear()
        $failed = $false
        try { & $deploy @diagnosticsParameters -Apply } catch { $failed = $true }
        if (-not $failed) { throw "Unsafe diagnostics scenario was accepted: $scenario" }
        $updates = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -eq 'containerapp update' })
        $builds = @($state.Calls | Where-Object { ($_ | Select-Object -First 2) -join ' ' -eq 'acr build' })
        if ($updates.Count -ne 0) { throw "An app was updated despite a failed diagnostics step: $scenario" }
        if ($scenario -ne 'diag-secret-failure' -and $builds.Count -ne 0) { throw "Images were built before diagnostics prerequisites were verified: $scenario" }
    }
    $state.Scenario = 'success'
    $env:DIAGNOSTICS_BASIC_AUTH_SECRET = $null
    foreach ($case in @(
        @{ Secret = $null; Arguments = $diagnosticsParameters },
        @{ Secret = 'plaintext-password-not-a-hash'; Arguments = $diagnosticsParameters },
        @{ Secret = $diagnosticsFixture.Secret; Arguments = $parameters + @{ EnableDiagnostics = $true } },
        @{ Secret = $diagnosticsFixture.Secret; Arguments = $parameters + @{ DiagnosticsStorageAccountName = $diagnosticsFixture.Storage } }
    )) {
        $env:DIAGNOSTICS_BASIC_AUTH_SECRET = $case.Secret
        $state.Calls.Clear()
        $arguments = $case.Arguments
        $failed = $false
        try { & $deploy @arguments -Apply } catch { $failed = $true }
        if (-not $failed -or $state.Calls.Count -ne 0) { throw 'Invalid diagnostics inputs must fail locally before any Azure call.' }
    }
}
finally {
    [Environment]::SetEnvironmentVariable('DIAGNOSTICS_BASIC_AUTH_SECRET', $previousDiagnosticsSecret, 'Process')
    Remove-Item Alias:Assert-Command
    Remove-Item Alias:Invoke-Native
}
Write-Host 'Preview updater offline regressions passed (Azure calls fully mocked).'
