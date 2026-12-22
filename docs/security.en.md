# Security and release boundaries

[日本語](security.md) | English

This template is a **shared-corpus PoC with shared Basic authentication and no frontend IP restriction**,
not an enterprise identity/document portal. Service authentication is keyless, but user identity,
document authorization, and network isolation are separate concerns. Review date:
**2026-11-10**; no live security attestation is implied.

Related: [input guardrail](input-guardrail.md),
[local development](local-development.en.md), and [backend](../apps/backend/README.md).

The shared-corpus, Language-input-gate and Planner/Writer descriptions below cover the retained PDF RAG path.
Current Benefit Search has separate [conversation and tool boundaries (Japanese)](service-recommend-development.md);
its service chat does not apply the RAG PII detector.
The default deployment no longer creates Search resources, connections or grants. Search-related network/ingestion guidance below is legacy-only and requires independently prepared resources and permissions. Existing resources/grants are not automatically deleted.

## Network trade-offs

| Boundary | Implemented policy | Remaining limitation |
| --- | --- | --- |
| Browser → frontend | External ACA HTTPS ingress without source-IP restrictions and shared Basic authentication at Nginx; only exact `/health` is anonymous. Bootstrap images remain internal-only. | No individual identity, MFA, lockout, distributed rate limit or document ACL. Anyone with the shared password on any network can access the corpus and incur inference costs; anonymous clients can attempt authentication. |
| Frontend → backend | Internal ACA ingress; server-side Nginx `BACKEND_ORIGIN` over HTTPS with certificate verification and backend SNI/Host. | Internal ingress is not per-user authorization or app-to-app identity enforcement. Other eligible workloads in the environment remain a trust consideration. |
| Diagnostics page/API | Separate shared Basic username, checked by Nginx and independently by the backend API. | An unlinked URL is not protection; neither individual identity nor individual auditing is provided. |
| Backend → Foundry | Backend user-assigned managed identity; project-scoped consumption role. | Foundry public network access remains enabled. |
| Backend → Azure Language | Same backend MI with account-scoped Cognitive Services User; HTTPS account-root endpoint and Entra token for both analyses. | The same raw input question reaches LanguageDetection and PII before it can be blocked; public endpoint and service retention require review. Project roles alone do not authorize these calls. |
| Backend → Search | Backend user-assigned MI; direct hybrid retrieval; Search `disableLocalAuth: true`. | Search public endpoint remains enabled; no private endpoint or per-user security trimming. The retained Foundry project connection does not select the runtime retrieval path. |
| Operator / Search / backend → Storage | Private blobs, no shared-key auth, HTTPS/TLS 1.2 and container-scoped Entra ID/RBAC. Default `STORAGE_NETWORK_ACCESS=identity` uses network `defaultAction: Allow`. | The public endpoint accepts connections from any network; authorized identities are still required for data. This intentionally removes the Storage IP/subnet perimeter and is not network isolation or Private Link. |
| Apps → ACR | User-assigned identities with `AcrPull`; admin login disabled. | Public registry endpoint; operator build rights must be separately effective. |

The current workflow uses app-local Planner/Writer agents, not Foundry-managed
Agent network setup. Private Search/Foundry access requires a separately reviewed
network, private-endpoint/DNS and identity design. Changing Search SKU or disabling
public access alone does not provide a working private topology.

The non-VNet default reuses the original app pair and needs no custom VNet or
platform-managed `ME_...` group. `identity` is a deliberate network-security
trade-off, not an RBAC bypass: anonymous Blob access and shared-key authentication
remain disabled. The backend reads PDFs using its user-assigned MI, not browser
credentials or SAS links. Frontend IP restrictions are removed; there is still
no per-user login or document authorization for the shared corpus.

