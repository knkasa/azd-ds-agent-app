# 必須の入力PIIガードレール

この資料は保持するPDF RAGの`POST /api/chat`専用です。現行Benefit Searchの`POST /api/service-search/chat`へこの検査を適用したとは扱いません。

backendはlocal regexではなくAzure Languageの**prebuilt PII detector**で、**今回の質問だけ**を検査します。`PlannerWriterWorkflow`構築とPlanner/Search/Writer呼び出しより前に、選択した機密情報を含む入力を拒否します。
通過後は要求内Planner → 制御Search → Writerを実行し、カテゴリはbackendで固定、Writerは元質問と選択根拠だけを受け取ります。検出値を伏せて続行する方式ではなく、Planner query・索引文書・生成出力・source metadata・PDFは検査しません。既存`Microsoft.DefaultV2`配置設定は不変で、その指定だけでembedding content filteringを保証しません。
[backend](../apps/backend/README.md)・[安全性](security.md)・[ローカル開発](local-development.md)も参照してください。

<a id="explicit-detection-policy"></a>
## 明示した検出方針

正本は[input_guardrail.py](../apps/backend/src/input_guardrail.py)の`BLOCKED_PII_CATEGORIES`です。`All`/`Default`ではなく、明示したprebuilt categoryを選択します。

| 対象 | policyの例 |
| --- | --- |
| 個人の公的識別子 | `GovernmentIssuedId`・`NationalId`・`PassportNumber`・`DriversLicenseNumber`、国別の個人/税/医療/社会保険識別子 |
| 日本の個人識別子 | `JPMyNumberPersonal`・`JPPassportNumber`・`JPDriversLicenseNumber`・`JPResidenceCardNumber`・`JPResidentRegistrationNumber`・`JPSocialInsuranceNumber` |
| 金融識別子 | `BankAccountNumber`・`JPBankAccountNumber`等の国別口座、`CreditCardNumber`・`EUDebitCardNumber`・`ABARoutingNumber`・`InternationalBankingAccountNumber`（IBAN）・`SWIFTCode`・`SortCode`・`CVV` |
| 資格情報 | `Password`・`PIN`と以下のAzure/DB形式 |

資格情報形式は`AzureDocumentDBAuthKey`・`AzureIAASDatabaseConnectionAndSQLString`・`AzureIoTConnectionString`・`AzurePublishSettingPassword`・`AzureRedisCacheString`・`AzureSAS`・`AzureServiceBusString`・`AzureStorageAccountKey`・`AzureStorageAccountGeneric`・`SQLServerConnectionString`です。全secret形式の網羅ではありません。
**対象外**は氏名・電話・email・住所・組織名・`JPMyNumberCorporate`等の企業専用ID・通常日付/有効期限・売上/給与です。誤分類しない、対象を全て検出するという保証ではありません。`UKUniqueTaxpayerNumber`等の個人/企業兼用税IDや、公開SWIFT/routing codeも対象に含むため、公開値・所有者にかかわらず検出時は拒否します。

<a id="rest-contract-and-blocking-behavior"></a>
## REST契約と拒否動作

