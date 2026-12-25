# Shared Basic authentication

[日本語](basic-auth.md) | English

The deployed Nginx frontend requires one shared ID/password over ACA HTTPS. The
browser supplies its native login dialog. The SPA, assets, category/chat APIs and
PDF GET/HEAD/Range requests share this gate. Only exact `/health` is anonymous;
its response contains no application data. Frontend ingress has no source-IP restrictions.
Nginx removes `Authorization` before proxying normal APIs to the internal backend.

When diagnostics is enabled, `/diagnostics` and `/api/diagnostics` require separate
credentials with a different username. Normal credentials do not authorize
diagnostics, and diagnostics credentials do not authorize chat. Shared static
JS/CSS assets accept either credential. Only the diagnostics API forwards its
Basic header so the backend can independently verify it. There is no navigation
link from chat, but the unlinked URL is not the security boundary.

The current [Actions workflow](../.github/workflows/README.en.md) enables diagnostics
and requires `DIAGNOSTICS_AUTH` as well as `FRONTEND_AUTH`, both cost-12 bcrypt
lines. Diagnostics uses `DIAGNOSTICS_BASIC_AUTH_SECRET` through secure Bicep/ACA
inputs, not deployment JSON. The masked initializer below can generate a separate
credential; its output uses the normal process variable, so transfer it securely
and clear that variable rather than accidentally replacing the app credential.

This is not individual identity, MFA, document authorization, a user quota or an
enterprise login system. Everyone holding the shared credentials accesses the
same corpus. Other eligible workloads in the ACA environment may reach the
internal backend; Basic authentication does not secure that separate boundary.
Local Vite and direct local backend development are **not authenticated**. Keep
them on loopback; do not expose them through tunnels or network-wide bindings.

## Entra ID mode (instead of Basic authentication)

`"FrontendAuthMode": "entra"` in the deployment configuration (the value in the
shared [config/deploy.json](../config/deploy.json)) switches the frontend to
Container Apps built-in Entra ID authentication only. Nginx no longer asks for the
shared Basic login; instead it returns 401 for every request except exact `/health`
that lacks the platform-injected `X-MS-CLIENT-PRINCIPAL-ID` header. Bicep manages
the authentication settings (redirect unauthenticated users to sign-in, exclude
only `/health`) and the provider secret `microsoft-provider-authentication-secret`,
so redeployment keeps both. No portal step is needed.

- `pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/deploy.json`
  (no username/password) creates this environment's own app registration
  `<environment>-frontend-auth` (single tenant; any user in the tenant can sign
  in) and a 6-month client secret, then registers the sign-in callback after
  provisioning. Your Azure CLI user must be allowed to register applications.
- Only `FRONTEND_AUTH_MODE`, `ENTRA_CLIENT_ID` and `ENTRA_TENANT_ID` (not secrets)
  are saved to azd; the secret stays in process memory. Retries reuse the same
  registration and the running app's secret.
- The app registration is **outside the resource group**. After deleting the
  group, delete it with `az ad app delete --id <ENTRA_CLIENT_ID>` (printed when
  deployment completes). The secret expires after 6 months; redeploy before then.
- `Invoke-AppDeploy` also updates an existing environment, rereading the existing
  provider secret in-process. Supply `ENTRA_CLIENT_SECRET` in the process
  environment only to rotate it.
- Do not redeploy in `basic` mode after enabling Entra authentication only in the
  portal: Bicep replaces the app's secret list, deleting the provider secret and
  breaking sign-in.
- Entra mode rejects `-Username`/`-Password` and diagnostics (Basic-only), and an
  Entra-mode environment cannot be switched back to Basic.
- Readiness verifies the Entra settings (enabled, only `/health` excluded, client
  ID and secret name) and that anonymous requests receive 401 or a Microsoft
  sign-in redirect.

## First configuration and deployment

### Supply credentials when deploying

After the documented CLI authentication and Python deployment setup, install the
locked frontend dependencies (Node.js 22.13+ is required for local hashing), then
run from the repository root with a copied configuration whose `FrontendAuthMode`
is `basic` or omitted (the shared `config/deploy.json` uses Entra mode instead):

