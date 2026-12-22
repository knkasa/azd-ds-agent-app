targetScope = 'subscription'

@minLength(1)
@maxLength(90)
param resourceGroupName string

@minLength(1)
param location string

@minLength(2)
@maxLength(18)
param namePrefix string

// The orchestrator must reject existing resource groups before this template is invoked.
resource group 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: resourceGroupName
  location: location
  tags: {
    application: 'benefit-search-preview'
    'deployment-prefix': namePrefix
  }
}

module foundation 'resources.bicep' = {
  name: 'benefit-search-foundation'
  scope: group
  params: {
    location: location
    namePrefix: namePrefix
  }
}

output configuration object = foundation.outputs.configuration
