# システム構成と実装仕様

日本語 | [English・詳細実装記録](architecture.en.md)

以下のPDF／Search分析は保持している旧RAG経路の説明です。現行Benefit SearchはCSV→SQLite→MCPで検索し、ルート配置はSearch資源・接続・grantを作りません。旧utility用のSearchは別途準備し、既存資源も自動削除しません。[現行契約](service-recommend-development.md)を参照してください。

登録PDFの検索結果を根拠として、質問ごとに回答するRAGアプリケーションです。
質問・回答履歴はブラウザのタブ内メモリだけにあり、次の質問へ送信しません。会話DBやFoundry管理Agentを実行経路に使いません。
全体の質問応答・取り込み図は[READMEのシステム構成](../README.md#システム構成)を参照してください。

## アプリとAzure資源

| 領域 | 構成 |
| --- | --- |
| フロントエンド | React・TypeScript、Viteによる開発、NginxによるAzure配信、PDF.jsによる原PDF表示 |
| バックエンド | Python 3.12・FastAPI。Azure Languageの必須入力検査、Microsoft Agent Frameworkのアプリ内Planner・WriterとFoundry Responses API |
| 検索 | Azure AI Search。ハイブリッド検索と既定で有効なセマンティックランキング |
| 取り込み | 非公開Blob、物理ページ別PDF、Content Understanding、画像説明、ページ全文の埋め込み |
| 配置 | Bicep、PowerShell、GitHub Actions、ACRリモートビルド、Azure Container Apps |
| 監視 | 安全なJSONログ・Log Analytics、別認証の診断画面とBlob保存・定期AI要約。ローカルファイル・SQLite履歴は任意 |

現行ルートBicepはFoundryアカウント・プロジェクト、チャットと埋め込み配置、Storage、ACR、Log Analytics、1つのContainer Apps環境とフロント・バックエンドを定義します。Searchモジュールは独立した旧用途として保持します。
チャット配置をCU説明と共有できるかは、実際のモデル版の対応確認が必要です。取り込みで別モデルを自動作成しません。
依存の固定版は[バックエンド依存](../apps/backend/requirements.txt)、[フロントエンド依存](../apps/frontend/package.json)、[ワークフロー](../.github/workflows/deploy-rag.yml)が管理します。
資源とIDの詳細は[インフラREADME（英語）](../infra/README.md)、公開範囲とRBACは[セキュリティ](security.md)を参照してください。

## 必須の入力PII検査

[service.py](../apps/backend/src/service.py)は受付・クライアント初期化後、ワークフロー作成前に[input_guardrail.py](../apps/backend/src/input_guardrail.py)の検査を実行します。
Azure Languageのprebuilt LanguageDetectionで言語を取得し、その言語を明示したPII解析へ同じ元の質問を送ります。APIは両方`2026-05-15-preview`、`loggingOptOut=true`です。
PIIの`auto`・英語・別API版へのフォールバックはありません。HTTP 200だけでなく、文書・errors/warnings・本文等の完全性を検査します。

- 対象は明示した個人識別番号・金融識別子・Password/PIN・対応Azure資格情報形式です。氏名・電話・email・住所・法人専用ID・通常の日付・給与額等は選択対象ではありません。
- 有効な検出は信頼度が低くても400 `input_pii_detected`で拒否します。マスクした質問で継続しません。
- 検査失敗・不完全結果・警告・検査timeoutは503 `input_guardrail_unavailable`で停止します。全要求期限が先に切れれば504です。実検査エラーは再試行しません。
- 無効化switch・検出閾値設定はありません。どちらの拒否経路もPlanner・Search・Writerを呼びません。
- トークン取得・2解析・読込・解析・応答closeは合計15秒以内で、要求の残り期限にも制限されます。解析ごとの15秒ではありません。
- Searchとは別の枠を`RAG_SEARCH_CONCURRENCY`と同じ数（既定2）持ち、2解析で1枠を使います。

必須の`AZURE_LANGUAGE_ENDPOINT`とFoundry accountのCognitive Services User権限を使います。新しいLanguage accountや配置設定キーは追加しません。
検査は現在の入力だけです。Plannerの検索語・索引本文・回答・引用情報・原PDFを検査せず、包括的DLP・文書ACL・プロンプト注入対策ではありません。
誤検出・検出漏れ、元質問のLanguage送信・タブ内保持・サービス保持・2解析分の料金を考慮してください。[セキュリティ](security.md#入力pii検査の範囲)と[詳細仕様（英語）](input-guardrail.md)を参照してください。

## 質問応答の制御

[agent_workflow.py](../apps/backend/src/agent_workflow.py)は、質問ごとに2つのAgentと3段階のワークフローを作成します。

1. Plannerは元の質問と検証済みカテゴリを受け取り、`search_query`だけのJSONを返します。カテゴリ・フィルター・検索設定・ツールを選べません。
2. Search段階はバックエンドが直接実行します。元のカテゴリを固定したまま、Plannerの検索語で検索・ページ選別します。
3. Writerは元の質問と選別済み根拠だけを受け取り、構造化した回答を生成します。Plannerの書き換え文を事実の根拠にしません。

不正JSON、余分なキー、空・不正・長すぎる検索語など、利用不能なPlanner本文は元の質問へフォールバックします。
SDK例外、未完了応答、本文欠落はこのフォールバックではなく上流エラーとして扱います。
通常はPlannerとWriterのモデル呼び出しが各1回です。検索根拠がなければWriterは呼ばず、日本語の回答不能案内と空の引用元を返します。再試行は別に発生し得ます。
Web検索や外部ツールは使用しません。両モデル要求は会話履歴を送らず`store=False`です。サービスの監査・不正利用監視保持まで無効になる保証ではありません。
引用検査を通っても内容の正確性は保証しません。

## ハイブリッド検索とページ選別

[retrieval.py](../apps/backend/src/retrieval.py)と[Settings](../apps/backend/src/settings.py)が検索条件・選別を制御します。

- 検索対象は`content,title`。キーワードと`content_vector`のtext vector queryを併用し、Searchのvectorizerで検索語を埋め込みます。
- カテゴリ指定時は日本語値と対応する旧IDを含むフィルターを使い、vector検索は`preFilter`です。指定なしではカテゴリ条件を送りません。カテゴリはACLではありません。
- vector側`k=50`、取得候補は最大50件です。候補窓外の全ページを選別する処理ではありません。
- セマンティック有効時は有限スコアと有効ページ番号を要求し、既定2.0以上を採用します。2.0ちょうどを含みます。
- 文書の同一性は正規化URLまたは`parent_id`で決め、タイトルだけでは結合しません。チャンクIDと同じ文書・ページの重複を除きます。
- 文書評価は代表ページの最大スコアで、スコア合計ではありません。安定した順位・ページ・ID条件で並べ、既定3文書・各5ページを選びます。
- Writerへ渡す内容には上限があり、常に元PDFの全文やページ全文を送るとは限りません。

| 実行時設定 | 既定値 |
| --- | --- |
| `SEARCH_QUERY_MODE` | `hybrid`のみ |
| `SEMANTIC_RANKER_ENABLED` | `true` |
| `SEARCH_SEMANTIC_CONFIGURATION` | `default-semantic` |
| `SEMANTIC_SCORE_THRESHOLD` | `2.0` |
| `MAX_RETRIEVED_DOCUMENTS` | `3` |
| `MAX_PAGES_PER_DOCUMENT` | `5` |

セマンティック無効時もハイブリッド検索は維持し、通常Searchスコアで順位付けします。尺度が異なるため、セマンティックの2.0閾値と比較しません。
画面のヒットページ表示にもスコア条件があるため、設定変更時はPDFのページ一覧を確認してください。

## PDF取り込みとメタデータ

運用者が明示的に取り込みます。質問APIや画面にはPDFアップロード・削除機能を追加していません。
**Semantic Chunkingは採用していません。** 検索のセマンティックランキングとは別です。

1. 原PDFをBlobへ認証付きで保存します。ローカル原本とのSHA256一致とETagを確認します。
2. `pypdf`で物理ページPDFを生成し、別の非公開・所有確認付きコンテナの`pages/`へ保存します。原本は変更しません。
3. `ContentUnderstandingSkill`で本文・表・画像説明を解析します。固定長内部区間は最大50,000文字、重複0です。内部区間は最終検索単位ではありません。
4. ページ端点と`ordinalPosition`、欠落・重複を検査し、区間を順番に連結します。区間の間に新しい文字を挿入しません。
5. 元URL、ファイル名、カテゴリ、物理ページ番号を型付きJSONへ復元し、`assembled/`へ保存します。
6. 別のJSON indexerがSearch IDでページ全文を埋め込み、最終1文書・1物理ページ・1レコードを作ります。全件の本文・引用メタデータを読み戻して照合します。

画像説明は取り込み時の生成テキストです。質問時に図や画像そのものをモデルへ渡す処理ではありません。説明の誤り・省略は原PDFで確認します。
CUはSearchの`2026-05-01-preview`を明示使用し、一般のSearch呼び出しの既定`2026-04-01`とは区別します。
Foundryのkeyless billing attachmentはMicrosoft管理のスキルへの課金接続で、バックエンド独自解析APIではありません。
最終埋め込みと検索時vectorizerは整合したモデル・配置・次元数を使います。

| 最終索引フィールド | 意味 |
| --- | --- |
| `chunk_id`、`parent_id` | ページキーと文書同一性 |
| `content` | ページに再構成した検索本文・生成説明 |
| `title`、`url` | 元PDFのファイル名・元Blob URL。派生ページやJSONではない |
| `page_number` | 元PDFの物理ページ |
| `page_number_end` | 同じ物理ページ。取り込み検査用で、画面のページ範囲機能ではない |
| `category` | 運用者が割り当てたカテゴリ |
| `content_vector` | 検索ベクトル。応答へ取り出さない |

CU作業索引と最終埋め込み索引は役割が異なります。候補索引の新規作成は既存名を拒否し、reset・削除・自動配信切り替えを行いません。既存作業段階からの復旧は限定した明示モードだけです。
適合する保存済み索引は検査して再利用し、変更PDFの自動再取り込みはしません。CU索引は環境・完了実行に一致するローカル検証レポートと全ページの本文hash・メタデータ一致も必要です。
初回・復旧前に説明モデルの実版・CU対応を読み取り検査します。有料の小画像probeは別の明示許可です。実際の更新・復旧・切り替えは[運用資料](operations.md#文書更新とインデックス移行)に従います。

## 引用とPDF表示

Writerは許可された根拠IDを持つ構造化出力を返します。サーバーが引用を作り、不正・範囲外の参照は拒否します。
画面は本文の引用番号・引用リンクを隠し、元文書単位のカードにまとめます。本文は制限したMarkdownで、raw HTML・画像・外部リンクは表示しません。
文書キーは表示用で、文書取得権限ではありません。文字オフセットからページを推測しません。

引用URLは`CITATION_ALLOWED_HOSTS`の正確なホスト一致を要求し、SAS等を除去します。不正値が1つでもあればallowlist全体を空にします。
PDF APIは索引情報を再検査し、固定した元Storageから原PDFを配信します。署名URLを作ったり任意の引用URLへ接続したりしません。
画面とプレビューは有限スコア2以上の確認済みヒットページを同じ順位で示します。該当ページがなければ利用可能な文書プレビュー情報を使い、ページを捏造しません。
プレビュー有効化・Storage権限・ネットワーク条件は[ローカル設定](local-development.md)と[セキュリティ](security.md)を参照してください。

## 非同期処理とエラー

処理は同じAnyIOイベントループ上で非同期実行します。Agent用の私設ループ・別ワーカーは作りません。

| 実行時設定 | 既定の制御 |
| --- | --- |
| `RAG_MAX_REQUESTS` | プロセスあたり受付10件。待機・再試行中を含む。満杯なら即429 |
| `RAG_SEARCH_CONCURRENCY` | Search同時実行2件 |
| `RAG_LLM_CONCURRENCY` | PlannerとWriterが共有するモデル同時実行5件 |
| `RAG_REQUEST_TIMEOUT_SECONDS` | 受付後の全処理120秒。設定上限135秒 |
| `RAG_MAX_RETRIES` | 上流操作ごとに追加2回。SDKの重複再試行なし |

単一期限は認証初期化・入力検査・段階待ち・検索・モデル・再試行・解析を含みます。段階ごとに期限をリセットしません。
再試行待ちではSearch/モデル枠を放し、受付枠は保持します。恒久認証エラー・不正出力は再試行しません。
切断・期限により非同期処理をキャンセルします。ローカルCLI認証は子プロセス終了を待ち、最大10秒の後処理が追加され得ます。
ブラウザは150秒、Nginxは180秒です。既にAzureが受け付けた生成や料金の停止、プロキシの切断伝播は保証しません。
制限はプロセス単位で、レプリカ・workerで増えます。分散クォータやRPM/TPM制限回避ではありません。

APIは`GET /health`、`GET /ready`、`GET /api/categories`、`POST /api/chat`とPDF・クライアント診断経路を持ちます。
診断有効時は別認証の`GET /api/diagnostics`も使います。想定外の未処理例外は500 `internal_error`、正常完了は`chat_completed`で記録します。失敗記録は既存経路へ集約し、`operation_failed`を重ねて追加しません。
質問は最大4,000文字、画面側はUTF-16単位、Nginxのbody上限は16 KiBです。制限の尺度は同一ではありません。
エラーは安全なcodeとrequest IDを返し、上流例外本文や入力値を返しません。詳細code・段階・ログは[バックエンドREADME（英語）](../apps/backend/README.md)と[運用](operations.md)を参照してください。

## 管理者診断の別経路

現行Actionsは診断を有効化し、通常アプリと異なる共有IDを要求します。フロントの`/diagnostics`とbackendの`/api/diagnostics`はそれぞれ認証し、共通の静的資産だけは両資格情報を受け付けます。通常画面からのリンクはありません。
APIは固定期間と許可済みメタデータだけをLog Analyticsから返します。ログ一覧は200件単位、概要は30秒cacheです。`account_id=shared-app`は共有アプリの識別子で個人IDではありません。
独立workerが新しい失敗要求20件ずつを既存チャットモデルで要約し、非公開`diagnostics` Blobにcursor・未完了batch・要約を保持します。チャットの履歴保存ではなく、RAGの受付枠・モデル枠とは別経路です。
有効化時はworkspace/containerの追加RBACと最低1backend replicaを使います。閲覧なしでも処理・料金が発生し得るため、[運用・保持・失敗時の扱い](operations.md#診断ダッシュボード)と[認証境界](basic-auth.md)を確認してください。
ローカルは既定無効です。ローカルログ・SQLite履歴と、このAzure接続を要する機能は別です。loggerは現状INFO固定で、`LOG_LEVEL=DEBUG`による切替は実装されていません。

## コンテナと確認範囲

Azureでは外部フロントエンドがHTTPS・共有Basic認証、バックエンドは内部ingressです。Nginxは内部名をブラウザへ渡さず、Host/SNIと証明書を確認してHTTPS接続します。
内部ingressはSearch・FoundryのPrivate Endpointではありません。サービス側には認証付き公開エンドポイントが残ります。
初期quickstartは80 `/`、実バックエンドは8000 `/health`、実フロントエンドは8080 `/health`で、イメージ・ポート・プローブをまとめて更新します。
全体の配置順とイメージ復元は[配置資料](deployment.md)を参照してください。
実装契約・ローカル試験と実Azure受け入れは別です。[検証状況](validation-results.md)で現行構成の未確認事項を確認してください。
