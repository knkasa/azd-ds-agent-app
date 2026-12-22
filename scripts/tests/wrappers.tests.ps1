#requires -Version 7.0
# Real process wrappers, but only harmless local Node processes. No Azure calls or writes.
. (Join-Path $PSScriptRoot '../common.ps1')
# Exercise masking/log formatting while replacing only the final filesystem boundary.
$script:nativeTestLogs = [Collections.Generic.List[object]]::new()
function Write-NativeLogFile {
    param([string]$Path, [string]$Text)
    $script:nativeTestLogs.Add(@{ Path = $Path; Text = $Text })
}
Assert-Command node
$success = Invoke-Native -Command node -Arguments @('-e', "process.stdout.write('local-ok'); process.exit(0)") -Operation 'Local wrapper success test'
if ($success.ExitCode -ne 0 -or $success.Output -cne 'local-ok') { throw 'Native success exit code/output was lost.' }
if ($script:nativeTestLogs.Count -ne 0) { throw 'Successful native commands must not produce failure logs.' }
$json = Invoke-Native -Command node -Arguments @('-e', 'process.stdout.write("{\"ok\":true}"); process.stderr.write("warning-only\n")') -Operation 'JSON stdout with stderr test'
if (($json.Output | ConvertFrom-Json).ok -ne $true -or $json.Output.Contains('warning-only')) { throw 'Native stderr contaminated JSON stdout.' }
$failure = Invoke-Native -Command node -Arguments @('-e', 'process.exit(7)') -Operation 'Local wrapper failure test' -AllowFailure
if ($failure.ExitCode -ne 7 -or -not $failure.Contains('FailureMessage') -or -not $failure.Contains('LogPath')) { throw 'Native nonzero exit code/diagnostic was lost.' }
if ($script:nativeTestLogs.Count -ne 1 -or $failure.LogPath -notmatch '[\\/]scripts[\\/]logs[\\/]local-wrapper-failure-test-\d{8}T\d{13}Z\.log$') { throw 'Allowed failures must retain a timestamped masked log for retry exhaustion.' }
$threw = $false
try { $null = Invoke-Native -Command node -Arguments @('-e', 'process.stderr.write("argument-error\n"); process.exit(7)') -Operation 'Expected local failure' }
catch {
    $threw = $true
    if ($_.Exception.Message -notmatch 'argument-error' -or $_.Exception.Message -notmatch 'Full masked log:.*\.log' -or
        $_.Exception.Message -notmatch 'Last 30 lines \(masked\):') { throw 'Thrown native failure lacks stderr, log path, or diagnostic tail.' }
}
if (-not $threw) { throw 'Native wrapper did not fail on a nonzero exit.' }
$long = Invoke-Native -Command node -Arguments @('-e', 'for (let i=0;i<45;i++) process.stdout.write(`line-${String(i).padStart(2,"0")}\n`); process.exit(2)') -Operation 'Long output test' -AllowFailure
$tail = ($long.FailureMessage -split "Last 30 lines \(masked\):`n", 2)[1]
if (($tail -split "`n").Count -ne 30 -or -not $tail.StartsWith('line-15') -or -not $tail.EndsWith('line-44') -or
    -not $script:nativeTestLogs[$script:nativeTestLogs.Count - 1].Text.Contains('line-00')) { throw 'Failure tail must contain exactly the final 30 lines, while the log retains all output.' }