Optional `STORAGE_NETWORK_ACCESS=restricted` adds firewall default Deny, explicit
operator/subnet rules and the supported trusted-service exception. In that mode,
Search uses its **system** MI and trusted-service access. Container Apps does not
inherit that exception; same-region Azure clients cannot rely on public outbound
IP rules and need an approved network path. A future private deployment requires
separate VNet/Private Endpoint/DNS design, not just changing this setting.

Supply the actual approved Windows/operator egress explicitly only for restricted
Storage access. The legacy `ALLOWED_FRONTEND_IP_CIDR` setting no longer controls
frontend ingress; it is optional in identity mode. No public-IP lookup or `/0`
fallback exists. Removing frontend restrictions does not relax Storage firewall,
Entra ID/RBAC, HTTPS or backend internal ingress.

## Identity and RBAC

These are the **actual template assignments**, separate from the operator's
subscription management prerequisites:

| Principal | Scope | Assigned role(s) |
| --- | --- | --- |
| Foundry **project system MI** | Parent Foundry account | Foundry User. |
| Backend **user-assigned MI** | Foundry project | Foundry Agent Consumer. |
| Backend **user-assigned MI** | Foundry project | Azure AI User, retained for Responses/project access. |
| Backend **user-assigned MI** | Foundry account | **Cognitive Services User** for mandatory input language detection and PII analysis. |
| Backend **user-assigned MI** | Source Blob container | Storage Blob Data Reader for opt-in PDF preview. |
| Backend **user-assigned MI**, diagnostics enabled | Log Analytics workspace | Log Analytics Reader. |
| Backend **user-assigned MI**, diagnostics enabled | Private `diagnostics` Blob container | Storage Blob Data Contributor, separate from source-document Reader access. |
| Backend and frontend **user-assigned MIs** | ACR | AcrPull for each. |
| Deployment principal | Foundry project | Foundry User for project/model access; no current Agent configuration step. |
| Deployment operator (also the local CLI user when the same principal) | Foundry account | **Cognitive Services User** for Language; a different local user needs its own approved grant. |
| Human deployment user | Source Blob container | Storage Blob Data Contributor for authenticated uploads. |

Definitions are in [../infra/modules/storage/roles.bicep](../infra/modules/storage/roles.bicep),
[../infra/modules/foundry/roles.bicep](../infra/modules/foundry/roles.bicep), and
[../infra/modules/container-registry/roles.bicep](../infra/modules/container-registry/roles.bicep).
Assignments have deterministic scope/principal/role GUIDs; machine principals use
`ServicePrincipal`, and the deployer defaults to `User` or uses the configured
`ServicePrincipal` type. ARM ordering does not remove RBAC propagation delays.
The standalone [legacy Search roles](../infra/modules/ai-search/roles.bicep) are no longer invoked by the root deployment; any grants needed by legacy utilities require separate preparation.

