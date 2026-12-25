targetScope = 'subscription'

@description('azd environment name. Together with the subscription and resource group, determines all resource names.')
@minLength(1)
@maxLength(64)
param environmentName string

@description('Single Azure region for the resource group and all regional resources. Verify model availability and quota before deployment.')
@minLength(1)
param location string

@description('Explicitly selected resource group. Existing groups require approval in the deployment orchestrator before invoking this template.')
@minLength(1)
@maxLength(90)
param resourceGroupName string

@description('Must equal location; separate name provided for subscription-scope tooling compatibility.')
param resourceGroupLocation string = location

@description('Optional deployment correlation tag. Empty omits DeploymentId from template-owned tags.')
param deploymentId string = ''

@description('Existing resource group tags as a Base64-encoded UTF-8 JSON object, safe for azd string substitution. Nonempty takes precedence over resourceGroupTagsJson.')
param resourceGroupTagsBase64 string = ''

@description('Legacy direct-Bicep input for existing resource group tags as a JSON object. Used only when resourceGroupTagsBase64 is empty; not mapped through azd.')
param resourceGroupTagsJson string = ''

@description('Object ID (not application/client ID) of the deployment operator user or service principal.')
@minLength(36)
@maxLength(36)
param principalId string

@allowed(['User', 'ServicePrincipal'])
param deploymentPrincipalType string = 'User'

@description('Explicit chat model selection; there is deliberately no model/version default.')
@minLength(1)
param chatModelName string

@minLength(1)
param chatModelVersion string

@minLength(1)
param chatDeploymentName string = 'chat'

@minLength(1)
param chatModelSku string = 'GlobalStandard'

@minValue(1)
param chatModelCapacity int = 10

@minLength(1)
param embeddingModelName string = 'text-embedding-3-small'

@minLength(1)
param embeddingModelVersion string = '1'

@minLength(1)
param embeddingDeploymentName string = 'embedding'

@minValue(1)
param embeddingModelCapacity int = 10

@description('Index/vectorizer setting, not an ARM model deployment property. Must match the selected embedding model and ingestion configuration.')
@minValue(1)
@maxValue(3072)
param embeddingDimensions int = 1536

@description('Legacy name: operator public IPv4 CIDR for Storage only. Required in restricted Storage mode; optional in identity mode. Never use 0.0.0.0/0.')
param allowedFrontendIpCidr string = ''

@secure()
param frontendBasicAuthSecret string = ''

@description('basic: Nginx shared Basic login. entra: Container Apps Entra ID authentication only.')
@allowed(['basic', 'entra'])
param frontendAuthMode string = 'basic'

param entraClientId string = ''

param entraTenantId string = ''

@secure()
param entraClientSecret string = ''

param diagnosticsEnabled bool = false
@secure()
param diagnosticsBasicAuthSecret string = ''

@minValue(0)
@maxValue(2)
param containerMinReplicas int = 0

@minValue(1)
@maxValue(2)
param containerMaxReplicas int = 2

param pdfPreviewEnabled bool = false

@description('identity permits public network connectivity but requires Entra ID/RBAC for Blob data; restricted additionally enforces Storage firewall rules.')
@allowed(['identity', 'restricted'])
param storageNetworkAccess string = 'identity'

@description('Retain the known single existing Foundry project association on updates; leave false for first provisioning before the child project exists.')
param preserveFoundryProjectAssociation bool = false

param additionalStorageIpCidrs string = ''

@description('azd-managed published image reference. Empty only for first provisioning; retain on subsequent runs.')
param backendImageName string = ''

@description('azd-managed published image reference. Empty only for first provisioning; retain on subsequent runs.')
param frontendImageName string = ''

var deploymentLocation = resourceGroupLocation == location
	? location
	: fail('resourceGroupLocation must equal location. Use one region for the entire environment.')

var tags = union({
	'azd-env-name': environmentName
	'pdf-rag-template': 'true'
}, empty(deploymentId) ? {} : { DeploymentId: deploymentId })

// ARM cannot distinguish an approved existing RG from an unapproved one. Scripts MUST
// check existence, location and ownership tags and get explicit approval before deployment.
resource resourceGroup 'Microsoft.Resources/resourceGroups@2025-04-01' = {
	name: resourceGroupName
	location: deploymentLocation
	tags: union(empty(resourceGroupTagsBase64) ? (empty(resourceGroupTagsJson) ? {} : json(resourceGroupTagsJson)) : base64ToJson(resourceGroupTagsBase64), tags)
}

module resources 'resources.bicep' = {
	name: 'resources-${uniqueString(subscription().id, resourceGroupName, environmentName)}'
	scope: resourceGroup
	params: {
		environmentName: environmentName
		location: deploymentLocation
		deploymentId: deploymentId
		principalId: principalId
		deploymentPrincipalType: deploymentPrincipalType
		chatModelName: chatModelName
		chatModelVersion: chatModelVersion
		chatDeploymentName: chatDeploymentName
		chatModelSku: chatModelSku
		chatModelCapacity: chatModelCapacity
		embeddingModelName: embeddingModelName
		embeddingModelVersion: embeddingModelVersion
		embeddingDeploymentName: embeddingDeploymentName
		embeddingModelCapacity: embeddingModelCapacity
		embeddingDimensions: embeddingDimensions
		allowedFrontendIpCidr: allowedFrontendIpCidr
		frontendBasicAuthSecret: frontendBasicAuthSecret
		frontendAuthMode: frontendAuthMode
		entraClientId: entraClientId
		entraTenantId: entraTenantId
		entraClientSecret: entraClientSecret
		diagnosticsEnabled: diagnosticsEnabled
		diagnosticsBasicAuthSecret: diagnosticsBasicAuthSecret
		containerMinReplicas: containerMinReplicas
		containerMaxReplicas: containerMaxReplicas
		pdfPreviewEnabled: pdfPreviewEnabled
		storageNetworkAccess: storageNetworkAccess
		preserveFoundryProjectAssociation: preserveFoundryProjectAssociation
		additionalStorageIpCidrs: additionalStorageIpCidrs
		backendImageName: backendImageName
		frontendImageName: frontendImageName
		tags: tags
	}
}

output AZURE_LOCATION string = deploymentLocation
output AZURE_RESOURCE_GROUP string = resourceGroup.name
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = resources.outputs.registryEndpoint
output AZURE_CONTAINER_REGISTRY_NAME string = resources.outputs.registryName
output BACKEND_APP_NAME string = resources.outputs.backendAppName
output FRONTEND_APP_NAME string = resources.outputs.frontendAppName
output FRONTEND_URL string = resources.outputs.frontendUrl
output AZURE_AI_PROJECT_ENDPOINT string = resources.outputs.projectEndpoint
output AZURE_LANGUAGE_ENDPOINT string = resources.outputs.languageEndpoint
output AZURE_STORAGE_ACCOUNT_NAME string = resources.outputs.storageAccountName
output AZURE_STORAGE_RESOURCE_ID string = resources.outputs.storageResourceId
output AZURE_STORAGE_CONTAINER_NAME string = resources.outputs.storageContainerName
output FOUNDRY_ACCOUNT_ENDPOINT string = resources.outputs.foundryAccountEndpoint
output AZURE_OPENAI_ENDPOINT string = resources.outputs.openAIEndpoint
output CHAT_MODEL_DEPLOYMENT_NAME string = chatDeploymentName
output EMBEDDING_MODEL_DEPLOYMENT_NAME string = embeddingDeploymentName
output EMBEDDING_MODEL_NAME string = embeddingModelName
output EMBEDDING_DIMENSIONS int = embeddingDimensions
