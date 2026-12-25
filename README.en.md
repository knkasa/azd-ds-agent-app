# webapp-servicerecommend

[日本語](README.md) | English

## Current default: Data Science Assistant

The default frontend and [preview backend](apps/backend/src/preview.py) now analyze the
CSVs listed in [the ontology](sample-data/ontology.json) (the bundled sample is three sales CSVs).
The original service-search and PDF/Search implementations remain separate legacy code.
No Azure deployment or live model inference was performed for this application change.

- **Flow:** prompt → ontology-aware Python/SQL → read-only SQLite → Pandas/scientific analysis →
  validated metrics/tables/charts → a summary grounded in the computed outputs.
  Conceptual questions can receive an explanation without executing Python.
- **Output language:** the model is instructed to use Japanese for explanations, summaries,
  notes, metric labels and table/chart display labels, regardless of the question's language.
  Technical identifiers, original data values and raw debugging errors remain unchanged.
- **Repairs:** at most **10 attempts total**, within **600 seconds overall**, including queueing,
  model generation, execution, repairs, output validation and summarization. Stop on success,
  cancellation, the deadline, or the same error recurring three times. Missing libraries are
  reported to the user/model; **runtime installation is disabled**.
- **Preinstalled:** NumPy, Pandas, SciPy, scikit-learn, statsmodels, Matplotlib, Seaborn, Plotly,
  LightGBM, SHAP, bnlearn, DoWhy, NetworkX and Polars (with pyarrow for pandas conversion).
  [Pinned requirements](apps/backend/requirements.txt) also include process monitoring.
  Plotly returns interactive figure JSON; Matplotlib/Seaborn return PNG. Kaleido/Chrome are not required.
- **Jobs:** `POST /api/analysis/jobs` with `{"question":"Analyze the sales trend"}` returns HTTP 202.
  `GET /api/analysis/jobs/{id}` polls progress/results; `POST /api/analysis/jobs/{id}/cancel`
  cancels execution. Charts use `/api/analysis/jobs/{id}/artifacts/{filename}`.
  Every request requires a random UUIDv4 `X-Analysis-Session` capability, kept private by the UI.
  The shared Basic login and server-only HTTPS backend proxy remain in place.
- **Bounds:** four concurrent jobs and up to ten outstanding jobs (backend 2 vCPU / 4 GiB); 640 MiB monitored Python memory per job;
  128 KiB stdout/stderr; 100,000 SQL rows and 30 seconds per query; previews of 100 table rows;
  at most five charts and 2 MiB per output file. Nonempty structured outputs are required;
  exit code zero alone is not success.
- **Demo limitations:** Python runs in the **same backend container**, with a reduced environment,
  direct interpreter launch, import/operation checks and normal process-tree cleanup.
  This is **not a security sandbox**: Python can circumvent these checks and reach container
  files, network and credentials. Use only trusted users and nonsensitive data.
  Results/approved artifacts are retrievable locally for up to one hour (128 jobs);
  expired files are pruned on startup or when a new job starts.
  A process restart marks unfinished jobs interrupted; container replacement/redeployment can
  lose all local results. Reloading the browser loses its page-local capability/job reference.
- **Deployment contract:** no additional Container Apps. The backend is fixed at **one always-on
  replica**, avoiding scale-to-zero termination and cross-replica polling/artifact failures.
  This incurs idle compute costs on a future deployment. AI Search remains excluded.
  `ANALYSIS_DATA_DIR`, `ANALYSIS_DB_PATH` and `ANALYSIS_WORK_DIR` override local paths;
  defaults are `sample-data`, `.analysis/sales.db`, and `.analysis/jobs`.
  The image uses `/app/data`, `/app/data/sales.db`, and `/app/data/analysis-jobs`.
  The repository-root `.dockerignore` explicitly includes the three sales CSVs and ontology;
  keep these allowlist entries aligned with `Dockerfile.preview` when changing packaged inputs.
  The original `services.csv` has been removed. Legacy service-search utilities require
  their own CSV input; the default application uses the three sales CSVs above.
