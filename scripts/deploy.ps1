#requires -Version 7.0
<#
.SYNOPSIS
Explicit operator deployment: provision Foundry and infrastructure, deploy Benefit Search.
.DESCRIPTION
Changes Azure only when invoked by an operator. Provider registration requires -RegisterProviders.
No azd up, global
authentication changes, account switching, index reset, resource deletion, or local dependency install.
On Windows, an affected azd Bicep path is worked around using an existing compiler
at a cmd.exe-safe path; only the executable is copied, not azd configuration or credentials.
AI Search is not provisioned. Storage remains provisioned for existing contracts.
Existing Search resources/connections/roles are not deleted; legacy utilities remain separate.
No PDF upload, Content Understanding, index definition or indexer execution occurs.
See scripts/README.md for the infrastructure contract and manual prerequisites.
.PARAMETER RegisterProviders
Register only missing required resource providers in the selected subscription and wait
for readiness before provisioning. Requires subscription-level registration permission.
Without this switch, registration is checked read-only and missing providers stop deployment.
.PARAMETER ProvisionPageContainer
Retained for explicit rejection of old PDF deployment inputs. Must be false.
Use the standalone PDF utilities separately if document ingestion is intended.
.PARAMETER ContentUnderstandingModelName
Obsolete for this shopping deployment; nonempty values are rejected.
.PARAMETER ProbeCUReadiness
Obsolete for this shopping deployment; true is rejected. No paid inference probe is made.
.PARAMETER ContentUnderstandingModelDeploymentName
Obsolete for this shopping deployment; nonempty values are rejected.
.PARAMETER ConfigFile
Non-secret JSON configuration for unattended deployment. Missing values fail without prompts.
Explicit command-line parameters override configuration. ConfigPath retains its legacy behavior.
Credentials are never generated or displayed. Existing/caller credentials can be reused.
.PARAMETER Username
Frontend Basic-auth username. Must be supplied together with Password, never in configuration JSON.
.PARAMETER Password
Frontend Basic-auth password (16+ characters, at most 72 UTF-8 bytes). Never printed or saved.
Plaintext command-line values may still be exposed by shell history, process listings or recording.
#>
[CmdletBinding()]
param(
	[string]$ResourceGroupName,
	[string]$Location,
	[string]$SubscriptionId,
	[string]$EnvironmentName,
	[string]$ConfigPath,
	[string]$ConfigFile,
	[string]$Username,
	[string]$Password,
	[switch]$AllowExistingResourceGroup,
	[switch]$RegisterProviders,
	[switch]$ProvisionPageContainer,
	[switch]$ProbeCUReadiness,
	[string]$ContentUnderstandingModelName,
	[string]$ContentUnderstandingModelDeploymentName
)
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'deploy-config.ps1')
$frontendCredentialParameters = @{}
try {
	$hasUsername = $PSBoundParameters.ContainsKey('Username')
	$hasPassword = $PSBoundParameters.ContainsKey('Password')
	if ($hasUsername -ne $hasPassword) { throw 'Supply both -Username and -Password together, or omit both to reuse existing/supplied credentials.' }
	if ($hasUsername) {
		Assert-FrontendBasicAuthInput -Username $Username -Password $Password
		# Only the bcrypt result survives preflight. The helper receives plaintext via
		# stdin, never in child-process arguments, diagnostic logs or config values.
		$frontendCredentialParameters.Secret = Invoke-FrontendBasicAuthHash -Username $Username -Password $Password -Confirmation $Password
	}
}
finally {
	$null = $PSBoundParameters.Remove('Username')
	$null = $PSBoundParameters.Remove('Password')
	$Username = $null
	$Password = $null
}
$nonInteractive = $PSBoundParameters.ContainsKey('ConfigFile')
$config = @{}
if ($nonInteractive) {
	if ([string]::IsNullOrWhiteSpace($ConfigFile)) { throw 'ConfigFile requires a JSON file path.' }
	if ($PSBoundParameters.ContainsKey('ConfigPath')) { throw 'Use ConfigFile or legacy ConfigPath, not both.' }
	$config = Read-DeploymentConfig -Path $ConfigFile -Overrides $PSBoundParameters
	$EnvironmentName = $config.environmentName
	$ResourceGroupName = $config.resourceGroupName
	$Location = $config.location
	$SubscriptionId = $config.subscriptionId
	$RegisterProviders = $config.RegisterProviders
	$AllowExistingResourceGroup = $config.AllowExistingResourceGroup
	$ProvisionPageContainer = $config.ProvisionPageContainer
}

