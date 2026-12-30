// =============================================================================
// HostelGuard — Azure core platform (phase 1 of 2)
// =============================================================================
// Creates everything the application images need before they can be deployed:
//
//   * Log Analytics + Container Apps environment
//   * Azure Container Registry (images are pushed after this deployment)
//   * Azure Database for PostgreSQL Flexible Server + database
//   * Azure Cache for Redis (TLS only)
//   * Azure Storage static website (dashboard, student web, APK downloads)
//   * Key Vault + all application secrets
//   * User-assigned managed identity with AcrPull + Key Vault Secrets User
//
// Phase 2 is infra/apps.bicep. Splitting the deployment is deliberate: the
// Container Apps cannot start until their images exist in ACR, so the pipeline
// deploys this file, builds/pushes images, then deploys the apps.
//
// Deploy:
//   az deployment group create -g <rg> -f infra/core.bicep \
//     -p postgresAdminPassword=... jwtSecret=... gateDeviceKey=... \
//        metricsToken=... twilioAccountSid=... twilioAuthToken=... \
//        twilioFromNumber=... wardenOncallPhone=...
// =============================================================================

targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Deployment environment name.')
@allowed(['dev', 'staging', 'prod'])
param environment string = 'prod'

@description('PostgreSQL administrator login.')
@minLength(1)
param postgresAdminLogin string = 'hostelguardadmin'

@description('PostgreSQL administrator password. Use a strong generated value.')
@secure()
@minLength(12)
param postgresAdminPassword string

@description('JWT signing secret (32+ characters).')
@secure()
@minLength(32)
param jwtSecret string

@description('Bearer token required by GET /metrics.')
@secure()
@minLength(16)
param metricsToken string

@description('Dedicated AES-256-GCM key/passphrase (32+ chars) for encrypted enrolled gate-device secrets.')
@secure()
@minLength(32)
param gateDeviceKey string

@description('Twilio Account SID.')
@secure()
param twilioAccountSid string

@description('Twilio Auth Token.')
@secure()
param twilioAuthToken string

@description('Twilio sender number in E.164 format.')
@secure()
param twilioFromNumber string

@description('Warden on-call phone in E.164 format.')
@secure()
param wardenOncallPhone string

@description('Base64-encoded Firebase service-account JSON. Leave empty to disable push.')
@secure()
param firebaseServiceAccountB64 string = ''

@description('Optional object ID of the deployment principal. When set, it receives Key Vault Secrets Officer on the new vault.')
param deployerObjectId string = ''

@description('When true, isolates PostgreSQL, Redis, Key Vault, and ACR behind Private Endpoints with a VNet-integrated Container Apps environment and disables public network access for the data stores. Production defaults to true; set false only for a disposable dev deployment.')
param privateNetworking bool = environment == 'prod'

@description('Azure Container Registry SKU. Private endpoints require Premium, so privateNetworking always deploys Premium regardless of this value.')
@allowed(['Basic', 'Standard', 'Premium'])
param acrSkuName string = (environment == 'prod' || privateNetworking) ? 'Premium' : 'Basic'

@description('Azure Cache for Redis SKU name. Private networking requires Premium, so privateNetworking always deploys Premium regardless of this value.')
@allowed(['Basic', 'Standard', 'Premium'])
param redisSkuName string = (environment == 'prod' || privateNetworking) ? 'Premium' : 'Basic'

@description('Azure Cache for Redis SKU capacity (0-6 for C family, 1-5 for P family). Values are clamped to the selected SKU family minimums.')
@minValue(0)
@maxValue(6)
param redisSkuCapacity int = (environment == 'prod' || privateNetworking) ? 1 : 0

@description('PostgreSQL backup retention in days (7-35; production defaults to 35).')
@minValue(7)
@maxValue(35)
param postgresBackupRetentionDays int = environment == 'prod' ? 35 : 7

@description('PostgreSQL geo-redundant backup setting.')
@allowed(['Disabled', 'Enabled'])
param postgresGeoRedundantBackup string = environment == 'prod' ? 'Enabled' : 'Disabled'

@description('PostgreSQL high-availability mode. Production defaults to ZoneRedundant.')
@allowed(['Disabled', 'ZoneRedundant', 'SameZone'])
param postgresHighAvailabilityMode string = environment == 'prod' ? 'ZoneRedundant' : 'Disabled'

@description('PostgreSQL Flexible Server SKU name (ZoneRedundant HA requires GeneralPurpose/MemoryOptimized).')
param postgresSkuName string = postgresHighAvailabilityMode != 'Disabled' ? 'Standard_D2ds_v4' : 'Standard_B1ms'

