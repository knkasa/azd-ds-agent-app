# ローカル開発

日本語 | [English](local-development.en.md)

## 現行Benefit Search：開発者向けの起動参照

通常画面は**日本語チャット＋9列・最大20件の比較表**です。Python 3.12 / FastAPIの`Agent`・`OpenAIChatClient`が
既存Foundryの非同期`AIProjectClient.get_openai_client()`を利用し、レビュー済みFastMCPサブプロセスを`MCPStdioTool`で呼びます。
ローカルなのはHTTP・MCP・SQLiteであり、実際の会話はAzureモデルを使います。詳細は[開発ガイド](service-recommend-development.md)を参照してください。

### 準備・ローカル起動の流れ

1. PowerShell 7以上、Python **3.12系**、Node.js **22.13以上**とnpmを準備します。
     [既存セットアップ](../scripts/setup-local.ps1)と[固定開発依存](../apps/backend/requirements-dev.txt)を参照し、対象の仮想環境を確認します。
     依存取得は配布元への接続が必要ですが、DBサーバー・Docker・Azure資源作成は不要です。
2. バックエンドを起動するプロセスへ下表の設定を渡します。dotenvは自動読込されません。
     UI起動・DB準備・旧検索APIにはAzure不要ですが、通常chatの成功には準備済みモデル・権限・クォータが必要です。
3. [PowerShell起動補助](../apps/backend/start.ps1)の`-ServiceOnly`と[シェル起動補助](../apps/backend/start.sh)の`service`モードは実装済みです。
    どちらも[preview.py](../apps/backend/src/preview.py)のサービス専用`src.preview:app`を選択し、未指定時は旧RAG併用の`src.main:app`です。
4. 別端末の[フロント起動補助](../apps/frontend/start.ps1)を参照し、Viteを利用します。
     画面は<http://127.0.0.1:5173>、APIは<http://127.0.0.1:8000>、API仕様は<http://127.0.0.1:8000/docs>です。
     Viteは同一originの`/api`をAPIへ転送します。静的プレビューは通常のAPIプロキシの代替ではありません。

