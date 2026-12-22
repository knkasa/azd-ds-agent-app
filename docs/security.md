# セキュリティと公開条件

日本語 | [English・権限表](security.en.md)

現行構成は共有文書を扱うPoCです。共有Basic認証は維持しますが、個人認証・文書ACL・フロントエンド接続元IP制限はありません。
**資格情報を持つ人へ、回答本文・文書名・原PDFを公開してよいか、文書所有者が確認してください。**
資源に認証設定があることは、現在の環境での実効権限・到達性・セキュリティを検証した証拠ではありません。
現行のBenefit Search配置はSearch資源・接続・grantを作りません。以下のSearch／PDF経路は独立した旧RAG用途で、資源・権限の別途準備が必要です。既存Search・接続・grantも自動削除しません。

## ネットワークの境界

| 経路 | 実装上の制御 | 限界 |
| --- | --- | --- |
| ブラウザ → フロントエンド | 外部HTTPSと共有Basic認証。完全一致`/health`だけ匿名 | IP制限・個人認証・MFA・ロックアウト・分散レート制限なし |
| フロントエンド → バックエンド | 内部ACA ingress、NginxによるHTTPS証明書・Host/SNI検査 | 同じ環境の別ワークロードとの信頼境界。個人認証の代わりではない |
| 診断画面・API | 通常用と異なる共有ID。Nginxとbackendが診断用Basicを検証 | URL非掲載だけでは保護にならない。個人認証・個人監査ではない |
| バックエンド → Foundry/Search | ユーザー割り当てマネージドID、サービス認証 | 公開エンドポイント。Private Linkや文書ごとの権限制御ではない |
| バックエンド → Azure Language | 同じMIとFoundry accountのCognitive Services User、HTTPS root endpoint | 拒否する前に元の質問をLanguageへ送信。公開接続・保持・課金は別途確認 |
| 運用者/Search/バックエンド → Storage | 非公開Blob、Entra ID/RBAC、HTTPS/TLS、共有キー無効 | `identity`はネットワーク公開接続を許可。匿名アクセス許可とは異なる |
| アプリ → ACR | マネージドIDと`AcrPull`、admin account無効 | 運用者のビルド・push権限は別途必要 |

初期quickstartフロントエンドは内部限定です。未認証の仮イメージを利用者向けアプリとして公開しません。
Private Endpoint・VNet・DNSによる閉域化は別設計が必要です。単にSearch公開アクセスを止めたりSKUを変えたりしても動作する閉域構成にはなりません。
ローカルVite・直接APIは未認証のためループバックでのみ利用します。

Storageの`restricted`はfirewallと明示した運用送信元・承認済み経路を要求します。Searchのsystem IDによる信頼済みサービス例外はContainer Appsやhosted runnerへ自動適用されません。
`ALLOWED_FRONTEND_IP_CIDR`はStorage向け旧名です。画面のIP制限を設定する項目ではありません。
認証・到達性の問題を解消するために`/0`、匿名Blob、共有キー、TLS検証無効化を追加しないでください。

## サービス権限と運用権限

| principal | 範囲と役割 |
| --- | --- |
| バックエンドのuser-assigned MI | Foundry projectのAgent Consumer/Azure AI User、accountのCognitive Services User（Language）、元Blob containerのBlob Data Reader |
| 診断有効時のバックエンドMI | workspaceのLog Analytics Reader、非公開`diagnostics` containerのBlob Data Contributor。元PDFのReaderとは別scope |
| Foundry projectのsystem MI | 親accountのFoundry User |
| アプリの各MI | ACRの`AcrPull` |
| 配置principal | Foundry projectの利用権限、accountのCognitive Services User（Language）、元BlobへのContributor。事前のsubscription配置/RBAC・ACR build権限とは別 |

