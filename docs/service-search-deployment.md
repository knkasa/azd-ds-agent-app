# Benefit Searchプレビュー版の配置

## 現行実装と配置済み環境の境界（2026-11-23）

運用・レビュー担当者向けの配置参照資料です。現行の承認済みローカル実装は、日本語チャット＋9列・最大20件の比較表です。
FastAPIの`Agent`／`OpenAIChatClient`が既存Foundryの非同期`AIProjectClient.get_openai_client()`を利用し、
`MCPStdioTool`がレビュー済みFastMCPサブプロセスを起動してSQLiteを読取専用で検索します。
旧キーワードAPIは互換性のため保持しますが、通常UIは`POST /api/service-search/chat`を使います。
データ・検索・会話の詳細は[開発ガイド](service-recommend-development.md)を参照してください。

現行構成の最終ローカル試験結果は[開発ガイドの検証記録](service-recommend-development.md#final-local-verification)を参照してください。
**実モデル呼出・ライブAzure呼出・現行Dockerコンテナーの起動・現行構成のAzure配置は未実施です。**
後述の2026-11-20の公開HTTP・カード表示記録は旧AIなしプレビューの履歴であり、新chatの受け入れ証拠ではありません。

### ルート配置と専用プレビュー経路は別

**既存のルートコマンドは現行Benefit Searchを配置します。追加mode flagは不要で、旧RAG専用で使えないという説明は無効です。** [同じコマンドのプレースホルダー例](deployment.en.md#noninteractive-deployment-from-one-configuration-file)と[ルート配置手順](deployment.md)を参照してください。
[azure.yaml](../azure.yaml)はbackendに[Dockerfile.preview](../apps/backend/Dockerfile.preview)とルートcontextを選び、frontend経路は変更しません。ルートBicepはFoundry account/project・chat/embeddingモデル、StorageとSearch以外のrole/outputを保持・構築します。Search資源・接続・grantは作らず、旧Search設定は警告付きで実効値・新しい確定設定から除外します。CSV→SQLite→MCP検索にPDF/CU/Search索引処理は不要で、ルートからも呼びません。PDFプレビュー・診断は無効です。既存Searchは自動削除されず、別途明示承認した削除まで課金されます。Storage・embeddingも削除せず、資源・モデル・ビルドのゼロ課金保証はありません。
共有`AutoGenerateNames: true`の再使用は新しいRGを作ります。同じ対象には表示された確定pathと同じBasic資格情報を使い、変更値の明示はrotationになり得ます。旧PDF確定設定は対象名・`DeploymentId`等を保持した[移行コピー](deployment.md#旧pdf確定設定の移行)でPDFを無効化しCU model設定を除去します。旧true／非空設定は外部preflight前に拒否されます。
ルートの配置契約はオフライン検証済みですが、実Azure配置・モデル受入の証拠ではありません。モデル呼出をしない設定／MI client ID・SQLite readiness・HTTPS／Basic保護の確認と、別途承認する有料日本語chat機能確認を区別します。

### 専用プレビュー経路はFoundry・モデルを構築しない

既存のプレビュー用新規構築／更新スクリプトと[専用Bicep](../infra/service-search/main.bicep)は、
**Foundry account・project・モデルdeployment・Azure AI Searchを構築しません**。
新chatがAPIへ追加されたことと、配置スクリプトへAI構築が追加されたことは別です。
以前のAIなし環境をイメージ更新するだけで、モデル接続やMI権限が自動で整うとは扱わないでください。

| 現行chatを将来Azureで使うための別確認 | 境界 |
| --- | --- |
| `AZURE_AI_PROJECT_ENDPOINT`・`CHAT_MODEL_DEPLOYMENT_NAME` | 既存の承認済みFoundry／モデルを指すbackend環境設定が必要。現行プレビュー基盤は自動供給しない |
| モデル認証・権限・クォータ | ローカルはAzure CLI、クラウドは承認済みMI。ACRのAcrPullだけでは推論権限にならない |
| CSVとDB | CSVは原本、HTTP起動がSQLiteをトランザクションで置換。DB出力先は非rootユーザーが書き込める場所が必要 |
| コンテナー実装 | [Dockerfile.preview](../apps/backend/Dockerfile.preview)は`SERVICE_SEARCH_DB_PATH`を**/app/data/services.db**に設定し、データディレクトリの作成・`app:app`所有権を実装済み。UID/GID 10001の書込先定義であり、実コンテナー起動は未検証 |
| 会話 | メモリーのみで無操作30分・最大64会話・各30ターン。再起動で失効し、worker／replica間で共有しない |
| アクセス | 既存の共有Basic認証は維持。会話UUIDはデモ用の継続権限で個人認証・会話所有者確認ではない |
| 費用・保持 | モデル呼出は課金対象。有料要求の自動再試行なし。`store=False`・質問本文ログなしが既定で、全platformのゼロ保持保証ではない |

サービスchatにRAG用のSearch・Language・PDF Storage設定は不要で、RAGのPII検査を適用したとは扱いません。
プレビューのDB readinessやrevision readyだけではモデル疎通を証明できません。

## 対象と既存機能の扱い

**新規構築と、構築済み環境の更新にそれぞれ専用の手動Workflowを用意しています。**
これはルート配置とは別のプレビュー専用経路です。旧RAGソースと[Dockerfile](../apps/backend/Dockerfile)は保持しますが、ルートmanifest・orchestrator・Workflowは現行ショッピングアプリ向けに切り替わっており、旧RAG配置経路の継続ではありません。

| 状況 | Actionsで選ぶWorkflow |
|---|---|
| 新しい専用環境を作る | **Provision Benefit Search preview (new environment)** |
| 既存アプリのイメージを更新する | **Deploy Benefit Search preview (existing apps)** |
| 既存アプリを更新し、診断ダッシュボードも有効にする（mainのみ） | **Deploy Benefit Search preview with diagnostics (main)** |

Foundry・モデルも含めてルートBicepで構築する場合は **Deploy Benefit Search**（定義は[deploy-rag.yml](../.github/workflows/deploy-rag.yml)のまま）を使います。専用プレビューの2経路はこれと同じCLIではなく、既存プレビューの継続には外部接続済みFoundry・モデル設定・MI権限が必要です。

| 対象 | 今回の内容 |
|---|---|
| バックエンド | [Dockerfile.preview](../apps/backend/Dockerfile.preview)、リポジトリルートがビルドコンテキスト |
| データ | 旧サービス検索用のCSVは同梱しません。自分のCSVが必要です。起動時に元のcamelCase 11列をSQLiteの`services`へ保存 |
| 起動 | `src.preview:app`、port 8000、非root |
| 公開API | 現行`POST /api/service-search/chat`、互換`GET /api/service-search/demo`・`POST /api/service-search`、`/health`、`/ready` |
| フロントエンド | 既存[Dockerfile](../apps/frontend/Dockerfile)、port 8080、Basic認証・HTTPSプロキシを維持 |
| 更新処理 | [deploy-service-search.ps1](../scripts/deploy-service-search.ps1)、ACRリモートビルド。手元のDocker不要 |

プレビュー用バックエンドでは、既存のRAG・PDF・カテゴリAPIは公開しません。
診断（`/api/diagnostics`と背景タスク）は`DIAGNOSTICS_ENABLED=true`のときだけ有効で、既定の新規構築・更新は常に`false`を設定します。診断を有効にする手順は[診断ダッシュボードを有効にして更新](#diagnostics-update)です。Azure AI Searchは使いませんが、新chatはFoundryモデルを呼びます。
`SERVICE_SEARCH_DATA_PATH`はCSV入力の上書き先、`SERVICE_SEARCH_DB_PATH`はSQLite出力の上書き先です。
ローカルの生成DBは[既定パスの定義](../apps/backend/src/service_catalog.py)に従い、Git対象外で、終了後も残ります。
プレビューコンテナーでは上記の書込可能なDB出力先へ上書きします。
HTTP起動時にCSV全件を検証・型変換してDBをトランザクションで置換し、MCPは同じDBを読取専用で開きます。
不正・欠落ならプレビューは起動失敗です。検索時のCSV再読込はなく、CSV変更は再起動で反映します。
起動後のDB異常は`/ready`が503、`/health`は生存確認のみで、これらのHTTP endpointはFoundryの設定・認証・推論を検査しません。ルート配置の別の契約検査はFoundry/model環境設定・MI client ID・CSV/DB pathを確認しますが、モデルendpoint要求は行いません。
SQLiteはPython標準`sqlite3`で扱い、別DBサーバーは不要です。コンテナーのローカルDBファイルは永続ボリューム保証ではありません。

## 旧AIなしプレビューの配置履歴（2026-11-20）

**以下は当時の環境・権限・公開HTTPの記録です。現在の配置状態を再確認したものではなく、Agent＋MCP＋SQLiteの検証結果でもありません。**

| 項目 | 当時の配置先 |
|---|---|
| URL | https://benefit-preview-frontend.orangedesert-25d0af41.japaneast.azurecontainerapps.io |
| `resource_group` | `rg-benefit-search-preview-v2` |
| `registry_name` | `bsre37xhsioja3xa` |
| `backend_app` | `benefit-preview-backend` |
| `frontend_app` | `benefit-preview-frontend` |
| リージョン | `japaneast` |

当時の継続更新先として記録された4入力です。将来の操作では対象・権限・所有者を改めて確認します。
当時のデプロイIDはこのRG内のContributorだけで、初回構築で一時付与したsubscription権限は解除済みと記録されています。
別の新規RGを作る場合は管理者による再承認・権限準備が必要です。
認証情報は本文・URL・リポジトリへ記録せず、承認済みの方法で共有してください。

初回WorkflowはWindows版CLIのログ文字コード、フロントエンドDockerfileの解決パスで停止しました。
どちらも修正し、v2基盤を確認したうえでアプリ部分を手動復旧しています。
最初の失敗RG `rg-benefit-search-preview` は承認を得て削除し、削除完了を確認済みです。
認証後のHTML 200、デモ・検索24件、0件検索、旧チャット経路404を実際の公開URLで確認しました。
未認証では画面・検索APIがBasic challenge付き401、`/health`だけ200です。
その後、RG限定Contributorで[既存アプリ更新Workflow](https://dl-techx-jp.ghe.com/dltx-dev/webapp-servicerecommend/actions/runs/20999946)の
ビルド・両アプリ更新が成功しました。更新後も利用者のブラウザで認証・デモ24件のカード表示を確認済みです。

<a id="initial-provisioning"></a>

## 初回：新しい専用環境を構築する

### 構築するもの・費用

[main.bicep](../infra/service-search/main.bicep)で新規RGと基盤を作り、
両イメージをACRでビルドした後に[apps.bicep](../infra/service-search/apps.bicep)でアプリを作ります。
port 80のダミー画面や、認証のない仮フロントエンドは作りません。

- 新しいリソースグループ
- ACR Basic（管理者パスワード無効）
- Container Apps Consumption環境
- Log Analytics（既存監視モジュールを再利用、保持30日・取込上限1GB/日）
- バックエンド／フロントエンド用マネージドIDと、ACR内に限定したAcrPull割当
- 内部backend（8000、0.5 CPU／1Gi）と外部frontend（8080、0.25 CPU／0.5Gi）
- 初回からHTTPSのみ・Basic認証必須、各アプリ0～1レプリカ

DBサーバー・永続ボリューム・Storage・Foundry・モデル・Azure AI Searchは作りません。
この基盤だけでは現行chatに必要なFoundry endpoint・モデル設定・推論権限は揃いません。
0レプリカでもACRの保管、Log Analytics、ビルド等の課金があり得ます。
ログの取込上限は全体の費用上限を保証するものではありません。リージョンの対応・
クォータ・組織ポリシー・料金を管理者と確認してください。

### 事前準備

1. 今回のソースと新規Workflowをレビュー・コミット・Pushし、必要なブランチへ取り込みます。
   Actions一覧への掲載には通常workflowが既定ブランチに必要です。
2. 次のrepository secretsを承認済みの手順で登録します。チャット・ログへ値を貼らないでください。

   | Secret名 | 内容 |
   |---|---|
   | `AZURE_CLIENT_ID` | デプロイ用Azure IDのclient ID |
   | `AZURE_TENANT_ID` | 配置先tenant ID |
   | `AZURE_SUBSCRIPTION_ID` | 配置先subscription ID |
   | `FRONTEND_AUTH` | `username:bcrypt(cost 12)`形式の1行。平文パスワードではない |

   OIDC federationは**このリポジトリと実行ブランチ**を許可してください。
   コピー元リポジトリの設定は引き継がれません。client secret・`DIAGNOSTICS_AUTH`は不要です。
   このGitHub Enterprise環境のissuerは`https://token.actions.dl-techx-jp.ghe.com`です。
   subjectにはimmutable IDを含む設定があるため、名前だけから推測せず、
   repository APIの`actions/oidc/customization/sub`で`use_default`と`sub_claim_prefix`を確認します。
   現在の既定subjectは、そのprefixに`:ref:refs/heads/main`を付けたものです。
   audienceは`api://AzureADTokenExchange`を指定します。
   ハッシュの準備は[既存Basic認証ヘルパー](basic-auth.md#ローカルでの資格情報準備)を利用します。
   ローカルヘルパーを実行しただけではGitHub Secretは登録されません。
3. 管理者に、配置用IDの次の権限を確認してもらいます。
   - subscription scopeでのRG・ARM deployment作成
   - 新規RG内のリソース作成・更新、ACR Tasksのビルド／push
   - 新規ACRでの、両アプリIDへのAcrPullのrole assignment作成
   - Contributorだけでは通常role assignmentを作成できません。組織のRBAC/ABAC条件も確認します。
     このスクリプトが配置用ID自身へ管理権限を付与することはありません。
4. `Microsoft.Resources`、`Microsoft.App`、`Microsoft.OperationalInsights`、
   `Microsoft.ContainerRegistry`、`Microsoft.ManagedIdentity`を事前に登録します。
   スクリプトは未登録なら停止し、subscriptionのprovider登録を自動変更しません。

### Actionsでの実行

**Provision Benefit Search preview (new environment)** → **Run workflow**で指定します。

| 入力 | 内容 |
|---|---|
| Branch | 配置するコード。通常`main`。OIDCで許可したブランチ |
| `resource_group` | **存在しない新しいRG名** |
| `location` | Azure public cloudのregion名。例：`japaneast` |
| `name_prefix` | 2～18文字。小文字英字で開始、英数字で終了。英数字・ハイフン、連続`--`不可 |
| `confirm_creation` | 課金リソースの作成を承認するチェック。未承認ならログイン前に停止 |

実行順は、入力・認証ハッシュ検証 → OIDC認証 → ローカルBicepコンパイル →
新規RG・provider確認 → 基盤とPull権限作成 → 両イメージビルド →
認証付き実イメージのアプリ作成 → revision ready待機です。
名前はprefixとsubscription／RGから決定し、registryはハッシュ付きの一意名になります。
完了ログのFrontend URLと**Future update inputs**を控え、下の受け入れ確認を実施します。
次回からは控えた4項目を使い、既存アプリ更新Workflowを選びます。
既存更新・ルート配置workflowと同じconcurrency groupですが、別端末からの並行変更も避けてください。

認証ハッシュはsecure ARMパラメーターとして渡します。プロセス引数には載せず、
OSユーザーだけがアクセス可能な一時JSONに保存し、finallyで削除します。
秘密を含む配置コマンドの標準出力・失敗ログは抑止し、artifactへ保存しません。
これは今回用の初回構築経路だけの扱いです。

### 途中で失敗した場合

**既存RGは、今回の途中失敗で作成したRGを含め、常に拒否します。**
タグが一致しても自動上書き・自動削除・既存環境の取り込みはしません。
同じ入力でActionsを再実行するだけでは復旧できない場合があります。

- 基盤作成後にビルドが失敗すると、基盤リソースが残ります。
- アプリ作成で失敗すると、片方のアプリだけが残ることがあります。
- RGを自動削除したり、新しい名前へ自動で作り直したりはしません。
- Azure Portalで作成されたRG、subscription scopeの基盤deployment、RG内の`benefit-search-apps` deploymentを確認し、
  管理者と復旧を判断してください。両アプリが揃い更新用の前提条件を満たせば、更新経路を使えます。
- 作り直す場合は、**その実行で作成したRGだけであることと、必要なデータがないことを確認し、
  承認を得てから運用担当が削除**してください。残存リソースの料金にも注意します。
- 基盤だけが完成している場合、構築担当者が所有権・基盤deployment出力を確認し、
  両イメージのビルド完了後にsecureパラメーターで`apps.bicep`を実行する手動復旧も可能です。
  初回スクリプトの既存RG拒否を外して再実行する方法は使いません。

### ローカルで入力だけを確認

```powershell
.\scripts\provision-service-search.ps1 -SubscriptionId '<subscription ID>' `
  -ResourceGroupName '<new resource group>' -Location japaneast `
  -NamePrefix benefit-dev -ImageTag preview-initial-01
```

`-Apply`なしではローカルの入力・ファイルだけを検査し、Azureへ接続しません。
ローカルから本当に構築する場合は、ログイン済みAzure CLI・Container Apps拡張・既存Bicep、
安全に用意した`FRONTEND_BASIC_AUTH_SECRET`と必要権限を確認後、明示的に`-Apply`を付けます。
この入力検査だけでAzure権限や実際の配置の成功が保証されるわけではありません。

## 既存環境更新の前提条件

- 対象subscription ID、resource group名、ACR名、backend/frontend app名を確認すること。
  更新対象に既存RAGを指定すると、そのアプリの公開APIは今回用に切り替わります。
  両方を同時提供したい場合は、別途用意済みの専用アプリを指定してください。
- 既存アプリは同じContainer Apps environment内、各1コンテナー、**Single revision**。
  イメージのCMDを上書きするcommand/argsは未指定。
- backendは内部ingress・port 8000、frontendは外部ingress・port 8080。
  両方ともHTTPSのみ。既存の認証・IP制限・ID・スケール・probe設定はそのまま残します。
  初期作成直後のport 80のダミーコンテナー等は対象外です。不一致は更新前に停止します。
- 両アプリに対象ACRのレジストリ設定と、既存のイメージpull権限が必要です。
  スクリプトはレジストリ設定の存在を確認しますが、RBACの有効性は実際のpullで確認されます。
  権限付与・公開範囲の変更・レジストリ認証情報の作成は自動実行しません。
- frontendに既存secret参照の`FRONTEND_BASIC_AUTH_SECRET`が必要です。
  既存Nginx仕様の`username:bcrypt(cost 12)`を使用します。値は取得・出力・変更しません。
  利用者がブラウザーに入力するパスワードは、このハッシュ文字列ではありません。
- 更新権限を持つAzure IDが必要です。既存アプリの読み書き、ACR情報の参照、
  ACR Tasksでのビルド・イメージpush等を許可してください。新しいロールはこの手順では付与しません。
- 現行chatを提供する場合は、既存Foundry／モデルへのbackend環境設定・MI推論権限・クォータが別途必要です。
   更新スクリプトはこれらを新規構築・自動設定しません。非rootのDB書込先も配置前の確認対象です。
- 既存probeが`/health`等の有効パスを使うこと。独自probeや追加認証による制約は運用担当が確認します。
  revision readinessだけではブラウザー認証・内部DNS・検索の完全な疎通は保証できません。

## GitHub Actionsから更新

1. レビュー後、今回のソースと新規ファイル（特にCSV）をコミット・Pushします。
   **この整備ではコミット・Push・PR作成はしていません。**
   ローカルの未追跡ファイルはActionsから参照できません。
   Actions一覧への掲載には通常workflowが既定ブランチに存在する必要があります。
   ブランチ取り込みは担当者のレビュー・運用ルールに従い、この作業ではmainへ直接反映しません。
2. 既存のrepository secretsを確認します。
   `AZURE_CLIENT_ID`、`AZURE_TENANT_ID`、`AZURE_SUBSCRIPTION_ID`。
   実行ブランチに対応するGitHub ActionsのOIDC federationを設定済みのIDを使います。
   client secretや新しい認証情報は不要です。
3. Actionsで **Deploy Benefit Search preview (existing apps)** → **Run workflow**。
   配置したいリビジョンのブランチを選び、既存resource group、ACR名、両app名を入力します。
4. 入力検証 → 隔離したAzure CLI設定でOIDC認証 → 対象構成の検査 → 両イメージのビルド →
   backend更新・ready待機 → frontend更新・ready待機、の順で進みます。
   `p<run ID>a<attempt>`を両イメージのタグ・revision suffixに使用します。
   `latest`は使いません。ルート配置workflowと同じconcurrency groupで同時更新を避けます。
5. ログの**Prior backend/frontend image**を復旧用に控え、後述の画面確認を行います。

更新スクリプトは新規リソース作成・PDF取り込み・Foundry／モデル／Searchの構築・Text-to-SQLを実行しません。
MCPは配置ツールではなく、更新後のバックエンドがchat処理時に起動するローカルサブプロセスです。
ビルドが失敗した場合、アプリ更新は開始しません。
Windows版Azure CLIのビルドログが`charmap`エラーで停止しないよう、
共通ビルド関数は`--no-logs`でログのストリーミングを止めます。
`--no-wait`は指定せず、リモートビルドの完了を待ち、失敗時はアプリ作成・更新を開始しません。
Windows版CLIはPythonの環境変数を無視する起動設定の場合があるため、UTF-8環境変数だけには依存しません。
失敗したrunの詳細ログはAzure PortalのACR Tasksで確認します。
backendの更新に失敗した場合、frontend更新は開始しません。
frontendだけ失敗した場合などは部分更新が残ることがあります。自動的に成功扱いやロールバックはしません。

<a id="diagnostics-update"></a>

## 診断ダッシュボードを有効にして更新（mainのみ）

**Deploy Benefit Search preview with diagnostics (main)**（[定義](../.github/workflows/deploy-service-search-diagnostics.yml)）は、
上の既存アプリ更新と同じ[更新スクリプト](../scripts/deploy-service-search.ps1)を`-EnableDiagnostics`付きで実行します。
**mainブランチからの実行に限定**します（他ブランチではjobが実行されません）。Azure OIDCの信頼はmain向けに設定されているためです。
既定の更新Workflowと同じconcurrency groupを使い、既定の更新・新規構築は診断を無効のままにします。

### 初回だけ管理者が準備するもの

Contributor権限のデプロイIDにはロール割り当てやリソース作成の権限がないため、更新スクリプトは次を**作成も付与もしません**。

1. 診断状態の保存用Storageアカウント（名前は小文字英数字3〜24文字）と、その中の`diagnostics`コンテナー。
2. backendのマネージドIDへのロール割り当て。
   - Log Analyticsワークスペースの**Log Analytics Reader**（Container Apps環境がログを送るワークスペース）。
   - `diagnostics`コンテナーの**Storage Blob Data Contributor**。
3. backendに`AZURE_AI_PROJECT_ENDPOINT`と`CHAT_MODEL_DEPLOYMENT_NAME`が設定済みで、そのMIにモデル推論権限があること（AIによるエラー要約に必要。未設定ならスクリプトが更新前に停止します）。
4. repository secretに**`DIAGNOSTICS_AUTH`**（`username:bcrypt-cost-12`）。ユーザー名は`FRONTEND_AUTH`と異なること。

```powershell
# 例。<> を実値に置換して管理者が実行します。
$principal = az containerapp show -g <rg> -n <backend app> --query "values(identity.userAssignedIdentities)[0].principalId" -o tsv
az role assignment create --assignee-object-id $principal --assignee-principal-type ServicePrincipal `
  --role "Log Analytics Reader" --scope <Log Analytics workspace resource ID>
az storage container-rm create --storage-account <storage> --name diagnostics -g <storage rg>
az role assignment create --assignee-object-id $principal --assignee-principal-type ServicePrincipal `
  --role "Storage Blob Data Contributor" `
  --scope "/subscriptions/<subscription>/resourceGroups/<storage rg>/providers/Microsoft.Storage/storageAccounts/<storage>/blobServices/default/containers/diagnostics"
```

### 実行手順

1. このWorkflowがmainに取り込まれていることを確認します（Actionsの一覧は既定ブランチのworkflowだけ表示されます）。
2. Actionsで **Deploy Benefit Search preview with diagnostics (main)** → **Run workflow**（ブランチはmain）。
   既定値は上の配置履歴にある4入力です。**当時の記録で、現在の状態を再確認したものではありません**。違う場合は実値に変更し、
   `diagnostics_storage_account`にStorageアカウント名を入力します。
3. 順序は、`DIAGNOSTICS_AUTH`の形式と`FRONTEND_AUTH`との別ユーザー名の検証 → 入力のローカル検証 → OIDC認証 →
   対象構成と診断の前提（backendのMIが1つ、Foundry設定、ログ送信先ワークスペース）の検査 → 両イメージのビルド →
   両アプリへ診断用secretを保存 → backend更新（診断有効、最小1レプリカ）→ frontend更新、です。
   検査に失敗した場合、ビルドもアプリ更新も始まりません。
4. 完了後、frontendの`/diagnostics`を開き、`DIAGNOSTICS_AUTH`のユーザー名とパスワードでログインします（通常画面からのリンクはありません）。

診断用の資格情報はコマンド引数としてrunner上のAzure CLIに渡し、GitHubがログでマスクします。
更新コマンド側は`secretref:`だけを参照し、`FRONTEND_BASIC_AUTH_SECRET`は変更しません。
バックグラウンドの分析タスクが動き続けるため、backendは最小1レプリカになり、閲覧しなくてもLog Analytics照会・モデル呼出が定期的に発生し得ます。
ロール未付与の場合、ダッシュボードは「利用できません」と表示されます（アプリの更新自体は成功します）。

## 手元から実行する場合

PowerShell 7、Azure CLIと`containerapp`拡張、対象subscriptionへのログインが必要です。
認証・拡張の導入は運用担当が実施してください。Docker Desktopは不要です。
同じ対象にActionsや他の端末から同時更新しないでください。

```powershell
Set-Location C:\Users\touma\webapp-servicerecommend
$target = @{
    SubscriptionId = '<subscription ID>'
    ResourceGroupName = '<existing resource group>'
    RegistryName = '<existing ACR name>'
    BackendAppName = '<existing backend app>'
    FrontendAppName = '<existing frontend app>'
    ImageTag = 'preview-20260831-01'
}
# プレースホルダーを実値に置換。まずローカルの入力・ファイルだけを検証します。
.\scripts\deploy-service-search.ps1 @target
# 配置が承認された場合のみ実行。この行からAzureへの読み取り・ビルド・更新が発生します。
.\scripts\deploy-service-search.ps1 @target -Apply
```

タグは小文字英字で始まる最大24文字の英数字・ハイフン（末尾ハイフン、連続`--`不可）。
**更新ごとに未使用のタグを指定**し、既存タグの上書きは避けてください。
参照先subscriptionはすべてのAzureコマンドに明示します。
secretの値やアプリ全体のJSONをログに出力しないでください。

## 配置後の受け入れ確認

以下は承認済みの将来の配置後に必要な確認項目であり、今回実施した結果ではありません。モデル呼出には料金が発生し得ます。

1. frontendのHTTPS URLを開き、初回に用意した（更新時は既存の）Basic認証でログイン。
   認証なしに画面/APIへアクセスできないこと、HTTPで認証情報を送らないことも確認します。
2. 現行の日本語チャット＋9列表が表示され、ブラウザーが同一originの`/api/service-search/chat`を使うこと。
   CSV・旧全件取得・旧キーワード・PDF RAG APIを通常画面から呼んでいないこと。
3. 既存モデルの設定・MI権限を確認したうえで、カテゴリ／地域のOR、タグAND、価格・ポイント上限、並び順が
   ツール結果と表に一致すること。ポイントNULLは「-」、0はポイント不要、価格は別のJPY項目であること。
4. 検索結果は最大20件で総件数と省略表示が正しいこと。雑談・一覧ツールだけなら表を維持、0件検索なら消去し、
   最後の検索の欠落・不正を過去の成功で隠さないこと。モデルの対応付け・日本語要約も別途確認すること。
5. 会話継続・新しい会話・エラー・手動再試行を確認すること。再起動で失効するメモリー会話を、個人認証や分散履歴と扱わないこと。
6. DB書込・MCP subprocess・Foundry疎通を、revision ready・`/ready`・`/health`と分けて確認すること。
   NginxのBasic認証、内部DNS/TLS、ACR pull等も別のクラウド確認対象です。

## 失敗時・以前の画面へ戻す場合

自動復旧で別担当者の更新を上書きしないため、自動ロールバックはしません。
エラー時は進行を止め、Container Appsのrevision状態・システムログを確認してください。

1. 対象・最新revision・並行更新の有無と、配置ログの両**Prior image**を確認します。
2. Azure Portalの各Container Appで以前の正常なイメージを指定したrevisionを作成します。
   現在のSingle revision構成を維持し、必要ならbackendから順に戻します。
3. 今回上書きする非secret環境変数は、backendの`SERVICE_SEARCH_DATA_PATH`、
   `DIAGNOSTICS_ENABLED`、`LOCAL_DIAGNOSTICS_ENABLED`、frontendの`BACKEND_ORIGIN`、
   `DIAGNOSTICS_ENABLED`です。配置前に必要な旧値・未設定状態を運用記録へ控え、
   旧RAGの診断機能等へ戻すときはイメージだけでなくこれらも復元してください。
   追加した`SERVICE_SEARCH_DATA_PATH`が以前未設定なら削除します。
   既存secret参照・managed identity・ingressはこのスクリプトでは変更しません。
   別の承認作業で追加したFoundry／モデル設定や`SERVICE_SEARCH_DB_PATH`も、変更者が旧値・未設定状態を記録し復元範囲を判断します。
4. ready待機後、戻した画面/APIの疎通を確認します。

## ローカル検証と未検証範囲

バックエンド全件・フロントエンド等の最終ローカル試験と型検査・ビルドは成功しました。件数・実行条件・既存の書式警告は[最終ローカル検証](service-recommend-development.md#final-local-verification)に集約しています。
配置・初回構築スクリプト試験はAzure境界を完全にmockしています。ブラウザー表示確認は合成データのルートスタブによるもので、実Agent HTTP経由のブラウザーE2Eではありません。
実モデル呼出・ライブAzure呼出・現行Dockerコンテナー起動・現行構成のAzure配置は未実施です。
過去の基盤試験・旧キーワードAPI・カード表示の成功は、現行のAgent／MCP／SQLite・モデル接続・コンテナー起動を保証しません。

配置経路の参照元は[インフラ契約試験](../infra/tests/service-search.test.mjs)、
[初回構築試験](../scripts/tests/service-search-provision.tests.ps1)、[更新試験](../scripts/tests/service-search-deploy.tests.ps1)です。
アプリの現行契約は[開発ガイド](service-recommend-development.md)、ローカルの確認範囲は[ローカル開発](local-development.md#オフライン検証)を参照してください。
外部モデル・権限・ネットワーク・コンテナーの書込権限は、オフライン試験だけでは確認できません。

表記上、「プレビューAPIへのchat追加」と「基盤によるモデル構築」、「DBファイルの保存」と「会話履歴の永続化」は区別します。
旧RAGのインフラ資源・ソース・単独PDFユーティリティは保持しますが、ルート配置は現行Benefit Search向けです。削除済みの旧PDF等は復元しません。
