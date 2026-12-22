# バックエンドのソース構成

開発者・レビュー担当者向けに、現行Benefit Searchと保持するPDF RAGを分けて説明します。
共通runtimeはPython **3.12**、Microsoft Agent Framework core **1.26.0**です。固定依存の正本は[requirements.txt](../requirements.txt)です。

## 現行：Benefit Searchの会話・検索

| モジュール | 責務・境界 |
| --- | --- |
| [service_catalog.py](service_catalog.py) | 原本CSV全件の検証、camelCase 11列のSQLiteスナップショット取込、許可ラベル・検索・件数検証。接続は操作ごとに所有して閉じる |
| [service_mcp.py](service_mcp.py) | FastMCPの`search_services`・`list_categories`・`list_regions`・`list_tags`だけを公開。既存DBを読取専用で開き、モデル呼出・CSV再取込・任意SQLはしない |
| [service_agent.py](service_agent.py) | `Agent`・`AgentSession`・レビュー済みMCP stdio子プロセスを制御。完了した最終回答と今回最後の実検索結果だけを採用し、失敗・キャンセル時は会話を確定しない |
| [service_search.py](service_search.py) | `POST /api/service-search/chat`の入力・応答・切断監視と、保持する旧キーワードAPIの別契約 |
| [clients.py](clients.py)の`service_model_client` | 非同期`AIProjectClient.get_openai_client()`を`OpenAIChatClient`へ渡すkeylessモデル境界。provider保存とSDK再試行は無効 |
| [main.py](main.py)・[preview.py](preview.py) | HTTP起動時にCSVからSQLiteを置換。サービス専用プレビューはRAG・PDF・診断APIと診断タスクを無効化 |

SQLの`LIMIT`と`ServiceSearchResult`検証による**最大20行は厳密な返却上限**です。
一方、frameworkの`max_iterations=6`・`max_function_calls=12`は**バッチ処理後に判定するベストエフォートのしきい値**で、
関数呼出が逐次でも同一バッチ分の超過があり得ます。厳密なツール呼出数・課金上限ではありません。

会話はプロセスメモリーのみで、無操作30分・最大64会話・各30成功ターン、再起動で失効します。
DBスナップショットのファイル保存と会話履歴の永続化は別です。UUIDはデモ用継続権限で個人認証ではありません。
モデル設定・権限は必要ですが、サービスchatにSearch・Language・PDF設定やRAGのPII検査は適用しません。
起動・HTTP／検索の詳細は[開発ガイド](../../../docs/service-recommend-development.md)、検証範囲は[テスト資料](../tests/README.md)を参照してください。

## 保持するPDF RAG：Option 2

[main.py](main.py)の旧`POST /api/chat`は、[agent_workflow.py](agent_workflow.py)の**Option 2**を実行します。
Microsoft Agent Framework core **1.26.0**の実際の`Agent`を2つ、`WorkflowBuilder`のexecutorを3つ使い、Planner → 制御されたハイブリッド検索 → Writerの順に処理します。
要求と同じAnyIOイベントループで動き、専用ループやworkflow workerは作りません。Foundry管理Agentの設定・呼び出しは行いません。チャット用SDK client・資格情報はimport、生存確認、設定だけのreadinessで作成しません。

- Planner：元の質問・カテゴリから、`search_query`だけを持つ厳密な`search_plan` JSONを要求します。利用不能な完了テキストは元質問へfallbackします。未完了・欠落・非文字列・SDK失敗は、安全な502/503/504へ変換します。
- Search：検証済みカテゴリをexecutorのclosureに固定し、`build_query()` / `select_pages()`を実行します。Agentはカテゴリ・filter・設定・toolを変更できません。
- Writer：**元の質問と選択済み根拠だけ**を受け取り、Plannerの検索語を根拠にしません。`grounded_response()`の引用検証とPDF解決を維持します。通常はモデル2回、根拠なしではPlanner 1回・Writer 0回で、引用なしの日本語fallbackを返します。アプリ側の再試行は別です。

