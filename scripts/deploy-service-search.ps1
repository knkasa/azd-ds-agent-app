#requires -Version 7.0
<#
.SYNOPSIS
Update two existing Container Apps from existing ACR remote builds, without provisioning.
.DESCRIPTION
Without -Apply, validate local inputs/files only. With -Apply, verify the existing
ingress, authentication, registry and single-container topology before building.
No resource creation, PDF ingestion, role changes, frontend authentication changes or Azure AI calls.
Optional -EnableDiagnostics also enables the separately authenticated diagnostics dashboard on the
same two apps. The credential is supplied only through DIAGNOSTICS_BASIC_AUTH_SECRET
(username:bcrypt-cost-12) and stored as an app secret. The existing Log Analytics Reader and Blob
Data Contributor roles, the storage account and its diagnostics container are prerequisites and
are never created here.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.()-]{0,89}$')][string]$ResourceGroupName,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9]{5,50}$')][string]$RegistryName,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,30}[a-z0-9]$')][string]$BackendAppName,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,30}[a-z0-9]$')][string]$FrontendAppName,
    [Parameter(Mandatory)][ValidatePattern('^[a-z](?:[a-z0-9-]{0,22}[a-z0-9])?$')][string]$ImageTag,
    [switch]$EnableDiagnostics,
    [ValidatePattern('^[a-z0-9]{3,24}$')][string]$DiagnosticsStorageAccountName,
    [switch]$Apply
)
. (Join-Path $PSScriptRoot 'service-search-common.ps1')
if ($SubscriptionId -eq [guid]::Empty -or $BackendAppName -eq $FrontendAppName -or $ImageTag.Contains('--')) {
    throw 'Supply a nonempty subscription, distinct app names and a unique revision-safe image tag.'
}
foreach ($path in @('apps\backend\Dockerfile.preview', 'apps\backend\requirements.txt',
    'apps\backend\src\preview.py', 'sample-data\services.csv', '.dockerignore',
    'apps\frontend\Dockerfile', 'apps\frontend\package-lock.json')) {
    if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot $path) -PathType Leaf)) {
        throw "Required preview deployment file is missing: $path"
    }
}
if ($EnableDiagnostics) {
    if (-not $DiagnosticsStorageAccountName) {
        throw 'EnableDiagnostics requires DiagnosticsStorageAccountName: the existing storage account that holds the diagnostics container.'
    }
    Assert-FrontendBasicAuthSecret $env:DIAGNOSTICS_BASIC_AUTH_SECRET
}
elseif ($DiagnosticsStorageAccountName) { throw 'DiagnosticsStorageAccountName is used only with -EnableDiagnostics.' }
if (-not $Apply) {
    Write-Host 'Local deployment inputs/files are valid. No Azure calls were made. Add -Apply only after reviewing the deployment guide.'
    return
}
Assert-Command az

$registry = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
    -Arguments @('acr', 'show', '--name', $RegistryName) -Query '{server:loginServer}'