| 設定 | 現行サービスchatの用途 |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT` | 既存Foundry projectのHTTPS endpoint。実会話に必須 |
| `CHAT_MODEL_DEPLOYMENT_NAME` | 既存の対応モデルdeployment名。実会話に必須 |
| `AZURE_CLIENT_ID` | ローカルは通常未設定でAzure CLI認証のみ。クラウドは承認済みユーザー割当MIのclient ID |
| `SERVICE_SEARCH_DATA_PATH` | 旧サービス検索のCSV入力。同梱サンプルは削除したため、自分のCSVを指定 |
| `SERVICE_SEARCH_DB_PATH` | SQLite出力の任意上書き。[既定パスの定義](../apps/backend/src/service_catalog.py)に従う生成DBはGit対象外 |
| `RAG_REQUEST_TIMEOUT_SECONDS` | Agent要求全体の期限。既定120秒、ブラウザ150秒。有料要求の自動再試行なし |
| `DIAGNOSTICS_ENABLED` | 通常は`false`。`true`にすると、サービス専用構成でも別Basic認証の診断ダッシュボードとバックグラウンド診断タスクが有効 |
| `AZURE_AI_PROJECTS_CONSOLE_LOGGING`／`AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING` | 未設定または`false` |

サービスchatにSearch索引・Language・PDF Storage設定は不要で、RAGのPII検査を適用したとは扱いません。
モデル利用には既存CLI認証またはMIの実効権限が必要です。アプリ起動はログイン・RBAC付与・モデル配置を行いません。
`AZURE_CLIENT_ID`をローカルへコピーするとMI方式になり、CLIへフォールバックしません。
`VITE_*`は公開設定なので秘密値を渡さず、`VITE_API_BASE_URL`は通常空、`LOCAL_BACKEND_ORIGIN`はAPI待受先を変える場合だけ使います。

### 起動・会話の確認範囲

- HTTP起動はCSVを原本としてSQLiteの`services`をトランザクションで置換します。DBの11列・配列JSON TEXTは[検索契約](service-recommend-development.md#csv-sqlite-search)参照。
    MCPは同じDBを読取専用で開き、各操作の接続を閉じます。CSV変更は再起動で反映します。
- サービス専用の`/ready`はDB検査、`/health`は生存確認です。どちらもモデル疎通・権限の証明ではありません。
    `src.main:app`のRAG用readinessは別契約です。
- `POST /api/service-search/chat`の`table_update`が`null`なら表を維持、0件の検索なら空にします。
    最後の実検索だけを表示し、CSV・全行の先読み、旧カード表示は行いません。
- 必要ポイントNULLは「-」、0はポイント不要。価格は別のJPY項目で、円換算・控除・消費を仮定しません。
- サーバーの`AgentSession`は無操作30分・最大64会話・各30ターンで再起動時に失効します。
    ブラウザの履歴・会話IDはメモリーのみ。UUIDはデモ用継続権限で個人認証ではなく、共有Basic認証とも別です。
    `store=False`でprovider保存を無効にし、質問本文は既定で記録しません。

**ローカルVite/APIは未認証のためループバック限定です。機密情報は入力しないでください。**
バックエンド全件・フロントエンド等の最終ローカル試験と型検査・ビルドは成功しました。件数・実行条件・既存の書式警告は[最終ローカル検証](service-recommend-development.md#final-local-verification)を参照してください。
ブラウザー表示は合成データのルートスタブで確認済みですが、実Agent HTTP経由のブラウザーE2Eではありません。
実モデル呼出・ライブAzure呼出・現行Dockerコンテナーの起動・現行構成のAzure配置は未実施です。
以前のAIなし[プレビュー配置](service-search-deployment.md)は引き続きFoundry・モデルを構築しません。

## 以下は旧PDF RAG専用の起動・設定資料

以下のSearch・Language・PDF設定、`src.main:app`の起動例は保持するRAG用で、通常Benefit Searchの前提ではありません。
旧RAG画面は通常UIから呼ばれません。RAGの実回答・原PDF表示には構成済みAzure環境と権限が必要です。
以下の参照例は、現行Benefit Searchの実モデル・配置受け入れの証拠ではありません。

## 必要なツールと準備

- PowerShell 7以上。
- Python 3.12系。venvとpipを含む必要があります。3.13や3.14への自動切り替えはしません。
- Node.js 22.13以上とnpm。
- Azure CLIは実Azureへの質問時に必要です。azdとBicepは配置・全検証に必要で、画面起動だけには不要です。
- Docker Desktopは不要です。パッケージ導入には配布元への接続が必要です。

リポジトリのルートから実行します。

```powershell
pwsh -NoProfile -File .\scripts\setup-local.ps1
```

セットアップは有効化済みの`VIRTUAL_ENV`を優先し、なければルートの`.venv`を作成・再利用します。
選択した環境が欠落・破損・不完全・Python版違いなら停止します。別環境への無断置換やグローバル導入、Python自体のインストールは行いません。
`-PythonExecutable`は未作成の既定環境を作るランチャー指定だけに使います。有効化済み・作成済み環境の選択は変更しません。

配置・検証の`Get-RootPython`は有効環境 → ルート`.venv` → ルートがない場合だけバックエンド内`.venv`の順です。
**バックエンドの`start.ps1`は`VIRTUAL_ENV`を参照しません。** Python 3.12のルート環境を優先し、それ以外ではバックエンド内環境を作成・利用します。
独自環境を使う場合はそのPythonで直接Uvicornを起動してください。端末を開き直すだけでは環境は有効化されません。
セットアップ後の通常起動は次のとおりです。起動スクリプトも必要に応じて依存を導入するため、完全なオフライン起動とは限りません。

## 起動とプロセス環境変数

実Azureへ接続する場合は、バックエンドを起動する端末で環境変数を設定します。
[.env.example](../.env.example)をコピーするだけでは読み込まれません。設定は環境変数から取得し、変更後はバックエンドを再起動します。

```powershell
$env:AZURE_AI_PROJECT_ENDPOINT = 'https://<account>.services.ai.azure.com/api/projects/<project>'
$env:AZURE_SEARCH_ENDPOINT = 'https://<search-service>.search.windows.net'
$env:AZURE_SEARCH_INDEX_NAME = '<populated-page-index>'
$env:CHAT_MODEL_DEPLOYMENT_NAME = '<chat-deployment>'
$env:AZURE_LANGUAGE_ENDPOINT = 'https://<foundry>.cognitiveservices.azure.com'
$env:CITATION_ALLOWED_HOSTS = '<source-account>.blob.core.windows.net'
Remove-Item Env:AZURE_CLIENT_ID -ErrorAction SilentlyContinue
pwsh -NoProfile -File .\apps\backend\start.ps1
```

すべてのプレースホルダーを実環境の値へ置換してください。実質問の前にAzure CLIで対象テナントへ認証し、適切なサブスクリプションを選びます。
`AZURE_CLIENT_ID`がないローカル環境はAzure CLI認証だけを使用します。環境Secret・azd認証・対話認証への自動フォールバックはしません。
AzureアプリのマネージドID client IDをローカルへ取り込むと、CLIではなくマネージドID認証になり、CLIへ戻りません。
Foundryモデル利用とSearch Index Data Readerの実効権限が必要です。ARM Contributorだけでは十分ではありません。
さらに、同じFoundryアカウントでLanguageを利用するCognitive Services User権限が必要です。projectのモデル権限だけでは不足します。
`AZURE_LANGUAGE_ENDPOINT`は必須で、Foundry accountのroot URLです。project/OpenAI URL・ポート・追加path・query・fragmentは使えません。
必須の[入力PII検査](architecture.md#必須の入力pii検査)が失敗すると、Planner・Search・Writerを呼びません。`/ready`は設定検査だけで、実検査やRBAC確認ではありません。

別のPowerShell端末でフロントエンドを起動します。

```powershell
pwsh -NoProfile -File .\apps\frontend\start.ps1
```

<http://127.0.0.1:5173>を開きます。Viteは`/api`を既定で<http://127.0.0.1:8000>へ転送します。
API仕様画面は<http://127.0.0.1:8000/docs>です。Azure設定なしでも起動できますが、`/ready`と質問応答は構成エラーになります。`/health`は生存確認だけです。
停止は各端末でCtrl+Cです。使用済みポートの既存プロセスを無断で停止しないでください。

| 設定 | 用途 |
| --- | --- |
| `PDF_PREVIEW_ENABLED` | 原PDF表示を有効化。実行時設定の既定値は`false`で、配置側の明示設定とは区別する |
| `AZURE_LANGUAGE_ENDPOINT` | 必須の入力検査先。既存Foundry accountの`https://<foundry>.cognitiveservices.azure.com` |
| `AZURE_STORAGE_ACCOUNT_NAME`、`AZURE_STORAGE_CONTAINER_NAME` | 元PDFを保存したStorage。派生ページ用コンテナではない |
| `CITATION_ALLOWED_HOSTS` | 元Storageの正確なDNSホスト名。URL・ワイルドカード・IPは不可。空・不正値で引用URLを除去する |
| `LOCAL_DIAGNOSTICS_ENABLED` | `true`でローカルファイルログ・SQLiteエラー履歴を有効化 |
| `DIAGNOSTICS_ENABLED` | 既定`false`。Azure接続を使う管理者ダッシュボードで、ローカル履歴とは別機能 |
| `AZURE_AI_PROJECTS_CONSOLE_LOGGING`、`AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING` | 未設定または`false`。`true`は情報漏えい防止のため構成エラー |

