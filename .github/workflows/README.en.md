# GitHub Actions Workflows

[日本語](README.md) | English

## Manual RAG deployment

[deploy-rag.yml](deploy-rag.yml) deploys only when started with **Run workflow**
(`workflow_dispatch`). It does not deploy on push, pull request or schedule and
never deletes resources. All actions use immutable commit SHAs; checkout and Azure
login reuse the pins from the company's historical workflows.

### Runner and tools

The job uses standard GitHub-hosted **windows-latest** with PowerShell 7 and Azure
CLI. It sets up Python **3.12**, the existing deployment-only Python requirements,
and the physical-page CU requirements in the same selected virtual environment,
azd **1.37.2**, Bicep **0.47.16**, and the Container Apps CLI extension. The scripts
use the Windows Bicep executable. Both service images use ACR remote builds through
[azure.yaml](../../azure.yaml), so no local Docker build or frontend npm install
is needed when an existing credential hash is supplied.

### Existing secrets and OIDC

Use the existing repository secrets:

| Secret | Purpose |
| --- | --- |
| `AZURE_CLIENT_ID` | Existing federated service principal's client ID. |
| `AZURE_TENANT_ID` | Existing Azure tenant. |
| `AZURE_SUBSCRIPTION_ID` | OIDC login target; must match the non-secret subscription in deployment JSON. |
| `FRONTEND_AUTH` | Existing `username:bcrypt-hash` line, cost 12; **not** a plaintext password. |
| `DIAGNOSTICS_AUTH` | Separate diagnostics credential in the same format/cost, with a different username from `FRONTEND_AUTH`. |

The current workflow enables diagnostics and requires this additional secret;
missing/invalid credentials or the same username stop deployment. It passes
`DIAGNOSTICS_BASIC_AUTH_SECRET` only through secret deployment inputs, never JSON
or the resolved artifact. Use `Initialize-FrontendBasicAuth` to prepare a separate
credential, transfer its hash through approved secret management, and remove the
temporary `FRONTEND_BASIC_AUTH_SECRET` afterward. See [Basic authentication](../../docs/basic-auth.en.md).
Open `/diagnostics` directly; there is no chat navigation link. Separate Nginx
and backend authentication, not an unlinked URL, protects diagnostics.

The workflow still has only the retry run ID and attempt inputs. It does not
include a test-only target selector or fixed test resource group.

