# Deployment

[日本語](deployment.md) | English

## Current root deployment: Data Science Assistant

**The same root command deploys the analysis app, without a new mode flag.** The default backend generates Python/SQL from the sales ontology and exposes asynchronous analysis jobs, not service-search chat. See the [current application contract](../README.en.md#current-default-data-science-assistant).
[azure.yaml](../azure.yaml) uses backend `project: .`, [Dockerfile.preview](../apps/backend/Dockerfile.preview) and `context: .`; the frontend build path is unchanged.
Root Bicep retains/provisions the Foundry account/project, chat and embedding deployments, Storage and non-Search roles/outputs. It creates no Search service, Foundry Search connection or Search-specific grants/settings/outputs. Runtime analysis is CSV→SQLite→Pandas/scientific Python. Deployment does not enumerate PDFs, require `pypdf`, upload documents, configure Search, create indexes/run indexers, or probe CU. The backend is fixed at one always-on replica for local jobs/artifacts; this incurs idle compute costs. No additional Container Apps are introduced.
Old Search SKU/index/query/semantic/retrieval configuration and azd values are accepted with a warning for retry compatibility, but excluded from effective app settings and newly resolved files. Removing Bicep declarations does **not** delete existing Search services, connections or grants under incremental deployment. An existing service continues incurring charges until separately reviewed and explicitly deleted. No resource deletion is added to deployment. Storage and embedding resources remain; model capacity/SKU choices, remote builds, storage and monitoring can incur charges. Skipping inference is not a zero-cost guarantee.

Legacy RAG source, its Dockerfile, PDF/Search utilities and standalone Search modules remain, but the root route no longer deploys RAG or provisions its Search prerequisites. Those utilities require independently supplied Search endpoint/index and any necessary permissions/connections. The [preview-only routes (Japanese)](service-search-deployment.md) are separate CLIs/workflows: they do not create Foundry, models or Search and require externally connected Foundry for current chat.

An explicit **human-operator** workflow for Azure public cloud. All commands below
are future instructions, **not evidence they were executed**. This documentation
change ran no Azure CLI/azd commands, authentication, provisioning, uploads,
indexing, inference, deployment, or deletion.

## 1. Prepare Windows and the target

Root deployment forces `PDF_PREVIEW_ENABLED=false` and `DIAGNOSTICS_ENABLED=false`, excluding stale azd `CONTENT_*` values from effective settings. Actions also disables diagnostics; `DIAGNOSTICS_AUTH` is not required. See [Basic authentication](basic-auth.en.md) for credential storage and preparation.

### Noninteractive deployment from one configuration file

Use the checked-in, non-secret [config/deploy.json](../config/deploy.json). It sets
`"FrontendAuthMode": "entra"`, so no username/password is used:

```powershell
pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/deploy.json
```

In Entra mode the script creates this environment's own Entra app registration
(`<environment>-frontend-auth`, single tenant, any user in the tenant can sign in)
and a 6-month client secret, provisions with Container Apps Entra ID authentication
(only `/health` is anonymous), registers the sign-in callback, deploys and runs
readiness. The secret stays in process memory; only the app/tenant IDs are saved
to azd. Your Azure CLI user must be allowed to register applications. The app
registration is **outside the resource group**: after deleting the group, delete
it with the printed `az ad app delete --id <ENTRA_CLIENT_ID>` command. See
[Entra ID mode](basic-auth.en.md#entra-id-mode-instead-of-basic-authentication).
`-Username`/`-Password` and diagnostics are rejected in Entra mode, and an
Entra-mode environment is never switched back to Basic.

For the shared Basic login instead, set `"FrontendAuthMode": "basic"` (or omit it)
and supply credentials:

```powershell
pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/config.local.json -Username '<username>' -Password '<password>'
```

The shared configuration keeps the approved subscription, region, model name/version, SKU/capacity, naming and approval choices. It now sets `ProvisionPageContainer: false` and `pdfPreviewEnabled: false` and removes CU model settings. True PDF/container settings, nonempty CU model settings (including uppercase aliases), or active legacy PDF/CU CLI arguments are rejected before external preflight. There is no ingestion mode to enable. Page-ingestion dependencies and local PDFs are unnecessary.

For a **new Basic-mode deployment**, supply both credentials together, or prepare the process
credential hash beforehand. Replace the password placeholder; use at least 16
characters, at most 72 UTF-8 bytes and no control characters. The script never
generates or displays credentials. Omit these parameters to reuse a process hash
or stored existing frontend Secret. Plaintext CLI values may appear in shell history
and process listings; the masked manual initializer is the safer alternative.
This mode never prompts or starts a browser/device-code login. Install prerequisites
and authenticate both `az` and `azd` beforehand, targeting the same tenant,
subscription and principal. Locally this can be an already signed-in user; the
manual GitHub Actions workflow establishes federated/OIDC service-principal
sessions before invoking the same command. No private endpoint, VNet or runner
infrastructure is provisioned. Service-principal directory lookup must
be permitted so the script can verify its **object ID**, not use its client ID for
role assignments. Subscription deployment/RBAC and ACR build permissions still apply.

The manual workflow now renews Azure CLI's GitHub OIDC login at operation
boundaries throughout long deployments. azd's separate GitHub credential provider
does not refresh the original Azure CLI assertion. Terminal authentication failures stop execution, including health polling; they are not treated as application warm-up or permission-propagation delays. No client secrets, account keys or TLS bypass are used.
For a partially deployed target, use the failed run's saved artifact via
the workflow's `resolved_config_run_id` and `resolved_config_run_attempt` inputs,
not a new auto-generated deployment. See [OIDC lifecycle and same-target
retry (Japanese)](../.github/workflows/README.md#同じ環境への再実行). Old PDF artifacts require the explicit migration below; retry does not silently convert them.

The file specifies `gpt-5.4-mini` version `2026-03-17` in `japaneast`, without
certifying live availability. `ModelsVerified: true` replaces the typed cost/quota
acknowledgement; review it before use. `RegisterProviders: true` explicitly permits
the existing subscription-wide registration step. Configuration execution checks
the exact model/version (and SKU when catalog metadata provides it) before
provisioning. An unavailable model or failed catalog read stops execution; no
fallback model is selected. Azure still enforces quota and capacity at deployment.
Provider registration can remain completed if a later check fails.

`AutoGenerateNames: true` fills omitted names using **one shared random lowercase
eight-character hexadecimal suffix**. The azd environment remains `env-a1b2c3d4`.
The resource group is `rg-nakatsukasa-ds-app-a1b2c3d4-202610120912`, and the tag is
`DeploymentId=tg-dial-temp-a1b2c3d4-202610120912`. Group and tag share one **UTC**
timestamp in `YYYYMMDDhhmm` format (24-hour clock, minute precision), generated
once before provisioning. `DeploymentId` remains the tag key; only its value
changes. Only the default resource-group prefix changes; the environment suffix,
DeploymentId format and other Azure resource naming rules are unchanged. Existing
resolved resource-group names using the older prefix remain unchanged on retries.
Explicit `EnvironmentName`, `ResourceGroupName` and `DeploymentId` can be supplied
instead. Explicit and resolved names are never regenerated; existing saved
`tg-a1b2c3d4` tags remain accepted for safe retries. The tag value is not the environment name.
Existing resource-group tags are preserved, with template ownership tags and the
resolved deployment ID taking precedence. Each retry rereads the group's current
tags from Azure and transports their UTF-8 JSON as `RESOURCE_GROUP_TAGS_BASE64`.
[main.parameters.json](../infra/main.parameters.json) maps `resourceGroupTagsBase64`,
not quoted raw JSON. The legacy `resourceGroupTagsJson` parameter is a direct-Bicep
fallback only when Base64 input is empty. Existing tagged template resources also
receive the deployment ID, including standalone app redeployments.

Before provisioning, the script prints the path to a non-secret resolved JSON file
under **config/resolved/** (Git-ignored). Pass that file back through `-ConfigFile`
to retry/update the **same** deployment, even from another terminal or runner;
retain it as a private workflow artifact when needed. It has explicit names and
`AutoGenerateNames: false`. Reusing the original generation file requests a **new**
deployment. A retry without local azd state reconstructs an environment for the
same target and recovers verified live images. Do not lose the resolved file when
handling a partially completed deployment.

New resolved files contain `ResolvedConfiguration: true` metadata; leave it intact.
It identifies retries even when the previous attempt failed before creating local
environment state or an Azure frontend. If no original credential was stored yet,
supply the original username/password or process hash again; otherwise retry fails.
Older resolved files without this metadata should set it to true when used for
retries under the supplied-credential flow.

Resolved files also capture retained non-secret runtime options (Search index,
semantic settings, disabled PDF preview, Foundry association preservation and additional
Storage CIDRs), not just generated names. These may be supplied in `-ConfigFile`
using the template setting names or `searchIndexName`, `searchQueryMode`,
`semanticRankerEnabled`, `semanticConfiguration`, `semanticScoreThreshold`,
`maxRetrievedDocuments`, `maxPagesPerDocument`, `pdfPreviewEnabled`,
`preserveFoundryProjectAssociation`, `additionalStorageIpCidrs` and `frontendAuthMode`
(`basic` or `entra`, default `basic`). Boolean
options use JSON booleans. Legacy `-ConfigPath` keeps its existing narrower schema.

`pdfPreviewEnabled` defaults to `false` when omitted; `true` is rejected. `ProvisionPageContainer` must likewise be false/omitted, and CU model settings must be removed or empty. Retained Search/semantic options do not activate Search retrieval or create an index for Benefit Search.

Effective `chatModelCapacity`, `embeddingModelCapacity`, `embeddingDimensions`,
`containerMinReplicas` and `containerMaxReplicas` values must be canonical ASCII
decimal integers: no signs, whitespace or leading zeros. This applies to JSON
numbers/strings, retained azd values and resolved configurations; only
`containerMinReplicas` may be `0`. The retained deployment CLI gate requires
**`containerMaxReplicas: 1` and `containerMinReplicas: 0` or `1`**. The PoC example
and script defaults are `0` / `1`. An effective maximum of `2` is rejected, not
silently corrected. The backend Bicep revision itself is always fixed at `1` / `1`;
these configurable replica settings apply to the frontend.

Explicit command-line parameters override file values, including
`-RegisterProviders:$false`. Existing target pins still prevent repointing a saved
environment. `-ConfigPath` remains the old interactive configuration mode and
cannot be combined with `-ConfigFile`. The new loader accepts the legacy config
keys or their azd setting names, rejects duplicate aliases, unknown keys and secret
fields, and fails on missing/invalid settings. Unowned existing groups require
explicit `AllowExistingResourceGroup: true` (or its CLI switch); this replaces
the typed group confirmation only in this mode. Different ownership/target tags
still fail closed.

**Credentials remain separate from JSON.** Paired `-Username`/`-Password` values
are validated and hashed once, using local Node.js 22.13+ and installed frontend
dependencies. The unchanged helper receives plaintext only through stdin. Only
the username/hash pair is passed to the existing secure Bicep parameter, and no
credential is printed at any stage. Command-line plaintext remains exposed to shell
history/process inspection outside the script; use masked manual initialization
or a securely injected process hash to avoid that boundary. **The password cannot
be recovered from its hash.** CI uses the same supplied/reused credential flow.

Explicit CLI credentials take precedence, followed by a validated process
`FRONTEND_BASIC_AUTH_SECRET`, then the stored ACA Secret for existing deployments.
Omit CLI credentials to preserve the stored hash. Missing/unreadable existing credentials fail clearly, never
trigger regeneration. Bootstrap provisioning retains the hash in the frontend
ACA Secret (not the bootstrap container environment) for subsequent retries.
Credentials/tokens/hashes are never written to resolved files or azd settings, and
no rotation switch is added. See [Basic authentication](basic-auth.en.md) for exact
setup/retry commands and the boundary when provisioning fails before storing a Secret.

For a same-target retry, use the **exact printed resolved path** as `-ConfigFile`, not the original shared `AutoGenerateNames: true` file, which creates a **new RG**. If supplying credentials again, use the same username/password. Explicitly changing them takes precedence and can rotate Basic authentication; omitting both preserves the existing/supplied hash.

### Migrating an old PDF resolved configuration

Do not blindly rerun an old PDF resolved file: current deployment rejects its active PDF/CU settings. Create a reviewed migration copy that preserves the concrete subscription, region, `environmentName`, `resourceGroupName`, `DeploymentId`, model/capacity choices and approvals. Keep `ResolvedConfiguration: true` and `AutoGenerateNames: false`; set `ProvisionPageContainer` and `pdfPreviewEnabled` to false and remove CU model keys and their uppercase aliases. Use that copy's exact path and the same Basic credentials. Do not recover the old target by rerunning the shared name-generation file. This does not delete or reindex old PDF/Search resources.

Offline configuration, naming, retry, shopping readiness, workflow and infrastructure contracts have been verified without Azure calls. They are not actual deployment or model-inference evidence.

Install these prerequisites manually:

| Prerequisite | Requirement |
| --- | --- |
| PowerShell | **7+** (`pwsh`), not Windows PowerShell 5.1 for deployment. |
| Node.js / npm | **22.13+** and frontend dependencies for CLI/manual password hashing, frontend development or validation. Not needed for remote image builds when credential hashes are already supplied/reused. |
| Python | **3.12** with venv/pip; the deployment script checks local SDK dependencies. Also used for backend development/tests. No Agent configuration step remains. |
| Azure CLI | Preinstalled with the `containerapp` extension and support for the account/resource commands used by deployment. Prepare extensions manually. |
| Azure Developer CLI | **azd >=1.35.1**, enforced by [../azure.yaml](../azure.yaml). |
| Bicep | Preinstalled compiler on PATH or under `AZURE_CONFIG_DIR/bin`, `$HOME/.azure/bin`, or `$HOME/.azd/bin` (`bicep.exe` or `bicep`). |

**Docker Desktop is not required.** Both services set `docker.remoteBuild: true`,
so ACR performs the container builds. Do not add a separate local Docker or
independent ACR build step. If remote builds fail, fix remote-build permissions or
service availability; a working local-engine fallback is not assumed.

### Why the frontend does not require local Node.js for deployment

The [frontend Dockerfile](../apps/frontend/Dockerfile) has a Node.js build stage.
With `docker.remoteBuild: true`, **ACR runs Node.js and npm in Azure** to install
dependencies and build React. The resulting production frontend runs under Nginx;
it does not need a Node.js runtime on your computer or in its final serving image.

The [deployment script](../scripts/deploy.ps1) does not install dependencies or invoke
local npm. It invokes local Node.js only when hashing supplied plaintext credentials.
The [setup script](../scripts/setup-local.ps1) and
[full validator](../scripts/validate.ps1) do, because they also prepare/test/build
the frontend locally. Those are development/validation requirements, not remote
container-build requirements. Use the deployment-only setup option below if you
do not want to install Node.js locally.

Use a dedicated resource group where possible. Select its exact name,
subscription GUID, one region and an environment name. Only restricted Storage
mode requires the operator's explicit **public IPv4 egress CIDR**. The legacy
`allowedFrontendIpCidr` setting controls Storage rules, not frontend ingress.
Prefer the narrowest approved range, normally `/32`; `/0` is refused
and host bits are normalized. A syntactically valid CIDR is not proof it is your
actual permitted public egress. No script discovers or guesses your IP.

On Windows/VPN/split-tunnel networks, confirm the approved egress with your network
administrator and use that network for CLI uploads in restricted Storage mode.
Browser access and health checks have no source-IP gate. A same-region
Azure VM/Cloud Shell/hosted runner is not automatically admitted by a Storage public
IP rule; use an explicitly designed network path instead.

Verify **chat model name/version/SKU**, embedding availability, region, quota, and
expected costs manually. Chat model/version intentionally have **no defaults**.
The example region `japaneast` and embedding defaults are suggestions, not capacity
guarantees. Both deployments use `NoAutoUpgrade`; model lifecycle still needs review.

## 2. Check permissions and provider readiness

For this subscription-scoped template, the deployment user needs **subscription
Owner**, or **subscription Contributor + Role Based Access Control Administrator**
(or equivalent effective rights permitting every planned assignment). Existing
resource groups do not remove subscription deployment/group-write requirements.
Contributor alone cannot assign RBAC. Activate PIM as required; role conditions,
deny assignments, policy, and regional restrictions can still block deployment.

These management-plane rights are distinct from the resource-scoped grants the
template creates for subsequent data-plane operations:

- Deployment user: **Foundry User** on the project and **Storage Blob Data Contributor**
	on the source container. Search grants are not created by the default deployment.
- Runtime backend: **Foundry Agent Consumer** on the project, not project management.
- Both app user-assigned identities: **AcrPull** on the registry.
- Foundry and other retained grants: see the exact [identity matrix](security.en.md#identity-and-rbac). Legacy Search grants require separate preparation.

Remote builds also require operator **registry build/push permissions and ARM ACR
Tasks operations**, not just `AcrPull` or `AcrPush`. Inherited generic Owner or
Contributor normally covers the registry management/task actions in this RBAC-mode
template. If replacing those with narrower roles, explicitly cover quick-build
source upload, task scheduling/run/log access (for example Container Registry Tasks
Contributor) and the required repository push access. Registry permissions mode
matters; do not assume ABAC-mode behavior is identical. The template grants only
app pulls, not a separate build role to the operator.

Required provider namespaces are `Microsoft.Resources`,
`Microsoft.App`, `Microsoft.OperationalInsights`, `Microsoft.ContainerRegistry`,
`Microsoft.Storage`, `Microsoft.CognitiveServices`, and
`Microsoft.ManagedIdentity`. **By default, provider checks are read-only**: missing
registrations stop deployment with administrator/manual-registration or explicit
`-RegisterProviders` guidance. An administrator can register them separately, or you
may opt in by appending **`-RegisterProviders`** to your deployment command.

In interactive/legacy `-ConfigPath` mode, this is an invocation-only switch, not
a legacy JSON key or process/azd environment setting. In `-ConfigFile` mode,
`RegisterProviders` is an explicit JSON boolean retained in the resolved snapshot;
an explicit CLI true/false overrides it. With effective permission, registration requests
are limited to these required namespaces that are not already `Registered` or
`Registering`. In opt-in mode, `Registered` is skipped, existing `Registering` is
waited on without another request, and `Unregistering` fails rather than being
reversed. Without the switch, any required provider not yet `Registered` stops
deployment immediately after authentication. No unnecessary or unrelated registrations are requested. Every provider
read/write explicitly passes the selected `--subscription`; the script does not
switch accounts, sign in, activate PIM, grant prerequisite roles, or unregister providers.

Registration requires subscription-level `<namespace>/register/action` permission
(normally subscription Owner/Contributor); policy may still block it. It runs only
after authentication, selected-target/group approval, effective deployment-permission
checks and the manual `MODELS VERIFIED` confirmation, **before azd environment creation
or provisioning**. Readiness polling defaults to **61 checks, 10 seconds apart**:
up to 10 minutes of delays, with CLI request time additional. Registration-request
or status-read failures, polling exhaustion, or a failed final readiness check stop
provisioning. Registration is **subscription-wide**: completed requests remain after
failures and teardown; shared providers are never unregistered.

Provisioning still creates the template's planned scoped role assignments, which
can take time to propagate after ARM succeeds.

## 3. Install local dependencies explicitly

Choose one preparation path. The deployment script does not install dependencies
or run full local validation automatically.

Both setup scripts honor an activated virtual environment via `VIRTUAL_ENV`, with
any directory name or path, including outside the repository. Without an active
environment, they create/reuse the repository-root `.venv`; setup never uses the
backend-local fallback. The selected interpreter must be **exactly Python 3.12**.
A missing, broken, incomplete, or wrong-version selected environment fails without
silent fallback, replacement, or global installation. System Python 3.14 can remain
the default alongside an installed 3.12.

### Deployment only: Python dependencies

The deployment performs a **local Python SDK dependency/import preflight**.
It no longer creates or reconciles a Foundry Agent. Remote builds do not replace
this prerequisite check.
From the repository root, run the dedicated
[scripts/setup-deployment.ps1](../scripts/setup-deployment.ps1):

```powershell
pwsh -NoProfile -File .\scripts\setup-deployment.ps1
```

Only when no environment is active and the default root environment is missing,
the helper tries `py -3.12`, then `python3.12`, then `python` (only if it is 3.12).
You can explicitly select an already-installed launcher for that creation step:

```powershell
pwsh -NoProfile -File .\scripts\setup-deployment.ps1 `
	-PythonExecutable 'C:\Path\To\Python312\python.exe'
```

`-PythonExecutable` is ignored when an active or existing root environment is
selected; it cannot override or repair that environment.

The helper:

- Uses the **activated virtual environment**, or creates/reuses the default root
	environment when none is active; never modifies the global Python installation.
- Refuses a selected environment using 3.14 (even with an explicit 3.12 launcher).
	Review/migrate it manually instead of overwriting it.
- Installs [scripts/requirements-deployment.txt](../scripts/requirements-deployment.txt):
	the Foundry/identity SDKs and necessary settings/auth/HTTP support libraries only.
	**No FastAPI, Uvicorn, pytest, Ruff, Node.js, or npm is requested.**
- Checks installed dependencies and imports the backend client module without
	creating clients, authenticating, or calling Azure.

Python 3.12 must include venv/pip. A reused environment without pip fails with a
repair message rather than silently installing into a backend/global environment.
This is **setup only**: it does not create an agent, azd environment, or Azure
resources. No Agent creation step runs during deployment. Repeated setup
reuses the environment; if development packages already exist, they are not removed.
Package installation needs access to the configured package registry; pip uses
isolated mode to ignore user-level settings and environment variables.

You may omit frontend local setup and full local validation when using an existing/supplied credential hash. That
does **not** prove tests passed: run the full checks on a suitably equipped machine
before relying on the deployment. No Docker Desktop is needed. The unchanged command with plaintext `-Username`/`-Password` still requires local Node.js 22.13+ and installed frontend dependencies for hashing.

### Local development and full validation: Python plus Node.js

With Node.js/npm installed, run from the repository root:

```powershell
pwsh -NoProfile -File .\scripts\setup-local.ps1
```

The helper uses the **activated** Python 3.12 environment or creates/reuses the
default root environment, installs the pinned backend development requirements,
and runs frontend `npm ci`. It never authenticates or deploys. To choose an installed
launcher only when creating a missing default root environment:

```powershell
pwsh -NoProfile -File .\scripts\setup-local.ps1 -PythonExecutable 'C:\Path\To\Python312\python.exe'
```

Both setup scripts share the selected environment; the full setup adds backend/dev
tools and frontend dependencies if you later need them. Deployment/validation use
the shared `Get-RootPython` resolver: active `VIRTUAL_ENV` first, otherwise root
`.venv`, then existing `apps/backend/.venv` only when the root environment is absent.
An existing incomplete selected environment fails rather than falling back; no
dependencies are installed implicitly. **Keep a nondefault environment activated
for subsequent deploy/validate commands.** Opening a new terminal or changing to
the repository directory alone does not activate it. Follow the
[execution-policy guidance](local-development.en.md#windows-execution-policy) if a
script is blocked; do not silently bypass policy.

## 4. Authenticate both CLIs manually

```powershell
Set-Location '<repository-path>'
az login --tenant '<tenant-id>'
az account set --subscription '<subscription-id>'
azd auth login --tenant-id '<tenant-id>'
azd auth login --check-status --no-prompt
```

Use the **same interactive human user and tenant** for `az login` and
`azd auth login`. Root deployment uses Azure CLI for operator object ID, target/model checks and readiness, while azd manages provisioning/deployment. Standalone PDF utilities also use CLI credentials for uploads and Search tokens; root deployment does not call those utilities.
They check azd login status, not cryptographic equality of the two signed-in users;
same-user/tenant selection remains an operator responsibility. Service-principal
and managed-identity operator logins are not supported by the interactive/legacy
path. `-ConfigFile` supports the authenticated service-principal path described
in section 1; do not substitute its client ID for the verified principal object ID.

**Optional, manual alternative:** if your installed azd exposes `auth.useAzCliAuth`
in `azd config options`, a user may explicitly choose:

```powershell
azd config options
azd config set auth.useAzCliAuth true
```

This is a **global user setting**, not environment-local configuration. It changes
how other azd projects authenticate too. It is not required when using separate
same-user azd login; scripts never set/unset it, change the CLI active account, or
start an interactive login for you.

## 5. Create a private configuration copy

Copy [../infra/environments/poc/config.example.json](../infra/environments/poc/config.example.json)
to a sibling local copy:

```powershell
Copy-Item .\infra\environments\poc\config.example.json .\infra\environments\poc\config.local.json
```

This section and its example below describe only the optional legacy `-ConfigPath` input format; the current noninteractive route uses the shared/resolved configuration described in section 1.

The destination is ignored at any depth. Edit it locally; do not overwrite the
shared example or add secrets. The example deliberately leaves `subscriptionId`,
`resourceGroupName`, `allowedFrontendIpCidr`, `chatModelName`, and `chatModelVersion`
blank. Retain the recognized keys exactly; unknown keys fail validation.

| Configuration | Meaning / example defaults |
| --- | --- |
| `environmentName`, `resourceGroupName`, `subscriptionId`, `location` | Explicit target. `poc` and `japaneast` are example values only. |
| `allowedFrontendIpCidr` | Legacy name for Storage-only operator egress. Required in restricted Storage mode; may remain empty in identity mode. No automatic lookup or `/0` fallback. |
| `chatModelName`, `chatModelVersion` | Required explicit model selection. |
| `chatModelDeploymentName`, `chatModelSku`, `chatModelCapacity` | `chat`, `GlobalStandard`, `10`; verify availability/quota. |
| `embeddingModelName`, `embeddingModelVersion`, `embeddingModelDeploymentName`, `embeddingModelCapacity`, `embeddingDimensions` | `text-embedding-3-small`, `1`, `embedding`, `10`, `1536`; dimensions must match the selected model/index. |
| `searchSku` | Compatibility-only input: warns and is ignored; not passed to ARM or new resolved files. |
| `containerMinReplicas`, `containerMaxReplicas` | Frontend settings; CLI defaults/gate remain `0` / `1` or `1` / `1`. Backend is independently fixed at one always-on replica for local analysis jobs. |

Mappings are implemented in [../scripts/common.ps1](../scripts/common.ps1) and
[../infra/main.parameters.json](../infra/main.parameters.json). Explicit target
parameters override config; config overrides retained non-target settings. Required
missing values are prompted. A missing group parameter is prompted on first use,
with the configured group offered as a suggestion; a retained target is reused.
Root [.env.example](../.env.example) is **not** deployment configuration.

## 6. Run the future deployment command

Use the same noninteractive command shown above after manual Python 3.12 deployment-only dependency setup, CLI/extension/Bicep preparation and both CLI logins. Deployment neither installs prerequisites nor initiates login. No page-ingestion dependency setup is part of this route.

Prepare shared credentials using the [Basic authentication guide](basic-auth.en.md)
before deployment. For masked local entry, run `. .\scripts\common.ps1` and
`Initialize-FrontendBasicAuth` yourself in the same PowerShell process, then run
the deployment command below. Never supply credentials through documentation/chat,
configuration JSON or logs. Chat and embedding region/model/version/SKU/capacity and quota still require operator approval; a CU description deployment is not needed.

After replacing all placeholders and completing the local configuration:

```powershell
Set-Location '<repository-path>'
pwsh -NoProfile -File .\scripts\deploy.ps1 `
	-EnvironmentName 'poc' `
	-ResourceGroupName '<selected-resource-group>' `
	-SubscriptionId '<subscription-id>' `
	-Location '<azure-region-code>' `
	-ConfigPath '.\infra\environments\poc\config.local.json'
```

**Optional:** append `-RegisterProviders` to this command only if you intend to
request the subscription-wide registrations described in section 2 for this invocation.

The script asks for the exact phrase `MODELS VERIFIED`; this acknowledges manual
availability/quota/cost checks, not an automated model certification.

### Windows usernames containing parentheses or non-ASCII characters

The deployment wrapper automatically works around affected azd Bicep executable
paths. It copies the already-installed standalone compiler into an ignored,
hash-verified cache under the repository's `.azd/tools/bicep` directory and applies
`AZD_BICEP_TOOL_PATH` only while running azd tool commands. Your existing
`AZD_CONFIG_DIR`, authentication, and user/machine environment settings are preserved.
The repository must have a plain, writable ASCII path without spaces or parentheses;
otherwise the script stops with manual compiler-path guidance. No compiler is
downloaded by the workaround. This does not change direct azd commands outside
the scripts; see [Windows tool-path details](../scripts/README.md#windows-profile-paths-and-azds-bicep-executable).

### Existing resource groups and environment isolation

- You may select a new or existing group. An existing group's location must match.
- Matching ownership means **both** `azd-env-name=<environment>` and
	`pdf-rag-template=true` (string). An already matching group is reused without the
	unowned-group adoption gate.
- An unowned existing group requires adding `-AllowExistingResourceGroup` to the
	command **and typing its exact existing name**. A different environment marker
	is always refused.
- Incremental provisioning does **not delete unrelated resources**, but can update
	**same-named template resources and group tags**. Review collisions first. Image
	recovery also refuses unknown/ambiguous Container Apps; the adoption switch does
	not bypass that safety check.
- An existing azd environment pins subscription, location, and resource group with
	`RAG_TARGET_*` markers. Conflicting parameters/config fail. Use a separate new
	environment for a different target; do not edit/remove markers to repoint it.
- Ownership tags are identification, **not an authorization barrier or protection
	against whole-group teardown**.

## 7. Understand the exact sequence

[../scripts/deploy.ps1](../scripts/deploy.ps1) owns the ordered operation:

1. Reject obsolete PDF/CU inputs, then check required files, local Python 3.12 deployment SDK dependencies, CSV, user/tenant/subscription,
	 selected-target/group approval, effective deployment permissions and explicit CIDR.
	 Require the manual `MODELS VERIFIED` confirmation, then check/wait for provider
	 readiness and, only with `-RegisterProviders`, request missing required registrations.
	 Complete this gate before azd environment creation or provisioning; any
	 registration-request, status-read or final readiness failure stops provisioning.
2. For existing apps, read live/ready revisions, validate template names/tags, ACR
	 ownership, single-container/single-revision state, ports, and image origin.
	 Recover serving images into `SERVICE_BACKEND_IMAGE_NAME` /
	 `SERVICE_FRONTEND_IMAGE_NAME` **before provision**, even if local values exist.
	 A failed newer revision uses its latest-ready image; unresolved states fail closed.
3. Select/create the local azd environment and persist nonsecret settings. Invoke
	 **`azd provision` exactly once**.
4. Provision Foundry/model, Storage and non-Search roles/outputs without a Search service or connection. Do not delete existing resources. Skip PDF enumeration, `pypdf`, document upload, Search configuration/indexing and CU probes entirely. The CSV is packaged in the backend image and imported into SQLite at HTTP startup.
5. Invoke **`azd deploy --all`**, building/publishing both service images remotely in
	 ACR and deploying their Bicep-controlled revisions. No `azd up`, lifecycle hooks,
	 second provision, or separate ACR image build is part of the orchestrator.
6. Verify backend latest-ready revision, real image and port/probes, Foundry project/chat deployment environment settings, a nonempty GUID for the backend MI client ID, and CSV/DB paths. Verify frontend real image, Basic Secret reference, HTTPS `/health` returning `ok` and Basic challenges on protected paths. No inference or authenticated HTML/JS functional test is part of these automated checks.

### Bootstrap is not the application

The first empty-image provision uses the official
`mcr.microsoft.com/k8se/quickstart:latest` image on **port 80**, probing **`/`**.
The per-service azd parameter files require nonempty published image variables.
Service deployment updates **image + target port + probes together**: backend
**8000** with readiness **`/ready`** and startup/liveness **`/health`**, frontend **8080 `/health`**, with no CMD override. Recovered real
images keep the real ports on later provisions; only the exact placeholder/absent
app maps to empty initial image state. A placeholder returning HTTP 200 does not
pass final real-application checks.

The backend is internal; `/ready` checks SQLite readiness and is not proxied by Nginx. Analysis input, database and job paths are `/app/data`, `/app/data/sales.db` and `/app/data/analysis-jobs`; `AZURE_CLIENT_ID` is the backend user-assigned MI client ID, not the operator client ID or principal/object ID. Deployment validates the container contract without fetching the MI resource or making Foundry/model, Language, Search or Storage data-endpoint requests. Do not use a nonexistent `/api/ready` or interpret health as effective RBAC or inference proof.

## After deployment

Use the printed `FRONTEND_URL` from the permitted network. A first real question
is a **separate approved, chargeable manual test**: authenticate with the intended Basic credentials, submit an analysis job, check retries/cancellation, and compare computed metrics, tables and graphs with the sales data. Authenticated HTML/JS delivery and wrong-credential rejection are also separate acceptance checks. Root readiness never sends a paid model request. No deployment or live model-quality acceptance was performed for the analysis change.

Failed stages leave already-created resources in place; there is no automatic
rollback or cleanup. For retries, app-only redeployment, indexing, diagnostics, and
dangerous **full-group deletion**, continue with [docs/operations.md](operations.en.md).
