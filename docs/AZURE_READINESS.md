# Azure Readiness Checklist

Status of the repository as of the latest local verification (2026-12-30).
"Ready" means the repository can be provisioned and deployed to Azure with the
runbook; it does not mean Azure resources are already running (that requires a
subscription, credentials, and the one-time bootstrap).

---

## P0 — deployment blockers

| # | Requirement | Status | Evidence |
| --- | --- | --- | --- |
| 1 | Infrastructure as code for every Azure resource | Done | `infra/core.bicep`, `infra/apps.bicep` — `bicep build` clean |
| 2 | Container registry + image build path | Done | ACR in `core.bicep`; `az acr build` production + migrate steps in `deploy-azure.yml` |
| 3 | Managed PostgreSQL | Done | `Microsoft.DBforPostgreSQL/flexibleServers` v16, `hostel_emergency` DB, TLS connection string |
| 4 | Managed Redis | Done | `Microsoft.Cache/redis`, TLS-only 6380, `noeviction`; Premium P1 + RDB backup in prod; Postgres reconciliation on startup + 30s interval (`escalation.reconciler.ts`) |
| 5 | API + both workers hosted | Done | `infra/apps.bicep`: `hostelguard-api`, `hostelguard-worker`, `hostelguard-leave` |
| 6 | Migration execution | Done | `hostelguard-migrate` Container Apps Job deployed with `deployWorkloads=false`, run and polled to completion before API/workers deploy |
| 7 | Secrets management | Done | Key Vault + user-assigned managed identity + least-privilege Key Vault references per container; includes `GATE_DEVICE_KEY` |
| 8 | Image pull identity | Done | UAMI with `AcrPull` role assignment on ACR |
| 9 | Static hosting for dashboard/student web/APKs | Done | Storage static website + `scripts/azure/upload-static.sh` with Entra uploads (`Storage Blob Data Contributor`) |
| 10 | CI/CD deploy pipeline | Done | `.github/workflows/deploy-azure.yml` (manual, environment-protected, OIDC, test gate, migration-first deploy) |
| 11 | One-time bootstrap automation | Done | `scripts/azure/bootstrap.ps1` (RG, OIDC app/credential, provider registration, deployer roles) |
| 12 | Deployment runbook | Done | `docs/AZURE_DEPLOYMENT.md` |
| 13 | Health/readiness probes | Done | API `/health`, `/health/ready`; workers HTTP `/health` on 4001/4002; Azure Monitor `RestartCount` alerts |
| 14 | HTTPS ingress + WebSockets | Done | Container Apps external ingress, `allowInsecure: false`, sticky sessions |
| 15 | Startup secret validation | Done | `validateEnv.ts` production guard rejects placeholder/missing `JWT_SECRET`, `METRICS_TOKEN`, `GATE_DEVICE_KEY`, and mock SMS; workers scope the guard to consumed settings |

## P1 — production hardening

