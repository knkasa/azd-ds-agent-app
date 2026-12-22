# Benefit Search：ローカルAgent＋MCP開発ガイド

## 文書の対象と構成

開発者・レビュー担当者向けの、実装済みローカル構成の仕様・起動参照・検証範囲です。
構成は「処理境界」「CSV／SQLite」「MCP検索」「HTTP／結果更新」「会話と認証」「ローカル利用」「Azure配置」「検証範囲」です。
通常画面は最初から日本語チャットと結果欄を表示し、結果は最大20件のカード・詳細ダイアログで確認します。
会話に加え、確定条件のチップの×・並び順選択からも条件を変更できます。旧全件表示の仕様は適用しません。

## 処理境界と参照元

| 層 | 参照元・責務 |
| --- | --- |
| ブラウザ | [App.tsx](../apps/frontend/src/App.tsx)と[api.ts](../apps/frontend/src/api.ts)。Vite／Nginx経由でHTTP chatだけを呼ぶ |
| 結果 | [ServiceResults.tsx](../apps/frontend/src/ServiceResults.tsx)。最大20件のカード、説明・タグ、詳細ダイアログ、条件操作 |
| HTTP | [service_search.py](../apps/backend/src/service_search.py)。要求検証、切断監視、応答形式 |
| Agent | [service_agent.py](../apps/backend/src/service_agent.py)。`Agent`・`AgentSession`・`MCPStdioTool`、実検索結果の照合 |
| モデル | [clients.py](../apps/backend/src/clients.py)の`service_model_client`。既存の非同期`AIProjectClient.get_openai_client()`を`OpenAIChatClient`へ渡す |
| MCP | [service_mcp.py](../apps/backend/src/service_mcp.py)。FastMCPによる4個の読取専用ツール |
| データ | [service_catalog.py](../apps/backend/src/service_catalog.py)。CSV全件検証、SQLiteの取込・接続・検索 |
| 起動 | [main.py](../apps/backend/src/main.py)のlifespan。[preview.py](../apps/backend/src/preview.py)はサービス専用構成 |

Python **3.12** / FastAPIとMicrosoft Agent Framework core **1.26.0**を使い、HTTP親プロセスが自身と同じPython環境でレビュー済みMCPモジュールだけを起動します。
コマンド・モジュール・絶対DBパスはアプリ側が決め、利用者・モデルから受け取りません。
公開MCPサーバー、任意SQL、Text-to-SQL、ファイル操作、webツールは追加していません。
MCP自体はモデルを呼ばず、モデルアクセスはHTTPアプリ側のAgentが所有します。

Agentには許可値への対応付け、会話中の条件変更・解除、短い日本語の条件／件数要約を指示します。
「ひとり」はタグ「一人向け」、「東京」は地域「東京都」等へ対応付けますが、DBにないラベルは使いません。
対応しない語を`keyword`へ使う場合や、「安い／高い／人気／評価が高い」をしきい値ではなく並び順と解釈した場合も短く説明する方針です。
挨拶・無関係な質問にはツールを呼ばず、カードの各行・価格・IDの羅列を回答へ重複させないよう指示しています。
これはモデルへの指示であり、あらゆる入力での実モデル追従を保証したものではありません。

<a id="csv-sqlite-search"></a>

## CSV＋SQLiteのデータ・検索契約

### 原本・永続先・起動時の置換

旧サービス検索には自分のCSV入力が必要です。同梱のサービスCSVは削除しました。Python標準`sqlite3`を使い、別DBサーバーは不要です。
HTTPアプリは毎回の起動時にUTF-8 BOM対応でCSVを全件検証し、型変換後、明示的なトランザクションで`services`テーブルを置換します。
DBファイルが残っていても次のHTTP起動では再取込します。手動でDBだけを書き換えても原本へは反映しません。
不正行を飛ばしたり部分成功・空の成功にしません。置換失敗はロールバックし、既存スナップショットを壊しません。

