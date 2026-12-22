# バックエンド `/api/chat` の503切り分け

コード経路の説明であり、実環境の例外原因を断定する資料ではありません。この手順を読むだけではAzure設定・配置は変わりません。

<a id="current-workflow-and-diagnostic-scope"></a>
## 現行処理と診断範囲

[agent_workflow.py](../apps/backend/src/agent_workflow.py)はAgent Framework core **1.26.0**を使う要求内Planner → 制御Search → Writerです。Foundry管理Agentではありません。Writerへ渡すのは元質問と選択済み根拠だけで、その後に引用・PDFを検証します。
通常はモデル2回、根拠なしではPlanner 1回・Writer 0回で日本語fallbackです。アプリ側再試行は別で、誤生成防止の保証ではありません。[アーキテクチャ](architecture.md)も参照してください。

<a id="every-authored-503-path"></a>
## 503になる経路

| 公開code | 発生箇所・条件 | 確認事項 |
| --- | --- | --- |
| `configuration_unavailable` | [Settings.require_chat](../apps/backend/src/settings.py)：Search設定、chat配置名、project endpoint、client ID UUIDの不足・不正、SDK console logging/GenAI tracingの有効化 | **失敗revision**の値を確認。Agent名は不使用。`/health`は200、`/ready`はローカル設定だけの確認 |
| `configuration_unavailable` | [ChatService._get_clients](../apps/backend/src/service.py)：資格情報・project・transport・OpenAI client構築の任意の`Exception` | `chat_failed`の`stage=client_initialization`、例外型、安全なmodule/行、上流status。構築中の404/403/timeoutもこの503だが、要求全体の期限切れは504 |
| `service_unavailable` | [translate_upstream_error](../apps/backend/src/errors.py)：`APIConnectionError`、`ClientAuthenticationError`、`ServiceRequestError`、`ServiceResponseError`、非timeoutの`httpx2.RequestError` | 該当段階のMI認証、DNS・network・TLS、Azure service health。例外型で接続と認証を区別 |
| `service_unavailable` | 上流401・403・503。過渡失敗は上限付き再試行後。既成`BackendError`は維持 | `upstream_status_code`とRBAC・deny・伝播・可用性 |
| `upstream_throttled` | Search/モデルの429が再試行後も継続、またはRetry-Afterが残時間に入らない | 共通RPM/TPM、semantic capacity、retry header。モデル5枠でもquota余裕は保証しない |