| # | Requirement | Status | Evidence |
| --- | --- | --- | --- |
| 16 | Node runtime satisfies locked dependencies | Done | Dockerfile pinned `22.23.5-alpine3.25` |
| 17 | Critical/high production vulnerabilities removed | Done | `npm audit --omit=dev`: 0 critical, 0 high; 6 moderate transitive advisories remain (tracked below) |
| 18 | APK publishing survives dashboard rebuilds | Done | APKs in repo `downloads/`; nginx alias; Azure `$web/downloads/`; workflow prunes only `assets/` and `student/` |
| 19 | Correct static MIME/cache headers | Done | `scripts/azure/upload-static.sh` maps HTML/JS/CSS/WASM/fonts/APK; workflow smoke checks dashboard/student HTML and APK responses |
| 20 | Production CORS | Done | Bicep sets `CORS_ORIGIN` to static website origin + optional custom domains |
| 21 | Proxy/HTTPS configuration | Done | `TRUST_PROXY_HOPS=1`, `ENABLE_HTTPS_REDIRECT=false` for Azure ingress |
| 22 | Logs + metrics destination | Done | Log Analytics (90 days prod / 30 dev), Pino redaction for PII/GPS/JWTs, `/metrics` timing-safe Bearer auth (legacy `?token=` compatible), workers' internal `/health` + `/metrics` |
| 23 | Rollback path | Done | Redeploy previous `image_tag`; migrations idempotent; destructive migrations require DB restore/forward fix (documented) |
| 24 | Docs for secrets, operations, cost, troubleshooting | Done | `docs/AZURE_DEPLOYMENT.md` |
| 25 | Frontend build/test validation in CI | Done | `frontends.yml` builds dashboard + student (analyze/test/web); deploy `validate` job runs backend tests, dashboard build, warden + student analyze/tests |
| 26 | Private networking in production | Done | `privateNetworking=true` prod default: VNet-integrated Container Apps, PG/Redis/Key Vault private endpoints + DNS, `publicNetworkAccess: Disabled`, no `AllowAzureServices`; ACR Premium + private endpoint (public build endpoint kept for GitHub-hosted `az acr build`, documented caveat) |
| 27 | Key Vault protection and network isolation | Done | RBAC authorization, purge protection, 90-day soft delete; private endpoint + public data-plane disabled in prod; ARM control-plane secret deployment unaffected by firewall; storage static account disables shared-key access |
| 28 | Database backup/HA and log retention | Done | `postgresBackupRetentionDays` prod 35, `postgresGeoRedundantBackup` prod Enabled, `postgresHighAvailabilityMode` prod ZoneRedundant (`Standard_D2ds_v4` GeneralPurpose), `logAnalyticsRetentionDays` prod 90 |
| 29 | Redis durability | Done | Prod/private forces Premium P1; RDB every 60 min (1 snapshot) to dedicated `hgr<suffix>` backup storage; Basic C0 only for disposable non-private dev; private networking forces Premium automatically |
| 30 | API horizontal capacity | Done | Prod `apiMinReplicas=2`, max 10; HTTP concurrency scale rule 100; workers fixed at 1 replica (single-instance invariants) |
| 31 | Azure Monitor alerting | Done (rules) / Action group optional | RestartCount alerts for API + both workers; API `Requests` 5xx alert over 5 min; optional `alert_action_group_id` wires notifications; fine-grained Prometheus/Grafana metrics remain separate responsibility |
| 32 | Self-hosted Compose hardening | Done | `docker-compose.prod.yml` requires `POSTGRES_PASSWORD`, `REDIS_PASSWORD`, `JWT_SECRET`, `GATE_DEVICE_KEY`, `METRICS_TOKEN`; worker/leave-worker `/health` checks; nginx `/metrics` restricted to loopback/private ranges |
| 33 | CI test gate + deploy safety | Done | `validate` job (Postgres 16 + Redis 7) blocks deploy; secret presence/length/placeholder checks; Bicep build; migration-before-workloads; API health + `/metrics` 401/200 smoke checks; static smoke checks; optional opt-in k6 SOS smoke (`run_sos_smoke=false` default) |

---

## QR gate-pass readiness and measured targets

Contract, threat model, rollout gates, and client behaviour are in
`docs/QR_GATE_PASS.md`. The rotating QR system is implemented across backend,
warden app, student app, and warden dashboard; legacy static gate routes return
`410 qr_verification_required`. Local test evidence:

| Target | Local measured result | Field status |
| --- | --- | --- |
| Zero invalid/replayed/expired accepts in tests | Passed: `gate-pass` + `gate-edge` cover replay/forgery/expiry/transition/device/campus edges; `gate-accuracy` measured **0/13 unauthorized accepted** | Field not measured |
| Field unauthorized accepts `<0.01%` (target zero) | N/A locally | **Pending shadow pilot** (`docs/QR_GATE_PASS.md` §7) |
| Legitimate first-scan success `>=99%` | **60/60 = 100%** in-process first-scan simulation | Field not measured |
| Completion with fallback `>=99.9%` | **20/20 = 100%** offline manual-override fallback including idempotent replay (5728 ms total) | Field/outage drain not measured |
| p95 verify API `<=300ms` | **129.9 ms** (min 102.2 ms, max 163.4 ms, n=60, 0 5xx) in-process | Azure/field latency not measured |
| Availability `>=99.9%` | N/A locally | Not measured; requires deployed pilot + monitoring |
| Shadow pilot before QR-only enforcement | Implemented workflow/docs only | **Required before enforcement** |

