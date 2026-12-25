# GitHub Actionsによる配置

日本語（現行配置） | [English：旧PDF RAG参照](README.en.md)。現行の配置条件は本資料を優先します。

通常のAzure配置は **Deploy Benefit Search** を手動実行します。定義のファイル名は[deploy-rag.yml](deploy-rag.yml)のままです。このリポジトリに設定済みの認証・Secretsを利用する運用を基本とします。
push、PR、スケジュールによる自動配置はありません。ワークフローはリソースを削除しません。
**Foundry／モデル・Storage等の資源、配置・リモートビルドにはAzure料金が発生し得ます。** 新しいSearch資源・接続・grantは作りません。既存Searchは自動削除されず、別途明示承認した削除まで課金されます。Storage・embeddingも削除しません。推論をしない配置もゼロ課金保証ではありません。

この資料は現行ファイルに基づく手順です。設定済みという運用上の前提は、実際のSecrets・Azure権限・モデル対応をこの資料の作成時に検証したという意味ではありません。
同じルートorchestratorが現行ショッピングアプリを配置し、追加mode flagは不要です。旧RAG専用という説明は無効です。旧RAGソース・Dockerfile・単独PDFユーティリティは保持しますが、このWorkflowからは呼びません。

## 新規配置

実装は[deploy-rag.yml](deploy-rag.yml)、新規配置の設定は[config/deploy.json](../../config/deploy.json)です。

> **注意:** 共有の`config/deploy.json`は`"FrontendAuthMode": "entra"`（ローカル配置向けのEntra IDモード）です。このWorkflowはBasic認証と診断画面を有効化するため、そのままでは資格情報の検証で（Azureの変更前に）停止します。Workflowで配置する場合は`FrontendAuthMode`を`basic`にした設定を使ってください。Entra IDモードにはアプリ登録の作成権限も必要です。

1. 配置設定のサブスクリプション、リージョン、モデルの名前・版・SKU・容量、費用、クォータを確認します。モデルが使えることと、希望する容量が確保できることは別です。
2. `ModelsVerified: true`の承認、`ProvisionPageContainer: false`・`pdfPreviewEnabled: false`、CU model設定がないことを確認します。旧true設定・非空CU modelはAzureログイン前に拒否します。
3. GitHubの「Actions」で **Deploy Benefit Search** を開き、「Run workflow」を選びます。通常は`main`です。別ブランチ・タグは既存OIDC信頼設定で許可されたものだけを使います。
4. 新規配置では次の入力で実行します。

| 入力 | 新規配置の指定 |
| --- | --- |
| `resolved_config_run_id` | 空欄 |
| `resolved_config_run_attempt` | `1` |

5. 実行結果と保存済み設定artifactを確認します。配置後は正しいBasic資格情報で日本語chat／9列表を別途確認します。モデルを呼ぶ機能受入は承認が必要な有料手動試験で、自動healthには含みません。

**現在の設定は`AutoGenerateNames: true`のため、run IDを空欄にするたび新しい環境・リソースグループを作成します。**
新規配置の失敗後に単に「Re-run」を押しても、元の設定を自動で復元しません。同じ環境への再実行は次節に従ってください。

## 同じ環境への再実行

配置途中で失敗しても、作成済みリソースは残ります。自動ロールバック・削除はありません。
ワークフローは非秘密の確定済みJSONだけを`rag-resolved-<run_id>-<run_attempt>`というartifact名で7日間保存します。保存前に失敗した場合はartifactがないことがあります。

1. 元の実行URLの`/actions/runs/`以降にある数値run IDと、artifactを保存したattemptを確認します。画面の実行通し番号とは異なります。
2. artifactが利用可能で、元のattemptが完了済みであることを確認します。失敗という結論でも、完了済みであれば再実行元にできます。
3. 「Run workflow」で元の実行と同じブランチ・タグ名を選びます。コミットが進んでいても構いませんが、異なるref名は拒否されます。
4. `resolved_config_run_id`へ元のrun ID、`resolved_config_run_attempt`へartifactを保存したattemptを指定します。

