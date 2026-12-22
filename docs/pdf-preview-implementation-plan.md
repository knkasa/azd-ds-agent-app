# PDFプレビュー：調査と実装計画の記録

> **歴史的な設計記録で、現行の起動・運用手順ではありません。** VNet移行と旧Agent annotation/tool parser・metadata resolverは2026-10-28に削除済みです。現行は構造化hybrid根拠から直接引用を構築します。[構成](architecture.md)・[backend](../apps/backend/README.md)・[運用](operations.md)を参照してください。

当時の状態：phase 1〜4をローカル実装し、synthetic PDFのbrowser検証まで完了。branchは`feature/funahashi-pdf-preview`、cloud原本受入には別gateが残っていました。
初期計画ではapp/Agent/RBAC/firewall/index/deployを変更せず、phase実装はコード・契約・依存・設定例・資料・offline testだけを変更しました。初期実調査は既存sandbox、CLI資格情報、read-only Searchと**有料Agent要求3回**を使用し、raw応答・機密質問・文書・URL・ID/tokenを保存しませんでした。後日の実観測も、ここに明記した範囲と現行受入を混同しません。

<a id="recommendation"></a>
## 当時の推奨

共有・非機密PoCにfeature flag付き同一origin PDFを追加し、文書単位から始めます。ページは明示citation→tool IDと正確なSearch recordが、単一PDF/正整数pageを示す時だけ採用します。URLだけ、先頭chunk、title/answer offsetから選びません。索引pageは文単位の出典・現Blob版との一致証明ではありません。初着手のためだけの索引再作成/Agent変更は不要で、配信と正確なpage帰属を別gateにしました。

<a id="verified-evidence"></a>
## 初期の確認結果

| 確認 | 観測と解釈 |
| --- | --- |
| 利用者の診断 | completed/引用4、認識page/chunkなし。native annotation単体でpage不明 |
| 広いJSON走査 | payload1、documents1、id5、走査切詰めなし。format専用parserが必要 |
| Search sample | 20/20 chunkが正page。全索引認定ではない |
| schemaの独立読取 | pdf-rag、filterable string key chunk_id、page_numberあり。runtime定義読取は不要 |
| 独立Agent要求 | ID5/正確key一致5/正page5。この例ではdocuments[].idがchunkを指した |
| 同要求の引用対応 | 4引用中1つだけURLで単一chunk。残りはpageを一意化不可 |
| Standard質問 | ID5一致、全5引用が複数chunk/複数pageで曖昧 |
| 比較質問 | ID5一致、引用2のうち単page候補1/複数page候補1 |
| tool型 | azure_ai_search_call / azure_ai_search_call_output。対応callを検証 |
| tool本文対Search本文 | 各controlled caseで全文完全一致0。byte同値とみなせず原因未確定 |
| Blob HEAD | 2 URLで403、追試AuthorizationFailure。RBAC/firewallをcodeだけで分離不可 |
| Storage | private/shared key無効/default Deny/AzureServices bypass。ACAをtrustedと仮定不可 |
| backend MI | AcrPull/Foundry User/Agent Consumer、Search/Blob Reader未観測 |
| ACA環境 | infrastructure subnetなし、customer VNet未統合 |
| backend基準 | 300 test成功。実配置認定でない |
| frontend基準 | Vitest158成功/11 skip、Node launcher3成功 |
| frontend build | typecheck/production成功 |
| 日本語CLI | UTF-8 process/pipeでUnicodeEncodeError解消。Foundry権限失敗でない |

対象は`rg-aspire-ragtemplate-sandbox`内の既存project/Search/Storageだけで、別RGは除外しました。推論は非決定的で、各件数を将来integrationの固定期待値にしません。

<a id="baseline-code-boundaries-before-phase-1"></a>
## phase 1前の境界

