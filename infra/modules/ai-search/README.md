# ai-search

旧PDF／Search用途の独立モジュールです。現行ルートのBenefit Search配置からは呼ばれません。旧utilityに必要なSearch資源・権限・Foundry接続は別途準備してください。既存資源・grantを自動削除する変更ではありません。

Azure AI Searchの安定版API `2025-05-01`を使います。既定はBasicで、Freeは選択しません。partition・replicaは各1、セマンティック検索の課金オプションはfreeです。
システム割り当てマネージドIDを有効化し、ローカル認証を無効化します。基本のFoundry構成では公開接続を使います。

[main.bicep](main.bicep)がサービスを定義し、[roles.bicep](roles.bicep)が次の権限を割り当てます。

- Foundry accountのMI：必要な2つのContributorロール。
- Foundry projectのMI：Search Index Data ReaderとSearch Service Contributor。
- 配置実行者：Search Service ContributorとSearch Index Data Reader。

projectのprincipalはFoundryモジュールの出力を使うため、projectとSearchの作成後にロールを割り当てます。既存のaccount権限は維持します。
index・skillset・indexerの作成は後続スクリプトによるデータプレーン操作です。全体の前提は[インフラ構成と契約](../../README.md)を参照してください。
