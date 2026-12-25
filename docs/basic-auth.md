# 共有Basic認証

日本語 | [English・詳細な試験例](basic-auth.en.md)

Azure配置のNginxは、HTTPS上で共有ID・パスワードを要求します。ブラウザ標準の認証ダイアログを使い、Reactのログイン画面や保存トークンは追加しません。
通常画面、カテゴリ・質問API、PDFのGET/HEAD/Rangeを通常用の認証で保護します。匿名で利用できるのは完全一致の`/health`だけです。
診断機能を有効化した場合、`/diagnostics`と`/api/diagnostics`は異なるIDの診断用資格情報が必要です。通常用・診断用の資格情報は相互利用できず、共通の静的JS/CSS資産だけはどちらでも取得できます。
通常画面から診断へのリンクはありませんが、別URLであることは保護手段ではありません。Nginxの認証に加え、診断APIは転送された診断用Basic資格情報をbackendでも独立検証します。
**個人認証・MFA・文書単位のアクセス制御・利用者別クォータではありません。** 資格情報を知る人は同じ文書へ任意のネットワークからアクセスできます。
内部バックエンドに到達可能な別ワークロードとの信頼境界は、フロントエンドBasic認証とは別です。
ローカルVite・通常APIは未認証です。ループバックのまま利用し、トンネルや全インターフェースで公開しないでください。

## Entra IDモード（Basic認証の代わり）

設定ファイルの`"FrontendAuthMode": "entra"`（共有の[config/deploy.json](../config/deploy.json)の値）で、フロントエンドはContainer Appsの組み込みEntra ID認証だけを使います。
Nginxの共有Basic認証は無効になり、NginxはContainer Appsが付与する`X-MS-CLIENT-PRINCIPAL-ID`のない要求を、完全一致の`/health`以外すべて401で拒否します。
BicepがEntra認証設定（未認証時はサインインへリダイレクト、`/health`だけ除外）とプロバイダーシークレット
`microsoft-provider-authentication-secret`を管理するため、再配置しても設定・シークレットは消えません。ポータル操作は不要です。

- `pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/deploy.json`（ID／パスワードなし）で、環境専用のアプリ登録`<環境名>-frontend-auth`（単一テナント、テナント内の全ユーザーがサインイン可能）と6か月のクライアントシークレットを作成し、構築後にサインインのコールバックURLを登録します。Azure CLIのユーザーにアプリ登録の権限が必要です。
- azd環境には`FRONTEND_AUTH_MODE`・`ENTRA_CLIENT_ID`・`ENTRA_TENANT_ID`（秘密ではない値）だけを保存し、シークレットはプロセス内だけで扱います。再実行では同じアプリ登録と稼働中アプリのシークレットを再利用します。
- アプリ登録は**リソースグループ外**です。グループ削除後に`az ad app delete --id <ENTRA_CLIENT_ID>`で削除してください（配置完了時にコマンドを表示します）。シークレットは6か月で失効するため、それまでに再配置などで更新してください。
- 既存環境の更新は`Invoke-AppDeploy`でも行えます。既存のプロバイダーシークレットをプロセス内だけで読み直してBicepへ渡します。別のシークレットへ更新する場合だけ`ENTRA_CLIENT_SECRET`をプロセス環境で渡してください。
- ポータルでEntra認証を有効化しただけの`basic`モードのまま再配置すると、Bicepがシークレット一覧を置き換えるため、プロバイダーシークレットが削除されサインインが壊れます。
- Entra IDモードでは`-Username`/`-Password`と診断画面（Basic認証）を拒否し、Entra IDモードの環境をBasic認証へ戻すことはできません。
- 準備完了確認はEntra設定（有効化・`/health`だけ除外・クライアントID・シークレット名）と、匿名要求が401またはMicrosoftサインインへのリダイレクトになることを確認します。

## Actionsでの利用