当時は[citations](../apps/backend/src/citations.py)がURL annotationだけを読み、URLを取得しませんでした。旧diagnosticはJSON string/generic IDをchunkと解釈せず、[service](../apps/backend/src/service.py)がSDK/並行性を所有し、[schema](../apps/backend/src/schemas.py)にはpreview/pageがありませんでした。
[SourceCard](../apps/frontend/src/SourceCard.tsx)はprivate直linkを拒否し、[api](../apps/frontend/src/api.ts)も契約拡張が必要でした。[proxy](../apps/frontend/nginx/default.conf.template)はworker不許可/object無効、[Search定義](../scripts/search/definitions.ps1)はLayout pageだけでsource hash/versionなしでした。[backend Bicep](../infra/modules/container-apps/backend.bicep)にSearch/Blob read grantはなく、[環境](../infra/modules/container-apps/environment.bicep)にもcustomer VNetはありませんでした。IP共有corpusで個人/文書認可ではない、という**当時**の条件です。

<a id="phase-1-implementation"></a>
## phase 1：構造的な対応付け

data modelとcitation対応だけです。Search/Blob client・配信route・PDF.js・worker/CSP・依存・実環境・インフラは変更しませんでした。

<a id="investigation-and-ownership"></a>
### 調査と所有

1. ChatServiceが完全SDK responseを旧parse_responseへ渡す地点を利用しました。
2. [source_matching](../apps/backend/src/source_matching.py)はrecognized output JSONのroot documentsだけを抽出し、call_idが単一completed Search callのid/call_idと一致することを要求しました。欠落/重複/不正/未対応は回答を壊さずfail-closedで、実service対応は未認定でした。
3. 旧4 fieldにdocument_matchを追加、legacy frontend応答も許可しました。
4. CLI-only/明示MIとclient所有を維持し、このphaseでは新Search/Blob clientなし。Blob SDKは既存pinでした。
5. 当時のFastAPIは同期worker-threadでstream route/個人認証なし。内部ingress/IPは文書認可ではありません。
6. UIは変更せず、optional不正metadataだけを捨て、有効回答を維持しました。
7. worker/CSPはphase4に保留しました。
8. 近隣testを再利用し、synthetic fixture・外部socket遮断を維持しました。

<a id="additive-response-contract"></a>
### 追加した応答契約

```json
{
  "title": "Example PDF",
  "url": null,
  "start_index": 0,
  "end_index": 2,
  "document_match": {
   "status": "confirmed",
   "document_ids": ["chunk-a"],
   "reason": "explicit_reference"
  }
}
```

confirmedはannotationが競合URLなしに単一tool IDを明示参照した**構造的結果だけ**です。Search検証/page/認可/preview readyではありません。URL候補が1つでもambiguousで、title/offset/tool pageを根拠にしません。
明示fieldはchunk_id/document_id/search_result_id/result_id/reference_idの完全一致、annotation call_idはcontextを限定します。invalid/unmatched参照はURLへfallbackしません。unavailableは候補なしで、文書なし・不正tool・参照なし/不一致・競合を固定reasonで区別します。parse中の新通信やID/URL/payload loggingはしません。
上限はresponse item100/tool document合計100/UTF-8 JSON合計1 MB/depth12/node2,000/制限ID1,024文字。重複JSON key・output/call IDは拒否し、同一候補は統合、競合は曖昧のままです。

<a id="difference-from-the-original-plan"></a>
### 当初案との差

matchingとreadinessを混ぜず、phase1はdocument_matchだけでpreviewなしにしました。phase2がSearch/PDF/pageを独立確認、phase3が毎回key/固定Storageを再確認、phase4がその契約を使います。旧diagnostic countをruntime対応根拠にせず、未知formatはreviewしたadapter/testまでunavailableです。payload log・再帰的generic ID fallbackは追加しませんでした。

<a id="remaining-work"></a>
### 当時の残件

phase2の独立解決、phase3のstream/Range/ETag・deny・missing/non-PDF・cancel、phase4のPDF.js/unknown page/focus/cache/browserを段階導入としました。cloud設定・role・firewall・schema・Agent・配置は別承認のままでした。

<a id="changed-files-and-offline-validation"></a>
### 変更箇所と検証

matching/schema/citationsと既存citation/API test、frontend api/parser testを変更しました。**2026-10-23**のphase1結果はbackend **370成功（追加70）**、frontend **176成功 + launcher3 /既存11 skip**、TypeScript/Vite成功、全Ruff lintと変更Python5 fileのformat成功でした。全体formatには未変更test_logging_config.pyの残件があり、勝手に修正しませんでした。local link/fence/scopeも確認しました。
実Azure・新PDF UI/browser受入はなく、観測済みの明示参照なしnative annotationは保守的にURL候補のままでした。

