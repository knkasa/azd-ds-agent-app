# Data Science Assistantバックエンド

## 現行：ontologyに基づくPython分析

[preview.py](src/preview.py)はanalysis-onlyのFastAPIアプリを起動します。
[analysis_data.py](src/analysis_data.py)が`ontology.json`と、そこに記載された任意の数のCSVを検証してSQLiteへ取り込み
（型はInteger／Decimal／String／Date／DateTime。契約は[ルートREADME](../../README.md)参照。`python -m src.analysis_data <dir>`で事前検証可能）、
[analysis_agent.py](src/analysis_agent.py)が既存Foundryモデルで構造化されたPython計画と実結果に基づく要約を生成します。
生成・修正・要約には共通の日本語出力指示を渡し、説明・注記・指標名・表／グラフの表示ラベルを対象にします。
計算用のSQL／Python識別子・APIフィールド・元データ・raw tracebackは変更せず、表示用ラベルだけを日本語化するよう指示します。
説明・要約・注記はMarkdownと実際の改行文字を使い、JSON文字列を二重にエスケープしないよう指示します。
[analysis_jobs.py](src/analysis_jobs.py)は非同期ジョブを管理し、最新のコード・実行エラーだけを修正要求へ返します。

- 全体の期限は待機・生成・実行・修正・要約を含む600秒、試行は合計最大10回です。
  同一エラーの反復、キャンセル、期限超過、欠落ライブラリを明示します。
- [analysis_worker.py](src/analysis_worker.py)は読取専用SQL・Pandas変換・表・Plotly/PNGの出力helperを提供します。
  NumPy、Pandas、SciPy、scikit-learn、statsmodels、Matplotlib、Seaborn、Plotly、
  LightGBM、SHAP、bnlearn、DoWhy、NetworkX、Polars（pandasとの変換用にpyarrowも導入）はimage作成時に導入し、runtimeのpip installはしません。
  EconMLはrequirementsでコメントアウトし、分析runtimeでも無効にしています。
  コメントアウトは既存環境からのuninstallではなく、新規imageへの導入を停止するものです。
  Python 3.12でDoWhyを含めて検証済みの互換性を保つため、NumPy 2.4.6、SciPy 1.15.3、
  scikit-learn 1.9.1と全推移依存を固定します。Linux imageにはLightGBM用の`libgomp1`も含めます。
  SHAPの説明や学習されたネットワークだけで因果関係を断定せず、介入・結果・仮定と不確実性を明示します。
  因果グラフはNetworkXとPlotly／Matplotlibで描き、Graphviz実行ファイルは導入しません。
  終了コード0だけでは成功にせず、結果と画像を検証します。
- 同じコンテナ内で固定Python interpreterを直接起動します。環境削減・import検査・メモリー監視は
  **セキュリティsandboxではありません**。信頼された利用者向けデモで、追加のContainer Appやshell toolはありません。
- 入力・DB・ジョブの設定は`ANALYSIS_DATA_DIR`・`ANALYSIS_DB_PATH`・`ANALYSIS_WORK_DIR`です。
  ローカル結果は1時間取得でき、再起動時に未完了ジョブを失敗扱いにします。コンテナの置換で結果を失い得ます。
  ローカル状態とbackground処理を守るため、backendは1 worker・常時1 replicaです。

API・所有権・制約・ローカル起動は[ルートREADME](../../README.md)を参照してください。
旧FastMCPサービス検索は残していますが、現行のdefault起動では使用しません。

## 以下は保持している旧サービス検索Agent＋MCPの資料

開発者向けの実装概要です。Python **3.12** / FastAPIとMicrosoft Agent Framework core **1.26.0**の`Agent`・`OpenAIChatClient`を使います。
[clients.py](src/clients.py)の`service_model_client`が既存の非同期`AIProjectClient.get_openai_client()`を利用し、
[service_agent.py](src/service_agent.py)が`MCPStdioTool`経由でレビュー済みの[service_mcp.py](src/service_mcp.py)だけを起動します。
FastMCPサーバーは標準`sqlite3`で同じDBを読取専用で開き、操作ごとに接続を所有・終了します。
モデル・利用者がサブプロセスのコマンド、DBパス、任意SQLを指定する契約ではありません。

- **CSVとDB**：旧サービス検索には`SERVICE_SEARCH_DATA_PATH`で指定する自分のCSVが必要です。同梱のサービスCSVはありません。HTTP起動時に全件検証し、
    SQLiteの`services`をトランザクションで置換します。元のcamelCase 11列だけを保持し、`categories`・`regions`・`tags`はJSON TEXTです。
    DBは[既定パスの定義](src/service_catalog.py)を使って生成され、Git対象外で、終了時にもデータを保持します。
    `SERVICE_SEARCH_DATA_PATH`はCSV、`SERVICE_SEARCH_DB_PATH`はDBの上書き先。指定先が不正でも既定CSVへ戻りません。
    CSV更新は次回起動時に反映し、MCP自身は取込・再作成しません。