Language uses the **existing `AIServices` Foundry account**, not a new detector ARM
child or account. Account grants use Cognitive Services User role ID
`a97b65f3-24c7-4388-baec-2e87135dc908`; existing project roles remain. Initial adoption
without these grants requires reviewed provisioning and RBAC propagation, plus
backend/frontend rollout for the original guardrail. App-only deployment does not
apply grants. **For the historical 2026-11-06 language-contract fix, the recorded
Japan East deployment already had the backend MI grant and required only a backend
image rebuild/redeploy, with no RBAC, infrastructure or frontend changes.** That
rollout used the earlier non-Planner image, not the merged guardrail/workflow.
The Option 2 workflow itself adds no Azure resources or environment variables;
the guardrail still requires the generated Language endpoint and account grants.
Live redeployment is a separate user-authorized operator action. See
[rollout and readiness](input-guardrail.md#configuration-and-deployment).

**Documented excess privilege and identity ambiguity:** the official native-tool
prerequisites currently request both contributor roles for the **Foundry account**
MI, broader than a read-only query role. The template follows that specific guide;
do not describe it as Reader-only least privilege. Other passages on the same page
refer to the **project** MI, especially for private networking/troubleshooting.
These native-tool identity notes are historical: current hybrid queries use the
backend user-assigned MI directly. The current combined workflow's effective
live permissions still need acceptance checks. See
[the evidence note](api-verification.md#historical-native-tool-principal-review)
before granting extra roles or weakening authentication to work around a 403.

The human separately needs subscription **Owner**, or **Contributor + Role Based
Access Control Administrator** (or equivalent), to create/update the group and its
role assignments. The resource-scoped data-plane roles above do not replace that
bootstrap authority. Conversely, ARM Contributor does not automatically supply
all Foundry/Blob/Search data-plane permissions. ACR remote builds need effective
task/ARM and push rights; app `AcrPull` grants do not cover builds.

## Service identity and shared credentials

The frontend now requires an ACA Secret containing a shared ID and bcrypt cost-12
hash. Startup creates a restricted authentication file and fails closed if the
value is missing/malformed. The password is not embedded in the image or browser
configuration. Provisioning and frontend deployment must preserve this Secret;
see [configuration, rotation and verification](basic-auth.en.md). Local Vite/direct
backend development does not run this gate and must remain loopback-only.

- Foundry and Search disable local/key authentication; Storage disables shared-key
  auth and public blobs; ACR disables its admin account.
- No API keys, SAS, client secrets, passwords, or secret-bearing connection strings
  belong in [../.env.example](../.env.example), deployment config, browser `VITE_*`
  variables, source control, logs, or issue reports.
- The Blob datasource's `ResourceId=...;` is an identity-based resource reference,
  not a shared-key connection string. Tokens used for Search are obtained through
  CLI, retained in memory, and sent only to the validated HTTPS Search endpoint.
- The ACA environment's platform-required Log Analytics workspace key is resolved
  within ARM. It is not a hardcoded repository secret, output, or application input;
  avoid an inaccurate claim that no platform key exists anywhere.
- Local backend credentials deliberately allow only Azure CLI. With
  `AZURE_CLIENT_ID` set, runtime uses the specified user-assigned MI and has no CLI
  fallback. That client ID is not the MI principal/object ID.

## Mandatory input-only PII guardrail

Azure Language's prebuilt detector examines **only the current user question before
constructing `PlannerWriterWorkflow` or calling Planner/Search/Writer**, using REST
**`2026-05-15-preview`**. The fixed explicit policy
selects personal government IDs (including Japan personal MyNumber, passport,
driver's license, residence card, resident registration and social insurance),
financial account/card/routing/SWIFT/CVV identifiers, Password/PIN and supported
Azure credential formats. Names, phone, email, address, corporate-only ID types, ordinary
dates, revenue and salary are **not selected**. There is no enable/disable switch
or configurable detector threshold.

The check uses two sequential prebuilt analyses: **`LanguageDetection` followed by
`PiiEntityRecognition` with the detected language explicitly supplied**, not PII
`language=auto` or an English fallback. Both use the same fixed preview API and
`loggingOptOut=true`, with no API-version fallback. The separate language result
requires valid `detectedLanguage`; that metadata is optional on PII. Both analyses
must return complete, error-free document results with no warnings; no-entity PII
redacted text must match the full question. **API HTTP 200 is not proof of success**:
the [2026-11-06 live check](input-guardrail.md#live-language-contract-evidence--2026-11-06)
reproduced the original Japanese guidelines question's failure on the existing
Japan East account with PII `auto`, while explicit `ja`/`en` succeeded without PII
`detectedLanguage`. Only summarized evidence is retained, never raw input, responses
or credentials in diagnostic artifacts.

All returned detections block, including low confidence
(`confidenceScoreThreshold.default=0`): **400 `input_pii_detected`**, without echoing
values. Detector errors, incomplete results, warnings or detector timeouts fail
closed with **503 `input_guardrail_unavailable`**. Neither path calls Search or the
model (Planner or Writer); the overall deadline can instead produce 504.
`/ready` requires the Language endpoint but is config-only, not a token, live
detector, RBAC or accuracy check.

This is not output protection or comprehensive DLP: Planner-produced queries,
indexed documents, generated answers, source metadata and PDF preview are **not
scanned**. It does not add prompt injection detection or change existing
`Microsoft.DefaultV2` model-deployment
settings; those assignments do not prove that embedding requests are filtered.
Both analyses receive the same raw question when reached; the browser still keeps
the original question in memory after a block. See
[exact policy, official versioned REST reference and privacy limits](input-guardrail.md).

## Citation trust boundary

`CITATION_ALLOWED_HOSTS` is a **comma-separated exact-host allowlist**, not a list of
URL prefixes. Entries are lowercased DNS hostnames, with no scheme, port, path,
wildcard, or IP literals. Empty/default, an invalid entry, or a nonmatching source
host yields `url: null`; titles and valid annotation offsets remain available.
The supplied Bicep sets it to this deployment's exact source Blob hostname. Local
development defaults empty. The frontend still renders Blob sources without download
links, so neither configuration grants browser access to the private documents.

The backend permits only allowlisted HTTPS citation metadata without userinfo,
removes query/fragment credentials (including SAS), and preserves only bounded
numeric page hints actually returned. Citation sanitization does not fetch those
URLs or generate SAS. The separate PDF endpoint rechecks indexed metadata and
proxies original bytes only from configured source storage using the backend's
identity. Neither path provides per-user document authorization.
The frontend adds URI checks and renders known Azure Blob domains/null URLs as
non-clickable private-source cards; no Blob/SAS URL is added to a download link.

Private source cards are not an access-control flow. The UI label “Azure sign-in
required” does not mean signing in automatically grants Blob RBAC/network access.
All approved callers query the shared index; hiding a download link does not stop
answer text from disclosing indexed content. There are no per-user document ACLs
or security-trimming filters. Do not index sensitive/mixed-entitlement documents
until those controls are designed.

Physical page metadata is indexed and validated before preview page selection.
Answer character offsets are **not PDF page numbers**; unknown pages are not
invented.
Retrieved text and model output remain untrusted. Answers use a restricted Markdown
subset without raw HTML, images or external links; titles are escaped text. After the input gate, request-local
Agent Framework **1.26.0** agents run Planner → controlled Search → Writer. The
Planner cannot alter the validated category/filter or invoke tools; unusable
completed plan text falls back to the original question. The Writer receives the
original question and selected evidence, not the plan as evidence. Both agents
require completed Responses with string text; invalid Writer sections/evidence
references fail closed, while valid empty sections use the no-evidence fallback.
This deterministic validation is not factual verification or an output PII scan.
The backend supplies neither model tools nor a service-managed Agent reference.
Content Understanding ingestion and its separate acceptance gates are unaffected.

Diagnostics is enabled by the current Actions workflow and requires the separate
`DIAGNOSTICS_AUTH` secret with a username different from `FRONTEND_AUTH`. Normal
APIs strip Authorization upstream; only diagnostics forwards its Basic header for
backend verification. Shared static assets accept either identity, but the normal
and diagnostics APIs do not accept each other's credentials. See [Basic authentication](basic-auth.en.md).

## Logging, retention, and cost controls

Backend operational logs allow only timestamp/level/static event, generated request
ID, route template, status, and duration, plus failed-chat stage/public error code,
original exception type, upstream status and safe code location. Exception messages
are omitted from console, local files and local error history, including detector
service diagnostics. Questions, detected entities, request/response objects, headers,
tokens, prompts, answers, documents, citations and raw tracebacks are not logged.
Restrict diagnostic-log access and retention; do not enable arbitrary service-payload
logging to investigate a guardrail failure. See
[current backend diagnostics](../apps/backend/README.md#error-diagnostics). SDK/HTTP
payload logging and raw Uvicorn access logs are suppressed. Enabling either SDK
console logging or GenAI tracing through the checked runtime variables fails config
readiness. Agent Framework OpenTelemetry instrumentation is also explicitly disabled
process-wide at import before workflows run; logger suppression alone is not that
protection. Input-gate diagnostics use `input_pii_guardrail` / `input_pii_guardrail_wait`;
workflow stages are `query_planning`, `search`, `grounded_generation`, their `_wait` /
`_retry` variants and deterministic Writer `response_parsing`. Actual detector errors
are not retried. Operator wrappers mask failure diagnostics before writing their ignored
local log files; raw Azure CLI/SDK responses are not written or displayed.

Enabled diagnostics adds fixed `account_id=shared-app` metadata, not human identity
or a trusted caller-supplied account header. A separate worker sends only failure
metadata in batches of 20 to the existing model, never questions/answers/documents,
request IDs or credentials. AI explanations are unconfirmed hypotheses. Private
Blob state retains the cursor and pending batch; summary blobs include request
IDs and are eligible for deletion after 30 days, plus seven-day soft delete.
State is excluded from that lifecycle deletion. This is separate from local
SQLite retention. At least one backend replica stays alive and the independent
worker adds query/Blob/model costs beyond chat admission/model-slot limits.
See [diagnostics operations](operations.en.md#diagnostics-dashboard).

This does not certify every platform log: Nginx/platform, Foundry and Language service
retention need independent review. Browser history is in-tab memory only and retains
the original submitted question even after a detector block. Language receives the
same raw question in both analyses when reached, with `loggingOptOut=true` on each;
model requests use `store=False`. Neither is a promise that all managed-service audit,
abuse-monitoring, or operational retention is disabled.
[Mocked detector tests](input-guardrail.md#privacy-and-verification-limits)
are not live accuracy or zero-retention certification.

Per-process limits (default 10 admitted, 2 whole guardrail checks, 2 Search and **5
model slots shared by Planner and Writer**, not five each),
the browser's one-request limit, a 16 KiB Nginx body cap, small ACA replica limits,
and Log Analytics' ingestion cap are not
user quotas, distributed rate limits, or a hard monetary budget. Anyone admitted
who holds the shared credentials can submit billable requests from any network.
Each completed guardrail check incurs **two separately billable Language analyses
of the same question**, adding a round trip, latency and cost compared with a single
PII call; blocked input can still incur charges. An evidence-bearing workflow normally
makes two model calls, not one; no eligible pages means one Planner and zero Writer
calls, excluding retries. Two one-worker replicas allow up to **20 admitted / 4
guardrail checks / 4 Search / 10 model calls** in aggregate, not a distributed quota.
Token acquisition, both analyses, their response reads, parsing and per-response
closure share **one fixed 15-second
budget**, reduced to the remaining overall deadline, not a budget per call. The token
is reused and call timeouts shrink to the remaining budget; no overall timeout is
increased. Search, ACR, Storage, model usage, CU analysis/image descriptions,
embeddings, and logging can charge separately.
Avoid “no unauthenticated cost exposure”
claims: shared authentication is not a per-user quota, brute-force
protection or a hard budget. Anonymous `/health` is publicly reachable without an IP perimeter.

## Before any broader release

1. Add **Microsoft Entra end-user authentication** at a trusted gateway or ACA auth,
   and validate tokens/authorization at the intended boundary.
2. Implement document ACL/security trimming and an authorized document-access flow.
3. Add per-user/distributed rate limiting, budgets/alerts, abuse monitoring, and
   reviewed forwarded-header/proxy trust. A UI cancel does not guarantee upstream
   inference cancellation or refund.
4. Review private networking, identity ambiguity, contributor-role breadth, logging,
   data residency, service retention, dependency/image updates, and prompt injection.
5. Perform the explicitly authorized [live acceptance checks](api-verification.md).
   Local test/compile success is not a production or security certification.

Finally, resource-group tags are not a deletion boundary. Approved teardown deletes
**everything in the group**, including unrelated resources. Review
[operations](operations.en.md#full-resource-group-teardown) before invoking it.