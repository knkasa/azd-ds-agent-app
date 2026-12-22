# Local validation results

[日本語・現行の検証範囲と受け入れ条件](validation-results.md) | English Dated Records

## How to read these records

These are dated records for particular implementations and environments, not a
certification of the current checkout. For the current app-local Planner/Writer
contract and offline checks, see [API verification](api-verification.md#current-option-2-implementation-contract).
The [CU decision and integration record](content-understanding-decision-2026-11-06.md)
separates combined offline validation from pre-integration live ingestion,
answer-quality comparisons, and local PDF acceptance. Those live comparisons
reported remaining answer errors; they do not validate the new Planner/Writer.

The reviewed records do not confirm successful deployment or end-to-end live
acceptance of the current Planner/Writer with the shared CU model deployment.
Model/version compatibility, managed-identity requests and authenticated public
Q&A/PDF acceptance require separate verification. Offline tests and historical
cloud successes cannot substitute for those checks. Entries below retain their
original dates and scope; superseded behavior is not a current setup instruction.

Main `d498866` adds separately authenticated diagnostics, Blob-backed scheduled
20-error summaries, successful `chat_completed` logging and generic 500
`internal_error` handling. These features need their own live acceptance: credentials,
MI workspace/container access, paging, lease/retry/retention and background costs.
No live dashboard deployment or analysis is certified here. The current workflow
still has only the two retry inputs, not a test-target selector. See current
[acceptance criteria](validation-results.md#診断と管理者認証) and
[diagnostics operations](operations.en.md#diagnostics-dashboard).

## Main Integration Review (2026-11-10, Local Only)

Fast-forwarded the working branch from `48567c2` to main `d498866`, including PRs
#19 (diagnostics), #21 (completion logging) and #20 (generic internal errors).
Preserved existing tracked/untracked edits in a retained backup and resolved
only the workflow/basic-auth documentation conflicts. Japanese remains the
default, with `.en.md` counterparts. Existing PDF-preview configuration/script/test
content was verified against the backup. No new commit or push.

- Backend: **1,851 tests passed**, including dashboard, async workflow, guardrail,
  API and observability. Ruff lint passed.
- Frontend: **375 tests and three launcher tests passed**; TypeScript/Vite build passed.
- Script/offline configuration/OIDC/retry checks and local Bicep compilation passed.
  Separate infrastructure contracts: **32 passed**. Dependency compatibility passed.
- **The standard validation gate is not fully green**: Ruff formatting rejects
  the preexisting multiline assertion in [test_api.py](../apps/backend/tests/test_api.py#L526).
  One file would be reformatted; 46 are already formatted. The imported source/tests
  remain identical to main; this documentation-only follow-up does not alter them.

Initial execution could not discover Node/npm and lacked the newly pinned
`bcrypt==5.0.0`. Retried with a process-local Node PATH and that pinned package
installed in the existing virtual environment, without changing dependency files
or machine settings. Documented that `LOG_LEVEL=DEBUG` is not read by the current
fixed-INFO logger. No Azure authentication, deployment, ingestion, inference,
dashboard access or deletion ran. Live diagnostic acceptance remains outstanding.

## GitHub OIDC assertion renewal and same-target recovery (2026-11-02, local only)

Traced the failed `Check PDF blob access/existence` operation to Azure CLI's
Storage login credential, not azd or a transient Storage response. The reported
assertion expired at **02:16:59 UTC** before the **02:27:17 UTC** token request.
The initial Azure login retains a static assertion; the independently authenticated
azd GitHub provider uses a renewable callback. A new Storage-audience access-token
request can therefore fail while provisioning/previous ARM tokens still work.

The opt-in workflow helper now checks renewal at every wrapped Azure CLI operation,
fetches fresh assertions and privately reauthenticates when due, with one bounded
assertion-expiry recovery. Storage propagation retry limits are unchanged, terminal
authentication failures fail fast, and health polling preserves their exception
marker. Resolved-artifact retry inputs retain the original deployment identity;
producer checks and strict file/schema selection fail closed without new names.

- Full PowerShell 7 static/offline validator passed: existing **1,249 offline
  assertions**, setup **41 scenarios / 248 assertions**, configuration/mocked
  orchestration **556 scenarios / 10,821 assertions**, and frontend authentication
  **21 cases / 1,352 assertions**. Native wrapper, PowerShell/JSON syntax, required
  file and environment/ARM mapping checks passed.
- New OIDC suite: **150 cases / 3,716 assertions / 0 failures**. Synthetic clock,
  HTTP, processes and logs cover a 15-minute provisioning gap, renewal cadence,
  malformed/short-lived assertions, one forced recovery, terminal authentication,
  health exception propagation, redaction and unchanged upload preconditions.
- New workflow suite: **82 cases / 215 assertions**, parsing all **7** embedded
  PowerShell blocks and exercising actual validation/selection logic with mocked
  boundaries. Tests include completed failed producers, wrong repository/ref/event/
  workflow/attempt, missing or ambiguous files, invalid resolved flags, legacy/new
  naming and no fallback. Neither new suite performs network, external process,
  waits or file writes.
- Checksum-verified temporary **actionlint 1.7.7** passed; local Bicep YAML parsing
  passed (**13 steps**). All **6** action references use full commit SHAs; the new
  download-action pin matches the official **v4.3.0** tag. Temporary tooling was
  removed. Editor diagnostics, Git whitespace checks and focused read-only review
  passed without material findings.

Official sources for locally inspected Azure CLI **2.88.0** and pinned azd
**1.37.2** support the credential-lifecycle analysis; this does not establish the
failing hosted runner's CLI version. No Azure authentication, credential-cache
inspection, provider registration, provisioning, upload, indexing, image build,
deployment or deletion ran. Application/runtime tests were not rerun because the
application and infrastructure are unchanged. Live runner renewal and cross-run
artifact recovery remain unverified. See [authentication and recovery guidance](../.github/workflows/README.en.md).

## User-supplied deployment credentials (2026-10-30, local only)

Added paired `-Username`/`-Password` parameters. Input validation and one-time
stdin-only bcrypt hashing precede configuration/cloud operations; plaintext bound
parameters are then removed. Explicit CLI credentials take precedence over a
process credential hash, then stored frontend credentials. Automatic password
generation/display was removed. Shell-history/process-list exposure of plaintext
CLI arguments remains an external boundary; masked manual initialization is kept.
This supersedes the generation/display behavior recorded below.

- Repository static validator passed, including **512 configuration/mocked
  orchestration scenarios / 10,069 assertions**, **1,352 frontend-auth assertions /
  21 cases**, existing **1,249** offline assertions and setup **41 scenarios /
  248 assertions**.
- Real local Node/bcrypt integration passed **710 assertions / 20 cases**
  (**2,062 frontend-auth assertions / 41 cases total**), checking JS/PowerShell
  input boundaries, supplied credentials, manual prompts and private child errors.
- Focused frontend runtime tests: **37 passed**, plus **3 launcher tests**.
- Editor diagnostics and whitespace checks passed. No credential values/hashes
  were printed or persisted by tests. No Azure operations or deployment ran.

## Automatic local credential display by default (2026-10-30, local only)

Removed the credential-display switch. New local deployments now generate and
display their username/password once automatically. Supplied and stored credentials
remain unchanged and undisplayed; CI still refuses generation and requires supplied
or stored credentials. Retry metadata, secure bootstrap retention and hashing are
unchanged. This supersedes the opt-in display behavior recorded below.

- Repository static/offline validator passed, including **458 configuration
  scenarios / 4,739 assertions**, **1,413 frontend-auth assertions / 13 cases**,
  the existing **1,249** offline assertions and setup **41 scenarios / 248 assertions**.
- Local Node/bcrypt integration passed **70 assertions / 2 cases** (**1,483** total
  frontend-auth assertions), including suppressed hostile-child diagnostics.
- Editor diagnostics and Git whitespace checks passed. No test credentials or
  hashes were printed; no Azure operations or deployment ran.

## Automatic local frontend credentials (2026-10-30, local only)

New local deployments can generate credentials with explicit
`-ShowGeneratedCredentials` consent. Existing/caller credentials are reused, CI
display/generation is refused, and the same selected hash is passed to provision
and deploy. Bootstrap retains the ACA Secret without injecting it into the
quickstart container. Non-secret resolved-file metadata prevents regeneration on
retries even after failures before local environment creation.

- Configuration/mocked orchestration: **465 scenarios / 4,968 assertions**,
  including one-time generation/display, CI refusal, unchanged caller/reused
  credentials, same-hash provision/deploy, bootstrap reuse, and early-failure
  resolved retries with no replacement credentials.
- Frontend-auth helper suite: **1,663 assertions / 13 cases**, with 128 real
  CSPRNG samples, CI markers, fail-closed reuse, no leaked diagnostics, exact
  process-environment restoration and preserved manual initialization.
- Local Node/hash integration: **70 assertions / 2 cases**, exercising real
  bcrypt cost-12 verification through stdin and hostile/missing-dependency child
  failures. Test output contained no plaintext credentials or hashes.
- Focused frontend runtime suite: **37 tests** and **3 launcher tests** passed.
- Infrastructure contracts: **29 passed**, including secure bootstrap retention
  in root and standalone deployments, unchanged internal bootstrap ingress and
  no credential injection into bootstrap container environment.
- Repository static validator, existing **1,249** offline assertions, setup
  **41 scenarios / 248 assertions**, editor diagnostics and whitespace checks passed.

Installed existing locked frontend dependencies locally with lifecycle scripts
disabled for Node integration checks. No Azure operations, provider registration,
resource provisioning, image builds, uploads, indexing or deployment ran. No
rotation feature, workflow, secret artifact or network redesign was added.

## Noninteractive configuration deployment (2026-10-30, local only)

Added optional `-ConfigFile` loading, generated deployment identity, ignored retry
files, exact model/version catalog checking, merged RG tags and caller-established
service-principal authentication support. Existing interactive deployment remains.

- Configuration suite: **430 scenarios / 2,774 assertions**, covering strict JSON,
  CLI precedence, shared suffixes, secret-free resolved files, fresh-runner retries,
  runtime-setting preservation, model/SKU rejection, principal types and fail-closed
  orchestration. The orchestration body runs only in a command-restricted sandbox
  with every cloud/native boundary mocked.
- Existing script offline suite: **1,249 assertions**. Deployment dependency setup:
  **41 scenarios / 248 assertions**. Native wrapper regressions passed.
- Repository static validator, including PowerShell/JSON and mapping checks, passed.
- Infrastructure: **28 contracts passed**, including local Bicep/template parameter
  compilation, tag continuity/preservation and service-principal operator roles.
- Editor diagnostics, Git whitespace and resolved-directory ignore checks passed.

No Azure authentication, provider registration, provisioning, upload, indexing,
image build, deployment or deletion was performed. No workflow was installed.
Live model availability/quota and GitHub Actions authentication are **not verified**.
Application test suites were not rerun because runtime application code is unchanged.

## Approved frontend IP restriction removal rollout (2026-10-29)

After explicit approval, deployed **frontend only** to
`aspire-ragtemplate-sandbox` / `rg-aspire-ragtemplate-sandbox` using
`Invoke-AppDeploy -Service frontend` with the existing authentication secret.

- Frontend latest/ready revision **0000008** is active, **Healthy / Provisioned /
  Running**, image tag `azd-deploy-1793240523`. The public frontend URL is unchanged.
- Live ingress now has **zero IP rules**, external ingress remains enabled, and
  insecure HTTP remains disabled. The Basic Secret reference is retained; an
  in-process comparison confirmed that the credential hash itself is unchanged.
  Neither the credential nor its comparison digest was printed or persisted.
- Pre-rollout rules were `operator` Allow `175.107.152.201/32` and
  `operator-extra-1` Allow `167.103.14.196/32`. These are the observed rollback
  baseline, not the older historical ranges listed below. Restoring restrictions
  requires explicit application-level ingress changes, not just revision rollback.
- Backend remains ready revision **0000010**. Its image, ingress, runtime container
  settings and scale configuration match the pre-rollout snapshot. Storage network
  policy, private-Blob/shared-key safeguards and TLS settings also match the snapshot.
- External HTTPS verification passed **13 authentication rejection checks**:
  anonymous app/API/categories/chat/assets/PDF worker/non-exact health and PDF
  GET/HEAD/Range, plus wrong-fixture credentials for root and PDF HEAD/Range, all
  returned **401** with the expected Basic challenge. Exact `/health` returned
  **200 `ok`** on an isolated retry after the first verification attempt reported
  an exception. No production password or Authorization header was printed.

No root provision, backend deployment, Storage mutation, document upload,
reindexing, model changes, credential rotation, resource deletion, commit or push
was performed. Positive authenticated chat/PDF rendering and Range 206 were not
tested. This terminal's public egress was not discovered, so access from outside
the former permitted ranges is not independently attested. Persistence through a
second live deployment is not tested; root/service infrastructure contracts pass.
See [rollout and rollback](operations.en.md#frontend-ip-restriction-removal).

## Frontend IP restriction removal (2026-10-29, local only)

Root and frontend-only templates now explicitly clear ingress IP rules while
preserving HTTPS, the required Basic authentication Secret, and internal backend
ingress. Bootstrap frontend images are internal-only; the provisioned URL is the
eventual public app hostname, not the bootstrap internal FQDN.
`ADDITIONAL_FRONTEND_IP_CIDRS` is no longer consumed. The legacy
`ALLOWED_FRONTEND_IP_CIDR` input is Storage-only: optional in identity mode and
required in restricted mode. Existing supplied Storage rules, `/31` expansion,
private containers, disabled shared keys and RBAC are retained.

Local checks passed:

- Infrastructure contracts: **23 tests**, including root/service parameter
  compilation without frontend CIDRs, empty ingress rules, authentication wiring,
  internal bootstrap and Storage-only CIDR handling.
- Script offline suite: **1,249 assertions**. Deployment setup: **41 scenarios,
  248 assertions**. Native wrapper and masked diagnostic regressions passed.
- Frontend: **322 Vitest tests**, **3 launcher tests**, TypeScript/build passed.
- Backend: **421 pytest tests**, Ruff lint and format checks passed.
- PowerShell/JSON syntax, configuration mappings and Bicep compilation passed.

No Azure deployment, ingress-rule mutation, credential rotation, document upload,
indexing, resource deletion, commit or push was performed. Live rule removal,
outside-network access, authenticated chat/PDF HEAD/Range acceptance and
redeployment persistence remain unverified. Follow the explicitly approved
[frontend rollout and rollback procedure](operations.en.md#frontend-ip-restriction-removal).
The cloud rollout entries below are historical and do not imply this change is live.

## Approved cleanup deployment and VNet deletion (2026-10-28)

After explicit approval, rebuilt/deployed the backend only with `Invoke-AppDeploy
-Service backend` and deleted the unused migration VNet. The current backend
suite passed **421 tests** immediately before deployment.

- Backend latest/ready revision **0000010** is active, **Healthy / Provisioned**;
  post-deletion running state was **Running**. Image:
  `acrddghynjsinzhm.azurecr.io/pdf-rag-template/backend-aspire-ragtemplate-sandbox:azd-deploy-1793157237`.
  Hybrid retrieval, semantic ranking, PDF preview, index `pdf-rag-pages` and
  internal-only ingress remain configured; no Agent-name runtime variable exists.
- Frontend remains revision **0000007**, **Healthy / Provisioned**, unchanged image
  tag `azd-deploy-1793100951` and URL. Verified Basic authentication Secret reference
  and both approved frontend ranges `175.107.152.201/32`, `175.107.152.215/32`.
  Both apps retain min/max replicas **0/2**; frontend was **ScaledToZero**.
- Deleted only **vnet-ddghynjsinzhm** in **rg-aspire-ragtemplate-sandbox**.
  Immediately before deletion, verified exact target and ownership tags, one
  unused `container-apps` subnet, no peerings or subnet attachment/reference
  collections, no ACA environment reference, and no link from the subscription's
  five private DNS zones. Deletion completed; final inventory has **11 resources**
  and no migration VNet/apps/environment.
- Existing app pair, shared Foundry/Search/Storage/ACR/identities/Log Analytics
  remain. Storage authentication/network safeguards passed the deployed check:
  `identity` mode, no subnet rules, anonymous Blob and shared-key access disabled.
  No root provisioning, frontend deployment, document upload, indexing,
  model/quota change, Azure Agent deletion or old-index deletion was performed.
- External `/health`, `/` and `/api/categories` returned **403**, text/plain,
  without a Basic challenge from this execution environment. Origin/cause remains
  unestablished. Container-local verification could not execute because the exec
  WebSocket handshake returned **404**. No actual model call or PDF check ran;
  authenticated chat/PDF acceptance remains **unverified**. No network, TLS or
  scaling workaround was applied. ARM health is not end-to-end acceptance.

## VNet and legacy citation cleanup (2026-10-28)

Removed parallel VNet environment/app/subnet definitions, slot parameters and
migration/cutover/rollback helpers. Retained deterministic app names, image
recovery, saved-target validation, RBAC ordering, frontend Basic authentication
and IP restrictions. App-only deployment is now `Invoke-AppDeploy`; pre-provision
image synchronization is `Sync-AppImageSettings`.

Removed legacy Agent annotation/tool parsing and metadata re-resolution, their
dedicated tests and the unused lookup-limit setting. Shared URL/ID validation,
bounded Search transport, PDF transfer timeouts and private PDF delivery remain.

- Backend: **421 tests passed**, including **13 deployment setup regressions**.
- Python: Ruff lint passed; **28 files** passed the formatting check.
- Infrastructure: **22 contracts passed**, including one non-VNet environment,
  one app pair, unchanged identities, deployment ordering and service parameters.
- PowerShell: **1,238 offline assertions passed**, including successful/failed
  app-only image synchronization, rejection of mismatched deployment targets and
  frontend-only authentication-secret recovery/restoration.

At this local validation stage, no Azure deployment, inference, upload, indexing
or resource deletion had been performed. The subsequently approved deployment and
scoped deletion are recorded above; earlier rollout results below are historical.

## Approved hybrid-only backend rollout (2026-10-28)

After operator approval, deployed only the backend with `Invoke-AppSlotDeploy`.
No root provision, frontend deploy, document upload, indexer execution, model/quota
change or Azure Agent deletion was performed.

- Backend revision **0000009** is latest-ready, active, **Healthy / Provisioned**.
  Image: `acrddghynjsinzhm.azurecr.io/pdf-rag-template/backend-aspire-ragtemplate-sandbox:azd-deploy-1793153020`.
- Confirmed `SEARCH_QUERY_MODE=hybrid`, semantic ranking and PDF preview enabled,
  index `pdf-rag-pages`, internal ingress, and no `AZURE_AI_AGENT_NAME` runtime variable.
- Frontend remains revision **0000007**, image tag `azd-deploy-1793100951`.
  Approved `.201/32` and `.215/32` ingress rules are unchanged. The frontend URL
  and existing authentication configuration were not redeployed.
- Latest local backend suite passed **558 tests** before building the image.
- External `/health` and anonymous `/api/categories` returned **403** from this
  execution environment, including on short direct checks. The standard health
  gate timed out. The response origin/cause was not established; neither Basic
  authentication nor authenticated chat/PDF acceptance was verified by those calls.
- A container-local HTTP check could not run because no backend replica was
  present. ARM confirms **ScaledToZero**, min replicas **0**, max **2**; no scale
  or network-policy workaround was applied. Healthy deployment status does not
  replace an authenticated end-to-end test from an allowed network.

See [remaining configuration choices](architecture.en.md#remaining-configuration-choices)
for other switches and legacy code identified during this rollout. No additional
mode cleanup was included in this deployment.

## Hybrid-only retrieval cleanup (2026-10-28)

The runtime now supports only hybrid keyword/vector retrieval, with semantic
ranking enabled by default. Standalone keyword/vector and native Agent modes are
rejected. Removed the Agent configuration and Agent-specific diagnostic CLIs,
their dedicated tests, and the deployment-time Agent reconciliation step. Updated
API, SDK wire-serialization and synthetic PDF tests to exercise direct retrieval.

- Backend: **558 tests passed**, including **13 deployment setup regressions**.
- Python: Ruff lint passed and **28 files** passed the formatting check.
- Infrastructure: all **24 contracts passed**, including root/service hybrid-only
  allowed values and removal of the Agent-name environment variable.
- PowerShell: **1,305 offline assertions passed**. No actual provider registration,
  deployment or Azure mutation occurs in that mocked suite.
- Editor diagnostics reported no errors; `git diff --check` passed.

No Azure deployment, inference, document upload, indexing, Agent deletion or
resource change was performed. Previous cloud acceptance records below remain
historical; they do not prove this cleanup has been deployed. Existing private
deployment JSON files must drop `agentName`; non-hybrid mode values must change
to `hybrid` before rollout.

## Shared Basic authentication implementation (2026-10-27)

Implementation checks and the approved frontend-only deployment passed.
Credentials were entered through masked terminal prompts and hashed locally;
neither plaintext nor the hash was printed. The process hash was cleared after
deployment. The operator confirmed correct-password browser access after rollout.

- Frontend revision **0000006** is ready, using image
  `acrddghynjsinzhm.azurecr.io/pdf-rag-template/frontend-aspire-ragtemplate-sandbox:azd-deploy-1793099165`
  and the ACA Secret reference `frontend-basic-auth`.
- Backend revision **0000008** and its image are unchanged; ingress remains internal.
  Both approved frontend rules, `175.107.152.201/32` and `175.107.152.215/32`, remain.
- Live exact `/health` returned **200** `ok`; anonymous SPA, API, asset, PDF-shaped
  routes and non-exact health paths returned **401** with the Basic challenge.
  Fixed incorrect credentials also returned **401** for PDF-shaped GET, HEAD and
  Range GET. These negative route checks do not prove a real document was loaded.
- Correct-password browser access was confirmed by the operator. Separate live
  chat/PDF regression results were not reported; the real-Nginx fixture checks
  below do not replace those production functional checks.

- Frontend: **322 tests** plus three launcher checks, TypeScript checking and
  production build passed. Credential generation, strict startup validation and
  the authentication boundary are covered.
- Infrastructure: all **24 contracts** passed, including secure parameters,
  ACA Secret references and forwarding through root/service deployments.
- PowerShell: **1,310 offline assertions** passed, including secret restoration,
  failure cleanup and rejection of anonymous 200 as a protected healthy release.
  The masked-input-to-Node-stdin path also passed with non-production fixtures.
- Deployment setup: all **13 regression tests** passed. Editor diagnostics and
  `git diff --check` reported no errors.
- ACR run **ceb**, `--target auth-test --no-push`, passed against actual Alpine
  Nginx: missing credentials fail startup; bcrypt `$2b$`/`$2y$` verification,
  mode/ownership, anonymous and wrong-password 401, correct-password HTML/assets,
  exact health exception, stripped upstream Authorization, chat/categories and
  PDF HEAD/Range **206** all passed. Upstream TLS verification stayed enabled.
  Only fixed test credentials and a synthetic PDF were used; no application
  image was pushed or production app updated by that run.

See [credential entry, deployment and rotation](basic-auth.en.md) for ongoing operation.

## Approved live PDF page-index migration (2026-10-27)

After explicit approval, a separate `pdf-rag-pages` index and its own data source,
Layout/embedding skillset and unscheduled indexer were created. The indexer
successfully reprocessed all four existing PDFs with zero failed items or errors.

- **139 physical PDF pages = 139 search records**: guideline 40, employment rules
  94, AI-OCR release 2, digital-buddy release 3. Duplicate document/page pairs and
  missing old pages are both zero. Every old chunk's text is contained in the
  corresponding new page text. The longest guideline page is 2,024 characters,
  proving the former 2,000-character boundary is no longer applied.
- The old `pdf-rag` index with 140 records and its pipeline remain for rollback.
  Existing Blob data, legacy category metadata and security settings were retained.
- Agent `pdf-rag` version **3** references the new index; version 2 remains.
  Backend revision **0000008** is ready with the same image, hybrid search and PDF
  preview enabled. Its `AZURE_SEARCH_INDEX_NAME` is `pdf-rag-pages`.
- The index name and Agent configuration marker are saved in the local azd
  environment. Root and service templates now preserve the selected index on
  subsequent provisioning/deployment instead of reverting to a fixed name.
- Live frontend health and backend categories returned **200**. PDF HEAD through
  a new page record returned **200 application/pdf**, with `Accept-Ranges: bytes`.
- Answer acceptance remains **blocked by the existing Azure OpenAI rate limit**:
  the categorized guideline question reached `grounded_generation` but returned
  upstream **429 RateLimitError**, translated to public 503. No model, capacity,
  generation budget or retry-policy change was included in this migration.
- Local checks: **24 infrastructure contracts**, **1,276 offline assertions** and
  **13 deployment setup regressions** passed. Bicep compiled successfully.

Layout and embedding were reprocessed and can incur usage charges. No old index,
Blob, app, resource group or shared service was deleted. Previous rollout sections
below describe earlier states and do not supersede this index selection.

## Approved live non-VNet rollout and retirement (2026-10-27)

After explicit approval, incremental infrastructure provisioning and app-only
deployment succeeded on the original sandbox app pair. PDF preview is enabled,
the existing frontend URL was retained, and the original shared services remain.

- Frontend Allow rules include the original `.201/32` and operator-added `.215/32`.
  The additional approved CIDR is persisted in local azd state and forwarded through
  root/service templates. Bicep compilation and **24 infra contracts passed**,
  including additional frontend CIDR persistence.
- Live browser acceptance: three categories, one grounded hybrid/semantic response,
  Markdown, one document card, five finite-score-at-least-2 hit pages, and a valid
  PDF rendered on a nonblank 555x784 canvas. Page 23 to 27 navigation changed the
  canvas with **zero additional PDF GETs**.
- PDF HEAD: **200 application/pdf**. Full PDF: **1,043,604 bytes**, valid `%PDF-`
  signature. Explicit range-206 behavior remains **unverified on this test path**:
  uncached attempts received a Zscaler 403 HTML block page; other attempts returned
  the complete PDF with 200. No range/proxy workaround or weaker app policy was added.
- The approved two VNet apps and their empty VNet environment were deleted. Azure
  removed the managed `ME_...` group automatically; **group exists = false**.
  The original apps/environment and main resource group remain. The standalone
  VNet was outside this deletion scope and remains.
- After retirement, health/categories/PDF HEAD all returned **200**. Storage has
  default Allow, no subnet rules, anonymous Blob access **false**, shared-key access
  **false**. Deployment-target/live-image synchronization succeeded without VNet apps.

No upload, reindex or Agent reconfiguration was performed. The earlier preparation
section below is historical; its pending-retirement/PDF-disabled state is superseded
by this approved rollout. See [operations](operations.en.md#completed-sandbox-rollout-and-retirement-2026-10-27).

## Non-VNet identity-based Storage preparation (2026-10-27)

The standard Storage mode now permits public network connectivity with mandatory
Entra ID/RBAC data access, anonymous Blob access disabled, and shared keys disabled.
The optional firewall mode remains explicit. Existing frontend IP restrictions,
container-scoped reader roles, retrieval and PDF application code are unchanged.

- Bicep compilation and all **23 infrastructure contracts passed**, including
  complete parameter mappings and independent existing Foundry project preservation.
- PowerShell offline suite: **1,273 assertions passed**, including identity and
  restricted-mode validation, unsafe authentication flags, verified non-VNet target
  preparation, live-image retention and no setting writes on failed preflight.
- Deployment setup regressions: **13 passed**. Full application suites were not
  rerun for this infrastructure/operator-only change.
- Existing sandbox application/Foundry inventory was read. Local azd settings were
  prepared for `legacy`, VNet opt-in `false`, Storage mode `identity`, and existing
  Foundry association preservation `true`. Main group and app names/URL were kept.
- Read-only `azd provision --preview` succeeded. VNet apps/environment/network were
  skipped; Storage planned `Deny` to `Allow` and subnet-rule removal. The initial
  Foundry association/default-removal diff was corrected and absent on re-preview.
  Other shared-service/app what-if differences still need review before application.

No Azure provisioning, application deployment, resource deletion, ingestion or paid
inference was executed. `ME_...` still exists. Live non-VNet PDF acceptance and
scoped VNet retirement remain pending; the saved PDF preview flag remains false.
See [the rollout and retirement procedure](operations.en.md#non-vnet-identity-based-storage-and-vnet-retirement).

## Current branch cleanup (2026-10-27)

Ran the complete `scripts/validate.ps1` and the separate infrastructure contract suite.
Backend: **604 passed**, with no deselections; Ruff lint and all 32 format checks passed.
Frontend: **295 passed**, **11 existing skips**, and **3 Node bootstrap tests passed**;
TypeScript/Vite build passed. Offline script tests: **1,222 assertions passed**;
deployment setup sandbox: **41 scenarios / 248 assertions passed**.
All **23 infrastructure contracts**, local Bicep compilation, PowerShell/JSON
contracts and Git whitespace checks passed. The dependency lockfile was synchronized
and `npm ci --dry-run --ignore-scripts --offline` passed.
No deployment, cloud mutation, paid inference, staging, commit or push was performed
by this cleanup. Offline checks do not replace live model/PDF/VNet acceptance.

Historical baseline validation: **2026-10-19** (original audit: **2026-10-16**).
No deployment, document upload, remote image build,
image push, or Azure resource change was performed. Deployment/configuration/teardown
scripts were not executed.

| Check | Result |
| --- | --- |
| Python 3.12.13 backend tests, external sockets blocked | **210 passed**, including 13 deployment-setup regressions |
| Ruff lint / format | Passed; 19 source/test files formatted |
| Deployment-only setup sandbox | **29 scenarios / 171 assertions**, all creation/install/process operations mocked |
| Deployment SDK dependency scope (original audit) | 31 pinned SDK/support packages verified against installed metadata; agent imports with web/test packages blocked |
| React/API/Nginx configuration Vitest suite | **150 passed** |
| Windows Vitest bootstrap regressions | **3 passed**; uppercase and lowercase drive paths verified |
| TypeScript / Vite production build | Passed |
| Bicep compilation | Passed with 22 parameters and 21 outputs |
| Infrastructure contract suite | **16 passed**, including service revision parameter compilation |
| PowerShell parsing | **17 files**, zero syntax errors |
| PowerShell 7.6.7 static/offline validator | Passed; **227 offline assertions**, native wrapper checks, and the deployment-setup sandbox |
| Focused isolated PowerShell checks | Native success/failure exit codes, empty argument binding, CIDR normalization and public-egress checks passed |
| Authored JSON parsing | **5 files** passed |
| Git whitespace check | Passed |
| Pre-push credential-pattern scan | No matches; local environments, dependencies, build output and private configuration excluded from Git |

Safe validation caught and corrected Windows native exit-code scoping, empty azd
image arguments, standalone Bicep argument syntax, missing image-state recovery,
first-run environment enumeration, split `/31` Storage rules, the API error envelope,
citation host wiring, and a Windows drive-letter module-identity problem in Vitest.

The deployment-only setup checks also verify Python 3.14 refusal even with Python
optimization enabled, no replacement of existing environments, root-only package
installation, and clear failures for incomplete environments or missing pip.
These checks do not execute the real setup or create environments/install packages.

The PowerShell 7 pre-push checks also caught a null AST trap collection accessed with
`.Count` under strict mode. The test helper now checks the collection directly and
explicitly enables strict mode; the complete static/offline validator passes.

## Japanese UI and layout checks (2026-10-26)

The final branch cleanup ran `scripts/validate.ps1` using root Python **3.12.10**.
The earlier results above are historical, not current test counts.

| Check | Result |
| --- | --- |
| Backend pytest, external sockets blocked | **546 passed** |
| Frontend Vitest | **277 passed**, **11 existing environment-dependent skips** |
| Node bootstrap regressions | **3 passed** |
| TypeScript / Vite production build | Passed |
| PowerShell/JSON syntax and configuration contracts | Passed |
| Offline script tests | **1,122 assertions passed** |
| Deployment setup sandbox | **41 scenarios / 248 assertions passed** |
| Bicep compilation | Passed |
| Backend Ruff lint / format | Passed; all 29 Python files formatted |

The combined validator passed. The existing [logging test](../apps/backend/tests/test_logging_config.py)
needed quote/end-of-file formatting only; no logging behavior or assertions changed.

UI tests cover initial-only notices, hidden request IDs, loading/cancellation,
inline citation positions, source-URL suppression, and the 4,000-character/IME guards.
Synthetic browser checks passed at 1440x1000, 1366x650, 1024x500, 390x844, and
320x700, including the fixed composer, notice reset, inline citations, URL/ID
suppression, and no horizontal overflow. These are not a complete live Japanese-PDF sign-off.
The agent instructions changed, but their Azure application and actual grounded
answers were not exercised by this offline cleanup. No cloud deployment, upload,
agent configuration, or paid inference was performed. Search mode and backend
logging remain unchanged; the input-logging notice is display copy only.

The root README defaults to Japanese with an [English version](../README.en.md). Detailed guides
remain in English; translation-only edits to them were reverted.

## Hybrid semantic retrieval checks (2026-10-26)

Branch: `feature/funahashi-hybrid-semantic-retrieval`, based on Japanese localization
commit `f5493ab`. Ran `scripts/validate.ps1` with root Python **3.12.10**, without
Azure operations, paid inference, deployment, upload, agent updates or re-ingestion.

| Check | Result |
| --- | --- |
| Backend pytest, external sockets blocked | **569 passed**, including **23 new retrieval tests** |
| Frontend Vitest / Node bootstrap | **277 passed / 3 passed**, **11 existing environment-dependent skips** |
| TypeScript / Vite build | Passed |
| Backend Ruff lint / format | Passed; all 31 Python files formatted |
| PowerShell/JSON/configuration contracts and wrappers | Passed |
| Offline script / deployment setup tests | **1,122 assertions / 41 scenarios, 248 assertions passed** |
| Local Bicep compilation | Passed |

New tests cover hybrid/semantic query construction, category filters, the inclusive
2.0 boundary, score/configuration overrides, max-score document ranking, deterministic
limits and deduplication, empty evidence without generation, structured citation
references, fifteen selected PDF pages, Japanese document URLs and character offsets,
and bounded authenticated Search transport. Existing agent fixtures explicitly use
legacy `agent` mode; the new default path has independent Search/Responses mocks.

Live vectorization, semantic availability/quota, model structured-output support,
backend identity permissions and actual grounded answer quality remain unverified.
The existing index is chunk-based, not complete-page-based: selected pages use the
best returned chunk for each page within a 50-candidate window. See the
[retrieval design and operator steps](architecture.en.md#hybrid-semantic-document-retrieval).

## Declarative retrieval deployment checks (2026-10-27)

Ran `scripts/validate.ps1` again with root Python **3.12.10** and the separate
`node --test infra/tests/contracts.test.mjs` suite. All checks were local/offline;
no Azure deployment, resource update, role assignment, indexer operation, PDF
upload, authentication change or Git push was performed.

| Check | Result |
| --- | --- |
| Combined offline validator | Passed |
| Backend pytest / Ruff lint and format | **569 passed**; lint/format passed for 31 files |
| Frontend Vitest / Node bootstrap | **277 passed / 3 passed**, **11 existing skips** |
| TypeScript / Vite build | Passed |
| Offline scripts / setup sandbox | **1,122 assertions / 41 scenarios, 248 assertions passed** |
| Local Bicep compilation and editor diagnostics | Passed |
| Infrastructure contracts | **19 passed** after correcting the stale example-region expectation |

Two new infrastructure tests verify settings/defaults and typed overrides through
both the root provisioning and backend service entry points, custom chat deployment
selection, identity forwarding and RBAC dependencies. The exact-role contract now
checks **17 assignments**, including backend Search Index Data Reader at Search
scope and Blob Data Reader at source-container scope. Existing Foundry grants,
ingress restrictions, managed identity wiring and network policies are preserved.

The initial infrastructure run had 18 passes and one failure: the tracked PoC
configuration example uses `location: japaneast` while the existing test expected
`eastus`. The follow-up changed only that test expectation to `japaneast`, leaving
the example and deployed environment unchanged. Rerunning the complete Node
infrastructure suite passed all 19 tests. The combined validator does not run this
separate suite; both were verified independently. No commit was made.

The [reviewed rollout procedure](operations.en.md#hybrid-retrieval-rollout-without-re-ingestion)
documents live-image preservation and the first infrastructure apply before later
app-only deployments. Those commands were not executed. Actual cloud RBAC
propagation, ACA-to-Storage connectivity and the new revision's grounded answers
remain unverified by these offline checks.

## Opt-in VNet migration checks (2026-10-27)

Implemented the parallel VNet slot and local operator helpers, then ran the
separate infrastructure suite and complete offline validator. No cloud deployment,
resource/network/RBAC change, real azd state write, document upload, indexing,
agent update, paid inference, commit or push was performed. The installed azd
help confirmed `provision --preview`; no preview or provision was executed.

| Check | Result |
| --- | --- |
| Infrastructure contracts | **23 passed**, including four VNet/slot contracts |
| Offline scripts | **1,216 assertions passed** with CLI/local-state writes mocked |
| Deployment setup sandbox | **41 scenarios / 248 assertions passed** |
| Backend pytest / Ruff lint and format | **569 passed**; lint/format passed for 31 files |
| Frontend Vitest / Node bootstrap | **277 passed / 3 passed**, **11 existing skips** |
| TypeScript / Vite production build | Passed |
| PowerShell/JSON/configuration contracts and local Bicep compilation | Passed |
| Editor diagnostics / Git whitespace | No errors |
| Updated migration documentation local links | **78 references passed** |

Tests cover opt-in/default compatibility, independent output selection, preserved
legacy module conditions, scoped shared identities/RBAC, delegated subnet/Storage
endpoint wiring, typed candidate settings and candidate-only PDF flags. Mocked
helper execution covers approved-IP preservation, address validation/immutability,
Network provider/permission checks, slot/environment/image ownership, candidate
selection/rollback, mismatched-target refusal and ready-image refresh after publish.
ARM contracts inspect compiled expressions; they do not execute Azure's runtime
guards or prove DNS/firewall connectivity.

The operator previously reported that the existing deployed search/answer workflow
works; this is not candidate acceptance. Approved address space, authorized what-if,
actual candidate creation, backend-identity Blob access, PDF/browser acceptance,
URL/domain cutover and cleanup remain unverified/unexecuted. Follow the
[gated document-access plan](pdf-preview-implementation-plan.md#3-establish-document-access-before-cloud-enablement).

## Shared policy preservation before VNet apply (2026-10-27)

Operator-run preview showed the expected candidate additions, legacy app/environment
Skip entries, and Storage subnet Allow, but also omitted-property differences on
shared resources. Subsequent operator-supplied read-only output confirmed
`Microsoft.DefaultV2` on both model deployments, no Search IP rules or CMK
enforcement, ACR customer-managed encryption disabled, and account-key encryption
enabled for both Storage Blob and File. These CMK statuses do not mean platform
encryption is disabled.

The model policy and both Storage encryption services are now explicitly declared
to retain the reviewed values. Existing contract tests assert these settings.
The two focused contracts and all **23 infrastructure contracts** passed; editor
diagnostics reported no errors. No application code changed, so application suites
were not rerun for this follow-up. No Azure operations or saved azd state writes
were executed by the assistant. A new operator-run preview is required before
authorizing apply; remaining Foundry/project/connection differences are not certified
as harmless by these offline checks. No creation, cutover or deletion was performed.

## Foundry association and connection preservation (2026-10-27)

A follow-up operator preview removed the model-policy deletion difference.
Read-only account/connection results confirmed that the single managed project
is both associated and default, the Search connection uses AAD without sharing
or workspace-managed-identity selection, and its PE values are NotRequired /
NotApplicable. The reviewed connection API metadata is 2024-05-01-preview /
2023-11-01; these are not the Foundry ARM deployment API version.

VNet migration now explicitly retains the project association/default using the
existing project-name parameter. Ordinary new-account creation omits those fields
to avoid selecting a child project before creation. The reviewed connection values
are explicitly declared without credentials or live resource identifiers.
The focused Foundry contract and all **23 infrastructure contracts** passed;
editor diagnostics reported no errors. No application changes or Azure operations
were made by the assistant. Another operator preview is required to verify the
remaining differences before apply. Candidate creation/acceptance, cutover and
old-app/environment deletion remain unexecuted.

## Not verified

- The real deployment-only setup and a clean dependency installation were not executed.
  Installed package metadata/import checks do not establish fresh-install availability
  or platform wheel compatibility. The SDK-only helper requires working pip in the
  selected root environment and fails clearly if it is absent.
- Container images were not built or run; Linux Nginx startup, Container Apps internal
  DNS/TLS and remote ACR build behavior require an authorized future deployment.
- Subscription policies, providers, quota, regional model/version availability,
  role propagation, PDF Layout processing and real grounded answers remain untested.
- Microsoft documentation disagrees about account versus project identity in some
  native Search tool passages. The template follows the explicit account-identity
  prerequisites; see [API verification](api-verification.md#historical-native-tool-principal-review).
- Old/legacy PowerShell native argument passing can strip embedded ETag quotes.
  Use a current PowerShell 7 release and verify guarded repeat uploads before wider use.

Run [scripts/validate.ps1](../scripts/validate.ps1) in an approved PowerShell 7
environment after installing the documented prerequisites. It does not deploy.