`azure/login` authenticates Azure CLI with OIDC. A separate `azd auth login` uses
`--federated-credential-provider github` with the same client and tenant, without
browser/device-code login or client secrets. These are separate authentication
paths; azd's renewable GitHub callback does **not** renew Azure CLI's credential.
The job grants only `contents: read`, `id-token: write`, and `actions: read` (for
verifying a prior run's producer and downloading its artifact in this repository).
It uses the automatic `github.token`, not a new secret or PAT. No GitHub Environment
is added, so the workflow does not change the token subject to an environment-scoped subject.
Run only on a ref permitted by the **existing** Azure federated credential. The
workflow does not create identities, federation, prerequisite roles or trust rules.

The Azure principal must already have subscription deployment/resource-group write
and required RBAC assignment rights, ACR remote-build/push rights, and permission
for the script's service-principal object-ID lookup. The JSON's explicit
`RegisterProviders: true` also requires subscription provider-registration rights.
See [deployment prerequisites](../../docs/deployment.en.md#2-check-permissions-and-provider-readiness).

`FRONTEND_AUTH` is injected only into validation/deployment steps as
`FRONTEND_BASIC_AUTH_SECRET`. Neither value is printed, written to JSON, exported
as a workflow output, or uploaded. There is no plaintext password argument or
credential generation. Existing secure Bicep/Container App Secret handling remains.

### Assertion lifetime and the Storage failure

The initial `azure/login` supplies a short-lived GitHub assertion to Azure CLI.
Azure CLI retains that **static assertion** in its service-principal credential
state; cached access tokens are separate and scope-specific. After a long
provisioning stage, a Storage command using `--auth-mode login` may need a new
token for `https://storage.azure.com/.default`. If Azure CLI presents the original,
expired assertion, Entra rejects it with `AADSTS700024`, even if an ARM access
token or azd authentication still works. Repeating Storage propagation waits does
not fix an expired credential.

The deployment step supplies the existing three Azure ID secrets and opts into
the shared helper with `RAG_AZURE_CLI_OIDC_REFRESH: 'true'`. Before each wrapped
`az` operation, the helper checks whether renewal is due: two minutes after the
last renewal, or assertion expiry minus 60 seconds, whichever comes first. It
fetches a fresh GitHub assertion, renews Azure CLI login and restores the selected
subscription. An assertion-expiry failure triggers at most one forced renewal
and retry. Renewal failures stop deployment; remaining Storage authentication
failures fail fast rather than entering Storage propagation retries. This is not
a background timer and does not change normal local authentication.

The separate azd GitHub provider continues to obtain assertions through its
renewable callback. The job isolates Azure CLI and azd state under runner temp;
neither state directory is read for diagnostics or uploaded. Assertions,
credentials and authentication output are never exported to workflow outputs,
configuration artifacts or logs.

### Configuration and failure behavior

The job passes the selected path through `RAG_DEPLOY_CONFIG` to the existing
deployment script's `-ConfigFile` parameter. With no retry run ID, the path remains
[config/deploy.json](../../config/deploy.json). Selection does not resolve or
generate names for a new deployment; only the deployment script does that. The
configuration already provides model/cost acknowledgement and generation
settings; configuration-file execution has no interactive prompts and supports
service principals. Both paths use the same GUID/frontend-secret validation and
require the selected configuration's subscription to match the existing secret.
Native nonzero exit codes fail the job; the job timeout remains **120 minutes**.

**Note:** the shared `config/deploy.json` sets `"FrontendAuthMode": "entra"` for
local Entra ID deployments. This workflow enables Basic authentication and
diagnostics, so with that file it stops at credential validation, before any
Azure change. Use a configuration with `FrontendAuthMode` set to `basic` for
workflow deployments; Entra mode also requires permission to create app registrations.

**Each manual run without a retry run ID requests a NEW deployment**, because
[config/deploy.json](../../config/deploy.json) has `AutoGenerateNames: true`. Re-running
a failed run that had no retry inputs also requests new names; it does not restore
its old artifact automatically. Generated groups use
`rg-nakatsukasa-ds-app-<eight-hex-characters>-<UTC-YYYYMMDDhhmm>` and the `DeploymentId` tag
uses `tg-dial-temp-<same-random>-<same-timestamp>`; azd environment names remain
`env-<random>`. Explicit/resolved names, including older resource-group prefixes,
are preserved; existing deployments are not renamed.

### Initial Content Understanding ingestion

Under **Run workflow**, select the intended branch/tag permitted by the existing
OIDC trust; normal deployments use `main`. For a new deployment, set the non-secret CU settings in
[config/deploy.json](../../config/deploy.json) before committing/pushing:

| Configuration key | Initial-deployment value |
| --- | --- |
| `contentUnderstandingModelName` | Actual supported image-description model name. |
| `contentUnderstandingModelDeploymentName` | Actual deployment in the attached Foundry account when ingestion begins. |
| `ProvisionPageContainer` | JSON `true` permits billable initial ingestion and new-container-only data roles. Omitted or `false` does not permit initial ingestion. |

The checked-in configuration shares the chat model (`gpt-5.4-mini`) and deployment
(`chat`) with CU image description. Confirm that the deployed model version is
supported by CU in the attached Foundry account before initial ingestion.
The uppercase environment-setting aliases are
also accepted for the model settings, but do not specify both aliases for one setting.
The checked-in configuration sets `ProvisionPageContainer: true`. Actions keeps
only the original retry run ID and attempt inputs; CU settings are read from the
selected configuration. The permission is not an azd environment setting.

Do not infer CU compatibility from the chat model's name. The provisioned chat
deployment may be reused only if its model supports CU image descriptions; no
additional model deployment or model-role grant is created by this workflow.
Model names are read by the existing configuration loader, not interpolated into
GitHub shell commands. Missing initial model settings,
invalid names, and an auto-generated new target without consent stop before Azure
authentication or provisioning. Existing OIDC ref restrictions and secrets still apply.

The SDK setup creates/selects the Python environment first. CU requirements,
including pinned `pypdf`, are then installed into that same environment and checked.
The deployment script receives only `-ConfigFile` and reads the configured permission;
existing accepted indexes are verified and reused without reingestion or
role changes. An absent saved index still requires initial consent.

For a new test, leave the retry run ID blank and attempt at **1**. This creates a
new target and incurs Azure/model/CU costs. To resume the same target, use the
resolved artifact procedure below. Both model settings and the effective permission are retained in resolved
JSON and restored on a fresh runner; newer repository configuration does not
override that selected retry artifact. Older artifacts without `ProvisionPageContainer`
default to `false`; they do not acquire permission from newer repository configuration.
A partially created index
is not automatically reset or retried. If container
provisioning completed but ingestion stopped before creating Search resources,
review the separate `-UseProvisionedPageContainer` recovery procedure; this workflow
does not expose that recovery mode or silently regrant roles.

### Retry the same target after a failed run

The job retains only non-secret resolved JSON as
`rag-resolved-<run_id>-<run_attempt>` for **7 days**, including on deployment failure
when a resolved file exists. To retry **without new names**:

1. Find the failed run's numeric ID in its Actions URL (the number after
	`/actions/runs/`) and the attempt that uploaded the artifact. Use the run ID,
	not the displayed workflow run number. Confirm its resolved artifact is still
	available; a failure before configuration was saved may have no artifact.
2. Select **Run workflow** on the **same branch/tag name** as the producer, allowed
	by the existing federated credential and containing this retry-capable workflow.
	The code commit may have advanced; a different ref is rejected. This restriction
	does not change the existing OIDC subject or token handling.
3. Set `resolved_config_run_id` to that previous run ID and
	`resolved_config_run_attempt` to the artifact's attempt (default **1**).

Both inputs are optional strings. A blank run ID selects the current deployment
configuration and requires the attempt to remain **1**; a retry requires positive
decimal IDs/attempts. Before any download or Azure authentication, the preflight
uses the automatic `github.token`, scoped to that step as `GH_TOKEN`, for a
read-only GitHub run-attempt metadata lookup (no contents or logs). Both repository
names must match this repository; the event must be `workflow_dispatch`, the path
must be `.github/workflows/deploy-rag.yml`, the ref name must match the current
dispatch, and the run ID/attempt must match the requested values. The producer
attempt must be **completed** to avoid partially uploaded artifacts; a failed
deployment is allowed. Other workflows, PRs/forks, different refs, incomplete runs,
or lookup/validation failures block the download without exposing raw API errors.
HTTPS uses default TLS verification, no redirects and a 60-second timeout; token
headers and the response are cleared without logging or workflow outputs.
The SHA-pinned official `actions/download-artifact`
v4.3.0 retrieves only the exact named artifact from this repository into an
isolated subdirectory under the resolved-configuration directory. Missing or
expired artifacts fail the job: there is **no fallback** to a new deployment.

The artifact must contain exactly one regular JSON file and no other entries.
Its `ResolvedConfiguration` must be boolean `true`, `AutoGenerateNames` must be
boolean `false`, and `environmentName`, `resourceGroupName` and `DeploymentId`
must be concrete, nonempty strings accepted by the existing deployment schema.
Invalid flags, unresolved names, schema errors or multiple files stop the job
before Azure login. The selected file itself is passed to deployment; it is not
merged with the current configuration or re-generated. No new configuration
settings, Bicep settings, identities or secrets are added.

A retry re-uploads only its validated input JSON under the **current** run ID and
attempt, even if the script saves another resolved file, so a later retry remains
unambiguous. New deployments retain their generated resolved JSON as before.
Re-running a run with explicit retry inputs retains those same inputs/target;
re-running one without them still requests new names. Neither CLI authentication
state, logs nor credentials are uploaded. Do not delete the target or discard its
resolved configuration simply because a stage failed. Retrying preserves target
names but still performs the existing deployment stages and is not a rollback.

Public-network/identity-mode Storage connectivity is unchanged. No private
endpoints, VNet integration or self-hosted runners are added. Restricted Storage
mode is not automatically opened to hosted runners. Model/region quota, effective
Azure permissions, enterprise action/runner availability and live OIDC execution
remain deployment-time prerequisites; no Azure deployment was run while authoring.
