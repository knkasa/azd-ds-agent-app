# Local Development

[日本語](local-development.md) | English

## Current Benefit Search: developer launch references

The default UI is a **Japanese chat plus a nine-column table of at most 20 services**.
Python **3.12** / FastAPI hosts an Agent Framework `Agent` and `OpenAIChatClient`, reusing the existing async
Foundry `AIProjectClient.get_openai_client()`. `MCPStdioTool` starts only the reviewed local FastMCP subprocess;
its standard-library `sqlite3` queries are read-only. Local execution describes HTTP/MCP/SQLite, **not offline model inference**.
The detailed source of truth is the [development/API guide (Japanese)](service-recommend-development.md).

### Preparation and local launch sequence

1. Prepare PowerShell **7+**, Python **3.12.x**, and Node.js **22.13+** with npm.
	Refer to the existing [setup helper](../scripts/setup-local.ps1), [backend development dependencies](../apps/backend/requirements-dev.txt)
	and [frontend dependencies](../apps/frontend/package.json). Confirm the intended virtual environment;
	dependency downloads use package registries, but no database server, Docker or Azure provisioning is needed.
2. Supply the process settings below to the backend. Dotenv is not loaded automatically.
	UI startup, DB preparation and legacy search endpoints need no Azure login, but successful default chat needs an existing model,
	approved credentials, permissions and quota.
3. The [PowerShell launcher's](../apps/backend/start.ps1) `-ServiceOnly` switch and [shell launcher's](../apps/backend/start.sh)
	`service` mode are implemented. Both select the service-only `src.preview:app` entry point in [preview.py](../apps/backend/src/preview.py).
	Without service-only selection, the default remains the legacy RAG-enabled `src.main:app`.
4. Refer to the [frontend launcher](../apps/frontend/start.ps1) in a separate terminal and use the Vite development server.
	Open <http://127.0.0.1:5173>; the API is <http://127.0.0.1:8000> and interactive API documentation is
	<http://127.0.0.1:8000/docs>. Vite proxies `/api` unchanged. The static preview server is not the normal API-proxy substitute.

