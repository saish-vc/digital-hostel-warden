// =============================================================================
// HostelGuard — Azure Container Apps (phase 2 of 2)
// =============================================================================
// Deployed AFTER infra/core.bicep and AFTER the API + migrate images have been
// pushed to ACR. Creates:
//
//   * hostelguard-api-*          external HTTPS ingress, WebSocket-ready
//   * hostelguard-worker-*       escalation worker (single replica)
//   * hostelguard-leave-*        leave-overdue worker (single replica)
//   * hostelguard-migrate-*      manual Container Apps Job (prisma migrate deploy)
//
// All secrets are Key Vault references resolved through the user-assigned
// managed identity created by core.bicep.
// =============================================================================

targetScope = 'resourceGroup'

@description('Azure region.')
param location string = resourceGroup().location

@description('Deployment environment name.')
@allowed(['dev', 'staging', 'prod'])
param environment string = 'prod'

@description('Container image tag (commit SHA recommended).')
@minLength(1)
param imageTag string

@description('ACR login server, e.g. hostelguardacrxxxx.azurecr.io.')
@minLength(1)
param acrLoginServer string

@description('Container Apps environment resource ID.')
@minLength(1)
param containerAppsEnvironmentId string

@description('Container Apps environment default domain.')
@minLength(1)
param containerAppsDefaultDomain string

@description('Key Vault URI (with trailing slash).')
@minLength(1)
param keyVaultUri string

@description('User-assigned managed identity resource ID.')
@minLength(1)
param managedIdentityId string

@description('Static website origin (no trailing slash).')
@minLength(1)
param staticWebsiteUrl string

@description('Whether the Firebase service-account secret exists in Key Vault.')
param firebaseEnabled bool = false

@description('Optional extra CORS origins, comma separated.')
param extraCorsOrigins string = ''

@description('Milliseconds before an unacknowledged SOS escalates to SMS.')
@minValue(1000)
param escalationDelayMs int = 60000

@description('Minimum API replicas. Production defaults to two so a single replica restart does not cause an outage.')
@minValue(0)
param apiMinReplicas int = environment == 'prod' ? 2 : 1

@description('Maximum API replicas.')
@minValue(1)
param apiMaxReplicas int = 10

@description('Optional existing Azure Monitor action group resource ID notified by container restart and API 5xx alerts.')
param alertActionGroupId string = ''

@description('Allow the destructive /loadtest/cleanup endpoint in production. Keep false except for disposable demo deployments that run the k6 SOS smoke test.')
param allowLoadtestCleanup bool = false

@description('Deploy the API and worker Container Apps. The pipeline deploys with false first, runs the migration job, then redeploys with true so schema changes land before new code starts.')
param deployWorkloads bool = true

// -----------------------------------------------------------------------------
// Naming
// -----------------------------------------------------------------------------
var suffix = uniqueString(subscription().id, resourceGroup().id)
var apiName = 'hostelguard-api-${suffix}'
var workerName = 'hostelguard-worker-${suffix}'
var leaveWorkerName = 'hostelguard-leave-${suffix}'
var migrateJobName = 'hostelguard-migrate-${suffix}'

var apiBaseUrl = 'https://${apiName}.${containerAppsDefaultDomain}'
var staticOrigin = endsWith(staticWebsiteUrl, '/')
  ? substring(staticWebsiteUrl, 0, length(staticWebsiteUrl) - 1)
  : staticWebsiteUrl
var corsOrigins = empty(extraCorsOrigins) ? staticOrigin : '${staticOrigin},${extraCorsOrigins}'

var apiImage = '${acrLoginServer}/hostelguard-api:${imageTag}'
var migrateImage = '${acrLoginServer}/hostelguard-migrate:${imageTag}'

var kvBase = endsWith(keyVaultUri, '/') ? keyVaultUri : '${keyVaultUri}/'
var identityMap = {
  '${managedIdentityId}': {}
}

