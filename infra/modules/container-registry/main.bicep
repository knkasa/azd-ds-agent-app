param name string
param location string
param tags object

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' = {
  name: name
  location: location
  tags: tags
  sku: {
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: 'Enabled'
    policies: {
      // Required for managed-identity image pulls by Azure Container Apps.
      azureADAuthenticationAsArmPolicy: {
        status: 'enabled'
      }
    }
  }
}

output name string = registry.name
output endpoint string = registry.properties.loginServer