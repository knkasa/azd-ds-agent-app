# 運用スクリプト

これらは**hookではなく、明示実行するまで何もしません**。通常は[手動GitHub Actions](../.github/workflows/README.md)から呼びます。アプリ/インフラ準備と対象承認後に配置してください。相対pathは呼出元directoryでなくrepository基準で、有効な仮想環境はrepository外でも使えます。

<a id="single-file-noninteractive-deployment"></a>
### 単一設定ファイルによる非対話配置

`deploy.ps1 -ConfigFile ./config/deploy.json`は非Secret設定を読み、明示CLIを優先し、省略名を1回生成してprovision前にallowlist方式のretry設定をGit対象外`config/resolved/`へ保存します。同じ対象の更新は**resolved file**、新規配置は元の自動生成fileを使用します。
**この既存コマンドはData Science Assistantを配置します。追加mode flagは不要です。** Foundry account/project・chat/embeddingモデル、StorageとSearch以外のRBACは保持・構築し、分析は売上CSV 3枚→SQLite→Pandas／科学計算Pythonです。Search資源・FoundryのSearch接続・Search専用grant／設定／出力は作りません。PDF走査・`pypdf`検査・文書upload・Search設定／索引作成・CU probeも呼びません。Container Appsは追加せず、backendは常時1レプリカに固定します。実行時pipは無効です。[現行契約](../README.md#現行data-science-assistant)を確認してください。
旧Search SKU・索引・query／semantic／取得件数設定はJSON別名を含め互換用に読み取りますが、警告を出し、実効値と新しいresolved fileから除外します。旧PDF／Search utilityと単独Searchモジュールは別途保持し、外部で準備したSearch endpoint／index・必要な権限／接続を使います。incremental配置で既存Search資源・接続・grantを自動削除しません。課金停止のための既存サービス削除は、影響確認・別の明示承認が必要です。
共有設定のsubscription・region・モデル名／版・SKU／capacity・承認・自動命名は維持し、`ProvisionPageContainer`と`pdfPreviewEnabled`は`false`、CU model設定は削除済みです。旧設定のtrueや非空CU model、旧CLIの有効なPDF/CU指定は外部preflight前に拒否します。古いazdの`CONTENT_*`は実効設定へ取り込まず、`PDF_PREVIEW_ENABLED`は`false`に固定します。`DIAGNOSTICS_ENABLED`はプロセス環境の`DIAGNOSTICS_ENABLED=true`（配置Workflowが設定）と有効な`DIAGNOSTICS_BASIC_AUTH_SECRET`がある場合だけ`true`になり、未設定や古いazd値では`false`です。
`AutoGenerateNames: true`は小文字hex 8桁を共有し、`env-<random>`、`rg-nakatsukasa-ds-app-<random>-<YYYYMMDDhhmm>`、`DeploymentId=tg-dial-temp-<random>-<YYYYMMDDhhmm>`を作ります。RG/tagは同じUTC分・24時間表記で1回だけ生成します。新規RGの既定prefixだけを変更し、明示名・旧prefixを含む保存済み名・旧`tg-<random>`は変えず、既存RG tagはmergeします。
既存RG tagは再実行ごとにAzureから読み直し、UTF-8 JSONを`RESOURCE_GROUP_TAGS_BASE64`へBase64化して渡します。[main.parameters.json](../infra/main.parameters.json)は`resourceGroupTagsBase64`だけを対応付け、引用符付きraw JSONを展開しません。[main.bicep](../infra/main.bicep)の`resourceGroupTagsJson`はBase64入力が空の場合だけ使うdirect-Bicep互換入力です。mergeでは既存tagを保持し、templateの`azd-env-name`・`pdf-rag-template`と確定済み`DeploymentId`を優先します。
旧`-ConfigPath`と異なりpromptなしです。`ModelsVerified: true`はmodel/quota/費用確認、`RegisterProviders: true`は登録、`AllowExistingResourceGroup: true`は未所有既存RG使用の明示承認です。対象/所有gateを維持し、model名/版をそのままazd/Bicepへ渡し、catalog完全一致不可なら置換せず失敗します。
両CLI認証は呼出側で先に済ませ、userまたはSP/OIDCのobject ID/principal typeを検証します。interactive loginはしません。新規の`-Username`/`-Password`は対指定で、passwordは16文字以上/UTF-8最大72 bytes/制御文字なしです。local Node **22.13+**とfrontend依存で1回hash化し、生成/表示しません。
**平文CLI引数はhistory・process一覧・recordingに残り得ます。** 必要ならmasked initializerかsecure注入`FRONTEND_BASIC_AUTH_SECRET`を使います。CLI優先、次にprocess hash、既存はACA Secretをmemory内回収します。回収失敗で再生成しません。JSON/resolved/azdへhash保存は禁止で、bootstrapもACA Secretだけに置きcontainer envへ出しません。network変更はしません。[同じコマンドのプレースホルダー例](../docs/deployment.en.md#noninteractive-deployment-from-one-configuration-file)を参照してください。
**共有自動命名fileの再使用は新しいRGを作ります。** 同じ対象では表示された確定pathを使い、資格情報を明示する場合は同じusername/passwordを指定します。異なる値の明示はBasic認証のrotationになり得ます。旧PDFの確定fileはそのまま再実行せず、対象名・subscription・region・`DeploymentId`を保持した移行コピーでPDFを無効化しCU model設定を除去します。[移行条件](../docs/deployment.md#旧pdf確定設定の移行)を参照してください。

<a id="github-oidc-renewal-during-long-deployments"></a>
### 長時間配置中のOIDC更新

Actionsは`RAG_AZURE_CLI_OIDC_REFRESH=true`と既存client/tenant/subscriptionを渡します。wrapped Azure CLI操作の境界で、前loginから2分またはassertion期限60秒前の早い方を過ぎたら、runner OIDCからfresh assertionを取得し、非公開`az login --service-principal --federated-token`と固定subscription復元を行います。
assertionは設定/出力/artifact/logへ書かず、CLIの通常isolated credential cacheも検査/uploadしません。長いprovision後・health読取等のwrapped CLI境界を対象とし、background loopや実行中CLI内部の更新はしません。共通wrapperは単独のPDF upload/Search操作にも使われますが、ルート配置はそれらを呼びません。
明確なassertion expiryだけ最大1回認証回復し、継続/他認証失敗はStorageの6回伝播retryを消費せず即停止します。healthも終端認証失敗で停止し、通常RBAC/429/5xx・ETag方針は不変です。localはrunnerで明示しなければ変わらず、azdは別のrenewable GitHub providerで認証します。
失敗時はresolved artifactと`resolved_config_run_id` / `resolved_config_run_attempt`で同じ対象を選びます。元の自動生成fileや単純rerunでは旧名を保証しません。[workflow](../.github/workflows/README.md)を参照してください。初期はPS5.1 parseだけでしたが、その後PS7 offline/OIDC/retry検証を実施済みです。実hosted federation/配置を証明せず、[検証記録](../docs/validation-results.md)に範囲を分けます。

<a id="prerequisites-and-authentication"></a>
## 前提条件と認証

公開frontendは共有Basic認証必須です。CLI hashにはNode/frontend依存、masked入力には既存`Initialize-FrontendBasicAuth`を使います。資格情報/hashをchat・log・JSON・azdへ入れません。frontend/all更新だけ既存Secretをmemory回収し、backend-onlyでは読みません。[認証](../docs/basic-auth.md)に従います。
標準は非VNet・`STORAGE_NETWORK_ACCESS=identity`（JSON `storageNetworkAccess`）で、public接続でも匿名Blob/shared keyは無効、Entra/RBAC必須です。`restricted`は明示選択です。uploadは実modeと両安全条件を確認し、firewallを変更しません。環境/アプリは1組で、parallel slot移行helperは廃止しました。想定外名/所有はprovision前に停止します。
frontend更新はIP規則を空にしてBasicを保持します。`ADDITIONAL_FRONTEND_IP_CIDRS`は不使用、旧`ALLOWED_FRONTEND_IP_CIDR`はStorageだけでrestricted必須/identity任意です。[運用](../docs/operations.md)を参照してください。
アプリだけなら[common.ps1](common.ps1)をdot-sourceし、`Invoke-AppDeploy -EnvironmentName '<existing-environment>' -Service backend`（または`frontend`/`all`）を使います。live所有・image・ingress・保存対象を確認し、前後のready imageを保持します。`Sync-AppImageSettings`も同じ検証でroot provision前のlocal imageを同期します。helper読込だけでは動かず、文書upload・Search設定・資源削除も行いません。

- PowerShell7（7.4+推奨）、Azure CLI、azd **1.35.1+**、Python **3.12**。Node **22.13+**はhash/開発/全検証に必要ですが、既存/注入資格情報のremote buildだけならlocal不要。
- 配置だけは[setup-deployment.ps1](setup-deployment.ps1)で[SDK lock](requirements-deployment.txt)を選択環境へisolated install。Node/npm・FastAPI・server/testなし、module importはcloudなし、Agent/azd環境を作らずglobal Pythonも触りません。pip user設定を無視し、package sourceを埋め込みません。
- 開発/全testは`pwsh -File scripts/setup-local.ps1`でbackend dev依存とlockfile付きfrontend `npm ci`。login/配置なし。
- 両setupはactive `VIRTUAL_ENV`を優先、なければroot `.venv`作成/再利用でbackend fallbackなし。厳密3.12で、欠落/破損/不完全/版違いは停止します。`-PythonExecutable`はmissing root作成launcherだけ。system3.14との共存可。同じ環境へdev依存を後から足せ、deployment setupは余分なpackageをuninstallしません。
- deploy/validateの`Get-RootPython`はactive → root → root不在時だけ既存backend `.venv`です。選択失敗時のfallback・移動・installなし。非標準環境は以降もactivateします。backend独自startupの選択は[backend資料](../apps/backend/README.md)に従います。
- 手動では同じhuman user/tenantで`az login`・`azd auth login`、対象subscriptionを先に選択します。scriptはaccount変更・前提grant・interactive認証をしません。任意global設定`azd config set auth.useAzCliAuth true`も利用者が`azd config options`確認後に選び、scriptでは変更しません。azd statusとCLI account/`az ad signed-in-user show`で確認します。
- subscription Owner、またはsubscription Contributor＋Role Based Access Control Administrator相当など、subscription deployment・resource write・全role assignmentの実効権限が必要です。Contributor単独ではRBACを付与できません。read-only権限確認でもpolicy/deny/条件付きrole/PIM/region quotaによる失敗を全て予知できません。
- providerは`Microsoft.Resources`・`Microsoft.App`・`Microsoft.OperationalInsights`・`Microsoft.ContainerRegistry`・`Microsoft.Storage`・`Microsoft.CognitiveServices`・`Microsoft.ManagedIdentity`です。既定read-only、未登録は停止。`Microsoft.Search`の登録・write権限は現行ルートで不要です。legacy `-RegisterProviders`だけが呼出時の登録許可で、ConfigFile modeは別途JSON設定を使います。
- 登録許可時はRegistered skip/Registering上限付き待機/Unregistering失敗。全read/writeで固定subscriptionを指定し、無関係な登録・解除・role追加なしです。`<namespace>/register/action`が必要で、既定**61回・10秒間隔**（遅延最大10分＋CLI時間）。request/read/最終readiness失敗でprovisionを止めます。
- chat名/版は固定defaultなしで、model/version/SKU/region/quotaを手動確認します。embedding基準はtext-embedding-3-small/1/1536です。
- restrictedは承認public IPv4 egressを指定し、public IP自動取得なし、`/0`・private/reserved/文書用IP拒否、host bitsを正規化します。実経路からuploadし、browser/healthはIP限定ではありません。Storage規則はreadだけです。
- 旧native引数modeはETag quoteを失う場合があるためPS7.4+推奨です。前提条件失敗は競合上書きせず停止し、実uploadの受入は別途必要です。

[azd CLI](https://learn.microsoft.com/azure/developer/azure-developer-cli/reference)・[設定](https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-config)も参照してください。

<a id="windows-profile-paths-and-azds-bicep-executable"></a>
### WindowsのBicep実行path

一部azdはcmd.exe経由で、空白/括弧/metacharacter/非ASCIIのBicep pathを誤解釈します。`AZD_BICEP_TOOL_PATH`または`AZD_CONFIG_DIR/bin/bicep.exe`（既定user `.azd/bin`）から検出し、**既存standalone exeだけ**をGit対象外`.azd/tools/bicep/<SHA256>/bicep.exe`へcopyします。download/installなし、cache hash一致を検証し、不一致/linked directoryは上書きせず停止します。`.azure`と別なのでazd環境にはなりません。
`Invoke-Azd`はprovision/deploy/downだけprocess overrideし、finallyで元に戻します。auth/config file copy・config dir移動・PATH/user/machine設定変更なし、安全な明示override・非Windowsは維持します。missing compilerやcmd/batは移しません。
repository cache自体が書込可の絶対ASCII・空白/括弧なしでなければ、安全な既存exe指定またはrepository移動を案内して停止します。管理者root dirは作りません。別shellのdirect azdには効きません。`azd provision --debug`はsecret漏えいの恐れがあるため非公開reviewしてください。
`destroy.ps1`はteardown aliasで、削除はAzure CLIです。read-only azd lookup/WhatIfはcache/overrideを用意しません。

<a id="configuration-and-target-safety"></a>
## 設定と対象保護

legacy引数は`-EnvironmentName`・`-ResourceGroupName`・`-SubscriptionId`・`-Location`・`-ConfigPath`・`-AllowExistingResourceGroup`・`-RegisterProviders`です。旧`-ProvisionPageContainer`・`-ProbeCUReadiness`とCU model/deployment引数は明示拒否のため残り、true／非空では停止します。pathは絶対またはrepository相対、設定は非Secret・認識key限定です。RG省略は保存値またはprompt、subscription/locationはCLI/config/保存/prompt、他はconfig/保存/必須prompt/defaultで決定します。
**legacy `-ConfigPath`ではRegisterProvidersは呼出時だけ**でJSON/env/azdへ保存しません。`-ConfigFile`のJSON承認との違いに注意してください。

| legacy JSON key | azd設定 |
| --- | --- |
| environmentName | AZURE_ENV_NAME |
| resourceGroupName | AZURE_RESOURCE_GROUP |
| subscriptionId | AZURE_SUBSCRIPTION_ID |
| location | AZURE_LOCATION |
| allowedFrontendIpCidr | ALLOWED_FRONTEND_IP_CIDR |
| searchSku | 旧互換入力。警告を出し、SEARCH_SKUを配置へ渡さない |
| chatModelName / chatModelVersion | CHAT_MODEL_NAME / CHAT_MODEL_VERSION |
| chatModelDeploymentName / chatModelSku / chatModelCapacity | CHAT_MODEL_DEPLOYMENT_NAME / CHAT_MODEL_SKU / CHAT_MODEL_CAPACITY |
| embeddingModelName / embeddingModelVersion | EMBEDDING_MODEL_NAME / EMBEDDING_MODEL_VERSION |
| embeddingModelDeploymentName / embeddingModelCapacity / embeddingDimensions | EMBEDDING_MODEL_DEPLOYMENT_NAME / EMBEDDING_MODEL_CAPACITY / EMBEDDING_DIMENSIONS |
| containerMinReplicas / containerMaxReplicas | CONTAINER_MIN_REPLICAS / CONTAINER_MAX_REPLICAS |

`chatModelCapacity`・`embeddingModelCapacity`・`embeddingDimensions`・両replica設定の実効値は、符号・空白・先頭ゼロのないASCII数字だけの10進整数で検証します。JSON数値／文字列・保存済みazd値・確定設定に適用し、`0`は`containerMinReplicas`だけで許可します。**frontendの`containerMaxReplicas`は`1`、`containerMinReplicas`は`0`または`1`が必須**です。PoC例とscript既定はfrontend `0` / `1`で、設定／保存値の`2`は拒否し、自動補正はしません。backendは非同期分析とローカル状態を保護するため設定値によらず**常時`1` / `1`**に固定し、idle時もcompute費用が発生します。

環境列挙/作成はJSON非対話です。空arrayは初回として許可し、singleton/multipleを検証、object/scalar/null/重複名/非boolean default/複数defaultは拒否します。既存はtarget固定で、`RAG_TARGET_AZURE_RESOURCE_GROUP`・`RAG_TARGET_AZURE_SUBSCRIPTION_ID`・`RAG_TARGET_AZURE_LOCATION`は手動付替えも検出します。削除/改変して再利用せず別環境を作ってください。principalは認証modeに合う検証済みobject IDです。
RG所有には**azd-env-name一致とpdf-rag-template=trueの両方**が必要です。別環境tagは拒否、未所有はAllowExistingと正確名入力です。incrementalは無関係資源を消さなくても同名template資源を更新し、tag承認は全RG削除の安全保証ではありません。
native失敗はGit対象外`scripts/logs/<operation>-<UTC-timestamp>.log`へmasked診断と末尾30行を残します。stdout/stderrはmemory取得、JSON/token consumerへはstdoutだけを返し、raw temp file/引数dumpなしです。token、auth/cookie、既知secret、資格情報field、private key、URL queryを**保存/表示前**にmaskし、資格情報生成commandの失敗stdoutは全maskします。成功時はlogを作りません。
`-AllowFailure`はexit code・LogPath・FailureMessageを返し、最終retry errorでも保持します。log書込不能でも元exit/tailを隠しません。maskは万能ではないため共有前に非公開reviewし、不要logは削除します。auth file/env export/generated parameterを作りません。

<a id="orchestration-and-infrastructure-handoff"></a>
## 配置の実行順とインフラ契約

1. アプリ/インフラ・Python3.12配置用SDK依存・原本CSVを準備します。依存導入・両CLI認証・Container Apps拡張・Bicep準備は事前の手動作業で、deployは自動導入／ログインしません。
2. 固定対象・network・認証・既存RG承認・実効権限・MODELS VERIFIEDを確認します。provider登録は承認と既存image回収後、azd環境作成/provision前に完了させます。
3. 既存RGをinventory/tagで検索し、resource IDでlive image/portを読みます。ACRは`az acr show --name <inventory-name> --resource-group <pinned-group> --subscription <pinned-subscription>`で、`--ids`ではありません。空対象、非決定的なapp/ACR、別scope/login server、外来image、曖昧app/port、ACRなしlive appは停止します。local package値よりliveを優先し、latest失敗はlatest-readyを回収、multi-revision trafficは推測しません。正確なquickstartだけ空image/port80へ、実imageはbackend8000/frontend8080を保持します。新規/空RGはbootstrap可です。回収値をprovision前にazdへ保存します。
4. `azd provision --no-prompt`を1回だけ実行します。
5. Foundry account/project・chat/embeddingモデル、Storage・Search以外のrole/output契約を維持します。Search資源・接続・grantは構築しません。PDF列挙の`Get-LocalPdfFiles`・`pypdf`検査・[upload-documents.ps1](upload-documents.ps1)・[configure-search.ps1](configure-search.ps1)・CU probeをすべて省略し、CSVをSearchへ索引登録しません。管理Agent設定もありません。
6. service remoteBuildで`azd deploy --all`。azd up/重複hook/local Docker/独立ACR buildなしです。
7. backend最新ready revision・実image・8000のreadiness `/ready`／liveness・startup `/health`、Foundry project endpoint／chat deployment設定、非空GUIDのbackend MI client ID、CSV/DB pathを確認します。frontendの実image・Basic Secret参照・HTTPS `/health`の`ok`と保護pathの401 challengeを検査します。`/ready`はSQLiteのreadinessでfrontendにはproxyせず、`/api/ready`は使いません。

Storage account/resource ID/container、Foundry/OpenAI/project、backend/frontend名・Frontend URL等の出力とmodel名/dimensionsを維持します。Search endpoint/index/connectionの出力は廃止し、残存azd値も現行配置では使いません。運用者・各MIのSearch以外のkeyless権限はインフラで付与し、app-onlyでは作れません。既存Searchは自動削除されず、別途削除するまで稼働料金が続きます。Storage・embedding等も削除しません。資源・モデル・remote buildの費用があり、ゼロ課金保証はありません。
このhealthはモデル・Language・Search・Storageのdata endpointへ要求せず、推論や有効RBACを証明しません。正しいBasic資格情報での日本語chat／比較表の最終確認は別途承認する有料手動試験です。診断はルート配置とActionsで`DIAGNOSTICS_AUTH`が設定されている場合に有効で、別のBasic認証で保護されます。オフラインの配置契約検証は実Azure配置・機能受入の証拠ではありません。

<a id="document-upload-behavior"></a>
## 文書upload

**以下のPDF/CU節は保持している単独手動ユーティリティの参照です。現行ルート配置は呼び出しません。旧RAGソース／Dockerfileの保持は、ルートからのRAG配置継続を意味しません。**

`upload-documents.ps1 -EnvironmentName <name>`はsample-dataのPDFだけを再帰走査し、missing/link/reparseを拒否、相対keyを`/`で固定します。hashとcategory一致はskip、変更は所有一致の同keyだけをETag保護で置換し、未所有をclaimしません。custom metadataを維持し、新規はif-none-matchです。`sha256`・`rag_uploader`・`rag_environment`・`category`を付け、内容一致だけでは他環境所有を取りません。
旧PDF用category mapの[割当契約](../docs/sample-documents.md#category-assignments)は正確な相対pathから日本語名へ対応、未指定はcatalog先頭ガバナンスです。旧map・原本PDFは現在のcheckoutに同梱していません。不正path/categoryはAzure前に停止し、HTTP header用URL encodeをindexer urlDecodeで戻します。categoryだけ変更/旧欠落も保護付き再uploadし、再処理費用が発生し得ます。
ETag欠落/競合は停止します。keyの大小/空白は保持し、caller dir/再実行でも安定です。Storage `/31`は両展開IP（または広い許可規則）が必要です。data plane伝播は最大6回の上限付き指数retry、認証/assertionは別分類で最大1回OIDC回復後fail-fastです。raw statusに署名URLがあり得るため保守的に扱いますが、前提失敗で競合上書きはしません。local不在remoteは削除せず、旧文書除去は別承認です。

<a id="search-pipeline-and-recovery"></a>
## Search pipelineと回復

`-IndexName`なしのconfigure-searchは保存索引を検証します。互換・非空page索引は**read-only再利用**で、Search PUT/indexer実行/role/app切替なしです。legacy Layoutはpage_number_endなし可ですが重複doc/pageは拒否します。CUはfinal embeddingの全件・失敗/error/warning0の成功に加え、**正確な環境/完了を示す`.azd/cu-pages/<index>.json`とfresh content/hash/metadata全走査**が必須です。単なるprocessed countや旧reportでは不十分で、再利用は新たな品質受入ではありません。
単独のconfigure-searchで保存索引なしの初回は、直接CLIの`-ProvisionPageContainer`等による承認が必要です。回復のUseProvisionedは自動適用しません。page依存・CU modelはこの単独操作専用で、以下の旧PDF設定を現行ルートConfigFileへ渡すと拒否されます。

```json
{
  "contentUnderstandingModelName": "<supported-model>",
  "contentUnderstandingModelDeploymentName": "<actual-deployment>",
  "ProvisionPageContainer": true
}
```

旧PDF経路ではmodel2項目の大文字別名をazd/resolvedへ保存しました。現行共有設定からCU modelは除去済みで、ルートは残存`CONTENT_*`を実効値へ取り込みません。単独CU操作では承認したmodel・配置・版と対応を別途確認し、追加modelを自動作成／置換しません。
旧resolvedのpermissionがtrueでも、現行ルートの取り込み許可にはなりません。旧PDF確定設定は明示移行が必要です。単独configure-searchの既存索引再利用は変更PDFを再索引せず、原本変更は承認candidateで別途扱い、空/非互換/不完全索引は自動修復せず停止します。
明示`configure-search.ps1 -EnvironmentName <name> -IndexName <new-name>`は物理ページ方式です。CU image descriptionは**2026-05-01-preview**、他Searchは2026-04-01。credentialはmemoryだけ、key/SAS/public Blobなしです。

- local PDFと原BlobをSHA256で照合し、準備・公開前後でETagを確認。原本は変更しない。
- pypdfでresource/geometry/rotationを保持し、別の非公開`cu-pages-<hash>` containerの`pages/`へoverwriteなしで配置。
- CUは指定description model・locationMetadata・内部50,000文字/overlap0。Semantic Chunkingなし、workにはordinalを保持しchunk embeddingなし。
- manifest全page、derived PDF endpoint1/1、一意ID、連続ordinalを要求。separator追加/Markdown/ALT/table欠落なく結合。不明/空/欠落は拒否。
- 原pageごと1つのtyped JSONを`assembled/`へ置き、原URL/filename/現local category/同じ原page始終を復元。原Blob category書換不要。
- 別JSON indexerがSearch MIで全文pageをembedding。追加operator model roleなし。token超過は切詰め/再分割せず失敗し、app契約/vectorizerは維持。
- Search資源は新規条件付き作成だけ。schedule/reset/delete/fallback/app切替なし。有効indexerの初回自動runに追加POSTを競争させず、fresh実行時刻と全coverage・0失敗/error/warningを確認。過去未解決失敗は0-item successで消さず、final全content/citationをmanifestへ照合。
- 完了reportはcontent-freeなpage hash等を保存。なければ受入未完了で、回答品質保証でもない。Actions resolved artifactはこのreportを含まず、fresh runner再利用は別途承認した証跡/回復なしに止まり得る。

<a id="cu-readiness-and-explicit-work-stage-resume"></a>
### CU準備確認と明示resume

page write/indexer前に、attached account・正確なdescription deployment/model/**version**・既存default mapping・`prebuilt-imageSearch`対応modelをkeyless GETします。Searchが明示model/deploymentを渡すためdefault空は許可し、新accountのGET defaultsが返す**400 InvalidRequest/inner DefaultsNotSetだけ**を空として扱います。他400/auth/不正/競合mappingは拒否します。設定根拠でありSearch MIの実行成功保証ではなく、default/model/role/quotaは変更しません。
chat共用なら正確な`CHAT_MODEL_VERSION`、別配置なら`CONTENT_UNDERSTANDING_MODEL_VERSION`を選択azdへ保存します。account scopeは固定subscription/RG/attached endpointから導きます。
`-ProbeCUReadiness`は単独configure-searchの**明示有料opt-in**です。現行deployはtrueを拒否します。単独操作では合成3-bar imageをrequest-local mappingで最大1回POSTし、最大2分poll、warningなしsummaryを要求します。原PDF/default install/foreign URL追従/失敗不明POST再送なしです。PDF資源検証/read-only preflightが先で、既定off。DeploymentIdNotFoundをvisibility raceと断定せず実配置/mapping/Search履歴を確認し、model置換/広範grantはしません。
`-ResumePageIngestion`は**既存の同環境/index**への追加有料incremental CUを明示許可します。新規provision switch/RawChunksと排他、resetなしで、受入後だけassembled JSONと未作成final embeddingを作り、app配置/切替しません。complete work pipeline・全derived PDFあり・final index/embedding/assembled未作成だけを対象とし、非公開ownership、原本/derived bytes・ETag・正確inventory・Search定義を検証します。
knowledge-store export等の想定外動作、masked/検証不能credential、running/reset/resyncは拒否し、既存PDF/定義/roleを上書きしません。過去失敗時の少数incremental成功・139 work行存在だけでは不十分で、新実行が全manifestをclean coverしなければmanual reviewで停止します。full再課金/reset・失敗履歴の特例受入は別承認です。
clean実行後も全page/ordinal/final content/citationを照合して環境reportを書きます。失敗資源は診断用保持し、元AutoGenerateNamesや別indexへのblind再実行をしません。workに独立section総数はないため、連続ordinalでも末尾省略なし・OCR/画像説明正確性・原PDF同値は保証できず、原本との品質reviewは必要です。

<a id="migrating-layout-to-content-understanding"></a>
### LayoutからCUへの移行

以下は対応model/実配置/版を確認して使う例です。共用の現行sample設定と無条件に同一ではありません。

```powershell
azd env set CONTENT_UNDERSTANDING_MODEL_NAME gpt-4.1-mini --environment '<environment>'
azd env set CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME '<existing-deployment>' --environment '<environment>'
azd env set CONTENT_UNDERSTANDING_MODEL_VERSION 2025-04-14 --environment '<environment>'
./.venv/Scripts/python.exe -m pip install -r scripts/search/requirements-pages.txt
pwsh -File scripts/configure-search.ps1 -EnvironmentName '<environment>' -IndexName pdf-rag-content-pages-v2 -ProvisionPageContainer
```

ProvisionPageContainerは新規非公開derived containerだけを作り、**そのcontainerだけ**へSearch Blob Data Reader/operator Blob Data Contributorを付けます。management作成権限が必要で、既存container/model roleは不変です。先に原本hashと全Search資源不存在を確認します。switchなしは承認済みaccessが前提です。
provision後・CU開始前の初upload停止なら同名indexでUseProvisionedを使えますが、ownership確認のみで再grant/既存PDF上書きなし、Search既存は停止です。回復承認前にcontainer非公開/marker/0 Blob・全candidate Search不存在を確認します。properties読取はwrite grant伝播の証拠ではありません。
明示provision containerのderived/assembled uploadは**403 AuthorizationPermissionMismatchだけ**最大6試行、遅延2/4/8/16/30秒、常にoverwrite=Falseです。per-request `retry_total/connect/read/status=0`でBlob SDKの隠れretryなし。Blob SDK12.31.0のStorageRetryPolicy.configure_retriesがこれをpipeline contextから消費し、client-wide policy/credentialは置換しません。
他auth・conflict/precondition・413/429/5xx・不明transportは即停止し、CU retry/resetなしです。通常SDKの**401 Bearer challenge/token取得/認証済再送**は1 upload内の認証交換として維持し、失敗の無差別replayとは区別します。継続denyはidentity/scope/伝播をreviewします。
初回失敗はresolved configとazd環境を保持し、元AutoGenerateNamesで別RGを作らないでください。初配置停止だけを理由にRG/原本を削除しません。全選択pageにanalysis/description/embedding料金がかかり、CUに20文書無料枠はありません。analysisは5分以内、画像説明はpreviewです。region/model/quota/MI/networkを確認し、scriptはmodel新設/quota増加しません。
whole-document CUは物理pageを保たなかった実記録があり、`-RawChunks`は不整列を拒否する診断専用で移行方式ではありません。原本との説明/table、検索、回答、PDF移動を確認してから切り替えます。**IndexNameだけではazd保存索引/appは変わりません。** 旧servingを保持し、受入後の切替を別承認します。[判断記録](../docs/content-understanding-decision-2026-11-06.md)を参照してください。
page全文はembedding token上限に従い、超過を黙って切らず失敗させます。generation入力が増え得るため429を解消する変更でもありません。失敗時は`<index>-page-work-pdf-indexer` / `<index>-page-json-indexer`履歴を確認し、課金段階を自動再実行しません。資源/限定roleは保持し、cleanupは別承認、tokenはfile/history/reportへ残しません。
[skillset API](https://learn.microsoft.com/rest/api/searchservice/skillsets/create-or-update?view=rest-searchservice-2026-04-01)・[CU](https://learn.microsoft.com/azure/search/cognitive-search-skill-content-understanding)・[embedding](https://learn.microsoft.com/azure/search/cognitive-search-skill-azure-openai-embedding)・[vectorizer](https://learn.microsoft.com/azure/search/vector-search-vectorizer-azure-open-ai)も参照してください。

<a id="validation-safe-no-installation-or-azure-writes"></a>
## 安全なローカル検証

`pwsh -File scripts/validate.ps1`はgenerated state除外のPS/JSON parse、必須file・config/env/ARM mapping、offline script、frontend test/build、backend pytest/Ruff lint/format、Bicep stdout compileを行います。Azure account不要、install/Azure writeなしですが、通常のignored build成果物は生成します。
依存/compilerは事前導入し、欠落は失敗です。compilerはAZD_BICEP_TOOL_PATH → PATH → 既存AZURE_CONFIG_DIR/bin・AZD_CONFIG_DIR/bin・HOME/.azure/bin・HOME/.azd/bin（exe有無）を探索し、実体へ直接--version/build --stdoutします。CLI bootstrap/download/autoinstall/global設定変更なしです。

- `-StaticOnly`：syntax/contractとpure offline、アプリ実行なし。
- `-ScriptsOnly`：script syntax/JSON/offlineに限定。
- `-SyntaxOnly`：read-only parserだけ。PS5.1からも可能でdot-source/認証なし。ScriptsOnlyと併用可。

offlineはSearch JSON、環境配列、CIDR/両31規則、所有/権限、live/ready image対保存状態、port、Python/compiler、安定key/hash/category/ETag、正確mapping/SKU、古いindexer、1回provision、aliasを検証します。外部processはdefault deny、CLIはsyntheticです。実deploy/upload/configure/teardownや成功Azure配置の証明ではありません。Search SKUはbasic/standard/standard2/standard3/storage_optimized_l1/storage_optimized_l2です。実施日と既知format残件は[検証結果](../docs/validation-results.md)を参照してください。

<a id="full-resource-group-teardown"></a>
## RG全体の削除

teardownは省略対象をazdから読み、明示値との不一致を拒否、human operator/正確group IDを確認し全資源を一覧化します。正確なsubscription/RG入力、High ConfirmImpactのShouldProcessを経て`az group delete --yes`です。**無関係な資源も全て削除**し、`-Confirm:$false`でもtyped確認は省略しません。
未所有はAllowUnmanagedResourceGroupと追加の完全削除phraseが必要ですが、別environment markerはswitchありでも拒否します。WhatIfはread-only inventoryのみでtyped prompt/変更なし、未所有gateは残ります。
[destroy.ps1](destroy.ps1)は[teardown.ps1](teardown.ps1)へbound parameter/WhatIf/Confirmをそのまま渡します。azd管理資源だけでなくRG全体が対象なのでazd downは使いません。local状態は保持し、soft delete/名前予約/purge/復旧は別reviewです。自動purge・state削除・無関係資源除外・provider解除は行いません。