通常の[GitHub Actions配置](../.github/workflows/README.md)は既存リポジトリSecretの`FRONTEND_AUTH`を使います。
値は`username:bcrypt-hash`形式の1行、bcrypt cost 12です。平文パスワードを登録する設定ではありません。
必要なステップでのみ`FRONTEND_BASIC_AUTH_SECRET`へ渡し、secureなBicepパラメーターからContainer Apps Secretへ保存します。
追跡JSON、確定設定artifact、azd環境、ビルド入力・ブラウザJavaScript・ログへ保存しません。
Benefit Searchの[初回構築](service-search-deployment.md#initial-provisioning)では、プロセス引数への露出を避けるため、
現在のOSユーザーだけがアクセスできる一時ディレクトリにARMパラメーターJSONを作成します。
ハッシュはsecureStringパラメーターで渡し、成功・失敗ともfinallyでファイル・一時ディレクトリを削除します。
強制終了時には削除が実行できない場合があるため、Actionsでは一時的なhosted runnerを使い、
ローカル実行時は必要に応じてOSの一時ディレクトリにある当該実行の`benefit-search-<GUID>`だけを確認してください。

既存RAG用Actionsと**Deploy Benefit Search**は診断機能も有効化するため、別の`DIAGNOSTICS_AUTH`が必要です。
Benefit Search専用プレビューの既定の更新・初回構築は診断を無効にするため、`DIAGNOSTICS_AUTH`は不要です。診断付きの更新Workflow（**Deploy Benefit Search preview with diagnostics (main)**、[手順](service-search-deployment.md#diagnostics-update)）には必要です。
診断用の値は同じ形式・cost 12で、通常用とは異なるIDを使います。
診断用は`DIAGNOSTICS_BASIC_AUTH_SECRET`として渡し、配置JSONには保存しません。別資格情報の準備にも下記ヘルパーを使えますが、結果は通常用の環境変数に入るため、承認済みSecret登録後に消去してください。

新規導入・Secret変更は運用責任者の承認を受けてください。ハッシュからパスワードは復元できず、配置は新しい資格情報の自動生成・表示を行いません。
既存のSecretが設定されているという運用上の前提と、今回その値を読み取って検証したかは別です。この資料作成時にSecretは読み取っていません。

## ローカルでの資格情報準備

初回のローカル配置や明示した資格情報変更では、Node.js 22.13以上とフロントエンド依存を用意します。
リポジトリのルートで依存を導入した後、ID・パスワードは利用者自身がマスクされた端末プロンプトへ入力してください。
チャット、設定ファイル、端末録画、ログ、スクリーンショットへ入力・出力しないでください。

```powershell
npm.cmd ci --prefix apps/frontend --ignore-scripts --no-audit --no-fund
. .\scripts\common.ps1
Initialize-FrontendBasicAuth
```

| 値 | 条件 |
| --- | --- |
| ID | 1〜64文字。ASCII英数字で開始し、英数字・`.`・`_`・`-`だけを使用 |
| パスワード | 16文字以上、72 UTF-8 bytes以下、制御文字なし。前後の空白は自動除去しない |
| 確認入力 | 同じパスワードを2回入力 |

NodeがPATHにない場合は`Initialize-FrontendBasicAuth -NodePath '<node-executable-path>'`を使えます。
平文はローカルハッシュ子プロセスの標準入力だけへ渡し、子プロセスの引数には入れません。
結果はPowerShellプロセスの`FRONTEND_BASIC_AUTH_SECRET`に保持します。表示したり`azd env set`へ渡したりしないでください。
その端末で[配置手順](deployment.md)を実行し、終了時に次を実行します。失敗時も消去してください。

```powershell
Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue
```

`deploy.ps1`には`-Username`/`-Password`のペア指定もありますが、平文がshell履歴・プロセス一覧に残り得るため通常は推奨しません。
実行スクリプトが値をログへ出さないことは、端末やOS側の露出を防ぐ保証ではありません。
Actions用Secretの登録・変更は承認済みのSecret管理手順で行い、ローカルの初期化がGitHub Secretを自動更新するとは考えないでください。

## 引き継ぎと変更

資格情報の選択は、明示CLIペア → 有効なプロセスハッシュ → 対象の既存フロントエンドSecretの順です。
CLI指定を省略するだけでは、プロセスハッシュがあれば既存Secretより優先します。保持するつもりの再配置ではプロセス値も確認してください。
存在しない・読めない・不正な既存Secretを自動置換しません。配置前にSecretを保存できなかった初回失敗では、元の資格情報を再供給する必要があります。

既存環境の再実行には確定済み設定を使います。新規自動生成設定を再利用して対象を増やさないでください。
通常のActionsは登録済み`FRONTEND_AUTH`を供給するため、既存ACA Secretのみに依存するローカル再配置とは条件が異なります。
ローカルで変更した後は、次のActionsで旧ハッシュへ戻らないようGitHub Secretも同じ承認済み値に整合させます。

資格情報だけを変更するローカルの例です。初回配置や文書更新には使いません。

```powershell
. .\scripts\common.ps1
Initialize-FrontendBasicAuth
try {
    Invoke-AppDeploy -EnvironmentName '<existing-environment>' -Service frontend
} finally {
    Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue
}
```

フロントエンドだけをリモートビルド・配置します。モデル・文書・バックエンドを変更しない操作ですが、ビルド料金は発生し得ます。
アプリだけの配置はRBAC更新の代わりにはなりません。既存Secret再利用には対象アプリのSecretを読む権限が必要です。
Secret値の更新だけで稼働中レプリカが自動再起動するとは限りません。新しいready revisionと新資格情報成功・旧資格情報拒否を確認してください。
ブラウザのBasic資格情報はキャッシュされ得ます。確実なアプリ内ログアウト機能はありません。

## 確認すること

- 匿名・誤資格情報では、画面・資産・API・PDFのGET/HEAD/Rangeが401とBasic challengeを返すこと。
- 完全一致の`/health`だけが匿名で200 `ok`になること。正常性の証拠とモデル利用成功を混同しないこと。
- 正しい資格情報では画面・カテゴリ・質問応答・引用・PDF表示、HEAD、Range 206が使えること。
- フロントエンドのHTTPS、Secret参照、内部バックエンド、Storage認証が維持されること。
- 変更後は旧パスワードが拒否され、次の配置でも認証が保持されること。

ブラウザまたは`Get-Credential`を使う端末で本人が確認します。Basicヘッダーやハッシュを表示しないでください。
非Azureの試験例は[英語資料](basic-auth.en.md#verification)、結果の扱いは[検証状況](validation-results.md)を参照してください。

## 保護範囲の限界

起動時にハッシュ形式を検査し、権限制限した一時認証ファイルを作成します。不足・不正値ならNginx起動を停止します。
認証済みイメージを未認証の初期quickstartへ戻さないでください。初期quickstartは内部公開限定です。
Nginxは通常APIへAuthorizationを渡しません。診断APIだけはbackendの独立認証のため転送します。アクセスログを無効化し、認証失敗時のユーザー名・パス出力を抑制します。
これはフロントエンドの個別要求診断を減らす選択です。プラットフォーム・モデルサービスの監査と保持は別途確認が必要です。
IP制限・ロックアウト・分散レート制限・文書ACLはありません。[セキュリティと公開条件](security.md)を確認してください。