| 設定 | 対象 |
| --- | --- |
| CSV入力 | 同梱サンプルはありません。`SERVICE_SEARCH_DATA_PATH`で自分のCSVを指定 |
| `SERVICE_SEARCH_DATA_PATH` | CSV入力だけの上書き先。指定先が不正でも既定CSVへ戻らない |
| DB既定値 | [生成DBの既定パス定義](../apps/backend/src/service_catalog.py)参照 |
| `SERVICE_SEARCH_DB_PATH` | SQLite出力／共有先の上書き先。HTTPプロセスが書き込める場所が必要 |

DBはアプリ終了後も残り、[.gitignore](../.gitignore)で既定DBと付随ファイルを除外します。
独自名の上書き先も機密性・Git除外・権限を管理してください。ファイル保存はクラウドの永続ボリューム保証ではありません。
MCPはHTTPアプリと**同じ絶対パスの既存DB**を読取専用で開き、CSV取込・DB作成・再構築をしません。
検索／一覧取得ごとに接続を所有して閉じ、接続をスレッド間で使い回しません。検索時のCSV再読込はなく、CSV変更は再起動で反映します。

### `services`の正確な11列

列名は元のcamelCaseを維持し、正規化用列などを追加しません。新MCP／chatの各行もこの11項目を返します。

| 列名 | SQLite型・意味 |
| --- | --- |
| `serviceId` | TEXT、空白だけ・重複を拒否する主キー |
| `serviceName` | TEXT、サービス名 |
| `categories` | TEXT、元のJSON文字列配列 |
| `regions` | TEXT、元のJSON文字列配列 |
| `benefitPrice` | INTEGERまたはNULL、日本円（JPY）の優待価格 |
| `requiredPoints` | INTEGERまたはNULL、購入に必要なポイント数 |
| `tags` | TEXT、元のJSON文字列配列 |
| `summary` | TEXT、説明。カード・詳細ダイアログに表示 |
| `detailUrl` | TEXT、詳細URL。返却するが画面にはリンク化しない |
| `usageCount` | INTEGER、非負の利用回数。デモの合成値 |
| `reviewRating` | REALまたはNULL、0～5の評価。デモの合成値 |

配列はDBでも新APIでも**JSON TEXT**です。表示時だけ展開し、比較用のNFKC＋casefoldで保存値を書き換えません。
価格・必要ポイントの空欄はNULL、0は数値0です。現在のCSVにも必要ポイントの空欄があります。
画面では価格NULLを「価格未設定」、ポイントNULLを「未設定」と表示し、0と同一視しません。`requiredPoints=0`はポイント不要で、`benefitPrice=0`の0円とは別です。
円換算、価格からの控除、実際にポイントが消費されるか等の未定義の決済ルールは仮定しません。

### MCPツールと検索条件

`search_services`、`list_categories`、`list_regions`、`list_tags`だけを公開します。
一覧ツールはDBから重複のない現行ラベルを取得し、検索引数の`Annotated`／`Field`の説明にもDB由来の許可値を含めます。
未知ラベルは検索エラーとし、任意の値への置換・無条件検索への拡張はしません。

| `search_services`引数 | 条件 |
| --- | --- |
| `categories` | 指定カテゴリのいずれか（OR）。NFKC＋casefold後に要素完全一致 |
| `regions` | 指定地域のいずれか（OR）。同上 |
| `tags` | 指定タグをすべて含む（AND） |
| `keyword` | `serviceName`または`summary`だけへのNFKC＋casefold後のLIKE部分一致。`%`・`_`・エスケープ文字はリテラル |
| `min_price`／`max_price` | JPY価格の下限／上限、境界込み。指定時は価格NULLを除外 |
| `max_points` | 必要ポイント上限、境界込み。指定時は必要ポイントNULLを除外。0も有効な上限 |
| `sort_by` | Literalの`price_asc`（既定）／`price_desc`／`rating_desc`／`popularity_desc`のみ |
| `limit` | 1～20、既定20。SQLの`LIMIT`と応答検証で最大20行を厳密に制限する |

異なる項目はANDです。配列の未指定／空配列はその項目の絞り込みなし、数値の未指定はその上下限なしです。
矛盾する上下限・範囲外の数値を拒否します。並び順はNULLを末尾、同値は`serviceId`昇順です。
SQL値はパラメーターで渡し、列・演算子・並び順はサーバー側の固定定義から選択します。
戻り値は`rows`（最大20行）、`total_count`（上限前の全ヒット数）、`truncated`（全件数が返却行数を超えるか）です。
0件や上限超過でも条件を自動で緩めず、複数検索の結果を混ぜません。