- **ツール**：`search_services`と`list_categories`・`list_regions`・`list_tags`だけです。
    許可ラベルはDBから取得し、`Annotated` / `Field`の説明へ含め、未知ラベルを拒否します。
    カテゴリ内OR・地域内OR・タグ内AND・項目間AND。名称／説明のNFKC＋casefold後のリテラルLIKE、
    境界込みの`min_price`・`max_price`・`max_points`、固定`sort_by`、`limit` 1～20に対応します。
    既定は`price_asc`、ほかに`price_desc`・`rating_desc`・`popularity_desc`。NULLは末尾、同値は`serviceId`昇順です。
    SQLの`LIMIT`と応答検証による最大20行は厳密な返却上限です。
- **HTTP**：`POST /api/service-search/chat`は`message`（trim後1～4,000文字）と任意の`conversation_id`を受け取り、
    `reply`・`conversation_id`・`table_update`または`null`・`request_id`を返します。
    `table_update`は`rows`・`total_count`・`truncated`です。今回の`AgentResponse.messages`内で最後の
    `search_services`の`function_call`と`function_result`を`call_id`で照合し、`structured_first`由来JSONを検証します。
    最後の検索が欠落・失敗・不正なら以前の検索や回答文から表を作らず502です。検索なし・一覧ツールだけなら表を維持、0件検索なら空にします。
- **会話方針**：Agentには許可ラベルへの対応付け、条件の変更・解除、短い日本語の条件／件数要約を指示します。
    無関係な質問にはツールを呼ばず、行・ID・価格の表を回答へ重複させない方針です。実モデルの追従は未検証です。
- **ポイント**：空欄の`requiredPoints`は`NULL`で「-」、0はポイント不要。
    `benefitPrice`のJPYとは別で、円換算・値引き・消費ルールを推測しません。ポイント上限指定時はNULLを除外します。
- **セッション・費用**：プロセスメモリーの`AgentSession`を無操作30分・最大64会話・各30ターンに制限し、再起動で失効します。
    UUIDはデモ用継続権限で個人認証ではなく、複数worker／replica間で共有しません。
    `store=False`、本文ログなしが既定です。サーバー期限既定120秒、ブラウザ150秒。有料Agent実行の自動再試行はしません。
    frameworkの6反復・12関数呼出は、逐次実行でもバッチ処理後に判定するベストエフォートのしきい値です。
    同一バッチ分で超過し得るため、厳密な呼出数・課金上限ではなく、SQLの最大20行とは別です。

