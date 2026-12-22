#requires -Version 7.0
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$provision = Join-Path $PSScriptRoot '..\provision-service-search.ps1'
$repositoryRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$parameters = @{
    SubscriptionId = '11111111-1111-1111-1111-111111111111'
    ResourceGroupName = 'preview-new-rg'
    Location = 'japaneast'
    NamePrefix = 'preview-test'
    ImageTag = 'ptest1'
}
$state = @{
    Calls = [Collections.Generic.List[object]]::new()
    Scenario = 'success'
    ParameterFile = $null
    SyntheticSecret = 'test:' + '$2b$12$' + ('a' * 53)
}
function Assert-ProvisionMockCommand {
    param([string]$Name)
    if ($Name -ne 'az') { throw 'Unexpected command assertion.' }
}
function Get-ProvisionMockCompiler { return 'mock-bicep' }
$mockNative = {
    param([string]$Command, [string[]]$Arguments, [string]$Operation,
        [switch]$SuppressDiagnostics, [switch]$AllowFailure)
    $state.Calls.Add(@{ Command = $Command; Arguments = $Arguments })
    if (($Arguments -join ' ').Contains($state.SyntheticSecret)) { throw 'Credential leaked into process arguments.' }
    if ($Command -eq 'mock-bicep') { return @{ ExitCode = 0; Output = '{}' } }
    if ($Command -ne 'az') { throw 'Unexpected native command.' }
    $index = [array]::IndexOf($Arguments, '--subscription')
    if ($index -lt 0 -or $Arguments[$index + 1] -ne $parameters.SubscriptionId) {
        throw 'Every Azure operation must specify the selected subscription.'
    }
    $operationName = $Arguments[0..1] -join ' '
    switch ($operationName) {
        'account show' {
            $value = if ($state.Scenario -eq 'wrong-cloud') { '"AzureUSGovernment"' } else { '"AzureCloud"' }
            return @{ ExitCode = 0; Output = $value }
        }
        'group exists' {
            $output = if ($state.Scenario -eq 'existing-group') { 'true' } else { 'false' }
            return @{ ExitCode = 0; Output = $output }
        }
        'provider show' {
            $value = if ($state.Scenario -eq 'missing-provider') { '"NotRegistered"' } else { '"Registered"' }
            return @{ ExitCode = 0; Output = $value }
        }
        'deployment sub' {
            if ($state.Scenario -eq 'foundation-failure') { throw 'Synthetic foundation failure' }
            if ($state.Scenario -eq 'invalid-output') { return @{ ExitCode = 0; Output = 'null' } }
            $configuration = @{
                registryName = 'previewregistry'; registryServer = 'previewregistry.azurecr.io'
                environmentName = 'preview-test-env'; backendIdentityName = 'preview-test-backend-id'
                frontendIdentityName = 'preview-test-frontend-id'
                backendAppName = 'preview-test-backend'; frontendAppName = 'preview-test-frontend'
            }
            return @{ ExitCode = 0; Output = ($configuration | ConvertTo-Json) }
        }
        'acr build' {
            if ('--no-logs' -notin $Arguments -or '--no-wait' -in $Arguments) {
                throw 'ACR builds must wait for completion without streaming Unicode logs on Windows.'
            }
            $dockerfile = $Arguments[[array]::IndexOf($Arguments, '--file') + 1]
            if (-not (Test-Path -LiteralPath (Join-Path $repositoryRoot $dockerfile) -PathType Leaf)) {
                throw 'ACR Dockerfile must resolve from the repository working directory.'
            }
            if ($state.Scenario -eq 'build-failure') { throw 'Synthetic build failure' }
            return @{ ExitCode = 0; Output = '' }
        }
        'deployment group' {
            if (-not $SuppressDiagnostics -or -not $AllowFailure) { throw 'Private deployment output must be suppressed.' }
            $path = $Arguments[[array]::IndexOf($Arguments, '--parameters') + 1]
            if (-not $path.StartsWith('@')) { throw 'App parameters must use a private file.' }
            $path = $path.Substring(1)
            $state.ParameterFile = $path
            $json = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
            if (-not $json.Contains('$schema') -or -not $json.Contains('contentVersion')) { throw 'ARM parameters must use the deployment-parameters document format.' }
            if ($json.parameters.frontendBasicAuthSecret.value -cne $state.SyntheticSecret) { throw 'The supplied hash was not retained.' }
            if ($IsWindows) {
                $acl = Get-Acl -LiteralPath (Split-Path $path -Parent)
                if (-not $acl.AreAccessRulesProtected) { throw 'Credential directory inherited broad access.' }
                $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                $current = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                if ($rules.Count -ne 1 -or $rules[0].IdentityReference.Value -ne $current) { throw 'Credential directory was not restricted to the current identity.' }
            }
            $code = if ($state.Scenario -eq 'app-failure') { 1 } else { 0 }
            return @{ ExitCode = $code; Output = $state.SyntheticSecret }
        }
        'containerapp show' {
            $name = $Arguments[[array]::IndexOf($Arguments, '--name') + 1]
            $query = $Arguments[[array]::IndexOf($Arguments, '--query') + 1]
            if ($query.Contains('fqdn:')) { return @{ ExitCode = 0; Output = '{"fqdn":"preview-test-frontend.test.azurecontainerapps.io"}' } }
            $value = if ($state.Scenario -eq 'revision-failure') {
                @{ state = 'Failed'; latest = 'failed'; ready = 'old' }
            }
            else { @{ state = 'Succeeded'; latest = "$name--$($parameters.ImageTag)"; ready = "$name--$($parameters.ImageTag)" } }
            return @{ ExitCode = 0; Output = ($value | ConvertTo-Json) }
        }
        default { throw "Forbidden/unexpected operation: $operationName" }
    }
}.GetNewClosure()
Set-Item Function:Invoke-ProvisionMockNative -Value $mockNative
Set-Alias Assert-Command Assert-ProvisionMockCommand
Set-Alias Get-BicepCompiler Get-ProvisionMockCompiler
Set-Alias Invoke-Native Invoke-ProvisionMockNative
$previous = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET')
try {
    $env:FRONTEND_BASIC_AUTH_SECRET = $state.SyntheticSecret
    & $provision @parameters
    if ($state.Calls.Count -ne 0) { throw 'Local validation invoked a tool or Azure.' }
    foreach ($scenario in @('success', 'existing-group', 'wrong-cloud', 'missing-provider', 'foundation-failure',
        'invalid-output', 'build-failure', 'app-failure', 'revision-failure', 'invalid-secret')) {
        $state.Scenario = $scenario
        $state.Calls.Clear()
        $state.ParameterFile = $null
        $env:FRONTEND_BASIC_AUTH_SECRET = if ($scenario -eq 'invalid-secret') { 'invalid' } else { $state.SyntheticSecret }
        $failed = $false
        try {
            $output = (& $provision @parameters -Apply 6>&1 | Out-String)
            if ($output.Contains($state.SyntheticSecret)) { throw 'Credential leaked into script output.' }
        }
        catch {
            $failed = $true
            if ($_.Exception.Message.Contains($state.SyntheticSecret)) { throw 'Credential leaked into an error.' }
        }
        if ($failed -ne ($scenario -ne 'success')) { throw "Unexpected scenario outcome: $scenario" }
        if ($state.ParameterFile -and ((Test-Path -LiteralPath $state.ParameterFile) -or
            (Test-Path -LiteralPath (Split-Path $state.ParameterFile -Parent)))) { throw 'Private credential files survived provisioning.' }
        $cloud = @($state.Calls | Where-Object Command -eq 'az')
        $mutations = @($cloud | Where-Object { $_.Arguments[0] -in @('deployment', 'acr') })
        $appCalls = @($cloud | Where-Object { ($_.Arguments[0..1] -join ' ') -eq 'deployment group' })
        if ($scenario -in @('existing-group', 'wrong-cloud', 'missing-provider', 'invalid-secret') -and $mutations.Count -ne 0) {
            throw 'Azure was mutated before successful preflight.'
        }
        if ($scenario -eq 'invalid-secret' -and $state.Calls.Count -ne 0) { throw 'Tools were called before credential validation.' }
        if ($scenario -in @('foundation-failure', 'invalid-output', 'build-failure') -and $appCalls.Count -ne 0) {
            throw 'Applications were created after a prior failure.'
        }
        if ($scenario -eq 'success') {
            $operations = @($mutations | ForEach-Object { $_.Arguments[0..1] -join ' ' })
            if (($operations -join '|') -ne 'deployment sub|acr build|acr build|deployment group') {
                throw 'Provisioning/build/app creation order was not preserved.'
            }
        }
    }
}
finally {
    [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $previous)
    Remove-Item Alias:Assert-Command
    Remove-Item Alias:Get-BicepCompiler
    Remove-Item Alias:Invoke-Native
}
Write-Host 'Initial preview provisioning regressions passed. All cloud operations mocked; real private-file ACL and cleanup verified.'