<a id="仮apiと実装境界"></a>

## HTTP APIと検索結果の更新

現行の入口は`POST /api/service-search/chat`です。要求は`message`と任意の`conversation_id`・`action`です。
`message`はtrim後1～4,000文字、会話IDはサーバー発行の正規UUIDを使い、履歴やツール結果をクライアントから受け取りません。

| 成功応答の項目 | 意味 |
| --- | --- |
| `reply` | Agentの日本語回答 |
| `conversation_id` | 会話継続用UUID |
| `table_update` | 検証済み`rows`・`total_count`・`truncated`、または`null` |
| `search_context` | 最後に成功した実検索の確定条件・並び順・件数上限。未検索なら`null` |
| `request_id` | サーバー生成の問合せ用ID |

自然文による検索では、**今回の実行**の`AgentResponse.messages`で最後に現れる`search_services`の`function_call`を採用します。
対応するtool側`function_result`を`call_id`で照合し、`MCPStdioTool`の`structured_first`由来JSONを`ServiceSearchResult`へ検証します。
assistantの自由文・過去の会話・クライアント提供値から結果や確定条件を再構成しません。

| 今回の実行結果 | 検索結果の扱い |
| --- | --- |
| 検索なし、雑談、一覧ツールだけ | `table_update`は`null`。前のカード・条件を維持 |
| 最後の検索が成功 | その結果へ置換。複数回なら最後だけ |
| 最後の検索が0件 | 空の`rows`へ置換し、前の行を消す |
| 最後の検索が欠落・失敗・不正 | 502 `invalid_tool_result`。以前の成功結果へ戻らない |
| 通信・モデル等の失敗 | エラーを表示し、最後に受理したカード・条件・会話IDを保持 |

共通のrequest ID、安全なエラー形式、`Cache-Control: no-store`を維持し、不正応答を0件成功にしません。
フロントはCSVや全行を先読みせず、SQLにも直接アクセスしません。
結果は名前・カテゴリ・地域・JPY価格・説明・評価・タグのカード表示です。
詳細ダイアログではサービスID・必要ポイント・利用回数も確認でき、追加の取得APIは呼びません。
総件数と表示件数を示し、`truncated`なら条件追加による絞り込みを案内します。

### 条件チップ・並び順と会話の同期

`search_context`は`categories`・`regions`・`tags`（文字列配列）、`keyword`・`min_price`・`max_price`・`max_points`（未指定は`null`）、
`sort_by`・`limit`を持ちます。結果行や回答文から条件を推測せず、最後の実検索の引数と既定値をサーバーが保持します。

検索済み会話では、`message`・`conversation_id`に次のいずれかの`action`を追加できます。

- `{ "type": "remove_filter", "field": "regions", "value": "東京都" }`：配列条件の指定要素だけ解除。`categories`・`tags`も同様。
- `{ "type": "remove_filter", "field": "max_price" }`：単一条件を解除。`keyword`・`min_price`・`max_points`も同様。
- `{ "type": "set_sort", "sort_by": "popularity_desc" }`：他の条件を維持して並び順を変更。値はMCPと同じ4種類。

操作はLLMの自然文解釈に任せず、サーバーの確定条件に適用してMCPで再検索します。表示中の20件だけを並べ替えません。
会話IDなし・検索前・不正な操作はエラーとし、旧キーワードAPIへ切り替えるフォールバックはありません。
成功時だけ結果・条件・並び順を確定し、後続の会話にも更新後の条件を渡します。失敗・キャンセルでは以前の状態を保持します。
ブラウザは検索中の条件操作を無効化し、再試行では同じ操作を送信します。新しい会話では結果と条件の両方をリセットします。

存在しない条件の解除・会話IDなしの操作は422 `invalid_action`、検索前の会話への操作は409 `search_context_required`です。
未知／失効した会話は既存の404 `conversation_expired`、不正な操作形式は422 `invalid_request`を返します。
このUIは`search_context`を必須検証するため、バックエンドとフロントエンドを対応する版へ更新してください。