| Setting | Current service-chat purpose |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT` | Existing Foundry HTTPS project endpoint; required for real conversation. |
| `CHAT_MODEL_DEPLOYMENT_NAME` | Existing compatible model deployment; required for real conversation. |
| `AZURE_CLIENT_ID` | Normally unset locally for Azure CLI-only authentication; approved user-assigned MI client ID in Azure. |
| `SERVICE_SEARCH_DATA_PATH` | CSV input for legacy service search. Supply your own CSV; the old service sample is no longer bundled. |
| `SERVICE_SEARCH_DB_PATH` | Optional writable SQLite destination. The generated DB follows the [default path definition](../apps/backend/src/service_catalog.py) and is Git-ignored. |
| `RAG_REQUEST_TIMEOUT_SECONDS` | Overall Agent budget, default 120 seconds; browser budget 150 seconds. No automatic retry of paid runs. |
| `DIAGNOSTICS_ENABLED` | Normally false; service-only mode disables diagnostics tasks. |
| `AZURE_AI_PROJECTS_CONSOLE_LOGGING`, `AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING` | Leave unset or false. |

Service chat needs **neither Search index, Language nor PDF Storage settings** and does not apply the RAG PII detector.
Startup does not log in, grant RBAC or deploy models. A local `AZURE_CLIENT_ID` selects managed identity without CLI fallback;
do not copy the cloud app's identity into the local process. `VITE_*` values are public, never secrets.
Normally keep `VITE_API_BASE_URL` empty; `LOCAL_BACKEND_ORIGIN` changes the local Vite proxy target when required.

### Startup and conversation boundaries

- Every HTTP startup validates the authoritative CSV and transactionally replaces SQLite's `services` table.
  It preserves exactly 11 original camelCase columns, with categories/regions/tags as JSON TEXT.
  MCP opens the same DB read-only using per-operation connections; it never imports CSV. CSV changes take effect after restart.
- Service-only `/ready` checks the DB; `/health` is liveness. Neither certifies model authentication or inference.
  The inherited `src.main:app` RAG readiness contract is separate.
- `POST /api/service-search/chat` accepts `message` and optional `conversation_id`, returning `reply`, `conversation_id`,
  nullable `table_update`, and `request_id`. Only the current run's last validated actual search updates the table.
  `null` leaves it unchanged; a successful zero-row search clears it. No frontend CSV/all-row preload or card/detail-dialog flow remains.
- `requiredPoints=NULL` displays “-”; zero means points-free. JPY price is separate: no conversion, deduction or consumption rule is assumed.
- Process-local `AgentSession` history has a 30-minute idle TTL, at most 64 sessions and 30 turns each; restart expires it.
  Browser history/ID are memory-only. The UUID is a demo continuation capability, not personal authentication or the shared Azure Basic login.
  Provider storage is disabled with `store=False`; question bodies are not logged by default.

**Keep unauthenticated local Vite/API listeners loopback-only. Do not enter sensitive information.**
Final full-backend/frontend and other local tests, plus frontend type checking/build, passed; see [final local verification (Japanese)](service-recommend-development.md#final-local-verification) for counts, conditions and the existing formatting warning.
Browser display checks used route-stubbed synthetic data, not actual Agent HTTP browser E2E or Foundry inference.
No live Azure/model calls, execution of the current Docker container, or deployment of the current implementation were performed.
The existing [preview deployment path (Japanese)](service-search-deployment.md) still does not provision Foundry or models.

## Legacy PDF RAG launch and configuration below

The following Search, Language, PDF and `src.main:app` examples concern the retained **PDF RAG path only**,
not prerequisites for default Benefit Search chat. The default UI does not call the legacy RAG screen.
Real RAG answers require an existing project, populated index, chat deployment, quota and user permissions including Language access.
These retained references are not live-model or deployment acceptance evidence for current Benefit Search.

## Prerequisites and dependency setup

For local JSON logs, rotating files, and queryable error history, see
[backend diagnostics](../apps/backend/README.md#error-diagnostics).
Local log/history diagnostics require no Azure login or API key; live chat retains
its Azure authentication and retrieval requirements. Restart the backend to load
changed settings. Console logging is the default; set
`LOCAL_DIAGNOSTICS_ENABLED=true` to enable optional local files and SQLite history.
Use the history viewer's `--env-file .env` option when that file configures the log directory.

The separate administrator dashboard is different: `DIAGNOSTICS_ENABLED` defaults
false and enabling it requires a diagnostics Basic secret, workspace/backend
settings, Storage/Foundry/model configuration and approved Azure CLI permissions.
Vite does not authenticate its page shell; the backend still authenticates its API.
The worker can incur Azure query/model charges without a dashboard visit. Keep it
disabled for offline development; see [diagnostics operations](operations.en.md#diagnostics-dashboard).
Never place its secret in `VITE_*` variables or the dotenv reference file.

Use PowerShell **7+**, Node.js **22.13+** with npm, and Python **3.12**. Azure CLI is
needed for real local chat, Azure diagnostics or operator tasks; azd **1.35.1+** and a preinstalled
Bicep compiler are needed for the full deployment/validation workflow. Docker
Desktop is unnecessary for local Python/Vite use and the remote ACR deployment path.

From the repository root:

```powershell
Set-Location '<repository-path>'
pwsh -NoProfile -File .\scripts\setup-local.ps1
```

The setup helper honors an activated virtual environment via `VIRTUAL_ENV`, with
any directory name/path, including outside the repository. Without an active
environment, it creates/reuses the repository-root `.venv`; setup never uses the
backend-local fallback. The selected Python must be **exactly 3.12**. A missing,
broken, incomplete, or wrong-version selected environment fails without silent
fallback, replacement, or global installation. To select an installed launcher
only when creating a missing default root environment, add
`-PythonExecutable 'C:\Path\To\Python312\python.exe'`; it is ignored when an active
or existing root environment is selected. The helper installs
[../apps/backend/requirements-dev.txt](../apps/backend/requirements-dev.txt), and
runs `npm ci` against [../apps/frontend/package-lock.json](../apps/frontend/package-lock.json).
Installation accesses package registries; it performs **no Azure commands or login**.

If you only want to deploy, use [scripts/setup-deployment.ps1](../scripts/setup-deployment.ps1)
instead. That helper uses the same environment-selection rules for SDK/support packages,
but **not** FastAPI, frontend packages, pytest, or Ruff. Run the full setup above
before trying to run the backend locally or the complete validator; deployment-only
setup does not prepare those tools. Existing global Python 3.14 can coexist with
the Python 3.12 used by this project.

Deploy/validate use the shared `Get-RootPython` resolver: active `VIRTUAL_ENV` first,
otherwise root `.venv`, then existing `apps/backend/.venv` only when the root
environment is absent. An incomplete selected environment fails rather than falling
back; nothing is moved, replaced, or implicitly installed. Keep a nondefault
environment activated for subsequent deploy/validate commands; opening a terminal
or changing directory alone does not activate it. The backend start helper
does not consult `VIRTUAL_ENV`: it prefers a valid root Python 3.12 environment,
otherwise can create/use its own backend-local environment and installs pinned
requirements. For a custom activated environment, use its interpreter directly
as described below. The frontend helper installs packages
when dependencies are missing. For a start with **no implicit installation**, use
the direct commands below after explicit setup.

## Backend process environment

Root [../.env.example](../.env.example) documents **nonsecret runtime variables**.
Copying it to a dotenv file alone has no effect: Pydantic explicitly sets
`env_file=None`, and the root file is not a Vite environment file either. Set
process variables in the **same terminal that launches the backend**, then restart
after changes. Do not dot-source a dotenv file as PowerShell or import arbitrary
azd values into the process.

```powershell
$env:AZURE_AI_PROJECT_ENDPOINT = 'https://<account>.services.ai.azure.com/api/projects/<project>'
$env:AZURE_SEARCH_ENDPOINT = 'https://<search-service>.search.windows.net'
$env:AZURE_SEARCH_INDEX_NAME = '<populated-page-index>'
$env:CHAT_MODEL_DEPLOYMENT_NAME = '<chat-deployment>'
$env:AZURE_LANGUAGE_ENDPOINT = 'https://<foundry>.cognitiveservices.azure.com'
$env:SEARCH_QUERY_MODE = 'hybrid'
$env:CITATION_ALLOWED_HOSTS = '<source-account>.blob.core.windows.net'
$env:AZURE_AI_PROJECTS_CONSOLE_LOGGING = 'false'
$env:AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING = 'false'
Remove-Item Env:AZURE_CLIENT_ID -ErrorAction SilentlyContinue
```

Replace every placeholder with the existing project, populated Search index, chat
deployment and the same Foundry account's Language root endpoint. No Agent name is
used by this HTTP runtime. Leave `AZURE_CLIENT_ID` unset/empty locally: the backend
uses `DefaultAzureCredential` restricted to
**Azure CLI only**, not environment secrets, interactive login, azd credentials,
or a managed-identity probe. For real chat, sign in manually with `az login` and
select the correct CLI subscription as described in [deployment](deployment.en.md).
An existing user needs project/model access, **Search Index Data Reader** on Search,
and **Cognitive Services User** on the **Foundry account** for Language. Project
roles or ARM Contributor alone are not sufficient. If the account grant is missing,
reviewed provisioning/granting and RBAC propagation are required before live chat; see
[configuration and deployment](input-guardrail.md#configuration-and-deployment).
Query vectorization also requires the Search identity's
embedding permissions; local UI startup does not configure any of these roles.

| Runtime variable | Behavior |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT` | Required for config readiness/chat; HTTPS project endpoint ending in `/api/projects/<project>`. |
| `AZURE_SEARCH_ENDPOINT` | Required public-Azure HTTPS Search endpoint `https://<search>.search.windows.net`. |
| `AZURE_SEARCH_INDEX_NAME` | Required existing populated Search index. |
| `CHAT_MODEL_DEPLOYMENT_NAME` | Required existing model deployment supporting structured Responses; an Agent name is not a substitute. |
| `AZURE_LANGUAGE_ENDPOINT` | Required `https://<foundry>.cognitiveservices.azure.com` account root, not a project/OpenAI URL; optional trailing slash only, no port, credentials, query or fragment. |
| `SEARCH_QUERY_MODE` | Only `hybrid`; default `hybrid`. |
| `CITATION_ALLOWED_HOSTS` | Comma-separated **exact DNS hostnames**, case-normalized; no scheme, port, path, wildcard, or IP. Empty or any invalid entry removes citation URLs without disabling chat. Use the actual source Blob hostname for PDF preview. This does not grant document access. |
| `AZURE_CLIENT_ID` | Optional user-assigned MI **client UUID**, not principal/object ID. If set, explicit ManagedIdentityCredential is used with no CLI fallback; ACA supplies it through Bicep. |
| `AZURE_AI_PROJECTS_CONSOLE_LOGGING`, `AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING` | Leave unset or false. Setting either true fails configuration readiness to prevent payload disclosure. |