Client tests: warden `flutter test` covers the serialized/merged offline
override queue and transient vs permanent error classification; student
`flutter test` covers monotonic TTL countdown from server fields without device
clock comparisons; parent `flutter test` covers boot with no secure-storage
token. Dashboard offline queue logic is typechecked/built but has no automated
test framework.

---

## Security audit hardening (2026-12-30)

| Area | Change | Evidence |
| --- | --- | --- |
| Leave authorization and input validation | `GET /leaves/:id` is student/warden only (parents use the consented snapshot); create validates `reason`, `destination`, and bounded `emergencyContact`; cancel/review use conditional `updateMany` so concurrent transitions return `409`; SOS is limited to `APPROVED`/`DEPARTED`/`OVERDUE`, validates paired finite coordinates/accuracy, and uses `sosLimiter`; leave/parent pagination caps `page` at 10,000 so offsets cannot overflow or scan unboundedly | `leaves.test.ts` (32 tests), `parent-access.test.ts` |
| Parent realtime isolation | PARENT sockets join only `parent:<id>`; `notifyGuardians` re-reads ACTIVE links per event and emits to currently linked guardian rooms, so revoking a link stops delivery immediately without reconnect | `parent-access.test.ts` (revoked-link socket test) |
| Mobile credential and transport hardening | Student/parent JWTs moved from SharedPreferences to Android Keystore-backed `flutter_secure_storage`; release Android network security config blocks cleartext and release builds require an `https://` `API_BASE_URL`; debug-only overlay permits local `http`; Android backup disabled; `minSdk = 24` for secure storage | `flutter analyze` + `flutter test` (all 3 apps) |
| Dashboard identifier entropy | `newClientEventId()` uses `crypto.randomUUID()` / `crypto.getRandomValues()` instead of `Math.random()` | dashboard build/typecheck |
| Dependency hardening | Dashboard: `firebase` 13.5.1, `postcss` 8.5.35, `vite` 6.4.6 plus lockfile audit fix, `npm audit` = **0**; backend: `bullmq` 6.9.10, `firebase-admin` 14.7.0, `npm audit --omit=dev` = **0 high/critical, 6 moderate** transitive | `npm audit`, `npm ls` |
| Residual dashboard storage risk | Dashboard JWT, enrolled gate-device secret, and offline override queue remain in `localStorage` (XSS-reachable; device secret is needed for WebCrypto HMAC). Hardening requires HttpOnly session cookies and/or non-extractable WebCrypto key storage. | Documented residual risk |

Full `npm audit` in `backend/` additionally reports dev-only advisories in the
Vitest 3 / `tinypool` toolchain (2 critical, 3 extra moderate). Dev
dependencies are pruned from the production Docker image; fixing these requires
the Vitest 5 breaking upgrade.

---

## External / residual items

These are not repository blockers, but must be handled before a real production
launch:

| Item | Status | Notes |
| --- | --- | --- |
| Azure subscription + credentials | Open | Cannot provision from this workspace; run bootstrap + workflow |
| Twilio credentials | Open | Required by production guard; supply as GitHub environment secrets |
| Release-signed APKs | Code done / secrets open | Build enforces release signing from env secrets; requires private keystore secrets in GitHub |
| Custom domain + WAF | Open | Optional; add Front Door/CDN and pass `extra_cors_origins` |
| 6 moderate npm advisories | Open | Transitive via `firebase-admin`; no high/critical in production deps; track upstream. Full dev audit also flags Vitest 3 `tinypool` (critical, dev-only; production image prunes dev deps; fix needs Vitest 5 major) |
| Dashboard browser storage | Residual risk | JWT, gate-device secret, and override queue are in `localStorage`; requires HttpOnly cookie session and/or non-extractable key storage to remove XSS exposure |
| QR physical-device camera + field shadow pilot | Open | No physical device/camera or field environment here; shadow pilot must meet all targets before enforcement |
| Dashboard offline queue automated tests | Open | No test framework in dashboard; logic is build/typechecked only; equivalent queue unit-tested in Flutter |
| ACR public build endpoint | Caveat | Kept enabled for GitHub-hosted `az acr build`; use dedicated build agents/firewall before stricter isolation |
| Alert notifications | Configurable | Restart + 5xx alert rules exist; notifications require passing an existing action group ID. Additional health/queue/escalation/latency signals remain Prometheus/Grafana or future Azure Monitor rules |
| k6 SOS smoke in deploy | Opt-in | `run_sos_smoke` defaults to `false`; enabling sets `ALLOW_LOADTEST_CLEANUP=true` and requires seeded `loadtest_student_*` accounts (demo/staging only) |
| Redis P1 cost | Accepted tradeoff | Premium is required for private networking and RDB persistence; consider Azure Managed Redis if classic P1 is too costly/unavailable |
| Key Vault/Redis RDB live restore drill | Open | Backups/persistence configured; live restore exercises require Azure |
| Live Azure deployment | Open | Template builds and workflow validates, but no `az`/`azd` deployment was run here |

