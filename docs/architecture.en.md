# Architecture

[日本語](architecture.md) | English

This document covers the retained **PDF RAG path**. For the current Benefit Search chat, MCP and SQLite architecture,
see the [implementation guide (Japanese)](service-recommend-development.md).

This is a stateless PDF Q&A application with **app-local Microsoft Agent Framework
core 1.26.0 agents**, not a service-managed Foundry Agent host or a conversational
database. It uses **Microsoft Foundry Responses** through unchanged
`azure-ai-projects==2.8.0` and `openai==3.31.0` pins; it does not use classic
`azure-ai-agents`, Assistants threads/runs or a hub. The baseline reference
review was **2026-10-16**; the Option 2 workflow below describes the current source,
not a cloud rollout. Live compatibility remains subject to the
[verification boundaries](api-verification.md).

## Hybrid semantic document retrieval

Runtime retrieval is backend-controlled **hybrid search + semantic ranking
+ document aggregation**. Hybrid is the only supported mode. Standalone keyword,
standalone vector and legacy service-managed native-Agent execution have been removed, along with
the Agent configuration and Agent-specific diagnostic CLIs. Existing Azure Agents
are not deleted or changed by this code cleanup.

### Request-local Agent Framework workflow (Option 2)

[agent_workflow.py](../apps/backend/src/agent_workflow.py) builds three executors
with `WorkflowBuilder` and invokes two actual `Agent` instances per request on the
same AnyIO request event loop:

| Executor / stage | Responsibility and boundary |
| --- | --- |
| Planner / `query_planning` | Receives the original question and validated category. Requests strict `search_plan` JSON containing only a `search_query` string. It cannot choose category, filter, settings or tools. |
| Controlled Search / `search` | Uses existing `build_query()` / `select_pages()` in [retrieval.py](../apps/backend/src/retrieval.py). The validated request category remains captured in the executor closure, never taken from model output. |
| Writer / `grounded_generation` | Receives the **original question and only selected evidence** through `generation_request()`. The rewritten query is not evidence or a replacement question. |
| Writer parsing / `response_parsing` | Runs existing `grounded_response()` within the Writer executor. Citation IDs, source construction and PDF resolution remain unchanged; this is not a fourth executor, agent or reviewer. Citation validation is behavior, not a separate progress stage. |

Malformed/non-object planner JSON, missing/extra keys, nonstring/blank queries,
ASCII control characters (U+0000–U+001F/U+007F), trimmed queries over 4,000
characters or output over 32,768 characters fall back to the original question.
Only unusable planner text falls back: noncompleted Responses, missing/nonstring
text and SDK exceptions retain existing sanitized 502/503/504 handling.

Normal requests use **two model calls instead of one**. If no pages are eligible,
the Planner has already made **one model call**; Search returns the existing
Japanese no-evidence fallback and no sources, with **zero Writer calls**. Counts
exclude application-managed retries. This is Option 2, not Option 1's Writer/Reviewer design; no
reviewer or hallucination-free guarantee is added.

`ResponsesChatClient`, a custom `BaseChatClient` adapter, borrows the owned
`AsyncOpenAI` Responses client and preserves keyless credentials and transport ownership
in [clients.py](../apps/backend/src/clients.py). Both model calls use strict JSON
schemas, `tools=[]` and `store=False`, without a service-managed agent reference,
conversation/history, tools, web access, manager or delegation. Agents and the
workflow are request-local; no persistent conversation history/DB is added. Production
and development requirement sets include `agent-framework-core==1.26.0` plus pinned
`msgspec`, `PyYAML` and `regex`, while retaining the existing async runtime's transitive
`aiohttp` dependency. No orchestrations dependency or new dependency declarations in
[pyproject.toml](../apps/backend/pyproject.toml) are needed. The adapter does not close
the borrowed client.

