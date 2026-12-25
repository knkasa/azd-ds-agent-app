targetScope = 'resourceGroup'

import { resourceNames } from './naming.bicep'

param environmentName string
param location string
param deploymentId string = ''
param principalId string
@allowed(['User', 'ServicePrincipal'])
param deploymentPrincipalType string = 'User'
param chatModelName string
param chatModelVersion string
param chatDeploymentName string
param chatModelSku string
param chatModelCapacity int
param embeddingModelName string
param embeddingModelVersion string
param embeddingDeploymentName string
param embeddingModelCapacity int
param embeddingDimensions int
param allowedFrontendIpCidr string
@secure()
param frontendBasicAuthSecret string
param frontendAuthMode string
param entraClientId string
param entraTenantId string
@secure()
param entraClientSecret string
param diagnosticsEnabled bool
@secure()
param diagnosticsBasicAuthSecret string
param containerMinReplicas int
param containerMaxReplicas int
param pdfPreviewEnabled bool
@allowed(['identity', 'restricted'])
param storageNetworkAccess string
param preserveFoundryProjectAssociation bool
param additionalStorageIpCidrs string
param backendImageName string
param frontendImageName string
param tags object

var names = resourceNames(uniqueString(subscription().id, resourceGroup().name, environmentName))

module monitoring 'modules/monitoring/main.bicep' = {
  name: 'monitoring'
  params: {
    name: names.workspace
    location: location
    tags: tags
    diagnosticsEnabled: diagnosticsEnabled
    backendPrincipalId: identities.outputs.backendPrincipalId
  }
}

module identities 'modules/container-apps/identities.bicep' = {
  name: 'app-identities'
  params: {
    backendName: names.backendIdentity
    frontendName: names.frontendIdentity
    location: location
    tags: tags
  }
}

module registry 'modules/container-registry/main.bicep' = {
  name: 'registry'
  params: {
    name: names.registry
    location: location
    tags: tags
  }
}

module storage 'modules/storage/main.bicep' = {
  name: 'storage'
  params: {
    name: names.storage
    containerName: names.documents
    location: location
    operatorIpCidr: allowedFrontendIpCidr
    networkAccess: storageNetworkAccess
    additionalOperatorIpCidrs: additionalStorageIpCidrs
    tags: tags
    diagnosticsEnabled: diagnosticsEnabled
    backendPrincipalId: identities.outputs.backendPrincipalId
  }
}

module foundry 'modules/foundry/main.bicep' = {
  name: 'foundry'
  params: {
    name: names.foundry
    projectName: names.project
    location: location
    chatModelName: chatModelName
    chatModelVersion: chatModelVersion
    chatDeploymentName: chatDeploymentName
    chatModelSku: chatModelSku
    chatModelCapacity: chatModelCapacity
    embeddingModelName: embeddingModelName
    embeddingModelVersion: embeddingModelVersion
    embeddingDeploymentName: embeddingDeploymentName
    embeddingModelCapacity: embeddingModelCapacity
    preserveExistingProjectAssociation: preserveFoundryProjectAssociation
    tags: tags
  }
}

module storageRoles 'modules/storage/roles.bicep' = {
  name: 'storage-roles'
  params: {
    name: storage.outputs.name
    containerName: storage.outputs.containerName
    deploymentPrincipalId: principalId
    deploymentPrincipalType: deploymentPrincipalType
    backendPrincipalId: identities.outputs.backendPrincipalId
  }
}

module foundryRoles 'modules/foundry/roles.bicep' = {
  name: 'foundry-roles'
  params: {
    name: foundry.outputs.name
    projectName: foundry.outputs.projectName
    projectPrincipalId: foundry.outputs.projectPrincipalId
    backendPrincipalId: identities.outputs.backendPrincipalId
    deploymentPrincipalId: principalId
    deploymentPrincipalType: deploymentPrincipalType
  }
}

module registryRoles 'modules/container-registry/roles.bicep' = {
  name: 'registry-roles'
  params: {
    name: registry.outputs.name
    backendPrincipalId: identities.outputs.backendPrincipalId
    frontendPrincipalId: identities.outputs.frontendPrincipalId
  }
}

module managedEnvironment 'modules/container-apps/environment.bicep' = {
  name: 'container-environment'
  params: {
    name: names.managedEnvironment
    location: location
    workspaceName: monitoring.outputs.name
    tags: tags
  }
}

// Full ARM ordering, including all cross-service role assignments, before starting apps.
// RBAC data-plane propagation can still take several minutes after ARM completes.
module backend 'modules/container-apps/backend.bicep' = {
  name: 'backend'
  params: {
    environmentName: environmentName
    location: location
    deploymentId: deploymentId
    imageName: backendImageName
    diagnosticsEnabled: diagnosticsEnabled
    diagnosticsBasicAuthSecret: diagnosticsBasicAuthSecret
    chatDeploymentName: chatDeploymentName
    pdfPreviewEnabled: pdfPreviewEnabled
  }
  dependsOn: [managedEnvironment, registryRoles, foundryRoles, storageRoles, monitoring, storage]
}

module frontend 'modules/container-apps/frontend.bicep' = {
  name: 'frontend'
  params: {
    environmentName: environmentName
    location: location
    deploymentId: deploymentId
    imageName: frontendImageName
    frontendBasicAuthSecret: frontendBasicAuthSecret
    frontendAuthMode: frontendAuthMode
    entraClientId: entraClientId
    entraTenantId: entraTenantId
    entraClientSecret: entraClientSecret
    diagnosticsEnabled: diagnosticsEnabled
    diagnosticsBasicAuthSecret: diagnosticsBasicAuthSecret
    containerMinReplicas: containerMinReplicas
    containerMaxReplicas: containerMaxReplicas
  }
  dependsOn: [backend, registryRoles, foundryRoles, storageRoles]
}

output registryEndpoint string = registry.outputs.endpoint
output registryName string = registry.outputs.name
output backendAppName string = names.backend
output frontendAppName string = names.frontend
output frontendUrl string = frontend.outputs.FRONTEND_URL
output projectEndpoint string = foundry.outputs.projectEndpoint
output languageEndpoint string = foundry.outputs.languageEndpoint
output storageAccountName string = storage.outputs.name
output storageResourceId string = storage.outputs.id
output storageContainerName string = storage.outputs.containerName
output foundryAccountEndpoint string = foundry.outputs.accountEndpoint
output openAIEndpoint string = foundry.outputs.openAIEndpoint
output embeddingVectorDimensions int = embeddingDimensions