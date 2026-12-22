import { healthProbes, replicaScale } from '../modules/container-apps/settings.bicep'

param location string
param namePrefix string
param registryName string
param environmentName string
param backendIdentityName string
param frontendIdentityName string
param backendAppName string
param frontendAppName string
@minLength(1)
@maxLength(24)
param imageTag string
@secure()
@minLength(1)
param frontendBasicAuthSecret string

var tags = {
  application: 'benefit-search-preview'
  'deployment-prefix': namePrefix
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: registryName
}
resource environment 'Microsoft.App/managedEnvironments@2025-07-01' existing = {
  name: environmentName
}
resource backendIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: backendIdentityName
}
resource frontendIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: frontendIdentityName
}

resource backend 'Microsoft.App/containerApps@2025-07-01' = {
  name: backendAppName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${backendIdentity.id}': {}
    }
  }
  properties: {
    environmentId: environment.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        allowInsecure: false
        targetPort: 8000
        transport: 'http'
      }
      registries: [{ server: registry.properties.loginServer, identity: backendIdentity.id }]
    }
    template: {
      revisionSuffix: imageTag
      containers: [{
        name: 'backend'
        image: '${registry.properties.loginServer}/service-search-backend:${imageTag}'
        resources: { cpu: json('0.5'), memory: '1Gi' }
        probes: [for probe in healthProbes(8000, '/health'): union(probe, probe.type == 'Readiness' ? {
          httpGet: { port: 8000, path: '/ready', scheme: 'HTTP' }
        } : {})]
        env: [
          { name: 'SERVICE_SEARCH_DATA_PATH', value: '/app/data/services.csv' }
          { name: 'DIAGNOSTICS_ENABLED', value: 'false' }
          { name: 'LOCAL_DIAGNOSTICS_ENABLED', value: 'false' }
        ]
      }]
      scale: replicaScale(0, 1)
    }
  }
}

resource frontend 'Microsoft.App/containerApps@2025-07-01' = {
  name: frontendAppName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${frontendIdentity.id}': {}
    }
  }
  properties: {
    environmentId: environment.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        allowInsecure: false
        targetPort: 8080
        transport: 'http'
      }
      registries: [{ server: registry.properties.loginServer, identity: frontendIdentity.id }]
      secrets: [{ name: 'frontend-basic-auth', value: frontendBasicAuthSecret }]
    }
    template: {
      revisionSuffix: imageTag
      containers: [{
        name: 'frontend'
        image: '${registry.properties.loginServer}/service-search-frontend:${imageTag}'
        resources: { cpu: json('0.25'), memory: '0.5Gi' }
        probes: healthProbes(8080, '/health')
        env: [
          { name: 'BACKEND_ORIGIN', value: 'https://${backend.properties.configuration.ingress.fqdn}' }
          { name: 'FRONTEND_BASIC_AUTH_SECRET', secretRef: 'frontend-basic-auth' }
          { name: 'DIAGNOSTICS_ENABLED', value: 'false' }
        ]
      }]
      scale: replicaScale(0, 1)
    }
  }
}
