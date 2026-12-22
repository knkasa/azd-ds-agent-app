# フロントエンドのテスト

frontendディレクトリで`npm test`を実行します。`npm run check`では型検査とビルドも行います。

## 現行：会話とサービスカード

- [serviceChatApi.test.ts](serviceChatApi.test.ts)：`POST /api/service-search/chat`へtrimした`message`と任意のUUID `conversation_id`・構造化した`action`を送る契約、base URLと共通の安全な通信設定、入力長・UUID・確定条件の検証。
	応答のUUID・必須項目、元CSVのcamelCase 11項目、JSON配列文字列の保持、数値の厳密検証、最大20行、件数と`truncated`の整合性を検証します。
	`table_update: null`・0件・20件の受理、不正JSON・HTML・不正スキーマの拒否、150秒タイムアウト・明示的上書き・abortとcleanupも対象です。
	`conversation_expired`（404）・`conversation_limit`（409）・`invalid_tool_result`（502）・`service_data_unavailable`（503）を含む既知コードの日本語化、問い合わせIDの保持、バックエンド本文の非表示、自動再試行しないことを検証します。
- [App.test.tsx](App.test.tsx)：初期の通信なし・固定入力例・未検索表示、実際の`reply`の表示、会話IDの引継ぎ、検索結果の置換を検証します。
	雑談・`list_categories`・`list_regions`等の`table_update: null`でカードを維持し、0件では既存カードを消すこと、最後の構造化結果だけを採用することも対象です。
	通信中・失敗時のカードと会話IDの保持、二重送信防止、元の本文・会話IDによる手動再試行と下書き保持、新しい会話でのリセット、古い成功／失敗の無視、unmount時abortを検証します。
	Enter／Shift+Enter／IME、空白・上限超過の通信防止、入力エラーの説明関連付け、会話のHTML・Markdown・リンクを解釈しない表示も検証します。
- [ServiceResults.test.tsx](ServiceResults.test.tsx)：カードの説明・タグ、返却順、詳細ダイアログ、Escapeとフォーカス復帰、未設定と0、総件数・表示件数・20件打切り、HTML／リンク非解釈を検証します。
	[App.test.tsx](App.test.tsx)ではチップ解除・並び順の構造化送信、下書き保持、失敗時の条件維持と同じ操作の再試行も確認します。
- [serviceChatFixtures.ts](serviceChatFixtures.ts)：会話ID・応答・元CSV行・表の共通fixtureです。実サービスには接続しません。

## 保持している旧API・RAGと共通機能

- [api.test.ts](api.test.ts)：旧`askQuestion`の独立した質問payload、base URL、質問長、RAG応答スキーマ、引用・PDF情報の検証、安全な日本語エラーと問い合わせID、150秒abortとcleanupを保持します。
	旧`searchServices`のPOST・現在条件だけの送信・空条件の全件表示・検索条件や数値の検証、および`getServiceSearchDemo`のGET・全件保持・0件・不正応答・15秒タイムアウトも含みます。現行画面はこれらのAPIを呼びません。
- [KnowledgeChat.test.tsx](KnowledgeChat.test.tsx)：旧RAG画面の回帰試験を保持します。利用ガイド、カテゴリ、独立した質問とローカル履歴、引用とPDF、再試行・cancel・IME・古い応答の無視を通常画面と分離して検証します。
- [PdfViewer.test.tsx](PdfViewer.test.tsx)・[citations.test.ts](citations.test.ts)：旧RAGのPDF操作・制限と、安全なHTTPS、危険なprotocol・資格情報・内部アドレスの拒否、非公開Blob domain、類似host、backendのhost許可との境界を検証します。
- [clientErrors.test.ts](clientErrors.test.ts)・[ErrorBoundary.test.tsx](ErrorBoundary.test.tsx)：許可済みメタデータだけの障害報告、重複・件数・同時実行・timeout制限、報告しない失敗、クラッシュ時の手動回復を検証します。
- [diagnosticsApi.test.ts](diagnosticsApi.test.ts)・[DiagnosticsDashboard.test.tsx](DiagnosticsDashboard.test.tsx)・[DiagnosticsLogs.test.tsx](DiagnosticsLogs.test.tsx)：診断APIの検証、認証情報の扱い、件数・filter・ログ・AI仮説の表示、エラー回復・abortを検証します。
- [vitest-bootstrap.test.mjs](vitest-bootstrap.test.mjs)：Windowsのドライブ名の大文字・小文字双方から作業ディレクトリを正規化し、CLI引数の転送と非ゼロ終了codeの伝播を検査します。[起動処理](../scripts/run-vitest.mjs)がVitest import前にcwdとCLIのfile URLを正規化し、Vite経由のimportと子プロセスで同じrunnerを使います。両テストスクリプトがこの処理を利用します。
- [runtime-config.test.ts](runtime-config.test.ts)：Nginx変数を保持する限定的な環境変数展開、container・CSP・path・backend SNI/Host・CA bundle・LF形式・TLS検証・各種上限。実起動hookを決定的DNS入力で動かすPOSIX試験は`/bin/sh`またはGit for Windows Bashを使い、どちらもなければ明示的にskipします。

## 検証範囲とブラウザー確認

API/UI試験はFetch応答を模擬し、Azure・実backend・Foundryモデル・MCPには接続しません。
設定試験はLinux Nginxイメージのビルド・実行や実ACAのDNS/TLS確認の代わりにはなりません。
jsdomの試験はCSSレイアウトや実ブラウザーのスクロール・切れを保証しません。

ブラウザーではdesktop/mobile、幅1,000px前後・低い画面・拡大表示で次を確認してください。

- root／bodyのoverflowによってページ下部や入力欄・エラー欄が切れず、必要な縦スクロールができること。
- カードが画面幅に合わせて3／2／1列になり、長い説明・タグ・20件でもページ全体を横に押し広げないこと。
- キーボードでチップ・並び順・詳細ダイアログ・入力欄・「新しい会話」・「再試行」に到達し、フォーカスが見えること。
- 未検索・0件・null更新・失敗時のカード保持と、日本語エラーの回復案内、same-origin要求を確認すること。

実モデルの回答品質・実検索成功・Azure配置の確認は別途必要です。この資料は今回の試験実行やブラウザー確認の完了を示すものではありません。