### 別契約として保持するAPI

- `GET /api/service-search/demo`：旧全件取得。
- `POST /api/service-search`：旧`query`／`keywords`等の検索。snake_case候補、上限なし、既定`popular`を維持。
  互換の`ServiceCatalog.search_services`はタグ内OR等の旧条件で、新MCPの`ServiceCatalog.search`とは別契約です。
- `POST /api/chat`：旧PDF RAG。`question`と任意カテゴリ、回答・引用を扱う別契約。

通常画面はこれらを呼びません。`src.preview:app`は新chatと旧サービスAPIを含みますが、PDF RAG・文書カテゴリ・PDF配信は公開しません。診断API（`/api/diagnostics`）は`DIAGNOSTICS_ENABLED=true`のときだけ、別Basic認証で公開します。
旧RAG併用の`src.main:app`は既存機能を保持します。サービスchatにはRAGのLanguage PII検査を適用していません。

## 会話・認証・プライバシー・費用

- `AgentSession`はプロセスメモリーのみ。無操作30分、最大64会話、各30成功ターンが上限で、再起動で失効します。
  未知／失効IDは404 `conversation_expired`、ターン上限は409 `conversation_limit`、受付・同一会話処理中等は429 `server_busy`です。
  worker／replica間の共有・永続会話DB・個人アカウントへの関連付けはありません。
- UUIDは所持者が会話を継続できる**デモ用capability**で、個人認証・所有者確認ではありません。
  Azureの共有Basic認証は入口の共有資格情報であり、UUIDを個人に結び付けません。IDを他者と共有しないでください。
- provider保存は`store=False`、質問・回答本文のログなしが既定で、framework instrumentationも無効化しています。
  ただし会話文脈・必要なツール結果はモデルへ送ります。全provider／platformのゼロ保持保証ではありません。
  機密情報・個人情報・資格情報は入力しないでください。
- サーバー期限は既定120秒（`RAG_REQUEST_TIMEOUT_SECONDS`）、ブラウザは150秒。
  Agentの関数呼出は逐次です。`max_iterations=6`・`max_function_calls=12`はframeworkが**バッチ処理後に判定するベストエフォートのしきい値**で、
  同一バッチ分の超過があり得ます。厳密な実行回数・ツール呼出数・課金上限ではなく、SQLが強制する返却最大20行とは別です。
  MCP要求の上限は30秒で、要求全体の設定期限が短ければそちらに合わせます。有料のAgent実行・モデル要求を自動再試行しません。
  手動再試行でも課金が重複し得ます。切断・タイムアウトはAzure受理後の処理／課金停止を保証しません。

## ローカル利用の参照

PowerShell 7以上、Python 3.12系、Node.js 22.13以上とnpmが必要です。
依存は既存の[セットアップ](../scripts/setup-local.ps1)、[バックエンド固定依存](../apps/backend/requirements.txt)、
[開発用依存](../apps/backend/requirements-dev.txt)、[フロント依存](../apps/frontend/package.json)を参照します。DBサーバー・Dockerは不要です。

