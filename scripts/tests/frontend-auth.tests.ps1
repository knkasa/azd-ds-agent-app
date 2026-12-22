#requires -Version 7.0
<#
.SYNOPSIS
Standalone strict offline frontend-authentication regression tests.
.DESCRIPTION
Default: real pure helpers, isolated mocks, no child processes or dependency requirements.
-HashIntegration additionally runs only local Node children, including the existing hash helper
and stdin-only bcrypt verification. Node and frontend bcryptjs must already be installed;
this suite never installs anything. Temporary JavaScript contains no credentials and is removed.
Only assertion labels/counts are printed, including on failure. Deployment orchestration belongs
to the separate main suite; this file never executes a deployment script or any cloud command.
#>
[CmdletBinding()]
param([switch]$HashIntegration)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../common.ps1')
$frontendAuthRealHash = ${function:Invoke-FrontendBasicAuthHash}
$frontendAuthRealGet = ${function:Get-FrontendBasicAuthSecret}
$frontendAuthSuite = @{
    Assertions = 0; Cases = 0
    TemporaryRoot = $null
    Failures = [Collections.Generic.List[string]]::new()
    Violations = [Collections.Generic.List[string]]::new()
    HostMessages = [Collections.Generic.List[string]]::new()
    Warnings = [Collections.Generic.List[string]]::new()
    FixtureHash = '$2b$12$' + ('A' * 53)
    FixturePassword = 'Synthetic-only-password-1234!'
    UsernameError = 'Username must start with an ASCII letter/digit and contain 1-64 letters, digits, dots, underscores or hyphens.'
    PasswordError = 'Password must contain at least 16 characters, at most 72 UTF-8 bytes, and no control characters.'
    CiNames = @('CI', 'GITHUB_ACTIONS', 'TF_BUILD', 'GITLAB_CI', 'JENKINS_URL', 'JENKINS_HOME',
        'BUILD_BUILDID', 'TEAMCITY_VERSION', 'CIRCLECI', 'TRAVIS', 'BITBUCKET_BUILD_NUMBER',
        'BUILDKITE', 'CODEBUILD_BUILD_ID', 'APPVEYOR', 'DRONE', 'HUDSON_URL', 'bamboo_buildKey')
}

function Assert-FrontendAuth {
    param([bool]$Condition, [string]$Message)
    $frontendAuthSuite.Assertions++
    if (-not $Condition) {
        $exception = [InvalidOperationException]::new('Frontend authentication assertion failed.')
        $exception.Data['FrontendAuthAssertion'] = $Message
        throw $exception
    }
}
function Deny-FrontendAuthBoundary {
    param([string]$Name)
    $frontendAuthSuite.Violations.Add($Name)
    throw 'Forbidden boundary in frontend authentication tests.'
}
# Default-deny even boundaries the SUT catches, and check the recorded violations afterwards.
function Invoke-Native { Deny-FrontendAuthBoundary 'native wrapper' }
function Invoke-LocalTool { Deny-FrontendAuthBoundary 'local tool wrapper' }
function Invoke-AzJson { Deny-FrontendAuthBoundary 'cloud read' }
function Invoke-Azd { Deny-FrontendAuthBoundary 'cloud developer CLI' }
function Write-NativeLogFile { Deny-FrontendAuthBoundary 'log write' }
function New-NativeFailureDiagnostic { Deny-FrontendAuthBoundary 'diagnostic logging' }
function Protect-NativeDiagnostic { Deny-FrontendAuthBoundary 'diagnostic masking' }
function Invoke-RestMethod { Deny-FrontendAuthBoundary 'REST request' }
function Invoke-WebRequest { Deny-FrontendAuthBoundary 'web request' }
function Read-Host { Deny-FrontendAuthBoundary 'unexpected prompt' }
function Assert-Command { Deny-FrontendAuthBoundary 'unexpected command prerequisite' }
function Invoke-FrontendBasicAuthHash { Deny-FrontendAuthBoundary 'unexpected hash child' }
function Get-FrontendBasicAuthSecret { Deny-FrontendAuthBoundary 'unexpected retained secret read' }
function Write-Host {
    param([object[]]$Object, [string]$Separator = ' ', [switch]$NoNewline)
    $frontendAuthSuite.HostMessages.Add(($Object -join $Separator))
}
function Write-Warning {
    param([string]$Message)
    $frontendAuthSuite.Warnings.Add($Message)
}
function Remove-FrontendAuthEnvironment {
    param([string]$Name)
    Remove-Item -LiteralPath "Env:$Name" -ErrorAction SilentlyContinue
}
function Get-FrontendAuthFailure {
    param([scriptblock]$Action)
    $frontendAuthFailureRecords = [Collections.Generic.List[object]]::new()
    $frontendAuthFailureResult = @{ Threw = $false; Message = ''; Rendered = ''; Records = $frontendAuthFailureRecords }
    try { & $Action *>&1 | ForEach-Object { $frontendAuthFailureRecords.Add($_) } }
    catch {
        $frontendAuthFailureResult.Threw = $true
        $frontendAuthFailureResult.Message = $_.Exception.Message
        $frontendAuthFailureResult.Rendered = $_ | Out-String
    }
    Assert-FrontendAuth $frontendAuthFailureResult.Threw 'expected failure is not silently accepted'
    Assert-FrontendAuth ($frontendAuthFailureRecords.Count -eq 0) 'expected failure emits nothing on any stream'
    return $frontendAuthFailureResult
}
function Assert-FrontendAuthPrivateFailure {
    param([System.Collections.IDictionary]$Failure, [string[]]$PrivateValues)
    $frontendAuthPrivateText = $Failure.Message + $Failure.Rendered +
        ($frontendAuthSuite.HostMessages -join "`n") + ($frontendAuthSuite.Warnings -join "`n")
    foreach ($frontendAuthPrivateValue in $PrivateValues) {
        Assert-FrontendAuth (-not $frontendAuthPrivateText.Contains($frontendAuthPrivateValue)) 'failure suppresses synthetic credentials and child diagnostics'
    }
}
function Assert-FrontendAuthNoDisplay {
    Assert-FrontendAuth ($frontendAuthSuite.HostMessages.Count -eq 0 -and $frontendAuthSuite.Warnings.Count -eq 0) 'credential selection emits no host messages or warnings'
}
function Reset-FrontendAuthResolver {
    param([hashtable]$InputValues = @{}, [bool]$Ci = $false, [string]$ReadMode = 'valid')
    Remove-FrontendAuthEnvironment 'FRONTEND_BASIC_AUTH_SECRET'
    foreach ($frontendAuthPolicyMarker in $frontendAuthSuite.CiNames) {
        if ($Ci) { [Environment]::SetEnvironmentVariable($frontendAuthPolicyMarker, 'true', 'Process') }
        else { Remove-FrontendAuthEnvironment $frontendAuthPolicyMarker }
    }
    $frontendAuthSuite.Resolver = @{
        Reads = 0; ReadMode = $ReadMode; ExpectedValues = $InputValues
        Secret = 'Retained.Exact-01:' + $frontendAuthSuite.FixtureHash
    }
    $frontendAuthSuite.HostMessages.Clear(); $frontendAuthSuite.Warnings.Clear()
}
$frontendAuthResolverReader = {
    param([System.Collections.IDictionary]$Values)
    $frontendAuthSuite.Resolver.Reads++
    Assert-FrontendAuth ([object]::ReferenceEquals($Values, $frontendAuthSuite.Resolver.ExpectedValues)) 'reuse receives the identical selected values dictionary'
    switch ($frontendAuthSuite.Resolver.ReadMode) {
        'denied' { throw ('PRIVATE_READ_DETAIL:' + $frontendAuthSuite.FixturePassword + $frontendAuthSuite.Resolver.Secret) }
        'missing' { throw 'Synthetic missing retained frontend secret.' }
        # The real retained reader validates before returning; do not make a mock bypass that contract.
        'invalid' { Assert-FrontendBasicAuthSecret ('invalid:' + $frontendAuthSuite.FixturePassword) }
    }
    return $frontendAuthSuite.Resolver.Secret
}
function Invoke-FrontendAuthCase {
    param([string]$Name, [scriptblock]$Action)
    $frontendAuthSuite.Cases++
    $frontendAuthSuite.HostMessages.Clear(); $frontendAuthSuite.Warnings.Clear()
    $frontendAuthSuite.Violations.Clear()
    Remove-FrontendAuthEnvironment 'FRONTEND_BASIC_AUTH_SECRET'
    $frontendAuthCaseRecords = [Collections.Generic.List[object]]::new()
    try {
        & $Action *>&1 | ForEach-Object { $frontendAuthCaseRecords.Add($_) }
        Assert-FrontendAuth ($frontendAuthCaseRecords.Count -eq 0) 'test emits no credentials or other unexpected stream output'
        Assert-FrontendAuth ($frontendAuthSuite.Violations.Count -eq 0) 'no external command, logging, network or unexpected prompt boundary was attempted'
        Microsoft.PowerShell.Utility\Write-Host "PASS: $Name"
    }
    catch {
        # Never render an unexpected exception, its invocation, captured streams or environment.
        $frontendAuthCaseLabel = $Name
        if ($_.Exception.Data.Contains('FrontendAuthAssertion')) {
            $frontendAuthCaseLabel += ': ' + [string]$_.Exception.Data['FrontendAuthAssertion']
        }
        $frontendAuthSuite.Failures.Add($frontendAuthCaseLabel)
        Microsoft.PowerShell.Utility\Write-Host "FAIL: $frontendAuthCaseLabel"
    }
}

