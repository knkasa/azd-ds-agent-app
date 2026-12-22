# Benefit Searchの配置・起動・削除

通常は[GitHub Actions](../.github/workflows/README.md)を使用します。本資料はVS Codeのrepository rootから実施する、互換用の**手動配置**です。掲載コマンドは承認後に実行するもので、資料作成時に配置・削除したわけではありません。

**現行のルート配置は同じ`-ConfigFile`・`-Username`・`-Password`指定でBenefit Searchを配置し、追加mode flagは不要です。旧RAG専用という説明は無効です。** プレースホルダーだけを使った[同じコマンド例](deployment.en.md#noninteractive-deployment-from-one-configuration-file)と[現行手順](deployment.md)を優先してください。
Foundry account/project・chat/embeddingモデル、StorageとSearch以外のRBACは保持・構築します。Search資源・接続・grantは作りません。検索はCSV→SQLite→MCPで、PDF列挙・`pypdf`・文書upload・Search設定／索引作成・CU probeはすべて省略し、PDFプレビューは無効で、診断は`DIAGNOSTICS_AUTH`を設定した配置Workflowで有効になります。旧Search設定は警告付きで実効値・新しい確定設定から除外します。既存Searchは自動削除されず、別途影響確認・明示承認した削除まで稼働料金が続きます。Storage・embeddingも削除しません。ビルド・保管・モデル等もゼロ課金を保証しません。
旧RAGソース・Dockerfile・単独PDFユーティリティは保持しますが、ルート配置は旧RAGを配置しません。専用の[プレビュー構築／更新経路](service-search-deployment.md)は別CLIで、Foundryを作らず外部接続済みのFoundryが必要です。

<a id="which-script-should-i-use"></a>
## スクリプトの選択

| 目的 | スクリプト | 動作 |
| --- | --- | --- |
| 配置用SDKだけ準備 | [setup-deployment.ps1](../scripts/setup-deployment.ps1) | Python 3.12環境へSDK/supportだけ導入。Node・FastAPI・test toolなし |
| ローカル開発準備 | [setup-local.ps1](../scripts/setup-local.ps1) | Python/npm開発依存を導入。配置・起動なし |
| ローカル検証 | [validate.ps1](../scripts/validate.ps1) | syntax/config・test/build/lint・Bicep compile。配置・依存導入なし |
| Azure配置・起動 | [deploy.ps1](../scripts/deploy.ps1) | Foundry/modelを含む既存インフラと現行ショッピングアプリを配置。PDF/CU/Search索引処理なし |
| 削除preview/実行 | [teardown.ps1](../scripts/teardown.ps1) | 対象RG内を一覧化し、確認後にRG全体を削除 |

<a id="1-check-prerequisites"></a>
## 1. 前提条件

- PowerShell 7+（7.4以降などサポート中の版）。Windows PowerShell 5.1でなく`pwsh`を使用します。新しいJSON/.NET APIのための要件です。
- Python **3.12**。ローカル開発・検証と配置用Python SDKに必要です。旧手順の管理Agent設定は現行では不要です。
- Node.js **22.13+**・npmとfrontend依存は、平文`-Username`／`-Password`のhash作成、frontend開発・統合setup・全検証に必要です。既存／注入hashを使うremote buildだけならローカルNodeは不要です。
- Azure CLIと`containerapp`拡張、azd **1.35.1+**、既存Bicepを手動準備します。モデルのregion／版／SKU／capacity／quotaを確認し、`ModelsVerified: true`を承認します。subscription Contributor＋role assignment権限相当（またはOwner）が必要です。[配置前確認](deployment.md)を参照してください。

Docker Desktopは不要です。ACRのremote buildでfrontend DockerfileがNode/npmを用意し、成果物をNginxで配信します。組織のexecution policyを回避しないでください。

<a id="2-fill-in-the-deployment-configuration"></a>
## 2. 設定

標準の非対話配置は[config/deploy.json](../config/deploy.json)を使います。subscription・region・モデル／容量・承認・自動命名は維持し、`ProvisionPageContainer`・`pdfPreviewEnabled`は`false`、CU model設定は除去済みです。旧true設定・非空CU model・有効な旧PDF/CU CLI指定は外部preflight前に拒否します。
**共有`AutoGenerateNames: true`の再使用は新しいRGを作ります。** 同じ対象では表示された確定JSONの正確なpathを使い、明示するusername/passwordは同じ値にします。異なる明示値はBasic rotationになり得ます。旧PDFの確定JSONは対象名・subscription・region・`DeploymentId`を保持した[明示移行コピー](deployment.md#旧pdf確定設定の移行)が必要で、共有設定のblind再実行はしません。

以下のコピー例・小文字key表は、旧`-ConfigPath`を使う場合だけの互換参照です。新規の標準手順と混同しないでください。

初回だけ[設定例](../infra/environments/poc/config.example.json)を複製します。既存local copyを上書きしないでください。local copyはGit対象外で、共有例やJSONへ資格情報を入れません。

```powershell
Copy-Item .\infra\environments\poc\config.example.json .\infra\environments\poc\config.local.json
```

| 設定 | 内容 |
| --- | --- |
| `environmentName` | azd環境名（例：`poc`） |
| `subscriptionId` | 対象subscription GUID |
| `resourceGroupName` | 新規専用RGを推奨（例：`rg-my-rag-demo`） |
| `location` | 対応リージョン。`eastus`は例であり保証ではない |
| `allowedFrontendIpCidr` | 旧名のStorage専用設定。identityは空可、restrictedは承認したpublic egress |
| `chatModelName` / `chatModelVersion` | 選択リージョンで利用可能なモデル・版。版に既定なし |

IPはfrontend制限ではありません。restrictedでは承認したVPN等のegressからuploadし、LAN・文書用IP・`0.0.0.0/0`は指定しません。public IPの自動検出もありません。
費用発生前にSearch `basic`（Free不可）、chat/embeddingの名前・版・SKU・capacity、replica `0`〜`2`を実効設定で見直します。旧互換例のcapacityと共有設定の承認値を混同せず、両モデルのquotaを確認して配置名を分けます。診断はルート配置のActionsで有効になり、診断用バックエンドは最小1レプリカで動きます。
Azure endpoint・backend MI client IDとCSV/DB pathはBicepから設定します。API keyや手動backend env fileは不要で、[.env.example](../.env.example)はローカル参照です。Search/Storageの出力があってもアプリは使わず、索引の存在を意味しません。

<a id="3-prepare-and-validate-locally"></a>
## 3. 準備と検証

Azure配置だけなら次を使います。Python自体のinstall・Agent作成・Azure呼び出しは行いません。

```powershell
pwsh -NoProfile -File .\scripts\setup-deployment.ps1
```

setupは有効な`VIRTUAL_ENV`を優先し、未activationならroot `.venv`を作成/再利用します。backend-localへfallbackしません。Pythonは厳密に3.12で、選択環境が欠落・破損・不完全・版違いなら停止し、勝手な置換・global installはしません。system Python 3.14との共存は可能です。
`-PythonExecutable`はroot環境を新規作成するlauncherだけの指定で、有効なactive/root環境があれば無視します。Nodeなしで統合setup・全validatorを実行しないでください。deployは全検証を自動実行しません。
開発・全検証ではNode/npmを用意し、初回と依存宣言変更時に実行します。

```powershell
pwsh -NoProfile -File .\scripts\setup-local.ps1
```

deploy/validateの`Get-RootPython`はactive `VIRTUAL_ENV`、root `.venv`、root不在時だけ既存`apps/backend/.venv`の順です。不完全な選択環境からはfallbackしません。非標準環境は以降もactivationしたまま使います。端末を開く・directory移動だけではactivationしません。

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
```

setupはローカル依存、validateはbuild/test成果物を書き得ますがAzure資源作成・文書uploadは行いません。「PowerShell 7不在で未実行」は初稿当時の制約です。以降の実施日・結果・現行main由来のformat残件は[検証記録](validation-results.md)を参照してください。

<a id="4-authenticate-and-deploy"></a>
## 4. 認証と配置

同じtenantの同じhuman userで両CLIへloginし、設定したsubscriptionを選択します。

```powershell
az login --tenant "<tenant-id>"
az account set --subscription "<subscription-id>"
azd auth login --tenant-id "<tenant-id>"
```

placeholderを実値へ置き換えます。既存環境を別subscription/RG/regionへ付け替えないでください。

```powershell
pwsh -NoProfile -File .\scripts\deploy.ps1 `
  -EnvironmentName "poc" `
  -ResourceGroupName "rg-my-rag-demo" `
  -SubscriptionId "<subscription-id>" `
  -Location "eastus" `
  -ConfigPath ".\infra\environments\poc\config.local.json"
```

provider確認は既定read-onlyです。未登録なら停止し、管理者対応または明示`-RegisterProviders`が必要です。このswitchは呼び出し時だけで、JSON/process/azdへ永続化しません。
有効時だけ必要な未登録namespaceを登録し、`Registered`はskip、`Registering`は再登録せず上限付き待機、`Unregistering`は失敗です。無効時は`Registered`以外で停止します。subscriptionの`<namespace>/register/action`権限が必要で、policyで拒否される場合もあります。全操作は選択`--subscription`を使い、勝手なaccount切替・login・role付与はしません。
初回`-ResourceGroupName`省略時は設定名を候補に入力を求め、以後azd状態を保持します。未所有既存RGは`-AllowExistingResourceGroup`と正確な名前入力が必要です。provisionは同名資源・tagを変更し得るため、新規専用RGを推奨します。
認証・対象/RG承認・実効権限確認・`MODELS VERIFIED`入力後に、明示時だけprovider登録/準備待機を行います。読取・登録・最終確認失敗で停止し、このgateはazd環境作成より前です。[詳細](deployment.md)を参照してください。

配置順は対象／認証／権限確認 → live image復元 → `azd provision`1回 → ACR remote buildを使う`azd deploy --all` → readiness/Frontend URLです。PDF/CU/Search索引処理・管理Agent作成はありません。deployは依存導入やCLIログインも自動実行しません。
別のstartコマンドは不要で、Container Appsが起動します。min 0はcold startがあります。backendはreadiness `/ready`でSQLiteを検査し、startup／livenessは`/health`です。配置後検査は実image／probe、Foundry project／chat設定・MI client ID・CSV/DB path、frontend HTTPS healthとBasic保護を確認し、モデル等のdata endpointへ要求しません。認証付きHTML/JS・日本語chat／比較表の最終確認は別途承認する有料手動試験です。内部backendや存在しない`/api/ready`を公開疎通確認に使いません。

```powershell
$values = azd env get-values --environment "poc" --output json | ConvertFrom-Json
$values.FRONTEND_URL
```

途中失敗でも作成済み資源と料金は残り、自動cleanupはしません。再試行前に原因と確定設定を確認してください。共有Basic認証であり、個人login・文書ACLはありません。Actionsの表示名は **Deploy Benefit Search**、定義ファイル名は[deploy-rag.yml](../.github/workflows/deploy-rag.yml)のままです。診断を有効にするため、通常用とは異なるIDの`DIAGNOSTICS_AUTH`が必要です。配置契約のオフライン検証を実Azure配置・モデル受入成功と扱いません。

<a id="5-remove-the-azure-resources-safely"></a>
## 5. 安全な削除

**選択RG全体と、その中の無関係な資源も削除します。** 必要データをbackupし、配置時と同じ環境・ローカルazd設定を保持します。まず対象と資源一覧を確認します。

```powershell
pwsh -NoProfile -File .\scripts\teardown.ps1 -EnvironmentName "poc" -WhatIf
```

previewもAzure読取を行いますが削除しません。subscription・RG・一覧を確認した後だけ実行します。

```powershell
pwsh -NoProfile -File .\scripts\teardown.ps1 -EnvironmentName "poc"
```

保存したsubscription/RG・所有を検証し、正確なsubscription GUID/RG名入力と最終確認を求めます。lock・権限不足を回避しません。意図しない対象をunmanaged overrideで通さないでください。
soft-deleted serviceのpurge、ローカル設定/原本、全subscription deployment historyの削除は行いません。保持policyによる名前予約・復元可能データも残り得ます。subscription共通provider登録は失敗・teardown後も残し、解除しません。[運用・復旧](operations.md)を参照してください。

<a id="optional-start-the-apps-on-your-computer-instead"></a>
## ローカル起動

Azure配置とは別です。以下は旧RAG併用の既定ランチャー参照です。現行Benefit Search専用の`-ServiceOnly`／`service`起動は[開発ガイド](service-recommend-development.md#ローカル利用の参照)を優先してください。setup後、それぞれ別端末で起動します。

```powershell
pwsh -NoProfile -File .\apps\backend\start.ps1
```

```powershell
pwsh -NoProfile -File .\apps\frontend\start.ps1
```

<http://127.0.0.1:5173>を開きます。実回答にはAzure資源と[ローカル設定](local-development.md)が必要で、ローカル起動自体はそれらを配置しません。
