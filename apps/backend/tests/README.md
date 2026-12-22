# バックエンドのテスト

開発者・レビュー担当者向けの試験範囲です。Python **3.12**、Microsoft Agent Framework core **1.26.0**が現行runtimeです。
[開発依存](../requirements-dev.txt)と[バックエンド資料](../README.md)を参照してください。

## 現行：Benefit Search

- [test_service_sqlite.py](test_service_sqlite.py)：正確な11列とJSON TEXT、24行の原本、CSV全件検証・起動時置換・ロールバック、読取専用接続、操作ごとの接続終了とworker利用を確認します。
	カテゴリ／地域OR・タグAND、NFKC＋casefold、リテラル検索、価格／ポイント境界、NULLと0、4種の並び順、総件数と厳密な最大20行・`truncated`整合性を対象とします。
- [test_service_mcp.py](test_service_mcp.py)：4ツールとDB由来の引数説明・許可値、型付き構造化結果、不正引数の拒否、既存DBの読取専用利用を確認します。
	実ローカルstdio子プロセスによる試験を含み、引数・例外本文をstderr／ログへ漏らさず、固定診断へ変換することも検証します。モデルは呼びません。
- [test_service_agent.py](test_service_agent.py)：実frameworkのループとローカルSQLite MCP stdioを使い、`call_id`で照合した最後の検索、検索なし／一覧だけのnull更新、0件・不正最終検索を検査します。
	実`OpenAIChatClient`／SDKと模擬provider応答で、完了・未完了・拒否・ラップされた上流エラーを確認します。
	会話分離・失敗時rollback・期限／受付制限、接続初期化中や繰返しキャンセル時の子プロセス／client終了と枠保持、cleanup失敗時のキャンセル優先も対象です。
- [test_service_chat.py](test_service_chat.py)：`message`／UUID入力、正確な成功応答、camelCase 11項目、null／0件更新、失敗envelope、request ID・no-store、プレビューのルート境界を確認します。
- [test_service_search.py](test_service_search.py)：旧全件／キーワードAPIの互換契約とCSV・起動・設定異常を保持します。旧タグOR・上限なしの結果を現行MCPの契約と混同しません。

### 現在の確認状態

Agent／HTTP・SQLite／MCP等の対象ローカル試験は確認済みです。統合後バックエンド全件の最終再実行は未完了で、全件成功とは報告しません。
Azure CLI認証による課金モデル呼出、現行Dockerコンテナー起動、現行構成のAzure配置は未実施です。
実framework／stdioの試験でも上流モデル応答は模擬しており、実モデル追従・RBAC・クォータ・配置の受け入れ証拠ではありません。

## 保持するPDF RAGと共通基盤

- [test_api.py](test_api.py)：health/readiness、入力検証、非同期SDK、request ID、受付429、汎用エラー、未完了status、同時実行上限、安全なログ、引用host未設定時のreadinessとアプリ別のリンク方針。
- [test_agent_workflow.py](test_agent_workflow.py)：[実ワークフロー](../src/agent_workflow.py)のAgent Framework core **1.26.0**と3つのexecutorを使い、Azure SDK境界だけを模擬します。Plannerの厳密JSON、不正・過大・制御文字・余分なキーのfallback、固定カテゴリ、実行順、Writerへの元質問・選択済み根拠、並行要求の分離、失敗時の枠解放、tool/stream/historyなし、借用clientの所有権、ログ抑制、分離プロセスでのテレメトリー無効化、OS markerを含む依存閉包を確認します。根拠なしでは**Planner 1回・Writer 0回**、通常は2回のモデル呼び出しを検査します。
- [test_citations.py](test_citations.py)：既定拒否のDNS完全一致、HTTPS限定、類似host/subdomain・IPの拒否、SAS除去、文書一致スキーマの不変条件。旧Agentのannotation/tool解析と専用試験は廃止済みです。
- [test_settings_clients.py](test_settings_clients.py)：環境変数、CSV host正規化・重複除去、不正項目があれば全体拒否、空の既定値、DNS長、Storage/dotenvへの暗黙fallbackなし、keyless認証、遅延初期化・cleanupを検査します。導入済みSDKのモデル契約とPlanner/Writerの送信形式をメモリ内transportで確認し、`tools=[]`・`store=False`・段階別timeoutを維持します。
- [test_retrieval.py](test_retrieval.py)：ハイブリッド検索、旧モード拒否、semantic閾値、文書・ページ選択、根拠付き生成の契約。
- [test_source_resolution.py](test_source_resolution.py)：Search通信の上限、token再利用・更新、固定accountのBlob URL検証、プレビュースキーマとハイブリッドメタデータ。旧引用resolverは対象外です。
- [test_pdf_documents.py](test_pdf_documents.py)：検証済みキーによる非公開PDF配信、Range・ETag・転送上限・cleanup。
- [test_concurrency.py](test_concurrency.py)・[test_retries.py](test_retries.py)：Planner/Writer共有枠、独立Search枠、単一期限、headerを考慮した再試行、待機・実行中timeout、ASGIキャンセル。
- [test_workflow_auth_cancel.py](test_workflow_auth_cancel.py)：実frameworkのキャンセル時、時間制限付きCLI認証workerが終了するまでモデル・受付枠を保持します。両token API、Planner/Writer、遅延失敗、繰返しキャンセルを検査します。

[conftest.py](conftest.py)は各テストの設定を消去し、外部socket接続を遮断します。Windows asyncioの起動通知用loopback socketは許可します。Azureログイン・クラウド通信・実資格情報・モデル推論・provisionは行いません。SDKの署名・直列化検査だけでは実サービスとの互換性を証明できません。

## 過去のPDF RAG検証記録

以下の日付・件数は当時の実装・依存の履歴で、現行core **1.26.0**やBenefit Searchの全件成功を示しません。

<a id="option-2-validation-2026-11-04"></a>
## Option 2の検証記録（2026-11-04）

当時の同期版・**Python 3.12**では**469件成功**、Ruff lint・整形・依存互換性（`pip check`）も成功しました。実Azure・モデル受け入れやbackend配置を確認した記録ではありません。それ以前の件数は[API検証記録](../../../docs/api-verification.md)に日付別で保存します。

<a id="async-rebase-validation-2026-11-06"></a>
## 非同期版への統合時の検証（2026-11-06）

Windows/Python 3.12で**1,158件成功**。Ruff lint・整形、依存互換性、空白検査も成功しました。通信・モデル境界は模擬しており、Azure操作やLinuxコンテナ検証を意味しません。
