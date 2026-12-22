# Operations, recovery, and teardown

[日本語・現行手順](operations.md) | English

Commands here are **future explicit operator actions**, not actions performed by
this documentation update. Cloud operations require the same human CLI/azd user,
pinned environment, permissions, and approved egress from [deployment](deployment.en.md).
Serialize mutations for an environment; do not run provisioning/indexing/agent
configuration concurrently.

## Repeat deployment safely

Re-run the documented deploy command with the **same environment/subscription/
location/resource group** to apply infrastructure and data/application updates.
The environment rejects target changes. The deploy script reads currently serving
app images (latest-ready revision when necessary), validates ownership/ports/ACR,
and persists image variables before its one provision call. It does not trust a
nonempty locally packaged image as proof that the image was deployed.

Unknown Container Apps, ambiguous ownership, foreign image origins, unexpected
containers, multiple-revision traffic, or unverifiable ready revisions stop image
recovery. Reconcile those deliberately instead of deleting safety tags or passing
empty image names to an already deployed real app. Preserve ignored local azd
state securely; never commit it or repoint its `RAG_TARGET_*` markers.

For **application-only changes**, after a successful infrastructure/data setup and
reviewing the selected environment, an operator can build/deploy just the services:

```powershell
. .\scripts\common.ps1
Invoke-AppDeploy -EnvironmentName 'poc' -Service all
```

This is not a substitute for first deployment or for index/model/agent updates and
does not invoke the orchestrator's final health-check helper. Remote builds still
incur charges and need task/push permissions. There are no azd hooks.

## Frontend IP restriction removal

Current root and frontend service templates set `ipSecurityRestrictions: []`.
Published application images remain externally reachable over HTTPS with shared
Basic authentication. Empty-image bootstrap deployments are internal-only; do
not expose an unauthenticated quickstart image as an application release.
Backend internal ingress and Storage authentication/firewall policy are unchanged.
The legacy `ALLOWED_FRONTEND_IP_CIDR` input is Storage-only and required only for
`STORAGE_NETWORK_ACCESS=restricted`. Retained `ADDITIONAL_FRONTEND_IP_CIDRS` values
are ignored; no local azd value needs to be deleted to remove frontend restrictions.

For an explicitly approved existing-environment rollout:

1. Verify the exact subscription, resource group and frontend name. Record the
   current ingress IP rules, serving image/revision and Basic Secret reference
   without exporting secret values. Review the increased exposure: Basic auth has
   no lockout, MFA or distributed rate limit; credentials grant shared-corpus access
   from any network and can incur inference costs.
2. Deploy only the frontend using the existing secret-preserving helper:

   ```powershell
   . ./scripts/common.ps1
   Invoke-AppDeploy -EnvironmentName '<existing-environment>' -Service frontend
   ```

   This applies the frontend service Bicep without root provisioning, document
   upload, reindexing, backend deployment or model changes. It still performs a
   remote image build and can incur costs. It does not execute the full health gate.
3. Verify that live ingress has no IP rules, HTTPS is required, the latest-ready
   frontend is healthy, and the Basic Secret reference is retained. Verify backend
   internal ingress and Storage policy/authentication remain unchanged.
4. From a network outside the former permitted CIDRs, confirm anonymous and wrong
   credentials return 401 for app/assets/APIs/PDF GET, HEAD and Range; only exact
   `/health` is anonymous (200). Correct credentials must load the app/categories,
   produce a grounded answer, and permit PDF HEAD and Range 206 with a nonblank
   preview. Enter credentials directly in the browser or a masked terminal prompt;
   never print Basic headers. Check browser and terminal egress independently.
5. After a later approved frontend redeployment, verify the IP rules remain empty
   and authentication remains enforced. Root and service paths are covered locally
   by infrastructure contracts; a root provision is not required just for this check.