定義は[Foundry roles](../infra/modules/foundry/roles.bicep)、[Search roles](../infra/modules/ai-search/roles.bicep)、[Storage roles](../infra/modules/storage/roles.bicep)、[ACR roles](../infra/modules/container-registry/roles.bicep)を確認してください。
Search rolesは独立した旧utility用の定義で、ルートからは呼びません。現在のSQLite検索はバックエンドが直接実行します。過去のFoundry接続・権限やnative Agent動作を、現行の検索principalの証拠にしません。
既存の広い権限をこの文書で最小権限と認定したり、説明に合わせて自動削除したりはしません。見直しは影響範囲を確認する別作業です。
RBAC反映には時間がかかり、policy・deny・ネットワークによっても拒否され得ます。ARM配置成功だけでデータアクセスを合格にしません。

ローカルは`AZURE_CLIENT_ID`なしでAzure CLIのみ、Azure配置では指定client IDのマネージドIDを使います。client IDとprincipal object IDは異なります。
Actionsのサービスプリンシパル権限・OIDC信頼は[Actions資料](../.github/workflows/README.md)を確認してください。
Languageは既存Foundry accountを使います。別のローカルCLI利用者は自身のaccount grantが必要です。初回導入で権限がなければ、承認済みprovisionとRBAC反映を確認してください。アプリだけの配置はgrantを追加しません。

## 共有資格情報

共有IDとcost 12のbcryptハッシュはsecure BicepパラメーターからACA Secretへ渡し、Nginxが権限制限した一時ファイルを作ります。不正・不足で起動を止めます。
Secretはブラウザ変数・イメージ・JSON・確定設定artifact・azd設定に保存しません。[変更・引き継ぎ](basic-auth.md)に従ってください。
平文のCLI引数はshell履歴・プロセス一覧へ残り得ます。マスクされた本人入力と承認済みSecret管理を使います。
Nginxは通常APIへBasic Authorizationを転送しません。診断APIだけはbackendの独立検証のため転送します。
現行Actionsでは`DIAGNOSTICS_AUTH`も必須で、通常用とは異なるIDを使います。共通JS/CSS資産はどちらでも取得できますが、通常・診断APIは相互の資格情報では利用できません。

## 入力PII検査の範囲

必須のAzure Language検査は、現在の質問だけをワークフロー作成前に検査します。指定PIIを検出したら400、検査失敗・警告・不完全応答なら503で停止します。
元入力をマスクして継続したり、検査を無効化・閾値変更したりしません。低信頼の有効検出も拒否します。
氏名・連絡先・住所・法人専用ID・通常の日付・給与等は選択対象ではありません。すべてのPII・Secretを検出する保証はなく、誤検出もあります。
Plannerの検索語・索引文書・生成回答・引用情報・原PDFは検査しません。文書内の機密情報は回答へ現れ得ます。

