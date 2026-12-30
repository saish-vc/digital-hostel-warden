# Azure Deployment Runbook

HostelGuard deploys to **Azure Container Apps** with managed PostgreSQL,
managed Redis, Key Vault, ACR, Log Analytics, and a Storage static website. The
backend API and both workers run as containers; the dashboard, student web app,
and APK downloads are static files.

> The repository is deployment-ready, but no Azure resources are created until
> the one-time bootstrap and the `Deploy to Azure` workflow are run with a real
> subscription. This runbook describes the current implementation on the
> working branch; it does not imply a live deployment.

---

## 1. Architecture

```
                         HTTPS / WebSocket
  Browser / Android  ───────────────►  Container App: hostelguard-api-*
                                       external ingress :3001
                                       /health, /health/ready, /metrics (Bearer)
                                              │
              ┌───────────────────────────────┼───────────────────────────────┐
              ▼                               ▼                               ▼
   PostgreSQL Flexible Server      Azure Cache for Redis            Key Vault
   (hostel_emergency)              (TLS 6380, noeviction)           (UAMI access)
              ▲                               ▲                               ▲
              └───────────────┬───────────────┴───────────────────────────────┘
                              │
              ┌───────────────┴────────────────┐
              ▼                                ▼
   Container App: hostelguard-worker-*   Container App: hostelguard-leave-*
   (escalation SMS, 1 replica)           (overdue scan, 1 replica)

                        Container Apps Job: hostelguard-migrate-*
                        (prisma migrate deploy, manual trigger)

  Static website (Storage $web)
    /            → warden dashboard (React/Vite)
    /student/    → student web app (Flutter, base-href /student/)
    /downloads/  → APK landing page + demo APKs

  ACR ── images → api / worker / leave-worker / migrate
  Log Analytics → Container Apps environment logs
```

### Deployment phases

1. `infra/core.bicep` — platform resources, Key Vault secrets, identity roles.
   When `privateNetworking=true`, the template also creates the VNet, private
   endpoints, and private DNS zones for PostgreSQL, Redis, Key Vault, and ACR.
2. `az acr build` — build and push the `production` API image and the `migrate`
   image. ACR remains publicly reachable for this build step even with a
   private endpoint configured, because `az acr build` runs on GitHub-hosted
   runners outside the VNet.
3. `infra/apps.bicep` with `deployWorkloads=false` — create/update only the
   migration Container Apps Job.
4. Start the migration job and wait for it to succeed (`prisma migrate deploy`).
5. `infra/apps.bicep` with `deployWorkloads=true` — deploy the API, both
   workers, and Azure Monitor alert rules. New application code therefore never
   starts against an older database schema.
6. Build/upload the dashboard, student web app, and APKs; run smoke tests.

---

## 2. Prerequisites

### Azure

- A subscription with quota for the production defaults:
  - Container Apps (Consumption) + a VNet-integrated environment
  - PostgreSQL Flexible Server `Standard_D2ds_v4` (GeneralPurpose) with
    zone-redundant high availability and 32 GB storage in `prod`;
    `Standard_B1ms` Burstable is used only for non-production/non-private runs
  - Azure Cache for Redis `Premium P1` in `prod` (required for private
    networking and RDB backup); `Basic C0` only for disposable
    `private_networking=false` deployments
  - Azure Container Registry `Premium` in `prod`/private mode; `Basic` only for
    disposable non-private runs
  - Storage `Standard_LRS` (static website account + a dedicated Redis RDB
    backup account)
  - Key Vault `standard`
  - Log Analytics `PerGB2018`
  - Public IP quota for private endpoints when `private_networking=true`
- Permission to create app registrations and role assignments:
  **Owner**, or **Contributor + User Access Administrator + Key Vault Secrets
  Officer**.
- A region where all of the above are available. `centralindia` is the default;
  change the workflow input if your subscription has capacity elsewhere.

### GitHub

- Admin access to the repository to create the `production` environment and
  environment secrets.
- The workflow uses **GitHub OIDC**; no Azure client secret is stored.

### External services (required by the production startup guard)

- Twilio Account SID, Auth Token, sender number, and the warden on-call number
  in E.164 format (`+<country><number>`).
