# Data Science Assistantフロントエンド

## 現行：非同期のデータ分析

[AnalysisApp.tsx](src/AnalysisApp.tsx)が分析質問をジョブとして送信し、進行状況・試行回数・
経過時間・キャンセル・再接続と、要約・指標・表・生成コードを表示します。
[AnalysisChart.tsx](src/AnalysisChart.tsx)は検証済みのPlotly JSONまたはPNGを描画します。
Plotlyは必要時に読み込み、生成されたHTMLやJavaScriptは実行しません。
説明・要約・注記はMarkdownの見出し・強調・リスト・表として表示します。
文章中の文字列としての`\n`／`\r\n`は表示時に改行へ変換し、コードの中のエスケープ・生成コード・構造化された元データは変更しません。
raw HTML・画像・リンクなどの外部アクセスにつながる要素はMarkdownから生成しません。

質問例の先頭には、データの中身を確認する「どういった表データがあるか一部見せて」を表示します。
質問例は特定のテーブル・列名に依存せず、`ontology.json`を差し替えても使える汎用的な内容です。
トップページにはbnlearnで因果関係の候補を探索する例も表示します。使用する列やテーブルの結合方法は質問例では指定せず、モデルとオントロジーの関係定義に任せます。
クリックは詳細な質問の入力だけで、送信するまで分析を開始しません。観測データだけから実際の因果関係は断定できないことも明示します。

[analysisApi.ts](src/analysisApi.ts)は同一オリジンの`/api/analysis/jobs`を使います。
ページ内だけで保持する`X-Analysis-Session`はジョブ・画像の取得権限で、個人認証ではありません。
再読込すると継続権限とジョブ参照を失います。HTTP要求の期限は60秒、
バックエンドのジョブ全体は最大600秒・10試行です。ポーリング失敗からの再接続で新しい分析を二重発行しません。