No additional Azure resources, environment variables or re-ingestion are required
for Option 2. A backend image rebuild/redeployment remains a separate operator
action. The historical offline Python 3.12 suite on **2026-11-04**, for the **earlier
synchronous Option 2 implementation**, reported **469 passed**, with Ruff lint/format
and dependency consistency passing; see the
[offline-only validation boundary](api-verification.md#current-option-2-implementation-contract).
Async rebase validation on **2026-11-06** passed **1,158 backend tests**, including
shared stage capacity, one deadline and bounded authentication cancellation ownership;
Ruff lint/format and dependency consistency passed. No live Azure/model
validation or rollout of this workflow is claimed.

### Remaining Configuration Choices

The following are distinct from the removed alternative search execution paths.
Sandbox settings were read during the 2026-10-28 backend rollout. The subsequent
local cleanup removed VNet migration/slot selection and legacy citation parsing.
Provisioning now defines one non-VNet environment and one application pair;
citations come only from validated structured hybrid evidence. Shared URL/ID
validation, Search transport and private PDF delivery are retained.

| Area | Remaining alternatives | Current sandbox / assessment |
| --- | --- | --- |
| Storage networking | `identity` / `restricted` | `identity`. Both enforce authenticated private Blob access; `restricted` adds a firewall. This is a deployment choice, not two active pipelines. |
| Semantic ranking | Enabled / disabled | Enabled. Disabling ranking still uses hybrid retrieval; Search score and reranker score have different scales. |
| PDF preview | Enabled / disabled | Enabled. A feature switch, not a second retrieval engine. |
| Category metadata | Japanese IDs with legacy English aliases | Direct queries include legacy values so old indexed metadata remains searchable. Remove aliases only after an explicit metadata/index migration. |
| Credential source | Local Azure CLI / Azure Managed Identity | Intentional environment-specific authentication, not an obsolete application mode. |

Azure Agent resources and older indexes retained for rollback are separate from
runtime selection. They were not deleted as part of the backend-only rollout.

### Baseline investigation

- `configure_agent.configure()` previously configured native `AzureAISearchTool`
  with `SIMPLE` keyword search and `top_k=5`. `ChatService.chat()` forwarded the
  question and optional structured category to that agent; it did not search directly.
- The index has searchable `content` and `title` (also searchable keyword-analyzed
  `chunk_id`); the new query explicitly searches `content,title` only.
- `content_vector` uses cosine HNSW, `vector-profile`, and the Azure OpenAI
  `embedding-vectorizer`. The embedding model/dimensions are ingestion parameters;
  repository defaults are `text-embedding-3-small`, version 1, 1,536 dimensions.
  Actual deployed values have not been inspected or changed.
- Semantic configuration `default-semantic` already prioritizes title and content.
  Existing citation/PDF fields are `title`, `url`, `chunk_id`, `page_number`, with
  `parent_id` and `category` available for identity and search filtering.
- Content Understanding includes generated image descriptions from separate physical-page
	PDFs. Fixed-size internal sections are reassembled into complete pages.
	Ingestion requires equal positive `pageNumberFrom/pageNumberTo` endpoints
	and one record per document/page; Semantic Chunking is not enabled. Existing indexes
	are retained until a separate CU index passes live acceptance.
- SDK 2.8.0 supports native `vector_semantic_hybrid`; it does not expose a
  pre-generation score threshold or document/page grouping hook. Changing only
  that option cannot enforce this request's evidence selection. Therefore the
  new path uses the existing Search REST transport and index vectorizer, not a
  custom embedding service, reranking model, or second ingestion pipeline.

### Query and ranking

1. Validate the unchanged category catalog ID. When present, send the OData
	`search.in(category, '<category-name>,<legacy-id>,<older-id>', ',')` Search filter;
	vector queries explicitly use `preFilter`.
	When absent, omit the filter. **Category is a search filter, not an ACL.**
	Before Search, the Planner receives the original question/category; only its
	validated query text (or original-question fallback) enters the Search payload.
2. Send keyword `search` and a `kind=text` vector query against `content_vector`,
	`k=50`. Azure embeds that query text with its existing vectorizer.
3. Specify `queryType=semantic`, `semanticQuery`, and `default-semantic`. Retrieve
	at most 50 ranked chunk candidates (the semantic candidate window).
4. Exclude missing/nonfinite reranker scores and scores **below 2.0**; exactly
	**2.0 is included**. Exclude missing/invalid page numbers instead of guessing.
5. Group by normalized HTTPS document URL, falling back to `parent_id`, never title.
	Normalize host and percent encoding, remove query/fragment, retain path case.
6. Rank descending by reranker score, then original Search rank, page number and
	chunk ID. Deduplicate chunk IDs globally and document/page pairs. One page uses
	its highest-scoring returned chunk as representative evidence.
7. The document score is its **maximum page score**, not the sum or mean. Keep
	**3 documents**, and **5 pages per document**, ordered by the same stable rules.
8. The app-local Writer sends the original question and only those pages to
	Responses, without a service-managed agent reference or tools. The
	structured answer and document-specific summaries reference allowed evidence IDs;
	server-built citation markers reuse the same ID for repeated references. Citation
	cards contain exactly the selected pages, including selected but uncited evidence.
	Existing source fields and PDF endpoint validation remain unchanged. Search-provided
	Blob URLs are validated before setting preview pages; PDF delivery still rechecks
	indexed metadata. No extra preview lookup is needed for each selected source.
9. If selection is empty, skip the Writer, not the already-completed Planner;
	return the existing Japanese fallback headed “回答できる資料が見つかりませんでした。”
	and no sources, without supplementing with general knowledge. Empty generated
	sections use the same safe response; malformed references fail closed.

The existing environment-only Pydantic `Settings` controls `SEARCH_QUERY_MODE=hybrid`,
`SEMANTIC_RANKER_ENABLED=true`, `SEMANTIC_SCORE_THRESHOLD=2.0`,
`MAX_RETRIEVED_DOCUMENTS=3`, `MAX_PAGES_PER_DOCUMENT=5`, and
`SEARCH_SEMANTIC_CONFIGURATION=default-semantic`. Restart after changes. Non-hybrid
mode values are rejected by Settings and Bicep. With semantic ranking disabled,
keyword and vector queries are still combined; rank using Search score and skip
the semantic threshold (different scales).

### Azure prerequisites and limits

No Azure operations are performed by this change or its unit tests. Before a future
operator-controlled rollout:

1. Confirm the existing index schema, vectorizer/model dimensions, semantic
	configuration, and regional/service semantic support. The repo schema already
	supports this flow: **no index deletion/recreation, indexer execution, Blob change,
	or PDF re-ingestion is required**. If the deployed index lacks the configuration,
	arrange a separately reviewed non-destructive schema/semantic update first.
2. The Container Apps templates now supply `AZURE_SEARCH_ENDPOINT`,
	`AZURE_SEARCH_INDEX_NAME`, `CHAT_MODEL_DEPLOYMENT_NAME`, storage/allowlist values
	and the retrieval settings during both provisioning and service deployments.
	Persist overrides in the existing azd environment; PDF preview remains opt-in
	with `PDF_PREVIEW_ENABLED=true`. See [rollout steps](operations.en.md#hybrid-retrieval-rollout-without-re-ingestion).
3. Confirm the backend identity has Search Index Data Reader on the service and
	permission to invoke the chosen chat deployment. The role templates add backend
	Search Index Data Reader and source-container Blob Reader and retain existing
	Foundry project grants; apply the reviewed infrastructure separately before app-only
	deployment. Query vectorization still needs the existing Search identity's embedding
	permission. Storage networking is unchanged; Blob Reader alone does not provide a
	working network path from ACA. Category conveys no authorization.
4. Confirm the model supports strict JSON-schema Responses. Review semantic query
	quota/cost (the template uses free semantic billing), latency, and relevance before
	switching traffic. No service-managed Agent definition update is needed;
	Option 2 is applied by rebuilding/redeploying the backend separately.

Selection is bounded to the returned 50 candidates, not every indexed page. A long
document may occupy that window. The approved `pdf-rag-pages` migration uses physical
PDF pages without optional character splitting; older indexes can retain chunk-based
text. See [the migration and remaining live checks](validation-results.en.md).
Tests mock Search/Responses and block external sockets; category, citation and PDF
regressions run alongside query/threshold/selection/integration tests.

## Runtime and ingestion

```mermaid
flowchart TB
	 Browser["Public browser · tab-local Q&A history"]
	 subgraph ACA["Azure Container Apps · Consumption environment"]
		  Frontend["External frontend ingress · shared Basic authentication · no IP restriction<br/>React assets / Nginx :8080"]
		  Backend["Internal backend ingress · HTTPS only<br/>FastAPI :8000"]
	 end
	 subgraph Foundry["One AIServices account + one project · Entra authentication"]
		  Model["Responses API · chat deployment<br/>selected evidence · no Agent reference"]
		  Embedding["Embedding deployment<br/>same account, separate model deployment"]
		  Billing["Keyless CU billing attachment<br/>AIServicesByIdentity · Search system identity"]
	 end
	 subgraph Search["Azure AI Search · Basic by default · public authenticated endpoint"]
		  Index["Serving page index · content / title / URL / page_number<br/>HNSW content_vector + vector profile"]
		  Layout["ContentUnderstandingSkill<br/>image descriptions · page validation<br/>pageNumberFrom / pageNumberTo"]
		  Skill["AzureOpenAIEmbeddingSkill"]
		  Vectorizer["azureOpenAI query vectorizer<br/>invoked by hybrid text vector queries"]
	 end
	 PDFs["Local sample-data PDFs"]
	 Blob["Private source Blob container<br/>public network connectivity · mandatory Entra ID/RBAC"]
	 Pages["Physical-page PDFs<br/>separate private derived container"]
	 Work["CU work index<br/>ordered internal sections, no embeddings"]
	 Assemble["Validate and join page sections<br/>restore original PDF URL/page into JSON"]
	 Browser -->|"HTTPS · same-origin /api/chat"| Frontend
	 Frontend -->|"HTTPS · runtime BACKEND_ORIGIN · server-side only"| Backend
	 Backend -->|"Backend user-assigned MI · hybrid + semantic"| Index
	 Backend -->|"Selected page evidence · Responses API"| Model
	 PDFs -->|"Operator CLI Entra login · explicit allowed egress"| Blob
	 Blob -->|"Original SHA256 match · physical-page extraction"| Pages
	 Pages -->|"Search system MI · trusted-service exception + Blob Reader"| Layout
	 Layout -.->|"Billing attachment, not a custom processing endpoint"| Billing
	 Layout --> Work
	 Work --> Assemble
	 Assemble -->|"Full-page text · second JSON indexer"| Skill
	 Skill -->|"Keyless embeddings"| Embedding
	 Skill -->|"One record per original physical page"| Index
	 Vectorizer -.-> Embedding
	 Index -->|"Question embedding"| Vectorizer
```

TLS terminates at ACA ingress; container listeners and platform HTTP probes use
their local HTTP ports. Nginx makes a separate **verified HTTPS** connection to the
internal backend ingress. Internal ACA ingress is not a private endpoint for
Foundry or Search, nor an end-user authentication mechanism.

## Resource composition

[../infra/main.bicep](../infra/main.bicep) is subscription-scoped and creates or
updates the explicitly selected group. [../infra/resources.bicep](../infra/resources.bicep)
composes six module areas:

| Area | Provisioned resources / settings |
| --- | --- |
| Foundry | One `AIServices` S0 account, one system-identity project, AAD `CognitiveSearch` project connection, chat and embedding deployments. Chat model/version are explicit operator choices. |
| Search | System identity, Basic default, one replica/partition, RBAC-only access, public endpoint. Semantic ranking is enabled by default with the free semantic billing option. |
| Storage | Standard LRS account and private source container, shared keys/public blobs disabled, TLS 1.2 minimum, identity-based public connectivity by default, optional firewall, seven-day blob soft delete. |
| Container registry | Basic ACR, admin account disabled, ARM-audience authentication enabled, scoped `AcrPull` grants. |
| Container Apps | One Consumption environment, two user-assigned identities, internal backend and externally accessible frontend with shared Basic authentication and no IP restriction; bootstrap frontend is internal-only. Single-revision mode. The backend has 2 CPU / 4 GiB (four concurrent analyses); the frontend has 0.5 CPU / 1 GiB. |
| Monitoring | Log Analytics, 30-day retention and 1 GB/day ingestion cap; not a spending guarantee. The platform workspace key is resolved inside ARM, never an app setting/output. |

Names share a deterministic token derived from subscription, resource group, and
environment. No customer Cosmos DB, hub, external session database, standalone
Document Intelligence account, or private networking infrastructure is created.
Foundry-managed service internals are not an assertion of zero service-side storage.
Resource-scoped identities and roles are detailed in [security](security.en.md).

## Ingestion and metadata

[../scripts/search/definitions.ps1](../scripts/search/definitions.ps1) builds the
**Search REST `2026-05-01-preview`** ingestion payloads for image descriptions
(other Search callers retain stable `2026-04-01`):

1. The ingestion CLI compares local PDFs with the original private Blob using SHA256
	and tracks source ETags. `pypdf` extracts physical pages without rasterizing them.
	Derived pages go to `pages/` in a separate private, ownership-marked container.
2. A keyless Blob datasource and unscheduled CU indexer read only that prefix.
	Search's system identity receives Reader on the new container only; the operator
	receives Contributor there only when explicitly provisioning it.
3. `ContentUnderstandingSkill` emits image descriptions and `locationMetadata`.
	Explicit fixed-size internal chunks use 50,000 characters and zero overlap;
	Semantic Chunking is not used. Original whole-document CU output is not reusable
	because cross-page chunk metadata lacks per-character page boundaries.
	The CLI validates local page endpoints and contiguous `ordinalPosition`, joins
	content without inserted separators, and requires exactly every source page.
4. Keyless skill billing uses `#Microsoft.Azure.Search.AIServicesByIdentity`, the
	`FOUNDRY_ACCOUNT_ENDPOINT`, and `identity: null` for Search's system identity.
	This attaches billing for Microsoft's managed CU processing; it is not a
	custom analysis API running in the backend.
5. Assembled typed JSON under `assembled/` restores original URL, filename,
	category and physical page number. A second unscheduled JSON indexer uses
	`AzureOpenAIEmbeddingSkill` on each complete page with Search's existing model
	permissions. The CLI user needs no additional model role.
6. Every final page's content and citation metadata is read back and compared.
	No app setting is switched. The final index keeps the existing `azureOpenAI`
	query vectorizer and hybrid/semantic configuration.

| Index field | Source / purpose |
| --- | --- |
| `chunk_id` | Deterministic original-URL hash plus physical page; keyword analyzer. |
| `parent_id` | Filterable parent key connecting chunks to their source. |
| `content` | Searchable/retrievable chunk text. |
| `title` | Original PDF filename, not the derived page filename or a guessed title. |
| `url` | Original private PDF Blob URL, never the derived PDF or JSON URL. |
| `page_number` | Original physical page, restored as `Edm.Int32`. |
| `page_number_end` | Same original physical page; ingestion-only validation metadata. |
| `content_vector` | Non-retrievable vector, matching dimensions, cosine HNSW profile. |

The physical-page migration requires new index/pipeline names and rejects existing
Search resources. Creation is conditional. There is no schedule, automatic reset,
deletion or cutover. Derived containers and incomplete candidates remain for
diagnosis after failure. The original uploader still skips unchanged source PDFs.
There is **no deletion detection policy**: removing a local PDF does not remove
its remote blob or indexed chunks. See
[operations](operations.en.md) for deliberate migrations and reprocessing costs.

### Citation precision and private sources

The index preserves filename, URL and physical page metadata. The backend builds
citations from validated structured evidence IDs, not model-generated URLs or page
numbers. Sources include preview descriptors with confirmed document IDs/pages;
the UI groups cards by document and navigates to ranked hit pages in PDF.js.

Backend links require exact `CITATION_ALLOWED_HOSTS` matches; the empty local default
returns null URLs while preserving citation titles/offsets. Bicep sets the deployed
value to the exact source Blob hostname. Query credentials/SAS
are stripped. The frontend additionally makes recognized Blob URLs non-clickable.
Neither a title nor a sanitized URL grants private document access, and there is
no SAS-generation endpoint. The PDF endpoint rechecks Search metadata and proxies
only documents from the configured private Blob account/container.

## HTTP and UI contract

| Endpoint | Meaning |
| --- | --- |
| `GET /health` | Backend liveness only; no Azure client or network call. |
| `GET /ready` | Environment/configuration validation only; no credentials, RBAC, model, or index checks. |
| `GET /api/categories` | Returns the static category catalog without Azure calls. |
| `POST /api/chat` | Strict `question` of 1–4,000 trimmed characters and optional `category`. Returns `answer`, `sources`, `request_id`. |

Each source has `title`, nullable `url`, `start_index`, and `end_index`. Validation
errors use generic 422 responses; local admission exhaustion returns **429
server_busy**, while sanitized upstream errors use 502/503/504 and
`{"error":{"code":"...","message":"..."},"request_id":"..."}`. Responses
include server-generated `X-Request-ID` and `Cache-Control: no-store`. The frontend
falls back to a generic HTTP message for this nested error format and retains the
request ID; it does not need raw upstream exception text.

`ChatService.chat()` and `ChatService.close()` are native async operations. The
framework executes on the same AnyIO request event loop, without a private loop
or workflow worker. Fail-fast admission allows **10 requests per process**, including
stage queues and retry backoff, and returns **429 server_busy** without an admission
queue when full. The service's `StageRunner` callback routes **both Planner and
Writer to the same five-slot model pool**; controlled Search uses a **separate
two-slot pool**. Slots span only an upstream attempt and response consumption and
are released before backoff; admission remains held throughout the workflow.
Model responses are non-streaming. These are per-process bounds, not distributed
quotas or guarantees against shared upstream RPM/TPM throttling. Sequential Planner
and Writer calls add latency and inference cost.

One AnyIO `fail_after` scope sets a **120-second default / 135-second maximum**
end-to-end budget after admission, covering initialization/authentication, all
Planner/Search/Writer waits and calls, retries/backoff and parsing. Each stage
receives a numeric network timeout bounded by **120 seconds and the remaining
budget**; Search retains shorter transport phase caps. `RAG_MAX_RETRIES` defaults
to **two additional attempts per upstream operation**, using retry headers or
bounded jittered backoff. Project/OpenAI/managed-identity SDK retries are **zero**;
there is no additional framework retry layer. Permanent auth/configuration errors
and invalid/incomplete payloads are not retried. Queue expiry returns **504
queue_timeout**, other shared-deadline expiry **504 request_timeout**, exhausted
upstream timeouts **504 upstream_timeout**, and upstream 429 **503 upstream_throttled**.
See [runtime settings and retry rules](../apps/backend/README.md#bounded-parallel-processing).

Clients are lazily reused under an async initialization lock. Cancelled/failed
partial initialization and shutdown retain shielded cleanup; the adapter does not
close borrowed clients. Deadline or observed ASGI disconnect cancels async HTTP
and slot waits. The CLI-only credential intentionally runs in a non-abandoned
worker until its SDK-owned subprocess exits (10-second timeout), which can extend
cancellation cleanup by up to 10 seconds. Managed identity uses cancellable async
HTTP. The browser remains at **150 seconds** and nginx at **180 seconds**. Proxy
disconnect propagation is platform-dependent, and cancellation does not guarantee
Azure stops already-accepted model work or billing.

One request-scoped progress source tracks `query_planning`, `search` and
`grounded_generation`, each with `_wait` / `_retry` variants, then `response_parsing`.
Existing citation validation is not a separate progress stage. Safe failure/retry/
cancellation events retain metadata only, never exception messages in any sink;
existing [diagnostic history](../apps/backend/README.md#error-diagnostics) is unchanged.
[logging_config.py](../apps/backend/src/logging_config.py) suppresses Agent Framework
and SDK/HTTP logs. Framework OpenTelemetry instrumentation is also disabled
process-wide at module import using sticky `disable_instrumentation()`.

UI history is React memory only; refreshing/clearing discards it. Answers and titles
use a restricted Markdown renderer without raw HTML or external links. The browser's 4,000-unit HTML input
limit counts UTF-16 units; the Python string limit is not an identical Unicode
count. Nginx's additional **16 KiB** request-body limit can reject escape-heavy JSON.

## Separate administrator diagnostics

The current Actions workflow enables a separately authenticated `/diagnostics`
page and `GET /api/diagnostics`. Nginx and the backend independently check the
diagnostics identity; normal and diagnostics credentials are not interchangeable,
except for shared static assets. There is no navigation link from chat.
The API reads only allowlisted Log Analytics metadata over fixed periods, with
200-record log pages and a 30-second overview cache. `account_id=shared-app` is
shared-app metadata, not human identity.

A separate worker analyzes newly ingested failures in batches of 20 using the
existing chat model and persists cursor/pending batch/summaries in private Blob.
This state is not conversation history, and its model calls are outside the chat
admission and Planner/Writer slot pools. Enabling adds workspace/container RBAC
and at least one backend replica, with costs even without dashboard visits.
Local diagnostics defaults off; local log/SQLite history needs no Azure, unlike
this feature. See [operations](operations.en.md#diagnostics-dashboard) and
[authentication](basic-auth.en.md) for retention, failure handling and setup.
The current application logger is fixed at INFO and ignores `LOG_LEVEL=DEBUG`.

Successful workflow completion emits `chat_completed`. Unexpected exceptions
escaping handlers return 500 `internal_error` through the existing failure sink,
without an extra duplicate `operation_failed` call.

## Containers and revision lifecycle

- Backend: Python 3.12 slim, non-root UID/GID 10001, port **8000**.
- Frontend: Node 22 build, unprivileged Nginx UID/GID 101, port **8080**. Browser
  calls remain same-origin. `BACKEND_ORIGIN` is validated at container startup and
  never placed in browser JavaScript; platform DNS comes from the container resolver.
- Nginx preserves `/api/` paths, uses the backend Host/TLS SNI, verifies its
  certificate, and has a strict production same-origin CSP. `/health` is frontend
  liveness; it does **not** proxy `/ready` or provide `/api/ready`.
- [../azure.yaml](../azure.yaml) builds both service-local contexts remotely in ACR.
  Empty first-provision images use the official ACA quickstart on **80 `/`**.
  azd's Bicep-controlled service revisions replace image, target port, and probes
  together: backend **8000 `/health`**, frontend **8080 `/health`**, retaining each
  image's own CMD. All three configured ACA probe types currently use `/health`.
- Before later provisioning, the deploy script recovers live/ready images into
  `SERVICE_BACKEND_IMAGE_NAME` / `SERVICE_FRONTEND_IMAGE_NAME`, instead of trusting
  possibly stale packaged-image state. Unknown image/ownership/port states fail
  closed. See [deployment](deployment.en.md) for the full order and safety limits.
