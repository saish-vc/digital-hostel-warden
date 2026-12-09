# Azure Readiness Checklist

Status of the `azure-hardening` branch (branched from `azure-compatibility`). “Ready” means the repository can be
provisioned and deployed to Azure with the runbook; it does not mean Azure
resources are already running (that requires a subscription and credentials).

---

## P0 — deployment blockers

| # | Requirement | Status | Evidence |
| --- | --- | --- | --- |
| 1 | Infrastructure as code for every Azure resource | ✅ | `infra/core.bicep`, `infra/apps.bicep` — `bicep build` clean |
| 2 | Container registry + image build path | ✅ | ACR in `core.bicep`; `az acr build` steps in `deploy-azure.yml` |
| 3 | Managed PostgreSQL | ✅ | `Microsoft.DBforPostgreSQL/flexibleServers` v16, `hostel_emergency` DB, TLS connection string |
| 4 | Managed Redis | ✅ | `Microsoft.Cache/redis` parameterized (`Premium P1` prod default with persistence, `Basic C0` dev), TLS-only 6380, `noeviction`; Postgres reconciliation on startup + 30s interval (`escalation.reconciler.ts`) |
| 5 | API + both workers hosted | ✅ | `infra/apps.bicep`: `hostelguard-api`, `hostelguard-worker`, `hostelguard-leave` |
| 6 | Migration execution | ✅ | `hostelguard-migrate` Container Apps Job + workflow polling |
| 7 | Secrets management | ✅ | Key Vault + user-assigned managed identity + Key Vault references |
| 8 | Image pull identity | ✅ | UAMI with `AcrPull` role assignment |
| 9 | Static hosting for dashboard/student web/APKs | ✅ | Storage static website + `scripts/azure/upload-static.sh` |
| 10 | CI/CD deploy pipeline | ✅ | `.github/workflows/deploy-azure.yml` (OIDC, manual, environment-protected) |
| 11 | One-time bootstrap automation | ✅ | `scripts/azure/bootstrap.ps1` |
| 12 | Deployment runbook | ✅ | `docs/AZURE_DEPLOYMENT.md` |
| 13 | Health/readiness probes | ✅ | `/health`, `/health/ready` on API + HTTP `/health` probes on workers (`4001`, `4002`) + Azure Monitor `RestartCount` alert rules |
| 14 | HTTPS ingress + WebSockets | ✅ | Container Apps external ingress, `allowInsecure: false`, sticky sessions |
| 15 | Startup secret validation | ✅ | Existing `validateEnv.ts` guard; smoke-tested (rejects `mock` SMS) |

## P1 — production hardening

| # | Requirement | Status | Evidence |
| --- | --- | --- | --- |
| 16 | Node runtime satisfies locked dependencies | ✅ | Dockerfile pinned `22.23.5-alpine3.25` (was 22.11.0) |
| 17 | Critical/high production vulnerabilities removed | ✅ | `npm audit --omit=dev`: **0 critical, 0 high** (was 2 critical, 3 high); 6 moderate transitive remain |
| 18 | APK publishing survives dashboard rebuilds | ✅ | APKs moved to repo `downloads/`, nginx alias, Azure `$web/downloads/` |
| 19 | Correct static MIME/cache headers | ✅ | `scripts/azure/upload-static.sh` maps HTML/JS/CSS/WASM/fonts/APK |
| 20 | Production CORS | ✅ | Bicep sets `CORS_ORIGIN` to the static website origin + optional custom domains |
| 21 | Proxy/HTTPS configuration | ✅ | `TRUST_PROXY_HOPS=1`, `ENABLE_HTTPS_REDIRECT=false` for Azure ingress |
| 22 | Logs + metrics destination | ✅ | Log Analytics workspace (parameterized retention) + Pino redaction for PII/GPS/JWTs (`logger.ts`) + Azure Monitor restart alerts |
| 23 | Rollback path | ✅ | Redeploy a previous `image_tag`; migrations are idempotent |
| 24 | Docs for secrets, operations, cost, troubleshooting | ✅ | `docs/AZURE_DEPLOYMENT.md` |
| 25 | Frontend build validation in CI | ✅ | Deploy workflow builds dashboard + student web; existing workflows cover backend/warden |

## External / residual items

These are **not repository blockers**, but must be handled before a real
production launch:

| Item | Why it remains |
| --- | --- |
| Azure subscription + credentials | Cannot provision from this workspace; run the bootstrap + workflow |
| Twilio credentials | Required by the production guard; supply as GitHub environment secrets |
| Release-signed APKs | ✅ (code) / Open (secrets) | `build.gradle.kts` (`student_app` + `warden_app`) and `deploy-azure.yml` enforce release signing from env secrets; requires private keystore secrets in GitHub |
| Private networking | ✅ (Bicep) | `privateNetworking=true` in `infra/core.bicep` enables VNet-integrated Container Apps, PG/Redis Private Endpoints, `publicNetworkAccess: Disabled`, and removes `AllowAzureServices`; `allowBlobPublicAccess: false` on storage |
| PG backup/HA & log retention | ✅ | Parameterized `postgresBackupRetentionDays` (prod 35), `postgresGeoRedundantBackup`, `postgresHighAvailabilityMode` (`ZoneRedundant` in prod), `logAnalyticsRetentionDays` |
| Custom domain + WAF | Open | Optional; add Front Door and pass `extra_cors_origins` |
| 6 moderate npm advisories | Open | Transitive `glob`/`minimatch` via `firebase-admin`; no high/critical; track upstream |
| On-device Android verification | Open | No emulator/device in this environment |
| Load test in CI | ✅ | `deploy-azure.yml` runs `load-test/sos.js` in smoke mode (`SMOKE_VUS=2`) and fails if `p95 >= 300ms` or any request fails (`rate==0`) |

---

## Verification performed on this branch

```text
bicep build infra/core.bicep                     → exit 0, 0 warnings
bicep build infra/apps.bicep                     → exit 0, 0 warnings
npm audit --omit=dev                             → 0 critical, 0 high, 6 moderate
npm run test:coverage                            → 121 passed, 1 skipped
npm run test:multi-instance                      → 1 passed
flutter analyze (warden)                         → no issues
flutter test (warden)                            → 17/17 passed
flutter analyze (student)                        → no issues
npm run build (warden-dashboard)                 → pass
docker build --target production                 → pass
docker build --target migrate                    → pass
docker compose -f docker-compose.prod.yml config → valid
production container smoke test                  → /health + /health/ready 200
```

> Re-run the commands after pulling the branch. The CI workflows mirror the
> backend and warden suites; the deploy workflow repeats the container builds
> and frontend builds before touching Azure.

---

## Definition of “Azure-ready”

- [x] One command/one workflow provisions all Azure resources.
- [x] Images are built in Azure and pulled by managed identity.
- [x] Secrets never live in the repository or workflow YAML.
- [x] Database migrations run automatically after image deployment.
- [x] Health/readiness probes match the application endpoints.
- [x] Static frontends and APKs are published with correct MIME types.
- [x] Rollback and operations are documented.
- [x] A production startup guard prevents placeholder secrets from booting.
- [ ] First live Azure deployment executed (requires subscription credentials).
