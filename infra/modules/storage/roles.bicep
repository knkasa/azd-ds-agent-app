param name string
param containerName string
param deploymentPrincipalId string
@allowed(['User', 'ServicePrincipal'])
param deploymentPrincipalType string = 'User'
param backendPrincipalId string

var blobReaderRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1')
var blobContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')

resource storage 'Microsoft.Storage/storageAccounts@2025-01-01' existing = {
  name: name
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' existing = {
  parent: storage
  name: 'default'
}

resource documents 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' existing = {
  parent: blobService
  name: containerName
}

resource deploymentUpload 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(documents.id, deploymentPrincipalId, blobContributorRoleId)
  scope: documents
  properties: {
    principalId: deploymentPrincipalId
    principalType: deploymentPrincipalType
    roleDefinitionId: blobContributorRoleId
  }
}

resource backendRead 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(documents.id, backendPrincipalId, blobReaderRoleId)
  scope: documents
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: blobReaderRoleId
  }
}