- A dedicated `GATE_DEVICE_KEY` for the rotating QR gate-pass system: 32 random
  bytes base64/base64url-encoded, or a long random passphrase (32+ characters,
  not a placeholder). This key encrypts enrolled gate-device secrets at rest
  with AES-256-GCM. Do not reuse `JWT_SECRET`, and do not print or commit it.
- Optional: Firebase service-account JSON (base64) for push notifications.

### Local validation tools (optional)

- Azure CLI 2.60+ (`az`)
- Bicep CLI 0.49+ (`bicep`)
- Node.js 22.13+ and npm
- Docker Desktop
- Flutter 3.47.2 (matches CI)

---

## 3. One-time bootstrap

Run from a workstation signed in to Azure:

```powershell
./scripts/azure/bootstrap.ps1 `
  -SubscriptionId <subscription-id> `
  -ResourceGroup rg-hostelguard-prod `
  -Location centralindia `
  -GitHubRepository <owner>/<repo>
```

The script is idempotent for provider registration and the resource group,
and creates:

- resource group `rg-hostelguard-prod`
- Entra application `hostelguard-github-deploy`
- service principal + federated credential for
  `repo:<owner>/<repo>:environment:production`
- role assignments on the resource group:
  - `Contributor`
  - `User Access Administrator`
  - `Key Vault Secrets Officer` (needed when writing secrets into Key Vault)
  - `Storage Blob Data Contributor` (needed by the static uploader because the
    static storage account disables shared-key access)
- registered resource providers, including `Microsoft.Insights` and
  `Microsoft.Network` (required for metric alerts and private endpoints)

It prints the three values to add as **GitHub environment secrets** on the
`production` environment:

| Secret | Value |
| --- | --- |
| `AZURE_CLIENT_ID` | application (client) ID |
| `AZURE_TENANT_ID` | tenant ID |
| `AZURE_SUBSCRIPTION_ID` | subscription ID |

Then add these application secrets to the same `production` environment:

| Secret | Required | Notes |
| --- | --- | --- |
| `POSTGRES_ADMIN_PASSWORD` | yes | 12+ chars, strong; stored in Key Vault |
| `JWT_SECRET` | yes | 32+ chars |
| `GATE_DEVICE_KEY` | yes | 32+ chars; dedicated AES-256-GCM key for gate-device secrets |
| `METRICS_TOKEN` | yes | 16+ chars; required by `/metrics` (Bearer or legacy query token) |
| `TWILIO_ACCOUNT_SID` | yes | startup guard requires it |
| `TWILIO_AUTH_TOKEN` | yes | startup guard requires it |
| `TWILIO_FROM_NUMBER` | yes | E.164 |
| `WARDEN_ONCALL_PHONE` | yes | E.164 |
| `FIREBASE_SERVICE_ACCOUNT_B64` | no | base64 of the service-account JSON |
| `VITE_FIREBASE_API_KEY` | no | dashboard web push |
| `VITE_FIREBASE_AUTH_DOMAIN` | no | dashboard web push |
| `VITE_FIREBASE_PROJECT_ID` | no | dashboard web push |
| `VITE_FIREBASE_STORAGE_BUCKET` | no | dashboard web push |
| `VITE_FIREBASE_MESSAGING_SENDER_ID` | no | dashboard web push |
| `VITE_FIREBASE_APP_ID` | no | dashboard web push |
| `VITE_FIREBASE_VAPID_KEY` | no | dashboard web push |

> The `production` GitHub environment name must match the federated credential
> subject created by the bootstrap script. The deploy workflow validates that
> required secrets are present, non-placeholder, and meet minimum lengths
> before touching Azure.

---

## 4. Deploy

1. Open **Actions → Deploy to Azure → Run workflow**.
2. Pick the branch, resource group, region, and options.
3. The `validate` job must pass first:
   - backend test suite against PostgreSQL 16 + Redis 7 services
   - warden dashboard production build (TypeScript + Vite)
   - warden app and student app `flutter analyze` + `flutter test`
