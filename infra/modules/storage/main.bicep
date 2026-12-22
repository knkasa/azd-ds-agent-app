import { operatorCidr } from '../../naming.bicep'

param name string
param containerName string
param location string
param operatorIpCidr string
param tags object
param diagnosticsEnabled bool = false
param backendPrincipalId string = ''
@allowed(['identity', 'restricted'])
param networkAccess string = 'identity'
param additionalOperatorIpCidrs string = ''

var operatorNetwork = empty(operatorIpCidr) ? null : parseCidr(operatorCidr(operatorIpCidr))
var operatorRules = empty(operatorIpCidr)
  ? (networkAccess == 'restricted' ? fail('ALLOWED_FRONTEND_IP_CIDR is required for restricted Storage access.') : [])
  : [
      {
        action: 'Allow'
        value: operatorNetwork!.cidr >= 31 ? operatorNetwork!.network : '${operatorNetwork!.network}/${operatorNetwork!.cidr}'
      }
      ... (operatorNetwork!.cidr == 31 ? [{ action: 'Allow', value: operatorNetwork!.broadcast }] : [])
    ]
var additionalNetworks = [for cidr in filter(split(additionalOperatorIpCidrs, ','), value => !empty(trim(value))): parseCidr(operatorCidr(trim(cidr)))]
var additionalRuleGroups = [for network in additionalNetworks: [
  {
    action: 'Allow'
    value: network.cidr >= 31 ? network.network : '${network.network}/${network.cidr}'
  }
  ... (network.cidr == 31 ? [{ action: 'Allow', value: network.broadcast }] : [])
]]
var additionalRules = flatten(additionalRuleGroups)

resource storage 'Microsoft.Storage/storageAccounts@2025-01-01' = {
  name: name
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: networkAccess == 'restricted' ? 'Deny' : 'Allow'
      // Search uses its system identity + container-scoped Blob Data Reader.
      // This bypass supports trusted-service same-region access, not anonymous access.
      bypass: 'AzureServices'
      ipRules: union(operatorRules, additionalRules)
      virtualNetworkRules: []
    }
    encryption: {
      keySource: 'Microsoft.Storage'
      services: {
        blob: {
          enabled: true
          keyType: 'Account'
        }
        file: {
          enabled: true
          keyType: 'Account'
        }
      }
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2025-01-01' = {
  parent: storage
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: 7
    }
  }
}

resource documents 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = {
  parent: blobService
  name: containerName
  properties: {
    publicAccess: 'None'
  }
}

resource diagnostics 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-01-01' = if (diagnosticsEnabled) {
  parent: blobService
  name: 'diagnostics'
  properties: {
    publicAccess: 'None'
  }
}

resource diagnosticsWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (diagnosticsEnabled) {
  name: guid(diagnostics!.id, backendPrincipalId, 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
  scope: diagnostics
  properties: {
    principalId: backendPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
  }
}

resource diagnosticsRetention 'Microsoft.Storage/storageAccounts/managementPolicies@2025-01-01' = if (diagnosticsEnabled) {
  parent: storage
  name: 'default'
  properties: {
    policy: {
      rules: [
        {
          name: 'diagnostics-summaries-30-days'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: {
              blobTypes: ['blockBlob']
              prefixMatch: ['diagnostics/summaries/']
            }
            actions: {
              baseBlob: {
                delete: {
                  daysAfterModificationGreaterThan: 30
                }
              }
            }
          }
        }
      ]
    }
  }
}
output name string = storage.name
output id string = storage.id
output containerName string = documents.name