<a id="phase-2-implementation"></a>
## phase 2：独立metadata解決

<a id="ownership-and-request-boundary"></a>
### 所有と要求境界

旧SourceResolverは引用後の任意enrichmentで、model/Blobを呼ばず、想定外例外もchatの回答/元fieldを維持しました。不正preview locationはreadinessを妨げず、不正typed設定は通常検証で失敗します。
eligible時だけlazy Search credential/sessionを作り、終了/部分初期化失敗でclose、無効時は作りませんでした。固定HTTPS Search/indexへ**GET-by-key、API2024-07-01、chunk_id/url/page_numberだけ**を選択し、key完全一致を要求、schema/filter/similarity/title/offset/tool page推定なしです。
redirect/proxy/netrcなし・TLS有効、非200 bodyは読まず404はmissing、JSON32 KiB/重複key拒否でした。URLは固定account/containerのPDFだけ、port/SAS/query/fragment/不正/二重encoding/制御文字/traversalを拒否し、1回decodeでidentity比較しました。
原citation locationは非serialized private attributeで保持し、公開URL allowlistがidentity検証を迂回しないようにしました。page hintで決めず、追加metadata/logへprivate URLを出しませんでした。

<a id="resolution-contract"></a>
### 解決契約

```json
{
  "preview": {
    "status": "confirmed",
    "document_id": "chunk-a",
    "page_number": 3,
    "reason": "verified_reference"
  }
}
```

| 状態 | 当時の条件 |
| --- | --- |
| confirmed | 非競合明示参照 + 正確Search key + 許可PDF + 1〜999999整数page。verified_reference |
| ambiguous | 単一PDFだけ確定、page帰属/有効page不足。IDあり/page null、explicit_reference_required/page_unavailable |
| unavailable | missing/invalid/conflict/複数PDF/設定不正/lookup失敗・上限・timeout・busy。ID/page null、固定reason |
| disabled | PDF_PREVIEW_ENABLED=falseでpreview省略 |

全URL候補が同PDFへ解決しなければdocument-onlyも返さず、missing候補を黙って捨てません。複数chunkの同pageでもcitation帰属証明ではなく、競合明示参照はdocument-onlyに格下げしません。
confirmedも認可/bytes readyではなく、原本page数・物理番号・鮮度・文単位帰属は未検証でした。phase3毎回再解決とphase4実page上限確認が必要です。frontendは整合したallowlist metadataだけを採用し、不正optionalだけ捨て、legacy absent/nullも許可。UI/CSP/proxyは未変更でした。

<a id="configuration-and-limits"></a>
### 当時の設定と上限

[.env.example](../.env.example)は自動読込せず、実値も変えませんでした。PDF_PREVIEW_ENABLED=false、Search endpoint/index・Storage account/container空、**旧PDF_PREVIEW_MAX_LOOKUPS=10（1〜20、現在廃止）**、PDF_PREVIEW_TIMEOUT_SECONDS=6（0.5〜30）でした。後者は現行配信にも必要で、廃止lookup数と混同しません。
answer内dedup/cross-answer cacheなし、上限超過時lookupなし、同process1 enrichment/待ち行列なしlookup_busyです。各lookup前後/stream readでbudget、connect/read最大1/2秒、HTTP retryなし。資格情報は独自timeout/retry（CLI10秒）で、厳密wall-clock cancel保証ではなく、超過後の追加lookup/残存backgroundはなしでした。全logは固定event/stage/reason/request IDだけです。

<a id="changed-files-and-verification"></a>
### 変更箇所と結果

source_resolution/schema/settings/citations/service/main、resolver/conftest、frontend api/testを拡張しました。backend **452成功（追加82）**、frontend **200成功（追加24）/既存11 skip + launcher3**、TypeScript/Vite/全Ruff lint成功、変更Pythonをformat。実Azure/PDFなし、未関連test_logging_config.py残件は維持しました。実call対応・MI Search・Blob403・pageと原本版一致は未解決で、このphaseにはstream/UIなしでした。

