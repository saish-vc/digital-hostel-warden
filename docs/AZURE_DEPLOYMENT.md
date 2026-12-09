# Azure Deployment Runbook

HostelGuard deploys to **Azure Container Apps** with managed PostgreSQL, managed
Redis, Key Vault, ACR, Log Analytics, and a Storage static website. The backend
API and both workers run as containers; the dashboard, student web app, and APK
downloads are static files.

> This document is the runbook for the **azure-compatibility** branch. The
> repository is deployment-ready, but no Azure resources are created until the
> one-time bootstrap and the `Deploy to Azure` workflow are run with a real
> subscription.

---

## 1. Architecture

```
                         ┌──────────────────────────────────────────┐
  Browser / Android ────▶│  Container App: hostelguard-api-*        │
  (HTTPS + WebSocket)    │  external ingress :3001                  │
                         │  /health, /health/ready, /metrics        │
                         └───────────────┬──────────────────────────┘
                                         │
              ┌──────────────────────────┼───────────────────────────┐
              ▼                          ▼                           ▼
   PostgreSQL Flexible Server     Azure Cache for Redis       Key Vault
   (hostel_emergency)             (TLS 6380, noeviction)      (UAMI access)
                                         ▲
                         ┌───────────────┴───────────────┐
                         │                               │
              Container App: worker-*          Container App: leave-*
              (escalation SMS, 1 replica)      (overdue scan, 1 replica)
                         │                               │
                         └───────────────┬───────────────┘
                                         ▼
                              Container Apps Job: migrate-*
                              (prisma migrate deploy, manual)

  Static website (Storage $web)
    /            → warden dashboard (React/Vite)
    /student/    → student web app (Flutter, base-href /student/)
    /downloads/  → APK landing page + demo APKs

  ACR ── images ──▶ api / worker / leave-worker / migrate
  Log Analytics ◀── Container Apps environment logs + metrics
```

### Why two Bicep phases?

Container Apps cannot start until their images exist in ACR. The pipeline:

1. `infra/core.bicep` — platform resources + Key Vault secrets + identity roles.
2. `az acr build` — production and migrate images.
3. `infra/apps.bicep` — Container Apps + migration job.
4. Start the migration job, publish static assets, smoke-test.

---

## 2. Prerequisites

### Azure

- A subscription with quota for:
  - Container Apps (Consumption)
  - PostgreSQL Flexible Server `Standard_B1ms`
  - Azure Cache for Redis `Basic C0`
  - ACR `Basic`
  - Storage `Standard_LRS`
  - Key Vault `standard`
  - Log Analytics `PerGB2018`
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
- Optional: Firebase service-account JSON (base64) for push notifications.

### Local validation tools (optional)

- Azure CLI 2.60+ (`az`)
- Bicep CLI 0.30+ (`bicep`)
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

The script is idempotent for the resource group / provider registration and
creates:

- resource group `rg-hostelguard-prod`
- Entra application `hostelguard-github-deploy`
- service principal + federated credential for
  `repo:<owner>/<repo>:environment:production`
- role assignments on the resource group:
  - `Contributor`
  - `User Access Administrator`
  - `Key Vault Secrets Officer`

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
| `POSTGRES_ADMIN_PASSWORD` | yes | 16+ chars, strong; stored in Key Vault |
| `JWT_SECRET` | yes | 32+ chars |
| `METRICS_TOKEN` | yes | 16+ chars; required by `/metrics` |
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
> subject created by the bootstrap script.

---

## 4. Deploy

1. Open **Actions → Deploy to Azure → Run workflow**.
2. Pick the branch, resource group, region, and options.
3. The workflow runs:
   - Azure OIDC login
   - resource group creation
   - core Bicep deployment
   - ACR image builds (`production`, `migrate`)
   - RBAC propagation wait
   - apps Bicep deployment
   - `prisma migrate deploy` Container Apps Job
   - dashboard, student web, and APK builds
   - static asset upload with per-file MIME/cache headers
   - API and static-site smoke tests
4. The job summary prints the public URLs.

### Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `resource_group` | `rg-hostelguard-prod` | target resource group |
| `location` | `centralindia` | Azure region |
| `image_tag` | commit SHA | rollback by redeploying an older tag |
| `escalation_delay_ms` | `60000` | SMS escalation delay |
| `build_apks` | `true` | build and publish demo APKs |
| `extra_cors_origins` | empty | custom dashboard origins |

### Rollback

