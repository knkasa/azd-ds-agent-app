# 運用・文書更新・障害対応

日本語 | [English・個別復旧手順と記録](operations.en.md)

この資料のAzure操作は、対象・費用・データ変更範囲を承認した運用者が実行する手順です。資料作成時の実行結果ではありません。
同じ環境のprovision・配置・転送・索引作成を並行実行しないでください。利用者画面から文書を追加・削除する機能はありません。

## 配置の再実行とアプリだけの更新

通常は[Actionsの保存済み設定による再実行](../.github/workflows/README.md#同じ環境への再実行)を使います。
元のartifactがない・期限切れの場合は停止し、対象を確認した別の復旧計画を作ります。新規自動生成設定で同じ環境を再実行したつもりにならないでください。
配置失敗はリソースを残します。復旧はロールバック・自動削除ではありません。

インフラ・権限・索引が準備済みでコードだけを更新する場合、承認済みのローカル環境から次を実行できます。

```powershell
. .\scripts\common.ps1
Invoke-AppDeploy -EnvironmentName '<existing-environment>' -Service all
```

`-Service frontend`または`backend`で片側だけを更新できます。ACRリモートビルド料金とビルド権限は必要です。
root provision、PDF転送、索引変更、モデル変更、配置全体の最終health helperは実行しません。RBACを追加する必要がある更新の代わりにはなりません。
資格情報変更は[Basic認証](basic-auth.md)の選択順・Secret整合に従います。

対象subscription・group・environment・serving imageを確認します。曖昧な所有・別ACRイメージ・複数revision traffic・不明なready revisionでは停止します。
保存済み`RAG_TARGET_*`を向け直したり、安全条件を通すために所有タグやイメージ名を消したりしないでください。
root provision前の配信中イメージ同期・個別設定更新は[英語の詳細復旧手順](operations.en.md)を参照してください。

## 文書更新とインデックス移行

通常の再配置は適合する保存済み索引を検査・再利用します。**PDF転送だけでは、その索引の本文を更新しません。**
文書・モデル・次元数・スキーマ変更は、新しい候補索引で検証してから明示的に切り替えます。

1. 文書の出所・利用権・機密性、対象Storageと索引、既存文書の扱い、費用を確認します。CLI/azd認証と実効データ権限・ネットワーク経路を用意します。
2. 同じPython 3.12環境へ[ページ処理依存](deployment.md#依存準備と認証)を導入し、接続先FoundryにCU対応モデル配置が存在することを確認します。
3. 選択したazd環境へモデル設定を保存し、PDFを転送します。失敗したら索引作成へ進みません。

```powershell
azd env set CONTENT_UNDERSTANDING_MODEL_NAME '<supported-description-model>' --environment 'poc'
azd env set CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME '<deployment-in-attached-Foundry-account>' --environment 'poc'
azd env set CONTENT_UNDERSTANDING_MODEL_VERSION '<exact-deployed-description-version>' --environment 'poc'
pwsh -NoProfile -File .\scripts\upload-documents.ps1 -EnvironmentName 'poc'
```

`poc`は例です。各コマンドの対象を同じ既存環境へ置換し、前段の終了コードと成功を確認してください。
モデル名は`configure-search.ps1`のCLIパラメーターではなく、azd設定から取得します。
共有チャット配置では、別指定がなければ正確な`CHAT_MODEL_VERSION`を使います。別の既存配置には`CONTENT_UNDERSTANDING_MODEL_VERSION`の明示が必要です。上の例ではどの場合も実版を指定します。
既定のローカル原本は[sample-data](../sample-data)です。安定した相対Blob keyで、フォルダー階層・大文字小文字・空白を維持します。
所有メタデータとSHA256が一致する未変更ファイルは省略し、変更にはETag、新規作成にはif-none-matchを使います。既存の非所有Blobや競合更新は上書きしません。

4. 既存Search資源と衝突しない新しい候補名で取り込みます。

```powershell
pwsh -NoProfile -File .\scripts\configure-search.ps1 `
    -EnvironmentName 'poc' `
    -IndexName '<new-candidate-index>' `
    -ProvisionPageContainer
```

`-ProvisionPageContainer`は、新しい非公開の派生ページ用コンテナと、そこでのSearch Reader・運用者Contributorの限定割り当てを許可します。
CU解析・画像説明・埋め込みは課金対象です。既存Search資源のreset・削除・自動切り替えは行いません。
要求既定期限60秒と索引完了待ち30分は、質問APIの単一期限とは別です。変更が必要なら`-RequestTimeoutSeconds`、`-IndexingTimeoutMinutes`で明示します。
失敗時は実行履歴・現在状態を確認し、既存資源を作り直すために安全検査を迂回しません。
コンテナだけ作成済みなら、所有・非公開設定を確認する`-UseProvisionedPageContainer`の限定復旧を別途承認できます。CU作業段階まで作成済みの場合は後述の専用復旧を使います。

5. indexerの成功履歴・失敗/警告0、全文・元URL/タイトル/カテゴリ/物理ページの全件一致を確認します。
6. 候補を指定した承認済み環境で、回答品質・引用・原PDFのHEAD/Range/画面表示を[受け入れ条件](validation-results.md#実環境で必要な確認)に沿って確認します。
7. 合格後に既存環境の`AZURE_SEARCH_INDEX_NAME`を候補へ明示変更し、バックエンドを配置します。旧索引・旧設定を戻せるよう保持します。

スクリプトの成功は回答品質合格ではありません。全件照合も原PDF解析の正確性・完全性を保証しません。
連続ordinalと安定した全件scanでも、CUが末尾の内部区間を省略していないと独立に証明できるわけではありません。原PDFとの品質照合は別に必要です。
物理ページ別PDF・CU作業索引・再構成JSON・最終全文埋め込みの役割は[構成資料](architecture.md#pdf取り込みとメタデータ)を参照してください。

### 暗黙の削除・再処理はしない

- ローカルで消したPDFはBlob・Searchから削除しません。遠隔にだけある文書も残ります。
- datasourceに削除検知ポリシーはなく、Blob soft deleteだけでは索引レコードを消しません。
- 定期indexer、監視、自動reset/checkpoint削除はありません。skill変更だけで未変更文書が再解析されるとは限りません。
- 既存索引を変換・削除せず、新規候補を使います。削除・全面再処理は対象key、参照先、費用、復旧を指定する別計画です。

リソースグループ全体の削除を、文書更新・削除の代わりに使わないでください。

### CU事前検査と限定復旧

ページ書込・indexer実行前に、Foundry account・正確な説明モデル配置/版・保存済みCU mapping・`prebuilt-imageSearch`の対応をkeyless GETで確認します。
defaultsなしは許容しますが、競合mapping・認証失敗・不正応答は停止します。GET defaultsの特定の`InvalidRequest` / `DefaultsNotSet`だけを空として扱い、他の400へ拡大しません。
モデル・defaults・権限・quotaを変更しません。読み取り成功はSearch IDでのCU実行成功の証拠ではありません。

`-ProbeCUReadiness`は別の明示的な課金許可です。小さな合成3棒画像を最大1回解析し、最大2分待ちます。既定無効、原PDF不使用、警告なしの生成summaryを要求します。
失敗・曖昧なPOSTを再送しません。`DeploymentIdNotFound`だけでmodel変更・広いgrant・defaults設定を決めず、実配置・mapping・履歴を調査します。

`-ResumePageIngestion`は、同じ選択環境・候補索引の既存CU作業段階へ明示的に課金再実行を許可する復旧です。
初回のprovision/reuse switchや`-RawChunks`と併用できません。完全な作業pipeline・全派生PDFが必要で、最終索引・埋め込み資源・assembled Blobがまだない場合だけに限定します。

```powershell
pwsh -NoProfile -File .\scripts\configure-search.ps1 `
    -EnvironmentName 'poc' -IndexName '<existing-work-stage-index>' `
    -ResumePageIngestion -ProbeCUReadiness
```

この例は小画像probeと1回のincremental CU実行の両方を許可します。必要がなければprobeだけ省略します。
元/派生bytes・ETag・全Blob inventory・非公開所有marker・Search定義を検査し、既存PDF・定義・roleは上書きしません。running/reset/resync・曖昧な資格情報等は停止します。
過去の失敗/警告がある場合、小さなincremental成功件数や全作業行の存在だけでは回復としません。新実行が全manifestを正常に覆わなければ手動レビューで停止します。
受け入れ後だけJSONと未作成の最終埋め込みpipelineを作り、全文・引用照合と環境に結び付くレポートを保存します。自動reset・全PDF再課金・アプリ切り替えはしません。

保存済みCU索引の通常再利用は、`.azd/cu-pages/<index>.json`、環境・直近完了実行・一意な全ページの本文hashと引用メタデータ一致を要求します。
レポートなし・古い形式・別環境・実行変更・内容不一致では停止します。Layout索引の旧形式再利用とは区別してください。
これはローカルの検証証拠で、確定配置JSONには含まれません。別端末・新runnerでは承認済みの安全な提供/復旧計画が必要です。証拠なしを自動再取り込みで代替しません。
Actionsは`ResumePageIngestion`・`UseProvisionedPageContainer`・`ProbeCUReadiness`の入力を公開しません。[詳細条件（英語）](../scripts/README.md#cu-readiness-and-explicit-work-stage-resume)を参照してください。

## サンプル文書とカテゴリ

取り込みカテゴリは[sample-data/category-map.json](../sample-data/category-map.json)で指定します。未指定はカタログ先頭のガバナンスです。
任意の語をカテゴリとして追加するのではなく、バックエンドの[カテゴリカタログ](../apps/backend/src/category_catalog.json)と整合させます。

| 原PDF | カテゴリ | 記録上の物理ページ数 |
| --- | --- | ---: |
| [AI事業者ガイドライン（第1.1版）本編.pdf](../sample-data/AI事業者ガイドライン（第1.1版）本編.pdf) | ガバナンス | 40 |
| [モデル就業規則について_厚生労働省.pdf](../sample-data/モデル就業規則について_厚生労働省.pdf) | 人事・労務 | 94 |
| [第一生命_ニュースリリース_AI-OCR基盤更改_20260428.pdf](../sample-data/第一生命_ニュースリリース_AI-OCR基盤更改_20260428.pdf) | システム | 2 |
| [第一生命_ニュースリリース_デジタルバディ導入_20260828.pdf](../sample-data/第一生命_ニュースリリース_デジタルバディ導入_20260828.pdf) | システム | 3 |

これは同梱文書の案内で、Azure上の現行内容を確認した結果ではありません。内容が変わればページ数・SHA256も再確認します。
質問例は回答の事前検証ではありません。金額・割合・固有名詞・主体・条件・図表の対応を原本と照合してください。
カテゴリは検索フィルターで、個人別のアクセス制御ではありません。

## ログとエラー診断

Azureでは既定のconsole JSONを既存Log Analyticsへ収集します。PortalのLogsで対象バックエンドと期間を選びます。

```kusto
ContainerAppConsoleLogs_CL
| extend event = parse_json(Log_s)
| where tostring(event.level) in ("ERROR", "WARNING")
| project TimeGenerated, ContainerAppName_s,
          operation=tostring(event.operation), stage=tostring(event.stage),
          error_code=tostring(event.error_code), request_id=tostring(event.request_id)
| order by TimeGenerated desc
```

同じworkspaceの他アプリを除外してください。ブラウザ報告`client_error_failed`は未信頼の申告で、同じ障害の重複もあります。サーバー失敗集計から分けます。
固定event・段階・code・request ID・上流status・例外型と安全な位置だけを使い、質問・回答・文書・生URL・Secret・例外本文・tracebackは記録しません。
成功した質問は`chat_completed`、HTTP応答は`request_completed`で追跡します。想定外の未処理例外は500 `internal_error`で、既存の失敗記録処理が`operation_failed`を出します。同じ要求のeventを別障害として重複集計しないでください。
SDKのpayloadログやGenAI tracingを有効にして補わないでください。詳細の安全な集計例は[バックエンド資料](../apps/backend/README.md#error-diagnostics)にあります。

ローカルは`LOCAL_DIAGNOSTICS_ENABLED=true`をバックエンドのプロセス環境へ設定して再起動すると、既定`.logs`に任意履歴を作ります。
JSONログは10 MiBで5世代のbackupを持ち、SQLiteは最大10,000件・30日保持です。削除後もSQLiteの物理ファイルがすぐ小さくなるとは限りません。

```powershell
.\.venv\Scripts\python.exe -m apps.backend.src.error_history --summary
.\.venv\Scripts\python.exe -m apps.backend.src.error_history --limit 20
```

ルートPython環境を使う例です。独自環境では同じ依存を持つPythonで実行してください。
履歴viewerは読み取りだけでAzure接続はありません。`--directory`、process `LOG_DIRECTORY`、明示した`--env-file`内の値、`.logs`の順で場所を決めます。
これはAPIのdotenv自動読込ではありません。カスタム保存先はOS権限を制限し、Git対象外にします。
同じ場所の別writerはロック検査でconsoleへ退避します。ローカル履歴はレプリカ・他端末の集中保存ではなく、クラウドの主診断先を置き換えません。

## 診断ダッシュボード

現行Actions配置は診断を有効化します。通常用とは異なるIDの`DIAGNOSTICS_AUTH`を準備し、フロントエンドの`/diagnostics`を直接開きます。通常画面からのリンクはありません。[認証設定](basic-auth.md)に従い、ブラウザのBasic認証キャッシュが干渉する場合は別プロファイルを使ってください。

- **概要・履歴**：対象バックエンドのLog Analyticsを読み、1・24・168・720時間で集計。エラー・活動表は最新200件、概要集計は期間全体です。手動更新と30秒の概要cacheがあります。
- **すべてのログ**：固定メタデータを200件ずつ表示します。APIの`until`を維持して`offset`を200ずつ進めます。上限10,000で、絞り込み時は新しいページングを開始します。任意KQLや生ログ本文を取得する機能ではありません。
- **レベル**：画面はDEBUGからCRITICALを選べますが、現行のアプリloggerはINFO固定です。`LOG_LEVEL=DEBUG`は読み込まれず、`request_validated`等のDEBUGは通常収集されません。
- **活動の意味**：`account_id=shared-app`は共有アプリ全体です。個人別の監査ではなく、サーバー応答完了もブラウザでの受信・表示の証拠ではありません。

別workerは画面訪問とは独立して通常60秒ごとに動き、初期化以降に取り込まれた失敗要求を20件ずつ既存チャットモデルで要約します。取込安定化に2分待ち、履歴の遡及要約は行いません。要求IDで重複排除し、関連付け済みのブラウザ報告と診断自身の障害を除きます。
モデルへ渡すのはevent・段階・code・例外型・status・分類・severityだけです。質問・回答・文書・request ID・利用者名・例外本文は渡しません。出力は日本語の**未確認の仮説**で、自動修復や確定診断ではありません。

非公開`diagnostics`コンテナの`state.json`にcursor・未完了batch・最新20要約ID、`summaries/`に要約を保存します。60秒のBlob leaseでレプリカ間を調整し、要約は30日後削除対象・既存soft deleteは7日です。`state.json`はこの削除対象外です。SQLiteの保持とは別の仕組みです。
要約失敗はbatchを保持して最大30分のbackoffで再試行します。1回に最大20件で、大量障害向けの仕組みではありません。保存済み要約の重複は抑止しますが、生成後・保存前に落ちるとモデル料金が重複する可能性があります。

有効化にはworkspaceとbackend名、診断用Secret、既存Storage・Foundry・モデルの設定が必要です。backend MIへworkspaceのLog Analytics Readerと診断containerのBlob Data Contributorを追加します。独自のローカル利用者にも対応する承認済み権限・Azure認証が必要です。
**最低1つのbackend replicaが稼働し、画面を開かなくても計算・ログ照会・Blob・モデル料金が発生し得ます。** `RAG_LLM_CONCURRENCY`はチャット処理の枠で、この独立workerを含む全モデル要求の上限ではありません。Storage firewallは別途到達経路を要します。
取得失敗は503 `diagnostics_unavailable`等で示し、ゼロ件と解釈しません。構成・Azure接続・認証を分けて確認し、診断のためにモデル要求や権限変更を無断で実行しないでください。

## 正常性と障害切り分け

`/health`は生存確認、バックエンド`/ready`は設定検査だけです。フロントエンドは`/ready`をproxyせず、`/api/ready`もありません。
最終配置検査は実イメージ・ready revision・ポート・SPA HTML/JSを検査し、モデル要求を送りません。

| 症状 | 調査対象 |
| --- | --- |
| Actions認証失敗 | 実OIDC issuer/subject/audience、許可ref、CLIとazdの別認証・更新。Storage再試行で隠さない |
| 対象・所有の不一致 | 停止し、subscription/group/environmentと確定設定を照合 |
| provision/RBAC失敗 | deployment operations、PIM・deny・policy・provider・容量・region |
| ACR build失敗 | Tasks/ARM/push権限。`AcrPull`だけでは不足 |
| Blob/Search拒否 | principal・scope・元container・firewall・Search system ID・Foundry grant・反映待ち |
| 画面401 | Basic認証。資格情報を本人が安全に確認 |
| 画面403/到達不能 | 実ingress・DNS・proxy/VPN・revision。接続元IPだけを原因と断定しない |
| API 502/503 | 内部FQDN、ready backend、8000、`BACKEND_ORIGIN`、TLS/SNI、設定・MI・安全なerror code |
| API 500 `internal_error` | 想定外の未処理例外。request IDで`operation_failed`と段階・例外型を照合し、すべてを上流障害と断定しない |
| 入力検査400/503 | 400は指定PII検出、503はLanguage設定・account grant・解析結果・到達性等。本文・検出値をログへ出さず、検査を無効化しない |
| 引用URL・ページ欠落 | allowlist、元URL・物理ページ、原Storage、preview設定・権限・到達性 |
| timeout/cancel | 単一期限・待機・quota。再質問は追加課金になり得る |

TLS issuerエラーは証明書チェーン/信頼の失敗で、バックエンド不調の証拠ではありません。
同じACAネットワーク・実フロントエンドCA bundleを使う承認済み診断で、FQDN・SNI・SAN・期限・中間証明書・rootを照合します。
ワークステーションの成功はコンテナの信頼を証明しません。無検証で取得した証明書を信頼したり、`proxy_ssl_verify off`にしたりしないでください。
承認を要するOpenSSL・個別Search操作の詳細は[英語の障害対応](operations.en.md#frontend-upstream-tls-issuer-errors)を参照してください。

## 費用と保持

Searchは継続課金資源です。CU・画像説明・埋め込み・推論・ACR build/storage・Blob・ACA・ログにも個別料金があります。
モデル容量は金額budgetではなく、min replicas 0・max replicas 2も推論費用上限ではありません。
Log Analyticsの保持・日次取込上限も即時の金額保証ではありません。価格・budget/alert・保管期間・更新頻度を公開前に決めてください。
モデル・費用・現環境の結果をこの文書で認定しません。[確認範囲](validation-results.md)と[公開前の条件](security.md)を参照してください。

## リソースグループ全体の削除

**選択したグループ内の全資源を削除します。無関係・手動追加・nested・hidden資源も対象で、所有タグはフィルターにも保護にもなりません。**
専用の使い捨てグループを使い、バックアップ・soft delete・参照先・名前再利用まで別途確認してください。
まず読み取りinventoryを依頼します。これはオフライン操作ではなくAzureへ接続します。

```powershell
pwsh -NoProfile -File .\scripts\teardown.ps1 `
    -EnvironmentName 'poc' `
    -ResourceGroupName '<exact-resource-group>' `
    -SubscriptionId '<subscription-id>' `
    -WhatIf
```

`-WhatIf`は変更・確認入力なしですが、対象・認証・所有検査を行います。非所有グループにはこの経路でも`-AllowUnmanagedResourceGroup`が必要です。
全体削除を別途承認した場合だけ、`-WhatIf`なしで同じ対象を実行します。
正確なsubscription GUIDと既存group名の手入力、高影響のShouldProcess確認が必要です。
非所有groupは明示switchと`DELETE ENTIRE RESOURCE GROUP <group-name>`も要求し、別environment所有タグは常に拒否します。`-Confirm:$false`でも手入力は省略できません。

[teardown.ps1](../scripts/teardown.ps1)が正規入口、[destroy.ps1](../scripts/destroy.ps1)は同じ確認を維持する別名です。
`azd down`ではありません。ローカルazd状態を削除せず、Foundry purgeも自動実行しません。
Blobの7日soft deleteはStorage account/group削除のbackup保証ではありません。成功しても全soft-deleted資源の完全消去・即時の名前再利用は保証しません。