// -----------------------------------------------------------------------------
// Key Vault references (resolved at revision creation time)
// -----------------------------------------------------------------------------
// Least privilege: each container only references the secrets its process
// actually consumes. No worker or migration job receives the JWT signing key
// or other unrelated application secrets.
var firebaseSecret = firebaseEnabled
  ? [{ name: 'firebase-service-account-b64', keyVaultUrl: '${kvBase}secrets/firebase-service-account-b64', identity: managedIdentityId }]
  : []

var apiSecrets = concat([
  { name: 'database-url', keyVaultUrl: '${kvBase}secrets/database-url', identity: managedIdentityId }
  { name: 'direct-database-url', keyVaultUrl: '${kvBase}secrets/direct-database-url', identity: managedIdentityId }
  { name: 'redis-url', keyVaultUrl: '${kvBase}secrets/redis-url', identity: managedIdentityId }
  { name: 'jwt-secret', keyVaultUrl: '${kvBase}secrets/jwt-secret', identity: managedIdentityId }
  { name: 'gate-device-key', keyVaultUrl: '${kvBase}secrets/gate-device-key', identity: managedIdentityId }
  { name: 'metrics-token', keyVaultUrl: '${kvBase}secrets/metrics-token', identity: managedIdentityId }
  { name: 'twilio-account-sid', keyVaultUrl: '${kvBase}secrets/twilio-account-sid', identity: managedIdentityId }
  { name: 'twilio-auth-token', keyVaultUrl: '${kvBase}secrets/twilio-auth-token', identity: managedIdentityId }
  { name: 'twilio-from-number', keyVaultUrl: '${kvBase}secrets/twilio-from-number', identity: managedIdentityId }
  { name: 'warden-oncall-phone', keyVaultUrl: '${kvBase}secrets/warden-oncall-phone', identity: managedIdentityId }
], firebaseSecret)

var escalationWorkerSecrets = [
  { name: 'database-url', keyVaultUrl: '${kvBase}secrets/database-url', identity: managedIdentityId }
  { name: 'direct-database-url', keyVaultUrl: '${kvBase}secrets/direct-database-url', identity: managedIdentityId }
  { name: 'redis-url', keyVaultUrl: '${kvBase}secrets/redis-url', identity: managedIdentityId }
  { name: 'metrics-token', keyVaultUrl: '${kvBase}secrets/metrics-token', identity: managedIdentityId }
  { name: 'twilio-account-sid', keyVaultUrl: '${kvBase}secrets/twilio-account-sid', identity: managedIdentityId }
  { name: 'twilio-auth-token', keyVaultUrl: '${kvBase}secrets/twilio-auth-token', identity: managedIdentityId }
  { name: 'twilio-from-number', keyVaultUrl: '${kvBase}secrets/twilio-from-number', identity: managedIdentityId }
  { name: 'warden-oncall-phone', keyVaultUrl: '${kvBase}secrets/warden-oncall-phone', identity: managedIdentityId }
]

var leaveWorkerSecrets = concat([
  { name: 'database-url', keyVaultUrl: '${kvBase}secrets/database-url', identity: managedIdentityId }
  { name: 'direct-database-url', keyVaultUrl: '${kvBase}secrets/direct-database-url', identity: managedIdentityId }
  { name: 'redis-url', keyVaultUrl: '${kvBase}secrets/redis-url', identity: managedIdentityId }
  { name: 'metrics-token', keyVaultUrl: '${kvBase}secrets/metrics-token', identity: managedIdentityId }
], firebaseSecret)

var migrateSecrets = [
  { name: 'database-url', keyVaultUrl: '${kvBase}secrets/database-url', identity: managedIdentityId }
  { name: 'direct-database-url', keyVaultUrl: '${kvBase}secrets/direct-database-url', identity: managedIdentityId }
]

var firebaseEnv = firebaseEnabled
  ? [{ name: 'FIREBASE_SERVICE_ACCOUNT_B64', secretRef: 'firebase-service-account-b64' }]
  : []