For rollback, explicitly restore the saved Allow rules on the exact frontend app,
then verify the former allowed network succeeds with authentication and an outside
network is denied. Ingress restrictions are application-level: switching revisions
alone does not restore them. Preserve the authenticated image and Secret; never
roll back to a pre-auth image. Reconcile the reviewed IaC before another deployment,
because the current templates will clear manually restored rules. Do not broaden
Storage access or introduce a `/0` rule as a workaround.

## Non-VNet identity-based Storage and VNet retirement

The supported topology is one non-VNet environment/application pair with
`STORAGE_NETWORK_ACCESS=identity`. Blob data remains private and requires Entra
ID/RBAC; anonymous Blob access and shared-key authentication are disabled.
Frontend IP restrictions are removed while Basic authentication remains required. The optional
`restricted` policy adds IP firewall rules, not a second application topology.

VNet migration, slot selection and retirement helpers have been removed. For
reviewed infrastructure updates, run `Sync-AppImageSettings -EnvironmentName
'<existing-environment>'` before preview/provision to preserve serving images and
verify saved targets. Keep `PRESERVE_FOUNDRY_PROJECT_ASSOCIATION=true` for the
reviewed existing single-project environment. Unexpected app names or ownership
stop image recovery. Removing code does not delete Azure resources or authorize
resource retirement. The completed rollout below is historical evidence only.

### Completed sandbox rollout and retirement (2026-10-27)

After explicit approval, incremental provisioning and app-only deployment completed
for the original app pair. PDF preview is now enabled; the backend latest/ready
revision was `ca-backend-ddghynjsinzhm--0000007` and frontend was
`ca-frontend-ddghynjsinzhm--0000005`. The original frontend URL was retained.

The operator added `175.107.152.215/32` to frontend ingress alongside the original
`175.107.152.201/32`. The additional address is now persisted locally as
`ADDITIONAL_FRONTEND_IP_CIDRS=175.107.152.215/32`, supported by the templates at that
time. This is historical: current root/service templates clear frontend IP rules
and no longer consume that setting. No live removal is implied by the code change.

Live acceptance passed for the UI, three categories, one hybrid/semantic grounded
answer, Markdown, one grouped PDF action and five qualified hit pages. The PDF was
rendered at page 23, then page 27 with a changed nonblank canvas and zero additional
PDF GETs. HEAD returned 200/application-pdf and a normal full download returned a
valid 1,043,604-byte PDF. Explicit byte-range requests through this test network
were not verified as 206: uncached attempts encountered a Zscaler 403 block page,
while other attempts returned the complete PDF with 200. This is a remaining
test-path limitation, not evidence that the viewer failed or proof of range support.

The two named VNet apps were deleted after acceptance. An inventory check showed
only the original pair before deleting the empty VNet environment. Environment
deletion succeeded and Azure automatically removed the `ME_...` group;
`az group exists` returned `false`. No direct managed-group deletion or deny-rule
removal was used. Final inventory contains only the original non-VNet environment
with no custom subnet or infrastructure resource group. Storage has public network
connectivity, default Allow, no subnet rules, anonymous Blob access false and
shared-key access false. Post-retirement health/categories/PDF HEAD all returned
200, and live image/target synchronization still succeeded.