`ResponsesChatClient`は`BaseChatClient`を借用した`AsyncOpenAI` Responses SDKへ適合させます。[clients.py](clients.py)がkeyless資格情報・client・transportを所有し、Azure Projects 2.8.0 / OpenAI 3.31.0、`tools=[]`・`store=False`を維持します。adapterは借用clientを閉じません。
初期化は非同期lockで直列化し、途中の失敗・キャンセル・終了でもshieldしたcleanupを行います。frameworkのOpenTelemetryはimport時の`disable_instrumentation()`でプロセス全体を無効化し、[logging_config.py](logging_config.py)でもframework・SDKログを抑制します。
Plannerの検証上限・依存・制約・配置条件は[ワークフロー仕様](../README.md#option-2-planner--controlled-search--writer)を参照してください。reviewer段階や誤生成防止の保証ではありません。

[service.py](service.py)は非同期の`ChatService.chat()` / `ChatService.close()`を実装します。既定の受付は**プロセスあたり10件**で、段階待機・再試行待機も含みます。満杯なら受付待ち行列を作らず**429 `server_busy`**です。
`StageRunner`はPlanner/Writerで**同じモデル枠5件**を共有し、Searchには**独立した2件枠**を使います。段階枠は上流操作と応答消費まで保持し、backoff前に解放します。受付枠は要求全体で保持します。

単一のAnyIO `fail_after`で、初期化・認証・全段階待機と呼び出し・再試行・応答解析を**既定120秒、最大135秒**に収めます。各通信timeoutは120秒と残時間で制限し、Searchは短いtransport上限も維持します。
`RAG_MAX_RETRIES`の既定は上流操作ごとの追加2回で、Retry-Afterを尊重します。Project・OpenAI・MIの**SDK再試行は0回**です。ブラウザは**150秒**、Nginxは**180秒**です。
期限・ASGI切断で非同期HTTPと待機をキャンセルします。CLI認証はSDKの子プロセスが終わるまでworkerを放棄せず、10秒timeoutのためcleanupが最大10秒延び得ます。キャンセル可能なMIのHTTPとは異なります。

要求内の単一の進捗で`query_planning`・`search`・`grounded_generation`と各`_wait` / `_retry`、最後の`response_parsing`を追跡します。引用検証は独立stageではありません。失敗時もメタデータだけを記録し、例外本文はどのsinkにも出しません。枠待ち・期限切れ・上流throttlingは別codeです。
環境変数、切断・課金の限界、レプリカによる枠の増加は[並行処理の仕様](../README.md#bounded-parallel-processing)を参照してください。

[settings.py](settings.py)は`CITATION_ALLOWED_HOSTS`を、カンマ区切りの完全一致DNS名として読みます。既定は空で、Storage accountへのfallbackはありません。不正項目が1つでもあれば全リストを無効にしますが、readinessは妨げません。
[service.py](service.py)が不変の方針を[citations.py](citations.py)へ渡し、許可HTTPS hostのURLだけを残してSAS・query内資格情報を除去します。グローバル方針やURL取得は使いません。URLがnullでも文書名と有効offsetは残るため、ローカルでリンクが必要なら明示allowlistを設定します。[citation_hosts.py](citation_hosts.py)が共通のDNS検証を担います。

[retrieval.py](retrieval.py)はハイブリッド検索、任意のsemantic順位付け、構造化された根拠参照を扱います。設定・起動・安全条件・SDK契約は[バックエンド資料](../README.md)を参照してください。
旧Agentのannotation/tool解析とメタデータ再解決は削除済みです。[source_matching.py](source_matching.py)は共通field・Search IDヘルパー、[source_resolution.py](source_resolution.py)は上限付きSearch通信と固定accountのBlob URL検証を検索・PDF配信向けに保持します。