4. The `deploy` job then:
   - validates both Bicep templates with `az bicep build`
   - validates required GitHub secrets
   - logs in with Azure OIDC
   - creates/updates the resource group
   - deploys `infra/core.bicep` (platform + Key Vault secrets + RBAC)
   - builds and pushes `hostelguard-api` and `hostelguard-migrate` images
   - waits 30 s for RBAC propagation
   - deploys `infra/apps.bicep` with `deployWorkloads=false`
   - starts the migration job and polls until `Succeeded`
   - deploys `infra/apps.bicep` with `deployWorkloads=true`
   - builds the dashboard, student web app, and (optionally) release APKs
   - uploads static assets with per-file MIME/cache headers and scoped pruning
   - runs API health/metrics-auth smoke checks and static-site checks
   - optionally runs the k6 SOS smoke test when `run_sos_smoke=true`
5. The job summary prints the public URLs and the migration job name.

### Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `resource_group` | `rg-hostelguard-prod` | Target resource group |
| `location` | `centralindia` | Azure region |
| `image_tag` | commit SHA | Rollback by redeploying an older tag |
| `escalation_delay_ms` | `60000` | SMS escalation delay |
| `build_apks` | `true` | Build and publish release APKs |
| `extra_cors_origins` | empty | Additional dashboard origins, comma separated |
| `private_networking` | `true` | VNet-integrated Container Apps + private endpoints for PostgreSQL, Redis, Key Vault, and ACR (Premium). Set `false` only for disposable dev deployments |
| `alert_action_group_id` | empty | Optional existing Azure Monitor action group resource ID notified by restart and API 5xx alerts. The alert rules are created regardless; without an action group they have no notification target |
| `run_sos_smoke` | `false` | Run the destructive k6 SOS smoke test. Requires seeded `loadtest_student_*` accounts; sets `ALLOW_LOADTEST_CLEANUP=true` and is intended for demo/staging only |

### Production vs disposable dev (`private_networking`)

Production defaults to `privateNetworking=true`:

- VNet `hostelguard-vnet-<suffix>` (`10.20.0.0/16`) with subnets for Container
  Apps (`10.20.0.0/23`) and private endpoints (`10.20.2.0/24`).
- Container Apps environment is VNet-integrated (still external ingress for the
  API). PostgreSQL, Redis, and Key Vault have private endpoints and private DNS
  zones, and their public data-plane access is disabled.
- PostgreSQL's `AllowAzureServices` firewall rule is removed.
- ACR is forced to **Premium** with a private endpoint + private DNS zone for
  Container Apps pulls. ACR public network access remains **enabled** because
  `az acr build` runs on GitHub-hosted runners outside the VNet. Restrict or
  replace that build path (for example with dedicated build agents) before a
  stricter launch.
- Redis is forced to **Premium**, with RDB snapshots to a dedicated backup
  storage account.
- When `private_networking=false` (disposable dev only), the VNet/private
  endpoints are omitted. PostgreSQL uses `AllowAzureServices`, Key Vault public
  data plane stays enabled with Entra ID + RBAC (Container Apps secretRefs need
  to reach it), and Redis/ACR default to Basic unless overridden.

The Key Vault firewall does not block ARM template secret writes: deployments
use the Azure Resource Manager control plane, not the Key Vault data plane.
With private networking, the vault's public data plane is disabled and
Container Apps resolve secrets through the private endpoint. Operators who
need data-plane access (for example `az keyvault secret show`) must use a host
with network line of sight to the private endpoint.

### Rollback

Rerun the workflow with `image_tag` set to the previous commit SHA. Bicep updates
the Container App revision; the migration job is idempotent (`prisma migrate
deploy` applies only pending migrations). Schema migrations are forward-only:
if a release included a destructive/incompatible migration, restore from the
PostgreSQL backup or ship a forward fix rather than relying on image rollback
alone.

### Manual deployment (without GitHub Actions)

