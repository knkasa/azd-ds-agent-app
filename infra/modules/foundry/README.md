# foundry

[main.bicep](main.bicep)はCognitive Servicesの安定版API `2026-07-01`を使い、次を定義します。

- システム割り当てマネージドIDを持つAIServices S0 accountとproject。
- Entra IDのみの認証。Searchのproject接続は作成しません。
- 版を明示した2つのモデル配置。

チャットのモデル名・版は必須です。埋め込みはルートで`text-embedding-3-small`、版`1`、Standard SKUを既定とします。モデルの書込みは直列化します。

[roles.bicep](roles.bicep)は、project MIに親account上のFoundry Userを割り当てます。Searchのaccount grantは作成しません。既存のSearch接続・grantも自動削除せず、旧PDF／Search utility向けには別途準備が必要です。
backend MIにはproject上のFoundry Agent ConsumerとAzure AI User（`53ca6127-db72-4b80-b1b0-d745d6d5456d`）、配置実行者にはproject上のFoundry Userを割り当てます。
Azure AI Userの割り当てには既存の`foundryUserRoleId`を再利用します。
Bicep自体はAgentを作成しません。現行のPlanner・Writerはアプリ内で作成します。詳細は[権限とインフラ契約](../../README.md)を参照してください。
