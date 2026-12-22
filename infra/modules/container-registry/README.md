# container-registry

[main.bicep](main.bicep)はACR Basicを作成します。管理者アクセスを無効化し、Container AppsがマネージドIDでイメージを取得できるようARM audience認証を有効化します。

[roles.bicep](roles.bicep)は、フロントエンドとバックエンドのIDに`AcrPull`だけを割り当てます。レジストリのパスワードを生成・出力しません。
azdによるDockerリモートビルドには、アプリIDではなく配置実行者の権限を使います。
全体の前提は[インフラ構成と契約](../../README.md)を参照してください。