```bash
# 1. core (add privateNetworking=false for disposable dev)
az deployment group create -g "$RG" -f infra/core.bicep \
  -p location="$LOCATION" environment=prod privateNetworking=true \
     postgresAdminPassword="$PG_PASSWORD" \
     jwtSecret="$JWT_SECRET" gateDeviceKey="$GATE_DEVICE_KEY" \
     metricsToken="$METRICS_TOKEN" \
     twilioAccountSid="$TWILIO_SID" twilioAuthToken="$TWILIO_TOKEN" \
     twilioFromNumber="$TWILIO_FROM" wardenOncallPhone="$ONCALL"

# 2. images
az acr build -r "$ACR" -t hostelguard-api:"$TAG" -f backend/Dockerfile --target production backend
az acr build -r "$ACR" -t hostelguard-migrate:"$TAG" -f backend/Dockerfile --target migrate backend

# 3. migration job only
az deployment group create -g "$RG" -f infra/apps.bicep \
  -p imageTag="$TAG" acrLoginServer="$ACR_LOGIN" \
     containerAppsEnvironmentId="$ENV_ID" containerAppsDefaultDomain="$ENV_DOMAIN" \
     keyVaultUri="$KV_URI" managedIdentityId="$UAMI_ID" staticWebsiteUrl="$STATIC_URL" \
     deployWorkloads=false

# 4. run migrations
JOB=$(az deployment group show -g "$RG" -n <apps-migrate-deployment> \
  --query properties.outputs.migrationJobName.value -o tsv)
az containerapp job start -n "$JOB" -g "$RG"

# 5. API + workers + alerts
az deployment group create -g "$RG" -f infra/apps.bicep \
  -p imageTag="$TAG" acrLoginServer="$ACR_LOGIN" \
     containerAppsEnvironmentId="$ENV_ID" containerAppsDefaultDomain="$ENV_DOMAIN" \
     keyVaultUri="$KV_URI" managedIdentityId="$UAMI_ID" staticWebsiteUrl="$STATIC_URL"

# 6. static assets
bash scripts/azure/upload-static.sh "$STORAGE" warden-dashboard/dist "" "assets"
bash scripts/azure/upload-static.sh "$STORAGE" student_app/build/web "student" "."
bash scripts/azure/upload-static.sh "$STORAGE" downloads "downloads"
```

For the student web build use:

```bash
flutter build web --release --base-href /student/ \
  --dart-define=API_BASE_URL="https://<api-fqdn>"
```

For the dashboard, write `.env.production.local` with `VITE_API_URL` and the
optional `VITE_FIREBASE_*` values, then `npm run build`.

---

## 5. What gets created

| Resource | Name pattern | Notes |
| --- | --- | --- |
| Log Analytics | `hostelguard-logs-<suffix>` | 90-day retention in `prod`, 30 days otherwise |
| Container Apps env | `hostelguard-env-<suffix>` | Log Analytics destination; VNet-integrated when private |
| ACR | `hostelguardacr<suffix>` | Admin disabled; Premium + private endpoint/DNS when private; public build endpoint stays enabled for `az acr build` |
| PostgreSQL | `hostelguard-pg-<suffix>` | v16, 32 GB auto-grow; prod: `Standard_D2ds_v4` GeneralPurpose, ZoneRedundant HA, 35-day geo-redundant backup; dev: `Standard_B1ms` Burstable, 7-day backup. Public access disabled + private endpoint when private; `AllowAzureServices` firewall only when non-private |
| PostgreSQL DB | `hostel_emergency` | UTF8 |
| Redis | `hostelguard-redis-<suffix>` | Prod/private: Premium P1 (forced), TLS 1.2+, `noeviction`, RDB every 60 min (1 snapshot) to `hgr<suffix>`; dev/non-private: Basic C0. Private endpoint/DNS when private |
| Redis backup storage | `hgr<suffix>` | Dedicated RDB backup account; `Standard_LRS`, shared-key access enabled only on this account, blob public access disabled, TLS 1.2+ |
| Storage | `hostelguard<suffix>` | Static website `$web`; `allowBlobPublicAccess: false`, `allowSharedKeyAccess: false`; uploads use Entra ID `Storage Blob Data Contributor`; 7-day blob soft-delete retention |
| Key Vault | `hg-kv-<suffix>` | RBAC, purge protection, 90-day soft delete; private endpoint + `publicNetworkAccess: Disabled` when private; public access enabled (RBAC-protected) otherwise |
| Managed identity | `hostelguard-id-<suffix>` | `AcrPull` on ACR, `Key Vault Secrets User` on Key Vault |
| API app | `hostelguard-api-<suffix>` | External ingress, 2–10 replicas in prod (1–10 otherwise), 0.5 CPU / 1Gi, HTTP concurrency 100, health probes, sticky sessions |
| Escalation worker | `hostelguard-worker-<suffix>` | 1 replica, internal ingress on port 4001, `/health` + `/metrics` |
| Leave worker | `hostelguard-leave-<suffix>` | 1 replica, internal ingress on port 4002, `/health` + `/metrics` |
| Migration job | `hostelguard-migrate-<suffix>` | Manual trigger, 1800 s timeout, DB secrets only |
| Alerts | per-app `*-restarts` + `hostelguard-api-*-5xx` | RestartCount > 0 and API Requests 5xx > 5 per 5 min; optional action group |

