# サンプルPDF一覧

原本フォルダーには**日本語PDF 4件**があります。旧英語の福利厚生・就業方針サンプル6件は**2026-10-26**にローカルから削除しました。PDF.jsで開けること・以下のページ数・先頭ページtextを確認した記録です。全ページ、真正性、利用権、検索品質、回答可能性の認証ではありません。

| ファイル | bytes | ページ |
| --- | ---: | ---: |
| [AI事業者ガイドライン（第1.1版）本編.pdf](../sample-data/AI事業者ガイドライン（第1.1版）本編.pdf) | 1,884,697 | 40 |
| [モデル就業規則について_厚生労働省.pdf](../sample-data/モデル就業規則について_厚生労働省.pdf) | 1,043,604 | 94 |
| [第一生命_ニュースリリース_AI-OCR基盤更改_20260428.pdf](../sample-data/第一生命_ニュースリリース_AI-OCR基盤更改_20260428.pdf) | 712,028 | 2 |
| [第一生命_ニュースリリース_デジタルバディ導入_20260828.pdf](../sample-data/第一生命_ニュースリリース_デジタルバディ導入_20260828.pdf) | 937,597 | 3 |

upload前に出典・利用権・機密性・適合性を確認してください。filename・抽出textは再配布権の根拠になりません。画面の質問候補も検証済み回答ではありません。

<a id="replacing-an-existing-deployed-corpus"></a>
## 既存文書群の置換

ローカル削除ではremote Blob・索引データは消えません。uploaderもremoteにしかないファイルを保持するため、4件のuploadだけでは新文書限定といえません。
subscription・azd環境・container・索引・旧6件の正確なBlob keyと、所有・同時writer・他アプリ参照を事前承認してください。旧Blobと旧Search recordは別々の削除手順が必要です。container/索引全体の削除、Blob削除によるSearch自動削除、暗黙のdeletion detection・index resetを前提にしません。
承認したcleanup後にupload・Search設定・新索引検証を行い、新4 URLの存在と旧6 URLの不存在を確認します。抽出・embedding・回答には料金がかかります。冒頭のPDF確認ではAzure削除・upload・再索引・有料回答検証を実施していません。

<a id="suggested-verification-questions"></a>
## 確認用の質問

承認した移行後に、まずカテゴリ未選択、次に各対象カテゴリで同じ質問を送ります。

| 対象 | 質問 | 確認点 |
| --- | --- | --- |
| ガイドライン | AI事業者ガイドライン第1.1版の公表日と策定主体を教えてください。 | 1ページの日付・省庁と引用PDF/ページを比較 |
| 就業規則 | モデル就業規則は何年何月版で、どの省庁が作成したものですか。 | 1ページの版・省庁を比較 |
| AI-OCR | AI-OCR基盤更改で利用するAzureサービスを教えてください。 | 一般知識でなくreleaseのservice名と比較 |
| デジタルバディ | デジタルバディは生涯設計デザイナーのどの業務を支援しますか。 | releaseの業務記述と比較 |

回答ごとに引用・解決済みpreviewページ・全文・ページ数を確認します。不明ページを推測しません。ローカルparse成功は日本語検索の成功証明ではありません。旧調査時のSIMPLE queryに関する制約と、現行のhybrid検索を混同しないでください。

<a id="migration-checklist"></a>
## 移行チェック

[配置](deployment.md)・[運用](operations.md)に従い、移行はcheckoutと別の明示承認操作として扱います。

1. 対象を固定し、旧key・metadataをbackupします。同時upload/indexingを止め、indexer idleを待ちます。
2. `rag_uploader`・`rag_environment`・ETagを確認し、承認した旧base BlobだけをETag保護・確認付きで削除します。snapshot/versionは保持し、所有・権限・競合エラーで停止します。
3. 正確な旧URLに対応する`chunk_id`を別途削除し、batchごとの個別statusと最終0件を確認します。カテゴリ/title wildcard、indexer reset、索引再作成を使いません。
4. 選択環境で`upload-documents.ps1`と`configure-search.ps1`を実行し、新4 URL・カテゴリ・正の物理ページと旧URL不存在を確認します。日本語URLは実際のpercent encodingを照合し、indexer successだけで済ませません。現行CU索引の再利用・新規取り込み条件は運用資料に従います。
5. ローカルbackendを再起動してカテゴリを再読込するか、既存環境のimageを更新します。PDF preview設定/RBACも記録・再確認します。手動設定はrevision更新で維持されない場合があります。カテゴリ変更だけで新インフラやカテゴリ別Agentは不要です。
6. 各カテゴリ有無で質問し、原本・ページ・カテゴリ越境・旧引用不存在を確認します。顧客情報を入力せず、TLS/firewallを緩めません。