再実行は保存済みJSONをそのまま使います。最新の配置設定とのマージ、名前の再生成、artifact取得失敗時の新規配置への切り替えは行いません。
新しい再実行も、その実行ID・attemptで入力JSONを保存するため、続けて同じ対象を再実行できます。
同じ環境の名前を保つ機能であって、旧イメージへ戻す機能ではありません。
同じBasic資格情報を使い、`FRONTEND_AUTH`を変更する場合は明示的なrotationとして扱います。ローカルCLIでも同じusername/passwordを再利用し、異なる値を明示すると優先されます。

**旧PDFのartifactは自動移行しません。** trueのPDF/container設定や非空CU modelは拒否されます。レビュー済みの[ローカル移行コピー](../../docs/deployment.md#旧pdf確定設定の移行)で具体的なsubscription・region・環境名・RG・`DeploymentId`と`ResolvedConfiguration: true`・`AutoGenerateNames: false`を保持し、PDF設定をfalse、CU modelを除去して同じ対象を更新します。Workflowにartifact編集・差し替え入力はありません。回復のために新規入力へ戻したり、共有自動命名設定をblind再実行したりしないでください。

### 再実行元の検査

- 元の実行は同じリポジトリの`workflow_dispatch`で、対象ワークフローのパスとref名が一致する必要があります。
- PR、fork、別ワークフロー、別ref、未完了attempt、元の実行を検査できない場合は停止します。
- artifactは通常のJSONファイル1件だけで、その他の項目を含められません。
- `ResolvedConfiguration: true`、`AutoGenerateNames: false`、確定済み環境名・グループ名・`DeploymentId`が必要です。
- artifactの欠落・期限切れ・複数ファイル・不正設定はAzureログイン前に停止します。

元の実行メタデータの参照とartifact取得には、ワークフローの自動`github.token`を使います。追加PATは不要です。
取得した認証状態・ログ・Secretはartifactへ保存しません。

## 実行する処理

GitHub-hosted `windows-latest`上で、PowerShell、Azure CLI、Python 3.12、azd、Bicepと必要な依存を準備します。
[setup-deployment.ps1](../../scripts/setup-deployment.ps1)の配置用Python依存だけを準備し、page処理用依存・`pypdf`は導入しません。細かなツールの固定版は[ワークフロー定義](deploy-rag.yml)を参照してください。
アプリはACRでリモートビルドするため、手元のDockerやNode.jsの導入はこの実行方式には不要です。

処理順は、入力・設定確認 → CLI認証 → 権限・対象確認／live image復元 → インフラ構築 → アプリ配置 → 正常性確認です。
配置スクリプトには`-ConfigFile`を渡します。対話入力やブラウザログインは行いません。
`azd provision`は1回、アプリは`azd deploy --all`で配置します。ジョブの上限は120分です。
リポジトリ単位で同時配置を制御し、後続実行の開始により配置途中の実行を自動キャンセルしません。

backendは[ルートmanifest](../../azure.yaml)の`project: .`・[Dockerfile.preview](../../apps/backend/Dockerfile.preview)・`context: .`を使用し、frontend経路は変更しません。Foundry account/project・chat/embeddingモデル、StorageとSearch以外のroles/outputは構築・保持しますが、Search資源・接続・grantとPDF列挙・upload・Search設定／索引作成・CU probeは実行しません。旧Search設定は警告付きで読み取り、実効値・新しいresolved artifactから除外します。CSVはHTTP起動時にSQLiteへ取り込み、MCPで検索します。旧PDF／Search utilityはこのWorkflowから独立し、別途Search資源・権限が必要です。
backendのreadinessは8000 `/ready`でSQLiteを検査し、liveness／startupは`/health`です。配置後検査は実image／最新ready revision／probe、Foundry project／chat設定・backend MI client ID・CSV/DB path、frontend HTTPS health／Basic Secret参照・401 challengeを確認します。Foundry／モデル・Language・Search・Storageのdata endpointへ要求せず、認証付きHTML/JS・日本語chatの機能受入は別です。`/ready`はfrontendへproxyせず、`/api/ready`もありません。
表示名を変えても、同じ定義path、retry producer/ref検証、`rag-resolved-<run_id>-<run_attempt>` artifactと7日保持、`deploy-rag-${{ github.repository }}` concurrency契約は維持します。

## PDF／CU入力の扱い

| 配置設定 | 現行ルートでの条件 |
| --- | --- |
| `contentUnderstandingModelName`／`contentUnderstandingModelDeploymentName` | 大文字別名を含め削除または空。非空は拒否 |
| `ProvisionPageContainer`／`pdfPreviewEnabled` | JSON booleanの`false`または省略。`true`は拒否 |

共有設定のsubscription・region・モデル／capacity・承認・自動命名は維持しています。ルートは残存azd `CONTENT_*`を実効値へ取り込まず、`PDF_PREVIEW_ENABLED`はfalseに固定します。`DIAGNOSTICS_ENABLED`はこのWorkflowが明示的に`true`を渡した場合だけ有効になり、残存azd値では有効化されません。PDF utilityは別途承認する単独手動操作で、このWorkflowにはCU取り込み・probe・resume入力がありません。

## 認証と別環境への導入

通常の実行では既存設定を利用します。別リポジトリへの複製、信頼対象refの変更、Secret変更時は運用責任者が次を確認してください。

| リポジトリSecret | 内容 |
| --- | --- |
| `AZURE_CLIENT_ID` | 既存のフェデレーション用サービスプリンシパルのclient ID |
| `AZURE_TENANT_ID` | 対象テナント |
| `AZURE_SUBSCRIPTION_ID` | JSONと一致する対象サブスクリプション |
| `FRONTEND_AUTH` | `username:bcrypt-hash`形式、cost 12。平文パスワードではない |
| `DIAGNOSTICS_AUTH` | 診断ダッシュボード用。同じ形式・cost 12で、`FRONTEND_AUTH`とは異なるusername |

Azure側にはOIDC信頼、配置・グループ作成・RBAC割り当て・ACRリモートビルド権限とprincipal object ID照会権限が必要です。
subscription Owner、またはsubscription Contributor＋全role assignmentを許可する権限相当が必要で、Contributor単独では不足します。
`RegisterProviders: true`の場合はプロバイダー登録権限も必要です。ワークフローはこれらの事前権限・信頼設定を作成しません。
GitHub Environmentによるsubjectへの変更は行いません。issuer・subject・audienceは実際の信頼設定と一致させます。

Azure CLIとazdは同じclient/tenantで別々に認証します。azdの更新可能なGitHub認証だけではAzure CLIの短命なassertionを更新できません。
ラッパーは各Azure CLI操作前に更新時期を確認し、前回から2分または期限60秒前の早い方で新しいassertionを取得します。期限切れ失敗時の強制更新は1回です。
更新失敗は停止条件です。認証失敗をStorageの権限反映待ちとして繰り返しません。認証状態はrunner一時領域に隔離し、出力・artifactへ保存しません。

`FRONTEND_AUTH`は必要な配置ステップでのみ`FRONTEND_BASIC_AUTH_SECRET`として渡します。[Basic認証](../../docs/basic-auth.md)の変更・保管手順に従ってください。
必要なrepository Secretsは上表の`AZURE_*`3項目・`FRONTEND_AUTH`・`DIAGNOSTICS_AUTH`です。OIDC trustは必要ですがclient secretは使いません。`DIAGNOSTICS_AUTH`は`DIAGNOSTICS_BASIC_AUTH_SECRET`として配置ステップにだけ渡し、Azure認証の前に形式と`FRONTEND_AUTH`との別ID要件を検証します。資格情報・hashをJSON・artifact・ログへ記載しません。
共有Basic認証は個人認証・文書アクセス制御ではありません。
実chatにはFoundry modelとbackend MIの有効権限・quotaが必要です。サービスchatに旧RAGのLanguage PII検査を適用したとは扱わず、health成功も推論成功の証明ではありません。

Storageのrestrictedモードをhosted runnerへ自動開放しません。モデル・地域・クォータ・組織のActions利用制限とネットワーク経路も確認対象です。
配置設定・shopping health・Workflow・infra契約はオフライン検証済みですが、実Azure配置・モデル受入の証拠ではありません。過去の[検証記録](../../docs/validation-results.md)を現在の実配置証拠として読み替えません。
