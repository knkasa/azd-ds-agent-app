# 検証状況と受け入れ条件

日本語 | [English・日付付き検証記録](validation-results.en.md)

この資料は、現行実装の確認範囲と、実環境で追加確認が必要な事項を示します。
日付付き記録の成功・件数は特定のコード・モデル・索引・認証・経路に対する結果で、現在のcheckoutやAzure環境を認定しません。
実装・設定の検査、オフライン試験、実Azure試験を区別してください。

## 現行の確認範囲

| 対象 | 読み取れること | 読み取れないこと |
| --- | --- | --- |
| 実装・設定 | 必須の入力PII検査、アプリ内Planner/Search/Writer、物理ページ別CU、共有Basic認証、別認証の診断・定期要約、`chat_completed`・500 `internal_error` | Azure配置済みrevisionが同じコード・設定か |
| オフライン試験記録 | 模擬SDK/Fetch、検索・引用・PDF・キャンセル、設定・OIDC・artifact契約の検査 | 実モデル品質・クォータ・クラウドRBAC・到達性 |
| 統合前の実CU記録 | 別モデル/構成で物理ページ索引・元メタデータの検証に成功した記録 | 現行の共有CUモデル版が対応し、同じ結果になるか |
| 統合前の回答・ローカルPDF記録 | 実データの回答比較、ローカルCLI経路でのPDF HEAD/Range・desktop/mobile確認 | 現行Planner/Writer、ACA MI、認証付き公開proxyの受け入れ |

**確認した記録では、現行の入力ガードレール・Planner/Writerと共有CUモデル構成の配置成功・実Azureの一貫した受け入れは未確認です。**
取り込み・HTTP 200・引用検査の成功も、回答の正確性を証明しません。統合前の比較には数値・固有名詞・条件等の生成誤りが残っています。
モデルだけを原因と断定したり、別構成の成功を現行の成功に読み替えたりしません。
この資料の作成時にはAzureへのログイン・配置・取り込み・有料質問・削除を行っていません。
診断画面の実Azure認証・Log Analytics・Blob lease/保持・20件要約・最低1replicaの費用も未確認で、オフライン試験だけでは受け入れ済みとしません。現行workflowには`test`専用の配置先選択はありません。

## オフラインで行う確認