PDFにはStorage Blob Data Readerと実際のネットワーク到達性も必要です。カテゴリ・引用URL・文書IDは権限ではありません。
診断とエラー履歴の利用は[運用資料](operations.md#ログとエラー診断)、全設定は[バックエンドREADME（英語）](../apps/backend/README.md)を参照してください。
ローカル履歴はAzure不要ですが、`/diagnostics`のAPIには診断用Basic Secret、workspace ID・backend名、Storage/Foundry/モデル設定とCLI権限が必要です。Viteは画面自体を認証せず、診断APIはbackendで認証します。
有効化すると閲覧しなくても定期的なAzure照会・モデル呼び出しが発生し得ます。通常のオフライン開発では無効のままにし、[診断運用](operations.md#診断ダッシュボード)を確認してから利用してください。Secretを`VITE_*`やdotenv参照例へ書き込まないでください。

独自の有効化済み環境で、暗黙の依存導入なしに起動する例です。

```powershell
Push-Location .\apps\backend
try {
    python -m uvicorn src.main:app --host 127.0.0.1 --port 8000 --no-access-log
} finally { Pop-Location }
```

この`python`が意図した仮想環境の3.12であることを確認してください。
フロントエンドは依存準備済みなら`npm.cmd --prefix apps/frontend run dev`で直接起動できます。
`VITE_*`は公開ビルド設定です。SecretやAzure内部ホスト名を入れないでください。`BACKEND_ORIGIN`はAzure配置時のNginx起動設定で、通常のVite起動には不要です。
`npm run preview`はAPIプロキシを設定しないため、通常のローカルAPI確認には`dev`を使います。

## オフライン検証

依存準備とBicep導入後、リポジトリのルートで実行します。

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
```

PowerShell・JSONの構文、設定契約、オフラインスクリプト試験、フロントエンドのテスト・型検査・ビルド、バックエンドのpytest・Ruff、Bicepコンパイルを確認します。
Azureログイン・資源変更・ツール自動導入は行いません。通常のローカル試験・ビルド生成物は作成され得ます。

| 指定 | 範囲 |
| --- | --- |
| `-StaticOnly` | 静的契約とオフラインスクリプト試験。アプリ実行・Bicepコンパイルなし |
| `-ScriptsOnly` | スクリプト構文・JSON・オフライン補助試験 |
| `-SyntaxOnly` | パーサー検査のみ。Windows PowerShell 5.1でも可。7での実行互換性を保証しない |

インフラ契約試験は全検証スクリプトとは別に実行します。

```powershell
node --test .\infra\tests\contracts.test.mjs
```

バックエンド試験は外部ソケットを遮断し、フロントエンド試験はFetchを模擬します。成功しても実Azure・モデルの受け入れを代替しません。
合否・残課題の読み方は[検証状況](validation-results.md)を参照してください。実施していない試験結果は記載しません。

## Windowsの実行ポリシー

組織の署名・実行ポリシーに従ってください。`npm`のPowerShell shimが制限される場合は`npm.cmd`を利用できます。
スクリプトは実行ポリシーを変更しません。管理されたGroup Policyを回避する`-ExecutionPolicy Bypass`を通常手順へ追加しないでください。
個別のランチャー指定、azd値の限定読込、合成PDFによる非Azure確認は[英語の詳細例](local-development.en.md)を参照してください。