Azure配信のBasic認証・HTTPSバックエンドプロキシは維持しています。
`FRONTEND_AUTH_MODE=entra`ではBasic認証の代わりにContainer AppsのEntra ID認証を使います（[Entra IDモード](../../docs/basic-auth.md#entra-idモードbasic認証の代わり)）。
チャート用のinline styleと画像用blob/data URLだけを許可し、productionのinline/evaluated scriptは許可しません。
ローカル起動・設定・同一コンテナ実行のデモ制約は[ルートREADME](../../README.md)を参照してください。

## 以下は保持している旧サービス検索画面の資料

開発者・UIレビュー担当者向けの概要です。[App.tsx](src/App.tsx)は`POST /api/service-search/chat`へ
`message`と任意の`conversation_id`・`action`を送信し、`reply`・`conversation_id`・`table_update`・`search_context`・`request_id`を検証して表示します。
バックエンドのAgentがFoundryモデルとローカルMCPを使います。フロントでCSV・全行をロードしたり、条件解釈・SQL検索を行ったりしません。

- [ServiceResults.tsx](src/ServiceResults.tsx)は名前、カテゴリ、地域、優待価格、説明、評価、タグを**最大20件のカード**で表示します。
	「詳しく見る」で取得済みデータの詳細ダイアログを開き、ID・必要ポイント・利用回数も確認できます。外部詳細URLはリンク化しません。
	配列列はJSON文字列のまま受信し、表示時だけラベルへ展開します。
- 最初からチャットと結果欄を表示します。確定条件をチップで示し、×と並び順選択は構造化した操作としてサーバーへ送信します。
	成功したときだけカード・条件・並び順を更新し、会話で変更した条件も反映します。操作中は条件変更を無効化します。
- `table_update: null`はカードと条件を維持します。雑談・一覧ツールだけでは変更せず、0件の検索結果は既存カードを消します。
	`total_count`と表示行数、`truncated`を表示し、非表示の全件をブラウザ側へ先読みしません。
	データ源はサーバーが照合・検証した実際の`search_services`結果で、回答文からカードや条件を生成しません。
- `requiredPoints`の`NULL`は「未設定」、0はポイント不要。`benefitPrice`はJPYで別の値で、NULLは「価格未設定」です。
	円換算・価格からの差引き・ポイント消費を推測しません。利用回数・評価はデモの合成値です。
- Enter送信、Shift+Enter改行、IME入力、読込・0件・エラー、明示的な手動再試行、新しい会話に対応します。
	タイムアウトは150秒で、有料要求を自動再試行しません。失敗時は最後に受理した会話ID・カード・条件を保持します。
	新しい会話・unmountは要求をabortし、古い完了を採用しません。上流処理や課金停止は保証しません。
- ブラウザの会話ID・表示履歴はメモリーのみで再読込時に消えます。サーバーは無操作30分・最大64会話・各30ターン、再起動で失効します。
	UUIDはデモ用継続権限で個人認証ではありません。Azureの共有Basic認証とも別で、ローカルVite/APIは未認証・ループバック限定です。

起動は[ローカル開発](../../docs/local-development.md)、検索・会話の詳細は[開発ガイド](../../docs/service-recommend-development.md)を参照してください。
フロントエンド試験・ランチャー試験・型検査・ビルドは成功し、合成データのルートスタブによるブラウザー表示確認も完了しました。
マージ元の件数・実行条件・画面サイズは[最終ローカル検証](../../docs/service-recommend-development.md#final-local-verification)を参照してください。この過去の記録は実Agent HTTP経由のブラウザーE2E・実Foundryモデルの検証ではありません。
カードUI拡張の[検証結果](../../docs/service-recommend-development.md#card-ui-verification)では635件のフロント試験・ビルドとブラウザ表示を確認しています。
実モデル接続のHTTP 403は、承認済みのプロジェクト限定Foundry User付与で解消しました。実モデル経由のブラウザー検索・条件解除・並べ替え・後続会話も成功しています。この変更のコンテナー実起動・Azure配置は行っていません。

## 以下は保持している旧RAG画面・共通配信の資料

[KnowledgeChat.tsx](src/KnowledgeChat.tsx)のRAG画面、PDF操作、要求ごとに独立した履歴の説明は現行サービスchatとは別です。
通常画面は旧`GET /api/service-search/demo`・`POST /api/service-search`・`POST /api/chat`を使わず、旧RAG画面へのルートも追加していません。
以下の共通Nginx・Basic認証・Vite配信設定は、RAG専用API契約と区別して参照してください。

React・TypeScript・Viteによる、根拠文書付きのレスポンシブ質問/回答画面です。UI framework・外部font・analytics・raw HTML描画は使いません。操作はこのfrontend directoryが対象です。

<a id="prerequisites-and-local-use"></a>
## 前提条件とローカル利用

Node.js **22.13+**・npmと、後述の契約を満たすbackendが必要です。container buildはNode 22です。このdirectoryで`npm ci`、`npm run dev`を実行すると<http://127.0.0.1:5173>が開きます。PowerShell shim制約時は`npm.cmd`を使用できます。[start.ps1](start.ps1) / [start.sh](start.sh)は依存不足時の導入とVite起動を行い、実行bitを保持しないfilesystemでは`sh`で呼びます。
Viteは`/api`をpath保持で**http://127.0.0.1:8000**へproxyします。backend不在でもUIは起動し、質問時に回復可能errorを表示します。質問例は回答や索引済みの証明ではありません。
Vite/direct backendは未認証のためloopback限定です。本番Nginxは[共有Basic認証](../../docs/basic-auth.md)で、React loginやbrowser保存tokenではありません。

<a id="direct-administrator-diagnostics-url"></a>
### 管理者診断への直接アクセス

**`/diagnostics` / `/diagnostics/`**へ直接開きます。通常画面にはリンクせず、実Azure結果のoverview、カテゴリ/重大度/code、最新error、20件失敗ごとの保存AI分析、共有account timelineを表示します。不明データは0活動でなくerrorです。overviewは期間全体、詳細filterは最新200件、更新は手動・backend cacheは30秒です。
診断専用Basic realm/user fileを使い、通常用資格情報は診断に、診断用はchatに使えません。共通JS/CSSはどちらでも取得できます。backendも内部経路を含め独立検証します。React/localStorage/Viteに資格情報は保存しません。browserのBasic記憶でpromptが繰り返される場合は別profile/private windowを使います。独自logout・MFA・個人IDはありません。
`DIAGNOSTICS_ENABLED=true`は通常`FRONTEND_BASIC_AUTH_SECRET`と異なるusernameの`DIAGNOSTICS_BASIC_AUTH_SECRET`を要求します。startup hookは別のmode-0600 fileを作って両Secretをunsetし、無効時は空fileで拒否します。診断requestはrate limit対象、厳密な`/health`だけ匿名です。通常proxyはAuthorizationを削り、診断だけbackend検証へ転送します。
[workflow Secret](../../.github/workflows/README.md)・[backend診断](../backend/README.md#separate-diagnostics-dashboard-prototype)を参照してください。個人監査ではなく、AI説明は未確認のplain text仮説です。local Viteのshellは未認証ですが、APIは診断資格情報必須です。

<a id="local-verification"></a>
### ローカル検証

- `npm test`：API/UI/引用URI/container・runtime設定。
- `npm run build`：strict TypeScriptと本番bundle。
- `npm run check`：test後にbuild。
- `npm run preview`：static成果物確認。本番API proxyではないため、同一origin APIにはVite dev/Nginxを使う。

<a id="japanese-ui-and-layout"></a>
## 日本語UIとレイアウト

brandは**Knowledge Assistant**、sidebar footerは**Knowledge Workspace**、回答者は**Assistant**です。UI・PDF control・error・読み上げ・metadataは日本語だけで、language switch/翻訳libraryはありません。文書/回答/入力・route・JSON key・カテゴリ・環境変数を翻訳する機能ではありません。
sidebarはhomeと左寄せの新規質問を保持し、質問/回答見出し・可視input label・counter・shortcut説明・topbar badgeを省きます。accessible label、4,000 code-unit上限、Enter送信/Shift+Enter改行、IME guardは残します。
カテゴリ・36px textarea・送信/cancelはscroll領域外の下端、headerは48pxです。注意文は初期画面で質問例とscrollし、clear時に戻ります。低いdesktopでは余白/例を縮め、高さ600px以下では装飾iconだけを隠します。長文回答を切らずscroll可能にし、mobileでも内容に応じた読みやすさを維持します。
顧客情報禁止・入力記録の注意文は表示上の文言で、このUI変更が本文loggingを追加したわけではありません。公開前に実環境の保持policyと整合させてください。

<a id="configuration"></a>
## 設定

| 変数 | 時点 | 内容 |
| --- | --- | --- |
| `VITE_API_BASE_URL` | build | 既定空で同一origin。現行は`/api/service-search/chat`、旧RAGは`/api/chat`。prefix付き絶対HTTPS可、HTTPはloopbackだけ。内部hostnameは禁止 |
| `BACKEND_ORIGIN` | container起動 | 必須HTTPS origin。path/末尾slash/資格情報/query/fragmentなし |
| `FRONTEND_BASIC_AUTH_SECRET` | container起動 | ACA Secretから`ID:bcrypt-cost-12-hash` 1行。build/Viteへ入れず、不正/欠落で停止 |
| `NGINX_RESOLVER` | container起動 | `/etc/resolv.conf`から都度導出。Docker固定resolverなし |
| `NGINX_BACKEND_ORIGIN` | container起動 | template置換用の検証済みorigin。Nginx変数`$BACKEND_ORIGIN`を保持 |
| `NGINX_BACKEND_HOST` | container起動 | scheme/portを除くhostname。SNI/証明書/HTTP Host用で、解決済みIPではない |

[.env.example](.env.example)は公開build設定です。**Vite変数はJSへ入るためSecret禁止**です。本番baseは空を維持し、CSPは同一origin限定です。cross-originには明示CSP/CORS変更が必要で、暗黙に有効化しません。local CSPだけはloopback HTTP/WebSocket・dev inline refresh/styleを許可し、本番には含めません。

<a id="api-and-interaction-contract"></a>
## APIと操作契約

`GET /api/categories`で選択肢を取得します。既定`指定なし`は`category`を省略し、取得はunmountでcancelします。失敗時はretryでき、全体検索を妨げません。
`POST /api/chat`は`{ "question": "…", "category": "人事・労務" }`です。カテゴリ`id==name`の日本語名を使い、旧ASCII専用backend/frontendとは組み合わせません。省略可で、質問retryは元カテゴリ、clearは未指定へ戻します。検索scopeであって認証/文書grantではありません。

成功例：

```json
{
	"answer": "Plain-text answer",
	"sources": [
		{ "title": "Document title", "url": "https://example.com/document", "start_index": 0, "end_index": 42 },
		{ "title": "Private document", "url": null, "start_index": null, "end_index": null }
	],
	"request_id": "request-id"
}
```

非2xx例：

```json
{
	"error": { "code": "service_unavailable", "message": "The upstream service is unavailable." },
	"request_id": "55b987ac-5485-43a4-b251-e7264f0563e8"
}
```

既知codeは固定日本語へ変換し、未知code・不正envelope・非JSONはHTTP status別の汎用表示です。任意のserver `error.message`/`detail`・proxy本文・nested object・validation配列は表示せず、入力echoを避けます。設定/上流/timeout/busy/category/input guardrail等のcodeを扱います。
request IDは契約上保持しますが画面には出しません。有効なsupport tokenは1〜128文字、先頭ASCII英数字、以降英数字/`.`/`_`/`-`だけです。成功field・nullable index・順序も検証し、不正成功を拒否します。文字offsetからページを推測せず、backendが正確に解決したpageだけを初期表示します。[PDF記録](../../docs/pdf-preview-implementation-plan.md)を参照してください。

<a id="client-diagnostics-and-recovery"></a>
### 障害報告と回復

render crashはretry/reload画面へ回復し、未捕捉error/rejectionやchat・library・preview操作失敗を`POST /api/client-errors`へbest-effort送信します。許可bodyは`event`（`ui_crash` / `uncaught_error` / `unhandled_rejection` / `operation_failed`）、`operation`（`ui` / `chat` / `library` / `preview`）、生成UUID `reference_id`、任意の有効UUID `request_id`だけです。
質問/回答・例外本文・URL・stack・文書ID・応答bodyは含めず、意図したcancel・validation・想定client HTTP失敗は報告しません。同一origin、回復/元処理をblockせず、queue/local履歴/retryなし、burst dedup、1ページ最大20試行/同時2件/5秒timeout、429でそのページの以後送信を停止します。upload/delete/library管理機能を追加しません。
回答の引用番号/linkは描画前に除去し、source URLを隠してもcardは残します。opaque `document_key`でまとめ、titleだけではまとめません。文書ごとPDF actionは1つ、有限`search_score >= 2`の確認済みページをcard/previewで同じ降順に並べ、scoreは非表示です。最大scoreから開き、切替はlocalでrefetchなしです。欠落score/pageを作らず、対象hitなしでも既存preview metadataから文書は開けます。keyなしでは公開URL/正確なpreview IDを保守的に使い、不明文書は分けます。
根拠参照はbackend Writerと検証が決め、serverがmarkerを作ります。prompt変更はbackend配置であり、frontend rebuildや管理Agent CLIだけでは変わりません。

- 要求は質問と任意カテゴリだけ。履歴はReactのtab memoryで、次要求・browser storageへ送らずrefreshで消える。
- 入力はtrimし、空拒否、**4,000 UTF-16 code units**。Enter送信、Shift+Enter改行、IME compositionを尊重。
- chatは同時1件。待機中の次draft可。**150秒**・Cancel・clear・unmountでabortし、古い完了で画面を復活させない。retryは元質問を再入力してreviewし、有料要求を自動反復しない。
- backend全体既定120秒、上流ごと追加2回、CLI cleanup最大10秒延長。proxy切断伝播はplatform依存で、Azure受理後の処理/課金停止は保証しない。[backend契約](../backend/README.md#bounded-parallel-processing)を参照。
- HTML/画像/外部linkなしの制限Markdown。質問/title/errorはescaped text。keyboard focus・reduced motion・label・atomic live regionで各状態を通知。
- fetchは`cache: no-store`、redirect追従なし、credentialsは同一originだけ。本番NginxがBasic認証を担当。

<a id="citation-trust-boundary-and-private-storage"></a>
### 引用と非公開Storageの境界

host承認はbackendの`CITATION_ALLOWED_HOSTS`完全一致allowlistの責任です。client sanitizerだけで認証・文書認可・SAS除去を保証しません。
clientは深層防御として、userinfo/非標準port/制御文字/backslash/IP/明白な内部hostのない絶対HTTPSだけを認めます。linkは`noopener noreferrer`・no referrerで開きますが、server allowlistの代替ではありません。
Blob認識は既知domain完全一致またはdot区切りsuffixだけです。`evilblob.core.windows.net`や`account.blob.core.windows.net.evil.example`はprivate badgeになりませんが、通常HTTPSとして構文通過し得るためserver側のhost制限が必要です。cardはhost/権限の認証ではありません。
null URL・既知Blobは非clickableのprivate表示で、Blob URL/SASをDOMへ入れません。検証済みpreviewだけが固定corpus source-ID route経由のPDF buttonを提供します。利用者へ原本bytesを公開する承認は別途必要で、文書ACLは追加しません。nullは不正/欠落URL抑制の場合もあり、private/権限確認済みを意味しません。

<a id="container-behavior-no-deployment-required"></a>
## コンテナー

[Dockerfile](Dockerfile)はこのdirectoryをcontextにし、Node 22でlockfileから`npm ci`/build、最終`nginxinc/nginx-unprivileged:1.28-alpine`をUID/GID 101・port **8080**で動かします。内部backend名・auth hashはbrowser設定にしません。origin・Secret・platform DNS resolver欠落/不正は起動拒否です。
[startup hook](nginx/15-runtime-env.envsh)は公式entrypointにsourceされる実行可能`.envsh`です。`.sh`子processのexportでは後続へ届きません。IPv4/IPv6 resolverとhostを導き、`NGINX_ENVSUBST_FILTER`は`NGINX_BACKEND_ORIGIN`・`NGINX_BACKEND_HOST`・`NGINX_RESOLVER`だけでNginx変数を保ちます。公式template hookの生成config/entrypointは上書き・削除しません。
[frontend Bicep](../../infra/modules/container-apps/frontend.bicep)はbackend ingress FQDNにHTTPSを付けruntimeへ渡します。Vite値やbrowserへの内部DNS公開ではありません。
[Nginx template](nginx/default.conf.template)は次を設定します。

- `/api/`を`$BACKEND_ORIGIN$request_uri`でpath/query保持proxy。`X-Forwarded-Host`はfrontend、upstream Host/SNI `proxy_ssl_name`は`NGINX_BACKEND_HOST`で解決IPではない。
- runtime DNS、TLS SNI、`proxy_ssl_verify on`、Alpine CA bundle `/etc/ssl/certs/ca-certificates.crt`。`ca-certificates`を導入/更新し、接続10秒・read/send 180秒。backendは実DNSに一致する信頼証明書が必要。
- body **16 KiB**。escapeが多いJSONは4,000 code units未満でも413になり得る。
- 厳密な`/health`だけplain `ok`でfrontend liveness。backend readinessではない。
- 他path/PDF methodはBasic認証。通常APIのAuthorizationは除去、診断APIだけ転送。access log無効・server errorは`crit`。
- SPA fallback、欠落assetは実404、`/api`はSPA fallbackなし。no-store・security header・同一origin CSP・inline scriptなし。

一般APIのrate limit・trusted proxy/IP・個人認証・文書認可・forwarded header policyは環境別の別判断です。診断固有のrate limitとは区別します。startup helperはAzure配置を実行しません。[.dockerignore](.dockerignore)と明示COPYで依存/成果物/env/PDF/資格情報/keyを除外します。image更新は通常のsecurity processに従ってください。

<a id="structure"></a>
## 構成

- [App.tsx](src/App.tsx)：Benefit Searchの会話・表更新・会話ID・要求の状態管理。
- [ServiceResults.tsx](src/ServiceResults.tsx)：最大20件のカード・詳細ダイアログ・条件チップ・並び順・件数表示。
- [KnowledgeChat.tsx](src/KnowledgeChat.tsx)：既存RAG画面を回帰テストとともに保持。
- [api.ts](src/api.ts)：現行`chatServices`の契約検証と共通通信処理。旧`searchServices`・`getServiceSearchDemo`とRAGの関数も保持。
- [citations.ts](src/citations.ts)・[SourceCard.tsx](src/SourceCard.tsx)：URLと引用表示。
- [PdfViewer.tsx](src/PdfViewer.tsx)・[pdf.ts](src/pdf.ts)：日本語control、PDF.js、上限付きprefetch、同一origin配信。
- [styles.css](src/styles.css)：レスポンシブ表示。
- [テスト](tests/README.md)・[Nginx設定](nginx/default.conf.template)：検証範囲と本番設定。

<a id="diagnostics-log-levels"></a>
## 診断のログlevel

`/diagnostics`の**すべてのログ**tabはDEBUG/INFO/WARNING/ERROR/CRITICALの安全なmetadataを、期間/level・200件page・ページ内event/request ID filterで表示します。system eventはrequest ID不要です。refreshは新snapshot、期間/level変更は先頭へ戻します。実際に出力/収集したDEBUGだけが対象で、現行backendはINFO固定です。同じ診断専用認証を使い、chatからリンクせず、AI error batchには加えません。
