# =============================================================================
# HostelGuard — one-time Azure/GitHub OIDC bootstrap
# =============================================================================
# Creates the resource group, an Entra application + service principal, a
# GitHub Actions federated credential for the `production` environment, and the
# role assignments the deploy workflow needs.
#
# Run once with an account that can create app registrations and role
# assignments (Owner or User Access Administrator at the resource group):
#
#   ./scripts/azure/bootstrap.ps1 `
#     -SubscriptionId <subscription-id> `
#     -ResourceGroup rg-hostelguard-prod `
#     -GitHubRepository owner/repo
#
# Then add the printed AZURE_CLIENT_ID / AZURE_TENANT_ID / AZURE_SUBSCRIPTION_ID
# values as GitHub environment secrets (environment: production), plus the
# application secrets listed in docs/AZURE_DEPLOYMENT.md.
# =============================================================================

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $true)]
  [string]$ResourceGroup,

  [string]$Location = 'centralindia',

  [Parameter(Mandatory = $true)]
  [string]$GitHubRepository,

  [string]$GitHubEnvironment = 'production',

  [string]$AppName = 'hostelguard-github-deploy'
)

$ErrorActionPreference = 'Stop'

if ($GitHubRepository -notmatch '^[^/]+/[^/]+$') {
  throw "GitHubRepository must be owner/repo, got '$GitHubRepository'"
}

Write-Host "Selecting subscription..."
az account set --subscription $SubscriptionId | Out-Null

Write-Host "Registering resource providers (idempotent)..."
$providers = @(
  'Microsoft.App',
  'Microsoft.Authorization',
  'Microsoft.Cache',
  'Microsoft.ContainerRegistry',
  'Microsoft.DBforPostgreSQL',
  'Microsoft.Insights',
  'Microsoft.KeyVault',
  'Microsoft.ManagedIdentity',
  'Microsoft.Network',
  'Microsoft.OperationalInsights',
  'Microsoft.Storage'
)
foreach ($provider in $providers) {
  az provider register --namespace $provider --wait --only-show-errors | Out-Null
}

Write-Host "Creating resource group $ResourceGroup in $Location..."
az group create --name $ResourceGroup --location $Location --only-show-errors | Out-Null
$resourceGroupId = az group show --name $ResourceGroup --query id -o tsv

Write-Host "Creating Entra application $AppName..."
$clientId = az ad app create `
  --display-name $AppName `
  --sign-in-audience AzureADMyOrg `
  --query appId -o tsv

az ad sp create --id $clientId --only-show-errors | Out-Null
$principalId = az ad sp show --id $clientId --query id -o tsv

$subject = "repo:$GitHubRepository:environment:$GitHubEnvironment"
Write-Host "Creating federated credential for $subject..."
$credential = @{
  name      = "github-$GitHubEnvironment"
  issuer    = 'https://token.actions.githubusercontent.com'
  subject   = $subject
  audiences = @('api://AzureADTokenExchange')
} | ConvertTo-Json -Compress

az ad app federated-credential create `
  --id $clientId `
  --parameters $credential `
  --only-show-errors | Out-Null

# Contributor                 → create/update Azure resources
# User Access Admin           → create the managed-identity role assignments in Bicep
# KV Secrets Officer          → write/read Key Vault secrets during deployment
# Storage Blob Data Contributor → upload static bundles with --auth-mode login
#   (the storage account disables shared-key access, so Contributor alone
#   cannot write blobs; the role is inherited by the storage account created
#   later in the same resource group)
foreach ($role in @('Contributor', 'User Access Administrator', 'Key Vault Secrets Officer', 'Storage Blob Data Contributor')) {
  Write-Host "Assigning $role on the resource group..."
  az role assignment create `
    --assignee-object-id $principalId `
    --assignee-principal-type ServicePrincipal `
    --role $role `
    --scope $resourceGroupId `
    --only-show-errors | Out-Null
}

$tenantId = az account show --query tenantId -o tsv

Write-Host ''
Write-Host '====================================================================='
Write-Host 'Add these as GitHub environment secrets (environment: production):'
Write-Host '====================================================================='
Write-Host "AZURE_CLIENT_ID=$clientId"
Write-Host "AZURE_TENANT_ID=$tenantId"
Write-Host "AZURE_SUBSCRIPTION_ID=$SubscriptionId"
Write-Host ''
Write-Host 'Also add the application secrets listed in docs/AZURE_DEPLOYMENT.md'
Write-Host '(PostgreSQL password, JWT secret, GATE_DEVICE_KEY, metrics token, Twilio values).'
Write-Host 'If you already ran bootstrap earlier, rerun it so this service principal'
Write-Host 'receives the Storage Blob Data Contributor role.'
Write-Host '====================================================================='
