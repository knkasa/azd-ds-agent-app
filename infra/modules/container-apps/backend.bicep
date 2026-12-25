// Also the azd service deployment entry point: keep the app as a TOP-LEVEL resource
// so azd discovers the host in ARM deployment outputResources.
import { resourceNames } from '../../naming.bicep'
import { healthProbes, replicaScale } from './settings.bicep'

@minLength(1)
param environmentName string
param location string
param deploymentId string = ''
param expectedAppName string = ''
param imageName string = ''
@minLength(1)
param chatDeploymentName string = 'chat'
param pdfPreviewEnabled bool = false
param diagnosticsEnabled bool = false
@secure()
param diagnosticsBasicAuthSecret string = ''

var names = resourceNames(uniqueString(subscription().id, resourceGroup().name, environmentName))
var appName = empty(expectedAppName) || expectedAppName == names.backend
  ? names.backend
  : fail('BACKEND_APP_NAME does not match the deterministic app name. Reconcile deployment targets before publishing.')
var bootstrap = empty(imageName)
var port = bootstrap ? 80 : 8000
var tags = union({
  'azd-env-name': environmentName
  'pdf-rag-template': 'true'
  'azd-service-name': 'backend'
}, empty(deploymentId) ? {} : { DeploymentId: deploymentId })

resource managedEnvironment 'Microsoft.App/managedEnvironments@2025-07-01' existing = {
  name: names.managedEnvironment
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: names.registry
}

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: names.backendIdentity
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2025-02-01' existing = {
  name: names.workspace
}

resource backend 'Microsoft.App/containerApps@2025-07-01' = {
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
      secrets: diagnosticsEnabled ? [
        {
          name: 'diagnostics-basic-auth'
          value: !empty(diagnosticsBasicAuthSecret) ? diagnosticsBasicAuthSecret : fail('DIAGNOSTICS_BASIC_AUTH_SECRET is required when diagnostics is enabled.')
        }
      ] : []
      ingress: {
        external: false
        allowInsecure: false
        targetPort: port
        transport: 'http'
      }
      registries: [
        {
          server: registry.properties.loginServer
          identity: identity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'backend'
          image: bootstrap ? 'mcr.microsoft.com/k8se/quickstart:latest' : imageName
          // Never override command/args: the real image must retain its own CMD.
          resources: {
            // Four concurrent analyses x 640 MiB worker limit, plus the API process.
            cpu: json('2.0')
            memory: '4Gi'
          }
          probes: [for probe in healthProbes(port, bootstrap ? '/' : '/health'): union(probe, probe.type == 'Readiness' && !bootstrap ? {
            httpGet: { port: port, path: '/ready', scheme: 'HTTP' }
          } : {})]
          env: concat([
            {
              name: 'ANALYSIS_DATA_DIR'
              value: '/app/data'
            }
            {
              name: 'ANALYSIS_DB_PATH'
              value: '/app/data/sales.db'
            }
            {
              name: 'ANALYSIS_WORK_DIR'
              value: '/app/data/analysis-jobs'
            }
            {
              name: 'LOCAL_DIAGNOSTICS_ENABLED'
              value: 'false'
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: identity.properties.clientId
            }
            {
              name: 'AZURE_AI_PROJECT_ENDPOINT'
              value: 'https://${names.foundry}.services.ai.azure.com/api/projects/${names.project}'
            }
            {
              name: 'AZURE_LANGUAGE_ENDPOINT'
              value: 'https://${names.foundry}.cognitiveservices.azure.com'
            }
            {
              name: 'CHAT_MODEL_DEPLOYMENT_NAME'
              value: chatDeploymentName
            }
            {
              name: 'PDF_PREVIEW_ENABLED'
              value: string(pdfPreviewEnabled)
            }
            {
              name: 'AZURE_STORAGE_ACCOUNT_NAME'
              value: names.storage
            }
            {
              name: 'AZURE_STORAGE_CONTAINER_NAME'
              value: names.documents
            }
            {
              name: 'AZURE_AI_PROJECTS_CONSOLE_LOGGING'
              value: 'false'
            }
            {
              name: 'AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING'
              value: 'false'
            }
            {
              // Accept links only to this deployment's private source-document account.
              name: 'CITATION_ALLOWED_HOSTS'
              value: '${names.storage}.blob.${environment().suffixes.storage}'
            }
          ], diagnosticsEnabled ? [
            {
              name: 'DIAGNOSTICS_ENABLED'
              value: 'true'
            }
            {
              name: 'DIAGNOSTICS_BASIC_AUTH_SECRET'
              secretRef: 'diagnostics-basic-auth'
            }
            {
              name: 'DIAGNOSTICS_WORKSPACE_ID'
              value: workspace.properties.customerId
            }
            {
              name: 'DIAGNOSTICS_BACKEND_NAME'
              value: appName
            }
          ] : [])
        }
      ]
      // In-process jobs/local artifacts require one replica that cannot scale to zero.
      scale: replicaScale(1, 1)
    }
  }
}

output BACKEND_APP_NAME string = backend.name
