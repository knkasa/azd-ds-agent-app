param name string
param projectName string
param projectPrincipalId string
param backendPrincipalId string
param deploymentPrincipalId string
@allowed(['User', 'ServicePrincipal'])
param deploymentPrincipalType string = 'User'

var cognitiveServicesUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'a97b65f3-24c7-4388-baec-2e87135dc908')
var foundryUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '53ca6127-db72-4b80-b1b0-d745d6d5456d')
var agentConsumerRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'eed3b665-ab3a-47b6-8f48-c9382fb1dad6')

resource account 'Microsoft.CognitiveServices/accounts@2026-07-01' existing = {
  name: name
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2026-07-01' existing = {
  parent: account
  name: projectName
}

// Mandatory input PII uses account-level Language, not Foundry project permissions.
resource backendLanguageAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, backendPrincipalId, cognitiveServicesUserRoleId)
  scope: account
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: cognitiveServicesUserRoleId
  }
}

// The local CLI-backed runtime needs the same Language data-plane access.
resource deploymentLanguageAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, deploymentPrincipalId, cognitiveServicesUserRoleId)
  scope: account
  properties: {
    principalId: deploymentPrincipalId
    principalType: deploymentPrincipalType
    roleDefinitionId: cognitiveServicesUserRoleId
  }
}

resource projectAccountAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, projectPrincipalId, foundryUserRoleId)
  scope: account
  properties: {
    principalId: projectPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: foundryUserRoleId
  }
}

resource backendConsume 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(project.id, backendPrincipalId, agentConsumerRoleId)
  scope: project
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: agentConsumerRoleId
  }
}

// Agent calls require Azure AI User in addition to Foundry Agent Consumer.
resource backendProjectAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(project.id, backendPrincipalId, foundryUserRoleId)
  scope: project
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: foundryUserRoleId
  }
}

resource deploymentConfigure 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(project.id, deploymentPrincipalId, foundryUserRoleId)
  scope: project
  properties: {
    principalId: deploymentPrincipalId
    principalType: deploymentPrincipalType
    roleDefinitionId: foundryUserRoleId
  }
}