@description('PostgreSQL Flexible Server SKU tier.')
@allowed(['Burstable', 'GeneralPurpose', 'MemoryOptimized'])
param postgresSkuTier string = postgresHighAvailabilityMode != 'Disabled' ? 'GeneralPurpose' : 'Burstable'

@description('Log Analytics workspace retention in days.')
@minValue(30)
@maxValue(730)
param logAnalyticsRetentionDays int = environment == 'prod' ? 90 : 30

// -----------------------------------------------------------------------------
// Naming + tags
// -----------------------------------------------------------------------------
var suffix = uniqueString(subscription().id, resourceGroup().id)
var tags = {
  project: 'HostelGuard'
  environment: environment
  managedBy: 'Bicep'
}

var logAnalyticsName = 'hostelguard-logs-${suffix}'
var containerEnvName = 'hostelguard-env-${suffix}'
var acrName = 'hostelguardacr${suffix}'
var resolvedAcrSkuName = privateNetworking ? 'Premium' : acrSkuName
var postgresName = 'hostelguard-pg-${suffix}'
var redisName = 'hostelguard-redis-${suffix}'
var resolvedRedisSkuName = privateNetworking ? 'Premium' : redisSkuName
var resolvedRedisSkuFamily = resolvedRedisSkuName == 'Premium' ? 'P' : 'C'
var resolvedRedisSkuCapacity = resolvedRedisSkuName == 'Premium'
  ? max(redisSkuCapacity, 1)
  : resolvedRedisSkuName == 'Basic' ? min(redisSkuCapacity, 1) : redisSkuCapacity
var storageName = 'hostelguard${suffix}'
var redisBackupStorageName = 'hgr${suffix}'
var keyVaultName = 'hg-kv-${suffix}'
var identityName = 'hostelguard-id-${suffix}'
var vnetName = 'hostelguard-vnet-${suffix}'
var databaseName = 'hostel_emergency'

// -----------------------------------------------------------------------------
// Virtual Network (only created when privateNetworking == true)
// -----------------------------------------------------------------------------
resource vnet 'Microsoft.Network/virtualNetworks@2024-01-01' = if (privateNetworking) {
  name: vnetName
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: ['10.20.0.0/16']
    }
    subnets: [
      {
        name: 'container-apps'
        properties: {
          addressPrefix: '10.20.0.0/23'
          delegations: [
            {
              name: 'Microsoft.App.environments'
              properties: {
                serviceName: 'Microsoft.App/environments'
              }
            }
          ]
        }
      }
      {
        name: 'private-endpoints'
        properties: {
          addressPrefix: '10.20.2.0/24'
          privateEndpointNetworkPolicies: 'Disabled'
        }
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// Log Analytics
// -----------------------------------------------------------------------------
resource logAnalytics 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: logAnalyticsName
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: logAnalyticsRetentionDays
  }
}

// -----------------------------------------------------------------------------
// Container Apps environment
// -----------------------------------------------------------------------------
resource containerEnvironment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: containerEnvName
  location: location
  tags: tags
  dependsOn: [
    vnet
  ]
  properties: {
    vnetConfiguration: privateNetworking
      ? {
          infrastructureSubnetId: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, 'container-apps')
          internal: false
        }
      : null
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logAnalytics.properties.customerId
        sharedKey: logAnalytics.listKeys().primarySharedKey
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Azure Container Registry
// -----------------------------------------------------------------------------
resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: acrName
  location: location
  tags: tags
  sku: {
    name: resolvedAcrSkuName
  }
  properties: {
    adminUserEnabled: false
  }
}

// Container Apps pull images through the ACR private endpoint inside the
// VNet. ACR keeps public network access enabled because `az acr build` runs
// on the GitHub-hosted runner outside the VNet; restrict that endpoint with
// ACR firewall rules / dedicated build agents before a stricter launch.
resource acrPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = if (privateNetworking) {
  name: 'privatelink.azurecr.io'
  location: 'global'
  tags: tags
}

resource acrPrivateDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = if (privateNetworking) {
  parent: acrPrivateDnsZone
  name: '${vnetName}-acr-link'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
    registrationEnabled: false
  }
}

resource acrPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (privateNetworking) {
  name: '${acrName}-pe'
  location: location
  tags: tags
  dependsOn: [
    vnet
  ]
  properties: {
    subnet: {
      id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, 'private-endpoints')
    }
    privateLinkServiceConnections: [
      {
        name: '${acrName}-plsc'
        properties: {
          privateLinkServiceId: acr.id
          groupIds: [
            'registry'
          ]
        }
      }
    ]
  }
}

