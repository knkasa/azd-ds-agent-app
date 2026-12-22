param location string
@minLength(2)
@maxLength(18)
param namePrefix string

var suffix = uniqueString(subscription().id, resourceGroup().name, namePrefix)
var tags = {
  application: 'benefit-search-preview'
  'deployment-prefix': namePrefix
}
var registryName = 'bsr${suffix}'
var environmentName = '${namePrefix}-env'
var backendIdentityName = '${namePrefix}-backend-id'
var frontendIdentityName = '${namePrefix}-frontend-id'

module monitoring '../modules/monitoring/main.bicep' = {
  name: 'preview-monitoring'
  params: {
    name: '${namePrefix}-logs'
    location: location
    tags: tags
  }
}

module identities '../modules/container-apps/identities.bicep' = {
  name: 'preview-identities'
  params: {
    backendName: backendIdentityName
    frontendName: frontendIdentityName
    location: location
    tags: tags
  }
}

module registry '../modules/container-registry/main.bicep' = {
  name: 'preview-registry'
  params: {
    name: registryName
    location: location
    tags: tags
  }
}

module environment '../modules/container-apps/environment.bicep' = {
  name: 'preview-environment'
  params: {
    name: environmentName
    location: location
    workspaceName: monitoring.outputs.name
    tags: tags
  }
}

module pullRoles '../modules/container-registry/roles.bicep' = {
  name: 'preview-pull-roles'
  params: {
    name: registry.outputs.name
    backendPrincipalId: identities.outputs.backendPrincipalId
    frontendPrincipalId: identities.outputs.frontendPrincipalId
  }
}

output configuration object = {
  registryName: registry.outputs.name
  registryServer: registry.outputs.endpoint
  environmentName: environmentName
  backendIdentityName: backendIdentityName
  frontendIdentityName: frontendIdentityName
  backendAppName: '${namePrefix}-backend'
  frontendAppName: '${namePrefix}-frontend'
}
