#requires -Version 7.0
<#
.SYNOPSIS
Provision a new preview-only resource group, build images, then create authenticated apps.
.DESCRIPTION
Local validation only unless -Apply is supplied. Existing resource groups are
always rejected, including partial runs. Never deletes resources or provisions RAG.
FRONTEND_BASIC_AUTH_SECRET must be securely supplied as username:bcrypt-cost-12.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.()-]{0,89}$')][string]$ResourceGroupName,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]{1,39}$')][string]$Location,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{0,16}[a-z0-9]$')][string]$NamePrefix,
    [Parameter(Mandatory)][ValidatePattern('^[a-z](?:[a-z0-9-]{0,22}[a-z0-9])?$')][string]$ImageTag,
    [switch]$Apply
)
. (Join-Path $PSScriptRoot 'service-search-common.ps1')
if ($SubscriptionId -eq [guid]::Empty -or $NamePrefix.Contains('--') -or $ImageTag.Contains('--')) {
    throw 'Supply a nonempty subscription and valid names without consecutive hyphens.'
}
foreach ($path in @('infra\service-search\main.bicep', 'infra\service-search\resources.bicep',
    'infra\service-search\apps.bicep', 'apps\backend\Dockerfile.preview', 'apps\backend\src\preview.py',
    'sample-data\services.csv', '.dockerignore', 'apps\frontend\Dockerfile', 'apps\frontend\package-lock.json')) {
    if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot $path) -PathType Leaf)) {
        throw "Required initial provisioning file is missing: $path"
    }
}
if (-not $Apply) {
    Write-Host 'Local provisioning inputs/files are valid. No Azure calls were made; cloud permissions, authentication and configuration were not checked.'
    return
}
Assert-FrontendBasicAuthSecret $env:FRONTEND_BASIC_AUTH_SECRET
Assert-Command az
$compiler = Get-BicepCompiler
foreach ($template in @('main.bicep', 'apps.bicep')) {
    $null = Invoke-Native -Command $compiler -Arguments @('build',
        (Join-Path $script:RepositoryRoot "infra\service-search\$template"), '--stdout') -Operation 'Compile preview infrastructure locally'
}
$cloud = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId -Arguments @('account', 'show') -Query 'environmentName'
if ($cloud -cne 'AzureCloud') { throw 'This provisioning path supports Azure public cloud only.' }
$exists = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
    -Arguments @('group', 'exists', '--name', $ResourceGroupName) -Query '@'
if ($exists -isnot [bool]) { throw 'Azure returned an invalid resource-group existence response.' }
if ($exists) {
    throw 'The target resource group already exists. Initial provisioning never overwrites existing or partially created environments. Inspect it before manual recovery, or use the existing-app update workflow.'
}
foreach ($provider in @('Microsoft.Resources', 'Microsoft.App', 'Microsoft.OperationalInsights',
    'Microsoft.ContainerRegistry', 'Microsoft.ManagedIdentity')) {
    $state = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
        -Arguments @('provider', 'show', '--namespace', $provider) -Query 'registrationState'
    if ($state -cne 'Registered') { throw "Required provider is not registered: $provider. Ask an administrator to register it before retrying." }
}
$foundation = Invoke-Native -Command az -Arguments @('deployment', 'sub', 'create',
    '--subscription', $SubscriptionId.ToString(), '--location', $Location,
    '--name', "$NamePrefix-$ImageTag", '--template-file', (Join-Path $script:RepositoryRoot 'infra\service-search\main.bicep'),
    '--parameters', "resourceGroupName=$ResourceGroupName", "location=$Location", "namePrefix=$NamePrefix",
    '--query', 'properties.outputs.configuration.value', '--only-show-errors', '--output', 'json') `
    -Operation 'Create new preview-only foundation'
try { $configuration = ConvertFrom-Json -InputObject $foundation.Output -AsHashtable -ErrorAction Stop }
catch { throw 'Initial foundation output was invalid. Inspect the Azure deployment; no app provisioning was attempted.' }
if ($configuration -isnot [System.Collections.IDictionary]) {
    throw 'Initial foundation output was not an object. Inspect the Azure deployment; no app provisioning was attempted.'
}
foreach ($key in @('registryName', 'registryServer', 'environmentName', 'backendIdentityName',
    'frontendIdentityName', 'backendAppName', 'frontendAppName')) {
    if (-not $configuration.Contains($key) -or [string]::IsNullOrWhiteSpace($configuration[$key])) {
        throw 'Initial foundation output was incomplete. Inspect the Azure deployment; no app provisioning was attempted.'
    }
}
if ($configuration.registryServer -cnotmatch '^[a-z0-9]+\.azurecr\.io$') { throw 'Invalid foundation registry server.' }
Write-Host "New foundation is ready in $ResourceGroupName. Both application images will build before app creation."
Build-ServiceSearchImages -SubscriptionId $SubscriptionId -RegistryName $configuration.registryName -ImageTag $ImageTag
$parameters = @{
    location = $Location
    namePrefix = $NamePrefix
    imageTag = $ImageTag
    frontendBasicAuthSecret = $env:FRONTEND_BASIC_AUTH_SECRET
}
foreach ($key in @('registryName', 'environmentName', 'backendIdentityName',
    'frontendIdentityName', 'backendAppName', 'frontendAppName')) { $parameters[$key] = $configuration[$key] }
try {
    Invoke-ServiceSearchPrivateDeployment -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -Parameters $parameters
}
finally { $parameters.Clear() }
foreach ($app in @($configuration.backendAppName, $configuration.frontendAppName)) {
    Wait-ServiceSearchRevision -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -AppName $app -ImageTag $ImageTag
}
$frontend = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
    -Arguments @('containerapp', 'show', '--resource-group', $ResourceGroupName, '--name', $configuration.frontendAppName) `
    -Query '{fqdn:properties.configuration.ingress.fqdn}'
if ($frontend.fqdn -cnotmatch '^[a-z0-9][a-z0-9.-]+\.azurecontainerapps\.io$') { throw 'Invalid frontend ingress hostname.' }
Write-Host 'Initial revisions are ready. Verify Basic authentication and service search before accepting the deployment.'
Write-Host "Frontend URL: https://$($frontend.fqdn)"
Write-Host "Future update inputs: resource_group=$ResourceGroupName; registry_name=$($configuration.registryName); backend_app=$($configuration.backendAppName); frontend_app=$($configuration.frontendAppName)"