<a id="planned-document-delivery-phases-3-4"></a>
## phase 3〜4の配信計画

後述の通りローカル実装しましたが、インフラ案は未実行です。旧4 fieldを維持してoptional previewを加え、Blob URL/SAS/credential/本文をdescriptorへ出しません。元のcandidate status案よりphase2の実契約を優先します。
同一origin GET/HEAD `/api/sources/{source_id}/pdf`でbounded Search keyを受け、**IDは認可capabilityではありません**。毎回server解決し、caller URL/host/container/pathを受けません。識別子付きproxy logを抑制します。権利混在版にはuser認証と毎要求corpus/document ACLが別途必要で、カテゴリ/ID/UI stateでは代替できません。

<a id="implementation-sequence"></a>
## 実装と検証の経緯

<a id="phases-3-4-implementation-record"></a>
### phase 3〜4の実装記録

<a id="backend-delivery"></a>
#### backend配信

[pdf_documents](../apps/backend/src/pdf_documents.py)の独立serviceにSearch/Blobを注入し、GET/HEADごとにstrict key完全一致と固定Storage account/container/pathを確認します。無効時はclientなし404です。固定account Blob clientは既存資格情報、redirect/proxy/netrc/retry/payload log/parallel downloadなしで、size/MIME/strong ETag/`%PDF-`署名を検証します。octet-streamは署名あり時だけ許可し、完全PDF parseはrendererが担います。