$frontendAuthEnvironmentBackup = @{}
foreach ($frontendAuthEnvironmentName in @($frontendAuthSuite.CiNames) + @('FRONTEND_BASIC_AUTH_SECRET', 'NODE_OPTIONS', 'NODE_PATH')) {
    $frontendAuthEnvironmentBackup[$frontendAuthEnvironmentName] = @{
        Present = Test-Path -LiteralPath "Env:$frontendAuthEnvironmentName"
        Value = [Environment]::GetEnvironmentVariable($frontendAuthEnvironmentName, 'Process')
    }
}
$frontendAuthOriginalRoot = $script:RepositoryRoot
try {
    foreach ($frontendAuthEnvironmentName in $frontendAuthSuite.CiNames) { Remove-FrontendAuthEnvironment $frontendAuthEnvironmentName }
    # Do not let inherited Node preload/loader options alter local child behavior.
    Remove-FrontendAuthEnvironment 'NODE_OPTIONS'
    Remove-FrontendAuthEnvironment 'NODE_PATH'

    Invoke-FrontendAuthCase 'Removed generation and CI helpers are absent; resolver accepts explicit Secret only' {
        Assert-FrontendAuth (-not (Test-Path Function:New-FrontendBasicAuthCredentials)) 'removed credential generator is not defined or mocked back into existence'
        Assert-FrontendAuth (-not (Test-Path Function:Test-FrontendCIEnvironment)) 'removed CI detector is not defined or needed'
        Assert-FrontendAuth (-not (Test-Path Function:Assert-GeneratedCredentialDisplayAllowed)) 'removed credential-display guard is unavailable'
        $frontendAuthResolverParameters = (Microsoft.PowerShell.Core\Get-Command Resolve-DeploymentFrontendBasicAuth).Parameters
        Assert-FrontendAuth (($frontendAuthResolverParameters.Keys | Sort-Object) -join '|' -ceq 'ExistingDeployment|Secret|Values') 'resolver retains only values, existing-deployment and optional explicit-secret parameters'
        Assert-FrontendAuth (@($frontendAuthResolverParameters['Secret'].Attributes | Where-Object { $_ -is [Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -eq 0) 'explicit Secret is optional'
        Assert-FrontendAuthNoDisplay
    }

    # These same fixtures are checked against the real JavaScript helper under -HashIntegration.
    # Length means UTF-16 code units (JavaScript string.length), not Unicode scalar count.
    $frontendAuthAstral = [char]::ConvertFromUtf32(0x1F600)
    $frontendAuthSuite.ValidInputs = @(
        @{ Name = 'single ASCII letter ID'; Username = 'a'; Password = 'A' * 16; Units = 16; Bytes = 16 },
        @{ Name = 'single ASCII digit ID'; Username = '9'; Password = 'A' * 16; Units = 16; Bytes = 16 },
        @{ Name = 'maximum ASCII ID'; Username = 'A' + ('b' * 60) + '._-'; Password = 'A' * 16; Units = 16; Bytes = 16 },
        @{ Name = 'ASCII ID punctuation and case'; Username = 'Exact.Case_09-Z'; Password = 'A' * 16; Units = 16; Bytes = 16 },
        @{ Name = 'supplied CLI-style ASCII password'; Username = 'Cli.Exact-01'; Password = 'Supplied-CLI-' + ('X' * 19); Units = 32; Bytes = 32 },
        @{ Name = 'maximum ASCII password'; Username = 'Ascii.Maximum'; Password = 'A' * 72; Units = 72; Bytes = 72 },
        @{ Name = 'space-only password'; Username = 'Spaces.Only'; Password = ' ' * 16; Units = 16; Bytes = 16 },
        @{ Name = 'leading and trailing password spaces'; Username = 'Spaces.Exact'; Password = ' ' + ('A' * 14) + ' '; Units = 16; Bytes = 16 },
        @{ Name = 'two-byte Unicode minimum length'; Username = 'Unicode.Minimum'; Password = [string][char]0x00E9 * 16; Units = 16; Bytes = 32 },
        @{ Name = 'two-byte Unicode maximum bytes'; Username = 'Unicode.Two'; Password = [string][char]0x00E9 * 36; Units = 36; Bytes = 72 },
        @{ Name = 'three-byte Unicode maximum bytes'; Username = 'Unicode.Three'; Password = [string][char]0x754C * 24; Units = 24; Bytes = 72 },
        @{ Name = 'astral Unicode minimum UTF-16 length'; Username = 'Unicode.AstralMin'; Password = $frontendAuthAstral * 8; Units = 16; Bytes = 32 },
        @{ Name = 'astral Unicode maximum bytes'; Username = 'Unicode.AstralMax'; Password = $frontendAuthAstral * 18; Units = 36; Bytes = 72 },
        @{ Name = 'mixed Unicode just below byte limit'; Username = 'Unicode.Mixed71'; Password = ([string][char]0x754C * 23) + 'ab'; Units = 25; Bytes = 71 },
        @{ Name = 'mixed Unicode exact byte limit'; Username = 'Unicode.Mixed72'; Password = ([string][char]0x754C * 23) + 'abc'; Units = 26; Bytes = 72 },
        # Match the JS C0/DEL rejection set exactly, rather than broadening it to Unicode categories.
        @{ Name = 'Unicode outside the C0 and DEL rejection set'; Username = 'Unicode.Exact'; Password = ('A' * 15) + [char]0x0085; Units = 16; Bytes = 17 }
    )
    $frontendAuthSuite.InvalidInputs = @(
        foreach ($frontendAuthBadId in @(
            $null, '', ' ', (' ' * 16), ('A' * 65), '.InvalidId', '_InvalidId', '-InvalidId',
            'Invalid:Id', 'Invalid Id', ' InvalidId', 'InvalidId ', 'Invalid/Id', 'Invalid@Id',
            ('InvalidId' + "`n"), ('InvalidId' + "`r`n"), ('Invalid' + "`t" + 'Id'),
            ('Invalid' + [char]0x00E9), ([string][char]0xFF11 + 'InvalidId')
        )) { @{ Kind = 'Username'; Username = $frontendAuthBadId; Password = $frontendAuthSuite.FixturePassword } }
        foreach ($frontendAuthBadPassword in @(
            $null, '', (' ' * 15), ('A' * 15), ([string][char]0x00E9 * 15), ($frontendAuthAstral * 7),
            ('A' * 73), ([string][char]0x00E9 * 37), ([string][char]0x754C * 25),
            ($frontendAuthAstral * 19), (([string][char]0x754C * 24) + 'A')
        )) { @{ Kind = 'Password'; Username = 'Invalid.Password'; Password = $frontendAuthBadPassword } }
        foreach ($frontendAuthControl in @((0..31) + 127)) {
            @{ Kind = 'Password'; Username = 'Invalid.Control'; Password = ('A' * 16) + [char]$frontendAuthControl }
        }
    )

    Invoke-FrontendAuthCase 'Real input validator: exact ASCII, space, UTF-16 and UTF-8 acceptance boundaries' {
        foreach ($frontendAuthInput in $frontendAuthSuite.ValidInputs) {
            Assert-FrontendAuth ($frontendAuthInput.Password.Length -eq $frontendAuthInput.Units) ('fixture UTF-16 length: ' + $frontendAuthInput.Name)
            Assert-FrontendAuth ([Text.Encoding]::UTF8.GetByteCount($frontendAuthInput.Password) -eq $frontendAuthInput.Bytes) ('fixture UTF-8 byte length: ' + $frontendAuthInput.Name)
            $frontendAuthInputUsername = $frontendAuthInput.Username
            $frontendAuthInputPassword = $frontendAuthInput.Password
            Assert-FrontendBasicAuthInput -Username $frontendAuthInputUsername -Password $frontendAuthInputPassword
            Assert-FrontendAuth ($frontendAuthInputUsername -ceq $frontendAuthInput.Username -and $frontendAuthInputPassword -ceq $frontendAuthInput.Password) ('validator leaves supplied input exact: ' + $frontendAuthInput.Name)
        }
        Assert-FrontendAuthNoDisplay
    }

    foreach ($frontendAuthInputKind in @('Username', 'Password')) {
        Invoke-FrontendAuthCase "Real input validator: private $frontendAuthInputKind rejection, including blank and null" {
            foreach ($frontendAuthInput in $frontendAuthSuite.InvalidInputs | Where-Object Kind -CEQ $frontendAuthInputKind) {
                $frontendAuthInputFailure = Get-FrontendAuthFailure { Assert-FrontendBasicAuthInput -Username $frontendAuthInput.Username -Password $frontendAuthInput.Password }
                Assert-FrontendAuth ($frontendAuthInputFailure.Message -ceq $frontendAuthSuite[$frontendAuthInputKind + 'Error']) 'rejection gives only the exact static guidance, never interpolated input'
                # Empty/one-character rejected values can occur in ordinary guidance; exact-message
                # equality above checks those without a misleading substring privacy assertion.
                Assert-FrontendAuthPrivateFailure $frontendAuthInputFailure @($frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash, 'InvalidId', 'Invalid.Password', 'Invalid.Control')
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Real hash helper: missing Node fails privately without logs' {
        ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
        $frontendAuthMissingNode = @{ Calls = 0 }
        function Get-Command {
            [CmdletBinding()]
            param([string]$Name)
            $frontendAuthMissingNode.Calls++
            Assert-FrontendAuth ($Name -ceq 'frontend-auth-missing-node-fixture') 'only the explicit missing-Node lookup is attempted'
            throw ('PRIVATE_CHILD_DETAIL:' + $frontendAuthSuite.FixturePassword + $frontendAuthSuite.FixtureHash)
        }
        $frontendAuthHashFailure = Get-FrontendAuthFailure {
            Invoke-FrontendBasicAuthHash -Username 'fixture-user' -Password $frontendAuthSuite.FixturePassword -Confirmation $frontendAuthSuite.FixturePassword -NodePath 'frontend-auth-missing-node-fixture'
        }
        Assert-FrontendAuth ($frontendAuthMissingNode.Calls -eq 1 -and $frontendAuthHashFailure.Message -match '^Credential hashing failed\..*Helper output was suppressed\.$') 'missing Node returns only stable sanitized guidance'
        Assert-FrontendAuthPrivateFailure $frontendAuthHashFailure @('fixture-user', $frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash, 'PRIVATE_CHILD_DETAIL')
    }

    Invoke-FrontendAuthCase 'Real resolver: explicit Secret wins over environment and retained credentials, locally and in CI' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthCallerVariant in @('b', 'y')) {
                foreach ($frontendAuthPriorSecret in @($null, '', 'invalid-environment', ('Environment.Exact-01:' + $frontendAuthSuite.FixtureHash))) {
                    Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues @{ FRONTEND_APP_NAME = 'fixture-app' }
                    if ($null -ne $frontendAuthPriorSecret) { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $frontendAuthPriorSecret, 'Process') }
                    $frontendAuthPriorPresent = Test-Path Env:FRONTEND_BASIC_AUTH_SECRET
                    $frontendAuthCallerSecret = 'Explicit.Exact-01:' + $frontendAuthSuite.FixtureHash.Replace('$2b$', ('$2' + $frontendAuthCallerVariant + '$'))
                    $frontendAuthSelected = Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment -Secret $frontendAuthCallerSecret
                    Assert-FrontendAuth ($frontendAuthSelected -ceq $frontendAuthCallerSecret -and $frontendAuthSuite.Resolver.Reads -eq 0) 'explicit Secret is returned byte-for-byte without a retained read, regardless of CI markers'
                    Assert-FrontendAuth ((Test-Path Env:FRONTEND_BASIC_AUTH_SECRET) -eq $frontendAuthPriorPresent -and [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process') -ceq $frontendAuthPriorSecret) 'explicit selection never rewrites or removes the prior environment'
                    Assert-FrontendAuthNoDisplay
                }
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: invalid explicit Secret fails privately without environment or retained fallback' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthInvalidSecret in @($null, '', ' ', 'private-invalid-secret', ('Explicit.Exact-01:' + $frontendAuthSuite.FixtureHash + "`n"), ('bad:user:' + $frontendAuthSuite.FixtureHash))) {
                Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues @{ FRONTEND_APP_NAME = 'fixture-app' }
                $env:FRONTEND_BASIC_AUTH_SECRET = 'Environment.Exact-01:' + $frontendAuthSuite.FixtureHash
                $frontendAuthResolverFailure = Get-FrontendAuthFailure { Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment -Secret $frontendAuthInvalidSecret }
                Assert-FrontendAuth ($frontendAuthResolverFailure.Message -match '^A valid shared ID' -and $frontendAuthSuite.Resolver.Reads -eq 0) 'bound null, blank or malformed explicit Secret is rejected before every fallback'
                Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq ('Environment.Exact-01:' + $frontendAuthSuite.FixtureHash)) 'invalid explicit selection preserves the original valid environment'
                Assert-FrontendAuthPrivateFailure $frontendAuthResolverFailure @('Explicit.Exact-01', 'Environment.Exact-01', 'private-invalid-secret', $frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash)
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: valid environment remains exact and precedes reuse, locally and in CI' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthCallerVariant in @('b', 'y')) {
                foreach ($frontendAuthExistingFlag in @($false, $true)) {
                    Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues @{ FRONTEND_APP_NAME = 'fixture-app' }
                    $frontendAuthCallerSecret = 'Environment.Exact-01:' + $frontendAuthSuite.FixtureHash.Replace('$2b$', ('$2' + $frontendAuthCallerVariant + '$'))
                    $env:FRONTEND_BASIC_AUTH_SECRET = $frontendAuthCallerSecret
                    $frontendAuthSelected = Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment:$frontendAuthExistingFlag
                    Assert-FrontendAuth ($frontendAuthSelected -ceq $frontendAuthCallerSecret -and $env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthCallerSecret) 'valid environment username case and bcrypt variant remain exact'
                    Assert-FrontendAuth ($frontendAuthSuite.Resolver.Reads -eq 0) 'environment selection never reads or replaces retained credentials'
                    Assert-FrontendAuthNoDisplay
                }
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: invalid environment fails privately without reuse, locally and in CI' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthInvalidSecret in @('', ' ', 'private-invalid-environment', ('Environment.Exact-01:' + $frontendAuthSuite.FixtureHash + "`n"), ('bad:user:' + $frontendAuthSuite.FixtureHash))) {
                Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues @{ FRONTEND_APP_NAME = 'fixture-app' }
                [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $frontendAuthInvalidSecret, 'Process')
                $frontendAuthResolverFailure = Get-FrontendAuthFailure { Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment }
                Assert-FrontendAuth ($frontendAuthResolverFailure.Message -match '^A valid shared ID' -and $frontendAuthSuite.Resolver.Reads -eq 0) 'present empty or invalid environment never falls back to retained credentials'
                Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthInvalidSecret) 'invalid environment remains unchanged'
                Assert-FrontendAuthPrivateFailure $frontendAuthResolverFailure @('Environment.Exact-01', 'private-invalid-environment', $frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash)
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: existing app and partial retries reuse exactly once, locally and in CI' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthReuseInput in @(
                @{ Values = @{ FRONTEND_APP_NAME = 'fixture-app' }; Existing = $false },
                @{ Values = @{ FRONTEND_APP_NAME = 'fixture-app' }; Existing = $true },
                @{ Values = @{ AZURE_ENV_NAME = 'fixture-local' }; Existing = $true },
                @{ Values = @{ AZURE_RESOURCE_GROUP = 'fixture-group' }; Existing = $true },
                @{ Values = @{}; Existing = $true }
            )) {
                Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues $frontendAuthReuseInput.Values
                $frontendAuthSelected = Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment:$frontendAuthReuseInput.Existing
                Assert-FrontendAuth ($frontendAuthSelected -ceq $frontendAuthSuite.Resolver.Secret -and $frontendAuthSuite.Resolver.Reads -eq 1) 'existing app or explicit retry reuses its exact retained credential once'
                Assert-FrontendAuth (-not (Test-Path Env:FRONTEND_BASIC_AUTH_SECRET)) 'reuse does not persist its result into the process environment'
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: denied, missing and invalid retained credentials fail without replacement or display' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthReadMode in @('denied', 'missing', 'invalid')) {
                foreach ($frontendAuthRetryValues in @(@{ FRONTEND_APP_NAME = 'fixture-app' }, @{ AZURE_ENV_NAME = 'fixture-local' }, @{ AZURE_RESOURCE_GROUP = 'fixture-group' })) {
                    Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues $frontendAuthRetryValues -ReadMode $frontendAuthReadMode
                    $frontendAuthResolverFailure = Get-FrontendAuthFailure { Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues -ExistingDeployment }
                    Assert-FrontendAuth ($frontendAuthSuite.Resolver.Reads -eq 1) 'retained failure attempts exactly one read, never a fallback or retry'
                    Assert-FrontendAuth ($frontendAuthResolverFailure.Message -match '^Existing frontend credentials could not be retrieved or reused\.' -and $frontendAuthResolverFailure.Message -match 'cannot be recovered') 'retained failure gives only sanitized read-permission and irrecoverability guidance'
                    Assert-FrontendAuthPrivateFailure $frontendAuthResolverFailure @('Retained.Exact-01', $frontendAuthSuite.FixturePassword, $frontendAuthSuite.Resolver.Secret, $frontendAuthSuite.FixtureHash, 'PRIVATE_READ_DETAIL')
                    Assert-FrontendAuth (-not (Test-Path Env:FRONTEND_BASIC_AUTH_SECRET)) 'retained failure leaves process credentials absent'
                    Assert-FrontendAuthNoDisplay
                }
            }
        }
    }

    Invoke-FrontendAuthCase 'Real resolver: new missing credentials require both CLI inputs, with no generation or prompts in any environment' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthResolverReader
        function Initialize-FrontendBasicAuth { Deny-FrontendAuthBoundary 'unexpected manual initialization' }
        foreach ($frontendAuthResolverCi in @($false, $true)) {
            foreach ($frontendAuthNewValues in @(@{}, @{ AZURE_ENV_NAME = 'fixture-local' }, @{ AZURE_RESOURCE_GROUP = 'fixture-group' })) {
                Reset-FrontendAuthResolver -Ci $frontendAuthResolverCi -InputValues $frontendAuthNewValues
                $frontendAuthResolverFailure = Get-FrontendAuthFailure { Resolve-DeploymentFrontendBasicAuth -Values $frontendAuthSuite.Resolver.ExpectedValues }
                Assert-FrontendAuth ($frontendAuthResolverFailure.Message -ceq 'A new deployment requires both -Username and -Password, or FRONTEND_BASIC_AUTH_SECRET supplied securely. No credentials were generated and no provisioning was attempted.') 'new local and CI requests share the same explicit-input guidance'
                Assert-FrontendAuth ($frontendAuthSuite.Resolver.Reads -eq 0 -and -not (Test-Path Env:FRONTEND_BASIC_AUTH_SECRET)) 'missing new credentials cause no retained read or environment mutation'
                Assert-FrontendAuth (-not (Test-Path Function:New-FrontendBasicAuthCredentials)) 'missing input never creates a credential generator'
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Real retained-secret reader: exact fixture and malformed response rejection' {
        ${function:Get-FrontendBasicAuthSecret} = $frontendAuthRealGet
        $frontendAuthRetained = @{
            Reads = 0; Response = @(@{ name = 'frontend-basic-auth'; value = 'fixture-user:' + $frontendAuthSuite.FixtureHash })
            Values = @{ AZURE_RESOURCE_GROUP = 'fixture-group'; AZURE_LOCATION = 'fixture-region'; AZURE_SUBSCRIPTION_ID = '11111111-2222-3333-4444-555555555555'; FRONTEND_APP_NAME = 'fixture-app' }
        }
        function Invoke-AzJson {
            param([string[]]$Arguments, [string]$Operation)
            $frontendAuthRetained.Reads++
            Assert-FrontendAuth (($Arguments -join '|') -ceq 'containerapp|secret|list|--show-values|--name|fixture-app|--resource-group|fixture-group|--subscription|11111111-2222-3333-4444-555555555555') 'mock reader receives only the exact selected app and pinned target'
            return $frontendAuthRetained.Response
        }
        $frontendAuthSelected = Get-FrontendBasicAuthSecret $frontendAuthRetained.Values
        Assert-FrontendAuth ($frontendAuthSelected -ceq ('fixture-user:' + $frontendAuthSuite.FixtureHash) -and $frontendAuthRetained.Reads -eq 1) 'real reader preserves the fixture with one mocked read'
        Assert-FrontendAuthNoDisplay
        foreach ($frontendAuthMalformedResponse in @(
            @{ Items = @() }, @{ Items = @(@{ name = 'unrelated'; value = 'unused' }) },
            @{ Items = @(@{ name = 'frontend-basic-auth' }) },
            @{ Items = @(@{ name = 'frontend-basic-auth'; value = 'invalid' }) },
            @{ Items = @(@{ name = 'frontend-basic-auth'; value = 'invalid' }, @{ name = 'frontend-basic-auth'; value = 'invalid' }) }
        )) {
            $frontendAuthRetained.Response = $frontendAuthMalformedResponse.Items
            $frontendAuthRetained.Reads = 0
            $frontendAuthRetainedFailure = Get-FrontendAuthFailure { Get-FrontendBasicAuthSecret $frontendAuthRetained.Values }
            Assert-FrontendAuth ($frontendAuthRetained.Reads -eq 1) 'missing, invalid or duplicate retained credentials fail without a second read'
            Assert-FrontendAuthPrivateFailure $frontendAuthRetainedFailure @($frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash)
        }
        $frontendAuthRetained.Reads = 0
        $frontendAuthRetainedNoApp = $frontendAuthRetained.Values.Clone()
        $frontendAuthRetainedNoApp.Remove('FRONTEND_APP_NAME')
        $null = Get-FrontendAuthFailure { Get-FrontendBasicAuthSecret $frontendAuthRetainedNoApp }
        Assert-FrontendAuth ($frontendAuthRetained.Reads -eq 0) 'partial retry without an app stops before any read'
    }

    foreach ($frontendAuthPriorMode in @('present', 'empty', 'absent')) {
        foreach ($frontendAuthActionFails in @($false, $true)) {
            Invoke-FrontendAuthCase "Explicit Secret wrapper: prior $frontendAuthPriorMode, action failure $frontendAuthActionFails" {
                $frontendAuthWrapper = @{ Actions = 0; Secret = 'selected-user:' + $frontendAuthSuite.FixtureHash }
                if ($frontendAuthPriorMode -ceq 'present') { $env:FRONTEND_BASIC_AUTH_SECRET = 'prior-user:' + $frontendAuthSuite.FixtureHash }
                elseif ($frontendAuthPriorMode -ceq 'empty') { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', '', 'Process') }
                else { Remove-FrontendAuthEnvironment 'FRONTEND_BASIC_AUTH_SECRET' }
                $frontendAuthWrapperPrior = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
                $frontendAuthWrapperPresent = Test-Path Env:FRONTEND_BASIC_AUTH_SECRET
                $frontendAuthWrapperAction = {
                    $frontendAuthWrapper.Actions++
                    Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthWrapper.Secret) 'explicit selected Secret is visible only during the action'
                    if ($frontendAuthActionFails) { throw 'Synthetic action failure.' }
                }
                if ($frontendAuthActionFails) {
                    $frontendAuthWrapperFailure = Get-FrontendAuthFailure { Invoke-WithFrontendBasicAuth -Values @{} -Secret $frontendAuthWrapper.Secret -Action $frontendAuthWrapperAction }
                    Assert-FrontendAuth ($frontendAuthWrapperFailure.Message -ceq 'Synthetic action failure.') 'wrapper preserves the action failure'
                }
                else { Invoke-WithFrontendBasicAuth -Values @{} -Secret $frontendAuthWrapper.Secret -Action $frontendAuthWrapperAction }
                Assert-FrontendAuth ($frontendAuthWrapper.Actions -eq 1) 'explicit Secret does not read or regenerate and invokes its action once'
                Assert-FrontendAuth ((Test-Path Env:FRONTEND_BASIC_AUTH_SECRET) -eq $frontendAuthWrapperPresent -and
                    [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process') -ceq $frontendAuthWrapperPrior) 'wrapper restores exact prior environment value and presence on success or failure'
                Assert-FrontendAuthNoDisplay
            }
        }
    }

    Invoke-FrontendAuthCase 'Wrapper compatibility: implicit lookup and invalid explicit Secret' {
        $frontendAuthLegacyWrapper = @{ Reads = 0; Actions = 0; Secret = 'retained-user:' + $frontendAuthSuite.FixtureHash }
        function Get-FrontendBasicAuthSecret { $frontendAuthLegacyWrapper.Reads++; return $frontendAuthLegacyWrapper.Secret }
        $env:FRONTEND_BASIC_AUTH_SECRET = 'original-user:' + $frontendAuthSuite.FixtureHash
        $frontendAuthWrapperOriginal = $env:FRONTEND_BASIC_AUTH_SECRET
        foreach ($frontendAuthLegacyFailure in @($false, $true)) {
            $frontendAuthLegacyAction = {
                $frontendAuthLegacyWrapper.Actions++
                Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthLegacyWrapper.Secret) 'legacy wrapper uses the one retained lookup'
                if ($frontendAuthLegacyFailure) { throw 'Synthetic legacy action failure.' }
            }
            if ($frontendAuthLegacyFailure) { $null = Get-FrontendAuthFailure { Invoke-WithFrontendBasicAuth -Values @{} -Action $frontendAuthLegacyAction } }
            else { Invoke-WithFrontendBasicAuth -Values @{} -Action $frontendAuthLegacyAction }
            Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthWrapperOriginal) 'legacy wrapper restores its prior value'
        }
        Assert-FrontendAuth ($frontendAuthLegacyWrapper.Reads -eq 2 -and $frontendAuthLegacyWrapper.Actions -eq 2) 'legacy signature performs one read and one action per call'
        Assert-FrontendAuthNoDisplay
        foreach ($frontendAuthInvalidExplicit in @('', 'invalid', ('selected-user:' + $frontendAuthSuite.FixtureHash + "`n"))) {
            $null = Get-FrontendAuthFailure { Invoke-WithFrontendBasicAuth -Values @{} -Secret $frontendAuthInvalidExplicit -Action { $frontendAuthLegacyWrapper.Actions++ } }
            Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $frontendAuthWrapperOriginal -and $frontendAuthLegacyWrapper.Reads -eq 2 -and $frontendAuthLegacyWrapper.Actions -eq 2) 'invalid explicit Secret never falls back or runs the action and preserves prior environment'
        }
    }

    Invoke-FrontendAuthCase 'Initialize compatibility: three synthetic SecureString prompts and unchanged hash shape' {
        $frontendAuthPrompt = @{ Prerequisites = 0; Prompts = 0; Hashes = 0; Username = 'Prompt.User-01'; SecureInputs = [Collections.Generic.List[Security.SecureString]]::new() }
        function Assert-Command {
            param([string]$Name)
            $frontendAuthPrompt.Prerequisites++
            Assert-FrontendAuth ($Name -ceq 'frontend-auth-node-fixture') 'prompt helper preserves its explicit NodePath'
        }
        function Read-Host {
            param([string]$Prompt, [switch]$AsSecureString)
            Assert-FrontendAuth ($AsSecureString.IsPresent) 'all three prompts remain SecureString prompts'
            $frontendAuthPrompt.Prompts++
            Assert-FrontendAuth ($frontendAuthPrompt.Prompts -le 3) 'no extra prompts or automatic generation are added'
            $frontendAuthPromptExpected = @('Shared ID', 'Shared password', 'Confirm shared password')[$frontendAuthPrompt.Prompts - 1]
            Assert-FrontendAuth ($Prompt.StartsWith($frontendAuthPromptExpected, [StringComparison]::Ordinal)) 'manual prompt ordering remains unchanged'
            $frontendAuthPromptValue = if ($frontendAuthPrompt.Prompts -eq 1) { $frontendAuthPrompt.Username } else { $frontendAuthSuite.FixturePassword }
            $frontendAuthPromptSecure = ConvertTo-SecureString $frontendAuthPromptValue -AsPlainText -Force
            $frontendAuthPrompt.SecureInputs.Add($frontendAuthPromptSecure)
            return $frontendAuthPromptSecure
        }
        function Invoke-FrontendBasicAuthHash {
            param([string]$Username, [string]$Password, [string]$Confirmation, [string]$NodePath)
            $frontendAuthPrompt.Hashes++
            Assert-FrontendAuth ($Username -ceq $frontendAuthPrompt.Username -and $Password -ceq $frontendAuthSuite.FixturePassword -and $Confirmation -ceq $Password -and $NodePath -ceq 'frontend-auth-node-fixture') 'manual helper passes the actual decrypted username, password and confirmation unchanged'
            return $Username + ':' + $frontendAuthSuite.FixtureHash
        }
        Initialize-FrontendBasicAuth -NodePath 'frontend-auth-node-fixture'
        Assert-FrontendAuth ($frontendAuthPrompt.Prerequisites -eq 1 -and $frontendAuthPrompt.Prompts -eq 3 -and $frontendAuthPrompt.Hashes -eq 1) 'manual initialization retains one prerequisite, three prompts and one hash'
        Assert-FrontendAuth ($env:FRONTEND_BASIC_AUTH_SECRET -ceq ($frontendAuthPrompt.Username + ':' + $frontendAuthSuite.FixtureHash)) 'manual initialization retains the username:bcrypt environment contract'
        Assert-FrontendBasicAuthSecret $env:FRONTEND_BASIC_AUTH_SECRET
        Assert-FrontendAuth ($frontendAuthSuite.HostMessages.Count -eq 1 -and $frontendAuthSuite.Warnings.Count -eq 0) 'manual helper displays only its existing non-secret readiness message'
        foreach ($frontendAuthPromptPrivate in @($frontendAuthPrompt.Username, $frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash)) {
            Assert-FrontendAuth (-not ($frontendAuthSuite.HostMessages -join '').Contains($frontendAuthPromptPrivate)) 'manual initialization never displays entered credentials or hash'
        }
        foreach ($frontendAuthPromptSecure in $frontendAuthPrompt.SecureInputs) {
            $frontendAuthPromptDisposed = $false
            try {
                # Length returns zero after disposal; Copy is the public operation that throws.
                $frontendAuthPromptCopy = $frontendAuthPromptSecure.Copy()
                $frontendAuthPromptCopy.Dispose()
            }
            catch [ObjectDisposedException] { $frontendAuthPromptDisposed = $true }
            Assert-FrontendAuth $frontendAuthPromptDisposed 'each synthetic SecureString was disposed by the real helper'
        }
    }

    $frontendAuthPureAssertions = $frontendAuthSuite.Assertions
    $frontendAuthPureCases = $frontendAuthSuite.Cases
    if ($HashIntegration) {
        Invoke-FrontendAuthCase 'Local Node fixtures: stdin-only success, missing dependency and hostile child failures' {
            ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
            $frontendAuthNode = (Microsoft.PowerShell.Core\Get-Command node -CommandType Application -ErrorAction Stop).Source
            $frontendAuthTemporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('frontend-auth-tests-' + [guid]::NewGuid().ToString('N'))
            $frontendAuthSuite.TemporaryRoot = $frontendAuthTemporaryRoot
            $frontendAuthFixtureDirectory = Join-Path $frontendAuthTemporaryRoot 'apps/frontend/scripts'
            $null = [IO.Directory]::CreateDirectory($frontendAuthFixtureDirectory)
            $frontendAuthFixturePath = Join-Path $frontendAuthFixtureDirectory 'hash-basic-auth.mjs'
            $frontendAuthNodeFixture = @'
import fs from 'node:fs';
const raw = fs.readFileSync(0, 'utf8');
const input = JSON.parse(raw);
if (process.argv.length !== 2 || !/^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/.test(input.username) ||
    input.password !== input.confirmation || input.password.length < 16) process.exit(9);
const fixtureHash = '$2b$12$' + 'A'.repeat(53);
'@
            try {
                $script:RepositoryRoot = $frontendAuthTemporaryRoot
                [IO.File]::WriteAllText($frontendAuthFixturePath, ($frontendAuthNodeFixture + "`nprocess.stdout.write(input.username + ':' + fixtureHash);"), [Text.UTF8Encoding]::new($false))
                $frontendAuthFixtureSecret = Invoke-FrontendBasicAuthHash -Username 'fixture-user' -Password $frontendAuthSuite.FixturePassword -Confirmation $frontendAuthSuite.FixturePassword -NodePath $frontendAuthNode
                Assert-FrontendAuth ($frontendAuthFixtureSecret -ceq ('fixture-user:' + $frontendAuthSuite.FixtureHash)) 'local benign child receives the real stdin payload and no credential arguments'
                foreach ($frontendAuthChildMode in @('missing-dependency', 'nonzero', 'validation-exit', 'invalid-success', 'wrong-username')) {
                    $frontendAuthFixtureSource = if ($frontendAuthChildMode -ceq 'missing-dependency') {
                        "import './frontend-auth-deliberately-missing-bcrypt-package.mjs';"
                    }
                    else {
                        $frontendAuthFixtureEnding = switch ($frontendAuthChildMode) {
                            'nonzero' { 'process.stdout.write(raw + fixtureHash); process.exitCode = 7;' }
                            'validation-exit' { 'process.stdout.write(raw + fixtureHash); process.exitCode = 2;' }
                            'invalid-success' { 'process.stdout.write(raw + fixtureHash);' }
                            'wrong-username' { "process.stdout.write('wrong-user:' + fixtureHash);" }
                        }
                        $frontendAuthNodeFixture + "`nprocess.stderr.write('\u001b[31mPRIVATE_CHILD_DETAIL:' + raw + fixtureHash + '\u001b[0m');`n" + $frontendAuthFixtureEnding
                    }
                    [IO.File]::WriteAllText($frontendAuthFixturePath, $frontendAuthFixtureSource, [Text.UTF8Encoding]::new($false))
                    $frontendAuthChildFailure = Get-FrontendAuthFailure {
                        Invoke-FrontendBasicAuthHash -Username 'fixture-user' -Password $frontendAuthSuite.FixturePassword -Confirmation $frontendAuthSuite.FixturePassword -NodePath $frontendAuthNode
                    }
                    Assert-FrontendAuth ($frontendAuthChildFailure.Message -match '^Credential hashing failed\..*Helper output was suppressed\.$') 'every child failure returns only sanitized guidance'
                    Assert-FrontendAuthPrivateFailure $frontendAuthChildFailure @('fixture-user', 'wrong-user', $frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash, 'PRIVATE_CHILD_DETAIL', 'ERR_MODULE_NOT_FOUND')
                }
            }
            finally {
                $script:RepositoryRoot = $frontendAuthOriginalRoot
                if (Test-Path -LiteralPath $frontendAuthTemporaryRoot) { Remove-Item -LiteralPath $frontendAuthTemporaryRoot -Recurse -Force }
            }
            Assert-FrontendAuth (-not (Test-Path -LiteralPath $frontendAuthTemporaryRoot)) 'temporary child fixtures are removed after success or failure'
        }

        # Nothing secret is present in this program or in its command-line arguments.
        $frontendAuthVerifier = @'
import { createRequire } from 'node:module';
import fs from 'node:fs';
try {
  if (process.argv.length !== 1) process.exit(9);
  const { root, username, password, secret } = JSON.parse(fs.readFileSync(0, 'utf8'));
  const bcrypt = createRequire(root + '/apps/frontend/package.json')('bcryptjs');
  const prefix = username + ':';
  const hash = secret.slice(prefix.length);
  // Appending at 72 bytes would be bcrypt-truncated, so change the first byte instead.
  const different = (password.startsWith('!') ? '?' : '!') + password.slice(1);
  if (!secret.startsWith(prefix) || bcrypt.getRounds(hash) !== 12 ||
      !bcrypt.compareSync(password, hash) || bcrypt.compareSync(different, hash)) process.exit(8);
  process.stdout.write('verified');
} catch { process.exitCode = 7; }
'@
        function Assert-FrontendAuthBcrypt {
            param([string]$Username, [string]$Password, [string]$Secret)
            $frontendAuthVerifierProcess = [Diagnostics.Process]::new()
            try {
                $frontendAuthVerifierProcess.StartInfo.FileName = $frontendAuthNode
                $frontendAuthVerifierProcess.StartInfo.UseShellExecute = $false
                $frontendAuthVerifierProcess.StartInfo.RedirectStandardInput = $true
                $frontendAuthVerifierProcess.StartInfo.RedirectStandardOutput = $true
                $frontendAuthVerifierProcess.StartInfo.RedirectStandardError = $true
                $frontendAuthVerifierProcess.StartInfo.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
                $frontendAuthVerifierProcess.StartInfo.ArgumentList.Add('--input-type=module')
                $frontendAuthVerifierProcess.StartInfo.ArgumentList.Add('-e')
                $frontendAuthVerifierProcess.StartInfo.ArgumentList.Add($frontendAuthVerifier)
                $null = $frontendAuthVerifierProcess.Start()
                $frontendAuthVerifierPayload = @{ root = $frontendAuthOriginalRoot; username = $Username; password = $Password; secret = $Secret } | ConvertTo-Json -Compress
                $frontendAuthVerifierProcess.StandardInput.Write($frontendAuthVerifierPayload)
                $frontendAuthVerifierProcess.StandardInput.Close()
                $frontendAuthVerifierStdout = $frontendAuthVerifierProcess.StandardOutput.ReadToEnd()
                $frontendAuthVerifierStderr = $frontendAuthVerifierProcess.StandardError.ReadToEnd()
                $frontendAuthVerifierProcess.WaitForExit()
                Assert-FrontendAuth ($frontendAuthVerifierProcess.ExitCode -eq 0 -and $frontendAuthVerifierStdout -ceq 'verified' -and $frontendAuthVerifierStderr.Length -eq 0) 'bcrypt cost 12 matches the actual stdin password and rejects a different password'
            }
            finally { $frontendAuthVerifierPayload = $null; $frontendAuthVerifierStdout = $null; $frontendAuthVerifierStderr = $null; $frontendAuthVerifierProcess.Dispose() }
        }

        Invoke-FrontendAuthCase 'Existing hash helper integration: supplied fixture verifies through stdin' {
            ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
            $frontendAuthNode = (Microsoft.PowerShell.Core\Get-Command node -CommandType Application -ErrorAction Stop).Source
            Assert-FrontendAuth (Test-Path -LiteralPath (Join-Path $frontendAuthOriginalRoot 'apps/frontend/node_modules/bcryptjs/package.json')) 'integration requires preinstalled frontend bcryptjs; no installation was attempted'
            $frontendAuthIntegrationSecret = Invoke-FrontendBasicAuthHash -Username 'fixture-user' -Password $frontendAuthSuite.FixturePassword -Confirmation $frontendAuthSuite.FixturePassword -NodePath $frontendAuthNode
            Assert-FrontendAuthBcrypt -Username 'fixture-user' -Password $frontendAuthSuite.FixturePassword -Secret $frontendAuthIntegrationSecret
            Assert-FrontendAuthNoDisplay
        }

        foreach ($frontendAuthInput in $frontendAuthSuite.ValidInputs) {
            Invoke-FrontendAuthCase ('Existing hash helper integration: ' + $frontendAuthInput.Name) {
                ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
                $frontendAuthNode = (Microsoft.PowerShell.Core\Get-Command node -CommandType Application -ErrorAction Stop).Source
                Assert-FrontendBasicAuthInput -Username $frontendAuthInput.Username -Password $frontendAuthInput.Password
                $frontendAuthIntegrationSecret = Invoke-FrontendBasicAuthHash -Username $frontendAuthInput.Username -Password $frontendAuthInput.Password -Confirmation $frontendAuthInput.Password -NodePath $frontendAuthNode
                Assert-FrontendBasicAuthSecret $frontendAuthIntegrationSecret
                Assert-FrontendAuthBcrypt -Username $frontendAuthInput.Username -Password $frontendAuthInput.Password -Secret $frontendAuthIntegrationSecret
                Assert-FrontendAuthNoDisplay
            }
        }

        Invoke-FrontendAuthCase 'Existing hash helper integration: JavaScript agrees on all invalid input fixtures' {
            ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
            $frontendAuthNode = (Microsoft.PowerShell.Core\Get-Command node -CommandType Application -ErrorAction Stop).Source
            foreach ($frontendAuthInput in $frontendAuthSuite.InvalidInputs) {
                $frontendAuthIntegrationFailure = Get-FrontendAuthFailure { Invoke-FrontendBasicAuthHash -Username $frontendAuthInput.Username -Password $frontendAuthInput.Password -Confirmation $frontendAuthInput.Password -NodePath $frontendAuthNode }
                Assert-FrontendAuth ($frontendAuthIntegrationFailure.Message -match '^Credential hashing failed\..*Helper output was suppressed\.$') 'real JavaScript rejects every invalid PowerShell fixture with sanitized diagnostics'
                Assert-FrontendAuthPrivateFailure $frontendAuthIntegrationFailure @($frontendAuthSuite.FixturePassword, $frontendAuthSuite.FixtureHash, 'InvalidId', 'Invalid.Password', 'Invalid.Control')
                Assert-FrontendAuthNoDisplay
            }
        }

        Invoke-FrontendAuthCase 'Existing hash helper integration: manual SecureString credentials verify through stdin' {
            ${function:Invoke-FrontendBasicAuthHash} = $frontendAuthRealHash
            $frontendAuthNode = (Microsoft.PowerShell.Core\Get-Command node -CommandType Application -ErrorAction Stop).Source
            function Assert-Command { param([string]$Name); Assert-FrontendAuth ($Name -ceq $frontendAuthNode) 'manual integration selects only installed local Node' }
            $frontendAuthIntegrationPrompt = @{ Count = 0 }
            function Read-Host {
                param([string]$Prompt, [switch]$AsSecureString)
                $frontendAuthIntegrationPrompt.Count++
                Assert-FrontendAuth ($AsSecureString -and $frontendAuthIntegrationPrompt.Count -le 3) 'real hash integration retains exactly three secure prompts'
                $frontendAuthIntegrationInput = if ($frontendAuthIntegrationPrompt.Count -eq 1) { 'prompt-user' } else { $frontendAuthSuite.FixturePassword }
                return ConvertTo-SecureString $frontendAuthIntegrationInput -AsPlainText -Force
            }
            Initialize-FrontendBasicAuth -NodePath $frontendAuthNode
            Assert-FrontendAuth ($frontendAuthIntegrationPrompt.Count -eq 3) 'manual real-hash initialization does not introduce automatic prompts'
            Assert-FrontendAuthBcrypt -Username 'prompt-user' -Password $frontendAuthSuite.FixturePassword -Secret $env:FRONTEND_BASIC_AUTH_SECRET
            foreach ($frontendAuthInvalidInput in @(
                @{ Username = 'invalid:id'; Password = $frontendAuthSuite.FixturePassword; Confirmation = $frontendAuthSuite.FixturePassword },
                @{ Username = 'fixture-user'; Password = ' ' + ('A' * 14) + ' '; Confirmation = 'A' * 14 },
                @{ Username = 'fixture-user'; Password = $frontendAuthSuite.FixturePassword; Confirmation = 'Synthetic-different-password!' }
            )) {
                $frontendAuthIntegrationFailure = Get-FrontendAuthFailure { Invoke-FrontendBasicAuthHash @frontendAuthInvalidInput -NodePath $frontendAuthNode }
                Assert-FrontendAuthPrivateFailure $frontendAuthIntegrationFailure @($frontendAuthInvalidInput.Username, $frontendAuthInvalidInput.Password, $frontendAuthInvalidInput.Confirmation)
            }
        }
    }
}
finally {
    $script:RepositoryRoot = $frontendAuthOriginalRoot
    foreach ($frontendAuthEnvironmentName in $frontendAuthEnvironmentBackup.Keys) {
        $frontendAuthEnvironmentEntry = $frontendAuthEnvironmentBackup[$frontendAuthEnvironmentName]
        if ($frontendAuthEnvironmentEntry.Present) { [Environment]::SetEnvironmentVariable($frontendAuthEnvironmentName, $frontendAuthEnvironmentEntry.Value, 'Process') }
        else { Remove-FrontendAuthEnvironment $frontendAuthEnvironmentName }
    }
    if ($null -ne $frontendAuthSuite.TemporaryRoot -and (Test-Path -LiteralPath $frontendAuthSuite.TemporaryRoot)) {
        Remove-Item -LiteralPath $frontendAuthSuite.TemporaryRoot -Recurse -Force
    }
}
Microsoft.PowerShell.Utility\Write-Host "Offline frontend auth: $frontendAuthPureAssertions assertions across $frontendAuthPureCases cases."
if ($HashIntegration) {
    Microsoft.PowerShell.Utility\Write-Host "Local Node integration: $($frontendAuthSuite.Assertions - $frontendAuthPureAssertions) assertions across $($frontendAuthSuite.Cases - $frontendAuthPureCases) cases."
}
if ($frontendAuthSuite.Failures.Count) {
    throw "Frontend authentication tests failed: $($frontendAuthSuite.Failures.Count) of $($frontendAuthSuite.Cases) cases; credential output suppressed."
}
Microsoft.PowerShell.Utility\Write-Host "Frontend authentication tests passed: $($frontendAuthSuite.Assertions) assertions; no credentials printed or logs written."