言語判定とその言語を明示したPII解析の2回へ、同じ元質問を送ります。両方`loggingOptOut=true`ですが、ゼロ保持の保証ではありません。
ブラウザは拒否された質問もタブ内メモリに保持します。入力しない運用、共有文書の認可、データ所在地・保持、費用の確認は必要です。
2解析で合計15秒、要求全体の期限内です。拒否された質問も解析料金が発生し得ます。検査エラーは再試行しません。
包括的DLP・文書ACL・prompt injection検出・個人認証の代わりではありません。[構成仕様](architecture.md#必須の入力pii検査)と[正確な対象・REST仕様（英語）](input-guardrail.md)を参照してください。

## 文書と引用の信頼

文書・モデル出力は信頼済みHTMLや命令として扱いません。Writerへ渡した本文を事実の根拠としますが、プロンプト注入や誤生成がない保証ではありません。
モデルは検索条件・カテゴリ・任意ツールを変更できず、引用IDを検査します。画面は制限したMarkdownでraw HTML・画像・外部リンクを許可しません。

`CITATION_ALLOWED_HOSTS`は正確なDNSホスト名のallowlistです。URL形式・ワイルドカード・IPではありません。
空・不正・未一致の引用URLはnullになりますが、回答本文・文書タイトルは残ります。URLを隠すことは文書内容の秘匿ではありません。
SAS・資格情報を引用から除去し、URL検査だけではアクセス権を付与しません。
PDF APIは固定したStorageと索引メタデータを再検査して元PDFを配信します。任意URLプロキシやSAS発行ではありません。
カテゴリ・文書キー・検索ID・カードを隠すUIは、利用者ごとの文書アクセス制御ではありません。
異なる閲覧権限の文書を同じ共有索引へ入れる前に、個人認証・security trimming・原PDFの認可を設計してください。

## ログと保持

バックエンドはevent、時刻、request ID、固定route/operation/stage、code・status、例外型と安全な位置情報等を記録します。
質問・回答・文書本文・生URL・headers・Secret・上流例外本文・tracebackは診断sinkへ記録しません。
Agent FrameworkのテレメトリーとSDK/HTTPのpayloadログを抑制します。チェック対象のSDK console logging/GenAI tracingを有効化すると構成エラーになります。
ローカルファイルとSQLite履歴は任意で、Azureは既定のconsole JSONを既存Log Analyticsへ送る構成です。収集・保持の実績は配置後に確認します。
クライアント診断は固定したevent/operationとUUID等だけを送信し、ブラウザの例外本文・URL・stack・質問・文書IDを送りません。

診断有効時の`account_id=shared-app`は固定した共有アプリ識別子で、本人のIDやユーザー提供headerではありません。
診断workerは失敗メタデータを20件ごとに既存モデルへ送り、日本語の未確認仮説を生成します。モデル入力に質問・回答・文書・request ID・資格情報は含めません。
非公開`diagnostics` Blobへcursor・未完了batch・request ID付き要約を保存します。要約は30日後削除対象、soft deleteは7日、状態Blobは削除対象外です。診断用認証・Blob RBAC・保持・モデル費用も公開前に確認してください。
最低1backend replicaと独立workerの課金・再試行が加わり、チャットの受付枠だけでは全利用料金を制限できません。詳細は[診断運用](operations.md#診断ダッシュボード)を参照してください。

Nginxのアクセスログ無効化は認証情報露出を減らしますが、個別要求の診断を制限します。
画面の入力注意表示と、実際のログ・組織のデータ管理方針は公開前に整合を確認してください。注意表示だけから入力本文の保存を推測しないでください。
`store=False`でも、Foundry等の監査・不正利用監視・運用保持まで停止する保証ではありません。
Languageの`loggingOptOut=true`も全サービス保持を停止する保証ではありません。診断には検出値・入力・解析応答を出さず、`input_pii_guardrail`等の固定段階・code・request IDだけで調査します。
診断設定と収集の操作は[運用](operations.md#ログとエラー診断)を参照してください。

## 費用と公開前の条件

Search、ACR、Storage、CU、画像説明、埋め込み、推論、ログ等は個別に課金されます。レプリカ上限・受付枠・ログ取込上限は金額上限ではありません。
認証済み利用者は任意回線から有料要求を出せます。匿名利用者も認証を試み、`/health`へアクセスできます。キャンセルは課金停止の保証ではありません。

広い利用・機密文書への適用前に、次を別途判断・実装・確認してください。

1. Entra等の個人認証と適切なtoken検証。
2. 文書ACL/security trimmingと原PDFの利用者別認可。
3. 分散・利用者別レート制限、費用budget/alert、不正利用監視、信頼できるforwarded header処理。
4. 閉域化、過剰権限、データ所在地・保持、プロンプト注入、依存・イメージ更新方針。
5. 認証済み公開経路と実マネージドIDによる[受け入れ確認](validation-results.md#実環境で必要な確認)。

全リソースグループ削除では所有タグは保護になりません。[削除の範囲](operations.md#リソースグループ全体の削除)を確認し、文書メンテナンスと混同しないでください。
