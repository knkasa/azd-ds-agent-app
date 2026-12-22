# container-apps

Container Appsの安定版API `2025-07-01`、Consumption profile、0〜2 replicas、0.5 CPU / 1Giを使います。診断有効時のbackendは最低1 replicaです。

**現行ルートは同じ配置コマンドでBenefit Searchを配置し、追加mode flagは不要です。** [azure.yaml](../../../azure.yaml)はbackendに`project: .`・[Dockerfile.preview](../../../apps/backend/Dockerfile.preview)・`context: .`を使い、frontend経路は変更しません。Foundry/model・Storage・Search以外のRBAC/outputは残し、Search資源・接続・grantは作りません。アプリはCSV→SQLite→MCP検索で、PDF/CU/Search索引処理を呼びません。既存Searchを自動削除せず、別途削除するまでの課金や資源・モデル・build等の費用は残ります。

- [identities.bicep](identities.bicep)：backend/frontend別のユーザー割り当てID。
- [environment.bicep](environment.bicep)：Log Analyticsへ接続する管理環境。
- [backend.bicep](backend.bicep)：内部HTTPS ingress、ID、Foundry・CSV/SQLiteの環境変数。
- [frontend.bicep](frontend.bicep)：IP制限なしのHTTPS、共有Basic認証、server proxyの接続先。bootstrapは内部限定。
- [settings.bicep](settings.bicep)：共通health probeと検証済みHTTP scale。

backend/frontendは、対応するパラメーターファイルを持つazdのBicep service入口でもあります。初期quickstartは80 `/`です。実imageへの切替時はbackend 8000のreadiness `/ready`・startup/liveness `/health`、frontend 8080 `/health`へimage・port・probeをまとめて変更します。command/argsは上書きしません。
再provisionではazdの公開済みイメージ参照を維持します。RBACの定義はACA作成に先行します。詳細は[bootstrap・契約・制約](../../README.md)を参照してください。

backendは`AZURE_AI_PROJECT_ENDPOINT`・`CHAT_MODEL_DEPLOYMENT_NAME`と、ユーザー割当MIのclient IDである`AZURE_CLIENT_ID`、分析入力 `/app/data`／DB `/app/data/sales.db`／ジョブ `/app/data/analysis-jobs`を受け取ります。非rootの書込先を使い、HTTP起動時に3つの売上CSVをSQLiteへ取り込みます。`/ready`はSQLite検査、`/health`は生存確認で、モデル疎通検査ではありません。
ルートの配置後検査は実revision/image/probe・これらの環境設定と非空MI client ID GUID、HTTPS frontend health／Basic保護を照合し、Foundry/model等のdata endpointへ要求しません。認証付きHTML/JSと日本語chatの有料機能受入は別途手動確認です。frontendに`/ready` proxyや`/api/ready`はありません。

<a id="retrieval-runtime-settings"></a>
## 検索の実行時設定

ルートprovisionとazd backend serviceの両方が、選択したチャット配置とCSV/DB pathを渡します。Search endpoint／index・query／semantic／取得件数の環境変数・Bicep parameterは削除済みで、残存azd値もservice配置で読みません。旧JSONのSearch項目はroot CLIが警告付きで無視し、新しい確定設定へ残しません。旧PDF／Search utilityの必要設定・権限は別途準備します。端末だけの一時変数・Portal編集を配置の正としないでください。

| 環境変数 | 既定値 |
| --- | --- |
| `PDF_PREVIEW_ENABLED` | `false`。現行ルートはtrueを拒否しfalse固定 |

Storageの名前は決定的な資源名から導きます。SDK payload logging・GenAI tracingはfalseを維持します。
`AZURE_CLIENT_ID`はbackendのユーザー割り当てMIのclient IDで、運用者のローカルCLI IDではありません。カテゴリは検索filterでありACLではありません。

backendには原containerのStorage Blob Data Readerを付与し、Foundry projectのAzure AI User・Agent Consumerを維持します。Search grantは作成・削除しません。
アプリだけの配置前に、承認済みインフラ変更で権限を適用してください。revision更新だけではgrantできず、Blob RBACはfirewall・閉域接続条件を回避しません。[運用手順](../../../docs/operations.md)を参照してください。

<a id="administrator-diagnostics"></a>
## 管理者診断

**現行ルートとActionsは診断無効です。** orchestratorは`DIAGNOSTICS_ENABLED=false`に固定し、`DIAGNOSTICS_AUTH`を要求しません。以下は保持しているBicepの診断機能を別途レビューして利用する場合の契約で、現行配置の有効機能ではありません。ルート・service入口の両方に、通常用と異なるIDのsecureな`DIAGNOSTICS_BASIC_AUTH_SECRET`があります。
Secretを`azd env set`や配置JSONへ保存しないでください。backendには生成したworkspace ID・backend名を渡し、最低1 replicaを維持します。
provisionでworkspaceのLog Analytics Readerと非公開診断containerのBlob Data Contributorを追加します。serviceだけの配置ではgrantできません。
Nginxは独立認証する診断APIに限りAuthorizationを転送します。状態・要約の保持とbackground計算・ログ照会・Blob・モデル料金は[診断運用](../../../docs/operations.md#診断ダッシュボード)を参照してください。