// -----------------------------------------------------------------------------
// Shared environment variables
// -----------------------------------------------------------------------------
var apiEnv = concat([
  { name: 'NODE_ENV', value: 'production' }
  { name: 'PORT', value: '3001' }
  { name: 'DATABASE_URL', secretRef: 'database-url' }
  { name: 'DIRECT_DATABASE_URL', secretRef: 'direct-database-url' }
  { name: 'REDIS_URL', secretRef: 'redis-url' }
  { name: 'JWT_SECRET', secretRef: 'jwt-secret' }
  { name: 'JWT_EXPIRES_IN', value: '7d' }
  { name: 'GATE_DEVICE_KEY', secretRef: 'gate-device-key' }
  { name: 'METRICS_TOKEN', secretRef: 'metrics-token' }
  { name: 'ALLOW_LOADTEST_CLEANUP', value: string(allowLoadtestCleanup) }
  { name: 'CORS_ORIGIN', value: corsOrigins }
  { name: 'DASHBOARD_URL', value: staticOrigin }
  // Azure ingress terminates TLS and forwards X-Forwarded-Proto; letting the
  // app redirect again creates probe/redirect loops.
  { name: 'ENABLE_HTTPS_REDIRECT', value: 'false' }
  // Container Apps external ingress is one trusted proxy hop.
  { name: 'TRUST_PROXY_HOPS', value: '1' }
  { name: 'SMS_PROVIDER', value: 'twilio' }
  { name: 'TWILIO_ACCOUNT_SID', secretRef: 'twilio-account-sid' }
  { name: 'TWILIO_AUTH_TOKEN', secretRef: 'twilio-auth-token' }
  { name: 'TWILIO_FROM_NUMBER', secretRef: 'twilio-from-number' }
  { name: 'WARDEN_ONCALL_PHONE', secretRef: 'warden-oncall-phone' }
  { name: 'ESCALATION_DELAY_MS', value: string(escalationDelayMs) }
  { name: 'INTERNAL_API_URL', value: apiBaseUrl }
  { name: 'LOG_LEVEL', value: 'info' }
  { name: 'RATE_LIMIT_ENABLED', value: 'true' }
], firebaseEnv)

var escalationWorkerEnv = [
  { name: 'NODE_ENV', value: 'production' }
  { name: 'DATABASE_URL', secretRef: 'database-url' }
  { name: 'DIRECT_DATABASE_URL', secretRef: 'direct-database-url' }
  { name: 'REDIS_URL', secretRef: 'redis-url' }
  { name: 'METRICS_TOKEN', secretRef: 'metrics-token' }
  { name: 'TWILIO_ACCOUNT_SID', secretRef: 'twilio-account-sid' }
  { name: 'TWILIO_AUTH_TOKEN', secretRef: 'twilio-auth-token' }
  { name: 'TWILIO_FROM_NUMBER', secretRef: 'twilio-from-number' }
  { name: 'WARDEN_ONCALL_PHONE', secretRef: 'warden-oncall-phone' }
  { name: 'SMS_PROVIDER', value: 'twilio' }
  { name: 'DASHBOARD_URL', value: staticOrigin }
  { name: 'WORKER_METRICS_PORT', value: '4001' }
  { name: 'INTERNAL_API_URL', value: apiBaseUrl }
  { name: 'LOG_LEVEL', value: 'info' }
]

var leaveWorkerEnv = concat([
  { name: 'NODE_ENV', value: 'production' }
  { name: 'DATABASE_URL', secretRef: 'database-url' }
  { name: 'DIRECT_DATABASE_URL', secretRef: 'direct-database-url' }
  { name: 'REDIS_URL', secretRef: 'redis-url' }
  { name: 'METRICS_TOKEN', secretRef: 'metrics-token' }
  { name: 'DASHBOARD_URL', value: staticOrigin }
  { name: 'LEAVE_WORKER_METRICS_PORT', value: '4002' }
  { name: 'LOG_LEVEL', value: 'info' }
], firebaseEnv)

