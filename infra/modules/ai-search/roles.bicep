param name string
param foundryPrincipalId string
param projectPrincipalId string
param deploymentPrincipalId string
@allowed(['User', 'ServicePrincipal'])
param deploymentPrincipalType string = 'User'
param backendPrincipalId string

var serviceContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7ca78c08-252a-4471-8644-bb5ff32d4ba0')
var indexContributorRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '8ebe5a00-799e-43f5-93ac-243d3dce84a7')
var indexReaderRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '1407120a-92aa-4202-b7e9-c0e197c71c8f')

resource search 'Microsoft.Search/searchServices@2025-05-01' existing = {
  name: name
}

resource backendRead 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(search.id, backendPrincipalId, indexReaderRoleId)
  scope: search
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: indexReaderRoleId
  }
}

// Current Agent Service Search connection requirements: BOTH contributor roles.
// Do not silently substitute Index Data Reader for the account's identity.
resource foundryAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for roleId in [serviceContributorRoleId, indexContributorRoleId]: {
  name: guid(search.id, foundryPrincipalId, roleId)
  scope: search
  properties: {
    principalId: foundryPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: roleId
  }
}]

// The project's managed identity also executes the agent's Search tool.
resource projectAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for roleId in [indexReaderRoleId, serviceContributorRoleId]: {
  name: guid(search.id, projectPrincipalId, roleId)
  scope: search
  properties: {
    principalId: projectPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: roleId
  }
}]

resource deploymentAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for roleId in [serviceContributorRoleId, indexReaderRoleId]: {
  name: guid(search.id, deploymentPrincipalId, roleId)
  scope: search
  properties: {
    principalId: deploymentPrincipalId
    principalType: deploymentPrincipalType
    roleDefinitionId: roleId
  }
}]