# Do not silently reinterpret an old ingestion request as a shopping deployment.
# Keep the public CLI shape, but stop before external preflight or Azure writes.
if ($ProvisionPageContainer -or $ProbeCUReadiness -or $ContentUnderstandingModelName -or $ContentUnderstandingModelDeploymentName) {
	throw 'This command deploys Benefit Search without PDF ingestion. Remove CU switches/model arguments and set ProvisionPageContainer: false. Use standalone PDF utilities separately.'
}
foreach ($key in @('contentUnderstandingModelName', 'contentUnderstandingModelDeploymentName')) {
	if ($config.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string]$config[$key])) {
		throw 'Benefit Search does not use Content Understanding. Remove contentUnderstandingModelName and contentUnderstandingModelDeploymentName from ConfigFile.'
	}
}
if ($config.ContainsKey('pdfPreviewEnabled') -and $config.pdfPreviewEnabled) {
	throw 'Benefit Search does not expose PDF preview. Set pdfPreviewEnabled: false in ConfigFile.'
}

foreach ($command in @('az', 'azd')) { Assert-Command $command }
foreach ($relative in @('azure.yaml', 'infra/main.bicep', 'infra/main.parameters.json', 'infra/resources.bicep',
	'apps/backend/src/clients.py', 'apps/backend/Dockerfile.preview', 'apps/backend/requirements.txt',
	'apps/backend/src/preview.py', 'apps/backend/src/service_agent.py', 'apps/backend/src/service_mcp.py',
	'apps/backend/src/service_catalog.py', 'apps/backend/src/analysis_worker.py',
	'sample-data/ontology.json', '.dockerignore',
	'apps/frontend/Dockerfile', 'apps/frontend/package-lock.json')) {
	if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot $relative) -PathType Leaf)) {
		throw "Required deployment file $relative is not ready. No provisioning was attempted."
	}
}
$yaml = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'azure.yaml') -Raw
if ([regex]::Matches($yaml, 'remoteBuild:\s*true').Count -lt 2 -or $yaml -match '(?m)^\s*hooks\s*:') {
	throw 'azure.yaml must use remoteBuild: true and have no orchestration hooks (this script owns the single provision/deploy sequence).'
}
$python = Get-RootPython
$null = Invoke-Native -Command $python -Arguments @('-c', 'import sys; sys.exit(1) if sys.version_info[:2] != (3, 12) else None; import azure.ai.projects, azure.identity, pydantic_settings') -Operation 'Check local Python 3.12 SDK dependencies; run scripts/setup-deployment.ps1 explicitly if missing'
# Fail before any Azure change when ontology.json or a CSV it names would stop the backend from starting.
$analysisData = Invoke-Native -Command $python -Arguments @('-c', $script:AnalysisDataValidationCode,
	(Join-Path $script:RepositoryRoot 'apps/backend'), (Join-Path $script:RepositoryRoot 'sample-data')) -Operation 'Validate sample-data/ontology.json and every CSV it names (fix the reported file, line and column)'
Write-Host ("Validated analysis data:`n" + $analysisData.Output)
# Prepare any required local Windows tool-path workaround before Azure registration/provisioning.
# Invoke-Azd reapplies the override only for tool-using calls and restores it afterwards.
$null = Get-AzdBicepToolPath