Storage/Searchのcleanupは非transactionalで自動rollbackもありません。途中失敗で停止し、不完全な文書群を提供しません。抽出・embedding・推論・remote buildには料金がかかります。この一覧確認では移行を実行していません。

<a id="what-ingestion-does-with-them"></a>
## uploadの動作

[upload-documents.ps1](../scripts/upload-documents.ps1)はローカル原本treeの`.pdf`を再帰走査し、相対path・大小文字・空白を保って`/`区切りのBlob keyにします。link/reparse point・PDFなしを拒否し、認証付きuploadを使います。公開Blob/SASは使いません。
metadataは`sha256`・`rag_uploader`・`rag_environment`・`category`です。hashとカテゴリが両方一致ならskip、変更は所有一致keyだけをETag保護で置換し、無関係な既存Blobは拒否します。ローカルにないremoteファイル・索引recordは削除しません。

<a id="category-assignments"></a>
## カテゴリ割り当て

[category-map.json](../sample-data/category-map.json)は大小文字を区別する正確な相対PDF pathからカテゴリへ対応付けます。

```json
{
   "モデル就業規則について_厚生労働省.pdf": "人事・労務",
   "AI事業者ガイドライン（第1.1版）本編.pdf": "ガバナンス",
   "第一生命_ニュースリリース_AI-OCR基盤更改_20260428.pdf": "システム",
   "第一生命_ニュースリリース_デジタルバディ導入_20260828.pdf": "システム"
}
```

| 対象 | 保存値・表示名 | 読み取り互換の旧ID |
| --- | --- | --- |
| 就業規則 | 人事・労務 | `hr_labor`, `manuals` |
| ガイドライン | ガバナンス | `governance`, `common` |
| release 2件 | システム | `systems`, `faq` |

未割り当ての将来PDFはcatalog先頭の`ガバナンス`になります。filenameから分類されると考えず明示設定してください。有効値は[共通catalog](../apps/backend/src/category_catalog.json)と`GET /api/categories`にあります。不明ID・非文字列・ローカルPDFと不一致keyはAzure操作前に停止します。分類は運用者のmetadataで、内容から推定しません。
APIは日本語名だけを受け付け、一覧の`id`と`name`は同じ値です。検索filterは日本語名と対応する旧ID 2つを含み、生成時も日本語へ正規化します。互換読み取りだけでは既存Azureデータは変更されません。
旧Layout pipelineではfilterable/retrievableな`category`（`Edm.String`）を`/document/category`から各chunkへ投影しました。Blob custom metadataはHTTP headerなのでUTF-8カテゴリをURL encodeし、indexerの`urlDecode` field mappingで戻します。別IDではなく通信encodingです。[field mappingの仕様](https://learn.microsoft.com/en-us/azure/search/search-indexer-field-mappings#advanced-field-mapping-scenarios)を参照してください。
旧ID変更やカテゴリ欠落の同hash PDFも同じ所有・ETag保護で再uploadし、更新時刻により再処理を促します。抽出・embedding料金が再発し得ます。field追加だけでは旧recordは埋まらず、verifierは旧・欠落・不明カテゴリを拒否します。remoteだけの旧PDFは別途承認したmetadata/再処理移行が必要で、未所有Blob取得・reset・索引作り直しは行いません。

現行CU方式は物理ページへ分割・抽出・再結合し、原本URL/title/category/pageを復元します。[運用](operations.md)に従って新規・再利用を判断してください。旧資料の「索引後にAgent設定」「`search.in` tool template更新」は旧管理Agent方式の条件で、現行Planner/Search/Writerには不要です。カテゴリ別Agent版や新環境変数も不要で、カテゴリfilterはACLではありません。
title・URL・pageはpipeline/source metadataで、この一覧のPDF内容解析から生成するわけではありません。旧Layoutの`locationMetadata.pageNumber`も歴史的な由来です。索引page metadataだけで全引用のページ解決は保証されず、引用cardもdownload権限を与えません。文字offsetはページ番号ではありません。[構成](architecture.md)・[安全性](security.md)も参照してください。