// -----------------------------------------------------------------------------
// API Container App
// -----------------------------------------------------------------------------
resource api 'Microsoft.App/containerApps@2024-03-01' = if (deployWorkloads) {
  name: apiName
  location: location
  tags: {
    project: 'HostelGuard'
    environment: environment
    managedBy: 'Bicep'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: identityMap
  }
  properties: {
    managedEnvironmentId: containerAppsEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 3001
        transport: 'auto'
        allowInsecure: false
        stickySessions: {
          affinity: 'sticky'
        }
        traffic: [
          {
            latestRevision: true
            weight: 100
          }
        ]
      }
      registries: [
        {
          server: acrLoginServer
          identity: managedIdentityId
        }
      ]
      secrets: apiSecrets
    }
    template: {
      revisionSuffix: toLower(imageTag)
      containers: [
        {
          name: 'api'
          image: apiImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: apiEnv
          probes: [
            {
              type: 'Startup'
              httpGet: {
                path: '/health/ready'
                port: 3001
              }
              initialDelaySeconds: 5
              periodSeconds: 5
              failureThreshold: 30
              timeoutSeconds: 3
            }
            {
              type: 'Liveness'
              httpGet: {
                path: '/health'
                port: 3001
              }
              periodSeconds: 30
              failureThreshold: 3
              timeoutSeconds: 5
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/health/ready'
                port: 3001
              }
              periodSeconds: 10
              failureThreshold: 3
              timeoutSeconds: 5
            }
          ]
        }
      ]
      scale: {
        minReplicas: apiMinReplicas
        maxReplicas: apiMaxReplicas
        rules: [
          {
            name: 'http'
            http: {
              metadata: {
                concurrentRequests: '100'
              }
            }
          }
        ]
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Escalation worker (single replica: BullMQ owns the queue lock)
// -----------------------------------------------------------------------------
resource escalationWorker 'Microsoft.App/containerApps@2024-03-01' = if (deployWorkloads) {
  name: workerName
  location: location
  tags: {
    project: 'HostelGuard'
    environment: environment
    managedBy: 'Bicep'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: identityMap
  }
  properties: {
    managedEnvironmentId: containerAppsEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      // Internal ingress makes GET /metrics scrapeable inside the environment
      // without exposing the worker to the public internet.
      ingress: {
        external: false
        targetPort: 4001
        transport: 'auto'
      }
      registries: [
        {
          server: acrLoginServer
          identity: managedIdentityId
        }
      ]
      secrets: escalationWorkerSecrets
    }
    template: {
      revisionSuffix: toLower(imageTag)
      containers: [
        {
          name: 'escalation-worker'
          image: apiImage
          command: [
            'node'
            'dist/workers/escalation.worker.js'
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: escalationWorkerEnv
          probes: [
            {
              type: 'Liveness'
              httpGet: {
                path: '/health'
                port: 4001
              }
              periodSeconds: 30
              failureThreshold: 3
              timeoutSeconds: 5
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/health'
                port: 4001
              }
              periodSeconds: 10
              failureThreshold: 3
              timeoutSeconds: 5
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Leave-overdue worker (single replica)
// -----------------------------------------------------------------------------
resource leaveWorker 'Microsoft.App/containerApps@2024-03-01' = if (deployWorkloads) {
  name: leaveWorkerName
  location: location
  tags: {
    project: 'HostelGuard'
    environment: environment
    managedBy: 'Bicep'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: identityMap
  }
  properties: {
    managedEnvironmentId: containerAppsEnvironmentId
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: false
        targetPort: 4002
        transport: 'auto'
      }
      registries: [
        {
          server: acrLoginServer
          identity: managedIdentityId
        }
      ]
      secrets: leaveWorkerSecrets
    }
    template: {
      revisionSuffix: toLower(imageTag)
      containers: [
        {
          name: 'leave-worker'
          image: apiImage
          command: [
            'node'
            'dist/workers/leave-overdue.worker.js'
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: leaveWorkerEnv
          probes: [
            {
              type: 'Liveness'
              httpGet: {
                path: '/health'
                port: 4002
              }
              periodSeconds: 30
              failureThreshold: 3
              timeoutSeconds: 5
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/health'
                port: 4002
              }
              periodSeconds: 10
              failureThreshold: 3
              timeoutSeconds: 5
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 1
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Database migration job (manual trigger; started by the deploy pipeline)
// -----------------------------------------------------------------------------
resource migrateJob 'Microsoft.App/jobs@2024-03-01' = {
  name: migrateJobName
  location: location
  tags: {
    project: 'HostelGuard'
    environment: environment
    managedBy: 'Bicep'
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: identityMap
  }
  properties: {
    environmentId: containerAppsEnvironmentId
    configuration: {
      triggerType: 'Manual'
      replicaTimeout: 1800
      replicaRetryLimit: 1
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: [
        {
          server: acrLoginServer
          identity: managedIdentityId
        }
      ]
      secrets: migrateSecrets
    }
    template: {
      containers: [
        {
          name: 'migrate'
          image: migrateImage
          command: [
            'npx'
            'prisma'
            'migrate'
            'deploy'
          ]
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            { name: 'DATABASE_URL', secretRef: 'database-url' }
            { name: 'DIRECT_DATABASE_URL', secretRef: 'direct-database-url' }
          ]
        }
      ]
    }
  }
}

// -----------------------------------------------------------------------------
// Azure Monitor alerts (container restarts + API 5xx responses)
// -----------------------------------------------------------------------------
var monitoredApps = [
  { key: 'api', id: resourceId('Microsoft.App/containerApps', apiName), name: apiName }
  { key: 'worker', id: resourceId('Microsoft.App/containerApps', workerName), name: workerName }
  { key: 'leave', id: resourceId('Microsoft.App/containerApps', leaveWorkerName), name: leaveWorkerName }
]

var alertActions = empty(alertActionGroupId)
  ? []
  : [
      {
        actionGroupId: alertActionGroupId
      }
    ]

resource containerRestartAlerts 'Microsoft.Insights/metricAlerts@2018-03-01' = [
  for app in monitoredApps: if (deployWorkloads) {
    name: '${app.name}-restarts'
    location: 'global'
    tags: {
      project: 'HostelGuard'
      environment: environment
      managedBy: 'Bicep'
    }
    properties: {
      description: 'Alert when Container App ${app.name} restarts.'
      severity: 2
      enabled: true
      scopes: [
        app.id
      ]
      actions: alertActions
      evaluationFrequency: 'PT5M'
      windowSize: 'PT5M'
      criteria: {
        'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
        allOf: [
          {
            name: 'RestartCount'
            metricName: 'RestartCount'
            metricNamespace: 'Microsoft.App/containerApps'
            operator: 'GreaterThan'
            threshold: 0
            timeAggregation: 'Total'
            criterionType: 'StaticThresholdCriterion'
          }
        ]
      }
    }
  }
]

resource api5xxAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (deployWorkloads) {
  name: '${apiName}-5xx'
  location: 'global'
  tags: {
    project: 'HostelGuard'
    environment: environment
    managedBy: 'Bicep'
  }
  properties: {
    description: 'Alert when the HostelGuard API returns 5xx responses (aggregated over 5 minutes).'
    severity: 1
    enabled: true
    scopes: [
      resourceId('Microsoft.App/containerApps', apiName)
    ]
    actions: alertActions
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'Requests5xx'
          metricName: 'Requests'
          metricNamespace: 'Microsoft.App/containerApps'
          operator: 'GreaterThan'
          threshold: 5
          timeAggregation: 'Total'
          criterionType: 'StaticThresholdCriterion'
          dimensions: [
            {
              name: 'statusCodeCategory'
              operator: 'Include'
              values: [
                '5xx'
              ]
            }
          ]
        }
      ]
    }
  }
}

// -----------------------------------------------------------------------------
// Outputs
// -----------------------------------------------------------------------------
output apiAppName string = apiName
output apiBaseUrl string = apiBaseUrl
output workerAppName string = workerName
output leaveWorkerAppName string = leaveWorkerName
output migrationJobName string = migrateJobName
output staticWebsiteUrl string = staticOrigin