resource acrPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = if (privateNetworking) {
  parent: acrPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-acr'
        properties: {
          privateDnsZoneId: acrPrivateDnsZone.id
        }
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// PostgreSQL Flexible Server
// -----------------------------------------------------------------------------
resource postgres 'Microsoft.DBforPostgreSQL/flexibleServers@2023-12-01-preview' = {
  name: postgresName
  location: location
  tags: tags
  sku: {
    name: postgresSkuName
    tier: postgresSkuTier
  }
  properties: {
    version: '16'
    administratorLogin: postgresAdminLogin
    administratorLoginPassword: postgresAdminPassword
    storage: {
      storageSizeGB: 32
      autoGrow: 'Enabled'
    }
    backup: {
      backupRetentionDays: postgresBackupRetentionDays
      geoRedundantBackup: postgresGeoRedundantBackup
    }
    highAvailability: {
      mode: postgresHighAvailabilityMode
    }
    network: {
      publicNetworkAccess: privateNetworking ? 'Disabled' : 'Enabled'
    }
  }
}

resource postgresDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2023-12-01-preview' = {
  parent: postgres
  name: databaseName
  properties: {
    charset: 'UTF8'
    collation: 'en_US.utf8'
  }
}

// Container Apps egress IPs are dynamic, so the demo uses the standard Azure
// services rule when privateNetworking is false. Production privateNetworking
// removes this rule and routes traffic through the VNet private endpoint.
resource postgresAzureServicesFirewall 'Microsoft.DBforPostgreSQL/flexibleServers/firewallRules@2023-12-01-preview' = if (!privateNetworking) {
  parent: postgres
  name: 'AllowAzureServices'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
}

resource postgresPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = if (privateNetworking) {
  name: 'privatelink.postgres.database.azure.com'
  location: 'global'
  tags: tags
}

resource postgresPrivateDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = if (privateNetworking) {
  parent: postgresPrivateDnsZone
  name: '${vnetName}-pg-link'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
    registrationEnabled: false
  }
}

resource postgresPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (privateNetworking) {
  name: '${postgresName}-pe'
  location: location
  tags: tags
  dependsOn: [
    vnet
  ]
  properties: {
    subnet: {
      id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, 'private-endpoints')
    }
    privateLinkServiceConnections: [
      {
        name: '${postgresName}-plsc'
        properties: {
          privateLinkServiceId: postgres.id
          groupIds: ['postgresqlServer']
        }
      }
    ]
  }
}

resource postgresPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = if (privateNetworking) {
  parent: postgresPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-postgres'
        properties: {
          privateDnsZoneId: postgresPrivateDnsZone.id
        }
      }
    ]
  }
}

// -----------------------------------------------------------------------------
// Azure Cache for Redis (TLS only, no eviction for BullMQ, Premium RDB)
// -----------------------------------------------------------------------------
// Premium Redis persists RDB snapshots to a dedicated storage account so a
// cache restart does not drop BullMQ escalation jobs. The backup account is
// separate from the static website account because Azure Cache for Redis
// RDB backup authenticates with the storage account key, while the public
// static account disables shared-key access entirely.
resource redisBackupStorage 'Microsoft.Storage/storageAccounts@2024-01-01' = {
  name: redisBackupStorageName
  location: location
  tags: union(tags, {
    purpose: 'redis-rdb-backup'
  })
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

var redisBackupConnectionString = 'DefaultEndpointsProtocol=https;AccountName=${redisBackupStorageName};AccountKey=${redisBackupStorage.listKeys().keys[0].value};EndpointSuffix=core.windows.net'

resource redis 'Microsoft.Cache/redis@2024-03-01' = {
  name: redisName
  location: location
  tags: tags
  properties: {
    sku: {
      name: resolvedRedisSkuName
      family: resolvedRedisSkuFamily
      capacity: resolvedRedisSkuCapacity
    }
    enableNonSslPort: false
    minimumTlsVersion: '1.2'
    publicNetworkAccess: privateNetworking ? 'Disabled' : 'Enabled'
    redisVersion: '6'
    redisConfiguration: union(
      {
        'maxmemory-policy': 'noeviction'
      },
      resolvedRedisSkuName == 'Premium'
        ? {
            'rdb-backup-enabled': 'true'
            'rdb-backup-frequency': '60'
            'rdb-backup-max-snapshot-count': '1'
            'rdb-storage-connection-string': redisBackupConnectionString
          }
        : {}
    )
  }
}

resource redisPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = if (privateNetworking) {
  name: 'privatelink.redis.cache.windows.net'
  location: 'global'
  tags: tags
}

resource redisPrivateDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = if (privateNetworking) {
  parent: redisPrivateDnsZone
  name: '${vnetName}-redis-link'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
    registrationEnabled: false
  }
}