if ($registry.server -cnotmatch '^[a-z0-9]+\.azurecr\.io$') { throw 'A public-Azure ACR login server is required.' }
$query = @'
{environment:properties.environmentId,mode:properties.configuration.activeRevisionsMode,ingress:properties.configuration.ingress,registries:properties.configuration.registries[].server,secretNames:properties.configuration.secrets[].name,containers:properties.template.containers[].{name:name,image:image,command:command,args:args,authSecretRefs:env[?name=='FRONTEND_BASIC_AUTH_SECRET'].secretRef}}
'@
$apps = @{}
foreach ($name in @($BackendAppName, $FrontendAppName)) {
    $app = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
        -Arguments @('containerapp', 'show', '--resource-group', $ResourceGroupName, '--name', $name) -Query $query
    $port = if ($name -eq $BackendAppName) { 8000 } else { 8080 }
    if ($app.mode -ne 'Single' -or @($app.containers).Count -ne 1 -or
        $app.ingress.targetPort -ne $port -or $app.ingress.allowInsecure -ne $false -or
        $app.containers[0].command -or $app.containers[0].args -or
        $registry.server -notin $app.registries) {
        throw "Unsupported app configuration: $name. Require Single revision, one container, image CMD, HTTPS, port $port and the existing registry binding."
    }
    $apps[$name] = $app
}
$backend = $apps[$BackendAppName]
$frontend = $apps[$FrontendAppName]
if ($backend.ingress.external -ne $false -or $frontend.ingress.external -ne $true -or
    [string]::IsNullOrWhiteSpace($backend.environment) -or $backend.environment -ne $frontend.environment) {
    throw 'Require an internal backend and external frontend in the same existing Container Apps environment.'
}
$authReferences = @($frontend.containers[0].authSecretRefs)
if ($authReferences.Count -ne 1 -or [string]::IsNullOrWhiteSpace($authReferences[0]) -or
    $authReferences[0] -notin $frontend.secretNames) {
    throw 'The frontend must already reference an existing FRONTEND_BASIC_AUTH_SECRET. Authentication is not created or disabled by this updater.'
}
$fqdn = $backend.ingress.fqdn
if ($fqdn -cnotmatch '^[a-z0-9][a-z0-9.-]+\.azurecontainerapps\.io$') { throw 'Invalid existing backend ingress hostname.' }
$backendImage = "$($registry.server)/service-search-backend:$ImageTag"
$frontendImage = "$($registry.server)/service-search-frontend:$ImageTag"
$backendEnvironment = @('SERVICE_SEARCH_DATA_PATH=/app/data/services.csv', 'DIAGNOSTICS_ENABLED=false', 'LOCAL_DIAGNOSTICS_ENABLED=false')
$frontendEnvironment = @("BACKEND_ORIGIN=https://$fqdn", 'DIAGNOSTICS_ENABLED=false')
$backendScale = @()
if ($EnableDiagnostics) {
    # Read only non-secret backend settings and the existing identity. Everything is verified before any build or update.
    # Keep the spaces: they make PowerShell quote the argument, so az.cmd's cmd.exe does not treat '|' and '(' as syntax.
    $details = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
        -Arguments @('containerapp', 'show', '--resource-group', $ResourceGroupName, '--name', $BackendAppName) `
        -Query "{identities: values(identity.userAssignedIdentities)[].clientId, names: properties.template.containers[0].env[].name, project: properties.template.containers[0].env[?name=='AZURE_AI_PROJECT_ENDPOINT'].value | [0], model: properties.template.containers[0].env[?name=='CHAT_MODEL_DEPLOYMENT_NAME'].value | [0]}"
    $identities = @($details.identities)
    $clientId = [guid]::Empty
    if ($identities.Count -ne 1 -or -not [guid]::TryParse([string]$identities[0], [ref]$clientId)) {
        throw 'Diagnostics require the backend to have exactly one user-assigned managed identity.'
    }
    if ([string]$details.project -cnotmatch '\Ahttps://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.services\.ai\.azure\.com(?::443)?/api/projects/[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z' -or
        [string]$details.model -cnotmatch '\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z') {
        throw 'The backend needs AZURE_AI_PROJECT_ENDPOINT and CHAT_MODEL_DEPLOYMENT_NAME before diagnostics can summarize errors. This updater does not create them.'
    }
    $environmentMatch = [regex]::Match([string]$backend.environment,
        '(?i)\A/subscriptions/[^/]+/resourceGroups/(?<group>[^/]+)/providers/Microsoft\.App/managedEnvironments/(?<name>[^/]+)\z')
    if (-not $environmentMatch.Success) { throw 'Unexpected Container Apps environment identifier.' }
    $workspaceId = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
        -Arguments @('containerapp', 'env', 'show', '--resource-group', $environmentMatch.Groups['group'].Value,
            '--name', $environmentMatch.Groups['name'].Value) `
        -Query 'properties.appLogsConfiguration.logAnalyticsConfiguration.customerId'
    $workspaceGuid = [guid]::Empty
    if (-not [guid]::TryParse([string]$workspaceId, [ref]$workspaceGuid)) {
        throw 'The Container Apps environment does not send logs to a Log Analytics workspace.'
    }
    $backendEnvironment = @('SERVICE_SEARCH_DATA_PATH=/app/data/services.csv', 'DIAGNOSTICS_ENABLED=true', 'LOCAL_DIAGNOSTICS_ENABLED=false',
        'DIAGNOSTICS_BASIC_AUTH_SECRET=secretref:diagnostics-basic-auth', "DIAGNOSTICS_WORKSPACE_ID=$workspaceGuid",
        "DIAGNOSTICS_BACKEND_NAME=$BackendAppName", "AZURE_STORAGE_ACCOUNT_NAME=$DiagnosticsStorageAccountName")
    if ('AZURE_CLIENT_ID' -notin @($details.names)) { $backendEnvironment += "AZURE_CLIENT_ID=$clientId" }
    $frontendEnvironment = @("BACKEND_ORIGIN=https://$fqdn", 'DIAGNOSTICS_ENABLED=true',
        'DIAGNOSTICS_BASIC_AUTH_SECRET=secretref:diagnostics-basic-auth')
    # The background analysis worker must keep running, so the backend cannot scale to zero.
    $backendScale = @('--min-replicas', '1')
}
Write-Host "Target subscription: $SubscriptionId; group: $ResourceGroupName"
Write-Host "Prior backend image: $($backend.containers[0].image)"
Write-Host "Prior frontend image: $($frontend.containers[0].image)"
Write-Host 'Existing app identities, registry bindings, ingress restrictions and secrets will be preserved. Legacy backend routes will not be exposed by the preview image.'