if ($ConfigPath) {
	$resolved = if ([IO.Path]::IsPathRooted($ConfigPath)) { $ConfigPath } else { Join-Path $script:RepositoryRoot $ConfigPath }
	$config = Get-Content -LiteralPath $resolved -Raw | ConvertFrom-Json -AsHashtable
	if ($config -isnot [System.Collections.IDictionary]) { throw 'ConfigPath must contain a JSON object, not an array or scalar.' }
	foreach ($key in $config.Keys) {
		if (-not $script:ConfigEnvironmentMap.Contains($key)) { throw "Unknown configuration key '$key'. See scripts/README.md; do not put credentials in configuration." }
	}
}
$environments = @(Get-AzdEnvironments)
if (-not $EnvironmentName -and $config.ContainsKey('environmentName')) { $EnvironmentName = [string]$config.environmentName }
if (-not $EnvironmentName) {
	$defaultEnvironment = @($environments | Where-Object { $_.IsDefault })
	if ($defaultEnvironment.Count -eq 1) { $EnvironmentName = [string]$defaultEnvironment[0].Name }
	else { $EnvironmentName = Read-RequiredInput 'EnvironmentName (new isolated azd environment)' }
}
if ($EnvironmentName -notmatch '^[a-zA-Z][a-zA-Z0-9-]{0,39}$') { throw 'EnvironmentName must start with a letter and contain at most 40 letters, digits or hyphens.' }
$existingEnvironment = @($environments | Where-Object { $_.Name -ceq $EnvironmentName }).Count -gt 0
$conflictingName = @($environments | Where-Object { $_.Name -ieq $EnvironmentName -and $_.Name -cne $EnvironmentName })
if ($conflictingName.Count) { throw 'Environment name differs only by case from an existing local environment. Use its exact name; no new environment was created.' }
$retained = if ($existingEnvironment) { Get-AzdValues $EnvironmentName } else { @{} }
$values = @{}
$effectiveEnvironmentMap = Get-DeploymentFileEnvironmentMap -ExcludeLegacySearch
$allEnvironmentMap = Get-DeploymentFileEnvironmentMap
$legacySearchKeys = @($allEnvironmentMap.Keys | Where-Object { -not $effectiveEnvironmentMap.Contains($_) })
if (@($legacySearchKeys | Where-Object { $config.ContainsKey($_) -or $retained.Contains($allEnvironmentMap[$_]) }).Count) {
	Write-Warning 'Legacy Search settings are ignored by the default SQLite/MCP deployment and omitted from new resolved configurations. Existing Search resources are not deleted.'
}
$environmentMap = if ($nonInteractive) { $effectiveEnvironmentMap } else { $script:ConfigEnvironmentMap }
foreach ($key in $environmentMap.Keys) {
	$name = $environmentMap[$key]
	if ($name.StartsWith('CONTENT_', [StringComparison]::Ordinal) -or -not $effectiveEnvironmentMap.Contains($key)) { continue }
	if ($retained.Contains($name) -and -not [string]::IsNullOrWhiteSpace([string]$retained[$name])) { $values[$name] = [string]$retained[$name] }
	if ($config.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace([string]$config[$key])) { $values[$name] = [string]$config[$key] }
}
# Old azd values must not reactivate PDF preview. Diagnostics is enabled only by an explicit
# DIAGNOSTICS_ENABLED=true in this process (the deployment workflow); retained values are ignored.
$values.PDF_PREVIEW_ENABLED = 'false'
$values.DIAGNOSTICS_ENABLED = if ($env:DIAGNOSTICS_ENABLED -ceq 'true') { 'true' } else { 'false' }
if ($retained.Contains('DEPLOYMENT_ID')) { $values.DEPLOYMENT_ID = [string]$retained.DEPLOYMENT_ID }
if ($nonInteractive) {
	if ($values.ContainsKey('DEPLOYMENT_ID') -and $values.DEPLOYMENT_ID -cne $config.DeploymentId) { throw 'DeploymentId differs from the retained deployment. Refusing to relabel an existing environment.' }
	$values.DEPLOYMENT_ID = $config.DeploymentId
}
$values.AZURE_ENV_NAME = $EnvironmentName
$targets = @{
	AZURE_RESOURCE_GROUP = $ResourceGroupName
	AZURE_LOCATION = $Location
	AZURE_SUBSCRIPTION_ID = $SubscriptionId
}
foreach ($name in $targets.Keys) {
	if ($targets[$name]) { $values[$name] = [string]$targets[$name] }
	# Retained targets always win over defaults, but conflicting explicit/config values fail closed.
	$pinName = 'RAG_TARGET_' + $name
	$pinned = if ($retained.Contains($pinName)) { [string]$retained[$pinName] } elseif ($retained.Contains($name)) { [string]$retained[$name] } else { '' }
	if ($pinned) {
		if (($values.ContainsKey($name) -and $values[$name] -ine $pinned) -or
			($retained.Contains($name) -and $retained[$name] -ine $pinned)) {
			throw "Refusing to repoint existing environment $EnvironmentName ($name). Create a separate new azd environment manually for a different group, subscription or location."
		}
		$values[$name] = $pinned
	}
}
if (-not $nonInteractive -and -not $ResourceGroupName -and (-not $retained.Contains('AZURE_RESOURCE_GROUP') -or [string]::IsNullOrWhiteSpace([string]$retained['AZURE_RESOURCE_GROUP']))) {
	$suggestion = if ($values.ContainsKey('AZURE_RESOURCE_GROUP')) { [string]$values.AZURE_RESOURCE_GROUP } else { '' }
	$answer = Read-Host "ResourceGroupName (required; configured suggestion: $suggestion)"
	if ([string]::IsNullOrWhiteSpace($answer)) { $answer = $suggestion }
	if ([string]::IsNullOrWhiteSpace($answer)) { throw 'ResourceGroupName is required.' }
	$values.AZURE_RESOURCE_GROUP = $answer.Trim()
}
foreach ($name in @('AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION')) {
	if (-not $values.ContainsKey($name) -or [string]::IsNullOrWhiteSpace([string]$values[$name])) {
		if ($nonInteractive) { throw "Missing ConfigFile setting $name. Noninteractive deployment never prompts." }
		$values[$name] = Read-RequiredInput $name
	}
}
# No hard-coded chat model/version: availability and quota must be confirmed by the operator.
$defaults = @{
	CHAT_MODEL_DEPLOYMENT_NAME = 'chat'; CHAT_MODEL_SKU = 'GlobalStandard'; CHAT_MODEL_CAPACITY = '10'
	EMBEDDING_MODEL_NAME = 'text-embedding-3-small'; EMBEDDING_MODEL_VERSION = '1'; EMBEDDING_MODEL_DEPLOYMENT_NAME = 'embedding'
	EMBEDDING_MODEL_CAPACITY = '10'; EMBEDDING_DIMENSIONS = '1536'; CONTAINER_MIN_REPLICAS = '0'; CONTAINER_MAX_REPLICAS = '1'
	STORAGE_NETWORK_ACCESS = 'identity'
}
foreach ($name in $defaults.Keys) { if (-not $values.ContainsKey($name)) { $values[$name] = $defaults[$name] } }
if ($nonInteractive) {
	$runtimeDefaults = @{
		PDF_PREVIEW_ENABLED = 'false'
		PRESERVE_FOUNDRY_PROJECT_ASSOCIATION = 'false'; ADDITIONAL_STORAGE_IP_CIDRS = ''
		FRONTEND_AUTH_MODE = 'basic'
	}
	foreach ($name in $runtimeDefaults.Keys) { if (-not $values.ContainsKey($name)) { $values[$name] = $runtimeDefaults[$name] } }
	foreach ($name in @('PDF_PREVIEW_ENABLED', 'PRESERVE_FOUNDRY_PROJECT_ASSOCIATION')) {
		$boolean = $false
		if (-not [bool]::TryParse($values[$name], [ref]$boolean)) { throw "$name must be true or false." }
	}
	foreach ($cidr in $values.ADDITIONAL_STORAGE_IP_CIDRS.Split(',')) { if ($cidr.Trim()) { $null = Assert-PublicEgressCidr $cidr.Trim() } }
}
if ($values.STORAGE_NETWORK_ACCESS -cnotin @('identity', 'restricted')) { throw 'STORAGE_NETWORK_ACCESS must be identity or restricted.' }
if ($values.ContainsKey('FRONTEND_AUTH_MODE') -and $values.FRONTEND_AUTH_MODE -cnotin @('basic', 'entra')) { throw 'FrontendAuthMode must be basic or entra.' }
if ($retained.Contains('FRONTEND_AUTH_MODE') -and $retained.FRONTEND_AUTH_MODE -ceq 'entra' -and $values.FRONTEND_AUTH_MODE -cne 'entra') {
	throw 'This environment uses Entra ID sign-in. Switching it back to Basic authentication is not supported; deploy a new environment instead. No changes were made.'
}
if ($values.STORAGE_NETWORK_ACCESS -ceq 'identity') {
	Write-Warning 'Storage network connectivity is public; Blob data still requires Entra ID/RBAC. Anonymous Blob access and shared-key authentication remain disabled.'
}
if ($values.STORAGE_NETWORK_ACCESS -ceq 'restricted' -and
	(-not $values.ContainsKey('ALLOWED_FRONTEND_IP_CIDR') -or [string]::IsNullOrWhiteSpace([string]$values.ALLOWED_FRONTEND_IP_CIDR))) {
	if ($nonInteractive) { throw 'Restricted Storage requires allowedFrontendIpCidr in ConfigFile. Noninteractive deployment never prompts.' }
	$values.ALLOWED_FRONTEND_IP_CIDR = Read-RequiredInput 'ALLOWED_FRONTEND_IP_CIDR (operator public IPv4 CIDR for restricted Storage only)'
}
$values.ALLOWED_FRONTEND_IP_CIDR = Get-StorageOperatorCidr $values
if ($values.AZURE_RESOURCE_GROUP -notmatch '^[\p{L}\p{N}_().-]{1,90}$' -or $values.AZURE_RESOURCE_GROUP.EndsWith('.')) { throw 'Invalid ResourceGroupName.' }
$subscriptionGuid = [guid]::Empty
if (-not [guid]::TryParse($values.AZURE_SUBSCRIPTION_ID, [ref]$subscriptionGuid)) { throw 'SubscriptionId must be a GUID.' }
$values.AZURE_SUBSCRIPTION_ID = [string]$subscriptionGuid
if ($values.AZURE_LOCATION -notmatch '^[a-z0-9]+$') { throw 'Location must be the Azure location code, not its display name.' }
foreach ($name in @('CHAT_MODEL_CAPACITY', 'EMBEDDING_MODEL_CAPACITY', 'EMBEDDING_DIMENSIONS', 'CONTAINER_MAX_REPLICAS', 'CONTAINER_MIN_REPLICAS')) {
	$number = 0
	$minimum = if ($name -eq 'CONTAINER_MIN_REPLICAS') { 0 } else { 1 }
	if ($values[$name] -cnotmatch '\A(?:0|[1-9][0-9]*)\z' -or -not [int]::TryParse($values[$name], [ref]$number) -or $number -lt $minimum) { throw "$name must be an integer >= $minimum, written as decimal digits without whitespace or signs." }
}
if ([int]$values.CONTAINER_MAX_REPLICAS -lt [int]$values.CONTAINER_MIN_REPLICAS) { throw 'Maximum replicas must be >= minimum replicas.' }
if ([int]$values.CONTAINER_MAX_REPLICAS -ne 1 -or [int]$values.CONTAINER_MIN_REPLICAS -gt 1) { throw 'The demo deployment requires containerMaxReplicas: 1 and containerMinReplicas: 0 or 1. The analysis backend is always kept at one running replica for local jobs and artifacts.' }
if ($values.EMBEDDING_MODEL_NAME -notin @('text-embedding-3-small', 'text-embedding-3-large', 'text-embedding-ada-002')) { throw 'Choose a supported Azure OpenAI embedding model.' }
$dimensionLimit = if ($values.EMBEDDING_MODEL_NAME -eq 'text-embedding-3-large') { 3072 } else { 1536 }
if ([int]$values.EMBEDDING_DIMENSIONS -gt $dimensionLimit -or ($values.EMBEDDING_MODEL_NAME -eq 'text-embedding-ada-002' -and [int]$values.EMBEDDING_DIMENSIONS -ne 1536)) { throw 'Embedding dimensions are incompatible with the selected model.' }
foreach ($name in @('CHAT_MODEL_DEPLOYMENT_NAME', 'EMBEDDING_MODEL_DEPLOYMENT_NAME')) {
	if ($values[$name] -notmatch '^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$') { throw "Invalid resource name in $name." }
}
if ($values.CHAT_MODEL_DEPLOYMENT_NAME -ieq $values.EMBEDDING_MODEL_DEPLOYMENT_NAME) { throw 'Chat and embedding deployment names must differ.' }
$operator = Assert-Operator $values.AZURE_SUBSCRIPTION_ID -AllowServicePrincipal:$nonInteractive
$defaultAccount = Invoke-AzJson @('account', 'show') -Operation 'Read default Azure CLI account'
if ($defaultAccount.id -ine $values.AZURE_SUBSCRIPTION_ID) { throw 'Azure CLI default subscription differs from the target. Select the intended subscription manually before using the CLI-backed Foundry SDK.' }
$auth = Invoke-Azd -Arguments @('auth', 'login', '--check-status', '--no-prompt') -Operation 'Check azd authentication' -AllowFailure
if ($auth.ExitCode -ne 0) { throw ('azd is not authenticated. Sign in manually with azd auth login using the same Azure user/tenant as az login. No global auth.useAzCliAuth setting is changed.' + (Get-NativeFailureDetail $auth)) }
if (-not $RegisterProviders) { Assert-ProvidersRegistered $values.AZURE_SUBSCRIPTION_ID }
$groups = @(Invoke-AzJson @('group', 'list', '--subscription', $values.AZURE_SUBSCRIPTION_ID) -Operation 'Read resource groups')
$matchingGroups = @($groups | Where-Object { $_.name -ieq $values.AZURE_RESOURCE_GROUP })
$groupExists = $matchingGroups.Count -gt 0
$resourceGroupTagsJson = '{}'
if ($groupExists) {
	$group = $matchingGroups[0]
	if ($group.Contains('tags') -and $null -ne $group.tags) {
		$resourceGroupTagsJson = ConvertTo-Json -InputObject $group.tags -Compress
		if ($nonInteractive -and $group.tags.Contains('DeploymentId') -and $group.tags.DeploymentId -cne $values.DEPLOYMENT_ID) { throw 'Existing resource group DeploymentId does not match ConfigFile.' }
	}
	if ($group.location -ine $values.AZURE_LOCATION) { throw 'Existing group location does not match the retained/requested location.' }
	if ($group.Contains('tags') -and $null -ne $group.tags -and $group.tags.Contains('azd-env-name') -and $group.tags['azd-env-name'] -cne $EnvironmentName) {
		throw 'Existing resource group carries a different azd environment marker; select a separate group/environment.'
	}
	Write-Warning 'Incremental provisioning does not delete unrelated resources, but updates same-named resources in the template.'
	if (-not (Test-OwnedResourceGroup $group $EnvironmentName)) {
		if (-not $AllowExistingResourceGroup) { throw 'Existing group does not carry matching ownership tags. Explicit -AllowExistingResourceGroup plus interactive confirmation is required.' }
		if (-not $nonInteractive) {
			$confirmation = Read-RequiredInput "Type the exact existing resource group name to allow incremental updates: $($group.name)"
			if ($confirmation -cne $group.name) { throw 'Resource group confirmation did not match.' }
		}
	}
}
$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))
Assert-DeploymentPermissions $values.AZURE_SUBSCRIPTION_ID $values.AZURE_RESOURCE_GROUP $groupExists
# Read-only recovery runs even when local image settings exist: azd package may have
# saved an image that was never deployed. Keep the serving images/ports for provision.
$imageSettings = if ($groupExists) { Get-LiveProvisionImageSettings $values } else { Resolve-ProvisionImageSettings $values }
foreach ($name in $imageSettings.Keys) { $values[$name] = $imageSettings[$name] }
# Resolve once, before writes. Keep the hash OUT of $values/azd/resolved files;
# only the existing process-local secure-parameter wrapper receives it per step.
$deploymentFrontendSecret = Resolve-DeploymentFrontendBasicAuth -Values $values `
	-ExistingDeployment:($existingEnvironment -or $groupExists -or ($nonInteractive -and $config.ResolvedConfiguration)) @frontendCredentialParameters
if ($values.DIAGNOSTICS_ENABLED -ceq 'true') {
	# Fails before any Azure write. The hash stays in the process environment, never in $values/azd/resolved files.
	Assert-DiagnosticsBasicAuthSecret -Secret $env:DIAGNOSTICS_BASIC_AUTH_SECRET -FrontendSecret $deploymentFrontendSecret
}
if ($nonInteractive) { $null = Save-ResolvedDeploymentConfig -Config $config -Values $values }
Write-Host "Target: environment=$EnvironmentName; group=$($values.AZURE_RESOURCE_GROUP); subscription=$($values.AZURE_SUBSCRIPTION_ID); location=$($values.AZURE_LOCATION)"
if ($values.FRONTEND_AUTH_MODE -ceq 'entra') { Write-Host 'Frontend ingress has no IP restriction; Entra ID sign-in (this tenant) is required for application access.' }
else { Write-Host 'Frontend ingress has no IP restriction; shared Basic authentication is required for application access.' }
if ($values.STORAGE_NETWORK_ACCESS -ceq 'restricted') {
	Write-Host "Storage operator CIDR: $($values.ALLOWED_FRONTEND_IP_CIDR). Upload from this permitted egress network; no public-IP lookup is performed."
}
if (-not $nonInteractive) {
	if ((Read-RequiredInput 'Confirm model/versions, regional availability, quota and expected costs manually; type MODELS VERIFIED') -cne 'MODELS VERIFIED') { throw 'Manual model/quota confirmation is required.' }
}
if ($RegisterProviders) {
	# Subscription-wide writes require explicit opt-in and all target/permission/confirmation gates above.
	Assert-ProvidersRegistered $values.AZURE_SUBSCRIPTION_ID -RegisterMissing
}
if ($nonInteractive) { Assert-RequestedChatModel $values }
if ($existingEnvironment) {
	$null = Invoke-Azd -Arguments @('env', 'select', $EnvironmentName, '--no-prompt') -Operation 'Select existing local azd environment'
}
else {
	$null = Invoke-Azd -Arguments @('env', 'new', $EnvironmentName, '--subscription', $values.AZURE_SUBSCRIPTION_ID,
		'--location', $values.AZURE_LOCATION, '--no-prompt') -Operation 'Create isolated local azd environment'
}
$values.AZURE_PRINCIPAL_ID = $operator.PrincipalId
$values.AZURE_TENANT_ID = $operator.TenantId
$values.AZURE_PRINCIPAL_TYPE = $operator.PrincipalType
foreach ($name in @('AZURE_RESOURCE_GROUP', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID')) { $values['RAG_TARGET_' + $name] = $values[$name] }
foreach ($name in $values.Keys) { Set-AzdValue $EnvironmentName $name ([string]$values[$name]) }
$entraClientSecret = $null
if ($values.FRONTEND_AUTH_MODE -ceq 'entra') {
	# Reruns must reuse this environment's saved registration, never create another.
	foreach ($name in @('ENTRA_CLIENT_ID', 'ENTRA_TENANT_ID')) {
		if ($retained.Contains($name) -and -not [string]::IsNullOrWhiteSpace([string]$retained[$name])) { $values[$name] = [string]$retained[$name] }
	}
	# Kept in this local only; IDs are saved to azd, the secret never is.
	$entraClientSecret = Initialize-FrontendEntraApplication -EnvironmentName $EnvironmentName -Values $values
}
Write-Host 'Provisioning infrastructure once (azd provision); failures include a masked log and diagnostic tail.'
Invoke-WithFrontendAuth -Values $values -Secret $deploymentFrontendSecret -EntraClientSecret $entraClientSecret -Action {
	$null = Invoke-Azd -Arguments @('provision', '--environment', $EnvironmentName, '--no-prompt') -Operation 'Provision infrastructure (single invocation)'
}
$values = Get-AzdValues $EnvironmentName
foreach ($name in @('AZURE_RESOURCE_GROUP', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID')) {
	if ((Get-RequiredValue $values $name) -ine (Get-RequiredValue $values ('RAG_TARGET_' + $name))) { throw 'Provisioned output changed the pinned target; refusing to upload or deploy.' }
}
if ($values.FRONTEND_AUTH_MODE -ceq 'entra') { Set-FrontendEntraRedirectUri -Values $values }
Write-Host 'Foundry/model and infrastructure are provisioned without AI Search. Storage is retained; PDF upload and search indexing are skipped. Existing Search resources are not deleted.'

Write-Host 'Deploying all apps using azd remote builds (no separate ACR build).'
Invoke-WithFrontendAuth -Values $values -Secret $deploymentFrontendSecret -EntraClientSecret $entraClientSecret -Action {
	$null = Invoke-Azd -Arguments @('deploy', '--all', '--environment', $EnvironmentName, '--no-prompt') -Operation 'Deploy all applications'
}
$values = Get-AzdValues $EnvironmentName
. (Join-Path $PSScriptRoot 'health-checks.ps1')
Assert-DeployedApplications $values
if ($values.FRONTEND_AUTH_MODE -ceq 'entra') {
	Write-Host "Entra app registration $EnvironmentName-frontend-auth ($($values.ENTRA_CLIENT_ID)) is outside the resource group. Delete it after deleting the group: az ad app delete --id $($values.ENTRA_CLIENT_ID)"
}