resource redisPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (privateNetworking) {
  name: '${redisName}-pe'
  location: location
  tags: tags
  dependsOn: [
    vnet
  ]
  properties: {
    subnet: {
      id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, 'private-endpoints')
    }
    privateLinkServiceConnections: [
      {
        name: '${redisName}-plsc'
        properties: {
          privateLinkServiceId: redis.id
          groupIds: ['redisCache']
        }
      }
    ]
  }
}

resource redisPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = if (privateNetworking) {
  parent: redisPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-redis'
        properties: {
          privateDnsZoneId: redisPrivateDnsZone.id
        }
      }
    ]
  }
}

var redisPrimaryKey = redis.listKeys().primaryKey
var redisUrl = 'rediss://:${uriComponent(redisPrimaryKey)}@${redis.properties.hostName}:6380'

// -----------------------------------------------------------------------------
// Storage static website (dashboard at /, student app at /student/, APKs at /downloads/)
// -----------------------------------------------------------------------------
resource storage 'Microsoft.Storage/storageAccounts@2024-01-01' = {
  name: storageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    accessTier: 'Hot'
    // $web static website serves over *.web.core.windows.net independently of
    // blob container anonymous access; disabling allowBlobPublicAccess
    // guarantees no other container on this account can be made public.
    allowBlobPublicAccess: false
    // Deployment uploads use Entra ID (--auth-mode login) with Storage Blob
    // Data Contributor; no shared account keys are needed or allowed.
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource blobServices 'Microsoft.Storage/storageAccounts/blobServices@2024-01-01' = {
  parent: storage
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: 7
    }
    // Bicep's BlobServicePropertiesProperties type omits staticWebsite even
    // though the ARM schema documents it. Suppress the known type inaccuracy.
    #disable-next-line BCP037
    staticWebsite: {
      enabled: true
      indexDocument: 'index.html'
      error404Document: 'index.html'
    }
  }
}

var staticWebsiteUrl = storage.properties.primaryEndpoints.web

// -----------------------------------------------------------------------------
// Key Vault + application secrets
// -----------------------------------------------------------------------------
resource keyVault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    // Must be set at creation time and is irreversible for the vault. Keep the
    // full 90-day window so a bad rotation/deletion can be recovered.
    enablePurgeProtection: true
    softDeleteRetentionInDays: 90
    // With private networking, disable public data-plane access entirely;
    // Container Apps reach Key Vault through the private endpoint. ARM
    // template secret deployments use the control plane and are unaffected
    // by publicNetworkAccess/networkAcls, so CI can still write secrets. When
    // private networking is off, leave the public data plane open because
    // Container Apps secretRefs do not originate from a fixed allow-list on a
    // non-VNet environment; access still requires Entra ID + RBAC.
    publicNetworkAccess: privateNetworking ? 'Disabled' : 'Enabled'
    networkAcls: {
      defaultAction: privateNetworking ? 'Deny' : 'Allow'
      bypass: 'AzureServices'
      ipRules: []
    }
  }
}

resource keyVaultPrivateDnsZone 'Microsoft.Network/privateDnsZones@2024-06-01' = if (privateNetworking) {
  name: 'privatelink.vaultcore.azure.net'
  location: 'global'
  tags: tags
}

resource keyVaultPrivateDnsVnetLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = if (privateNetworking) {
  parent: keyVaultPrivateDnsZone
  name: '${vnetName}-kv-link'
  location: 'global'
  properties: {
    virtualNetwork: {
      id: vnet.id
    }
    registrationEnabled: false
  }
}

resource keyVaultPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (privateNetworking) {
  name: '${keyVaultName}-pe'
  location: location
  tags: tags
  dependsOn: [
    vnet
  ]
  properties: {
    subnet: {
      id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, 'private-endpoints')
    }
    privateLinkServiceConnections: [
      {
        name: '${keyVaultName}-plsc'
        properties: {
          privateLinkServiceId: keyVault.id
          groupIds: ['vault']
        }
      }
    ]
  }
}

resource keyVaultPrivateDnsZoneGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = if (privateNetworking) {
  parent: keyVaultPrivateEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'privatelink-vaultcore'
        properties: {
          privateDnsZoneId: keyVaultPrivateDnsZone.id
        }
      }
    ]
  }
}

