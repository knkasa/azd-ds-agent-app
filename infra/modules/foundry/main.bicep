param name string
param projectName string
param location string
param tags object
param chatModelName string
param chatModelVersion string
param chatDeploymentName string
param chatModelSku string
param chatModelCapacity int
param embeddingModelName string
param embeddingModelVersion string
param embeddingDeploymentName string
param embeddingModelCapacity int
param preserveExistingProjectAssociation bool = false

var accountProperties = {
  allowProjectManagement: true
  customSubDomainName: name
  disableLocalAuth: true
  publicNetworkAccess: 'Enabled'
}

resource account 'Microsoft.CognitiveServices/accounts@2026-07-01' = {
  name: name
  location: location
  tags: tags
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: union(accountProperties, preserveExistingProjectAssociation ? {
    associatedProjects: [projectName]
    defaultProject: projectName
  } : {})
}

resource project 'Microsoft.CognitiveServices/accounts/projects@2026-07-01' = {
  parent: account
  name: projectName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    displayName: projectName
    description: 'Benefit Search project with Microsoft Entra authentication and local SQLite/MCP tools.'
  }
  // Wait for both model deployments before another operation on the same account.
  dependsOn: [embedding]
}

resource chat 'Microsoft.CognitiveServices/accounts/deployments@2026-07-01' = {
  parent: account
  name: chatDeploymentName
  sku: {
    name: chatModelSku
    capacity: chatModelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: chatModelName
      version: chatModelVersion
    }
    raiPolicyName: 'Microsoft.DefaultV2'
    versionUpgradeOption: 'NoAutoUpgrade'
  }
}

// Serialize account deployment writes to avoid concurrent-operation conflicts.
resource embedding 'Microsoft.CognitiveServices/accounts/deployments@2026-07-01' = {
  parent: account
  name: embeddingDeploymentName != chatDeploymentName
    ? embeddingDeploymentName
    : fail('Chat and embedding deployment names must differ.')
  sku: {
    name: 'Standard'
    capacity: embeddingModelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: embeddingModelName
      version: embeddingModelVersion
    }
    raiPolicyName: 'Microsoft.DefaultV2'
    versionUpgradeOption: 'NoAutoUpgrade'
  }
  dependsOn: [chat]
}

output name string = account.name
output projectName string = project.name
output principalId string = account.identity.principalId
output projectPrincipalId string = project.identity.principalId
output accountEndpoint string = 'https://${account.name}.services.ai.azure.com'
output projectEndpoint string = 'https://${account.name}.services.ai.azure.com/api/projects/${project.name}'
output languageEndpoint string = 'https://${account.name}.cognitiveservices.azure.com'
output openAIEndpoint string = 'https://${account.name}.openai.azure.com'