Key Vault secret names: `database-url`, `direct-database-url`, `redis-url`,
`jwt-secret`, `gate-device-key`, `metrics-token`, `twilio-account-sid`,
`twilio-auth-token`, `twilio-from-number`, `warden-oncall-phone`, and optionally
`firebase-service-account-b64`.

Each container only receives the Key Vault secrets it actually needs:

- API: database URLs, Redis URL, JWT secret, gate-device key, metrics token,
  Twilio + on-call phone, optional Firebase.
- Escalation worker: database URLs, Redis URL, metrics token, Twilio + on-call
  phone.
- Leave worker: database URLs, Redis URL, metrics token, optional Firebase.
- Migration job: database URLs only.

The API, workers, and migration job do not receive `JWT_SECRET` or unrelated
secrets they do not consume.

---

## 6. Validation

After deployment:

```bash
API=https://hostelguard-api-<suffix>.<env-domain>

curl -fsS "$API/health"
curl -fsS "$API/health/ready"
curl -I -H "Authorization: Bearer $METRICS_TOKEN" "$API/metrics"

# dashboard / student / downloads
curl -I "https://<storage>.z##.web.core.windows.net/"
curl -I "https://<storage>.z##.web.core.windows.net/student/"
curl -I "https://<storage>.z##.web.core.windows.net/downloads/Warden-HostelGuard.apk"
```

Expected:

- `/health` → 200 `{ status: "ok", db: "ok", redis: "ok" }`
- `/health/ready` → 200
- `/metrics` → 200 with `Authorization: Bearer <METRICS_TOKEN>`, 401 without
  it (legacy `?token=` is still accepted for existing local scrapers)
- APK → `Content-Type: application/vnd.android.package-archive`
- Dashboard and student web load and can reach the API (CORS is set to the
  static website origin plus any `extraCorsOrigins`)

The deploy workflow's smoke test checks `/health`, `/health/ready`, `/metrics`
401-without-token / 200-with-Bearer, the static pages, and the published APKs
(when `build_apks=true`). The k6 SOS smoke test is opt-in via
`run_sos_smoke=true`.

Also verify a real flow: student SOS → warden dashboard receives `alert:new` →
acknowledge → resolve; leave request approval; and a QR gate scan plus an
audited manual override. Do not enforce QR-only gate operations until the
shadow pilot in `docs/QR_GATE_PASS.md` §7 meets its security/accuracy targets.

---

## 7. Operations

### Logs

```bash
az containerapp logs show -n hostelguard-api-<suffix> -g rg-hostelguard-prod --follow
az containerapp logs show -n hostelguard-worker-<suffix> -g rg-hostelguard-prod --follow
az containerapp logs show -n hostelguard-leave-<suffix> -g rg-hostelguard-prod --follow
```

Container Apps also streams `stdout`/`stderr` to the Log Analytics workspace.
Workers expose Prometheus metrics on their internal ingress (`/metrics` on ports
4001 and 4002); they are not publicly reachable.

### Monitoring and alerts

Azure Monitor metric alerts are created for:

- `RestartCount > 0` on the API and both workers over a 5-minute window
- API `Requests` where `statusCodeCategory = 5xx` > 5 over a 5-minute window