The detector is mandatory, checks only the current question and runs before
constructing `PlannerWriterWorkflow` or calling Planner/Search/Writer. There is
no enable/disable switch or threshold setting. A detection (even low confidence)
returns 400 `input_pii_detected`; detector failure/incomplete results/warnings/timeout
return 503 `input_guardrail_unavailable`, with no Planner/Search/Writer call. The overall
deadline can instead return 504. `/ready` checks configuration, including Language,
without a token or live service call; it does not verify RBAC or detector availability.
Each check makes prebuilt `LanguageDetection` then explicit-language PII, never PII
`auto` or an English/API-version fallback. Both analyses use `2026-05-15-preview`
and `loggingOptOut=true`; token acquisition, both calls, reads, parsing and response
closure share one fixed 15-second budget within the overall deadline. HTTP 200 alone
is not analysis success. Planner-produced queries, documents, generated output,
source metadata and PDF preview are not scanned.

After the check, the request-local Agent Framework workflow runs Planner →
controlled Search → Writer. Planner and Writer share the same **5 model slots per
process**; the default **2 guardrail slots** are separate from **2 Search slots**,
with **10 admitted requests**. Both Language calls share one guardrail slot. The
framework's instrumentation is explicitly disabled process-wide. Its dependencies
are included in the pinned backend requirements; the detector adds no separate
package. See [workflow, planner fallback and Writer validation](../apps/backend/README.md#option-2-planner--controlled-search--writer).
See [policy and privacy limits](input-guardrail.md).

For real PDF previews, additionally set `PDF_PREVIEW_ENABLED=true`,
`AZURE_STORAGE_ACCOUNT_NAME`, and `AZURE_STORAGE_CONTAINER_NAME` to the original
source storage, and ensure the local CLI user has container Blob Data Reader and
network access. Preview is disabled by default in runtime settings; supplying only
chat variables does not enable it. See the [complete runtime settings](../apps/backend/README.md)
for optional retrieval, preview, and diagnostics limits. No service-managed Agent
name is used by the current runtime.

### Option: map selected local azd values

For an **already provisioned** environment, the following future operator command
reads local azd state into memory and maps selected runtime values; it does not
authenticate, provision, or print the full environment:

```powershell
$raw = azd env get-values --environment 'poc' --output json --no-prompt
if ($LASTEXITCODE -ne 0) { throw 'Cannot read the selected azd environment.' }
$values = ($raw -join "`n") | ConvertFrom-Json -AsHashtable
$env:AZURE_AI_PROJECT_ENDPOINT = [string]$values['AZURE_AI_PROJECT_ENDPOINT']
$env:AZURE_SEARCH_ENDPOINT = [string]$values['AZURE_SEARCH_ENDPOINT']
$env:AZURE_SEARCH_INDEX_NAME = [string]$values['AZURE_SEARCH_INDEX_NAME']
$env:CHAT_MODEL_DEPLOYMENT_NAME = [string]$values['CHAT_MODEL_DEPLOYMENT_NAME']
$env:AZURE_LANGUAGE_ENDPOINT = [string]$values['AZURE_LANGUAGE_ENDPOINT']
$env:SEARCH_QUERY_MODE = 'hybrid'
$env:CITATION_ALLOWED_HOSTS = [string]$values['CITATION_ALLOWED_HOSTS']
Remove-Item Env:AZURE_CLIENT_ID -ErrorAction SilentlyContinue
Remove-Variable raw, values
```

Do not import the cloud app's managed-identity client ID into a local process or
use `Invoke-Expression` on an exported environment. Provisioning generates the
Language root azd output; an older environment may lack it until updated. Bicep
also supplies it to backend containers on provisioning and app-only deployment,
without a new deployment-config parameter. Initial guardrail adoption in environments
missing endpoint wiring/account grants needs reviewed provisioning, RBAC propagation
and the original backend/frontend rollout; app-only deployment does not add grants.
The Option 2 workflow itself needs no new resources/environment variables and does
not change Content Understanding ingestion. The recorded 2026-11-06 backend-only
Language fix used the earlier non-Planner image; it does not validate or deploy this
combined workflow. Backend rollout/live acceptance remain separate authorized actions.
Configuration references alone do not certify live credentials, RBAC propagation or deployment acceptance.

## Launch in two terminals

**Terminal 1 — backend**, after setting its environment, from repository root:

The direct command below assumes the default root virtual environment. If setup
used a nondefault activated environment, use that environment's interpreter instead
of the fixed root path shown here.

```powershell
Push-Location .\apps\backend
try {
	& ..\..\.venv\Scripts\python.exe -m uvicorn src.main:app --host 127.0.0.1 --port 8000 --no-access-log
} finally { Pop-Location }
```

If only the backend-local environment exists, use its interpreter instead. For
convenience, `pwsh -NoProfile -File .\apps\backend\start.ps1` handles environment
selection/installation. It does not configure Azure resources or ingest documents.

**Terminal 2 — frontend**, from repository root:

```powershell
Push-Location .\apps\frontend
try { npm.cmd run dev } finally { Pop-Location }
```

Alternatively use `pwsh -NoProfile -File .\apps\frontend\start.ps1`. Open
<http://127.0.0.1:5173>. Vite proxies `/api` unchanged to
<http://127.0.0.1:8000>; using the proxy avoids a new CORS policy. Backend interactive
API docs are at <http://127.0.0.1:8000/docs>. An unconfigured backend starts, but
`/ready` and chat return generic 503s. `/health` stays local and does not authenticate.

The frontend defaults `VITE_API_BASE_URL` to empty for same-origin requests. Do not
put an internal ACA hostname in browser configuration. Any `VITE_*` value is public
build-time JavaScript, **never a secret**. `BACKEND_ORIGIN` is instead a production
Nginx **container-startup** setting and is not needed by Vite. `npm run preview`
does not configure an API proxy; use the development server for the normal local
API workflow. It is not the production Nginx server.

## Synthetic PDF Preview Without Azure

Runtime settings default to PDF preview disabled; deployment configuration can
explicitly enable it. For a local check,
the separate loopback-only [synthetic harness](../apps/backend/tests/preview_demo.py)
injects in-memory Foundry/Search/Blob doubles into the real application. It creates
no Azure clients and uses no real documents, credentials, or company policy.
It is not included in the production app or backend image. Do not expose it on
an external interface or use its answers as business information.

After dependency setup, run from the repository root in two PowerShell terminals:

```powershell
# Terminal 1: synthetic backend; the port must be free.
.\.venv\Scripts\python.exe .\apps\backend\tests\preview_demo.py --port 8011
```

```powershell
# Terminal 2: build and serve with the production-equivalent browser CSP.
# These are local development process settings only, not Azure environment changes.
$env:LOCAL_BACKEND_ORIGIN = 'http://127.0.0.1:8011'
npm.cmd --prefix apps/frontend run build
npm.cmd --prefix apps/frontend run preview -- --port 5174 --strictPort
```

Node/npm may be under `C:\tools` on Windows; add that directory to the terminal's
PATH when necessary. Open <http://127.0.0.1:5174>, submit any nonempty question,
and open the returned PDF sources. The synthetic response has three cases:

- An explicit indexed page: opens page 2 of the three-page synthetic guide.
- URL-only candidates: opens the same PDF on page 1 with no page assignment.
- Stale indexed page 99: warns that the page is outside the PDF and opens page 1.

Check next/previous/page input, zoom, Escape, focus return, and mobile layout.
The preview has no download or fit-width control, and its header shows only the
document title. Closing/retrying destroys the old PDF worker/loading task. There is no
browser-storage cache of document bytes. Stop each server with Ctrl+C; no cleanup
of Azure resources is needed. To use different ports, update `--port` and
`LOCAL_BACKEND_ORIGIN` together; do not terminate a preexisting server.

For real documents, use the normal backend entry point and explicitly configure
the nonsecret preview variables in [../.env.example](../.env.example). The runtime
needs Search Index Data Reader and Storage Blob Data Reader plus network access.
This implementation does not grant roles or alter firewalls. Historical Blob 403s
and later successful checks apply to their recorded deployments, not to every
current configuration. Same-origin delivery is
required; do not set a cross-origin `VITE_API_BASE_URL` for PDF preview.

This is a shared-corpus PoC, not per-user document authorization. Search keys,
categories, and hidden UI buttons are not access-control mechanisms. Keep preview
disabled for mixed-entitlement/confidential corpora until user/document checks
are added. Details and known limits are in the
[implementation record](pdf-preview-implementation-plan.md).

## Offline validation

After explicit setup and Bicep installation, the repository's full local entry point is:

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
```

It parses authored PowerShell/JSON, checks config/environment/ARM contracts, runs
pure offline script assertions, frontend tests/build, backend pytest/Ruff lint and
format checks, and compiles Bicep **directly to stdout with the installed compiler**.
It does not call Azure, install/download tooling, log in, or alter cloud resources.
Normal ignored test/build artifacts may be generated. It does not currently invoke
the separate infrastructure contract test suite; run that explicitly if desired.

| Mode | Scope |
| --- | --- |
| `-StaticOnly` | Repository syntax/config contracts and pure offline script assertions; no app execution or Bicep compilation. |
| `-ScriptsOnly` | Script syntax/JSON and pure offline helper assertions. |
| `-SyntaxOnly` | Parser-only scan, no helper execution; Windows PowerShell **5.1 supported**. Combine with `-ScriptsOnly` to narrow scope. |

Windows PowerShell 5.1 fallback, subject to execution policy:

```powershell
powershell.exe -NoProfile -File .\scripts\validate.ps1 -SyntaxOnly -ScriptsOnly
```

Syntax success is not PowerShell 7 execution or Azure compatibility. A blocked
entry point has **not** run, even if the file can separately be parsed.

### Focused checks

From the repository root, without installing or contacting Azure. The direct
Python commands assume the default root environment; for a nondefault activated
environment, substitute its interpreter:

```powershell
Push-Location .\apps\frontend
try { npm.cmd test; npm.cmd run build } finally { Pop-Location }

Push-Location .\apps\backend
try {
	& ..\..\.venv\Scripts\python.exe -m pytest -p no:cacheprovider
	& ..\..\.venv\Scripts\python.exe -m ruff check --no-cache src tests
	& ..\..\.venv\Scripts\python.exe -m ruff format --check --no-cache src tests
} finally { Pop-Location }

node --test .\infra\tests\contracts.test.mjs
```

These are independent commands; inspect each exit status. The full validation
helper stops/reports failures rather than treating the last command as proof that
all passed. Infrastructure tests discover existing Bicep in the Azure CLI/azd bin
directories or PATH; `BICEP_CLI_PATH` can select an explicit compiler for that suite.
For an explicit local compile using an already installed azd compiler:

```powershell
& "$HOME\.azd\bin\bicep.exe" build .\infra\main.bicep --stdout
```

An extensionless binary works too; use its actual installed path. The validation
helper also searches `AZURE_CONFIG_DIR/bin` and PATH. No Azure CLI bootstrap,
automatic compiler install, generated ARM file, or global CLI setting is needed.

Tests use mocks/offline contract checks, not a live model. Backend tests block
external socket connections; frontend tests mock Fetch, and shell-specific tests
can skip if neither POSIX shell nor Git Bash is available. See the
[backend test scope](../apps/backend/tests/README.md),
[frontend test scope](../apps/frontend/tests/README.md), and
[guardrail accuracy/privacy limits](input-guardrail.md#privacy-and-verification-limits).
Mocked guardrail tests do not establish live recognition accuracy, RBAC or preview
service availability. See also [verification limits](api-verification.md).
Do not infer test counts/results from
these instructions or from another authoring session.

## Windows execution policy

Inspect `Get-ExecutionPolicy -List` if scripts or the npm PowerShell shim are blocked.
Use `npm.cmd` for npm on Windows. Follow organizational signing/approval policy;
machine/user Group Policy has precedence. No script silently changes policy.

Only if organizational policy explicitly permits a local session adjustment, the
**user** may choose `Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned`
in the current terminal after reviewing the scripts. This is optional and temporary,
not a required setup step or permission to bypass managed policy. Use signed scripts
where required; do not add `-ExecutionPolicy Bypass` to routine commands.