```powershell
npm ci --prefix ./apps/frontend --ignore-scripts --no-audit --no-fund
pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/config.local.json -Username 'myuser' -Password '<your-16-or-more-character-password>'
```

Replace the placeholder; do not use it as a password. Both parameters must be
provided together. The username starts with an ASCII letter/digit and contains
1-64 letters, digits, dots, underscores or hyphens. The password must have at least
16 characters, at most 72 UTF-8 bytes and no control characters. Values are used
exactly as supplied, not trimmed. Validation happens before configuration/cloud
operations; no credential prompt is introduced in configuration-file mode.

**Command-line exposure:** the deployment command itself contains your plaintext
password, which can be visible in shell history, process listings and recording
tools. The script cannot prevent this. Prefer the masked manual initializer below
when this exposure is unacceptable. In automated environments, securely injecting
`FRONTEND_BASIC_AUTH_SECRET` avoids putting plaintext in the deployment command.
The existing hashing helper receives plaintext through stdin only, never its
child-process arguments. Plaintext parameters are cleared from the bound settings
before configuration loading; only the bcrypt cost-12 result continues in memory.

**The password cannot be recovered from its hash.** No password/hash is saved in
deployment JSON, resolved configuration, azd settings, workflow outputs or logs.
Only the selected username/hash is passed transiently to the existing secure Bicep
parameter and stored in the frontend ACA Secret. Provisioning also retains that
Secret on an internal bootstrap frontend, without injecting it into the public
quickstart image. This allows a failed upload/indexing stage to be retried safely.

**No password, username or hash is printed by deployment**, including at the end.
Credentials are no longer automatically generated or displayed. Keep your chosen
password in an approved password manager. Disable terminal/session recording and
never place credentials in configuration files or logs.

Credential selection is the same locally and in CI: explicit username/password
parameters take precedence over a validated process `FRONTEND_BASIC_AUTH_SECRET`,
which takes precedence over authorized reuse of the existing frontend ACA Secret.
Missing new-deployment credentials fail clearly without generating any or prompting.
Providing explicit credentials intentionally supplies the credentials to deploy;
omit them to preserve an existing Secret. No automatic rotation feature is added.

For retry/update, pass the **printed resolved configuration path**, not the original
auto-name configuration. A typical command (replace the filename with the actual
printed path) is:

```powershell
pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/resolved/<printed-filename>.json
```

The saved names identify the same deployment, and its stored hash is reused
unchanged. Resolved files include non-secret `ResolvedConfiguration: true` metadata
so even an attempt that failed before local environment creation cannot silently
select replacement credentials. No credentials are generated or displayed.
If the original attempt failed **before any frontend Secret was stored**, or an
existing Secret is missing/unreadable/invalid, retry without supplied credentials
fails rather than replaces it. Supply the original username/password again, or
the original securely retained `FRONTEND_BASIC_AUTH_SECRET` where available;
never assume an existing plaintext password can be recovered. An explicitly
supplied process credential is validated unchanged when CLI credentials are omitted.
This feature adds **no rotation switch or rotation configuration**.

### Existing manual initialization (still supported)

Use PowerShell 7, Node.js 22.13+ and the frontend dependencies
(`npm ci --prefix apps/frontend`). This alternative avoids plaintext command arguments.
Never send the ID/password through chat,
environment files, source control, Vite variables or logs. Disable terminal/session
recording while entering credentials. Run these commands yourself at the repository
root; both the ID and passwords use masked terminal prompts:

```powershell
. ./scripts/common.ps1
Initialize-FrontendBasicAuth
Invoke-AppDeploy -EnvironmentName '<existing-environment>' -Service frontend
Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET
```

If Node is not on PATH, pass `-NodePath 'C:\tools\node.exe'` to initialization.
The ID starts with an ASCII letter/digit and permits letters, digits, dot,
underscore and hyphen, up to 64 characters. Use a unique random password of at
least 16 characters, at most 72 UTF-8 bytes, without control characters. Enter
the same password twice. bcrypt cost 12 is generated with `bcryptjs`; plaintext
is sent to that local child only over standard input, not its command line.