---

## Verification performed (2026-12-30)

```text
bicep build infra/core.bicep                     -> exit 0 (0 warnings)
bicep build infra/apps.bicep                     -> exit 0 (0 warnings)
workflow YAML parse (PyYAML)                     -> OK (deploy-azure, frontends, test, warden-app)
scripts/azure/bootstrap.ps1 PowerShell parse     -> OK
scripts/azure/upload-static.sh bash -n           -> OK
docker compose -f docker-compose.prod.yml config -> passes with required secrets; fails when missing
backend npm test                                 -> 19 test files passed, 1 skipped; 207 tests passed, 1 skipped
backend npm run build                            -> pass (tsc)
backend npm ci --dry-run                         -> lockfile in sync
backend npm audit --omit=dev                     -> 0 critical, 0 high, 6 moderate
QR gate-accuracy (in full backend run)           -> legitimate 60/60 (100%), verify p95 129.9 ms
                                                    (min 102.2, max 163.4, n=60, 5xx=0);
                                                    unauthorized 0/13 accepted; offline fallback
                                                    20/20 (100%) in 5728 ms
warden_app flutter analyze                       -> No issues found
warden_app flutter test                          -> 23 passed
student_app flutter analyze                      -> No issues found
student_app flutter test                         -> 3 passed
parent_app flutter analyze                       -> No issues found
parent_app flutter test                          -> 1 passed
warden-dashboard npm run build                   -> pass (existing >500 kB chunk warning only)
warden-dashboard npm audit                       -> 0 vulnerabilities
secret scan (backend/scripts/secret-scan-check)  -> 94 files scanned, 0 hits (CLEAN)
git diff --check                                 -> clean
```

Backend tests ran locally on Node v24.18.0 / Windows with Vitest `pool: 'forks'`
against PostgreSQL 16 and Redis 7 Docker test services. Earlier targeted QR
suites were run repeatedly with stable results; the final full suite above
re-exercises the QR, hardening, health, and startup-guard tests.

> Re-run the commands after pulling changes. CI mirrors the backend/frontend
> suites, and the Azure deploy workflow repeats its test gate plus Bicep build
> before touching Azure. No Azure API calls, deployments, or live field
> measurements were performed in this environment.

### Reproduce locally

```bash
# Backend
cd backend
npm run test:db:up
npm test
npm run build
npm run test:db:down

# Clients
cd ../warden_app && flutter pub get && flutter analyze && flutter test
cd ../student_app && flutter pub get && flutter analyze && flutter test
cd ../parent_app && flutter pub get && flutter analyze && flutter test
cd ../warden-dashboard && npm ci && npm run build && npm audit

# Infrastructure / config
bicep build infra/core.bicep --stdout > /dev/null
bicep build infra/apps.bicep --stdout > /dev/null
docker compose -f docker-compose.prod.yml config --quiet
```

---

## Definition of "Azure-ready"

- [x] One command/one workflow provisions all Azure resources.
- [x] Images are built in Azure and pulled by managed identity.
- [x] Secrets never live in the repository or workflow YAML.
- [x] Database migrations run before new workloads.
- [x] Health/readiness probes match the application endpoints.
- [x] Static frontends and APKs are published with correct MIME types.
- [x] Rollback and operations are documented.
- [x] A production startup guard prevents placeholder secrets from booting.
- [x] Production defaults enable private networking, HA/backups, Redis persistence, API min 2 replicas, and least-privilege secrets.
- [ ] First live Azure deployment executed (requires subscription credentials).
- [ ] QR shadow pilot completed with zero unauthorized accepts and staff sign-off before enforcement.