Pass an existing action group resource ID via the workflow input
`alert_action_group_id` (Bicep parameter `alertActionGroupId`) to route
notifications. Without an action group the rules are visible in Azure Monitor
but do not notify anyone. Fine-grained
application health/queue/escalation/latency panels remain Prometheus/Grafana
responsibilities (`backend/monitoring/` for self-hosted setups); add Azure
Monitor log/metric alerts or scrape the internal workers if those signals must
page in Azure.

### Scaling

- API: `apiMinReplicas` / `apiMaxReplicas` in `infra/apps.bicep` (default
  **2/10 in prod**, 1/10 otherwise), HTTP concurrency scale rule at 100
  requests, sticky sessions enabled for Socket.IO long-polling fallback.
- Workers: intentionally fixed at **1 replica** because BullMQ owns the job
  lock and the escalation/leave loops are single-instance by design; scaling
  out is unnecessary and can duplicate work.
- WebSocket: Container Apps ingress supports WebSockets; clients prefer
  WebSocket transport.

### Secret rotation

1. Update the desired value (for CI, update the GitHub environment secret and
   rerun the workflow so `infra/core.bicep` writes the Key Vault secret through
   the ARM control plane).
2. Restart/recreate the consuming revision so Container Apps re-resolves Key
   Vault references:

```bash
az containerapp revision restart -n hostelguard-api-<suffix> -g rg-hostelguard-prod
```

The API uses `activeRevisionsMode: Single`; a Bicep redeploy creates the new
revision. If the platform caches a Key Vault reference, update the app with the
same image to force a new revision.

> **Rotating `GATE_DEVICE_KEY` invalidates existing enrolled gate devices.** The
> key encrypts each device's secret at rest; after rotation, previously
> enrolled devices fail decryption and must be reset/re-enrolled from the
> warden dashboard or app. Plan rotations with gate staff and never print the
> key.

### Database

- Backups: production defaults to 35-day retention with geo-redundant backup;
  non-production defaults to 7 days. Production HA is `ZoneRedundant`.
- Run `prisma migrate deploy` via the `hostelguard-migrate-*` job after every
  image change; the workflow does this before deploying new workloads.
- Run a restore drill into a scratch server before relying on backups.
- Production uses a private endpoint and has no `AllowAzureServices` firewall
  rule; operators connect from inside the VNet (or via a jump host/VPN) when
  running manual maintenance.

### Cost (rough order of magnitude)

| Resource | Approx. monthly |
| --- | --- |
| PostgreSQL B1ms + 32 GB (dev) | $13–20 |
| PostgreSQL `Standard_D2ds_v4` GeneralPurpose + zone-redundant HA + geo backup (prod) | several hundred dollars depending on region |
| Redis `Basic C0` (dev/non-private) | $16–20 |
| Redis `Premium P1` + RDB backup (prod/private) | ~$400–500 |
| ACR Basic / Premium | ~$5 / ~$50 |
| Container Apps (2+ replicas in prod) | $20–100+ |
| Storage + Log Analytics (90-day retention) | $5–30 |
| Key Vault | <$1 |
| **Total (disposable dev)** | **~$40–90** |
| **Total (prod defaults)** | **roughly $700–1000+** |

Prices vary by region and usage; use the Azure Pricing Calculator for a quote.
`Premium P1` is chosen because private networking requires Premium and RDB
persistence protects BullMQ escalation jobs across restarts; alternatively,
**Azure Managed Redis** can provide persistence at a lower price point in
supported regions if the classic tier is unavailable or too costly.

---

## 8. Security notes

- **No long-lived Azure credentials** in GitHub; OIDC only.
- **Key Vault + user-assigned managed identity**; the app identity has only
  `AcrPull` and `Key Vault Secrets User`. Per-container secret references are
  least privilege. The deployer service principal gets
  `Key Vault Secrets Officer` and `Storage Blob Data Contributor` at the
  resource-group scope via bootstrap.
- **Key Vault** uses RBAC authorization, 90-day soft delete, purge protection,
  and a private endpoint with public data-plane access disabled in production.
  ARM template secret deployment is a control-plane operation and is not blocked
  by the vault firewall.
- **Static storage** disables shared-key access and anonymous blob access; the
  `$web` static website remains publicly readable by design. Only the dedicated
  Redis RDB backup account enables shared-key access (needed by Redis RDB).
