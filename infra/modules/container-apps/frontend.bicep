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
@description('basic: Nginx shared Basic login. entra: Container Apps Entra ID authentication only.')
@allowed(['basic', 'entra'])
param frontendAuthMode string = 'basic'
@description('Existing Entra app registration (client) ID for Entra mode.')
param entraClientId string = ''
@description('Entra tenant ID for Entra mode.')
param entraTenantId string = ''
@secure()
@description('Entra app registration client secret for Entra mode; supplied process-locally, never stored in azd env.')
param entraClientSecret string = ''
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
var entraMode = frontendAuthMode == 'entra'
// Matches the name the Azure portal uses, so redeployment keeps the existing provider secret.
var entraSecretName = 'microsoft-provider-authentication-secret'
var validEntraClientId = !entraMode || (length(entraClientId) == 36 && length(split(entraClientId, '-')) == 5)
  ? entraClientId
  : fail('ENTRA_CLIENT_ID must be the app registration GUID when FRONTEND_AUTH_MODE is entra.')
var validEntraTenantId = !entraMode || (length(entraTenantId) == 36 && length(split(entraTenantId, '-')) == 5)
  ? entraTenantId
  : fail('ENTRA_TENANT_ID must be the tenant GUID when FRONTEND_AUTH_MODE is entra.')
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
      secrets: concat(entraMode ? [
        {
          name: entraSecretName
          value: !empty(entraClientSecret) ? entraClientSecret : fail('ENTRA_CLIENT_SECRET is required when FRONTEND_AUTH_MODE is entra.')
        }
      ] : bootstrap && empty(frontendBasicAuthSecret) ? [] : [
        {
          name: 'frontend-basic-auth'
          value: !empty(frontendBasicAuthSecret) ? frontendBasicAuthSecret : fail('FRONTEND_BASIC_AUTH_SECRET is required for application images.')
        }
      ], !diagnosticsEnabled ? [] : entraMode ? fail('Diagnostics Basic authentication is not supported when FRONTEND_AUTH_MODE is entra.') : [
        {
          name: 'diagnostics-basic-auth'
          value: !empty(diagnosticsBasicAuthSecret) ? diagnosticsBasicAuthSecret : fail('DIAGNOSTICS_BASIC_AUTH_SECRET is required when diagnostics is enabled.')
        }
      ])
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
          ], bootstrap ? [] : entraMode ? [
            {
              name: 'FRONTEND_AUTH_MODE'
              value: 'entra'
            }
          ] : [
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

// Entra mode: built-in authentication in front of Nginx. /health stays anonymous for
// readiness checks; Nginx still exempts only that exact path from its principal check.
resource frontendAuth 'Microsoft.App/containerApps/authConfigs@2025-07-01' = if (entraMode) {
  parent: frontend
  name: 'current'
  properties: {
    platform: {
      enabled: true
    }
    globalValidation: {
      unauthenticatedClientAction: 'RedirectToLoginPage'
      redirectToProvider: 'azureactivedirectory'
      excludedPaths: [
        '/health'
      ]
    }
    login: {
      // The sign-in CSRF check rejects cookie-authenticated browser POSTs whose
      // Origin/Referer is not listed here, including the app's own origin.
      allowedExternalRedirectUrls: [
        'https://${appName}.${managedEnvironment.properties.defaultDomain}'
      ]
    }
    identityProviders: {
      azureActiveDirectory: {
        enabled: true
        registration: {
          clientId: validEntraClientId
          clientSecretSettingName: entraSecretName
          openIdIssuer: 'https://sts.windows.net/${validEntraTenantId}/v2.0'
        }
        validation: {
          allowedAudiences: [
            'api://${validEntraClientId}'
          ]
          defaultAuthorizationPolicy: {
            allowedApplications: [
              validEntraClientId
            ]
          }
        }
      }
    }
  }
}

output FRONTEND_APP_NAME string = frontend.name
output FRONTEND_URL string = 'https://${frontend.name}.${managedEnvironment.properties.defaultDomain}'