- GETはapplication/pdf、nosniff、一般的inline filename、ETag、Accept-Ranges、no-store。source名を反射しない。
- HEADもmetadata/署名を確認し全bodyは取得しない。Rangeは無視。
- 単一bytes=start-end/start-/-suffixは206と正確長/Content-Range、multipart/不正/範囲外は416とbytes */size。
- If-Rangeは現strong ETag一致時だけ部分、他は全文。If-None-Matchはweak/strong/*一致で、毎回lookup/署名確認後304。
- viewerは事前HEADなしのcancel可能な全文GET1回でstrong ETag/MIME/長/署名を検証。Blob readはETag条件付きで変更時409、混在版を防ぐ。browser If-Match preflight/PDF.js range schedulerは使わない。

bytesを**header送信前にOS temp fileへ上限付きstage**し、truncation/timeout/version失敗を不完全200/206でなくsafe JSONにします。localから64 KiBずつstreamし、成功/error/early consumer終了/最初のbyte前のdisconnectでもtemp/枠を解放します。正常clientはexclusive poolへ返し、失敗は破棄、shutdownはidle close/active応答完了後closeで、恒久PDF cacheなしです。
既定PDF_MAX_BYTES **25 MiB**（1 KiB〜100 MiB、Rangeでも原本全体上限）、PDF_TRANSFER_TIMEOUT_SECONDS **30**（1〜120）、PDF_MAX_CONCURRENCY **2**（1〜4）で、busyは待機なしです。同期SDK/authの実行途中を強制interruptできず、transport/credential timeoutとchunk境界cancelを使うため厳密wall-clockではありません。slow consumerも完了/切断まで枠を保持し、repeat Rangeは再検証/再取得します。
statusは403 denied/404 missing/409 changed/413 size/415 file/416 range/503 busy/storage/504 timeout、内部disconnect499です。logは固定route/reason/request IDだけで、proxy API access logとupstream bufferingを無効化しました。

<a id="frontend-viewer"></a>
#### frontend viewer

[PdfViewer](../apps/frontend/src/PdfViewer.tsx)はdesktop side panel/mobile full-widthのnative modalです。loading/safe error/retry、page input/前後、50〜300% zoom、Escape/close、focus trap/復帰、background scroll lock、resetを実装しました。readyでないdescriptorはbuttonを有効化しません。headerはtitleだけでdownload/fit-width/fullscreenなし、stale警告は本文領域です。
confirmedだけ初期indexed pageを使い、document-onlyはpage1、不正範囲の正pageはstale警告+page1です。title/URL/offset推測や原本版同値保証はありません。PDF.js **6.4.299**・lucide-react **1.61.0**をpinしNode22.13+、lazy renderer、worker/CMap/font/decoder/licenseはlocal配信、copy plugin追加なしです。CSPはself/script/connect/worker、object/frame/eval/unsafe-inlineを禁止し、WASM/XFA/dynamic font/PDF script/external action/annotation linkなしです。PDF.js6の廃止isEvalSupportedは指定せずCSPでevalを禁じます。
**2026-10-23**、64 KiB Range同時3件で206×2/503×1のpdf_busyを再現しました。tiny Rangeの認証/lookup反復を避け、全文GET→memory bytes→PDF.jsへ変更しました。browser最大100 MiB（backend既定25 MiBは別に適用）、viewer期限45秒内で503を最大3回・1/2/4秒cancel可能待機でretryし、closeで中断します。
GET-only後はfrontend **244成功/11 skip + launcher3**、typecheck/build成功。初期HEAD/GETは実Azure-backed **Health Plus109頁/Standard104頁**で移動/当時のzoom/fit・desktop/mobile390×844・canvas/CSPを確認しました。GET-only追試は104頁をGET200 1回・HEAD/Range/503なしで描画し、同session初回描画込み**9.9秒→5.1秒**でした。旧ESM cacheを避け更新moduleを明示importし、既存UIはreloadが必要でした。local観測でACA MI/network受入ではありません。
backendは最大transfer数のSearch/Blob pairをlazy作成し、応答完了までexclusive leaseします。session/transport/auth policyを同時共用せず、public BearerTokenCredentialPolicyでmemory token再利用/expiry・get_token_info対応、401でtoken破棄/retryなし、失敗pairは再作成します。global token/metadata/content cacheなしで毎回正確key/current property/条件read、Blob upstream chunk1 MiB/concurrency1、stage/browser64 KiBです。
backend **518成功**でparallel lease・token/expiry・auth再作成・active shutdown・cleanup・Range/cancelを検証、変更Ruff成功。同serviceで**822,026-byte Standard PDF**がcold **5.062秒**、warm **0.219/0.188秒**（browser描画除外）。毎回Search1・Blob HEAD1・GET2（署名/本文）、本文upstream13→1、3試行でcredential各1でした。別process/新枠は別warmで、再起動が必要です。Azure設定変更なしでした。

<a id="native-citation-marker-page-resolution"></a>
### 旧native markerによるpage解決

annotationにchunk IDはなくても、正確なtext spanにmessage_idx:search_idxがあるため、単一linked Search outputの元順序をzero-basedで選ぶ旧adapterを追加しました。message indexをresponse位置から推測せず、multi-callは選びません。ASCII/native bracket・literal source/exact titleを許し、URL完全一致と全明示ID同意を要求、競合/範囲外/不正/曖昧はpage不明です。URL-onlyは保守的なまま、key/固定Blob/実page上限を独立再検証しました。
read-only実responseで6引用を**107/102/87/63/87/88頁**へ解決し、raw fixture保存・cloud変更なし。日本語質問は引用なしでpageを捏造せず、当時の英語検索制約は別でした。focused **229**/backend全**534成功**、Ruff lint成功。offset/index/ID/URL/multi-call regressionを確認、frontendは既存page機能で対応しました。
別local server backend8013/frontend5176で元8012/5175を保持し、旧回答は再生成が必要でした。UIは**87/107/102/63**のconfirmedを返し、最初の2つは**87/104・107/109**、canvas **653×845**、非白sample **1373/1375**で描画、3つ目は同PDFの**102/104**を開き文書共通pageの使い回しがないことを確認しました。これは現在削除済みparserの履歴です。

<a id="answer-triggered-pdf-prefetch"></a>
### 回答後のPDF prefetch

最新完了回答の最初のeligible sourceだけを非表示tabでなければspeculative GETし、回答表示を待たせません。過去回答/全sourceは対象外です。Appは1 entry、**16 MiB/完了・使用後60秒TTL**、未claimは15秒abort、speculative503 retryなしです。通常clickは100 MiB/既存retryです。
進行中clickは同GET共有、完了後はIf-None-Matchで再認可/版確認し、同strong ETagの304だけbytes再利用、200は置換、拒否/失敗は旧bytesを表示しません。別文書click・新質問/reset/pagehide/hidden/unmountで中止/解放、破棄bufferはzero化、PDF.jsには別copyを渡します。tab memoryだけで、恒久保存/backend cache/ACL追加なしです。
StrictModeの最初のeffect cleanupが不要GETを起こす問題は、1 microtask後のactive確認で修正し、明示close/cancelを維持するregressionを追加しました。

