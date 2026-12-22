# Benefit Searchと保持する共通インフラ

**現行ルートは既存の同じコマンドでBenefit Searchを配置し、追加mode flagは不要です。** [配置手順](../docs/deployment.md)と[プレースホルダー例](../docs/deployment.en.md#noninteractive-deployment-from-one-configuration-file)を参照してください。[azure.yaml](../azure.yaml)はbackendの`project: .`・[Dockerfile.preview](../apps/backend/Dockerfile.preview)・`context: .`を選び、frontend経路は変更しません。
ルートBicepはFoundry account/project・chat/embeddingモデル、StorageとSearch以外のroles/outputを保持・構築します。Search資源・FoundryのSearch接続・Search専用grant／設定／出力は作りません。アプリ検索はCSV→SQLite→MCPで、原本PDF列挙・`pypdf`・upload・Search設定／索引作成・CU probeもルートから呼びません。旧Search設定は警告付きで実効値・新しい確定設定から除外します。incremental配置で既存Search資源・接続・grantは自動削除されず、既存サービスは別途影響確認・明示承認した削除まで課金されます。Storage・embeddingも削除せず、資源・モデル・remote buildのゼロ課金保証はありません。
専用プレビューの[service-search/main.bicep](service-search/main.bicep)（基盤）と[service-search/apps.bicep](service-search/apps.bicep)（実image）は**別経路**で、Foundry・モデル・Searchを作りません。[専用手順](../docs/service-search-deployment.md)で既存環境の更新を継続できますが、現行chatには外部接続済みFoundry設定・MI権限が必要です。旧RAGソース／Dockerfile・単独PDF utilityの保持は、ルートRAG配置の継続ではありません。

単一の明示したリソースグループとAzure public cloudの1リージョンを対象とする、subscription scopeのBicepです。共通モジュールを再利用し、[ai-search](modules/ai-search/README.md)は旧PDF／Search用途として独立して保持します。旧utilityのSearch endpoint／index・必要なgrant／接続は別途準備してください。インフラだけを定義し、取り込み・索引作成・Agent作成を実行しません。[azure.yaml](../azure.yaml)にもhookはありません。
通常の配置は[GitHub Actionsの手順](../.github/workflows/README.md)を使用してください。

<a id="entry-points-and-safety-boundary"></a>
## 入口と安全境界

- [main.bicep](main.bicep)：選択したRGを作り、`azd-env-name=environmentName`と文字列の`pdf-rag-template=true`を設定。
- [resources.bicep](resources.bicep)：RG内のID、Search以外のRBAC、監視、Storage、Foundry、ACR、Container Apps 2つを合成。
- [main.parameters.json](main.parameters.json)：azd環境変数の展開。
- [config.example.json](environments/poc/config.example.json)：互換用の設定例。不完全なため、そのまま配置不可。
- [main.bicepparam](environments/poc/main.bicepparam)：同じ大文字設定を使う任意のdirect-Bicep入口。azdが通常選ぶファイルではない。
- [contracts.test.mjs](tests/contracts.test.mjs)：Azure・azd lifecycleを呼ばない、外部依存なしのofflineテスト。

Bicep自体は次の承認・実行順序を強制しません。配置スクリプト側で守る必要があります。

1. subscription・RG・環境名・リージョン・モデルの版/SKU/quota・対象tenant内の運用者object IDを検証します。restrictedではStorage用public IPv4 CIDRも検証し、空・不正値、`/0`、private/reserved IP、不正なreplica範囲を拒否します。
2. template実行前にRGの存在・場所・所有tagを確認します。未所有既存RGは明示承認が必要で、別環境markerは拒否します。確認不能・異なるリージョンでは停止し、無関係なRGを自動取得・再tagしません。
3. 大文字の設定を選択したazd環境へ保存します。`AZURE_PRINCIPAL_ID`は認証modeに合う検証済みobject IDで、ConfigFileのCI/SP経路は`AZURE_PRINCIPAL_TYPE`も渡します。client IDをrole assignment先object IDとして使いません。subscription IDは配置scopeで、Bicep parameterではありません。ルートは残存`CONTENT_*`を取り込まず、PDF／診断をfalseに固定します。
4. 再provision前に同じ環境の`SERVICE_BACKEND_IMAGE_NAME`・`SERVICE_FRONTEND_IMAGE_NAME`を保持します。状態喪失時は現行imageを回収し、失敗したら停止します。既存アプリへ空imageを渡してはいけません。
5. ルートスクリプトは`azd provision`1回の後、remote buildの`azd deploy --all`を行います。Search資源・接続・grantとPDF upload・Search data source/skillset/indexer/index設定・CUは省略します。Bicepもこれらを実行せず、Search endpoint／index／connectionの出力と管理Agent作成もありません。`Microsoft.Search`のprovider登録・write権限は不要です。
6. 削除時もsubscription・正確なRG・両tag・明示承認を独立して確認します。tagは識別子であって認可境界ではなく、direct azd/Bicepはスクリプトの承認を回避できます。

配置者にはOwner、またはContributor + Role Based Access Control Administrator相当が必要です。subscription scopeのRG・deployment作成権限と、ABAC条件を含む全grant権限を確認してください。ACRのbuild/push権限は配置者に別途必要で、アプリIDは`AcrPull`だけです。
Python 3.12配置用依存・Azure CLIとContainer Apps拡張・azd・既存Bicep・両CLI認証は事前の手動準備です。deployは自動install/loginせず、region・model/version/SKU/capacity/quota確認と`ModelsVerified: true`の承認が必要です。
共有設定は対象・モデル／容量・承認・自動命名を維持し、`ProvisionPageContainer`・`pdfPreviewEnabled`はfalse、CU modelは除去済みです。旧true／非空CU入力は外部preflight前に拒否します。**共有`AutoGenerateNames: true`の再使用は新しいRGを作るため、同じ対象は表示された確定pathと同じBasic資格情報で更新します。** 明示変更はrotationになり得ます。旧PDFの確定JSONは具体的な対象・`DeploymentId`を保持した[移行コピー](../docs/deployment.md#旧pdf確定設定の移行)が必要です。

<a id="exact-main-parameters--script-configuration"></a>
## パラメーターと設定

「必須」はBicep既定なしです。azdは数値文字列をARM整数に変換しますが、direct ARM CLIでは展開済みJSON数値が必要です。

| Bicep parameter | azd変数 | 共有設定key / 既定値 |
| --- | --- | --- |
| `environmentName` | `AZURE_ENV_NAME` | `environmentName` / 必須 |
| `location` | `AZURE_LOCATION` | `location` / 必須（例：`eastus`） |
| `resourceGroupName` | `AZURE_RESOURCE_GROUP` | `resourceGroupName` / 必須 |
| `resourceGroupLocation` | 独立した対応なし | `location` / `location`と不一致なら失敗 |
| `principalId` | `AZURE_PRINCIPAL_ID` | 認証modeに合うuser/SP object IDを検証・解決 / 必須 |
| `chatModelName` | `CHAT_MODEL_NAME` | `chatModelName` / 必須 |
| `chatModelVersion` | `CHAT_MODEL_VERSION` | `chatModelVersion` / 必須 |
| `chatDeploymentName` | `CHAT_MODEL_DEPLOYMENT_NAME` | `chatModelDeploymentName` / `chat` |
| `chatModelSku` | `CHAT_MODEL_SKU` | `chatModelSku` / `GlobalStandard` |
| `chatModelCapacity` | `CHAT_MODEL_CAPACITY` | `chatModelCapacity` / `10` |
| `embeddingModelName` | `EMBEDDING_MODEL_NAME` | `embeddingModelName` / `text-embedding-3-small` |
| `embeddingModelVersion` | `EMBEDDING_MODEL_VERSION` | `embeddingModelVersion` / 文字列`1` |
| `embeddingDeploymentName` | `EMBEDDING_MODEL_DEPLOYMENT_NAME` | `embeddingModelDeploymentName` / `embedding` |
| `embeddingModelCapacity` | `EMBEDDING_MODEL_CAPACITY` | `embeddingModelCapacity` / `10` |
| `embeddingDimensions` | `EMBEDDING_DIMENSIONS` | `embeddingDimensions` / `1536` |
| `allowedFrontendIpCidr` | `ALLOWED_FRONTEND_IP_CIDR` | `allowedFrontendIpCidr` / Storage専用の旧名。identityでは空可、restrictedでは必須 |
| `containerMinReplicas` | `CONTAINER_MIN_REPLICAS` | `containerMinReplicas` / `0` |
| `containerMaxReplicas` | `CONTAINER_MAX_REPLICAS` | `containerMaxReplicas` / root CLI・PoC例は`1`（Bicep既定は`2`） |
| `diagnosticsEnabled` | `DIAGNOSTICS_ENABLED` | JSON keyではない / 現行ルート・Actionsは`false`固定 |
| `diagnosticsBasicAuthSecret` | `DIAGNOSTICS_BASIC_AUTH_SECRET` | process secretだけ / 空、診断有効時は必須。JSON・azd状態へ保存禁止 |
| `storageNetworkAccess` | `STORAGE_NETWORK_ACCESS` | `storageNetworkAccess` / `identity`。`restricted`は明示選択 |
| `backendImageName` | `SERVICE_BACKEND_IMAGE_NAME` | azd公開状態 / 初回だけ空可 |
| `frontendImageName` | `SERVICE_FRONTEND_IMAGE_NAME` | azd公開状態 / 初回だけ空可 |

RG tagはroot scriptが再実行ごとにAzureから読み直し、UTF-8 JSONをBase64化した`RESOURCE_GROUP_TAGS_BASE64`で渡します。[main.parameters.json](main.parameters.json)は`resourceGroupTagsBase64`へ対応付け、raw JSONを文字列展開しません。[main.bicep](main.bicep)は復号後に既存tagをmergeし、templateの`azd-env-name`・`pdf-rag-template`と確定済み`DeploymentId`を優先します。`resourceGroupTagsJson`／`RESOURCE_GROUP_TAGS_JSON`は[direct-Bicep入口](environments/poc/main.bicepparam)だけの互換fallbackで、Base64入力が空の場合だけ使用し、azdのJSON対応には含めません。

Search SKU・索引・query／semantic／取得件数のBicep parameterは削除済みです。旧JSON別名はroot CLIで互換用に読み取り、警告後に実効値・新しい確定設定から除外します。単独SearchモジュールのSKU／課金条件は[別資料](modules/ai-search/README.md)を参照してください。
モデルcapacityとembedding dimensions、両replica設定の実効値はroot scriptで符号・空白・先頭ゼロのないASCII数字だけの10進整数として検証し、`0`は最小replicaだけで許可します。JSON数値／文字列・保存済みazd値・確定設定が対象です。chat/embedding配置名は別名にします。embedding SKUは`Standard`で、dimensionsは索引/vectorizer用でありARMモデル配置の設定ではありません。互換性は取り込み時に検証します。
両モデルは`Microsoft.DefaultV2`を明示選択します。独自content filterはtemplate変更とreviewが必要です。StorageのBlob/File暗号化にはaccount keyを保持します。
既存単一projectの更新では`PRESERVE_FOUNDRY_PROJECT_ASSOCIATION=true`で関連付けとdefault選択を維持します。新規accountでは子project未作成のためfalse、追加projectはtemplate reviewが必要です。
Foundry ARMは`2026-07-01`です。現行ルートはAAD Search connectionを作りません。既存接続・grantは自動削除せず、旧utility用途は別途準備します。
Bicep自体は`0 <= min <= max <= 2`かつ`max >= 1`を許容しますが、**Benefit Searchのroot CLIは会話をprocess内保存するため最大`1`・最小`0`または`1`が必須**です。設定／保存値の`2`は拒否し、自動補正やautoscale変更はしません。各アプリは`0.5` CPU / `1Gi`です。

以下は保持している任意のBicep診断機能の契約で、現行ルート／Actionsでは有効化しません。`DIAGNOSTICS_AUTH`も不要です。診断有効時はbackend最低1 replica、workspaceのLog Analytics Reader、非公開`diagnostics` containerのBlob Data Contributorを追加します。原本PDFは別のReader境界を維持します。
保存するのは状態とモデル要約で、会話履歴ではありません。要約は30日後からlifecycle削除対象、soft deleteは7日、`state.json`は除外します。両アプリへ通常用とは別の診断Secretをsecure inputで渡します。background計算・照会・Blob・推論料金は[診断運用](../docs/operations.md#診断ダッシュボード)を参照してください。

<a id="naming-and-security"></a>
## 命名と安全性

<a id="storage-connectivity"></a>
### Storage接続

frontendの`ipSecurityRestrictions`はルート・serviceとも`[]`です。`ADDITIONAL_FRONTEND_IP_CIDRS`は使わず、旧値が残っても制限は復活しません。`ALLOWED_FRONTEND_IP_CIDR`はStorage専用で、identityでは任意、restrictedでは必須です。明示済みStorage規則は維持し、空から`/0`は生成しません。
`storageNetworkAccess` / `STORAGE_NETWORK_ACCESS`はazd/direct Bicepとも`identity`が既定です。public networkでEntra ID/RBAC認証を使い、匿名Blob・shared keyは無効です。非VNet構成であり、原containerへのbackend Readerは維持し、Search Readerは作成しません。frontendにはIP制限でなく共有Basic認証を使います。
既存単一projectでは承認した`PRESERVE_FOUNDRY_PROJECT_ASSOCIATION=true`を維持し、新規provisionのroot既定はfalseです。両parameter入口に対応します。
`restricted`は追加のIP firewallと、同一リージョンPDF読み取り用の承認されたbackend経路が必要です。VNet移行/slot・delegated subnet・候補アプリは宣言せず、非VNet環境とアプリ1組だけです。service配置でも決定的な期待名を検証します。コード整理では既存Azure資源を削除しないため、非対応構成は別途reviewしてください。

<a id="shared-naming-and-controls"></a>
### 共通命名と制御

[naming.bicep](naming.bicep)は`uniqueString(subscription().id, resourceGroupName, environmentName)`のtokenと役割prefixで名前を統一し、provision/serviceで共有します。service固定名`default`・`Consumption`、明示したモデル名、論理索引/旧Agent名`pdf-rag`は例外です。

- AIServices S0・project：system MI、project management、custom subdomain、local auth無効。Search接続なし。API `2026-07-01`。
- Search：現行ルートでは構築しません。API `2025-05-01`の独立モジュールは旧utility用に保持します。
- Storage：API `2025-01-01`、非公開原本container、shared key無効、HTTPS/TLS 1.2、container RBAC。identityではpublic network、restrictedではdefault Deny・AzureServices bypass・承認したIP/subnetです。`/32`は単一IP、StorageがCIDR表記を拒否する`/31`は2つの単一IPへ展開します。trusted bypassはRBACの代わりになりません。
- restricted時、**同一リージョンのVM・Cloud Shell・hosted runnerはpublic IP規則では許可されません**。承認したVNet経路が必要です。Searchは対応するtrusted service/MI経路を使います。
- ACR：Basic、admin無効、ACA MI pull用ARM audience認証有効。
- backend：内部HTTPS、MIでACR・Foundryへ接続。client secret・Search/Storage keyなし。
- frontend：外部HTTPS、IP制限なし、Nginx共有Basic認証。secureな`frontendBasicAuthSecret`をACA Secretへ渡し、[認証手順](../docs/basic-auth.md)に従いroot/service両方で維持します。個人認証・文書ACLではありません。`BACKEND_ORIGIN`はserver proxy専用backend HTTPS FQDNで、ブラウザは同一originです。bootstrap imageは内部限定です。
- Log Analytics：30日保持、1 GB/日上限。ただし厳密な予算・即時停止保証ではありません。ACA用workspace keyはARM内で取得し、固定値・出力にしません。

<a id="exact-role-assignments"></a>
### 権限付与

基本grantは以下です。Language入力検査・診断用の追加grantもあり、この表だけを現在の全権限一覧とは扱わないでください。

| 主体 | scope | role / definition ID |
| --- | --- | --- |
| project MI | 親Foundry account | Foundry User `53ca6127-db72-4b80-b1b0-d745d6d5456d` |
| backend MI | Foundry project | Foundry Agent Consumer `eed3b665-ab3a-47b6-8f48-c9382fb1dad6` |
| backend MI | Foundry project | Azure AI User `53ca6127-db72-4b80-b1b0-d745d6d5456d` |
| backend MI | 原本container | Storage Blob Data Reader `2a2b9908-6ea1-4ae2-8e65-a410df84e7d1` |
| 配置者 | 原本container | Storage Blob Data Contributor `ba92f5b4-2d11-453d-a403-e96b0029c9fe` |
| 配置者 | Foundry project | Foundry User `53ca6127-db72-4b80-b1b0-d745d6d5456d` |
| backend MI | ACR | AcrPull `7f951dda-4ed3-4680-a7ca-43fe172d538d` |
| frontend MI | ACR | AcrPull `7f951dda-4ed3-4680-a7ca-43fe172d538d` |

GUIDはscope・principal・roleから決定し、機械IDは`ServicePrincipal`を明示します。全role moduleをACA前に完了させますが、**ARM書き込み順とRBAC伝播は別**です。Search専用grantは作成・削除しません。既存account・Agent Consumer grantを維持し、認可の一時失敗には上限付きbackoffを使います。冗長なOpenAI User追加はしません。

<a id="healthy-bootstrap-and-azd-service-deployment"></a>
## bootstrapとservice配置

アプリmanifestやstartup commandの上書きではなく、Bicepがrevisionを管理します。

1. 初回の空imageは`mcr.microsoft.com/k8se/quickstart:latest`で、port **80**、startup/readiness/livenessは**80 `/`**です。
2. [azure.yaml](../azure.yaml)の`module`はserviceのBicep入口です。azd Publishが`SERVICE_<SERVICE>_IMAGE_NAME`を保存してからazd Deployがparameterをcompileします。
3. [backend.bicepparam](modules/container-apps/backend.bicepparam)・[frontend.bicepparam](modules/container-apps/frontend.bicepparam)は非空image必須です。image・port・probeを同時にbackend **8000**のreadiness **`/ready`**／startup・liveness **`/health`**、frontend **8080 `/health`**へ切り替えます。
4. ACA resourceはservice moduleのtop-levelに置き、azdがARM `outputResources`からhostを見つけます。provisionも同じmoduleを使い、古い`command`/`args`でimageの起動を上書きしません。
5. 再provisionは保存imageと実port/probeを維持します。

[公式azd 1.35.1実装](https://github.com/Azure/azure-dev/blob/azure-dev-cli_1.35.1/cli/azd/pkg/project/service_target_containerapp.go)を確認済みで、rootもazd >= 1.35.1を要求します。placeholder取得、実imageのreadiness、RBAC伝播、モデルcapacityは明示承認した実配置で別途検証が必要です。ローカルcompileだけでは保証せず、placeholder frontendはAPI proxyできません。
backendはFoundry project endpoint・chat deploymentと`AZURE_CLIENT_ID`（backend user-assigned MI client ID）、分析入力 `/app/data`／DB `/app/data/sales.db`／ジョブ `/app/data/analysis-jobs`を受け取ります。`/ready`はSQLite readinessです。配置後検査は実revision/image/probeとこれらの設定・非空MI client ID GUID、frontend HTTPS health／Basic Secret参照・401 challengeを照合します。Foundry/model・Language・Search・Storageのdata endpoint要求はせず、frontendに`/ready` proxyや`/api/ready`はありません。正しいBasic資格情報でのHTML/JS・分析結果／グラフの有料機能受入は別の手動確認です。

<a id="exact-outputs"></a>
## 出力

rootの21出力は非Secretです。`EMBEDDING_DIMENSIONS`だけ`int`、他は`string`で、azd・配置処理が保存・利用します。

- `AZURE_LOCATION`, `AZURE_RESOURCE_GROUP`
- `AZURE_CONTAINER_REGISTRY_ENDPOINT`, `AZURE_CONTAINER_REGISTRY_NAME`
- `BACKEND_APP_NAME`, `FRONTEND_APP_NAME`, `FRONTEND_URL`
- `AZURE_AI_PROJECT_ENDPOINT`, `AZURE_AI_SEARCH_CONNECTION_NAME`（connection metadata。Agent呼び出しではない）
- `AZURE_LANGUAGE_ENDPOINT`（保持する旧RAG用出力。現行サービスchatのPII検査を意味しない）
- `AZURE_SEARCH_ENDPOINT`, `AZURE_SEARCH_INDEX_NAME`（既定`pdf-rag`）
- `AZURE_STORAGE_ACCOUNT_NAME`, `AZURE_STORAGE_RESOURCE_ID`, `AZURE_STORAGE_CONTAINER_NAME`
- `FOUNDRY_ACCOUNT_ENDPOINT`（`https://<account>.services.ai.azure.com`）
- `AZURE_OPENAI_ENDPOINT`（`https://<account>.openai.azure.com`）
- `CHAT_MODEL_DEPLOYMENT_NAME`, `EMBEDDING_MODEL_DEPLOYMENT_NAME`
- `EMBEDDING_MODEL_NAME`, `EMBEDDING_DIMENSIONS`

<a id="local-validation-only"></a>
## ローカル検証

Bicep CLI（0.48.1で検証、azd同梱0.47.16も対応）、compile用Azure CLI、offline test用Node.js >= 20が必要です。npm install・アプリbuildは不要です。rootから実行します。

```powershell
az bicep build --file infra/main.bicep --stdout
node --test infra/tests/contracts.test.mjs
```

テストはAzure CLI/azdのbin・PATHからcompilerを探し、`BICEP_CLI_PATH`でも指定できます。dummy値でtemplate・service parameterをメモリ内compileし、security・RBAC・依存・命名・bootstrapと空image拒否を確認します。実ARM配置やquotaは検証しません。独自のroot Bicep設定やtype診断の抑制は不要です。
現行ルートの配置設定・shopping readiness・Workflow・infra契約はオフライン検証済みですが、実Azure配置・モデル受入を示すものではありません。