Rerun the workflow with `image_tag` set to the previous commit SHA. Bicep updates
the Container App revision; the migration job is idempotent (`prisma migrate
deploy` applies only pending migrations).

### Manual deployment (without GitHub Actions)

```bash
# 1. core
az deployment group create -g "$RG" -f infra/core.bicep \
  -p location="$LOCATION" environment=prod \
     postgresAdminPassword="$PG_PASSWORD" \
     jwtSecret="$JWT_SECRET" metricsToken="$METRICS_TOKEN" \
     twilioAccountSid="$TWILIO_SID" twilioAuthToken="$TWILIO_TOKEN" \
     twilioFromNumber="$TWILIO_FROM" wardenOncallPhone="$ONCALL"

# 2. images
az acr build -r "$ACR" -t hostelguard-api:"$TAG" -f backend/Dockerfile --target production backend
az acr build -r "$ACR" -t hostelguard-migrate:"$TAG" -f backend/Dockerfile --target migrate backend

# 3. apps (use the outputs of step 1)
az deployment group create -g "$RG" -f infra/apps.bicep \
  -p imageTag="$TAG" acrLoginServer="$ACR_LOGIN" \
     containerAppsEnvironmentId="$ENV_ID" containerAppsDefaultDomain="$ENV_DOMAIN" \
     keyVaultUri="$KV_URI" managedIdentityId="$UAMI_ID" staticWebsiteUrl="$STATIC_URL"

# 4. migrate
az containerapp job start -n "$MIGRATION_JOB" -g "$RG"

# 5. static assets
bash scripts/azure/upload-static.sh "$STORAGE" warden-dashboard/dist ""
bash scripts/azure/upload-static.sh "$STORAGE" student_app/build/web "student"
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
| Log Analytics | `hostelguard-logs-<suffix>` | 30-day retention |
| Container Apps env | `hostelguard-env-<suffix>` | Log Analytics destination |
| ACR | `hostelguardacr<suffix>` | admin user disabled |
| PostgreSQL | `hostelguard-pg-<suffix>` | v16, B1ms, 32 GB, 7-day backup |
| PostgreSQL DB | `hostel_emergency` | UTF8 |
| Redis | `hostelguard-redis-<suffix>` | `Premium P1` in prod (persistence-capable), `Basic C0` in dev; TLS 1.2+, `noeviction` |
| Storage | `hostelguard<suffix>` | static website `$web` |
| Key Vault | `hg-kv-<suffix>` | RBAC, soft delete, secrets below |
| Managed identity | `hostelguard-id-<suffix>` | AcrPull + Key Vault Secrets User |
| API app | `hostelguard-api-<suffix>` | external ingress, 1–10 replicas |
| Escalation worker | `hostelguard-worker-<suffix>` | 1 replica, internal metrics ingress |
| Leave worker | `hostelguard-leave-<suffix>` | 1 replica, internal metrics ingress |
| Migration job | `hostelguard-migrate-<suffix>` | manual trigger |

Key Vault secret names: `database-url`, `direct-database-url`, `redis-url`,
`jwt-secret`, `metrics-token`, `twilio-account-sid`, `twilio-auth-token`,
`twilio-from-number`, `warden-oncall-phone`, and optionally
`firebase-service-account-b64`.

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
- `/metrics` → 200 with the token, 401 without it
- APK → `Content-Type: application/vnd.android.package-archive`
- Dashboard and student web load and can reach the API (CORS is set to the
  static website origin automatically).

Also verify a real flow: student SOS → warden dashboard receives `alert:new` →
acknowledge → resolve; and a leave request approval.

---

## 7. Operations

### Logs

```bash
az containerapp logs show -n hostelguard-api-<suffix> -g rg-hostelguard-prod --follow
az containerapp logs show -n hostelguard-worker-<suffix> -g rg-hostelguard-prod --follow
```

Container Apps also streams `stdout`/`stderr` to the Log Analytics workspace.

### Scaling

- API: `apiMinReplicas` / `apiMaxReplicas` in `infra/apps.bicep` (default 1/10),
  HTTP concurrency scale rule at 100 requests.
- Workers: intentionally fixed at **1 replica** because BullMQ owns the job
  lock; scaling out is unnecessary for this workload.
- WebSocket: Container Apps ingress supports WebSockets. Sticky sessions are
  enabled for the HTTP long-polling fallback; the dashboard and apps prefer
  WebSocket transport.

### Secret rotation

1. Update the secret in Key Vault.
2. Create a new revision so Container Apps re-resolves the Key Vault reference:

```bash
az containerapp revision restart -n hostelguard-api-<suffix> -g rg-hostelguard-prod
```

If the platform caches the reference, update the app with the same image to
force a new revision.

### Database

- Backups: 7 days by default. Enable geo-redundant backup for production.
- Migrations: run the `hostelguard-migrate-*` job after every image deploy; the
  workflow does this automatically.
- For a production deployment, add VNet integration + a private endpoint and
  remove the `AllowAzureServices` firewall rule.

### Cost (rough demo estimate)

| Resource | Approx. monthly |
| --- | --- |
| PostgreSQL B1ms + 32 GB | $13–20 |
| Redis (`Basic C0` dev / `Premium P1` prod) | $16–20 (dev) / ~$400–430 (prod) |
| Container Apps (1–2 replicas, low traffic) | $0–30 |
| ACR Basic | $5 |
| Storage + Log Analytics | $1–10 |
| Key Vault | <$1 |
| **Total (dev / demo)** | **~$40–85** |
| **Total (prod with Premium Redis)** | **~$425–500** |

> **Redis SKU & cost note:** `Basic C0` (~$16–20/mo) has no SLA and no disk persistence, so a Redis restart flushes BullMQ escalation jobs (the escalation worker's Postgres reconciliation recovers them within 30s, but `Basic` is still dev/demo-only). `Premium P1` (~$400–430/mo) adds RDB/AOF persistence, replication SLA, and VNet/private endpoint support; alternatively, **Azure Managed Redis (Balanced B0/B1)** provides persistence at a lower price point in supported regions.

Prices vary by region and usage; use the Azure Pricing Calculator for a quote.

---

## 8. Security notes

- **No long-lived Azure credentials** in GitHub; OIDC only.
- **Key Vault + user-assigned managed identity**; the app identity has
  `AcrPull` and `Key Vault Secrets User` only.
- **Non-root container**, multi-stage build, pruned dev dependencies.
- **Production startup guard** rejects placeholder JWT/metrics secrets and
  `SMS_PROVIDER=mock`.
- **TLS** is terminated by Azure ingress; `ENABLE_HTTPS_REDIRECT=false` avoids
  redirect loops. `TRUST_PROXY_HOPS=1` matches Container Apps external ingress.
- **PostgreSQL** requires TLS (`sslmode=require`); Redis is TLS-only on 6380.
- **CORS** is limited to the static website origin plus optional custom domains.

### Recommended before a real production launch

1. Private networking: VNet-integrated Container Apps environment, private
   endpoints for PostgreSQL/Redis/Key Vault/ACR, remove public DB firewall.
2. Custom domain + Azure Front Door (WAF, CDN, managed certificates) and set
   `extra_cors_origins`.
3. Release-sign the Android APKs with a private keystore; stop publishing
   debug-signed builds.
4. Enable PostgreSQL geo-redundant backups and a tested restore drill.
5. Add Azure Monitor alerts for 5xx rate, p95 latency, health probe failures,
   queue depth, and escalation failures.
6. Add dependency and container image scanning (Dependabot, `npm audit`,
   Defender for Cloud / Trivy).
7. Replace Basic Redis with Azure Managed Redis if the classic tier is
   unavailable in your region.

---

## 9. Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Apps deployment fails resolving Key Vault secrets | RBAC propagation lag | wait 1–5 minutes, rerun `infra/apps.bicep` |
| API revision fails to pull image | UAMI missing AcrPull | check role assignment on ACR; rerun core |
| `/health` 503 `db: down` | PostgreSQL firewall / wrong password | verify `AllowAzureServices`, secret value |
| `/health` 200 `redis: down` | Redis TLS URL / key | check `rediss://` URL and 6380 |
| Login works but browser CORS error | origin not in CORS | add custom domain to `extra_cors_origins` |
| WebSocket disconnects | proxy/ingress idle timeout | Container Apps supports WS; keep transport `websocket` |
| Migration job fails | DB unreachable or migration error | `az containerapp job execution list`, check logs |
| Static JS served as octet-stream | upload without MIME mapping | use `scripts/azure/upload-static.sh` |
| APK 404 | APKs not built/uploaded | rerun with `build_apks=true` |

### Destroy

```bash
az group delete --name rg-hostelguard-prod --yes --no-wait
```

Key Vault soft delete retains the vault name for 7 days; purge it explicitly if
you need to reuse the name.