APIは**`2026-05-15-preview`固定**で、Password/PIN・汎用ID/口座categoryに対応します。[正確なpreview版のREST仕様](https://learn.microsoft.com/en-us/rest/api/language/analyze-text/analyze-text/analyze-text?view=rest-language-analyze-text-2026-05-15-preview)の`PiiCategory`・`PiiTaskParameters`・`ConfidenceScoreThreshold`を参照してください。API版や狭いpolicyへのfallbackはありません。
`/language/:analyze-text`へ同じ生の検証済み質問を`id=input`の1文書として、`modelVersion=latest`・`loggingOptOut=true`で順に2回送ります。

1. `LanguageDetection`：serviceで言語を判定します。`detectedLanguage.iso6391Name`は有効で`und`/`mul`以外、confidenceは有限0〜1必須です。local heuristicではありません。
2. `PiiEntityRecognition`：判定言語を**明示**し、`auto`/英語fallbackを使いません。`stringIndexType=UnicodeCodePoint`、固定category、`confidenceScoreThreshold.default=0`で、**confidence 0を含む全検出を拒否**します。無効化switch・閾値設定はありません。

**HTTP 200だけでは成功ではありません。** 両結果でkind一致、`errors=[]`、非空`modelVersion`、正確に1つの`id=input`、`warnings=[]`を要求します。PIIには`redactedText`と有効な`entities`配列が必要で、検出なし時はredactedTextと元質問全文が完全一致しなければ拒否します。欠落・不一致・切詰めで続行しません。
PIIの`detectedLanguage`は**任意**で、成功証明には使いません。必須言語根拠は別のLanguageDetection結果です。

| 結果 | backend動作 |
| --- | --- |
| 完全成功・検出なし | Planner → Search → 根拠があればWriter。根拠なしはPlanner 1回/Writer 0回・日本語fallback/引用なし。再試行は別 |
| 有効な検出あり | **400 `input_pii_detected`**。後続3段階なし |
| いずれかの解析/認証/network失敗、非200（429/redirect含む）、200でもerror/不完全/不正、warning（切詰め含む）、応答過大、検査共有timeout | **503 `input_guardrail_unavailable`**。後続なし |
| 全体期限切れ | **504**。枠待ちは通常`queue_timeout`、実行中は`request_timeout`。fail-openなし |

応答は安全なmessage/code/request IDだけで、質問・検出値/category・token・detector診断は返しません。質問全体を拒否し、redactedTextを代わりに送信しません。設定欠落/不正は別の503 `configuration_unavailable`です。

<a id="budgets-concurrency-and-identity"></a>
## 期限・並行上限・ID

- 既存async **httpx2**を再利用し、detector用package追加なし。workflowのcore **1.26.0**等のpinは別途必要です。redirect・environment proxy trustを無効、通常TLS検証有効。非200 bodyは読まず、成功応答は各1 MiBまででparseします。
- token取得・**両解析**・stream read・parse・各response closeで**合計15秒**、さらに要求残時間以下です。1呼出15秒ずつではありません。connectは最大5秒で各timeoutを縮め、枠待ちも全体`RAG_REQUEST_TIMEOUT_SECONDS`（既定120秒）を消費します。追加の15秒ではありません。
- 検査枠は`RAG_SEARCH_CONCURRENCY`（既定**2/process**）と同数ですが**Searchとは別semaphore**です。1枠が2解析全体を覆い、Planner前に解放します。受付10/model共通5なので、2 one-worker replicasなら受付20/検査4/Search4/model10です。分散quotaではありません。cancelで未検査入力を通さず、CLI子process終了待ちで最大10秒延び得ます。
- detector実失敗はnonretryable `BackendError`へ変換します。`RAG_MAX_RETRIES`はSearch/model用で、detector error retryはありません。
- Entra scopeは**`https://cognitiveservices.azure.com/.default`**。ACAはbackendユーザー割り当てMI、localはCLIだけで、取得tokenを両解析で共用します。key/SAS/client secret認証を追加しません。
- 完了検査は同じ質問への**別課金のLanguage解析2回**です。単一PII呼出よりround trip・latency・費用が増え、拒否入力にも課金し得ます。全体timeoutは増やしません。

<a id="configuration-and-deployment"></a>
## 設定と配置

`/ready`・`/api/chat`には**`AZURE_LANGUAGE_ENDPOINT`必須**です。public cloudの既存Foundry account custom-subdomain root `https://<foundry>.cognitiveservices.azure.com`を使い、project・`services.ai.azure.com`・OpenAI endpointではありません。任意末尾slash以外のport・userinfo・path・query・fragment・任意hostを許可せず、質問/tokenを送りません。
既存`AIServices` accountを使い、新account・detector ARM childは作りません。配線は[Foundry](../infra/modules/foundry/main.bicep) → [resources出力](../infra/resources.bicep) → [root azd出力](../infra/main.bicep)です。[backend module](../infra/modules/container-apps/backend.bicep)はprovision/app-only両方で同じendpointを導き、[azure.yaml](../azure.yaml)もそのmoduleを使います。
新配置JSON key・endpoint override・detector toggle・閾値parameterは不要/非対応です。localではprocessへ明示するかazd出力をmapします。[.env.example](../.env.example)は自動読込されません。[設定例](local-development.md)を参照してください。
[Foundry RBAC](../infra/modules/foundry/roles.bicep)はbackend MIと配置者に**account scopeのCognitive Services User**（`a97b65f3-24c7-4388-baec-2e87135dc908`）を付与します。project roleだけでは不十分です。別CLI principalは承認されたaccount grantに加え、model/project・Search権限が必要です。

**2026-11-06の言語契約修正**では、Japan Eastの既存backend MIにaccount grantがあり、**backend image rebuild/再配置だけ**を実施しました。RBAC・インフラ・frontend変更なし、endpoint配線・category・公開400/503も不変です。旧非Planner imageの記録で、結合workflowの実配置/受入ではありません。
初導入でgrantがなければ、承認provision・伝播と、guardrail/backend・error表示/frontendの配置が必要です。app-onlyはendpointを渡してもgrantしません。Option 2自体の追加資源不要という条件はLanguage前提を取り除きません。結合受入は別操作で、CU取り込み/移行gateも不変です。[配置](deployment.md)に従い、明示承認なしに実Azure・role・再索引・配置を実行しません。PII導入だけのための索引再作成/文書取り込みは不要です。
起動・`/health`はAzure設定不要、**`/ready`は設定だけ**です。Search/project/model/Languageを構文確認し、client・token・実detectorは呼びません。health確認は精度やdata plane権限の証明ではありません。

<a id="privacy-and-verification-limits"></a>
## privacyと検証の限界

backendは質問/検出値・raw解析をlog/echoせず、stage/code/request ID等の安全なmetadataだけを使います。入力は`input_pii_guardrail` / `_wait`、以後Planner/Search/Writerと`_wait` / `_retry`、最後`response_parsing`です。これは出力PII検査ではありません。detector error retryなし、framework OpenTelemetryも処理前に全体無効化します。
ただし両解析へ進めば**同じ生質問をLanguageへ2回送信**します。両方の`loggingOptOut=true`はservice logging opt-outで、audit/abuse監視/proxy/platformを含む全系のゼロ保持保証ではありません。raw解析はmemoryだけ、modelは`store=False`ですが、保持・residency・権限は独立reviewが必要です。
browser tabには**拒否した元質問も**clear/reset・page破棄まで残ります。backend loggingとは別です。索引文書・出力・metadata/PDFは範囲外なので機密本文が回答に出る可能性があります。文書ACL・prompt injection防御・包括DLPではありません。
[テスト](../apps/backend/tests/test_input_guardrail.py)はsynthetic入力・mock token/HTTPで契約・低confidence拒否・fail-closed・cleanup・順序を確認します。実認識精度・preview/region対応・実RBAC・本番securityは保証しません。REST固定でも`modelVersion=latest`は変わり得ます。実受入は別途承認した合成データだけで行い、本物のID/資格情報を使いません。

<a id="live-language-contract-evidence--2026-11-06"></a>
### Language実契約の記録（2026-11-06）

既存Japan East `AIServices`・API `2026-05-15-preview`での、**旧非Planner image**の記録です。結合guardrail/Planner/Search/Writerの実配置・品質受入ではありません。

- 元の日本語guideline質問で`language=auto`を使うと、**HTTP 200でも**`InvalidArgument` / `UnsupportedLanguageCode`と空`documents`で失敗を再現しました。
- 明示`ja`・`en`では`id/redactedText/entities/warnings`を持って成功しましたが、**`detectedLanguage`はありませんでした**。別LanguageDetectionとPII metadata任意化の根拠で、地域可用性/精度保証ではありません。
- 承認したbackend-only更新後、元質問は**200・source 5件**、合成test-card質問は配置MIで**400 `input_pii_detected`**でした。それ以前には検査通過後の回答が502になった観測もあり、当該guardrail障害回復は上流可用性保証ではありません。

残すのはこの要約だけで、生入力/応答/token/資格情報を資料やartifactへ保存しません。限定的な実観測であり包括的な検出/security認証ではなく、HTTP 200や設定だけのreadinessで実成功と判断しません。