Build-ServiceSearchImages -SubscriptionId $SubscriptionId -RegistryName $RegistryName -ImageTag $ImageTag
if ($EnableDiagnostics) {
    foreach ($appName in @($BackendAppName, $FrontendAppName)) {
        $stored = Invoke-Native -Command az -Arguments @('containerapp', 'secret', 'set', '--subscription', $SubscriptionId.ToString(),
            '--resource-group', $ResourceGroupName, '--name', $appName,
            '--secrets', "diagnostics-basic-auth=$($env:DIAGNOSTICS_BASIC_AUTH_SECRET)",
            '--only-show-errors', '--output', 'none') -Operation 'Store the diagnostics credential as an app secret' -SuppressDiagnostics -AllowFailure
        if ($stored.ExitCode -ne 0) { throw "Storing the diagnostics credential failed for $appName; output was suppressed to protect it." }
    }
}
$null = Invoke-Native -Command az -Arguments (@('containerapp', 'update', '--subscription', $SubscriptionId.ToString(),
        '--resource-group', $ResourceGroupName, '--name', $BackendAppName, '--container-name', $backend.containers[0].name,
        '--image', $backendImage, '--revision-suffix', $ImageTag) + $backendScale + @('--set-env-vars') + $backendEnvironment +
        @('--only-show-errors', '--output', 'none')) -Operation 'Update existing backend to service-search preview'
Wait-ServiceSearchRevision -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -AppName $BackendAppName -ImageTag $ImageTag
$null = Invoke-Native -Command az -Arguments (@('containerapp', 'update', '--subscription', $SubscriptionId.ToString(),
        '--resource-group', $ResourceGroupName, '--name', $FrontendAppName, '--container-name', $frontend.containers[0].name,
        '--image', $frontendImage, '--revision-suffix', $ImageTag, '--set-env-vars') + $frontendEnvironment +
        @('--only-show-errors', '--output', 'none')) -Operation 'Update existing Benefit Search frontend'
Wait-ServiceSearchRevision -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -AppName $FrontendAppName -ImageTag $ImageTag
Write-Host "Preview revisions are ready. Verify the authenticated frontend and search cards before treating the rollout as accepted. Image tag: $ImageTag"
$frontendUrl = "https://$($frontend.ingress.fqdn)"
Write-Host "Frontend URL: $frontendUrl"
if ($EnableDiagnostics) {
    Write-Host "Diagnostics URL: $frontendUrl/diagnostics"
    Write-Host "Diagnostics are enabled at /diagnostics. Prerequisites that this updater never grants: the backend identity needs Log Analytics Reader on the workspace and Storage Blob Data Contributor on the 'diagnostics' container of storage account $DiagnosticsStorageAccountName, which must exist."
}