var postgresFqdn = '${postgres.name}.postgres.database.azure.com'
var databaseUrl = 'postgresql://${postgresAdminLogin}:${uriComponent(postgresAdminPassword)}@${postgresFqdn}:5432/${databaseName}?schema=public&sslmode=require&connection_limit=5'
var directDatabaseUrl = 'postgresql://${postgresAdminLogin}:${uriComponent(postgresAdminPassword)}@${postgresFqdn}:5432/${databaseName}?schema=public&sslmode=require'

resource secretDatabaseUrl 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'database-url'
  properties: {
    value: databaseUrl
  }
}

resource secretDirectDatabaseUrl 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'direct-database-url'
  properties: {
    value: directDatabaseUrl
  }
}

resource secretRedisUrl 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'redis-url'
  properties: {
    value: redisUrl
  }
}

resource secretJwt 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'jwt-secret'
  properties: {
    value: jwtSecret
  }
}

resource secretGateDeviceKey 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'gate-device-key'
  properties: {
    value: gateDeviceKey
  }
}

resource secretMetricsToken 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'metrics-token'
  properties: {
    value: metricsToken
  }
}

resource secretTwilioSid 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'twilio-account-sid'
  properties: {
    value: twilioAccountSid
  }
}

resource secretTwilioToken 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'twilio-auth-token'
  properties: {
    value: twilioAuthToken
  }
}

resource secretTwilioFrom 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'twilio-from-number'
  properties: {
    value: twilioFromNumber
  }
}

resource secretWardenPhone 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: keyVault
  name: 'warden-oncall-phone'
  properties: {
    value: wardenOncallPhone
  }
}

// Empty Firebase config is valid (push disabled), and Key Vault rejects empty
// secret values, so only create the secret when a value was supplied.
resource secretFirebase 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = if (!empty(firebaseServiceAccountB64)) {
  parent: keyVault
  name: 'firebase-service-account-b64'
  properties: {
    value: firebaseServiceAccountB64
  }
}

// -----------------------------------------------------------------------------
// User-assigned managed identity + least-privilege role assignments
// -----------------------------------------------------------------------------
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: identityName
  location: location
  tags: tags
}

var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
var keyVaultSecretsUserRoleId = '4633458b-17de-408a-b874-0445c86b69e6'
var keyVaultSecretsOfficerRoleId = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'
var storageBlobDataContributorRoleId = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'

resource acrPullRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(acr.id, identity.id, acrPullRoleId)
  scope: acr
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource keyVaultSecretsUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(keyVault.id, identity.id, keyVaultSecretsUserRoleId)
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultSecretsUserRoleId)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Optional: lets a deployment principal read/rotate the secrets after the
// first deployment. The principal still needs User Access Administrator to
// create this assignment.
resource deployerSecretsOfficerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(deployerObjectId)) {
  name: guid(keyVault.id, deployerObjectId, keyVaultSecretsOfficerRoleId)
  scope: keyVault
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultSecretsOfficerRoleId)
    principalId: deployerObjectId
    principalType: 'ServicePrincipal'
  }
}

// The deployer uploads static bundles with --auth-mode login; data-plane
// permission is required even with Contributor/User Access Administrator.
resource deployerStorageBlobRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(deployerObjectId)) {
  name: guid(storage.id, deployerObjectId, storageBlobDataContributorRoleId)
  scope: storage
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', storageBlobDataContributorRoleId)
    principalId: deployerObjectId
    principalType: 'ServicePrincipal'
  }
}

// -----------------------------------------------------------------------------
// Outputs consumed by infra/apps.bicep and the deploy pipeline
// -----------------------------------------------------------------------------
output resourceGroupName string = resourceGroup().name
output location string = location
output acrName string = acr.name
output acrLoginServer string = acr.properties.loginServer
output containerAppsEnvironmentId string = containerEnvironment.id
output containerAppsDefaultDomain string = containerEnvironment.properties.defaultDomain
output keyVaultName string = keyVault.name
output keyVaultUri string = keyVault.properties.vaultUri
output managedIdentityId string = identity.id
output managedIdentityClientId string = identity.properties.clientId
output postgresFqdn string = postgresFqdn
output postgresDatabaseName string = databaseName
output redisHostName string = redis.properties.hostName
output storageAccountName string = storage.name
output staticWebsiteUrl string = staticWebsiteUrl
output logAnalyticsWorkspaceId string = logAnalytics.id