| local測定 | retained bytesなし | prefetch後 |
| --- | --- | --- |
| module load〜初page、paired3回 | 576/858/525 ms | 320/341/311 ms |
| median | 576 ms | 320 ms、約44%短縮 |
| 実UI click〜paint、1組 | 561 ms | 363 ms、約35%短縮 |
| click応答 | GET200全文 | conditional304、本文なし |

backgroundは154/269/215 ms、conditional header55/56/66 ms、6描画は109頁/700×906/非白220 sample。実Appは回答後GET1とclick304 1、StrictMode重複なし。chat完了6059 ms/prefetch開始6078 msでした。warm client・fresh PDF.js task・同109頁でのlocal観測で、認可round trip/PDF parseをなくす保証や一般latency値ではありません。
frontend **261成功/11 skip + launcher3**、typecheck/build成功。pending共有・TTL/size/time・ETag/403・別文書優先・cancel/hidden/reset/StrictModeを確認し、backend/Azure設定不変でした。
canvas/imageは**1,600万pixel**上限、旧request/render cancel・task/worker destroy、DPR制限resizeです。active PDFと追加1 transient entryだけを保持し、45秒初load。canvas labelはあってもtext layer/選択/search/完全accessibility treeはなく、複雑/大型PDF・完全readerを認定しません。mjs MIME/pdfjs欠落404、worker/font同一origin、SPA fallbackなしです。

<a id="reproducible-local-check-and-evidence"></a>
#### 再現可能な合成検証

[preview_demo.py](../apps/backend/tests/preview_demo.py)は実経路へdoublesを注入し、3頁のvalid PDFをmemory生成するloopback限定harnessです。production import/image対象外で、実cloud権限/原本忠実性は検証しません。[起動/終了](local-development.md)を参照してください。harness自身だけflagを有効化し、本番既定falseは不変でした。
production build/同等CSPを**1440×1000、390×844、320×740**で確認しました。

- 非blank canvas：desktop700×905/非白sample7,407、mobile326×421/1,660。fixture観測でgolden値ではない。
- page2→3、125% zoom、unknown1、範囲外99の警告/1復帰。
- Escape/close focus復帰/native trap、mobile左右0/390、320幅でtitle/control内包。screenshots目視。
- 模擬403は注入本文を出さずretryでpage2。
- worker/font同一origin200、正しいJS MIME、CSP違反0/外部originなし。range無効時PDF.js初metadata probeのERR_ABORTEDは想定動作。

Range/multipart、ETag/update、safe error、MIME/署名/size、前/途中cancel、cleanup/枠返却、無効UI、focus/page/zoom/retry、同一origin/worker/CSP/proxy、合成chat→PDFをtestしました。
**2026-10-23最終local結果**はbackend **508成功（配信追加56）**、frontend **223成功/既存11 skip + launcher3**（viewer22/proxy1追加）、TypeScript/build/Ruff lint/変更format/audit **報告脆弱性0**でした。HEAD200/Range206 `%PDF-`/stale409/conditional304/page2/nonblank/CSP0はsynthetic loopbackだけです。
当時infraは**16成功/1失敗**で、未変更example japaneastとtest eastusの不一致を隠しませんでした。全repository validator未実行、旧test_logging_config.py残件あり。実Azure配信/container Nginx/実日本語複雑PDF受入は未認定でした。後日修正・受入は現行検証記録と分けます。

<a id="1-stabilize-response-parsing"></a>
### 当初計画1：応答parseの安定化

recognized output/call関連とsize/depth/countを狭く検証し、generic IDの再帰昇格を禁止します。synthetic不正/未知型/call不一致/複数call/非文字列/過長/未完了/曖昧をtestし、SDK extraも迂回させません。raw contentをfixture/logへ置かず、gateは無関係payloadからverified mappingを作らないことでした。実観測1件を将来format保証にしません。

<a id="2-resolve-sources-through-search"></a>
### 当初計画2：Searchでのsource解決

