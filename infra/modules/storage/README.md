# storage

[main.bicep](main.bicep)はAPI `2025-01-01`でStorageV2 Standard LRSと非公開の原文書コンテナを作成します。公開Blob・共有キーを無効化し、HTTPS/TLS 1.2を必須にします。
既定の`networkAccess=identity`は公開ネットワーク接続を許可しますが、BlobへのアクセスにはEntra ID/RBACが必要です。匿名公開や閉域接続ではありません。
追加環境やプラットフォーム管理の`ME_...`グループを作らず、VNet非接続のContainer AppsからPDFを読み取れる構成です。

ルートで`STORAGE_NETWORK_ACCESS=restricted`を指定すると、firewallの既定をDenyにし、信頼済みAzureServicesの例外と明示した運用者・subnet規則を使います。`/31`は展開し、`/32`は単一アドレスとして設定します。
同一リージョンのAzureクライアントは公開送信元IP規則を使えず、このモードのbackendには承認済みのVNet経路が必要です。Search向けの信頼済みサービス例外はContainer Appsへ適用されません。

旧名のルート入力`ALLOWED_FRONTEND_IP_CIDR`はStorage専用です。restrictedでは必須、identityでは省略可能です。identityで空なら主運用者規則を追加せず、指定済み規則と追加Storage規則は保持します。これらの値からフロントエンドのingress規則は作りません。

[roles.bicep](roles.bicep)はbackendのMIにBlob Data Reader、配置実行者にBlob Data Contributorを割り当てます。いずれも**原文書コンテナの範囲**です。SearchのBlob grantは作成せず、既存grantも自動削除しません。
どちらのネットワークモードでも、共有キー・公開コンテナ・SASリンクや広いRBACを有効化しません。
詳細は[セキュリティと配置の契約](../../README.md)を参照してください。