$fakeSecrets = @('same-length-one', 'same-length-two', 'quote"secret-value', 'query-signature', 'header-secret', 'primary-value', 'plain-key-value', 'uri-password', 'private-key-content')
$diagnosticText = @'
opaque values: same-length-one same-length-two quote\"secret-value
Authorization: Bearer header-secret
https://example.test/file?sv=1&sig=query-signature
https://user:uri-password@example.test/path
{"primaryKey":"primary-value","key":"plain-key-value"}
-----BEGIN PRIVATE KEY-----
private-key-content
-----END PRIVATE KEY-----
'@
$masked = Protect-NativeDiagnostic -Text $diagnosticText -SensitiveValues $fakeSecrets[0..2]
foreach ($secret in $fakeSecrets) { if ($masked.Contains($secret)) { throw 'A synthetic credential survived diagnostic redaction.' } }
$previousSecret = $env:NATIVE_WRAPPER_TEST_KEY
try {
    $env:NATIVE_WRAPPER_TEST_KEY = 'opaque-environment-value'
    $masked = Protect-NativeDiagnostic -Text 'opaque-environment-value'
    if ($masked.Contains($env:NATIVE_WRAPPER_TEST_KEY)) { throw 'Environment key values must be masked even without field labels.' }
}
finally { $env:NATIVE_WRAPPER_TEST_KEY = $previousSecret }
$credential = Invoke-Native -Command node -Arguments @('-e', 'process.stdout.write("opaque-first\nopaque-second\n"); process.stderr.write("credential warning\n"); process.exit(2)', '--', 'get-access-token') -Operation 'Credential output test' -AllowFailure
$credentialLog = $script:nativeTestLogs[$script:nativeTestLogs.Count - 1].Text
if ($credentialLog -match 'opaque-first|opaque-second' -or $credential.FailureMessage -match 'opaque-first|opaque-second') { throw 'Credential stdout must be masked independently of stderr ordering.' }
$argumentFailure = Invoke-Native -Command node -Arguments @('-e', 'process.stderr.write(process.argv.slice(1).join(" ")); process.exit(2)', '--', '--client-secret', 'opaque-argument-value') -Operation 'Secret argument output test' -AllowFailure
if ($script:nativeTestLogs[$script:nativeTestLogs.Count - 1].Text.Contains('opaque-argument-value') -or
    $argumentFailure.FailureMessage.Contains('opaque-argument-value')) { throw 'An echoed secret CLI argument survived diagnostic masking.' }
$missing = Invoke-Native -Command 'nonexistent-native-wrapper-fixture-539991' -Arguments $null -Operation 'Nonstarting process test' -AllowFailure
if ($missing.ExitCode -ne -1 -or -not $missing.Contains('FailureMessage') -or $ErrorActionPreference -ne 'Stop') { throw 'Process-start failure did not preserve diagnostics or restore error handling.' }
& {
    function Write-NativeLogFile { throw 'Synthetic unwritable log directory.' }
    $diagnostic = New-NativeFailureDiagnostic -Operation '../Unsafe operation' -ExitCode 2 -Output 'safe-error'
    if ($diagnostic.LogPath -notmatch '[\\/]logs[\\/]unsafe-operation-' -or $diagnostic.FailureMessage -notmatch 'Could not write masked log' -or
        -not $diagnostic.FailureMessage.Contains('safe-error')) { throw 'Log-write failure must preserve the original diagnostic and a safe attempted log path.' }
}
Invoke-LocalTool node @('-e', 'process.exit(0)') 'Local validation wrapper success'
$threw = $false
try { Invoke-LocalTool node @('-e', 'process.exit(7)') 'Expected validation failure' } catch { $threw = $true }
if (-not $threw) { throw 'Validation wrapper did not fail on a nonzero exit.' }

# Keep the real Invoke-Azd binder and Set-AzdValue; replace only the final process boundary.
function Invoke-Native {
    param([string]$Command, [string[]]$Arguments, [string]$Operation)
    if ($Command -cne 'azd' -or ($Arguments[0..4] -join '|') -cne ('--cwd|' + $script:RepositoryRoot + '|env|set|SERVICE_BACKEND_IMAGE_NAME')) {
        throw 'Unexpected process boundary in empty-image binder regression.'
    }
    $script:capturedArguments = $Arguments
    return @{ ExitCode = 0; Output = '' }
}
Set-AzdValue 'test' 'SERVICE_BACKEND_IMAGE_NAME' ''
$legacy = $PSVersionTable.PSVersion -lt [version]'7.3'
if (-not $legacy) { $legacy = $PSNativeCommandArgumentPassing -eq 'Legacy' }
$expected = if ($legacy) { '""' } else { '' }
if ($script:capturedArguments[5] -cne $expected) { throw 'Empty image could not traverse the real azd parameter binder.' }
Assert-PublicEgressCidr '8.8.8.8/32'
foreach ($invalid in @('10.0.0.1/32', '172.16.0.1/32', '192.168.1.1/32', '127.0.0.1/32',
    '100.64.0.1/32', '203.0.113.4/32', '224.0.0.1/32', '8.0.0.0/5')) {
    $threw = $false
    try { Assert-PublicEgressCidr $invalid } catch { $threw = $true }
    if (-not $threw) { throw 'Unsupported public Storage firewall range was accepted.' }
}
Write-Host 'Local wrapper, masked diagnostics, empty-image binder and public-egress regressions passed. Log writes mocked; no Azure calls or files written.'