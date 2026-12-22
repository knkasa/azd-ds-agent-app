# monitoring

[main.bicep](main.bicep)は、保持期間30日、リソースコンテキストによるログアクセス、1日1 GBの取り込み上限を持つLog Analytics workspaceを作成します。
Container Apps環境がプラットフォーム接続に必要とする共有キーはARM内で読み取り、Secretとして出力しません。

取り込み上限は利用料金の上限保証ではありません。全体の前提は[インフラ構成と契約](../../README.md)を参照してください。
