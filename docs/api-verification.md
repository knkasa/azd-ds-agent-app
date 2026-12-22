# API参照と検証範囲

**この資料は保持するPDF RAG経路を扱い、現行runtimeはAgent Framework core 1.26.0の要求内Planner → 制御hybrid Search → WriterとFoundry Responsesです。管理native Agent・設定CLI・引用診断CLIは廃止済みで、後半は歴史記録です。** [構成](architecture.md)・[現行検証記録](validation-results.md)を参照してください。
通常画面のBenefit SearchとAgent＋MCP＋SQLiteの契約・検証範囲は[開発ガイド](service-recommend-development.md)で区別します。
基準reference review日は**2026-10-16**です。実装契約・公式資料・offline test・未検証Azureを分けます。配置認定ではなく、当時のreviewと本翻訳では配置・資源変更・upload・remote build/pushをしていません。

<a id="current-option-2-implementation-contract"></a>
## 現行Option 2の契約

正本は[agent_workflow.py](../apps/backend/src/agent_workflow.py)・[service.py](../apps/backend/src/service.py)・[test](../apps/backend/tests/test_agent_workflow.py)です。

| 項目 | 契約・境界 |
| --- | --- |
| framework | 実Agent 2つ、WorkflowBuilder executor 3つ。orchestrations依存・管理Agent・永続履歴DB・tool/web/manager/delegationなし |
| Planner | 元質問/検証済みcategoryから`search_query`だけのstrict `search_plan`。categoryはSearch closure固定で、modelによるfilter/settings/tool変更なし |
| fallback | 完了textの不正JSON/非object/key過不足/非文字列/空/制御文字U+0000〜U+001F/U+007F、trim後4,000文字超query、32,768文字超outputは元質問。未完了/欠落text/SDK例外は502/503/504 |
| Search/Writer | 既存build_query/select_pages。Writerは元質問と選択根拠だけでplanは根拠でない。引用/PDF検証を維持。reviewer/事実正確性保証なし |
| 呼出回数 | 通常model2回、根拠なしPlanner1/Writer0・日本語fallback/引用なし。アプリretry別 |
| adapter/所有 | BaseChatClientが所有済AsyncOpenAIを借用、Azure Projects2.8.0/OpenAI3.31.0・keyless・transport所有維持。両wire payloadは`tools=[]`/`store=False`。async lockとshield cleanup、借用clientをcloseしない |
| 実行/受付 | native async chat/close、同じAnyIO request loop、専用loop/workflow workerなし。受付既定10（待機/backoff含む）、満杯は即429 `server_busy` |
| 段階枠/retry | Planner/Writer共通5、Search別2。試行/応答消費まで保持しbackoff前解放、受付は保持。上流ごと追加2回、retry headerと残時間を尊重。Project/OpenAI/MI SDK0、framework追加層なし |
| 全体期限 | 単一fail_after既定120/最大135秒で初期化/認証・全待機/呼出/retry/解析。通信は120秒と残時間以下、Searchは短い上限も。browser150/Nginx180。切断/期限でcancel、CLI子processは最大10秒cleanup。上流受理後の処理/課金停止は保証しない |
| 診断 | request内進捗query_planning/search/grounded_generationと各_wait/_retry、最後response_parsing。引用は独立stageなし。全sinkで例外本文なし。framework/SDK logger抑制とsticky disable_instrumentation() |
| 依存/配置 | core1.26.0・msgspec/PyYAML/regex pinと既存aiohttp。pyproject依存追加なし。**Option 2自体**の追加資源/変数/再取り込みなし、backend image更新は別。必須入力検査のLanguage endpoint/account grantは別前提 |

現行必須[入力検査](input-guardrail.md)はworkflow構築前です。LanguageDetection/PIIの2回を共有15秒、Searchと別2枠で実行し、検出400/検査不能503では後続なしです。
**2026-11-04の同期Option 2**はPython3.12で**469件成功**、Ruff lint/format・pip check成功。実frameworkとmock Azure境界、両JSON serialization、isolated recording tracer、OS marker依存閉包を確認しました。**2026-11-06の非同期rebase**は**1,158件成功**、同gateとwhitespace成功。deadline/disconnect/scope/繰返しcancel中のCLI所有を検証しました。どちらも実Azure/model・Option2配置の証明ではありません。