必要な依存・ツールを事前に用意し、[ローカル開発の検証](local-development.md#オフライン検証)を実行します。

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
node --test .\infra\tests\contracts.test.mjs
```

アプリ試験・型検査・ビルド、pytest/Ruff、スクリプト構文・設定・模擬認証/復旧、Bicepコンパイルと別のインフラ契約を確認します。
`-StaticOnly`等は範囲を縮めます。省略した試験・未導入ツール・失敗を記録し、全検証成功と呼ばないでください。
CI・試験の現在の実行結果は各runの出力で確認します。ここには過去件数を現在の合格件数として転記しません。
資料のリンク・anchor・コマンド構文・Mermaidの検査は、アプリ試験・Azure受け入れとは別の確認です。

2026-11-10のmain `d498866`統合後、アプリ試験・build・スクリプト・Bicep・インフラ契約は成功しましたが、既定検証全体は未完了です。main由来の[APIテスト](../apps/backend/tests/test_api.py#L526)の1ファイルがRuffの整形チェックで失敗します。実装・テストはこの文書作業では変更していません。[日付付き結果](validation-results.en.md#main-integration-review-2026-11-10-local-only)で成功範囲と残課題を確認してください。

## 実環境で必要な確認

対象subscription/group/environment、コードcommit、resolved artifactのrun ID/attempt、アプリimage/ready revision、実効設定・モデル名/版・索引を記録します。
Secret・token・Basic header・質問本文・文書本文を公開ログやartifactへ入れないでください。回答品質の証拠は承認されたデータ取扱い先に保管します。
有料操作・データ変更・検証用資源の作成には範囲と費用の承認が必要です。

### 配置と認証

- 既存OIDC issuer/subject/audienceと許可ref、配置・RBAC・build権限が実際に一致すること。
- 通常の手動Actionsで配置し、長時間のCLI/azd認証更新と、完了済みartifactから同じ対象への再実行が動くこと。
- 不正・欠落・期限切れartifactで別対象の新規作成へ進まないこと。
- CU再利用で、別管理のローカル検証レポート・環境/完了実行・全件hash/引用メタデータを照合すること。確定JSONだけの新runner再実行を成功と仮定しないこと。
- 実image・ポート・probe・ready revision、SPAと資産が正常であること。初期quickstartの200をアプリ成功にしないこと。
- 外部HTTPSと空のfrontend IP規則、共有Basic Secretが維持され、backendが内部、Blobが非公開/共有キー無効であること。
- 匿名・誤資格情報では画面/資産/API/PDF GET・HEAD・Rangeが401、完全一致`/health`だけが匿名200であること。

`/health`、設定のみの`/ready`、CLI成功、exec終了codeだけではデータプレーン・モデル利用を合格としません。

### 取り込みと検索

- 実際に配置された共有チャットモデルの版がCU画像説明に対応し、接続先account内の配置名・クォータが適合すること。
- CU事前検査・明示的な有料probe・限定resumeの条件と課金範囲を分けること。少数incremental成功だけで過去の失敗/警告回復を認定しないこと。
- 原PDFのSHA256/ETag、非公開派生container、限定2権限、両indexerの履歴・失敗/警告0を確認すること。
- 全物理ページが1レコードで、重複・欠落・跨ぎがなく、最終全文と元URL/title/category/pageが再構成結果に全件一致すること。
- 図表・画像説明の正確性と欠落を原本で確認すること。テキスト形式が増えただけで品質合格としないこと。
- 日本語のカテゴリ指定あり/なし、旧ID互換、ハイブリッド・セマンティックスコア閾値・文書/ページ選別が意図どおりであること。
- Search system IDによる埋め込み/vectorizerと、backend MIによる検索・モデル利用を、それぞれ実経路で確認すること。

### 回答と原PDF

- LanguageDetectionと明示言語PIIの実MI経路・account grant・完全結果を確認すること。承認済み合成データで400検出・503失敗時の検索/モデル未呼出を確認し、実識別番号やSecretは使わないこと。
- 現行Planner/Writerによる認証付き公開質問で、元の質問に回答し、引用・文書の同一性・物理ページが正しいこと。
- 数値/割合/単位、固有名詞、主体、条件、図表の対応を原本と照合すること。回答不能も正しく扱うこと。
- 原PDFのHEAD 200、Range 206と指定bytes、全体SHA256、no-store、desktop/mobileの非空表示・ページ移動を確認すること。
- ヒットページの順位・重複除去、原文カード、プレビューfallback、モーダル・keyboard/focus・overflowを確認すること。
- ローカルCLI・ACA内部呼び出し・公開Basic/Nginx/PDF経路を区別し、未確認経路を明示すること。

### 診断と管理者認証

- 通常用・診断用の別IDとSecretで相互の画面/APIを利用できず、共通資産だけ両方で取得できること。診断APIはbackendへの直接要求でも独立認証すること。
- workspace・backend名の実設定とMIのLog Analytics Reader、非公開`diagnostics` containerのContributor、Storage到達性を確認すること。
- 概要の期間集計・最新200件、ログ200件pagingの`until`維持・期間/level変更時の再開、障害時のゼロ件誤表示がないこと。
- 新規失敗の20件batch、取込待ち・重複排除・lease・要約保存・失敗再試行を承認済みデータで確認すること。モデル入力に本文・資格情報・request IDがなく、出力を未確認仮説として扱うこと。
- `account_id=shared-app`を個人監査と解釈せず、30日要約削除・7日soft delete・状態Blobの別保持と、最低1replica・照会・生成費用を確認すること。
- `chat_completed`が成功時だけ1回、未処理例外の500 `internal_error`と失敗eventが二重にならないこと。通常INFOではDEBUGが見えないことを障害と混同しないこと。

### 安定性と運用

- 受付・Search/モデル枠、再試行・単一期限・切断・キャンセルの枠解放と、想定worker/replica数でのquota・費用を確認すること。
- Log Analyticsに安全なevent/code/request IDが集まり、browser申告とserver失敗を分け、Secret・本文・例外本文が出ないこと。
- 資格情報変更/次回配置で認証保持・旧資格情報拒否、索引切り替え/旧索引へ戻す手順が確認できること。

キャンセルはAzureの処理・料金停止の保証ではありません。合格には試験条件・実測・残課題を併記します。

## 検証記録の保管

次は経緯・証拠を残す資料です。通常の配置・運用手順の代わりには使いません。

| 記録 | 参照目的 |
| --- | --- |
| [日付付き検証記録（英語）](validation-results.en.md) | 変更時点のオフライン試験、過去のAzure配置・復旧・制限。旧IP/VNet/native Agent等の記載を含む |
| [API/SDK検証記録（英語）](api-verification.md) | API参照・検査範囲、旧契約とサービス上の未確認前提 |
| [入力ガードレール仕様と限定した実Language記録（英語）](input-guardrail.md) | 検出対象・REST契約・privacy、旧非Planner画像での2026-11-06確認。現行一貫受け入れではない |
| [CU採用・統合前の比較記録](content-understanding-decision-2026-11-06.md) | 物理ページ方式を選んだ根拠、実CU・回答品質・ローカルPDFの限定した結果 |
| [サンプルPDF検証記録（英語）](sample-documents.md) | 取得文書の当時のbyte/page数・差し替え確認。現在の索引確認ではない |

過去記録は削除・全文翻訳せず、日付・対象・未確認事項を保持します。現在の構成は[構成仕様](architecture.md)、実操作は[運用](operations.md)に集約しています。