固定endpoint/indexでdirect key lookup、必要fieldだけ、正確key/固定Storage検証、全候補を比較して異pageを混ぜず、title/similarity/chunk順/offset推定を禁止します。単PDF複数pageはpage未指定、PDF自体不明ならbuttonなし、enrichment失敗で回答を捨てません。独立上限と単/複数PDF・重複title・missing/stale/errorの保守的結果をgateにしました。

<a id="3-establish-document-access-before-cloud-enablement"></a>
### 当初計画3：cloud前の文書access

既定false、固定Search/Storage/転送制限、既存SDK、backendへSearch Reader/container Blob Readerだけを予定し、Contributor/定義readは不要としました。Blob403はallowlisted code/role/networkで診断し、operator成功とruntime MIを区別します。
**当時**はcustomer VNet/private Blob DNSを推奨案とし、環境置換/subnet/cost/rollbackをreview、既存環境のin-place対応を仮定しませんでした。service endpointは別案、public開放/0/SAS/ACA trusted仮定で回避しない条件です。現行標準は後に承認したidentity-mode非VNetで、このVNet案は運用手順ではありません。原本開示は回答以上の公開なのでcorpus owner承認、権利混在版は別認証/ACLが前提です。

<a id="4-stream-the-pdf-safely"></a>
### 当初計画4：安全な配信

当初は非buffer stream案でしたが、**実装はheader前temp stagingで置換**しました。固定account/署名/MIME/size、GET/HEAD/200/単Range206/416、If-Range/ETag条件、generic inline/no-store/nosniff、上限/cancel/安全errorを要求しました。Nginx timeout/bufferingを検証し、ETagだけで索引と現原本の一致を保証しません。強い鮮度保証にはsource hash/version索引と別の承認再索引計画が必要でした。

<a id="5-add-the-viewer-within-the-existing-ui"></a>
### 当初計画5：既存UIへのviewer追加

自作renderer/iframeでなくpinしたpdfjs-dist・local assets、必要最小CSP・external action/eval禁止、既存icon/style/test、desktop/mobile modalとloading/error/stale/retry/page/zoom/close/focusを予定しました。superseded load/render/taskを破棄し、browser保存なし、text layer/accessibilityは別reviewとしました。

<a id="6-validate-and-roll-out"></a>
### 当初計画6：検証と段階導入

既存testを拡張し、新service境界だけfocused moduleを追加します。SSRF/encoding/他container/不正ID/曖昧/上流/Range/版/cancel/limits/log privacy/mobile/focus/Blob直link禁止を確認し、pytest/Ruff/frontend/build/infra/利用可能な全validatorとdesktop/mobile screenshot/canvas pixel/worker/font/CSP/overlapをgateにしました。
段階はlocal mock → 承認local Blob → 承認infra → runtime MI/network → flag付きsandbox → owner受入、rollbackはflag無効でchat維持です。**初期計画時点**には新UI/browser受入はなく、上記実装記録は後日結果です。

<a id="remaining-gates-and-definition-of-ready"></a>
## 当時の残gate

Blob403、runtime MI権限/経路、tool対応/JSON形状、既存11 skip適用性、実物理page/鮮度、原本公開と費用/infra承認を残しました。syntheticで着手できても、対応gate前に正確page/cloud可用をsign-offしません。個人/文書認可なしのPoCを混在機密corpusへ広げず、ID/category/flagを権利とみなしません。これは**当時**の残件で、現時点の実施範囲は[検証記録](validation-results.md)を優先します。

<a id="references"></a>
## 参照

Windowsの当時のNode/npmは`C:\tools`で、明示pathまたはprocess PATHで使用しました。調査時にinstall/依存更新はしていません。

- [Foundry Search tool](https://learn.microsoft.com/en-us/azure/foundry/agents/how-to/tools/ai-search)
- [Layout page metadata](https://learn.microsoft.com/en-us/azure/search/cognitive-search-skill-document-intelligence-layout)
- [Storage trusted service](https://learn.microsoft.com/en-us/azure/storage/common/storage-network-security-trusted-azure-services)
- [API検証範囲](api-verification.md)
- [ローカル開発](local-development.md)
