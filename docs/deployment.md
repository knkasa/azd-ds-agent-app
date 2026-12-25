# ローカル端末からのAzure配置

日本語 | [English・個別条件](deployment.en.md)

通常の配置は[GitHub Actions](../.github/workflows/README.md)を使います。この資料は、運用者がローカルPowerShellから配置する代替手順です。
**実行するとAzure資源・権限・アプリを変更し、料金が発生し得ます。** ローカル画面起動の手順ではありません。
記載したコマンドは操作例で、この資料の作成時に実行した証拠ではありません。

## 現行の配置契約

**既存のルートコマンドはData Science Assistantを配置します。追加mode flagは不要です。** 売上オントロジーからPython／SQLを生成し、非同期分析ジョブと指標・表・グラフを返します。[現行アプリ契約](../README.md#現行data-science-assistant)を参照してください。
[azure.yaml](../azure.yaml)のbackendは`project: .`、[Dockerfile.preview](../apps/backend/Dockerfile.preview)、`context: .`を使用し、frontendのビルド経路は変更しません。
ルートBicepはFoundry account/project・chat/embeddingモデル、Storage、Search以外のrole/output契約を保持します。Search資源・FoundryのSearch接続・Search専用grant／設定／出力は作りません。分析はCSV→SQLite→Pandas／科学計算Pythonで、原本PDF列挙・`pypdf`検査・文書upload・Search設定／索引作成・CU probeも実行しません。Container Appsは追加せず、ローカルジョブ／生成物のためバックエンドを常時1レプリカに固定します。配置後は待機中も計算料金が発生します。
`PDF_PREVIEW_ENABLED`・`DIAGNOSTICS_ENABLED`は`false`に固定し、古いazdの`CONTENT_*`は実効設定へ取り込みません。Actionsも診断無効で、`DIAGNOSTICS_AUTH`は不要です。
旧Search SKU・索引・query／semantic／取得件数設定は警告付きで読み取り、実効アプリ設定と新しい確定設定から除外します。incremental配置で宣言を削除しても既存Search資源・接続・grantは自動削除されず、既存サービスは別途影響確認・明示承認した削除まで課金されます。旧PDF／Search utilityと単独Searchモジュールは保持し、独立して準備したSearch endpoint／index・必要な権限／接続を使います。Storage・embeddingを含む資源も削除しません。モデル配置・容量設定・ACRビルド・保管・監視等に費用があり、推論をしない配置でもゼロ課金を保証しません。

## 配置前の確認

- 対象サブスクリプション・専用リソースグループ・環境名・リージョンを決めます。別対象への再利用で既存環境を向け直さないでください。
- チャット・埋め込みモデルの利用可能リージョン・版・SKU・クォータ・費用を確認します。モデル一覧の確認は容量予約を意味せず、`ModelsVerified: true`も利用者の承認であって実配置成功の保証ではありません。CUモデルは不要です。
- subscription Owner、またはContributorとRole Based Access Control Administrator相当など、グループ作成・配置・全RBAC割り当ての実効権限を用意します。PIM・条件付きロール・deny・policyも確認対象です。
- ACRリモートビルドにはTasks/ARM操作とpush権限が必要です。アプリの`AcrPull`だけではビルドできません。
- データ操作にはFoundry、Storageの権限も必要です。現行ルートにはSearch provider登録・write権限は不要です。管理プレーン権限とデータプレーン権限を区別してください。
- Foundry／StorageのRBACはprovisionで維持しますが、サービスchatに旧RAGのLanguage PII検査を適用したとは扱いません。旧Search grantを作成・削除しません。アプリだけの配置は追加grantを代替しません。
- [Basic認証](basic-auth.md)で共有資格情報の保管・初回設定・引き継ぎを確認します。JSONやログにSecretを入れないでください。

| ローカルツール | 必要条件 |
| --- | --- |
| PowerShell | 7以上 |
| Python | 3.12系、venv・pipと配置用SDK依存 |
| Azure CLI | 本体と`containerapp`拡張を事前に用意 |
| azd | 1.35.1以上 |
| Bicep | 事前導入済みのコンパイラ |
| Node.js・npm | 平文資格情報のローカルハッシュ作成時に22.13以上とフロントエンド依存が必要。既存ハッシュ利用時のリモートビルドだけには不要 |

Docker Desktopは不要です。ACRのリモートビルドを使い、別のイメージビルド工程を追加しません。
BicepはPATH、Azure CLI/azdのbin等から探索します。Windows特殊パスへの既存コンパイラ退避条件は[英語の配置資料](deployment.en.md#windows-usernames-containing-parentheses-or-non-ascii-characters)を参照してください。
スクリプトはコンパイラの自動ダウンロードや組織ポリシーの回避を行いません。

## 依存準備と認証

リポジトリのルートで実行します。

```powershell
pwsh -NoProfile -File .\scripts\setup-deployment.ps1
```

配置SDKだけを導入する手順で、FastAPI・pytest・フロントエンド依存の準備ではありません。[ローカル開発](local-development.md)のセットアップとは用途が異なります。
有効化済み環境があればそれを、なければルート`.venv`を使います。環境の選択・破損時の扱いはローカル開発資料と同じです。

ルート配置にpage-ingestion依存や`pypdf`、ローカルPDFは不要です。[setup-deployment.ps1](../scripts/setup-deployment.ps1)は既存の手動準備手段であり、deployが自動実行するものではありません。両setupはCLIログインも行いません。

対話的なローカル手順では、同じテナントの同じ人間利用者で両CLIへ認証します。

```powershell
az login --tenant '<tenant-id>'
az account set --subscription '<subscription-id>'
azd auth login --tenant-id '<tenant-id>'
azd auth login --check-status --no-prompt
```

スクリプトは利用者に代わってログイン・サブスクリプション切り替え・PIM有効化を行いません。
`-ConfigFile`では事前認証済みサービスプリンシパルにも対応します。object IDの照会と配置権限が必要です。client IDをロール割り当て先object IDとして代用しません。
ActionsのOIDC設定は[専用資料](../.github/workflows/README.md)を参照してください。

## 設定ファイルによる配置

承認済みの[共有設定](../config/deploy.json)を使う同じコマンド例は、[英語版のプレースホルダー例](deployment.en.md#noninteractive-deployment-from-one-configuration-file)を参照してください。追加mode flagは不要です。必要なら非秘密設定をコピーし、運用対象に合わせて編集します。次のコピー先はGit除外対象です。

```powershell
Copy-Item .\config\deploy.json .\config\config.local.json
```

既存コピーを上書きする前に内容と対象を確認してください。共有例そのものを書き換える必要はありません。

| 設定 | 判断事項 |
| --- | --- |
| `SubscriptionId`、`Location` | 意図した対象か。環境名・グループ名を明示する場合は既存対象と衝突しないか |
| `AutoGenerateNames` | `true`で新しい名前を生成。再実行は保存済み確定設定を使う |
| モデル名・版・SKU・容量 | 希望する配置先でchat/embeddingを利用可能か。未使用のembeddingも保持・構築する |
| `containerMinReplicas`、`containerMaxReplicas` | frontend設定。CLIの既存gateは最小`0`または`1`／最大`1`。backendは独立して常時`1` / `1`に固定 |
| `ModelsVerified` | `true`は費用・モデル確認の承認。設定例の値を人の確認の代わりに扱わない |
| `RegisterProviders` | `true`はサブスクリプション単位の必要プロバイダー登録を許可 |
| `ProvisionPageContainer` | `false`または省略。ルート配置は`true`を拒否 |
| `contentUnderstandingModelName`、`contentUnderstandingModelDeploymentName` | 削除する。大文字別名を含め非空値はルート配置で拒否 |
| `pdfPreviewEnabled` | `false`または省略。`true`は拒否し、実効設定も常に`false` |
| `FrontendAuthMode` | `entra`（共有設定の値）はEntra ID認証で、ID／パスワード不要。`basic`または省略で共有Basic認証 |

共有設定は`"FrontendAuthMode": "entra"`のため、`pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/deploy.json`だけで配置できます。
スクリプトがこの環境専用のEntraアプリ登録（`<環境名>-frontend-auth`、テナント内の全ユーザーがサインイン可能）と6か月のクライアントシークレットを作成し、Container AppsのEntra ID認証（匿名は`/health`だけ）で構築・サインインのコールバック登録・配置・準備完了確認まで行います。
シークレットはプロセス内だけで扱い、azdにはアプリ／テナントIDだけを保存します。Azure CLIのユーザーにアプリ登録の権限が必要です。
アプリ登録は**リソースグループ外**です。グループ削除後に、表示された`az ad app delete --id <ENTRA_CLIENT_ID>`で削除してください。
Entra IDモードでは`-Username`/`-Password`と診断画面を拒否し、Basic認証へは戻しません。詳細は[Entra IDモード](basic-auth.md#entra-idモードbasic認証の代わり)を参照してください。

共有設定のsubscription・region・モデル名／版・SKU／capacity・承認・自動命名方針は維持し、`ProvisionPageContainer: false`・`pdfPreviewEnabled: false`としてCU model設定を除去しています。旧true設定・非空CU model・有効な旧PDF/CU CLI指定は外部preflight前に拒否し、取り込み要求を黙って無視しません。

スキーマにない項目・重複別名・不正な型・秘密項目は拒否します。CLIの明示指定はファイル値より優先されます。
booleanにはJSONの`true`/`false`を使い、文字列にしないでください。
`chatModelCapacity`・`embeddingModelCapacity`・`embeddingDimensions`・両replica設定は、符号・空白・先頭ゼロのないASCII数字だけの10進整数が必要です。JSON数値／文字列と保存済みazd値・確定設定の実効値を検証し、`0`は`containerMinReplicas`だけで許可します。最大replicaの`2`が残っていれば拒否し、`1`への自動補正やautoscale変更はしません。
初回資格情報（`basic`の場合）は[Basic認証のローカル準備](basic-auth.md#ローカルでの資格情報準備)で作り、同じPowerShellプロセスから配置します。

```powershell
pwsh -NoProfile -File .\scripts\deploy.ps1 -ConfigFile .\config\config.local.json
```

`-ConfigFile`は対話入力を行いません。必要値や新規配置用資格情報がない場合は停止します。
環境・グループ・タグの確定設定を`config/resolved/`へ保存し、パスを表示します。
**再実行にはその確定済みファイルを指定してください。元の自動生成設定を使うと新しい配置先になります。**
確定ファイルには`ResolvedConfiguration: true`と`AutoGenerateNames: false`、対象・有効設定が入ります。Secret・トークン・ハッシュは含めません。
既存イメージや必要な非秘密設定は対象を検査して復元します。未保存・不完全な設定を独断で補って別対象へ進めません。

既存RG tagは再実行ごとにAzureから読み直し、UTF-8 JSONをBase64化した`RESOURCE_GROUP_TAGS_BASE64`で渡します。azdのparameter対応は`resourceGroupTagsBase64`で、引用符付きraw JSONは展開しません。既存tagを保持し、template所有tagと確定済み`DeploymentId`を優先します。`resourceGroupTagsJson`はBase64入力が空の場合だけ使う[direct-Bicep互換入力](../infra/README.md#exact-main-parameters--script-configuration)です。

### 同じ対象と資格情報の再利用

更新・復旧では表示された確定設定の正確なpathを`-ConfigFile`へ指定します。**共有`AutoGenerateNames: true`をもう一度使うと新しいRGになります。** username/passwordを明示する場合は初回と同じ値を使い、どちらも省略する場合は既存Secret／承認済みprocess hashを再利用します。CLIの明示値は優先されるため、異なる値はBasic認証のrotationになり得ます。
passwordは16文字以上・UTF-8最大72 bytes・制御文字なしです。平文CLI引数はhistory／process一覧に残り得ます。実値を資料・チャット・JSON・ログへ記載しないでください。

### 旧PDF確定設定の移行

旧PDFの保存済み確定JSONをそのまま再実行すると拒否されます。レビュー済みの移行コピーで、元のsubscription・region・`environmentName`・`resourceGroupName`・`DeploymentId`、モデル／容量・承認を保持し、`ResolvedConfiguration: true`・`AutoGenerateNames: false`を維持します。`ProvisionPageContainer`・`pdfPreviewEnabled`を`false`にし、CU model設定と大文字別名を削除します。
そのコピーの正確なpathと既存の同じBasic資格情報を使います。旧対象を回復するために共有自動命名設定へ戻してはいけません。旧RAGソース・Dockerfile・単独PDFユーティリティは残りますが、ルート配置は旧RAGを配置しません。既存PDF/Search資源の削除・再索引はこの移行に含みません。

## 対話的な代替指定と安全条件

`-ConfigPath`は旧形式の対話手順です。`-ConfigFile`とは併用できず、許可される設定キーも狭くなります。
[設定例](../infra/environments/poc/config.example.json)を非公開コピーに編集したうえで、次の例の全プレースホルダーを置換します。

```powershell
pwsh -NoProfile -File .\scripts\deploy.ps1 `
    -EnvironmentName 'poc' `
    -ResourceGroupName '<selected-resource-group>' `
    -SubscriptionId '<subscription-id>' `
    -Location '<azure-region-code>' `
    -ConfigPath '.\infra\environments\poc\config.local.json'
```

モデル確認は`MODELS VERIFIED`の承認入力を伴います。既存非所有グループは`-AllowExistingResourceGroup`と正確なグループ名の入力が追加で必要です。
異なる環境の所有タグ、場所・対象の不一致、曖昧なアプリ・イメージは停止します。所有タグは削除保護ではありません。

プロバイダー登録は明示許可がなければ読み取り検査だけです。`-ConfigFile`の許可はJSONと確定設定で保持されます。
対話形式の`-RegisterProviders`は実行時の指定で、旧JSONやazd環境には保存しません。登録はサブスクリプション全体に残り、配置失敗・削除でも戻りません。
Storageの`restricted`モードには運用端末の明示IPv4送信元CIDRと到達経路が必要です。`ALLOWED_FRONTEND_IP_CIDR`はStorage用の旧名で、フロントエンドIP制限ではありません。
公開IP自動取得や`/0`への拡大はしません。Container AppsはSearchの信頼済みサービス例外を引き継ぎません。

## 配置後の確認

配置スクリプトは対象・権限確認、既存の配信可能イメージ復元、`azd provision`1回、`azd deploy --all`、正常性確認の順です。両アプリはACR remote buildを使い、PDF/CU/Search索引処理を挟みません。
初期の公式quickstartイメージは内部限定です。そのHTTP 200をアプリ成功と扱いません。実アプリのイメージ・ポート・プローブを合わせて更新します。
backendは8000のreadiness `/ready`でSQLiteとモデル設定を検査し、liveness／startupは`/health`です。配置後検査は実image・最新ready revision・probeと、Foundry project endpoint／chat deployment設定、非空GUIDのbackend MI client ID、データ `/app/data`／DB `/app/data/sales.db`／ジョブ `/app/data/analysis-jobs`を照合します。
frontendはHTTPSの`/health`とBasic Secret参照・保護pathの401 challengeを検査します。`/ready`はfrontendへproxyせず、`/api/ready`はありません。healthはFoundry／モデル・Language・Search・Storageのdata endpointへ要求せず、有効RBACや推論成功を証明しません。正しい資格情報でのHTML/JS・日本語chat／比較表の確認は自動healthに含めません。
最終機能受入は、正しいBasic資格情報で日本語条件を送り、SQLite/MCP結果と最大20行の比較表・会話を確認する**別の有料手動試験**です。配置契約はオフライン検証済みですが、現行の実Azure配置・モデル回答品質は未検証です。
失敗後の復旧・アプリだけの再配置・費用・リソースグループ全体の削除は[運用資料](operations.md)を参照してください。