The main resource group and shared services/identities were retained. The standalone
`vnet-ddghynjsinzhm` resource was not part of the approved three-resource deletion
and was retained at that stage. After separate approval on 2026-10-28, dependency
checks confirmed it was unused and it was deleted; shared resources were retained.
See the [subsequent cleanup deployment record](validation-results.en.md#approved-cleanup-deployment-and-vnet-deletion-2026-10-28)
for the backend rollout and remaining functional-verification limitations.
No document upload, reindex or Agent reconfiguration ran during either cleanup.

## Hybrid retrieval rollout without re-ingestion

This section describes the legacy PDF/RAG rollout. The current default backend Bicep no longer forwards Search settings or provisions Search grants; legacy utilities require separately prepared Search resources/settings. See [current deployment](deployment.en.md#current-root-deployment-benefit-search).

The Bicep backend now carries hybrid/semantic settings, the selected chat deployment,
Search/Storage locations and opt-in PDF preview through both provisioning and
service revisions. Persist overrides in the existing azd environment; manually
editing Container Apps environment variables is no longer necessary. The seven
runtime settings/defaults are listed in
[container-apps](../infra/modules/container-apps/README.md#retrieval-runtime-settings).
They use existing azd environment values, not new deployment-JSON keys.

The first rollout needs an approved infrastructure update for the backend's new
Search Index Data Reader and source-container Blob Reader assignments. Existing
Foundry project Azure AI User and Agent Consumer grants are retained. `azd deploy`
alone does **not** apply these role modules. The operator needs role-assignment
permission as well as deployment permission. Review the infrastructure changes and
retained region, models, capacity, CIDR/firewall settings and cost before proceeding;
provision reconciles those existing resources too. Do not switch environments or
weaken Storage networking to work around an authorization failure.

After the documented authentication/prerequisite checks, an authorized operator
can run this from the repository root, replacing `poc` with the **existing** azd
environment name (for example `aspire-ragtemplate-sandbox`). These are future
cloud-mutating commands; they were not run during implementation.

```powershell
. .\scripts\common.ps1
$environment = 'poc'
$values = Get-AzdValues $environment
Assert-RetainedTarget $values
$account = Invoke-AzJson @('account', 'show') -Operation 'Check selected subscription'
if ($account.id -ine $values.AZURE_SUBSCRIPTION_ID) { throw 'Select the retained subscription first.' }
$operator = Assert-Operator $values.AZURE_SUBSCRIPTION_ID
Set-AzdValue $environment 'AZURE_PRINCIPAL_ID' $operator.PrincipalId

$images = Get-LiveProvisionImageSettings $values
foreach ($key in $images.Keys) { Set-AzdValue $environment $key ([string]$images[$key]) }

$runtime = @{
  SEARCH_QUERY_MODE = 'hybrid'; SEMANTIC_RANKER_ENABLED = 'true'
  SEARCH_SEMANTIC_CONFIGURATION = 'default-semantic'; SEMANTIC_SCORE_THRESHOLD = '2.0'
  MAX_RETRIEVED_DOCUMENTS = '3'; MAX_PAGES_PER_DOCUMENT = '5'
  PDF_PREVIEW_ENABLED = 'false'
}
foreach ($key in $runtime.Keys) { Set-AzdValue $environment $key $runtime[$key] }

$null = Invoke-Azd -Arguments @('provision', '--environment', $environment, '--no-prompt') -Operation 'Apply reviewed infrastructure and backend reader roles'
$null = Invoke-Azd -Arguments @('deploy', '--all', '--environment', $environment, '--no-prompt') -Operation 'Deploy application revisions only'
```

Choose `PDF_PREVIEW_ENABLED=true` only when the shared corpus's authorization and
Storage network path from ACA have been approved. Blob Reader does not bypass the
firewall; the Search indexer's trusted-service exception does not automatically
authorize the backend user-assigned identity's network access. No network policy
is bypassed by Blob RBAC. The standard `identity` Storage mode deliberately allows
public network connectivity; `restricted` needs an approved backend network path.
Keep the existing `AZURE_CLIENT_ID`; local
CLI login and loopback port settings are not cloud runtime credentials/settings.

This sequence does not run the PDF upload script, configure/reset/run an indexer,
or reconcile an agent. Index recreation and PDF re-ingestion are unnecessary for
the existing hybrid-capable schema. Subsequent code-only rollouts can use just the
app deploy command; the persisted runtime values survive it. No Git push is needed
to build the current working tree remotely. Do not use the full deployment
orchestrator when ingestion/agent updates are intentionally out of scope.

After propagation and revision readiness, check the existing frontend from its
allowed network: categories, a grounded answer, stable numbered citations and (if
enabled) PDF/page navigation. Inspect backend console logs for 503 configuration
or authorization failures. A healthy `/health` probe is not a data-plane RBAC test.

## Upload and incremental indexing

The current page pipeline does not incrementally refresh an accepted index on
redeployment. Without `-IndexName`, `configure-search.ps1` verifies and reuses a
compatible saved index read-only. Uploading changed PDFs alone does not update
its indexed text. The heading retains its historical link anchor; use the
following explicit candidate-index workflow for document changes.

Review costs, source ownership and [page-pipeline prerequisites](../scripts/README.md#search-pipeline-and-recovery)
first. Install page-ingestion dependencies and verify the description deployment
in the attached Foundry account. From the repository root:

```powershell
azd env set CONTENT_UNDERSTANDING_MODEL_NAME '<supported-description-model>' --environment 'poc'
azd env set CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME '<deployment-in-attached-Foundry-account>' --environment 'poc'
pwsh -NoProfile -File .\scripts\upload-documents.ps1 -EnvironmentName 'poc'
pwsh -NoProfile -File .\scripts\configure-search.ps1 `
  -EnvironmentName 'poc' `
  -IndexName '<new-candidate-index>' `
  -ProvisionPageContainer
```

Treat these as ordered steps: do not index after an upload failure. Both mutate
Azure; CU analysis, image descriptions and embeddings can incur charges. The
provisioning switch authorizes a new private container and scoped data roles.
Uploads are limited to PDFs under
the local source tree. Stable relative Blob keys preserve nesting/case/spaces.
Matching environment/uploader metadata plus SHA256 skips unchanged content; changed
owned files use ETags, new files use an if-none-match guard, and unrelated existing
blobs are refused. A concurrent writer is not overwritten silently.

Candidate creation refuses existing Search resource names. Physical-page CU uses
Search `2026-05-01-preview`, a work index, page reconstruction, and a second JSON
embedding pipeline. Completion checks indexer history, full page coverage,
content and original citation metadata; it does not switch the serving setting.
Validate answers, citations and original PDF previews before explicitly changing
`AZURE_SEARCH_INDEX_NAME` and deploying the backend. Retain the previous index
for rollback; see [the CU validation record](content-understanding-decision-2026-11-06.md).
Defaults are a **60-second request timeout**, bounded retries, and a separate
**30-minute indexing deadline**. To choose different bounded limits:

```powershell
pwsh -NoProfile -File .\scripts\configure-search.ps1 `
  -EnvironmentName 'poc' -IndexName '<new-candidate-index>' `
  -ProvisionPageContainer `
  -RequestTimeoutSeconds 60 -IndexingTimeoutMinutes 45
```

### No implicit deletion or full reprocessing

- A PDF removed locally is **not deleted** from Blob or Search. There is no native
  soft-delete detection policy in the datasource; Blob soft delete alone does not
  clean indexed chunks.
- An incompatible index is not deleted/recreated automatically. Dimension, model,
  field, or projection changes require a reviewed candidate-index migration and
  backend index-setting update, not a service-managed Agent update.
- No automatic indexer reset/checkpoint deletion occurs. Changing skill definitions
  does not guarantee unchanged documents are re-enriched; plan any full reprocessing
  separately, including CU/image-description/embedding charges and validation.
- The pipeline has no periodic schedule or background watcher. Future document
  updates need explicit candidate creation, validation and serving-index selection.

For data removal, schema migration, or reprocessing, obtain a specific plan and
authorization instead of using group teardown as a document-maintenance command.

## Agent reconciliation

This is a retired operation, retained here to explain older records and links.
The current orchestrator does not call an Agent configuration CLI. Planner and
Writer are created within each request; runtime behavior changes through backend
code/settings and a separate rebuild/redeployment. Existing service-managed
Agents are not deleted automatically and do not control the current workflow.
See [historical API contracts](api-verification.md#sdk-baseline-and-retired-service-managed-agent-contract-2026-10-16).

## Diagnostics dashboard

The current Actions deployment enables diagnostics. Open `/diagnostics` directly
using the separate `DIAGNOSTICS_AUTH` identity; chat has no navigation link.
See [credential boundaries](basic-auth.en.md). Use a separate browser profile if
cached Basic credentials interfere. This is shared administration, not individual auditing.

Overview aggregates cover the selected 1/24/168/720 hours; error/activity tables
show the latest 200 records. Refresh is manual with a 30-second overview cache.
The operational log view returns only allowlisted metadata, 200 rows per page;
preserve API `until` and increase `offset` by 200, up to 10,000. Period/level changes
start new pagination. It is not arbitrary KQL or a raw-console viewer. The current
logger is fixed at INFO and ignores `LOG_LEVEL=DEBUG`, so an empty DEBUG view is expected.
`account_id=shared-app` represents the shared app, not an individual. Server HTTP
completion does not prove browser receipt or display.

An independent worker normally polls every 60 seconds, waits two minutes for log
ingestion stability and analyzes 20 newly ingested distinct failed requests at a
time, starting at first initialization. Historical errors are not retroactively
analyzed. Request-ID deduplication excludes correlated client reports and the
diagnostics API's own failures. Only event/stage/code/exception type/status/category/
severity reach the existing chat model, not questions, answers, documents, request
IDs, usernames or exception messages. Japanese results are **unconfirmed hypotheses**, not fixes.

The private `diagnostics` container stores cursor/pending batch/latest 20 summary
IDs in `state.json` and each summary under `summaries/`. A renewable 60-second Blob
lease coordinates replicas. Summaries are eligible for deletion after 30 days,
with existing seven-day soft delete; state is excluded from that lifecycle policy.
This is separate from local SQLite retention. Failed batches remain pending and
retry with backoff up to 30 minutes. At most one 20-error batch runs per tick;
this is not a high-volume incident pipeline. Committed summaries are idempotent,
but inference can be billed twice after a crash before persistence.

Enabling requires workspace/backend settings, the separate secret, existing
Storage/Foundry/model configuration, workspace Log Analytics Reader and private
diagnostics-container Blob Data Contributor for the backend MI. A separate local
CLI user needs its own approved Azure access. At least one backend replica remains
running, adding compute/query/Blob/model costs even with no dashboard visitor.
Chat `RAG_LLM_CONCURRENCY` does not bound this independent worker's model calls.
RBAC does not bypass Storage firewalls. Query failures such as 503
`diagnostics_unavailable` are not zero-error results.

Successful chat emits `chat_completed`; HTTP completion emits `request_completed`.
Unexpected unhandled exceptions return 500 `internal_error` through the existing
`operation_failed` logging path. Do not count lifecycle events as separate failures.

## Health and troubleshooting

Final deployment checks require a real latest-ready backend image with port 8000
health probes, frontend `/health` containing `ok`, real SPA HTML, and a served JS
asset. They reject placeholder success pages. They make **no model/chat request**.
Configured ACA Startup/Readiness/Liveness probes currently all use `/health`.
Backend `/ready` validates only local settings, not Azure connectivity/RBAC; the
frontend does not proxy it and has no `/api/ready` endpoint.

| Symptom | Safe investigation / recovery |
| --- | --- |
| Authentication check fails | Manually sign in to az and azd as the same human/tenant; select the target CLI subscription. Do not change global auth configuration inside scripts. |
| Subscription/group mismatch | Stop. Verify exact environment/target; create a separate environment for another target, not edited pin markers. |
| Provisioning/role assignment failure | Inspect deployment operations in the portal. Check active PIM, role conditions, deny assignments, provider registration, model quota, region, and policy. Failed stages leave resources in place. |
| ACR build/push denied | Check operator task/ARM and repository push permissions, registry permissions mode, and service availability. App `AcrPull` is not a build grant. Local Docker is not required to repair the remote path. |
| Blob upload denied | Verify explicit actual egress, Storage firewall and container Blob Data Contributor. Search trusted-service bypass does not admit arbitrary operator machines. Do not enable shared keys/public blobs. |
| Search 403 / indexing failure | Check deployer Search roles, Search system-MI Blob Reader and Foundry grants, datasource resource ID, trusted bypass, stable schema, and propagation. Do not print tokens or switch to keys. |
| Indexer timeout | Inspect its latest execution/history; distinguish a current run from stale success. After correcting RBAC/network/schema, re-run incrementally when idle. No automatic reset. |
| Search/model authorization fails | Check backend Search Reader and Foundry permissions, Search identity vectorizer permissions, endpoint/index/model settings and propagation. The current workflow does not use a native Agent Search tool. |
| Frontend denied/unreachable | A 401 is the Basic authentication gate; verify credentials without printing headers. For 403/unreachable, inspect actual ingress rules, revision readiness, DNS and proxy/VPN filtering; current templates require no frontend IP rules. |
| UI loads but API is 502/503 | Check latest-ready backend image, actual port, internal ingress DNS, Nginx `BACKEND_ORIGIN`, verified TLS/SNI, project settings and identity. No broad CORS policy is needed for the same-origin path. |
| API 500 `internal_error` | Correlate request ID, `operation_failed`, stage and exception type. This is an unhandled internal exception, not automatically an upstream service failure. |
| Missing links or page numbers | Empty/unmatched `CITATION_ALLOWED_HOSTS` removes URLs. Check indexed physical-page metadata and preview storage settings/permissions; character offsets are not PDF page locations. |
| Browser timeout/cancel | Browser abort does not guarantee upstream inference stopped. Review before retrying a potentially billable request. |

### Frontend upstream TLS issuer errors

`unable to get local issuer certificate` (OpenSSL error 20) is a chain/trust error,
not evidence that backend application health is failing. The backend does not see
an HTTP request if Nginx fails the upstream TLS handshake. A resolved IP in the
Nginx error is normal for a DNS upstream and does not establish which SNI was sent.

The [runtime template](../apps/frontend/nginx/default.conf.template) explicitly uses
the backend hostname for `proxy_ssl_name` and HTTP Host, leaves `proxy_ssl_verify on`,
and trusts the Alpine system bundle. The [Dockerfile](../apps/frontend/Dockerfile)
installs/refreshes `ca-certificates`. The startup hook derives the hostname from
`BACKEND_ORIGIN`; do not substitute a private ingress IP or the frontend FQDN.

If issuer validation still fails, collect evidence from an **approved diagnostic
session in the same Container Apps environment/network**, using the frontend image's
actual CA bundle. A workstation may not reach internal ingress or may use a different
trust store; its results cannot prove the frontend image trusts the presented chain.
Do not run a billable chat request just to inspect TLS. If OpenSSL is available in
that session, an operator can inspect the chain without sending application traffic:

```sh
backend_host="${BACKEND_ORIGIN#https://}"
backend_host="${backend_host%%:*}"
openssl s_client -connect "${backend_host}:443" \
  -servername "$backend_host" -verify_hostname "$backend_host" \
  -showcerts -verify_return_error \
  -CAfile /etc/ssl/certs/ca-certificates.crt </dev/null
```

This is a manual diagnostic, not a deployment/startup hook. Do not install tools,
build/run a diagnostic container, or open a remote execution session without approval.
Record each certificate's subject, issuer, SAN, validity and SHA-256 fingerprint,
the chain depth where verification fails, and the final verify return code. Match
each issuer to the next presented intermediate; roots are normally omitted by the
server and must already be trusted by the client.

- Wrong SAN/default ingress certificate: verify the exact backend FQDN and SNI,
  and repair ingress/custom-domain binding rather than trusting the wrong leaf.
- Missing intermediate: fix the configured ingress/server certificate chain to
  include the intermediate(s). Do not promote a leaf/intermediate to a trust root.
- Correct complete chain but absent/outdated public root: refresh the image's CA
  package and verify the root against the CA's authenticated distribution.
- Deliberate private PKI or TLS interception: have the platform/security owner
  validate the expected root and fingerprint, then explicitly add that approved
  root through the image CA-management process. Do not download/trust the certificate
  returned by an unverified handshake automatically.

Check the **rendered** config with `nginx -t` in an approved environment containing
Nginx and the intended filesystem/CA bundle. That checks syntax/files only, not the
live TLS chain; successful issuer and hostname verification still needs the handshake
above. Never switch `proxy_ssl_verify` off as an automatic fallback.

For advanced manual Search recovery, the stable paths are GET
`/indexers('<index>-pdf-indexer')/search.status?api-version=2026-04-01` and POST
`/indexers('<index>-pdf-indexer')/search.run?api-version=2026-04-01`. Inspect these
only in an approved secure session with an in-memory Entra token. Never place a
token in a URL, file, shell history, screenshot, or issue; prefer the portal or
the existing helper rather than pasting raw credentials/response bodies.

## Cost and retention

Search Basic is an ongoing resource, not a scale-to-zero app. ACR storage/builds,
Blob operations/retention, model inference, embeddings, Layout, Container Apps,
and logs have independent billing. The example's two model capacities of 10 are
quota settings, not a dollar budget. Min replicas 0 permits cold starts; maximum
2 is not an inference spending limit. No price estimate or quota reservation has
been validated by this documentation change.

No indexer schedule or automatic reset limits unintended repeated processing, but
does not make ingestion free. A changed PDF may require reprocessing. The 30-day
Log Analytics retention / 1 GB daily ingestion cap is not a guaranteed immediate
hard cost cap. Review regional pricing, budgets/alerts, and data handling before
deployment. See [security](security.en.md) for user-authentication and rate-limit gaps.

## Full resource-group teardown

> **Destructive scope: ALL resources in the selected group, including unrelated,
> manually added, nested, and hidden resources. Matching ownership tags do not
> filter or protect them. Prefer a dedicated disposable group.**

The canonical entry point is [../scripts/teardown.ps1](../scripts/teardown.ps1).
[../scripts/destroy.ps1](../scripts/destroy.ps1) is a forwarding alias that preserves
the same parameters, `-WhatIf`, and confirmation behavior.

First request a **read-only Azure inventory** (not an offline command):

```powershell
pwsh -NoProfile -File .\scripts\teardown.ps1 `
  -EnvironmentName 'poc' `
  -ResourceGroupName '<exact-resource-group>' `
  -SubscriptionId '<subscription-id>' `
  -WhatIf
```

`-WhatIf` reads identity/group/resources and reports the whole-group effect without
typed confirmations or mutations. It still enforces ownership; an unowned group
needs `-AllowUnmanagedResourceGroup` even for this inventory path. Check listed
resources **and the group scope**, not only template tags, and secure any necessary
backups separately. The inventory cannot enumerate every deletion consequence.

Only after explicitly approving that scope, invoke deletion without `-WhatIf`:

```powershell
pwsh -NoProfile -File .\scripts\teardown.ps1 `
  -EnvironmentName 'poc' `
  -ResourceGroupName '<exact-resource-group>' `
  -SubscriptionId '<subscription-id>'
```

The script requires the **exact subscription GUID and exact existing group name
typed interactively**, then a high-impact `ShouldProcess` confirmation. An unowned
group additionally requires `-AllowUnmanagedResourceGroup` and the exact phrase
`DELETE ENTIRE RESOURCE GROUP <group-name>`. A different selected-environment tag
is always refused. `-Confirm:$false` cannot suppress the typed gates. Explicit
targets cannot conflict with the selected/pinned environment.

It uses whole-group deletion, **not `azd down`**. Local azd state is retained and
nothing is automatically purged. Seven-day Blob soft delete is configured for
blobs; it is **not a backup guarantee for deleting the storage account/group**.
Foundry/Cognitive Services soft deletion and retained/reserved names can block
immediate name reuse. Review recovery/retention/purge requirements manually with
the resource owner; **Foundry purge is never automatic**. Deletion success is not
proof that every soft-deleted item has been permanently erased.