実会話には`AZURE_AI_PROJECT_ENDPOINT`・`CHAT_MODEL_DEPLOYMENT_NAME`と、ローカルCLI／クラウドMIのモデル権限が必要です。
サービス検索はAzure AI Search・PDF・RAGのLanguage PII検査を使いません。機密情報は入力しないでください。
[詳細契約](../../docs/service-recommend-development.md#csv-sqlite-search)・[ローカル起動参照](../../docs/local-development.md)を優先してください。

`src.preview:app`は新chatと旧サービス検索API、`/health`・`/ready`を公開し、RAG・PDF・診断ルートと診断タスクは無効です。
CSV不正はプレビュー起動失敗、旧RAG併用起動では検索APIを503にしRAGを維持します。
プレビューの`/ready`はDB検査だけでモデル接続の証明ではありません。
[start.ps1](start.ps1)の`-ServiceOnly`と[start.sh](start.sh)の`service`モードは`src.preview:app`を選択します。
[Dockerfile.preview](Dockerfile.preview)は`SERVICE_SEARCH_DB_PATH`を**/app/data/services.db**に設定し、
データディレクトリを作成して`app:app`所有にするため、UID/GID 10001が書き込める構成です。現行コンテナーの起動は未実施です。
既存[プレビュー基盤](../../docs/service-search-deployment.md)はFoundryやモデルを構築しません。
バックエンド全件の最終ローカル試験は成功しました。件数・MCP／providerの検証境界・lint／限定書式確認と既存警告は[最終ローカル検証](../../docs/service-recommend-development.md#final-local-verification)を参照してください。
実モデル呼出・ライブAzure呼出・現行構成のAzure配置は未実施で、実モデル追従の検証結果はありません。

## 互換APIと旧PDF RAG（通常画面からは不使用）

`GET /api/service-search/demo`の全件取得と`POST /api/service-search`の旧キーワード契約は保持します。
旧APIはsnake_case候補、上限なし、既定`popular`等の互換仕様で、新MCPのタグAND・最大20件・既定価格昇順とは別契約です。
現在の表UIへ旧APIの全件・カード表示仕様を適用しないでください。

**以下は保持しているPDF RAG専用の説明・過去の検証記録です。現行サービスchatの設定・PII検査・再試行・履歴とは別です。**

Python 3.12 / FastAPI、Microsoft Agent Framework、Microsoft Foundry Responses、既存Azure AI Search索引を使います。要求内のPlanner/Writerの間で、backendがhybrid + semantic検索と文書/ページ選択を制御します。検索方式はhybridだけで、単独keyword/vector・管理prompt-agent方式は削除済みです。
アプリはAzure資源・管理Agent・配置ファイルを作成せず、文書取り込み・引用URL取得も行いません。[入力検査](../../docs/input-guardrail.md)・[ローカル開発](../../docs/local-development.md)・[安全境界](../../docs/security.md)を参照してください。

<a id="mandatory-input-guardrail"></a>
## 必須の入力検査

`PlannerWriterWorkflow`構築とPlanner/Search/Writer呼び出しの前に、Azure Languageのprebuilt PII detectorで**今回の質問だけ**を検査します。個人の公的ID・金融識別子・対応する資格情報/Password/PINを対象とし、氏名・連絡先・企業専用ID・通常の日付・売上・給与を全てブロックする方式ではありません。兼用tax ID・公開bank codeも対象として検出されれば拒否します。
`confidenceScoreThreshold.default=0`で低confidenceを含む全検出を拒否し、無効化switch・閾値変更はありません。
固定API **2026-05-15-preview**で`LanguageDetection` → 明示言語の`PiiEntityRecognition`を順番に呼び、両方`loggingOptOut=true`です。`auto`・別API版・英語へのfallbackはありません。PII側の`detectedLanguage`は任意ですが、前段の言語metadataは必須です。**HTTP 200だけでは成功ではなく**、全documentの完全・無error結果を要求します。
検出は**400 `input_pii_detected`**、error・不完全・warning・検査timeoutは**503 `input_guardrail_unavailable`**で、以降の3段階を呼ばず、質問・検出値も返しません。全体期限は504になり得ます。匿名化して続行する方式ではありません。
Planner query・文書・生成回答・source metadata・PDFは検査しません。`Microsoft.DefaultV2`配置設定は変更しません。[2026-11-06の実検証](../../docs/input-guardrail.md#live-language-contract-evidence--2026-11-06)は旧非Planner imageの記録で、結合後workflowの実配置証明ではありません。

<a id="option-2-planner--controlled-search--writer"></a>
## Option 2：Planner → 制御Search → Writer

[agent_workflow.py](src/agent_workflow.py)で実際の`Agent` 2つと`WorkflowBuilder`の要求内executor 3つを作ります。

1. Planner：元質問・検証済みカテゴリから、`search_query`だけを持つstrict `search_plan` JSONを要求。
2. Search：[retrieval.py](src/retrieval.py)の`build_query()` / `select_pages()`を利用。カテゴリはclosureへ固定し、Plannerはfilter・設定・toolを変更不可。
3. Writer：`generation_request()`で**元質問と選択済み根拠だけ**を渡す。planを根拠とせず、`grounded_response()`の引用検証とPDF解決を維持。

完了したPlanner textが不正JSON・非object・key過不足・非文字列/空query・ASCII制御文字U+0000〜U+001F/U+007F・trim後4,000文字超query・32,768文字超outputなら元質問へfallbackします。未完了Response・欠落/非文字列text・SDK例外はfallbackせず、既存の安全な502/503/504へ変換します。
通常は**モデル2回**、対象ページなしは**Planner 1回・Writer 0回**と日本語fallback/引用なしです。アプリ再試行は別です。reviewer、管理Foundry Agent、永続会話DB、agent tool、web、manager/delegationはありません。引用検証は事実正確性・誤生成防止を保証しません。
`ResponsesChatClient` / `BaseChatClient`は所有済みAsyncOpenAI clientを借り、closeやtransport所有を引き取りません。同じAnyIO request loopで動き、専用loop/workflow workerなしです。Azure Projects **2.8.0** / OpenAI **3.31.0**、keylessと所有境界を維持します。
[requirements.txt](requirements.txt)・[requirements-dev.txt](requirements-dev.txt)が現行の固定依存の参照元です。過去のRAG検証時のパッケージ版を現行環境の証明には使いません。[pyproject.toml](pyproject.toml)はPython版・検査設定も定義します。
Option 2そのものは追加資源・環境変数・再取り込み不要ですが、入力検査にはLanguage endpoint/account grantが別途必要です。backend rebuild/配置は運用操作です。管理Agent更新では変わらず、[CU移行](../../docs/content-understanding-decision-2026-11-06.md)の別gateも維持します。
import時のstickyな`disable_instrumentation()`でframework OpenTelemetryをプロセス全体で無効化します。外部tracerやframework環境設定からのprompt/evidence捕捉をlogger抑制だけに頼りません。

<a id="answer-generation-prompt"></a>
## 生成プロンプト

Writerは[retrieval.py](src/retrieval.py)の`GENERATION_INSTRUCTIONS`を使い、題名・根拠付き回答・要約・検索hint・Markdown強調・2〜3件の追加質問を日本語で要求します。異なるカテゴリでは絞り込み、根拠競合では文書名付き比較を促します。根拠不足を一般知識で補いません。
`{@commonPrompt}`は[prompt_context.py](src/prompt_context.py)の`build_common_prompt()`で展開し、`get_business_context()`と`get_category_interpretation_rules()`を分離して取得します。[prompt_context.json](src/prompt_context.json)には次を保存します。

- `business_context`：ガバナンス・人事/労務・システムの横断支援目的。
- `category_descriptions`：`ガバナンス`・`人事・労務`・`システム`の説明。catalogの名前・順に従い、ID過不足は拒否。公開APIは不変。
- `interpretation_rules`：カテゴリ自体は根拠でない、社名別名・略語を根拠なく展開しない、文書の「当社」を利用者の勤務先とみなさない、カテゴリ一覧は検索結果ではない。

これは解釈用instructionsで、検索根拠itemではありません。JSONはimport時読込のため編集後は再起動します。通常のPython reloadはJSONを監視しません。
モデル出力はstrict JSONの`sections`（Markdown `text`と`source_ids`）です。引用markerはserverが挿入します。入力はtitle・page・category・選択score・抜粋で、ページ全文とは限りません。scoreは関連度であって事実confidenceではありません。
frontendはHTML・画像・外部リンクなしの制限Markdownを描画し、本文引用markerを除いて文書単位のPDF actionを表示します。sourceの任意`search_score`はsemantic時reranker、それ以外は通常Search scoreです。card/previewは有限score **2以上**の確認済みhitページを同じ降順で示し、score自体は表示せず、最大scoreページから開きます。ページ切替ではclose/refetchしません。欠落score/pageを推測しません。
offline testは契約を確認しますが、文言・節・追加質問への実model追従は別途実検証が必要です。prompt変更はbackend、描画変更はfrontendのrebuild/配置が必要です。

<a id="separate-diagnostics-dashboard-prototype"></a>
### 独立した管理者診断

frontendの**`/diagnostics`**へ直接アクセスします。通常chatからリンクせず、**通常と異なる共有ID/パスワード**を使います。`GET /api/diagnostics?hours=24`はbackendでも独立検証し、通常資格情報は診断に使えません。期間は**1/24/168/720時間**だけで、任意KQLは受け付けません。
MIで当該backendのLog Analyticsを読み、許可metadataだけを返します。overviewは期間全件、error/activity tableは最新200件へのclient filterで、overview cacheは30秒です。重大度は5xx=high、独立frontend失敗=medium、残り=lowという決定的分類で、障害のcriticality認定ではありません。
既定`DIAGNOSTICS_ENABLED=false`です。有効化には`DIAGNOSTICS_BASIC_AUTH_SECRET`（`username:bcrypt-cost-12-hash` 1行）、workspace UUIDの`DIAGNOSTICS_WORKSPACE_ID`、`DIAGNOSTICS_BACKEND_NAME`、既存Storage/project/chat設定が必要です。Actionsは設定とworkspace Log Analytics Reader、非公開`diagnostics` containerのBlob Data Contributorを渡します。既存モデルをSearch/文書/web toolなしで再利用します。
独立workerは60秒ごと、失敗時最大30分backoffです。初期化以降の**新規取り込み失敗**だけを2分安定待ちし、異なる20要求ごとに日本語分析を1件作ります。backend失敗と完了は二重計数せず、関連client report・診断自身の失敗は除外します。過去ログは表示できますが遡及分析しません。1 tick最大1 batch、継続約20失敗/分程度の小規模向けで、backlogにもAzureの30日保持が適用されます。
Blob `state.json`はcursor・未完了batch・最新20要約ID、`summaries/<batch-hash>.json`は各要約です。更新可能な60秒leaseでreplicaを調整し、crash後は失効leaseを回復します。決定的IDで重複した**保存済み要約**を防ぎますが、推論後/保存前crashで二重課金し得ます。外部推論のexactly-once保証ではありません。失敗batchは保持して警告・再試行します。要約は30日後削除対象＋7日soft delete、stateは除外します。画面の最新20要約はerror期間filterと独立です。
モデル入力はstage/operation/event・error/exception型・HTTP status・category・severityだけです。質問・回答・request ID・username・key・stack/raw例外は送りません。構造化出力を検証して保存し、HTMLでなくtextとして描画します。**未確認のAI仮説**であり、自動修復・確定診断ではありません。`diagnostics_query_failed` / `diagnostics_worker_failed`を記録し、部分query結果を0件と表示しません。
activityの`account_id=shared-app`は共有アプリのlabelで個人IDではありません。受信・処理開始/完了・HTTP完了をrequest IDで関連付けますが、server送信はbrowser到達/表示の証明ではありません。任意account headerや本文は信頼・保存しません。
有効時はbackend最低1 replicaです。dashboardを開かなくても計算・ログ照会・Blob・モデル料金が発生し、workerはchat枠と独立です。Storage restrictedでは承認したACA経路も必要で、RBACだけでfirewallを回避しません。MIなしのローカルではCLI認証等が必要です。[運用](../../docs/operations.md#診断ダッシュボード)を参照してください。

<a id="prerequisites"></a>
## 前提条件

Python **3.12**（またはそのruntimeを用意できる`uv`）が必要です。実chatは、CLI login済みuserまたはユーザー割り当てMIに、project/model・Search Index Data Reader・**Foundry account scopeのCognitive Services User**が必要です。project roleだけではLanguageを呼べません。MIはclient IDを使い、key/client secretは使いません。Dockerは任意で、offline test・liveness・設定readinessはAzure不要です。

<a id="install-run-and-test"></a>
## 起動とテスト

このdirectoryからWindowsは`./start.ps1`、全test/lint/formatは`./start.ps1 -Mode Test`、Linux/macOSは`bash ./start.sh` / `bash ./start.sh test`です。Python 3.12のroot環境を優先し、なければbackend-localを作成/再利用します。他project環境は置換しません。pin済み依存のinstallにはPyPIまたは承認mirrorが必要です。
既存3.12環境では`python -m pip install -r requirements-dev.txt`後、このdirectoryで`python -m pytest`、`python -m ruff check .`、`python -m ruff format --check .`を実行します。本番はruntime requirementsだけ、devはtest/lintも含み、推移依存もpinします。OpenAI 3.x/入力検査は既存`httpx2`、TestClientは別のdev `httpx`です。
<http://127.0.0.1:8000>、API文書は<http://127.0.0.1:8000/docs>です。同等起動は`python -m uvicorn src.main:app --host 127.0.0.1 --port 8000 --no-access-log`です。起動/livenessには環境設定不要ですが、設定はapp作成時に読むため変更後に再起動します。

<a id="environment-variables"></a>
## 環境変数

dotenvは自動読込しません。process環境へ渡し、key・SAS・Secretを設定ファイルへ書かないでください。

| 変数 | 意味・既定値 |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT` | 必須HTTPS `/api/projects/<project>` |
| `AZURE_LANGUAGE_ENDPOINT` | 必須account root `https://<foundry>.cognitiveservices.azure.com`。Bicep/azdが生成、ローカルは明示 |
| `AZURE_CLIENT_ID` | 任意のユーザー割り当てMI client UUID |
| `CITATION_ALLOWED_HOSTS` | 完全一致DNS名。既定空＝全source URLをnull |
| `AZURE_SEARCH_ENDPOINT` / `AZURE_SEARCH_INDEX_NAME` | 必須Search HTTPS endpoint/既存索引 |
| `CHAT_MODEL_DEPLOYMENT_NAME` | structured Responses対応の必須配置名 |
| `SEARCH_QUERY_MODE` | `hybrid`のみ |
| `SEMANTIC_RANKER_ENABLED` | `true`。falseでもhybrid |
| `SEMANTIC_SCORE_THRESHOLD` | 有限0〜4、既定`2.0`、境界を含む |
| `MAX_RETRIEVED_DOCUMENTS` / `MAX_PAGES_PER_DOCUMENT` | 各1〜10、既定`3` / `5` |
| `SEARCH_SEMANTIC_CONFIGURATION` | `default-semantic` |
| `RAG_MAX_REQUESTS` | 1〜1000、既定`10`。待機/再試行中も含む |
| `RAG_SEARCH_CONCURRENCY` | 1〜1000、既定`2`。Searchと入力検査は同数の**別semaphore** |
| `RAG_LLM_CONCURRENCY` | 1〜1000、既定`5`。Planner/Writer共通 |
| `RAG_REQUEST_TIMEOUT_SECONDS` | 0.01〜135秒、既定`120`。要求全体 |
| `RAG_MAX_RETRIES` | 0〜3、既定`2`追加試行。SDK多重retryなし |

Bicepはroot/service両方へ検索・model・Storage・Language設定を渡します。overrideはazdへ保存します。Search/Blob Reader・account Language grant欠落は、承認provisionと伝播が先に必要です。app-onlyはRBACを適用しません。初回guardrail導入はfrontend error表示も含みます。
**2026-11-06 Japan Eastの言語契約修正**だけは既存MI grantを使うbackend image更新でした。旧非Planner imageの記録で、結合workflowの実配置ではありません。互換schemaならguardrail/Option 2だけのための再索引は不要ですが、CU移行は別です。
旧`keyword`・`vector`・`agent`は拒否します。既存環境は`SEARCH_QUERY_MODE=hybrid`にし、private配置JSONから廃止`agentName`を除去します。旧azd Agent名/hashは不使用、Azure Agentを自動削除しません。semantic無効時は通常scoreで閾値をskipするため、2.0との同尺度比較はできません。
client IDなしはDefaultAzureCredentialを**CLIだけ**に制限し、env/client secret・MI probe・workload identity・interactive等は除外します。指定時は明示ManagedIdentityCredentialでCLI fallbackなしです。`/ready`はSearch/project/model/Languageの構文だけで、token取得・RBAC・検出精度/稼働は確認しません。
allowlistは実取り込み元DNS（例：`myaccount.blob.core.windows.net`）で、Foundry/Search hostではありません。Storage名からのfallback・cloud suffix探索もありません。空でもchat/readiness・文書名は残りますがURLは全nullです。

- commaで分割・trim・小文字化・重複除去した不変setを使用。unset/空/空白だけは空set。
- ASCII dotted DNS、全体253文字以内、label 1〜63文字、英数字と内部hyphenだけ。Unicodeは明示punycodeが必要。
- URL/scheme/path/port/userinfo/query/fragment/wildcard、先末dot・空label・内部空白・underscore・単一label、IP/数値/hex alias・数値/hex末尾labelを拒否。
- trailing/repeated commaの空項目を含め、**1件でも不正なら全体を空**にする。正常subsetを残さず、値をlog/echoせず、起動/readinessは妨げない。
- 大小正規化後の完全一致のみ。subdomain/suffix/wildcard/percent decode/末尾dot同値化・DNS解決なし。到達性や解決先IPの保証ではない。

`AZURE_AI_PROJECTS_CONSOLE_LOGGING=true` / `AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING=true`はreadiness失敗です。prompt/文書漏えいを避けるためunset/falseを維持します。

<a id="api-contract"></a>
## API契約

| endpoint | 動作 |
| --- | --- |
| `GET /health` | 200 `{"status":"ok"}`。SDK client作成なし |
| `GET /ready` | ローカル設定のみ。200 `{"status":"ready"}`または汎用503 |
| `GET /api/categories` | `{"categories":[{"id":"ガバナンス","name":"ガバナンス"},...]}`。Azure不要 |
| `POST /api/chat` | `{"question":"...","category":"人事・労務"}`。trim後1〜4000文字、category省略/nullは全体。未知field/形状は422、未知カテゴリはSDK前に400 |

成功は`answer`・`sources`・生成UUID `request_id`です。sourceは`title`、nullableな`url`・`start_index`・`end_index`、任意の文書識別SHA-256 `document_key`等を持ちます。titleだけで同一視せず、keyは表示用でPDF権限ではありません。
両Agentはcompleted/string output必須で、Writerは有効な構造化section/根拠IDが必要です。空sectionはfallback、不正/範囲外根拠は拒否します。sourceは選択した索引ページで、serverが引用markerを作り、PDFはBlob metadataを検証します。
各応答に`X-Request-ID`と`Cache-Control: no-store`を付け、caller IDは無視します。失敗は`{"error":{"code":"...","message":"..."},"request_id":"..."}`で、SDK本文・設定・送信入力を返しません。

| status | 意味 |
| --- | --- |
| 400 | `unknown_category`、または`input_pii_detected`。後者は検出値を返さず後続3段階なし |
| 422 | 入力不正。質問をechoしない |
| 429 | `server_busy`。受付満杯、待ち行列/上流呼び出しなし |
| 500 | handler外へ漏れた例外の`internal_error`。既存`operation_failed`経路で安全な汎用応答 |
| 503 | `configuration_unavailable`、認証/接続等の`service_unavailable`、検査失敗の`input_guardrail_unavailable`、Search/model 429枯渇の`upstream_throttled`。detector 429は検査汎用error |
| 502 | `upstream_failure`。他の上流/ChatService内未知例外・未完了/欠落text・不正Writer。完了Planner不正と空Writerは既述fallback |
| 504 | 枠待ち`queue_timeout`、全体`request_timeout`、上流timeout/408/504枯渇`upstream_timeout` |

<a id="bounded-parallel-processing"></a>
### 上限付き並行処理

`ChatService.chat()` / `close()`はnative asyncです。受付10件で超過は即429。入力検査は別の2枠でtoken取得・連続Language 2回・read/parse/closeまでを**合計15秒**かつ全体残時間以内で行い、同じtokenを使って各timeoutを縮めます。枠待ちも全体期限を消費します。完了した検査は**別課金のLanguage解析2回**で、ブロック入力でも課金され得ます。Planner前に検査枠を解放します。
Planner/Writerは共通5枠、Searchは別2枠です。段階枠は上流試行・応答消費だけ保持し、backoff前に解放します。Planner後はSearchへ、Search後は選択・Writer待ちへ移る前に枠を返します。非streaming modelは全応答まで枠を保持します。会話ID・共有回答履歴・user mutable stateはありません。
単一AnyIO `fail_after`で受付後から既定120秒/最大135秒を課し、初期化/認証・全検査・段階待機/呼出・再試行・解析を含みます。段階ごとにリセットせず、通信は120秒と残時間以下、Searchには短い上限もあります。ブラウザ150秒・Nginx180秒は維持します。
期限・ASGI切断でHTTP/待機をcancelしますが、platformの切断伝播やAzure受理後の処理/課金停止は保証しません。async lockでlazy初期化を直列化し、client/transportを再利用、部分失敗・cancel・shutdownはshieldしてcleanupします。
ローカルCLI資格情報は子process回収とWindows loop制約のためworkerで動かし、SDK子process終了（10秒timeout）まで枠を保持します。処理終了が最大10秒延び得ますが認証threadを放棄しません。MIはcancel可能なasync HTTP・SDK retry 0です。
Search/各modelは408/429/500/502/503/504・接続失敗に既定追加2回（計3試行）です。Retry-Afterの秒/HTTP date・retry-after-ms・x-ms-retry-after-msを尊重し、それ以外は上限付き指数backoff+jitter。遅延が残時間を消費する場合は再試行しません。恒久認証/設定・不正payload・不完全model出力はretryせず、detectorはretry/API版fallbackしません。Project/OpenAI/MI SDKも0、frameworkにも追加retry層なしです。transport失敗後の再推論は重複仕事/課金になり得ます。
1 Uvicorn worker/replicaで、Bicep範囲0〜2・HTTP target 10です。診断有効時はbackend最低1になります。2 replicasなら既定合計受付20/検査4/Search4/model10で、worker追加でも増えます。分散quotaではなく、autoscaleで即確保されません。**model5枠でもTPM/RPM・burst抑制を保証しません。** embedding quotaも取り込みと共用し得ます。実token/要求率/latencyで設計します。
上限変更はprocess環境と再起動/配置で反映し、新Bicep parameterやreplica追加を必須にしません。進捗は入力`input_pii_guardrail`/`_wait`、Planner/Search/Writerと各`_wait`/`_retry`、最後`response_parsing`です。引用検証は独立stageではありません。`chat_retry`・`chat_cancelled`は安全なmetadataのみです。

<a id="citation-and-log-security"></a>
## 引用・ログの安全性

Languageには到達した2解析で同じ生質問を送ります。backendは質問・検出値・raw解析を記録しませんが、browser tab内履歴には拒否した元質問も残ります。全service/platformのゼロ保持保証ではありません。
引用はuserinfoなしの絶対HTTPSかつallowlist完全一致だけを残します。SAS等query/fragmentは除き、上限付き正整数`page`だけ例外です。不正・不許可はnull、URL取得/proxy/署名/到達確認はしません。parserは渡された設定だけを使います。
非公開Blob引用は表示metadataでdownload grantではありません。nullでも**文書名・有効offset・回答は残ります**。allowlist空は本文/文書名の秘匿ではなく、inline本文URLをtrusted linkへ作り替えもしません。
JSON運用ログは時刻・level・固定event・生成request ID・route template・status・時間、失敗stage/code/型/上流status等だけです。raw path/URL・header・payload・prompt・資格情報・traceback・例外本文は全sinkから除き、framework/SDK/HTTP/Uvicorn accessも抑制します。[503切り分け](../../docs/backend-503.md)を参照してください。
通常APIの入口認証・分散rate limit・文書認可はこのadapter単体では提供しません。信頼する認証gateway前提で、global CORSは開きません。診断APIだけは独立Basic検証があります。設定は信頼する運用入力、readinessは接続/安全性証明ではありません。

<a id="error-diagnostics"></a>
## エラー診断

chat/検査/計画/検索/生成/検証、設定/入力、カテゴリ、PDF/stream、未処理例外を安全なmetadataとrequest IDで記録します。chatの二重記録はせず、根拠なし回答はerrorではありません。stream途中失敗は送信済みstatusを遡って変えられません。このログ機能だけでkey mode・upload・索引・モデル配置・通常認証は追加しません。

<a id="azure-deployments-centralized-logs"></a>
### Azureの集中ログ

既定`LOCAL_DIAGNOSTICS_ENABLED=false`は**console JSONだけ**で、local file/SQLiteを作りません。既存ACA環境が各worker/replicaからLog Analyticsへ収集します。追加資源/credential不要ですが、配置後の収集・保持・ingestion capは別途確認します。
workspaceのLogsで期間とbackend名を絞り、例えば次を実行します。

```kusto
ContainerAppConsoleLogs_CL
| extend event = parse_json(Log_s)
| where tostring(event.level) in ("ERROR", "WARNING")
| project TimeGenerated, ContainerAppName_s,
          operation=tostring(event.operation), stage=tostring(event.stage),
          error_code=tostring(event.error_code), request_id=tostring(event.request_id),
          event_name=tostring(event.event)
| order by TimeGenerated desc
```

server件数では同じ失敗に由来するbrowser reportを除きます。

```kusto
ContainerAppConsoleLogs_CL
| extend event = parse_json(Log_s)
| where tostring(event.level) in ("ERROR", "WARNING")
| where tostring(event.event) != "client_error_failed"
| summarize failures=count() by tostring(event.operation), tostring(event.error_code)
```

共有workspaceでは`ContainerAppName_s`も絞り、図表/通知はWorkbooks/alertsを使います。GitHub artifactやlocal viewerは集中ログ保存先ではありません。未知例外型でも本文は出しません。

<a id="optional-local-history"></a>
### 任意のローカル履歴

processまたは明示読込したenv fileで`LOCAL_DIAGNOSTICS_ENABLED=true`にして再起動します。Git対象外の`.logs`へ、`backend.log`（**10 MiB×本体+5 backup、約60 MiB**）と`errors.sqlite3`（**最大10,000件・30日**、起動/insert時削除）を保存します。SQLite削除は即file縮小ではありません。
`LOG_DIRECTORY`・`LOG_MAX_BYTES`・`LOG_BACKUP_COUNT`・`ERROR_HISTORY_MAX_ROWS`・`ERROR_HISTORY_RETENTION_DAYS`で制御します。[.env.example](../../.env.example)を参照してください。全sinkで本文・stack・local変数・質問/回答/文書/filename/URL/資格情報を除外します。
rootから確認します。

```powershell
.\.venv\Scripts\python.exe -m apps.backend.src.error_history --summary
.\.venv\Scripts\python.exe -m apps.backend.src.error_history --limit 20
```

同じenv fileを使う場合：

```powershell
.\.venv\Scripts\python.exe -m apps.backend.src.error_history --env-file .env --summary
```

directory優先順は`--directory` → process `LOG_DIRECTORY` → 選択fileの同設定 → `.logs`です。viewerはその設定だけを読み、Azure接続・DB変更はせず、保持済み件数だけを数えます。
OS file lockでlocal writerを1 processに制限し、同directoryの2つ目は`local_log_ownership_failed`を出してconsoleだけを使います。crashでlockは解放します。Azure consoleは共有file不要で複数worker/replicaに対応します。local履歴は開発用で、OS権限とGit除外が必要です。
`POST /api/client-errors`はsafe reportを204で受け、body 1 KiB、固定enum/UUID、参照1分dedup、processごと30件/分を超えると429です。追加field・cross-siteは拒否し、本文/URL/stackなしです。`client_error_failed`・`stage=frontend`を付け、client提供backend IDは`related_request_id`です。信頼できるserver失敗証明ではないため別集計します。
local書込/setup失敗は安全なstderrへ出し、元応答を置換しません。disk/backend停止で保存できないため耐久監査証跡ではありません。React回復はJS起動後のアプリ失敗が対象で、OS/browser dialogや通常cancel/入力不正をcrash報告しません。

<a id="categories-and-migration"></a>
## カテゴリと移行

[共通catalog](src/category_catalog.json)から[retrieval.py](src/retrieval.py)がfilterを作り、Agentは上書きできません。値/表示名は`ガバナンス`・`人事・労務`・`システム`で、API `id==name`です。検索だけは対応する旧`governance/common`・`hr_labor/manuals`・`systems/faq`も含めます。旧IDはAPI入力不可、不明検索値は推測せずnullです。
uploadでは日本語をURL encodeしindexerでdecodeします。[移行手順](../../docs/sample-documents.md#category-assignments)を参照してください。旧ASCII専用frontendとは非互換なので両アプリを更新します。起動時にAgent/Blob/索引を移行しません。既存PDFのカテゴリ再処理とschema整備を先に行います。管理Agent設定CLIはなく、カテゴリはACLではありません。

<a id="container"></a>
## コンテナー

[Dockerfile](Dockerfile)は`python:3.12-slim`、runtime pinのみ、UID/GID 10001、port 8000です。このdirectoryをbuild contextにします。[.dockerignore](.dockerignore)はenv/test/local設定を除外し、healthはlocal livenessだけです。Docker不在時の初稿ではbuild/Linux runtime未検証でした。後日の実施範囲は[検証記録](../../docs/validation-results.md)で区別します。

<a id="verified-sdk-contract-2026-10-16"></a>
## SDK契約の検証記録（2026-10-16）

Python **3.12.13**、azure-ai-projects **2.8.0**、openai **3.31.0**、azure-identity **1.26.0**でinstalled signatureを確認しました。`AIProjectClient(endpoint, credential, *, allow_preview=False, **kwargs)`と`get_openai_client(*, agent_name=None, **kwargs)`を管理Agent選択なしで使用します。
`responses.create`の`model/input/instructions/text/tools/store/timeout`と、strict schema・根拠・`tools=[]`・`store=False`の実JSON化を`httpx2.MockTransport`で確認しました。会話/管理Agentは作成しません。URL citationの`type/title/url/start_index/end_index`とcompleted/output_textも確認しました。
全testは外部socketを遮断し、Windows loopback wakeupだけ許可します。SDK error・設定・lazy初期化・並行上限・資格情報・cleanup・引用・入力・log privacy・hybrid限定をmock境界で確認します。detector mockは実認識精度・RBAC・preview可用性を証明しません。
[公式AI Search tool資料](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/tools/ai-search)・[PyPI](https://pypi.org/project/azure-ai-projects/2.8.0/)も参照しました。この記録では実Azure/model/Search/認証を呼んでいません。別の2026-11-06 Language実検証は旧非Planner imageであり、このSDK検証の再実行・結合workflowの受入ではありません。

<a id="option-2-local-validation-2026-11-04"></a>
## Option 2のローカル検証記録（2026-11-04）

**旧RAGの履歴であり、現行のAgent＋MCP＋SQLiteや現在の固定依存への適合結果ではありません。**

旧同期実装はPython 3.12で**469件成功**、Ruff lint/format・`pip check`成功でした。実Agent/executorを動かしAzure境界をmockしてfallback・stage失敗・要求分離・telemetry opt-out・両strict payloadを確認しました。Windows/Linux/macOS markerの依存閉包確認はLinux実行証明ではありません。
非同期rebase後の**2026-11-06は1,158件成功**、Ruff lint/format・依存整合性も成功しました。実framework cancellationはPlanner/Writer認証・期限・切断・scope・繰り返しnative cancellationと枠/token所有を含みます。実Azure/model・配置や後の必須guardrailとの結合受入ではありません。以降の結果は[検証記録](../../docs/validation-results.md)に分けています。

<a id="structure"></a>
## 構成

- [main.py](src/main.py)：app factory、API、lifecycle、request ID、安全なerror。
- [settings.py](src/settings.py)・[schemas.py](src/schemas.py)：設定/契約。
- [citation_hosts.py](src/citation_hosts.py)：共通DNS構文検証。
- [service.py](src/service.py)・[clients.py](src/clients.py)：上限付き処理とclient所有。
- [agent_workflow.py](src/agent_workflow.py)：要求内executorと借用adapter。
- [input_guardrail.py](src/input_guardrail.py)：入力限定の必須検査/方針。
- [citations.py](src/citations.py)・[logging_config.py](src/logging_config.py)：安全な引用/ログ。
- [retrieval.py](src/retrieval.py)：hybrid検索・根拠選択・生成。
- [テスト](tests/README.md)・[pyproject.toml](pyproject.toml)：offline範囲とPython/pytest/Ruff設定。

<a id="operational-logs-in-diagnostics"></a>
## 診断画面の運用ログ

`GET /api/diagnostics?view=logs&hours=24&level=INFO&offset=0`でDEBUG/INFO/WARNING/ERROR/CRITICAL、level省略は全てです。期間は1/24/168/720時間、`entries`最大200・`until`・`offset`・`has_more`を返します。次ページは返された`until`を変えずoffsetを200増やし、時刻/ingestion cutoffでsnapshotを固定します。offset最大10,000のため必要なら期間/levelを絞ります。
request IDなしのsystem eventも含む許可済みmetadataだけで、raw console/message・prompt/回答・stack・資格情報や全SDK/platformログのviewerではありません。AIの20失敗batchは変更しません。既存収集/Log Analytics Readerを再利用し、追加logging service/roleは不要です。
**`configure_logging`はINFO固定で`LOG_LEVEL`を読みません。** `LOG_LEVEL=DEBUG`では収集されず、DEBUGの`request_validated`も既定では落ちます。DEBUG空表示は要求欠落の証拠ではありません。変更は別の実装/privacy/費用判断です。