受付超過は503でなく**429 `server_busy`、`stage=admission`**です。受付待ち行列や上流statusはありません。既定はプロセスごとに受付10件（段階・再試行待機を含む）、Search 2枠、Planner/Writer共通5枠です。
枠待ち期限は**504 `queue_timeout`**、他の全体期限は**504 `request_timeout`**です。[並行処理仕様](../apps/backend/README.md#bounded-parallel-processing)を参照してください。

`APITimeoutError`・組込み`TimeoutError`・`httpx2.TimeoutException`・HTTP 408/504は接続失敗より先に判定して**504**にします。モデル呼び出し時の404など他status、未完了Responses、欠落/非文字列textは**502**です。client初期化だけは上記の例外変換が先行するため、stageを必ず確認します。

完了したPlanner textの不正JSON・非object・key過不足・非文字列/空query・ASCII制御文字U+0000〜U+001F/U+007F・trim後4,000文字超query・32,768文字超outputは元質問へfallbackします。未完了・欠落text・SDK例外は飲み込みません。Writer不正・無効引用IDは502で拒否します。
非同期Searchは`httpx2.HTTPStatusError`でstatusを保持し、401/403/503は503、429枯渇はthrottled 503、408/504枯渇は504、その他status・不正payloadは502です。
汎用HTTPException handlerは指定statusを返せますが、明示した`HTTPException(503)`のchat経路はありません。入力不正は422です。handler外へ漏れた想定外例外は現行mainで500 `internal_error`です。一方、ChatService内で変換された未知例外は502になり得ます。引用hostによるリンク除去は設定503の原因ではありません。

<a id="likely-causes-by-current-stage"></a>
## 段階別の確認

応答の`error.code`と生成`request_id`から始めます。revisionのhealthや所要時間だけでは原因を決められません。

1. **MI・project RBAC**：失敗revisionに付いたIDと`AZURE_CLIENT_ID`を照合します。値はprincipal/object IDでなく**client ID**です。空ならCLI専用資格情報ですが、本番imageにはCLI loginがありません。principal ID、project/model role、ABAC、deny、伝播を[role定義](../infra/modules/foundry/roles.bicep)で確認します。配置者の成功はbackend権限の証明ではありません。
2. **endpoint・実行設定**：`AZURE_AI_PROJECT_ENDPOINT`のHTTPS `/api/projects/<project>`、`CHAT_MODEL_DEPLOYMENT_NAME`、`AZURE_SEARCH_ENDPOINT`、`AZURE_SEARCH_INDEX_NAME`を実資源と比較します。`AZURE_AI_AGENT_NAME`は不使用です。構文が正しくても別tenant/projectなら失敗します。アプリ最新設定でなく該当revisionを確認します。
3. **quota・可用性**：容量、service health、既に有効なservice診断を時刻で照合します。同じ配置をPlanner/Writerで2回使います。初期化・認証・全処理・待機・再試行・解析を既定120秒で制限し、上流ごと追加2回、SDK retryは0です。課金probeを繰り返さないでください。
4. **モデル契約**：`query_planning` / `grounded_generation`でstrict JSON-schema Responses対応と配置の存在を確認します。呼び出し404は502です。管理Agentのlatest versionを変更しても、このアプリ内処理の修復にはなりません。
5. **Search・解析**：`search`ではbackendのSearch Index Data Reader、索引/vectorizer/semantic、データ、経路を確認します。直接Searchを呼ぶため、旧Foundry tool用grantだけでは不十分です。`response_parsing`は安全な失敗metadataと根拠契約を確認し、モデル生成URLを信用しません。引用検証は独立進捗ではありません。

<a id="historical-incident-context"></a>
## 過去の調査記録

旧調査はrevision `ca-backend-mtixhbmu6aace--0000001`、1,214 msの失敗、request ID `3d59554e-e64a-48f9-9e0d-f0ce3e153ea7`を対象にしました。診断追加前の`request_completed`には公開status・時間・routeしかなく、失われた例外やOption 2の失敗を特定できません。現行処理の配置証明でもありません。
Container Apps Log stream / 既存Log Analyticsでapp・revision・時刻・request IDを絞ります。service診断は事前有効時だけ利用でき、Activity Logは全推論/Search data planeを記録しません。アプリrequest IDはFoundryへ送らないため、上流と同一IDとはみなさず時刻・資源で照合します。

<a id="diagnostic-logging-and-rollout-boundary"></a>
## ログと配置境界

捕捉したchat失敗は、安全な応答の前に`chat_failed`を1件記録します。HTTP handlerでは重複させません。`request_completed`と同じrequest ID、stage、公開code/status、元の例外型、安全なmodule/行、取得可能な上流statusを持ちます。
前段は`category_validation`・`configuration_validation`・`admission`・`client_initialization`、実行中は`query_planning`・`search`・`grounded_generation`と各`_wait` / `_retry`、最後が`response_parsing`です。`chat_retry`は安全な試行/status/遅延、`chat_cancelled`はキャンセルを記録します。
**例外本文はconsole・Log Analytics・任意のlocal file・SQLiteのどこにも記録しません。** traceback、request/response本体、header、質問、回答、文書、filename、token、資格情報、raw URLも出しません。[logging_config.py](../apps/backend/src/logging_config.py)でframework/SDK/HTTP loggerを抑制し、import時の`disable_instrumentation()`でframework OpenTelemetryも無効化します。logger抑制だけでは不十分です。[診断履歴](../apps/backend/README.md#error-diagnostics)の保持・所有条件も守ります。

`ChatService.chat()` / `close()`とworkflowは同じAnyIO loopで動きます。adapterは所有済みAsyncOpenAI clientを借り、keyless・SDK pin・`tools=[]`・`store=False`を変えません。非同期lockで初期化を直列化し、途中rollback・終了はshieldしたcleanupを使います。必要cleanup後に段階・受付枠を返します。
全体budgetは既定120秒/最大135秒、通信は120秒と残時間以下、Searchには短い上限もあります。ブラウザ150秒・Nginx180秒です。期限/ASGI切断でHTTP・枠待ちをキャンセルしますが、CLI認証の子プロセス終了待ちでcleanupが最大10秒延び得ます。MI HTTPはキャンセル可能でSDK retryなしです。切断の伝播はplatform依存で、上流処理・課金停止は保証しません。

ログ追加だけなら新Azure資源・環境変数・再取り込みは不要ですが、backendのrebuild/配置は別途必要です。旧要求の例外は復元できず、未配置revisionにも新ログは現れません。広範なSDK traceを有効化せず、ログ権限・保持・共有metadataをreviewしてください。

過去のoffline検証：**2026-11-04**の同期Option 2は**469件成功**、**2026-11-06**の非同期rebaseは**1,158件成功**。各時点でRuff lint/format・依存整合性も成功し、後者は実framework cancellation中のCLI worker所有を含みます。実Azure/model・配置・当該例外の原因確定を意味しません。