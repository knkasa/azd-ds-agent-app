param backendName string
param frontendName string
param location string
param tags object

resource backend 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: backendName
  location: location
  tags: tags
}

resource frontend 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: frontendName
  location: location
  tags: tags
}

output backendPrincipalId string = backend.properties.principalId
output frontendPrincipalId string = frontend.properties.principalId