<a id="sdk-baseline-and-retired-service-managed-agent-contract-2026-10-16"></a>
## SDK基準と旧管理Agent契約（2026-10-16）

[requirements](../apps/backend/requirements.txt)はazure-ai-projects **2.8.0**・openai **3.31.0**・azure-identity **1.26.0**、Python3.12です。[backend記録](../apps/backend/README.md)はinstalled SDK signature/model/wire確認で、実Azureや本翻訳中の再testではありません。以下は旧方式です。

| 旧契約 | 根拠・制約 |
| --- | --- |
| `AIProjectClient(endpoint, credential)` | [公式client](https://learn.microsoft.com/en-us/python/api/azure-ai-projects/azure.ai.projects.aiprojectclient?view=azure-python)。`allow_preview=True`なし |
| project get_openai_client + Responses | [公式native Search例](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/tools/ai-search)。旧input/tool_choice=required/extra_body.agent_reference/store=False。preview agent-endpoint clientではない |
| PromptAgentDefinition + AzureAISearchTool 1つ | 同例と[AISearchIndexResource](https://learn.microsoft.com/en-us/python/api/azure-ai-projects/azure.ai.projects.models.aisearchindexresource?view=azure-python)。toolbox/MCP/hosted service追加なし |
| `query_type=SIMPLE`, `top_k=5` | 旧CLIの明示値でSDK defaultではない。現行は不使用 |
| vector索引 | native toolのcontent/vector/citation前提のため構成。旧SIMPLEはvector検索証明ではなく、現行hybridはvectorizer使用 |
| agents latest/create_version・hash | hash idempotencyは分散lock/immutable version pin/実drift認証ではない。旧HTTPは名前参照で固定版でない |
| url_citation title/URL/start/end | 公式Responsesとparser/test。索引page投影だけでnative annotation pageを保証しない |

旧方式もclassic `azure-ai-agents` threads/runsでなく、新Foundry project/prompt-agent/Responsesでした。rolling Learnとpin版は異なり得るため、upgrade時もinstalled契約testを維持し、最新hosted/toolbox例をそのまま混ぜないでください。

<a id="search-data-plane-and-keyless-enrichment"></a>
## Search data planeとkeyless enrichment

[common.ps1](../scripts/common.ps1)は通常安定版**2026-04-01**、現行CUは画像説明用に**2026-05-01-preview**を明示します。[definitions.ps1](../scripts/search/definitions.ps1)は物理ページCU workと全文JSON embedding pipelineをmemory内で構築します。内部fixed sectionは**50,000文字/overlap0**、ordinal順結合と原本/page復元で、Semantic Chunkingなしです。Writerは画像自体でなく、生成画像説明を含む索引textを受けます。[現行設計](architecture.md)・[統合前の実CU記録](content-understanding-decision-2026-11-06.md)を参照してください。
以下のLayoutは旧方式です。共有chat/CU modelも、実配置版のCU対応と結合受入は別途確認します。

| 公式資料 | 実装判断 |
| --- | --- |
| [Skillsets 2026-04-01](https://learn.microsoft.com/en-us/rest/api/searchservice/skillsets/create-or-update?view=rest-searchservice-2026-04-01&preserve-view=true) | 旧安定Layout基準。現行CU画像説明は上記preview |
| [keyless billing](https://learn.microsoft.com/en-us/azure/search/cognitive-search-attach-cognitive-services#bill-through-a-keyless-connection) | AIServices、`#Microsoft.Azure.Search.AIServicesByIdentity`、account subdomainUrl、**system MIの`identity: null`**、Search MI Cognitive Services User、billing keyなし |
| [Layout](https://learn.microsoft.com/en-us/azure/search/cognitive-search-skill-document-intelligence-layout) | 旧file_data・text/oneToMany・2000/200文字・locationMetadata.pageNumber。billing接続はcustom処理endpointではない |
| [embedding skill](https://learn.microsoft.com/en-us/azure/search/cognitive-search-skill-azure-openai-embedding) | model/配置/dimensionsと、key/代替IDなし時のsystem MI |
| [query vectorizer](https://learn.microsoft.com/en-us/azure/search/vector-search-vectorizer-azure-open-ai) | 索引vectorと同じmodel/配置。適切なqueryでのみ使いSIMPLEではない |
| [Storage trusted service](https://learn.microsoft.com/en-us/azure/search/search-indexer-howto-access-trusted-service-exception) | Search **system MI** + Blob Reader + trusted exception。同一region firewallにも使用し、user-assigned MIへ単純置換不可 |

生成embedding endpointは同accountの`https://<account>.openai.azure.com`、billingは`https://<account>.services.ai.azure.com`です。builderはservices.ai.azure.com embeddingも認めますが、公式service対応範囲とbuilder allowlistは別で、全APIM等を許すわけではありません。
templateはkeyless billing/embeddingへSearch MI Cognitive Services Userを付け、冗長OpenAI roleを追加しません。embedding/vectorizer資料の推奨はCognitive Services OpenAI Userであるため、実embedding認可を別検証します。宣言だけで全権限を証明せず、ここではkey fallback/追加実grantを検証していません。

<a id="historical-native-tool-principal-review"></a>
## 旧native toolのprincipal調査

現行はbackend資格情報とSearch Index Data Readerで直接検索し、Foundry Search toolは使いません。以下は旧toolと保持grantの記録です。
[公式guide](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/tools/ai-search)は前提/keyless詳細で**account system MI**とSearch Index Data Contributor + Search Service Contributorを指定する一方、connection/障害/閉域節はproject MIと記述し、CLI名もproject-managed-identityでした。
[Search role module](../infra/modules/ai-search/roles.bicep)は[Foundry module](../infra/modules/foundry/main.bicep)のaccount principalへ両Contributorを付けます。別のproject MIはaccount Foundry User、backend MIはproject Agent Consumerです。3主体を混同せず、同じsupported setupと称してaccountをReaderだけに置換しません。
**実native toolがこの環境でどの主体を使うかは未検証**でした。明示承認後にconnection ID・service/sign-in証跡・scope grantを確認し、公式/supportとの不一致を解決してから変更します。両主体への広範grantやkey有効化で回避しません。

<a id="stable-arm-versions-declared-in-bicep"></a>
## Bicepの安定ARM API版

ソース宣言の一覧であり、最新・対象subscriptionでの実受理の保証ではありません。

| 系統 | 版 | ソース・公式参照 |
| --- | --- | --- |
| RG | `2025-04-01` | [main](../infra/main.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.resources/2025-04-01/resourcegroups) |
| Foundry account/project/connection/model | `2026-07-01` | [Foundry](../infra/modules/foundry/main.bicep)・[account](https://learn.microsoft.com/en-us/azure/templates/microsoft.cognitiveservices/2026-07-01/accounts)・[connection](https://learn.microsoft.com/en-us/azure/templates/microsoft.cognitiveservices/2026-07-01/accounts/projects/connections) |
| Search | `2025-05-01` | [Search](../infra/modules/ai-search/main.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.search/2025-05-01/searchservices) |
| Storage/Blob/container | `2025-01-01` | [Storage](../infra/modules/storage/main.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.storage/2025-01-01/storageaccounts) |
| ACA/環境 | `2025-07-01` | [backend](../infra/modules/container-apps/backend.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.app/2025-07-01/containerapps) |
| ACR | `2025-04-01` | [ACR](../infra/modules/container-registry/main.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.containerregistry/2025-04-01/registries) |
| user-assigned MI | `2024-11-30` | [ID](../infra/modules/container-apps/identities.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.managedidentity/2024-11-30/userassignedidentities) |
| Log Analytics | `2025-02-01` | [監視](../infra/modules/monitoring/main.bicep)・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.operationalinsights/2025-02-01/workspaces) |
| role/実効権限読取 | `2022-04-01` | role module/helper・[reference](https://learn.microsoft.com/en-us/azure/templates/microsoft.authorization/2022-04-01/roleassignments) |

これらARM版、Search data plane、Foundry SDK defaultは別APIです。ARM版をResponsesへ渡したり、Search skillset APIをFoundry project APIと呼んだりしません。

<a id="azd-builds-and-local-validation-evidence"></a>
## azd・build・ローカル検証の根拠

- [azd CLI](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/reference)：auth/provision/deploy/login statusは別。JSON環境読取のflagはrolling表から欠け得るため、最低版と不適合時停止を維持。
- [azd schema](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/azd-schema)：remoteBuild・service revision module・API/version gate。[azure.yaml](../azure.yaml)はremote build 2つ、hookなし。
- [azd user config](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/azd-config)：global設定とlocal環境は別。`auth.useAzCliAuth`は利用者が明示選択し、repository scriptは変更しない。
- [ACR role](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-rbac-built-in-roles-overview)：repository pull/pushとARM Tasks/build、継承Contributor/Ownerと狭いdata roleは別。
- [execution policy](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies)：Process policyは管理Group Policyを上書きできず、署名/policyを回避しない。

**2026-10-16当時**の件数です。現在の全gate結果と混ぜません。

| 確認 | 当時の結果 |
| --- | --- |
| backend/SDK/network遮断test | Python3.12.13で**210成功**（配置setup13含む） |
| Ruff lint/format | 成功 |
| frontend | **150成功 + launcher3件** |
| TypeScript/Vite | 成功 |
| Bicep/offline contract | **16成功**、22 parameters/21 outputs |
| PowerShell parse | authored17 file成功 |
| deployment-only setup | mock境界で29 scenarios/171 assertions |
| PowerShell5.1 helper | native exit/空引数/CIDRをisolated runspaceで確認 |
| whitespace | 成功 |

当時はPowerShell7不在で[全validator](../scripts/validate.ps1)と全PS offline suiteを実行せず、policyも変更していません。parse/5.1 testは7実行の証明でなく、container/Linux/Nginx-ACA/indexing/live Agentも未検証でした。SDK lock31 packageの依存閉包と、FastAPI/Uvicorn/pytest/Ruff遮断下のAgent importを確認しましたが、clean install/実setup実行ではありません。[ローカル検証](local-development.md)・後日の検証記録を参照してください。

<a id="live-acceptance-still-required"></a>
## 別途必要な実受入

明示承認した配置後、以下を確認します。

1. tenant/subscription/principal/policy、モデル版・region・quota、roleと伝播。
2. 実egress/firewall・Search trusted system MI・新しい抽出/embedding・metadata/vector。現行はCUで、旧Layout受入とは別。
3. Planner/Writerアクセス・strict JSON・検索語忠実性・固定カテゴリ・根拠なし・原本と回答/引用の正確性。旧tool資源の存在は証拠でない。
4. ACR権限・image公開、80 quickstartから実image/port/probeへの同時切替、再provision時のlatest-ready image回収。
5. Linux Nginx起動/置換、内部DNS/TLS/SNI、同一origin API。旧IP許可/拒否testは歴史条件で、現行frontendはIP制限なし・Basic認証を検証。
6. 個人認証/文書ACLの欠落、log/保持・費用・RG全削除/復旧の影響。

offline/reference/readiness/healthだけでは証明できません。正確な版と安全な証跡だけを残し、token・raw文書・secret-bearing errorを保存しません。

<a id="retired-citation-diagnostic-cli-historical"></a>
## 廃止済み引用診断CLIの記録

2026-10-21に追加されhybrid限定化で削除したCLIです。**以下は再実行手順ではありません。** 実装当時も実Azureを呼ばず、HTTP chat/source/log/資格情報/Agentを変更していません。

<a id="explicit-execution-only"></a>
### 当時の明示実行条件

当時のPython3.12環境選択例を保持します。

```powershell
$python = (Resolve-Path .\.venv\Scripts\python.exe).Path
Set-Location apps/backend
```

当時はproject endpointと任意`AZURE_AI_AGENT_NAME`（既定pdf-rag）をprocessへ設定し、CLIまたは指定MIを使用しました。dotenv自動読込なし、SDK logging/tracingは無効です。次は当時の**Azure課金を伴う**承認済み非機密corpus用コマンドで、現行moduleは存在しません。

```powershell
'What health benefits are available to employees?' | & $python -m src.diagnose_citations --run
```

stdinで質問を読み、表示せず、末尾改行込み4,000文字・空白だけ拒否でした。shell履歴はCLI管理外なので文書/URL/token/secretは禁止。`--run`なしはclientを作らずinvalid_argumentsを返しました。診断HTTP endpoint/Agent作成なしです。

```powershell
'What health benefits are available to employees?' | & $python -m src.diagnose_citations --run --check-search
```

任意Search確認はSearch endpoint/index設定と索引定義読取・document query権限が必要でした。Readerだけでは定義を読めず、runtimeへ追加roleを付けません。HTTPS `*.search.windows.net`・API2026-04-01・Search scope、network許可が必要で、redirect/proxy/netrc/key fallbackなしでした。

<a id="output-and-interpretation"></a>
### 当時の出力と解釈

stdoutは固定status/countだけのJSON、SDK/cleanup stderrは抑制し、text/title/URL/ID/未知field名/hash/raw JSON/例外を出しません。memory内だけの検査で、store=Falseもservice全保持ゼロではありません。

| field | 当時の意味 |
| --- | --- |
| `status` | ok/invalid_arguments/invalid_configuration_or_input/upstream_error/search_error/response_not_completed/interrupted。okは診断完了でpage有りを意味しない |
| `response_status` | completed/not_completed/unknown。未完了でSearchなし |
| `citation_count` | message output_textのurl_citation件数 |
| `explicit_page_field_count` / `valid_explicit_page_count` | page_number/pageNumber/pageの存在と1〜999999整数。bool/数値文字列は無効 |
| `numeric_page_url_hint_count` / `conflicting_page_hint_count` | 上限付きpage query/fragmentと競合。URL取得なし |
| `candidate_chunk_id_count` | bounded非空chunk_id/document_id候補。document IDをchunk keyと断定しない |
| `candidate_reference_count` / `explicit_result_reference_count` | search_result_id/result_id/reference_idと、一意な構造的result一致。service意味論の証明でない |
| `ambiguous_reference_count` / `search_result_record_count` | 複数一致と認識result数。曖昧は未解決 |
| `search_lookup_count` | distinct candidate query数。候補がある時だけschema遅延読取 |
| `verified_unique_chunk_match_count` | 単一候補/正確なSearch key一意一致。定義からkey名だけを読み、本文は選択しない |
| `unmatched_chunk_count` / `ambiguous_chunk_count` | 不一致/非一意候補 |
| `unresolved_citation_count` | Search無効/候補なし/曖昧の未照会。不一致とは別 |
| `unknown_annotation_field_count` / `unrecognized_output_item_count` | 未知field/non-message数。名前/型/値は出力しない |
| `search_check` | not_requested/no_candidates/completed/failed/skipped_incomplete_response。completedでもkey一致とは限らない |

results/search_results/documents/outputを深さ制限で検査し、SDK model_dumpのextraも対象でした。opaque JSON string/任意拡張/未知tool schemaは解釈しません。0件は**parserで未観測**であってservice上不存在ではなく、raw payload logでなくreviewしたparser拡張が必要です。
同PDF複数page・複数文書・反復textで検証しても、一意keyはidentityだけで、page意味論・原本版・正確な移動は証明しません。CLIはSearch page_number取得・offset推定・類似度再検索・tool output追加・引用書換を行いませんでした。
exitは0完了/1上流・Search・未完了/2不正引数・設定・入力/130中断。Search失敗時はresponse側countだけ残し、部分一致成功を主張しません。旧testは資格情報/networkをmockし外部socket遮断で、実応答形状・実効権限は認証していません。