The resulting `ID:bcrypt-hash` is held in the PowerShell process as
`FRONTEND_BASIC_AUTH_SECRET`. Bicep receives a `@secure()` parameter, stores it as
the ACA Secret `frontend-basic-auth`, and exposes it to Nginx using `secretRef`.
Do not use `azd env set` for this value. It is not a public output or build input.
At startup the hook validates one strict credential line, creates directory
`/tmp/nginx-auth` with mode 0700 and file `users` with mode 0600 as UID 101, then
unsets the secret before Nginx starts. Missing/malformed credentials stop startup.
There is no authentication-disable switch or default login.

The infrastructure-only official bootstrap image is internal-only and is not the application. An
application image cannot be deployed without the secure parameter. Do not treat
a healthy bootstrap image as an authenticated application release.

## Subsequent deployment and rotation

`Invoke-AppDeploy` for frontend/all and the full `deploy.ps1` pipeline recover
the existing selected frontend's Secret into process memory when no explicit hash
is present. They restore prior process state on success or failure. Operators need
permission to list that application's secret values. Backend-only deployment does
not read the frontend Secret. Full deployment still uploads/indexes documents;
use frontend-only deployment for an authentication change.

For a separately reviewed root-only provision, preserve the live images first and
wrap provisioning with the same helper:

```powershell
Sync-AppImageSettings -EnvironmentName '<existing-environment>'
$values = Get-AzdValues '<existing-environment>'
Invoke-WithFrontendBasicAuth -Values $values -Action {
    $null = Invoke-Azd -Arguments @('provision', '--environment', '<existing-environment>', '--no-prompt') -Operation 'Provision with retained authentication'
}
```

For rotation, initialize a new ID/password and deploy the frontend again, then
clear the process variable. Updating an ACA Secret alone does not restart existing
replicas. Verify that the newest revision is ready and the old password returns
401 before calling rotation complete. Do not roll back to a pre-authentication image.
Browser Basic credentials may remain cached until the browser profile/session is
closed or its authentication cache is cleared; there is no reliable in-app logout.

## Verification

Anonymous and incorrect credentials must receive 401 with
`WWW-Authenticate: Basic realm="Knowledge Assistant"` for `/`, assets, `/api`, category/chat APIs
and PDF GET/HEAD/Range. `/health` alone must return 200 `ok`. Correct credentials
must load the application, assets and categories, permit chat, and preserve PDF
HEAD and Range 206. Perform positive checks directly in the browser or a terminal
using `Get-Credential` and PowerShell `-Authentication Basic -Credential`, with
verbose/debug tracing disabled. Never paste or print Basic headers.

Run the local credential and runtime checks without deploying:

```powershell
pwsh -NoProfile -File ./scripts/validate.ps1 -ScriptsOnly
pwsh -NoProfile -File ./scripts/tests/frontend-auth.tests.ps1 -HashIntegration
npm test --prefix ./apps/frontend -- tests/runtime-config.test.ts
```

`-HashIntegration` uses installed local Node.js/bcryptjs, sends synthetic
credentials through stdin, and prints only assertion results, never credentials.
With Docker available, execute the real-image test:

```powershell
docker build --target auth-test -f apps/frontend/Dockerfile apps/frontend
```

The test uses fixed, non-production fixtures and checks actual Alpine Nginx bcrypt,
permissions, unauthorized responses, authenticated HTML/assets, stripped upstream
credentials and PDF HEAD/Range with verified local upstream TLS. The final
`production` stage inherits only `runtime`, not test certificates/tools/config.
An ACR `--target auth-test --no-push` build can run the same check without Docker.

Nginx access logs are disabled and its server error log is restricted to `crit`
to avoid logging the shared username and request paths on authentication failures.
This trades away per-request frontend diagnostics. Platform/service audit logs
still require independent retention and access review. Basic auth has no lockout
or distributed rate limit. Without an IP perimeter, anyone holding the credentials
can access the shared corpus from any network; anonymous clients can attempt
authentication and reach `/health`. Review [the release boundaries](security.en.md)
and [rollout/rollback checks](operations.en.md#frontend-ip-restriction-removal).