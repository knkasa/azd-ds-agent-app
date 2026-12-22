# フロントエンドのソース構成

描画の入口は[main.tsx](main.tsx)で、[styles.css](styles.css)を読み込みます。
[App.tsx](App.tsx)はBenefit Searchの日本語会話とサービスカードを表示します。
通常画面は[api.ts](api.ts)の`chatServices`だけを呼び、旧検索APIやRAG APIは呼びません。

## 会話と通信

- 送信先は`POST /api/service-search/chat`、本文はtrimした`message`と任意のUUID `conversation_id`・構造化した`action`です。
	会話履歴、ツール設定、検索条件の全体は送信しません。フロントでCSVの読込・条件解釈・SQL検索を行いません。
- 初期表示では通信せず、会話の案内、固定の入力例3件、「まだ検索していません」を表示します。
	フォーム送信・入力例クリックから会話を開始し、応答の`reply`をそのままテキスト表示します。回答文をフロントで生成しません。
- 入力は空白のみを拒否し、trim前で最大4,000 UTF-16 code unitsです。Enterで送信、Shift+Enterで改行し、IME確定では送信しません。
	通信中は二重送信を防ぎ、次の下書きは編集できます。入力エラーはラベルと説明を関連付けて通知します。
- 成功応答の`reply`、UUIDの`conversation_id`・`request_id`、`table_update`・`search_context`を検証します。
	最後に受理した会話IDと表示履歴はメモリー内だけに保持し、ブラウザー保存は行いません。再読込で消えます。
- 通信は既存の安全なbase URL検証、同一originの資格情報、`cache: no-store`、redirect拒否を共有します。
	タイムアウトは150秒で、バックエンドAgentの120秒期限に余裕を持たせます。有料要求を自動再試行しません。
- エラー時は直前の会話ID・カード・条件を維持します。「再試行」は失敗した本文・会話ID・操作を再送し、会話を重複追加せず、編集中の下書きも消しません。
	既知のエラーコードだけを固定日本語へ変換し、任意のバックエンド本文や診断情報は表示しません。有効な問い合わせIDはエラー欄に表示します。
	`conversation_expired`・`conversation_limit`は「新しい会話」を案内し、`invalid_tool_result`・`service_data_unavailable`は再試行と継続時の管理者連絡を案内します。
- 「新しい会話」・ホームで会話ID、履歴、カード、条件、下書き、エラーをクリアします。リセット・unmountで要求をabortし、古い完了は採用しません。
	サーバー側の処理や課金停止は保証しません。会話IDはデモ用継続権限であり、個人認証ではありません。

## 検索結果のカード・条件操作

[ServiceResults.tsx](ServiceResults.tsx)は、サーバーが実際の`search_services`結果として検証した`table_update`を表示します。
回答文や別のツール結果から行を生成せず、クライアントで並び替えや全件の先読みもしません。

- `table_update: null`は直前のカード・条件を維持します。初回のnullは未検索のままです。
	`rows: []`の検索結果は正常な0件表示として既存行を消し、その後のnullでも0件を保持します。
- 元CSVのcamelCase 11項目を検証し、名前・カテゴリ・地域・優待価格・説明・評価・タグをカード表示します。
	詳細ダイアログにはID・必要ポイント・利用回数も表示し、閉じるボタンとEscapeで閉じ、起動元へフォーカスを戻します。
	新しい結果では古い詳細を閉じます。`detailUrl`はリンク化せず、文字列をHTMLとして解釈しません。
- `search_context`の確定条件からチップと並び順を表示します。×は`remove_filter`、並び順は`set_sort`を送信します。
	サーバーの検索成功まで条件を先行更新せず、失敗時はカード・条件を保持します。操作の再試行でも同じ`action`を送ります。
- `categories`・`regions`・`tags`は文字列配列のJSON文字列として検証し、元の文字列を保持します。
	表示時だけ「、」区切りへ展開し、値の並び替え・trim・書換えは行いません。
- 表示は最大20件で、総件数と表示件数を示し、`truncated`がtrueなら絞り込みを案内します。
	API境界で行数、非負の安全な整数、評価の0～5、件数と`truncated`の整合性を検証し、不正応答で既存カード・条件を置き換えません。
- 価格`NULL`は「価格未設定」、ポイント`NULL`は「未設定」とし、0と区別します。優待価格はJPY、必要ポイントは別の値で、換算・差引きはしません。
	利用回数・レビュー評価はデモの合成値です。

## レイアウトと共通画面

[styles.css](styles.css)の`service-chat`配下で会話・カードを整え、既存RAGのルールと分けています。
幅1,000px超は会話／結果の2列、1,000px以下は縦並びです。カードは1,400px以上で3列、1,001～1,399pxおよび641～1,000pxで2列、640px以下で1列です。
デスクトップのカード一覧は最大高65dvhの独立スクロール領域で、キーボードからもスクロールできます。
会話履歴にもスクロール領域を設けています。rootを含むページ全体のoverflow、低い画面や拡大表示での入力欄・エラー欄の到達性は実ブラウザーでの確認が必要です。

既存RAG画面は[KnowledgeChat.tsx](KnowledgeChat.tsx)に保持し、通常画面へのルートは追加していません。
[citations.ts](citations.ts)はブラウザーURLを検証し、[SourceCard.tsx](SourceCard.tsx)は公開Blobリンクを作りません。
[PdfViewer.tsx](PdfViewer.tsx)と[pdf.ts](pdf.ts)は旧RAGのPDF操作・同一origin配信を扱います。
[Icon.tsx](Icon.tsx)のローカルSVGと`lucide-react`を使います。

[UsageGuide.tsx](UsageGuide.tsx)は、日本語の画面内ガイド、プレビューの注意、現行4文書の一覧を持ちます。登録文書が変わったら一覧も更新してください。
旧RAG画面での入口はdesktopではsidebar下部、mobileではheader左側です。標準モーダルは会話状態を保持し、閉じるボタン・Escapeで閉じると起動元へfocusを戻します。

[main.tsx](main.tsx)は`/diagnostics`・`/diagnostics/`だけ[DiagnosticsDashboard.tsx](DiagnosticsDashboard.tsx)を遅延読込します。
通常画面から診断へのリンクは設けず、[ErrorBoundary.tsx](ErrorBoundary.tsx)と[clientErrors.ts](clientErrors.ts)で回復表示・許可済みメタデータだけの障害報告を行います。

backendとの信頼境界と設定は[フロントエンド資料](../README.md)を参照してください。