| 設定 | サービスchatでの用途 |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT` | 既存Foundry projectのHTTPS endpoint。実モデル利用に必須 |
| `CHAT_MODEL_DEPLOYMENT_NAME` | 既存の対応モデルdeployment名。実モデル利用に必須 |
| `AZURE_CLIENT_ID` | ローカルは通常未設定でAzure CLIだけを利用。クラウドは承認済みユーザー割当MIのclient ID |
| `SERVICE_SEARCH_DATA_PATH`／`SERVICE_SEARCH_DB_PATH` | 原本CSV／書込可能なSQLite先の任意指定 |
| `DIAGNOSTICS_ENABLED` | 通常は`false`。`true`にすると、サービス専用起動でも別Basic認証の診断ダッシュボードとバックグラウンド診断タスクが有効 |
| `AZURE_AI_PROJECTS_CONSOLE_LOGGING`／`AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING` | 未設定または`false` |

Search・Language・PDF Storageの設定はサービスchatには不要ですが、モデル権限・クォータは必要です。
モデルなしでもUI起動・DB準備・旧検索APIの確認はできますが、通常chatの成功は確認できません。
設定の参照元は[.env.example](../.env.example)です。dotenvは自動読込されません。

モデル要求が403で、本文に`Microsoft.CognitiveServices/accounts/AIServices/agents/write`の不足が示される場合は、
接続先プロジェクトに対する呼出元のデータ操作権限を確認します。サブスクリプションのOwner／Contributorだけでは代用できません。
承認を得たうえで、対象プロジェクトに限定したFoundry User（旧Azure AI User）等の適切な権限を管理者が付与します。
この権限不足への対処としてキー認証やネットワーク公開範囲を変更する必要はありません。
ロールの権限範囲は[MicrosoftのFoundry RBAC資料](https://learn.microsoft.com/en-us/azure/foundry/concepts/rbac-foundry)を参照してください。

[PowerShell起動補助](../apps/backend/start.ps1)の`-ServiceOnly`と[シェル起動補助](../apps/backend/start.sh)の`service`モードは実装済みです。
どちらも[preview.py](../apps/backend/src/preview.py)の`src.preview:app`を選択し、未指定時は旧RAG併用の`src.main:app`です。
[フロント起動補助](../apps/frontend/start.ps1)とViteを利用し、画面は<http://127.0.0.1:5173>、
APIは<http://127.0.0.1:8000>、API仕様は<http://127.0.0.1:8000/docs>です。
環境選択は[ローカル開発](local-development.md)を参照してください。Vite/APIは未認証のためループバック限定です。
サービス専用の`/ready`はDB検査、`/health`は生存確認だけで、モデル接続の証明ではありません。
CSV不正ならサービス専用は起動失敗です。旧RAG併用では安全なログとサービスAPIの503へ分離します。

## 現行のAzure配置経路

**同じルートコマンドが現在のショッピングアプリを配置します。追加mode flagはなく、旧RAG専用という以前の説明を置き換えます。** [プレースホルダーのみのコマンド例](deployment.en.md#noninteractive-deployment-from-one-configuration-file)と[配置手順](deployment.md)を参照してください。
[azure.yaml](../azure.yaml)はbackendの`project: .`・[Dockerfile.preview](../apps/backend/Dockerfile.preview)・`context: .`を使い、frontendのビルド経路は変更しません。Foundry account/project・chat/embeddingモデル、Storage、Search以外のroles/outputはルートBicepに残ります。Search資源・接続・grantは作らず、旧Search設定は警告付きで実効値・新しい確定設定から除外します。runtimeはCSV→SQLite→MCPで、CSVのSearch索引登録・PDF列挙・`pypdf`・upload・Search設定／indexer・CU probeもありません。
配置用Python 3.12依存は既存[setup-deployment.ps1](../scripts/setup-deployment.ps1)で事前準備し、Azure CLI・`containerapp`拡張・azd・Bicepと両CLI認証も手動準備します。deployは自動導入／ログインしません。`ModelsVerified: true`に先立つregion／モデル／SKU／容量／quota確認と、subscription Contributor＋全role assignment権限相当が必要です。
共有設定のモデル／capacity・対象・承認・自動命名は維持し、`ProvisionPageContainer`・`pdfPreviewEnabled`は`false`、CU modelは除去済みです。旧true／非空CU入力は外部preflight前に拒否し、残存azd `CONTENT_*`は実効値へ取り込まず、PDFは無効に固定します。診断は配置Workflowが明示的に有効化した場合だけ有効です。
対象保護・credential hash／再利用・`azd provision`1回・`azd deploy --all`は維持します。**共有`AutoGenerateNames: true`を繰り返すと新しいRGになるため、同じ対象には表示された確定pathと同じBasic資格情報を使います。** 異なる明示資格情報はrotationになり得ます。旧PDF確定設定は対象名・`DeploymentId`を保持した[明示移行](deployment.md#旧pdf確定設定の移行)が必要です。
backend readinessは8000 `/ready`のSQLite検査、liveness／startupは`/health`です。配置検査は実revision／image／probe、Foundry project／chat model設定・backend MI client ID・CSV/DB path、frontend HTTPS health／Basic保護を照合し、モデル等のdata endpointへ要求しません。日本語chat・9列表の最終機能確認は別途承認する有料手動試験です。既存Searchは自動削除されず、別途明示承認した削除まで課金されます。Storage・embedding等も削除せず、資源・モデル・remote buildのゼロ課金保証はありません。
旧RAGソース・Dockerfile・単独PDF utilityの保持は、ルートRAG配置の継続ではありません。[専用プレビュー2経路](service-search-deployment.md)は別CLIで、Foundry・モデル・Searchを作らず、外部接続済みFoundry／MI権限が必要です。Actions表示名は **Deploy Benefit Search**、定義名は[deploy-rag.yml](../.github/workflows/deploy-rag.yml)のままで、診断用に`DIAGNOSTICS_AUTH`が必要です（専用プレビュー2経路は診断を無効のままにします）。

<a id="card-ui-verification"></a>

## カードUI・条件操作の検証（2026-11-25）

- バックエンドの会話・HTTP・MCP・互換キーワード検索・SQLiteの関連5ファイル：448件成功。
  実MCP／FastMCP／SQLiteを使う条件解除・全ヒット対象の並べ替え・後続会話への条件同期も対象です。
- フロントエンド全体：635件成功。TypeScript型検査・本番ビルド成功。
  初回の並列実行で既存配信設定テスト1件が時間切れとなり、単独再実行と並列数2での全件再実行は成功しました。
- ブラウザ：模擬応答で20カード、説明・タグ、詳細ダイアログ、Escapeとフォーカス復帰、条件操作を確認。
  幅1,440／1,200／800／390pxと長い英数字の名前・地域・タグでも横方向のページはみ出しはなく、
  デスクトップのカード一覧は最大高65dvhの独立スクロールを確認しました。
- 実HTTPのreadiness・OpenAPI、操作の422／404エラーと問い合わせID付き応答を確認しました。
- 初回は実モデルへの最小要求がHTTP 403で拒否され、画面からの会話検索は503でした。
  原因は呼出元の`Microsoft.CognitiveServices/accounts/AIServices/agents/write`不足でした。
  利用者の承認後、現在のログインユーザーに対象プロジェクト限定のFoundry Userを追加し、割当の永続化と実モデルの正常応答を確認しました。
  サブスクリプション／アカウント全体への追加付与、キー認証・ネットワーク設定の変更は行っていません。
- スタブなしのブラウザー→HTTP→Agent→実Foundryモデル／MCP／SQLite経路で、次の操作が成功しました。
  - 東京・料金の安い順で12件を検索し、カード・説明・タグを表示。
  - 地域チップの解除で全24件中20件と上限の案内を表示。
  - 評価の高い順への変更で全ヒットを対象に再検索し、返却された20件の評価降順を確認。
  - 詳細ダイアログを開き、Escapeで閉じて元のボタンへのフォーカス復帰を確認。
  - 後続会話で上限3,000円を追加して18件を表示。解除済みの地域を復活させず、評価順を維持。
  - 検索不要の返答は`table_update: null`となり、18カードと条件を保持。
  - 存在しないキーワードの検索で0件となり、既存カードを空表示へ更新。
  以上は限定した手動シナリオの確認で、回答品質の網羅的評価ではありません。

検証用サーバー・一時DBは終了／削除済みです。既存の利用者起動サーバーは変更していません。
この変更のAzure配置・コンテナー実起動は行っていません。以下はマージ元の過去の検証記録です。

<a id="final-local-verification"></a>

## 実装・配置・検証範囲（2026-11-23）

HTTP・Agent・MCP・SQLite、日本語会話／比較表、サービス専用ランチャーは実装済みです。
[フロントソースREADME](../apps/frontend/src/README.md)と[フロント試験README](../apps/frontend/tests/README.md)も現行chat／表の契約を説明しています。
旧カード／全件表示／一時メモリーDB向けの過去の結果は、現行実装の検証証拠ではありません。

[Dockerfile.preview](../apps/backend/Dockerfile.preview)は`SERVICE_SEARCH_DB_PATH`を**/app/data/services.db**に設定済みです。
データディレクトリを作成し`app:app`所有にするため、実行ユーザーのUID/GID 10001がDBを書き込める構成です。
CSV入力とDB出力は別の設定で、コンテナー内ファイルを永続ボリュームとは扱いません。

以下はアプリ実装時点の既存ローカル検証記録で、ルート配置変更後の最終再集計ではありません。

| 確認対象 | 現在の状態 |
| --- | --- |
| バックエンド全件の最終pytest | **2,279件成功・0件失敗（579秒）** |
| Ruff lint／書式 | バックエンド全体のlint成功、変更したPython 14ファイルの書式確認成功。未変更の[test_api.py](../apps/backend/tests/test_api.py)には既存の書式警告が残り、未修正。全体の書式確認成功とは扱わない |
| Agent／HTTP・SQLite／MCP等の対象試験 | **135件成功**、上記2,279件に含む。実MCP stdioとframeworkの`ScriptedClient`による自動ツール呼出、および実`OpenAIChatClient`／OpenAI providerをオフラインの`httpx2.MockTransport`で検証。実Foundryモデルへの呼出ではない |
| フロントエンド試験 | **619件成功・0件失敗**。`--testTimeout 15000 --maxWorkers 2`の条件。先行する既定条件の実行ではPOSIX関連試験1件が5,000msのタイムアウトで失敗 |
| ランチャー試験／フロントエンドビルド | ランチャー**3件成功**、npmビルド・型検査成功 |
| インフラ／配置補助のオフライン試験 | Node契約試験**36件成功**。配置・初回構築スクリプト試験も成功し、Azure境界は完全にmock |
| 生成したローカルDB | [既定DBパスの定義](../apps/backend/src/service_catalog.py)に従う実DBで**24件・正確な11列**、読取専用接続、`S009`を含む価格境界の包含を確認 |
| ブラウザー表示・操作 | **合成データのルートスタブ**で20行、NULLの「-」・0の「0」、検索なしで表を維持することを確認。実Agent HTTP経由のブラウザーE2E・実Foundryモデルの検証ではない |
| レスポンシブ表示 | 上記スタブで**1440×900・390×844・1024×600**を確認。文書全体の横方向overflowはなく、表自身のスクロール領域を使用 |
| 現行Docker／コンテナー実行 | 未実施。書込先・所有権の定義と実コンテナー検証を区別する |
| 実モデル呼出・ライブAzure呼出 | 未実施。実モデルの回答品質・条件継承・権限・クォータは未検証 |
| 現行構成のAzure配置 | 未実施。旧AIなしプレビューの配置履歴とは別 |

現行ルートの配置設定・readiness・Workflow・インフラ契約もオフライン検証済みですが、実Azure配置やモデル受入を証明しません。
[プレビュー配置ガイド](service-search-deployment.md)の専用2経路はFoundry・モデル・Azure AI Searchを構築しません。ルート配置はFoundry・モデルを保持・構築しますが、Searchは構築しません。両経路を混同せず、以前のAIなし環境の単なるイメージ更新でモデル接続設定・MI権限が追加されるとは扱わないでください。
将来の実モデル・配置受け入れは、対象・権限・費用・会話のプロセス局所性を確認した別の承認作業です。

## 公式資料と用語の一貫性

- [Microsoft Learn：Local MCP tools](https://learn.microsoft.com/en-us/agent-framework/agents/tools/local-mcp-tools)
- [Microsoft Learn：Running agents](https://learn.microsoft.com/en-us/agent-framework/concepts/agents/running-agents)
- [Microsoft Learn：OpenAI provider](https://learn.microsoft.com/en-us/agent-framework/agents/providers/openai)
- [Microsoft Learn：Python 2026 significant changes / release guide](https://learn.microsoft.com/en-us/agent-framework/support/upgrade/python-2026-significant-changes)

外部資料はAPIの参照先であり、リポジトリの固定依存や実行結果の代替ではありません。
`OpenAIChatClient`は現行PythonのResponsesクライアント名で、旧名やChat Completionsと混同しません。
「ローカル」はHTTP・MCP・SQLiteの実行場所、「永続DB」はCSV由来スナップショットのファイル保存、
「会話履歴」は一時的な`AgentSession`です。DBと会話の永続化、chat APIの追加とモデル構築は別です。