- **Private networking** is the production default for PostgreSQL, Redis, Key
  Vault, and ACR pulls. ACR's public build endpoint remains enabled for
  GitHub-hosted `az acr build`; this is a documented caveat.
- **Non-root container**, multi-stage build, pruned dev dependencies.
- **Production startup guard** rejects placeholder JWT/metrics/gate-device
  secrets and `SMS_PROVIDER=mock` (workers ignore the JWT/SMS/gate guards where
  they do not consume those settings, but TLS/defaults still apply).
- **TLS** is terminated by Azure ingress; `ENABLE_HTTPS_REDIRECT=false` avoids
  redirect loops. `TRUST_PROXY_HOPS=1` matches Container Apps external ingress.
- **PostgreSQL** requires TLS (`sslmode=require`); Redis is TLS-only on 6380.
- **CORS** is limited to the static website origin plus optional custom domains.
- **Metrics** requires `METRICS_TOKEN`; Bearer is preferred so tokens stay out
  of URLs/logs, with `?token=` retained for existing local scrapers.

### Recommended before a real production launch

1. Complete the QR shadow pilot (`docs/QR_GATE_PASS.md` §7) and meet every
   accuracy/security target with staff sign-off before QR-only enforcement.
2. Custom domain + Azure Front Door (WAF, CDN, managed certificates) and set
   `extra_cors_origins`.
3. Release-sign the Android APKs with a private keystore; stop publishing
   debug-signed builds.
4. Run a PostgreSQL point-in-time/geo restore drill and a Redis RDB restore
   drill.
5. Wire `alert_action_group_id` and add alerts for p95 latency, health probe
   failures, queue depth, and escalation failures (or run Prometheus/Grafana).
6. Replace the ACR public build path (dedicated agent pool or firewall) and
   add dependency/container image scanning (Dependabot, `npm audit`, Defender
   for Cloud / Trivy).
7. Consider Azure Managed Redis if classic Premium P1 is unavailable or too
   expensive in your region.

---

## 9. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Apps deployment fails resolving Key Vault secrets | RBAC propagation lag, or private DNS/PE not ready | wait 1–5 minutes, rerun `infra/apps.bicep`; verify Key Vault PE + private DNS link and `Key Vault Secrets User` |
| `az keyvault secret show` returns 403 | Private networking disables Key Vault public data plane | run from a VNet-connected host or redeploy via CI/Bicep (control-plane secret writes are unaffected) |
| API revision fails to pull image | UAMI missing `AcrPull`, or ACR private DNS/PE missing | check role assignment; verify private DNS zone link and ACR PE |
| `/health` 503 `db: down` | PostgreSQL firewall / wrong password / private DNS | private: verify PE + private DNS + `sslmode=require`; non-private dev: verify `AllowAzureServices` firewall and password |
| `/health` 200 `redis: down` | Redis TLS URL / key / private DNS | check `rediss://` URL on 6380, Redis key, private endpoint DNS |
| Login works but browser CORS error | origin not in CORS | add custom domain to `extra_cors_origins` |
| WebSocket disconnects | proxy/ingress idle timeout | Container Apps supports WS; keep transport `websocket` |
| Migration job fails | DB unreachable, migration error, or `deployWorkloads=false` job not updated | `az containerapp job execution list`, check logs; confirm migration job deployed before workloads |
| Static JS served as octet-stream | upload without MIME mapping | use `scripts/azure/upload-static.sh` |
| Static upload 403 | deployer lacks `Storage Blob Data Contributor` | rerun `scripts/azure/bootstrap.ps1` so the role is assigned |
| APK 404 | APKs not built/uploaded | rerun with `build_apks=true` |
| `az acr build` fails | ACR public network access was disabled | keep public access enabled for GitHub-hosted builds or use dedicated build agents |
| `/metrics` returns 401 | missing/wrong `METRICS_TOKEN` or wrong header | use `Authorization: Bearer $METRICS_TOKEN`; check Key Vault secret value |

### Destroy

```bash
az group delete --name rg-hostelguard-prod --yes --no-wait
```

Key Vault has soft delete (90 days) and purge protection enabled. The vault name
remains reserved during the retention window; with purge protection it cannot
be purged early, so choose/reuse names accordingly.
