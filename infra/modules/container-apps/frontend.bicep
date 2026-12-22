import { resourceNames } from '../../naming.bicep'
import { healthProbes, replicaScale } from './settings.bicep'

@minLength(1)
param environmentName string
param location string
param deploymentId string = ''
param expectedAppName string = ''
param imageName string = ''
@secure()
param frontendBasicAuthSecret string = ''
param diagnosticsEnabled bool = false
@secure()
param diagnosticsBasicAuthSecret string = ''
@minValue(0)
param containerMinReplicas int = 0
@minValue(1)
@maxValue(2)
param containerMaxReplicas int = 2

var names = resourceNames(uniqueString(subscription().id, resourceGroup().name, environmentName))
var appName = empty(expectedAppName) || expectedAppName == names.frontend
  ? names.frontend
  : fail('FRONTEND_APP_NAME does not match the deterministic app name. Reconcile deployment targets before publishing.')
var bootstrap = empty(imageName)
var port = bootstrap ? 80 : 8080
var tags = union({
  'azd-env-name': environmentName
  'pdf-rag-template': 'true'
  'azd-service-name': 'frontend'
}, empty(deploymentId) ? {} : { DeploymentId: deploymentId })

resource managedEnvironment 'Microsoft.App/managedEnvironments@2025-07-01' existing = {
  name: names.managedEnvironment
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: names.registry
}

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: names.frontendIdentity
}

resource backend 'Microsoft.App/containerApps@2025-07-01' existing = {
  name: names.backend
}

resource frontend 'Microsoft.App/containerApps@2025-07-01' = {
  name: appName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    environmentId: managedEnvironment.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: !bootstrap
        allowInsecure: false
        targetPort: port
        transport: 'http'
        ipSecurityRestrictions: []
      }
      registries: [
        {
          server: registry.properties.loginServer
          identity: identity.id
        }
      ]
      secrets: concat(bootstrap && empty(frontendBasicAuthSecret) ? [] : [
        {
          name: 'frontend-basic-auth'
          value: !empty(frontendBasicAuthSecret) ? frontendBasicAuthSecret : fail('FRONTEND_BASIC_AUTH_SECRET is required for application images.')
        }
      ], diagnosticsEnabled ? [
        {
          name: 'diagnostics-basic-auth'
          value: !empty(diagnosticsBasicAuthSecret) ? diagnosticsBasicAuthSecret : fail('DIAGNOSTICS_BASIC_AUTH_SECRET is required when diagnostics is enabled.')
        }
      ] : [])
    }
    template: {
      containers: [
        {
          name: 'frontend'
          image: bootstrap ? 'mcr.microsoft.com/k8se/quickstart:latest' : imageName
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          probes: healthProbes(port, bootstrap ? '/' : '/health')
          env: concat([
            {
              // Runtime Nginx proxy configuration only; never exposed to browser JS.
              name: 'BACKEND_ORIGIN'
              value: 'https://${backend.properties.configuration.ingress.fqdn}'
            }
          ], bootstrap ? [] : [
            {
              name: 'FRONTEND_BASIC_AUTH_SECRET'
              secretRef: 'frontend-basic-auth'
            }
          ], bootstrap || !diagnosticsEnabled ? [] : [
            {
              name: 'DIAGNOSTICS_ENABLED'
              value: 'true'
            }
            {
              name: 'DIAGNOSTICS_BASIC_AUTH_SECRET'
              secretRef: 'diagnostics-basic-auth'
            }
          ])
        }
      ]
      scale: replicaScale(containerMinReplicas, containerMaxReplicas)
    }
  }
}

output FRONTEND_APP_NAME string = frontend.name
output FRONTEND_URL string = 'https://${frontend.name}.${managedEnvironment.properties.defaultDomain}'