- **Browser:** progress, attempts, elapsed time, cancellation, explicit errors and reconnection;
  previous results remain visible while a new job runs. Charts use the installed CSP-compatible
  Plotly bundle, never generated HTML. CSP still prohibits inline/evaluated scripts and external
  connections; inline styles and image-only blob/data URLs are allowed for chart rendering.

For local development, install the updated manifests beforehand, set `AZURE_AI_PROJECT_ENDPOINT`
and `CHAT_MODEL_DEPLOYMENT_NAME`, and authenticate Azure CLI. From `apps/backend`, run
`python -m uvicorn src.preview:app --host 127.0.0.1 --port 8000`; from `apps/frontend`, run
`npm run dev`. The retained `-ServiceOnly`/`service` launch switches also select this preview.
Readiness checks data/model configuration without billable inference. Automated analysis tests
use a mocked model but execute real Python/SQL/scientific libraries and validate artifacts.
Statistical validity is not guaranteed merely because generated code executes successfully.

## Historical Benefit Search reference (not the default analysis contract)

Card UI update validation (2026-11-25): 448 backend tests, 635 frontend tests, TypeScript/build and responsive browser checks passed.
The HTTP 403 was resolved with an approved, project-scoped Foundry User assignment. Live model-backed browser search, filter removal, sorting and conversational follow-up passed. No network, key-authentication or deployment changes were made.
See the [current validation record (Japanese)](docs/service-recommend-development.md#card-ui-verification); older records below describe the merged baseline.

This overview is for developers and reviewers. The default UI is a **Japanese chat with service cards and detail dialogs**,
not the inherited PDF RAG screen. Python **3.12** / FastAPI hosts a Microsoft Agent Framework core **1.26.0** `Agent` with
`OpenAIChatClient`, reusing the existing Foundry async `AIProjectClient.get_openai_client()`.
`MCPStdioTool` launches only the reviewed local FastMCP subprocess, which searches SQLite through standard-library `sqlite3`.
Local application execution does **not** mean offline model inference.

- **Data**: legacy service search requires a caller-provided CSV via `SERVICE_SEARCH_DATA_PATH`; no service CSV is bundled.
    HTTP startup validates the CSV and transactionally replaces SQLite's `services` table with exactly the original
    11 camelCase columns. The generated DB uses the [default path definition](apps/backend/src/service_catalog.py)
    and is Git-ignored. `SERVICE_SEARCH_DATA_PATH` overrides the CSV; `SERVICE_SEARCH_DB_PATH` overrides the DB.
    MCP opens the same DB read-only using connections owned by each query.
- **Search**: OR within categories and regions, AND across tags and fields; literal name/summary matching,
    inclusive JPY price bounds and a required-points ceiling. Default ordering is `price_asc`, with
    `price_desc`, `rating_desc` and `popularity_desc` also available. SQL and response validation enforce a **hard 20-row return limit**, with total/truncation metadata.
    See the [CSV/SQLite contract (Japanese)](docs/service-recommend-development.md#csv-sqlite-search).
- **Chat/cards contract**: `POST /api/service-search/chat` accepts `message`, optional `conversation_id` and a structured `action`;
    it returns `reply`, `conversation_id`, nullable `table_update`, authoritative `search_context`, and `request_id`.
    Cards use actual validated `search_services` results. List-only/no-search replies leave results unchanged;
    a successful zero-result search clears them. Removable condition chips and sort selection update server-owned conditions
    and search again through MCP, rather than sorting only the visible rows. Cards retain the 20-row limit and total count.
    Descriptions and tags appear on cards; detail dialogs reuse received data without external detail links.
- **Points**: `benefitPrice` is JPY; `requiredPoints` is a separate purchase requirement. Blank points become `NULL`,
    displayed as unset; zero means points-free. No yen conversion, price deduction or actual points-consumption rule is assumed.
- **Sessions and limits**: process-local `AgentSession` memory has a 30-minute idle TTL, at most 64 sessions and 30 turns each;
    restarts expire it. The opaque UUID is a demo continuation capability, not personal identity or the shared Azure Basic login.
    Provider storage is disabled with `store=False`; question bodies are not logged by default.
    The server budget defaults to 120 seconds and the browser to 150 seconds; paid runs are not automatically retried.
    The framework's six-iteration / 12-function-call thresholds are **best-effort checks after a batch**;
    a batch can exceed them. They are not hard call-count or billing budgets.

Start with [local development](docs/local-development.en.md) and the [detailed implementation/API guide (Japanese)](docs/service-recommend-development.md).
Real conversation requires `AZURE_AI_PROJECT_ENDPOINT`, `CHAT_MODEL_DEPLOYMENT_NAME`, and approved Azure CLI credentials locally
or managed identity in Azure. This path does not require Azure AI Search, PDF storage or the RAG Language configuration;
do not assume it applies the RAG PII detector.

**Implementation/verification boundary**: the [PowerShell launcher's](apps/backend/start.ps1) `-ServiceOnly` switch
and [shell launcher's](apps/backend/start.sh) `service` mode are implemented.
[Dockerfile.preview](apps/backend/Dockerfile.preview) configures a DB destination writable by the non-root app user, but the current container has not been run.
Earlier application-stage full-backend/frontend and other local tests, plus frontend type checking/build, passed; see [final local verification (Japanese)](docs/service-recommend-development.md#final-local-verification) for counts, conditions and the existing formatting warning. The current deployment correction did not rerun the full application suites.
Browser checks used route-stubbed synthetic data, not actual Agent HTTP browser E2E or Foundry inference.
No live Azure/model calls or deployment of the current implementation were performed.
Legacy keyword endpoints and PDF RAG remain separate and are not used by the default UI.

### Historical Azure deployment

The [root deployment procedure](docs/deployment.en.md#noninteractive-deployment-from-one-configuration-file) uses the **same** `-ConfigFile`, `-Username` and `-Password` command to deploy the current shopping app, without a new mode flag. It supersedes earlier statements that this command was legacy-RAG-only and could not deploy Benefit Search.
[azure.yaml](azure.yaml) selects [Dockerfile.preview](apps/backend/Dockerfile.preview) with the repository-root build context; the frontend build path is unchanged.
Root Bicep retains/provisions the Foundry account/project, chat and embedding deployments, Storage and non-Search roles. It no longer creates Azure AI Search, its Foundry connection or Search-specific grants/settings/outputs. Application search uses CSV→SQLite→MCP; deployment performs no PDF upload, CU processing or Search indexing. Legacy PDF/Search utilities and the standalone Search modules remain separate and require independently provisioned Search resources and permissions.

Old Search configuration/azd settings are accepted with a warning for retry compatibility, but omitted from effective app settings and new resolved configurations. Removing declarations does **not** delete existing Search resources, connections or grants in incremental deployments: an existing service keeps incurring charges until separately reviewed and explicitly deleted. Storage and embedding resources remain; resources and builds can still incur charges.

Prepare Python 3.12 deployment dependencies, Azure CLI with the Container Apps extension, azd, Bicep, both CLI logins, model/quota approval and subscription deployment/RBAC permissions beforehand. Deployment does not install dependencies or sign in. PDF preview is disabled; diagnostics is enabled by the deployment workflow when the `DIAGNOSTICS_AUTH` secret is set.
Process-local conversations require `containerMaxReplicas: 1` and `containerMinReplicas: 0` or `1`. A configured/retained maximum of `2` is rejected, not automatically corrected.
Generated names are `env-<random>`, `rg-nakatsukasa-ds-app-<random>-<YYYYMMDDhhmm>` and `DeploymentId=tg-dial-temp-<random>-<YYYYMMDDhhmm>`, sharing eight lowercase hexadecimal characters and one UTC minute stamp for the group/tag. Only the default resource-group prefix changes; explicit and resolved names, including older prefixes, are retained.
**Reusing the shared `AutoGenerateNames: true` configuration creates a new resource group. Reuse the printed resolved configuration and the same Basic credentials for the same target.** Old PDF resolved files require [explicit migration](docs/deployment.en.md#migrating-an-old-pdf-resolved-configuration), not a blind retry.
Readiness checks SQLite health, Foundry/model settings, the MI client ID and HTTPS/Basic protection without inference. Japanese-chat functional acceptance is a separate approved, billable manual test. Root deployment contracts are offline-verified, not evidence of an actual Azure deployment.

The [dedicated preview routes (Japanese)](docs/service-search-deployment.md) remain separate CLIs/workflows and do not create Foundry, models or Search. Continuing an existing preview requires externally connected Foundry settings and MI permissions.

### Replacing the analysis data (any CSVs and ontology)

Replace [ontology.json](sample-data/ontology.json) (fixed file name) and the CSVs it lists in `sample-data/`;
any number of tables works without code changes.

- **Tables:** each `entities` item is one table loaded from `sample-data/<source>.csv` (`source` defaults to `name`).
  CSVs not listed in the ontology are ignored; a listed CSV that is missing fails.
- **Names:** table names, column names and `source` use ASCII letters, digits and `_`, start with a letter,
  are at most 64 characters, are unique case-insensitively and do not start with `sqlite_`.
- **CSV:** UTF-8 (BOM allowed) with a header row containing exactly the ontology `properties` (any order).
- **Types** (`type`): `Integer` (64-bit), `Decimal` (finite number), `String`, `Date` (`YYYY-MM-DD`) and
  `DateTime` (naive `YYYY-MM-DDTHH:MM[:SS[.ffffff]]`, space allowed instead of `T`; `Z` or offsets such as `+09:00` are rejected).
  DateTime values are normalized to `YYYY-MM-DDTHH:MM:SS[.ffffff]` TEXT. Empty cells are NULL.
- **Constraints** (`constraints`): `PRIMARY_KEY` (composite when on several columns), `NOT_NULL` (or `"required": true`),
  `"unique": true`, `MIN:n`/`MAX:n`/`RANGE:a-b` (numeric columns only) and `FOREIGN_KEY:table.column`.
  A foreign key must target its table's only primary-key column or a `unique` column of the same type, and every value must exist.
  Other constraint strings are not enforced; they are passed to the model as context only.
- **Optional:** `description`, `aggregation`, `relationships`, `measures` (DAX removed) and `businessRules` become model context.

Before changing Azure, `deploy.ps1` runs the same load as backend startup into a temporary database and stops with the file, line and column on error.
Locally, run `python -m src.analysis_data ../../sample-data` from `apps/backend`.
Loading happens at backend startup (within the ~50-second startup probe), so about one million total rows is the practical limit with the current configuration (loading is single-threaded).

### Bundled sample: synthetic sales-ontology CSVs

[ontology.json](sample-data/ontology.json) defines a separate sample sales dataset:

| CSV | Data rows | Columns |
| --- | ---: | --- |
| [dim_dates.csv](sample-data/dim_dates.csv) | 730 | Date, Year, Month, Quarter |
| [dim_products.csv](sample-data/dim_products.csv) | 24 | ProductID, ProductName, Category, Price |
| [fact_sales.csv](sample-data/fact_sales.csv) | 5,000 | SaleID, Date, ProductID, Quantity, TotalRevenue |

These are entirely synthetic, seeded random samples (seed `20261221`), not real sales or forecasts.
Dates cover every day of 2025 and 2026, including simulated future dates; `Month` is a zero-padded string (`01`–`12`).
Products use Japanese sample names and the categories 家電, 食品 and 衣料. Monetary values are JPY with two decimal places.
Sales reference valid dates/products and satisfy `TotalRevenue = Quantity × Price`; 40 zero-quantity sales have zero revenue.
Demand has simulated seasonality, product-popularity differences and a higher 2026 sampling weight for analysis experiments.
CSV files are UTF-8 without a BOM. DAX measures are calculations, not additional CSV columns.
The previous `services.csv` sample has been removed (the legacy service-search loader/MCP uses a separate schema).

## Legacy PDF RAG documentation below

The inherited architecture, launch, deployment and stateless-history descriptions below concern **PDF RAG only**,
not current Benefit Search requirements or evidence of the current deployment state.
Legacy RAG source, its Dockerfile and standalone PDF utilities remain; this does not preserve root deployment as a RAG deployment route.

## Original template: Knowledge Assistant

[日本語](README.md) | English

## Overview

A **RAG-based question-answering application** that searches registered documents (PDFs in this configuration) and answers questions based on their contents.
The UI displays answers with source documents and pages, and PDF previews let you inspect the original text.

In addition to the UI and API, this repository includes Azure infrastructure definitions and scripts for document ingestion, deployment and operations.

- **UI and API**: React frontend and Python FastAPI backend.
- **Retrieval and answer generation**: Microsoft Agent Framework, Azure AI Search hybrid search and semantic ranking, and the Microsoft Foundry Responses API.
- **Document ingestion**: Blob Storage, Content Understanding with image descriptions, and an embedding model.
- **Deployment and operations**: Bicep, PowerShell scripts, Azure Container Apps and ACR remote builds.

**Start here**: [Run locally](#quickstart) / [Deploy to Azure](#deploy-to-azure) / [Operations and guides](#detailed-documentation)

## Main Features

- **Document search and Q&A**: narrow the scope by category and receive Japanese answers grounded in relevant documents.
- **Citations and PDF previews**: inspect answer sources and original PDFs at confirmed matching pages.
- **Document ingestion and updates**: extract text, tables and image descriptions from PDFs and make them searchable.
- **Sensitive-input checks**: detection of selected identifiers, financial information or credentials stops retrieval and generation.
- **Administrator diagnostics**: review usage, error trends and AI-generated analysis hypotheses when diagnostics is enabled.

## System Architecture

Questions go through input checks, search-term generation, relevant-page retrieval and grounded answer generation.
Operators ingest PDFs in advance, organizing text, tables and image descriptions into searchable content. At question time, matching pages provide the evidence for answers.

<details>
<summary>Q&A and PDF ingestion flows</summary>

### Q&A

```mermaid
flowchart LR
    UIInput["Browser / React: submit question"] --> API["FastAPI backend"]
    subgraph QA["Backend Q&A workflow"]
        Planner["Planner: generate search terms"] --> Search["Azure AI Search: retrieve and select pages"]
        Search --> Writer["Writer: generate a grounded answer"]
    end
    API --> Guardrail["Azure Language: input PII check"]
    Guardrail --> Planner
    Planner -.-> Model["Microsoft Foundry model"]
    Writer -.-> Model
    Writer --> Result["Answer and sources / PDF preview"]
    Result --> UIOutput["Browser / React: display answer"]
```

### PDF Ingestion

```mermaid
flowchart LR
    PDF["Operator PDFs"] --> Blob["Blob Storage: original PDFs"]
    Blob --> Pages["Physical-page PDFs"]
    Pages --> CU["Content Understanding: text, tables, image descriptions"]
    CU --> Assemble["Join page output / restore original URL and page"]
    Assemble --> Embed["Full-page embeddings"]
    Embed --> Index["Azure AI Search: page-level index"]
```

</details>

The model receives extracted text, not the images themselves at question time. See [architecture](docs/architecture.en.md) for details.

## Quickstart

**Start the UI and API locally. These commands do not create Azure resources or ingest PDFs.**

Requirements: PowerShell **7+**, Python **3.12.x** with venv/pip, and Node.js **22.13+** with npm. Docker Desktop is unnecessary.
**Real answers and PDF previews require a prepared Azure environment, documents, permissions and Azure CLI authentication.** Without these settings, startup and UI interactions work, but questions return configuration errors.

Follow your organization's execution policy and run from the repository root.

1. Install dependencies (package-registry access required).

```powershell
pwsh -NoProfile -File .\scripts\setup-local.ps1
```

2. Start the backend.

```powershell
pwsh -NoProfile -File .\apps\backend\start.ps1
```

3. Start the frontend in a separate PowerShell terminal.

```powershell
pwsh -NoProfile -File .\apps\frontend\start.ps1
```

4. Open <http://127.0.0.1:5173>. The API runs at <http://127.0.0.1:8000>.

See [local development](docs/local-development.en.md) for Azure connection settings and tests. [.env.example](.env.example) is not loaded automatically.
Local access is unauthenticated: **keep it loopback-only and do not expose it externally**.

## Deploy to Azure

The PDF RAG descriptions above are legacy reference material. Current deployment uses the [root procedure](docs/deployment.en.md) or the manual **Deploy Benefit Search** workflow. Its definition remains [deploy-rag.yml](.github/workflows/deploy-rag.yml), but it no longer ingests or deploys PDF RAG.
Use the resolved configuration for [same-target retries (Japanese)](.github/workflows/README.md#同じ環境への再実行). Authenticated Japanese-chat/table acceptance is a separate billable test; deployment readiness does not establish model connectivity or successful inference.

## Usage Limits and Validation

- **Access**: Azure uses shared Basic authentication, without individual identity, document ACLs or source-IP restrictions.
- **Answers and inputs**: check answers against originals and do not submit sensitive information. Input checks send the original question to Azure Language and can miss or misclassify information. Detector failures also stop generation. Documents and answers are not scanned.
- **History and cancellation**: questions are answered independently. UI history disappears on refresh. Cancellation does not guarantee upstream work or billing stops.
- **Validation**: current live Azure acceptance remains unconfirmed. See [validation scope (Japanese)](docs/validation-results.md) to distinguish past tests from current assurances.
- **Deletion**: [teardown](docs/operations.en.md#full-resource-group-teardown) deletes the entire resource group, including unrelated resources.

## Detailed Documentation

Choose a guide for your task. Japanese is the default; paired guides link to English.

| Goal | Guide |
| --- | --- |
| Develop and test locally | [Local development](docs/local-development.en.md) |
| Deploy and retry with Actions | [Current GitHub Actions guide (Japanese)](.github/workflows/README.md) |
| Deploy from a local terminal | [Alternative deployment](docs/deployment.en.md) |
| Set or change shared credentials | [Basic authentication](docs/basic-auth.en.md) |
| Understand the implementation | [Architecture](docs/architecture.en.md) |
| Review access and permissions | [Security](docs/security.en.md) |
| Update documents, diagnose or delete | [Operations](docs/operations.en.md) |
| Check verified and unverified scope | [Validation scope (Japanese)](docs/validation-results.md) |

## Repository Structure

| Directory | Contents |
| --- | --- |
| `apps/frontend/` | [UI and PDF viewer](apps/frontend/README.md) |
| `apps/backend/` | [API, retrieval and generation](apps/backend/README.md) |
| `infra/` | [Azure Bicep definitions](infra/README.md) |
| `scripts/` | [Setup, deployment, ingestion and deletion](scripts/README.md) |
| `docs/` | Detailed guides above and validation records |
| `sample-data/` | Original PDFs and category mapping |
| `config/`, `.github/workflows/` | Deployment configuration and manual Actions |
