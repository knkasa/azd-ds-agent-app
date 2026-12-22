#requires -Version 7.0
<#
.SYNOPSIS
Strict, standalone OIDC regressions with no external processes, network or file writes.
.DESCRIPTION
Exercises the current common.ps1 implementation, including real Invoke-Native recursion,
Get-GitHubOidcAssertion, Search token acquisition and Storage retry classification, plus
the real Assert-DeployedApplications authentication/readiness boundary.
Only a queued PowerShell function named az is executable. HTTP, time, command discovery,
delays and log writes are isolated mocks. All credentials/JWTs are synthetic fixtures.
Only fixed case labels and counts are displayed, even for unexpected failures.
#>
[CmdletBinding()]
param()

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    . (Join-Path $PSScriptRoot '../common.ps1')
    . (Join-Path $PSScriptRoot '../health-checks.ps1') # Definitions only; no health requests.

    # Deliberately unique names: PowerShell mocks resolve caller locals dynamically.
    $oidcRegression = @{
        Cases = 0; Assertions = 0
        Failures = [Collections.Generic.List[string]]::new()
        Violations = [Collections.Generic.List[string]]::new()
        NativeQueue = [Collections.Generic.Queue[object]]::new()
        HttpQueue = [Collections.Generic.Queue[object]]::new()
        NativeCalls = [Collections.Generic.List[object]]::new()
        HttpCalls = [Collections.Generic.List[object]]::new()
        NativeInvocations = [Collections.Generic.HashSet[object]]::new()
        Events = [Collections.Generic.List[string]]::new()
        Logs = [Collections.Generic.List[object]]::new()
        Displays = [Collections.Generic.List[string]]::new()
        Delays = [Collections.Generic.List[int]]::new()
        JwtFixtures = [Collections.Generic.List[string]]::new()
        Epoch = [DateTimeOffset]::Parse('2035-01-02T03:04:05Z')
        Now = [DateTimeOffset]::Parse('2035-01-02T03:04:05Z')
        ClockReads = 0; Effects = 0; DiscoveryCalls = 0; DiscoveryNonStarts = 0; DiscoveryFailure = $false
        StopAtReadinessDelay = $false
        PendingJwt = ''; MockCommand = $null
        OpaqueStdout = 'SYNTHETIC-OPAQUE-STDOUT-9c2a!'
        OpaqueStderr = 'SYNTHETIC-OPAQUE-STDERR-4e1b!'
        RequestBearer = 'SYNTHETIC-REQUEST-BEARER-3a7d'
        ResponseCanary = 'SYNTHETIC-PRIVATE-RESPONSE-8f6c'
        SearchToken = 'SYNTHETIC-SEARCH-ACCESS-5d4a'
        RequestUrl = 'https://oidc.example.invalid/token?job=synthetic'
        Names = @('RAG_AZURE_CLI_OIDC_REFRESH', 'GITHUB_ACTIONS', 'AZURE_CLIENT_ID', 'AZURE_TENANT_ID',
            'AZURE_SUBSCRIPTION_ID', 'AZURE_CONFIG_DIR', 'ACTIONS_ID_TOKEN_REQUEST_URL',
            'ACTIONS_ID_TOKEN_REQUEST_TOKEN', 'AZURE_CLIENT_SECRET', 'AZURE_STORAGE_KEY',
            'AZURE_STORAGE_CONNECTION_STRING', 'AZURE_STORAGE_SAS_TOKEN', 'AZURE_FEDERATED_TOKEN_FILE',
            'GITHUB_ENV', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'RUNNER_TEMP')
    }

    function Assert-OidcRegression {
        param([bool]$Condition, [string]$Label)
        $oidcRegression.Assertions++
        if (-not $Condition) {
            $oidcAssertionException = [InvalidOperationException]::new('Offline OIDC assertion failed.')
            $oidcAssertionException.Data['OidcAssertion'] = $Label
            throw $oidcAssertionException
        }
    }
    function Deny-OidcBoundary {
        param([string]$Label)
        $oidcRegression.Violations.Add($Label)
        throw 'Forbidden offline OIDC boundary.'
    }
    function Assert-OidcBoundary {
        param([bool]$Condition, [string]$Label)
        if (-not $Condition) { Deny-OidcBoundary $Label }
    }
    function Assert-OidcArguments {
        param([string[]]$Actual, [string[]]$Expected)
        Assert-OidcBoundary ($Actual.Count -eq $Expected.Count) 'exact native argument count'
        for ($oidcArgumentIndex = 0; $oidcArgumentIndex -lt $Expected.Count; $oidcArgumentIndex++) {
            Assert-OidcBoundary ($Actual[$oidcArgumentIndex] -ceq $Expected[$oidcArgumentIndex]) 'exact ordered native arguments'
        }
    }
    function ConvertTo-OidcBase64Url {
        param([string]$Text)
        return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    function New-OidcFixtureJwt {
        param([long]$Lifetime = 300, [string]$Payload = '')
        if (-not $Payload) {
            $Payload = ConvertTo-Json -Compress -InputObject @{
                exp = $oidcRegression.Now.AddSeconds($Lifetime).ToUnixTimeSeconds()
                fixture = 'synthetic-only'; sequence = $oidcRegression.JwtFixtures.Count
            }
        }
        $oidcFixtureJwt = (ConvertTo-OidcBase64Url '{"alg":"none","typ":"JWT"}') + '.' +
            (ConvertTo-OidcBase64Url $Payload) + '.' + (ConvertTo-OidcBase64Url 'synthetic-not-a-real-signature')
        $oidcRegression.JwtFixtures.Add($oidcFixtureJwt)
        return $oidcFixtureJwt
    }
    function Add-OidcHttp {
        param([string]$Mode = 'valid', [long]$Lifetime = 300, [object]$Response = $null)
        $oidcRegression.HttpQueue.Enqueue(@{ Kind = 'oidc'; Mode = $Mode; Lifetime = $Lifetime; Response = $Response })
    }
    function Add-OidcNative {
        param([string[]]$Arguments, [string]$Stdout = '{"ok":true}', [string]$Stderr = '',
            [int]$ExitCode = 0, [bool]$Effect = $false)
        $oidcRegression.NativeQueue.Enqueue(@{ Kind = 'work'; Arguments = $Arguments.Clone()
            Stdout = $Stdout; Stderr = $Stderr; ExitCode = $ExitCode; Effect = $Effect })
    }
    function Add-OidcRenewal {
        param([int]$LoginExit = 0, [int]$SelectExit = 0, [string]$HttpMode = 'valid', [long]$Lifetime = 300)
        Add-OidcHttp -Mode $HttpMode -Lifetime $Lifetime
        if ($HttpMode -ne 'valid') { return }
        $oidcRegression.NativeQueue.Enqueue(@{ Kind = 'login'; ExitCode = $LoginExit
            Client = $env:AZURE_CLIENT_ID; Tenant = $env:AZURE_TENANT_ID })
        if ($LoginExit -eq 0) {
            $oidcRegression.NativeQueue.Enqueue(@{ Kind = 'select'; ExitCode = $SelectExit
                Subscription = $env:AZURE_SUBSCRIPTION_ID })
        }
    }
    function New-OidcHealthValues {
        return @{
            FRONTEND_URL = 'https://synthetic-frontend.azurecontainerapps.io'
            AZURE_SUBSCRIPTION_ID = $env:AZURE_SUBSCRIPTION_ID
            AZURE_RESOURCE_GROUP = 'synthetic-group'
            AZURE_AI_PROJECT_ENDPOINT = 'https://synthetic-foundry.services.ai.azure.com/api/projects/synthetic-project'
            CHAT_MODEL_DEPLOYMENT_NAME = 'synthetic-chat'
            BACKEND_APP_NAME = 'synthetic-backend'; FRONTEND_APP_NAME = 'synthetic-frontend'
        }
    }
    function Add-OidcHealthRead {
        param([hashtable]$Values, [ValidateSet('backend', 'frontend')][string]$Application = 'backend',
            [string]$Stdout = '', [string]$Stderr = '', [int]$ExitCode = 0, [switch]$NotReady)
        $oidcHealthAppName = $Values[$Application.ToUpperInvariant() + '_APP_NAME']
        $oidcHealthReadArguments = @('containerapp', 'show', '--name', $oidcHealthAppName,
            '--resource-group', $Values.AZURE_RESOURCE_GROUP, '--subscription', $Values.AZURE_SUBSCRIPTION_ID,
            '--query', '{state:properties.provisioningState,ready:properties.latestReadyRevisionName,latest:properties.latestRevisionName,containers:properties.template.containers}',
            '--only-show-errors', '--output', 'json')
        if (-not $Stdout -and $ExitCode -eq 0) {
            $Stdout = ConvertTo-Json -Compress -Depth 8 -InputObject @{
                state = if ($NotReady) { 'Provisioning' } else { 'Succeeded' }
                ready = 'synthetic-revision'; latest = 'synthetic-revision'
                containers = @(@{
                    image = "synthetic.example.invalid/$oidcHealthAppName`:fixture"
                    probes = @(
                        @{ type = 'Startup'; httpGet = @{ path = '/health'; port = 8000 } },
                        @{ type = 'Readiness'; httpGet = @{ path = '/ready'; port = 8000 } },
                        @{ type = 'Liveness'; httpGet = @{ path = '/health'; port = 8000 } })
                    env = if ($Application -ceq 'backend') {
                        @(
                            @{ name = 'AZURE_AI_PROJECT_ENDPOINT'; value = $Values.AZURE_AI_PROJECT_ENDPOINT },
                            @{ name = 'CHAT_MODEL_DEPLOYMENT_NAME'; value = $Values.CHAT_MODEL_DEPLOYMENT_NAME },
                            @{ name = 'AZURE_CLIENT_ID'; value = '44444444-4444-4444-8444-444444444444' },
                            @{ name = 'ANALYSIS_DATA_DIR'; value = '/app/data' },
                            @{ name = 'ANALYSIS_DB_PATH'; value = '/app/data/sales.db' },
                            @{ name = 'ANALYSIS_WORK_DIR'; value = '/app/data/analysis-jobs' })
                    } else { @(@{ name = 'FRONTEND_BASIC_AUTH_SECRET'; secretRef = 'frontend-basic-auth' }) }
                })
            }
        }
        Add-OidcNative $oidcHealthReadArguments -Stdout $Stdout -Stderr $Stderr -ExitCode $ExitCode
    }
    function Add-OidcFrontendHttp {
        param([hashtable]$Values, [string]$Path = '/health', [int]$StatusCode = 200,
            [string]$Content = 'ok', [Exception]$Failure = $null)
        $oidcRegression.HttpQueue.Enqueue(@{ Kind = 'frontend'; Uri = $Values.FRONTEND_URL + $Path
            SkipHttpErrorCheck = $Path -cne '/health'; Failure = $Failure
            Response = @{ StatusCode = $StatusCode; Content = $Content
                Headers = @{ 'WWW-Authenticate' = 'Basic realm="Knowledge Assistant"' } } })
    }
    function Add-OidcFrontendChallenges {
        param([hashtable]$Values)
        foreach ($oidcProtectedPath in @('/', '/api', '/api/analysis/jobs', '/api/categories', '/api/chat',
            '/api/service-search', '/api/service-search/chat',
            '/api/documents/verification/content', '/assets/verification.js', '/pdfjs/verification.mjs', '/health/')) {
            Add-OidcFrontendHttp $Values -Path $oidcProtectedPath -StatusCode 401 -Content ''
        }
    }
    function Get-AzureCliOidcUtcNow {
        $oidcRegression.ClockReads++
        return $oidcRegression.Now
    }
    function Get-Command {
        [CmdletBinding()]
        param([string]$Name)
        $oidcRegression.DiscoveryCalls++
        Assert-OidcBoundary ($Name -ceq 'az') 'no command except the PowerShell az mock may be discovered'
        if ($oidcRegression.DiscoveryFailure) { throw $oidcRegression.OpaqueStderr }
        return $oidcRegression.MockCommand
    }
    # Real Assert-Command uses the discovery guard above. Real Invoke-Native is never replaced.
    function az {
        param([Parameter(ValueFromRemainingArguments)][AllowEmptyString()][string[]]$OidcMockArguments)
        Assert-OidcBoundary ($oidcRegression.NativeQueue.Count -gt 0) 'no unqueued native call or authentication fallback'
        $oidcNativeStep = $oidcRegression.NativeQueue.Dequeue()
        $oidcCallerSkip = [bool](Get-Variable SkipOidcRefresh -Scope 1 -ErrorAction Stop).Value
        $oidcCallerSuppress = [bool](Get-Variable SuppressDiagnostics -Scope 1 -ErrorAction Stop).Value
        # Assert-Command runs once per wrapper invocation, not again for its auth replay.
        $null = $oidcRegression.NativeInvocations.Add((Get-Variable records -Scope 1 -ErrorAction Stop).Value)
        if ($oidcNativeStep.Kind -ceq 'login') {
            Assert-OidcArguments $OidcMockArguments @('login', '--service-principal', '--username', $oidcNativeStep.Client,
                '--tenant', $oidcNativeStep.Tenant, '--federated-token', $oidcRegression.PendingJwt,
                '--only-show-errors', '--output', 'none')
        }
        elseif ($oidcNativeStep.Kind -ceq 'select') {
            Assert-OidcArguments $OidcMockArguments @('account', 'set', '--subscription', $oidcNativeStep.Subscription,
                '--only-show-errors', '--output', 'none')
        }
        else { Assert-OidcArguments $OidcMockArguments $oidcNativeStep.Arguments }
        if ($oidcNativeStep.Kind -cne 'work') {
            Assert-OidcBoundary ($oidcCallerSkip -and $oidcCallerSuppress) 'recursive authentication must skip refresh and suppress diagnostics'
        }
        $oidcRegression.NativeCalls.Add(@{ Kind = $oidcNativeStep.Kind; Arguments = $OidcMockArguments.Clone()
            Skip = $oidcCallerSkip; Suppress = $oidcCallerSuppress })
        $oidcRegression.Events.Add($oidcNativeStep.Kind)
        $global:LASTEXITCODE = $oidcNativeStep.ExitCode
        if ($oidcNativeStep.Kind -cne 'work') {
            # Echo both recognizable JWTs and arbitrary opaque text, even on successful login.
            Write-Output ($oidcRegression.PendingJwt + ' ' + $oidcRegression.OpaqueStdout)
            Write-Error -Message ($oidcRegression.PendingJwt + ' ' + $oidcRegression.OpaqueStderr) -ErrorAction Continue
        }
        else {
            if ($oidcNativeStep.Effect) { $oidcRegression.Effects++ }
            if ($oidcNativeStep.Stdout) { Write-Output $oidcNativeStep.Stdout }
            if ($oidcNativeStep.Stderr) { Write-Error -Message $oidcNativeStep.Stderr -ErrorAction Continue }
        }
    }
    $oidcRegression.MockCommand = Microsoft.PowerShell.Core\Get-Command az
    Assert-OidcRegression ($oidcRegression.MockCommand.CommandType -eq 'Function' -and
        [object]::ReferenceEquals($oidcRegression.MockCommand.ScriptBlock, ${function:az})) 'az resolves to this mock, never an inherited alias or executable'

    function Invoke-RestMethod {
        [CmdletBinding()]
        param([string]$Uri, [System.Collections.IDictionary]$Headers, [string]$Method,
            [int]$TimeoutSec, [int]$MaximumRedirection = -1, [switch]$SkipCertificateCheck,
            [switch]$AllowUnencryptedAuthentication, [switch]$PreserveAuthorizationOnRedirect)
        Assert-OidcBoundary ($oidcRegression.HttpQueue.Count -gt 0) 'no unqueued HTTP or fallback request'
        Assert-OidcBoundary (-not $PSBoundParameters.ContainsKey('SkipCertificateCheck') -and
            -not $PSBoundParameters.ContainsKey('AllowUnencryptedAuthentication') -and
            -not $PSBoundParameters.ContainsKey('PreserveAuthorizationOnRedirect')) 'no TLS bypass, plaintext bearer or redirected authorization'
        Assert-OidcBoundary ($MaximumRedirection -eq 0 -and $TimeoutSec -eq 60 -and
            $PSBoundParameters.ContainsKey('Verbose') -and -not $PSBoundParameters.Verbose -and
            $PSBoundParameters.ContainsKey('Debug') -and -not $PSBoundParameters.Debug -and
            [string]$PSBoundParameters.ErrorAction -ceq 'Stop') 'bounded private HTTP request options'
        $oidcHttpStep = $oidcRegression.HttpQueue.Dequeue()
        Assert-OidcBoundary ($oidcHttpStep.Kind -cin @('oidc', 'search')) 'REST calls cannot consume frontend health responses'
        $oidcHeaderCopy = @{}
        foreach ($oidcHeaderName in $Headers.Keys) { $oidcHeaderCopy[$oidcHeaderName] = $Headers[$oidcHeaderName] }
        $oidcRegression.HttpCalls.Add(@{ Kind = $oidcHttpStep.Kind; Uri = $Uri; Headers = $oidcHeaderCopy; HeaderReference = $Headers })
        $oidcRegression.Events.Add($oidcHttpStep.Kind)
        if ($oidcHttpStep.Kind -ceq 'search') {
            Assert-OidcBoundary ($Uri -ceq "https://synthetic.search.windows.net/indexes?api-version=$script:SearchApiVersion" -and
                $Method -ceq 'GET' -and $Headers.Authorization -ceq ('Bearer ' + $oidcRegression.SearchToken)) 'Search data request uses the privately acquired token'
            return @{ value = @() }
        }
        $oidcExpectedSeparator = if (([Uri]$env:ACTIONS_ID_TOKEN_REQUEST_URL).Query) { '&' } else { '?' }
        $oidcExpectedUri = $env:ACTIONS_ID_TOKEN_REQUEST_URL + $oidcExpectedSeparator + 'audience=api%3A%2F%2FAzureADTokenExchange'
        Assert-OidcBoundary ($Uri -ceq $oidcExpectedUri -and ([Uri]$Uri).Scheme -ceq 'https' -and
            $Method -ceq 'Get' -and $Headers.Count -eq 1 -and
            $Headers.Authorization -ceq ('Bearer ' + $oidcRegression.RequestBearer)) 'HTTPS bearer request with the AzureADTokenExchange audience before the first request'
        switch ($oidcHttpStep.Mode) {
            'throw' { throw ($oidcRegression.ResponseCanary + $oidcRegression.RequestBearer + $Uri) }
            'redirect' { throw ('HTTP 302 redirect refused ' + $oidcRegression.ResponseCanary + $Uri) }
            'custom' { return $oidcHttpStep.Response }
            'valid' {
                $oidcRegression.PendingJwt = New-OidcFixtureJwt -Lifetime $oidcHttpStep.Lifetime
                return @{ value = $oidcRegression.PendingJwt }
            }
            default { Deny-OidcBoundary 'unknown HTTP fixture mode' }
        }
    }
    function Invoke-WebRequest {
        [CmdletBinding()]
        param([string]$Uri, [int]$TimeoutSec, [int]$MaximumRedirection = -1, [switch]$SkipHttpErrorCheck,
            [System.Collections.IDictionary]$Headers, [switch]$SkipCertificateCheck,
            [switch]$AllowUnencryptedAuthentication, [switch]$PreserveAuthorizationOnRedirect)
        Assert-OidcBoundary ($oidcRegression.HttpQueue.Count -gt 0) 'no unqueued frontend HTTP request'
        $oidcWebStep = $oidcRegression.HttpQueue.Dequeue()
        Assert-OidcBoundary ($oidcWebStep.Kind -ceq 'frontend' -and $Uri -ceq $oidcWebStep.Uri -and
            ([Uri]$Uri).Scheme -ceq 'https' -and [bool]$SkipHttpErrorCheck -eq $oidcWebStep.SkipHttpErrorCheck) 'exact frontend health or anonymous challenge request'
        Assert-OidcBoundary ($TimeoutSec -eq 30 -and $MaximumRedirection -eq 0 -and
            $PSBoundParameters.ContainsKey('Verbose') -and -not $PSBoundParameters.Verbose -and
            $PSBoundParameters.ContainsKey('Debug') -and -not $PSBoundParameters.Debug) 'bounded quiet frontend HTTP options'
        Assert-OidcBoundary (-not $PSBoundParameters.ContainsKey('Headers') -and
            -not $PSBoundParameters.ContainsKey('SkipCertificateCheck') -and
            -not $PSBoundParameters.ContainsKey('AllowUnencryptedAuthentication') -and
            -not $PSBoundParameters.ContainsKey('PreserveAuthorizationOnRedirect')) 'frontend readiness never transmits credentials or bypasses TLS'
        $oidcRegression.HttpCalls.Add(@{ Kind = 'frontend'; Uri = $Uri; SkipHttpErrorCheck = [bool]$SkipHttpErrorCheck })
        $oidcRegression.Events.Add('frontend')
        if ($null -ne $oidcWebStep.Failure) { throw $oidcWebStep.Failure }
        return $oidcWebStep.Response
    }
    function Invoke-Azd { Deny-OidcBoundary 'azd is forbidden' }
    function Invoke-LocalTool { Deny-OidcBoundary 'local executable is forbidden' }
    function Start-Process { Deny-OidcBoundary 'process creation is forbidden' }
    function Start-Sleep { Deny-OidcBoundary 'real sleeps are forbidden' }
    function Read-Host { Deny-OidcBoundary 'interactive authentication is forbidden' }
    function Set-Content { Deny-OidcBoundary 'filesystem writes are forbidden' }
    function Add-Content { Deny-OidcBoundary 'filesystem appends are forbidden' }
    function Out-File { Deny-OidcBoundary 'filesystem output is forbidden' }
    function New-Item { Deny-OidcBoundary 'filesystem creation is forbidden' }
    function Write-NativeLogFile {
        param([string]$Path, [string]$Text)
        $oidcRegression.Logs.Add(@{ Path = $Path; Text = $Text })
    }
    function Wait-BoundedDelay {
        param([int]$Seconds)
        $oidcRegression.Delays.Add($Seconds)
        $oidcRegression.Events.Add("delay:$Seconds")
        if ($oidcRegression.StopAtReadinessDelay) {
            $oidcDelayStop = [InvalidOperationException]::new('Synthetic readiness delay stop.')
            $oidcDelayStop.Data['OidcReadinessDelayStop'] = $true
            throw $oidcDelayStop
        }
    }
    function Write-Host {
        param([object[]]$Object, [string]$Separator = ' ', [switch]$NoNewline)
        $oidcRegression.Displays.Add(($Object -join $Separator))
    }
    function Write-Warning {
        param([string]$Message)
        $oidcRegression.Displays.Add($Message)
    }
    function Get-OidcFailure {
        param([scriptblock]$Action)
        $oidcFailureCapture = @{ Threw = $false; Message = ''; Rendered = ''; Exception = $null
            Records = [Collections.Generic.List[object]]::new() }
        try { & $Action *>&1 | ForEach-Object { $oidcFailureCapture.Records.Add($_) } }
        catch {
            $oidcFailureCapture.Threw = $true
            $oidcFailureCapture.Message = $_.Exception.Message
            $oidcFailureCapture.Rendered = $_ | Out-String
            $oidcFailureCapture.Exception = $_.Exception
        }
        Assert-OidcRegression $oidcFailureCapture.Threw 'expected failure is not silently accepted'
        Assert-OidcRegression ($oidcFailureCapture.Records.Count -eq 0) 'failure emits no uncaptured stream output'
        return $oidcFailureCapture
    }
    function Get-OidcHealthFailure {
        param([hashtable]$Values)
        $oidcPreviousDelayStop = $oidcRegression.StopAtReadinessDelay
        try {
            # A regression that swallows authentication must fail fast, not busy-loop for ten minutes.
            $oidcRegression.StopAtReadinessDelay = $true
            return Get-OidcFailure { Assert-DeployedApplications -Values $Values }
        }
        finally { $oidcRegression.StopAtReadinessDelay = $oidcPreviousDelayStop }
    }
    function Assert-OidcAuthenticationFailure {
        param([hashtable]$Failure)
        $oidcMarkedCause = $Failure.Exception
        while ($null -ne $oidcMarkedCause -and -not $oidcMarkedCause.Data.Contains('AzureCliAuthenticationFailed')) {
            $oidcMarkedCause = $oidcMarkedCause.InnerException
        }
        Assert-OidcRegression ($null -ne $oidcMarkedCause -and $oidcMarkedCause -is [InvalidOperationException] -and
            $oidcMarkedCause.Data['AzureCliAuthenticationFailed'] -is [bool] -and
            $oidcMarkedCause.Data['AzureCliAuthenticationFailed'] -eq $true) 'terminal authentication carries the real helper exception Data marker'
        Assert-OidcRegression ($oidcRegression.Delays.Count -eq 0 -and $oidcRegression.Displays.Count -eq 0) 'terminal authentication is never announced or delayed as application readiness'
        $oidcAuthenticationSurface = $Failure.Message + $Failure.Rendered + $Failure.Exception.ToString()
        Assert-OidcRegression ($oidcAuthenticationSurface -notmatch 'AzureCliAuthenticationFailed|OidcReadinessDelayStop|Application readiness timed out|Application not reachable/healthy yet') 'internal classification is exception metadata, never a public status or readiness timeout'
        Assert-OidcPrivate $oidcAuthenticationSurface
    }
    function Assert-OidcReadinessDelay {
        param([hashtable]$Failure, [bool]$CaughtFailure = $false)
        Assert-OidcRegression ($Failure.Message -ceq 'Synthetic readiness delay stop.' -and
            $Failure.Exception.Data.Contains('OidcReadinessDelayStop') -and
            $Failure.Exception.Data['OidcReadinessDelayStop'] -eq $true) 'the mock delay sentinel, not authentication or a genuine timeout, stops ordinary readiness'
        Assert-OidcRegression (($oidcRegression.Delays -join '|') -ceq '10' -and
            $oidcRegression.Events[-1] -ceq 'delay:10') 'ordinary readiness reaches exactly one ten-second bounded delay without waiting'
        $oidcUnmarkedCause = $Failure.Exception
        while ($null -ne $oidcUnmarkedCause) {
            Assert-OidcRegression (-not $oidcUnmarkedCause.Data.Contains('AzureCliAuthenticationFailed')) 'readiness does not invent an authentication marker from status or error text'
            $oidcUnmarkedCause = $oidcUnmarkedCause.InnerException
        }
        $oidcExpectedReadinessDisplays = if ($CaughtFailure) { 1 } else { 0 }
        Assert-OidcRegression ($oidcRegression.Displays.Count -eq $oidcExpectedReadinessDisplays) 'only caught non-auth failures emit the existing generic readiness guidance'
        if ($CaughtFailure) {
            Assert-OidcRegression ($oidcRegression.Displays[0] -ceq 'Application not reachable/healthy yet; check ingress, DNS/proxy connectivity, image revisions and probes.') 'readiness diagnostics do not disclose the caught error'
        }
        Assert-OidcPrivate ($Failure.Message + $Failure.Rendered)
    }
    function Assert-OidcPrivate {
        param([string]$Text = '')
        $oidcPrivateSurface = $Text + ($oidcRegression.Displays -join "`n") +
            (($oidcRegression.Logs | ForEach-Object { $_.Text }) -join "`n")
        foreach ($oidcPrivateCanary in @($oidcRegression.OpaqueStdout, $oidcRegression.OpaqueStderr,
            $oidcRegression.RequestBearer, $oidcRegression.ResponseCanary, $oidcRegression.SearchToken,
            $oidcRegression.RequestUrl, 'SYNTHETIC-NO-FALLBACK-CREDENTIAL') + @($oidcRegression.JwtFixtures)) {
            Assert-OidcRegression (-not $oidcPrivateSurface.Contains($oidcPrivateCanary)) 'public results and diagnostics contain no synthetic credential, endpoint or payload'
        }
    }
    function Reset-OidcScenario {
        foreach ($oidcResetList in @('Violations', 'NativeQueue', 'HttpQueue', 'NativeCalls', 'HttpCalls',
            'NativeInvocations', 'Events', 'Logs', 'Displays', 'Delays', 'JwtFixtures')) { $oidcRegression[$oidcResetList].Clear() }
        $oidcRegression.Now = $oidcRegression.Epoch
        $oidcRegression.ClockReads = 0; $oidcRegression.Effects = 0; $oidcRegression.DiscoveryCalls = 0
        $oidcRegression.DiscoveryNonStarts = 0
        $oidcRegression.DiscoveryFailure = $false; $oidcRegression.PendingJwt = ''
        $oidcRegression.StopAtReadinessDelay = $false
        Remove-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue
        foreach ($oidcResetName in $oidcRegression.Names) { Remove-Item -LiteralPath "Env:$oidcResetName" -ErrorAction SilentlyContinue }
        $env:RAG_AZURE_CLI_OIDC_REFRESH = 'true'; $env:GITHUB_ACTIONS = 'true'
        $env:AZURE_CLIENT_ID = '11111111-1111-4111-8111-111111111111'
        $env:AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
        $env:AZURE_SUBSCRIPTION_ID = '33333333-3333-4333-8333-333333333333'
        $env:AZURE_CONFIG_DIR = Join-Path $script:RepositoryRoot '__oidc_fixture_never_created__/cli'
        $env:ACTIONS_ID_TOKEN_REQUEST_URL = $oidcRegression.RequestUrl
        $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN = $oidcRegression.RequestBearer
        foreach ($oidcFallbackName in @('AZURE_CLIENT_SECRET', 'AZURE_STORAGE_KEY', 'AZURE_STORAGE_CONNECTION_STRING',
            'AZURE_STORAGE_SAS_TOKEN', 'AZURE_FEDERATED_TOKEN_FILE')) {
            [Environment]::SetEnvironmentVariable($oidcFallbackName, 'SYNTHETIC-NO-FALLBACK-CREDENTIAL', 'Process')
        }
        foreach ($oidcOutputName in @('GITHUB_ENV', 'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'RUNNER_TEMP')) {
            [Environment]::SetEnvironmentVariable($oidcOutputName, (Join-Path $script:RepositoryRoot "__oidc_fixture_never_created__/$oidcOutputName"), 'Process')
        }
    }
    function Get-OidcEnvironmentSnapshot {
        $oidcSnapshot = @{}
        foreach ($oidcSnapshotName in $oidcRegression.Names) {
            $oidcSnapshot[$oidcSnapshotName] = @{
                Present = Test-Path -LiteralPath "Env:$oidcSnapshotName"
                Value = [Environment]::GetEnvironmentVariable($oidcSnapshotName, 'Process')
            }
        }
        return $oidcSnapshot
    }
    function Assert-OidcEnvironment {
        param([hashtable]$Snapshot)
        foreach ($oidcCheckName in $oidcRegression.Names) {
            Assert-OidcRegression ((Test-Path -LiteralPath "Env:$oidcCheckName") -eq $Snapshot[$oidcCheckName].Present -and
                [Environment]::GetEnvironmentVariable($oidcCheckName, 'Process') -ceq $Snapshot[$oidcCheckName].Value) 'authentication never exports credentials or rewrites caller environment'
        }
    }
    function Invoke-OidcCase {
        param([string]$Name, [scriptblock]$Action)
        $oidcRegression.Cases++
        Reset-OidcScenario
        $oidcCaseRecords = [Collections.Generic.List[object]]::new()
        try {
            & $Action *>&1 | ForEach-Object { $oidcCaseRecords.Add($_) }
            Assert-OidcRegression ($oidcCaseRecords.Count -eq 0) 'case emits no unexpected output on any stream'
            Assert-OidcRegression ($oidcRegression.Violations.Count -eq 0) 'no forbidden command, request, fallback or argument mutation was attempted'
            Assert-OidcRegression ($oidcRegression.NativeQueue.Count -eq 0 -and $oidcRegression.HttpQueue.Count -eq 0) 'all expected calls occurred exactly once'
            Assert-OidcRegression ($oidcRegression.DiscoveryCalls -eq
                $oidcRegression.NativeInvocations.Count + $oidcRegression.DiscoveryNonStarts) 'every wrapper invocation uses guarded Assert-Command, including authentication replays'
            Assert-OidcPrivate
            Microsoft.PowerShell.Utility\Write-Host "PASS: $Name"
        }
        catch {
            $oidcCaseLabel = $Name
            if ($_.Exception.Data.Contains('OidcAssertion')) { $oidcCaseLabel += ': ' + [string]$_.Exception.Data['OidcAssertion'] }
            $oidcRegression.Failures.Add($oidcCaseLabel)
            Microsoft.PowerShell.Utility\Write-Host "FAIL: $oidcCaseLabel"
        }
    }

    $oidcSavedEnvironment = Get-OidcEnvironmentSnapshot
    $oidcSavedExitVariable = Get-Variable LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $oidcSavedCacheVariable = Get-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue
    # PSVariable objects are live: snapshot their values before global assignments change them.
    $oidcSavedExit = @{ Present = $null -ne $oidcSavedExitVariable
        Value = if ($null -ne $oidcSavedExitVariable) { $oidcSavedExitVariable.Value } else { $null } }
    $oidcSavedCache = @{ Present = $null -ne $oidcSavedCacheVariable
        Value = if ($null -ne $oidcSavedCacheVariable) { $oidcSavedCacheVariable.Value } else { $null } }
    $oidcProbeArguments = @('storage', 'blob', 'exists', '--account-name', 'syntheticstorage', '--container-name', 'documents',
        '--name', 'synthetic.pdf', '--auth-mode', 'login')
    $oidcProbeNativeArguments = $oidcProbeArguments + @('--only-show-errors', '--output', 'json')
    try {
        foreach ($oidcOffSetting in @($null, '', 'false', 'TRUE', '1')) {
            Invoke-OidcCase 'Local default-off and non-exact opt-ins leave CLI, cache and environment untouched' {
                if ($null -eq $oidcOffSetting) { Remove-Item Env:RAG_AZURE_CLI_OIDC_REFRESH }
                else { [Environment]::SetEnvironmentVariable('RAG_AZURE_CLI_OIDC_REFRESH', $oidcOffSetting, 'Process') }
                Remove-Item Env:GITHUB_ACTIONS, Env:AZURE_CLIENT_ID, Env:ACTIONS_ID_TOKEN_REQUEST_TOKEN
                $script:AzureCliOidcRenewal = @{ IdentityKey = 'untouched-local-cache'; RefreshAt = $oidcRegression.Now.AddHours(1) }
                $oidcOffCache = $script:AzureCliOidcRenewal
                $oidcOffEnvironment = Get-OidcEnvironmentSnapshot
                Update-AzureCliGitHubOidcLogin -Force
                Add-OidcNative $oidcProbeArguments -Stdout 'local-session-ok'
                $oidcLocalResult = Invoke-Native -Command az -Arguments $oidcProbeArguments -Operation 'Synthetic local read'
                Assert-OidcRegression ($oidcLocalResult.Output -ceq 'local-session-ok' -and $oidcLocalResult.ExitCode -eq 0) 'local CLI output and exit status remain unchanged'
                Assert-OidcRegression ($oidcRegression.ClockReads -eq 0 -and $oidcRegression.HttpCalls.Count -eq 0 -and
                    [object]::ReferenceEquals($oidcOffCache, $script:AzureCliOidcRenewal)) 'disabled refresh neither consults nor changes cached renewal or clock'
                Assert-OidcEnvironment $oidcOffEnvironment
            }
        }

        foreach ($oidcRunnerMarker in @($null, 'false', 'not-github')) {
            Invoke-OidcCase 'Enabled refresh outside GitHub fails before HTTP or a command' {
                if ($null -eq $oidcRunnerMarker) { Remove-Item Env:GITHUB_ACTIONS }
                else { $env:GITHUB_ACTIONS = $oidcRunnerMarker }
                $oidcRunnerFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic Storage read' }
                Assert-OidcRegression ($oidcRunnerFailure.Message -ceq 'GitHub OIDC refresh requires a GitHub Actions runner.') 'runner requirement fails closed'
                Assert-OidcPrivate ($oidcRunnerFailure.Message + $oidcRunnerFailure.Rendered)
            }
        }

        foreach ($oidcIdentityName in @('AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID', 'AZURE_CONFIG_DIR')) {
            foreach ($oidcIdentityInvalid in @($null, '   ', 'SYNTHETIC-PRIVATE-RESPONSE-8f6c')) {
                if ($oidcIdentityName -ceq 'AZURE_CONFIG_DIR' -and $oidcIdentityInvalid -eq $oidcRegression.ResponseCanary) { continue }
                Invoke-OidcCase "Missing or invalid $oidcIdentityName fails privately before storage" {
                    if ($null -eq $oidcIdentityInvalid) { Remove-Item -LiteralPath "Env:$oidcIdentityName" }
                    else { [Environment]::SetEnvironmentVariable($oidcIdentityName, $oidcIdentityInvalid, 'Process') }
                    $oidcIdentityFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic Storage read' }
                    Assert-OidcRegression ($oidcIdentityFailure.Message -match '^GitHub OIDC refresh requires') 'identity prerequisite is validated without fallback'
                    Assert-OidcRegression ($oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.HttpCalls.Count -eq 0) 'invalid identity cannot touch authentication or Storage'
                    Assert-OidcPrivate ($oidcIdentityFailure.Message + $oidcIdentityFailure.Rendered)
                }
            }
        }

        foreach ($oidcInvalidUrl in @($null, '', 'not-a-uri', 'http://oidc.example.invalid/token',
            'https://user:synthetic@oidc.example.invalid/token', 'https://oidc.example.invalid:444/token',
            'https://oidc.example.invalid/token#fragment', 'https://oidc.example.invalid/token?audience=other',
            'https://oidc.example.invalid/token?job=1&AUDIENCE=other')) {
            Invoke-OidcCase 'Unsafe or missing OIDC URL is rejected before the first HTTP request' {
                if ($null -eq $oidcInvalidUrl) { Remove-Item Env:ACTIONS_ID_TOKEN_REQUEST_URL }
                else { [Environment]::SetEnvironmentVariable('ACTIONS_ID_TOKEN_REQUEST_URL', $oidcInvalidUrl, 'Process') }
                $oidcUrlFailure = Get-OidcFailure { Get-GitHubOidcAssertion }
                Assert-OidcRegression ($oidcUrlFailure.Message -match '^Could not obtain a fresh GitHub OIDC assertion\.') 'unsafe endpoint failure has static sanitized guidance'
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 0) 'URL validation precedes bearer transmission'
                Assert-OidcPrivate ($oidcUrlFailure.Message + $oidcUrlFailure.Rendered)
            }
        }
        foreach ($oidcMissingBearer in @($null, '', ' ')) {
            Invoke-OidcCase 'Missing request bearer is rejected without HTTP or credential diagnostics' {
                if ($null -eq $oidcMissingBearer) { Remove-Item Env:ACTIONS_ID_TOKEN_REQUEST_TOKEN }
                else { [Environment]::SetEnvironmentVariable('ACTIONS_ID_TOKEN_REQUEST_TOKEN', $oidcMissingBearer, 'Process') }
                $oidcBearerFailure = Get-OidcFailure { Get-GitHubOidcAssertion }
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 0) 'missing bearer is never sent'
                Assert-OidcPrivate ($oidcBearerFailure.Message + $oidcBearerFailure.Rendered)
            }
        }
        foreach ($oidcQuerySuffix in @('', '?job=synthetic')) {
            Invoke-OidcCase 'Real assertion fetch uses HTTPS bearer, encoded audience, timeout and redirect refusal' {
                $env:ACTIONS_ID_TOKEN_REQUEST_URL = 'https://oidc.example.invalid/token' + $oidcQuerySuffix
                $oidcFetchEnvironment = Get-OidcEnvironmentSnapshot
                Add-OidcHttp
                # The JWT must be captured privately, never piped to host or exported.
                $oidcPrivateAssertion = Get-GitHubOidcAssertion
                Assert-OidcRegression ($oidcPrivateAssertion -is [string] -and $oidcPrivateAssertion -ceq $oidcRegression.PendingJwt) 'fetch returns exactly one JWT to its private caller'
                Assert-OidcRegression ($oidcRegression.HttpCalls[0].HeaderReference.Count -eq 0 -and
                    $oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'request headers are cleared without logging or native authentication'
                Assert-OidcEnvironment $oidcFetchEnvironment
                $oidcPrivateAssertion = $null
            }
        }
        foreach ($oidcFetchMode in @('throw', 'redirect')) {
            Invoke-OidcCase "OIDC $oidcFetchMode failure suppresses endpoint, bearer and response" {
                Add-OidcHttp -Mode $oidcFetchMode
                $oidcFetchFailure = Get-OidcFailure { Get-GitHubOidcAssertion }
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 1 -and $oidcRegression.Logs.Count -eq 0 -and
                    $oidcRegression.HttpCalls[0].HeaderReference.Count -eq 0) 'failed or redirected requests are not retried and headers are cleared'
                Assert-OidcPrivate ($oidcFetchFailure.Message + $oidcFetchFailure.Rendered)
            }
        }
        foreach ($oidcBadResponse in @($null, @{}, @{ value = $null }, @{ value = 42 },
            @{ value = @('a.b.c') }, @{ value = '' }, @{ value = 'opaque-response' },
            @{ value = $oidcRegression.ResponseCanary }, @{ value = "aaa.bbb.ccc`n" },
            @{ value = 'aaa.b+b.ccc' }, @{ value = 'a.b.c.d' })) {
            Invoke-OidcCase 'Malformed OIDC response fails privately without payload or native login' {
                Add-OidcHttp -Mode custom -Response $oidcBadResponse
                $oidcDirectResponseFailure = Get-OidcFailure { Get-GitHubOidcAssertion }
                Assert-OidcRegression ($oidcDirectResponseFailure.Message -match '^Could not obtain a fresh GitHub OIDC assertion\.') 'assertion fetch itself sanitizes malformed payloads before renewal can wrap the error'
                Assert-OidcPrivate ($oidcDirectResponseFailure.Message + $oidcDirectResponseFailure.Rendered)
                Assert-OidcRegression (-not $oidcDirectResponseFailure.Message.Contains('opaque-response')) 'assertion fetch does not render malformed raw payload'
                Add-OidcHttp -Mode custom -Response $oidcBadResponse
                $oidcResponseFailure = Get-OidcFailure { Update-AzureCliGitHubOidcLogin }
                Assert-OidcRegression ($oidcResponseFailure.Message -match '^Azure CLI GitHub OIDC renewal failed\.' -and
                    $oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'malformed assertion stops renewal before any login'
                Assert-OidcPrivate ($oidcResponseFailure.Message + $oidcResponseFailure.Rendered + ' ')
                Assert-OidcRegression (-not $oidcResponseFailure.Message.Contains('opaque-response')) 'malformed raw payload is not rendered'
            }
        }
        foreach ($oidcBadClaim in @('{}', '{"exp":"invalid"}', '{"exp":999999999999999999}', 'not-json')) {
            Invoke-OidcCase 'Invalid JWT expiry claims fail closed in memory without login' {
                $oidcBadClaimJwt = New-OidcFixtureJwt -Payload $oidcBadClaim
                Add-OidcHttp -Mode custom -Response @{ value = $oidcBadClaimJwt }
                $oidcClaimsFailure = Get-OidcFailure { Update-AzureCliGitHubOidcLogin }
                Assert-OidcRegression ($oidcRegression.NativeCalls.Count -eq 0 -and
                    $null -eq (Get-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue)) 'invalid expiry cannot establish a reusable session'
                Assert-OidcPrivate ($oidcClaimsFailure.Message + $oidcClaimsFailure.Rendered)
            }
        }
        Invoke-OidcCase 'Syntactically JWT-shaped but invalid base64url payload fails privately before login' {
            $oidcUndecodableJwt = 'eyJhbGciOiJub25lIn0._.c3ludGhldGlj'
            $oidcRegression.JwtFixtures.Add($oidcUndecodableJwt)
            Add-OidcHttp -Mode custom -Response @{ value = $oidcUndecodableJwt }
            $oidcDecodeFailure = Get-OidcFailure { Update-AzureCliGitHubOidcLogin }
            Assert-OidcRegression ($oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'invalid base64url cannot reach login or diagnostics'
            Assert-OidcPrivate ($oidcDecodeFailure.Message + $oidcDecodeFailure.Rendered)
        }
        foreach ($oidcShortLifetime in @(-1, 0, 60)) {
            Invoke-OidcCase 'Expired or at-most-sixty-second assertions cannot initiate login' {
                Add-OidcHttp -Lifetime $oidcShortLifetime
                $oidcStaleFailure = Get-OidcFailure { Update-AzureCliGitHubOidcLogin }
                Assert-OidcRegression ($oidcRegression.NativeCalls.Count -eq 0) 'freshness threshold is checked before invoking login'
                Assert-OidcPrivate ($oidcStaleFailure.Message + $oidcStaleFailure.Rendered)
            }
        }

        Invoke-OidcCase 'Real recursive login skips refresh, suppresses both streams and caches only identity/time' {
            $oidcLoginEnvironment = Get-OidcEnvironmentSnapshot
            Add-OidcRenewal
            Update-AzureCliGitHubOidcLogin
            Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc|login|select') 'one assertion fetch, one login and one subscription selection, no recursive fetch'
            Assert-OidcRegression ($script:AzureCliOidcRenewal.Count -eq 2 -and
                $script:AzureCliOidcRenewal.RefreshAt -eq $oidcRegression.Epoch.AddSeconds(120)) 'cache holds only identity and bounded refresh time'
            Assert-OidcPrivate ($script:AzureCliOidcRenewal | ConvertTo-Json -Compress)
            Assert-OidcRegression ($oidcRegression.Logs.Count -eq 0 -and $oidcRegression.Displays.Count -eq 0) 'echoed authentication output never creates diagnostics'
            Assert-OidcEnvironment $oidcLoginEnvironment
        }
        Invoke-OidcCase 'Refresh cadence at zero, 119 seconds and 121 seconds is bounded to two minutes' {
            foreach ($oidcElapsed in @(0, 119, 121)) {
                $oidcRegression.Now = $oidcRegression.Epoch.AddSeconds($oidcElapsed)
                if ($oidcElapsed -ne 119) { Add-OidcRenewal }
                Add-OidcNative $oidcProbeArguments
                $oidcCadenceResult = Invoke-Native az $oidcProbeArguments 'Synthetic cadence read'
                Assert-OidcRegression ($oidcCadenceResult.ExitCode -eq 0) 'each operation executes after its renewal check'
                $oidcExpectedFetches = if ($oidcElapsed -eq 121) { 2 } else { 1 }
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq $oidcExpectedFetches) 'cached assertion is reused only inside its refresh window'
            }
            Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work|work|oidc|login|select|work') 'renewal always precedes the next operation'
        }
        Invoke-OidcCase 'Short-lived assertion advances renewal to expiry minus sixty seconds' {
            Add-OidcRenewal -Lifetime 90
            Update-AzureCliGitHubOidcLogin
            Assert-OidcRegression ($script:AzureCliOidcRenewal.RefreshAt -eq $oidcRegression.Epoch.AddSeconds(30)) 'short expiry wins over the two-minute cadence'
            $oidcRegression.Now = $oidcRegression.Epoch.AddSeconds(29)
            Update-AzureCliGitHubOidcLogin
            $oidcRegression.Now = $oidcRegression.Epoch.AddSeconds(30)
            Add-OidcRenewal
            Update-AzureCliGitHubOidcLogin
            Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 2) 'refresh occurs at the exact earlier deadline'
        }

        foreach ($oidcNextOperation in @('Storage', 'Search data', 'health revision')) {
            Invoke-OidcCase "After fifteen-minute provisioning gap, renewal precedes $oidcNextOperation" {
                Add-OidcRenewal
                Update-AzureCliGitHubOidcLogin
                # Simulate elapsed provisioning, never execute a deployment or azd command.
                $oidcRegression.Now = $oidcRegression.Epoch.AddMinutes(15)
                Add-OidcRenewal
                switch ($oidcNextOperation) {
                    'Storage' {
                        Add-OidcNative $oidcProbeNativeArguments -Stdout '{"exists":false}'
                        $oidcAfterGap = Invoke-StorageCli $oidcProbeArguments 'Synthetic post-provision Storage read'
                        Assert-OidcRegression ($oidcAfterGap.exists -eq $false) 'Storage read uses the renewed session'
                    }
                    'Search data' {
                        Add-OidcNative @('account', 'get-access-token', '--subscription', $env:AZURE_SUBSCRIPTION_ID,
                            '--resource', 'https://search.azure.com', '--query', 'accessToken', '--output', 'tsv', '--only-show-errors') -Stdout $oidcRegression.SearchToken
                        $oidcRegression.HttpQueue.Enqueue(@{ Kind = 'search' })
                        $oidcAfterGap = Invoke-SearchRequest -Values @{ AZURE_SEARCH_ENDPOINT = 'https://synthetic.search.windows.net'
                            AZURE_SUBSCRIPTION_ID = $env:AZURE_SUBSCRIPTION_ID } -Path indexes
                        Assert-OidcRegression ($oidcAfterGap.value.Count -eq 0) 'Search data request follows renewed CLI token acquisition'
                    }
                    'health revision' {
                        $oidcHealthArguments = @('containerapp', 'show', '--name', 'synthetic-backend', '--resource-group', 'synthetic-group',
                            '--subscription', $env:AZURE_SUBSCRIPTION_ID, '--query', '{state:properties.provisioningState,ready:properties.latestReadyRevisionName}')
                        Add-OidcNative ($oidcHealthArguments + @('--only-show-errors', '--output', 'json')) -Stdout '{"state":"Succeeded","ready":"synthetic-revision"}'
                        $oidcAfterGap = Invoke-AzJson $oidcHealthArguments 'Synthetic health revision read'
                        Assert-OidcRegression ($oidcAfterGap.state -ceq 'Succeeded') 'health CLI read uses the same renewal guard'
                    }
                }
                $oidcGapEvents = 'oidc|login|select|oidc|login|select|work'
                if ($oidcNextOperation -ceq 'Search data') { $oidcGapEvents += '|search' }
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq $oidcGapEvents) 'long provisioning cannot leave a static expired assertion for the next operation'
            }
        }

        foreach ($oidcChangedIdentity in @('AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID', 'AZURE_CONFIG_DIR')) {
            Invoke-OidcCase "Changing $oidcChangedIdentity invalidates the renewal cache target" {
                Add-OidcRenewal
                Update-AzureCliGitHubOidcLogin
                $oidcOldCacheKey = $script:AzureCliOidcRenewal.IdentityKey
                $oidcNewIdentity = if ($oidcChangedIdentity -ceq 'AZURE_CONFIG_DIR') { $env:AZURE_CONFIG_DIR + '-other' }
                    else { '44444444-4444-4444-8444-444444444444' }
                [Environment]::SetEnvironmentVariable($oidcChangedIdentity, $oidcNewIdentity, 'Process')
                Add-OidcRenewal
                Update-AzureCliGitHubOidcLogin
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 2 -and
                    $script:AzureCliOidcRenewal.IdentityKey -cne $oidcOldCacheKey) 'a cached session cannot cross identity, subscription or isolated config boundaries'
            }
        }
        Invoke-OidcCase 'Turning refresh off bypasses a populated cache without invalidating local authentication' {
            Add-OidcRenewal
            Update-AzureCliGitHubOidcLogin
            $oidcBeforeOffCache = $script:AzureCliOidcRenewal
            $oidcBeforeOffClockReads = $oidcRegression.ClockReads
            $env:RAG_AZURE_CLI_OIDC_REFRESH = 'false'
            $env:AZURE_SUBSCRIPTION_ID = '44444444-4444-4444-8444-444444444444'
            Update-AzureCliGitHubOidcLogin -Force
            Add-OidcNative $oidcProbeArguments
            $oidcOffResult = Invoke-Native az $oidcProbeArguments 'Synthetic disabled-refresh read'
            Assert-OidcRegression ($oidcOffResult.ExitCode -eq 0 -and $oidcRegression.ClockReads -eq $oidcBeforeOffClockReads -and
                [object]::ReferenceEquals($oidcBeforeOffCache, $script:AzureCliOidcRenewal)) 'environment opt-in, not cache presence, controls renewal'
            $env:RAG_AZURE_CLI_OIDC_REFRESH = 'true'
            Add-OidcRenewal
            Update-AzureCliGitHubOidcLogin
            Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 2) 're-enabling checks the changed target instead of trusting the old cache'
        }
        Invoke-OidcCase 'Mismatched or missing explicit subscription fails before any refresh or operation' {
            foreach ($oidcWrongSubscription in @(@('--subscription'), @('--subscription', '44444444-4444-4444-8444-444444444444'))) {
                $oidcSubscriptionFailure = Get-OidcFailure {
                    Invoke-Native az (@('storage', 'blob', 'exists') + $oidcWrongSubscription) 'Synthetic wrong-target read'
                }
                Assert-OidcRegression ($oidcSubscriptionFailure.Message -ceq 'Azure CLI command subscription differs from the OIDC renewal target.') 'subscription pin prevents cross-target execution'
            }
        }

        foreach ($oidcExpiryText in @('AADSTS700024: client assertion expired (StaticAssertionExpired)',
            'AADSTS70002223: expired credential', 'AADSTS70002224: expired credential',
            'client assertion expired', 'client assertion outside valid time range')) {
            foreach ($oidcExpiryStream in @('stdout', 'stderr')) {
                Invoke-OidcCase "Static assertion expiry from $oidcExpiryStream forces one fresh login then succeeds" {
                    Add-OidcRenewal
                    $oidcFirstOut = if ($oidcExpiryStream -ceq 'stdout') { $oidcExpiryText } else { '' }
                    $oidcFirstErr = if ($oidcExpiryStream -ceq 'stderr') { $oidcExpiryText } else { '' }
                    Add-OidcNative $oidcProbeNativeArguments -Stdout $oidcFirstOut -Stderr $oidcFirstErr -ExitCode 1
                    Add-OidcRenewal
                    Add-OidcNative $oidcProbeNativeArguments -Stdout '{"exists":true}'
                    $oidcRecovered = Invoke-StorageCli $oidcProbeArguments 'Synthetic recovered Storage read'
                    Assert-OidcRegression ($oidcRecovered.exists -eq $true -and $oidcRegression.HttpCalls.Count -eq 2 -and
                        $oidcRegression.JwtFixtures[0] -cne $oidcRegression.JwtFixtures[1]) 'recovery obtains a different assertion even inside the cached two-minute window'
                    Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work|oidc|login|select|work' -and
                        $oidcRegression.Delays.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'expiry replay is authentication-only, not a Storage propagation retry'
                }
            }
        }
        foreach ($oidcTerminalCaller in @('native', 'Storage')) {
            Invoke-OidcCase "Second assertion expiry is terminal for $oidcTerminalCaller with no six-attempt retry" {
                Add-OidcRenewal
                Add-OidcNative $oidcProbeNativeArguments -Stderr 'AADSTS700024: StaticAssertionExpired' -Stdout '' -ExitCode 1
                Add-OidcRenewal
                Add-OidcNative $oidcProbeNativeArguments -Stderr 'AADSTS700024: StaticAssertionExpired' -Stdout '' -ExitCode 1
                if ($oidcTerminalCaller -ceq 'native') {
                    $oidcTerminalResult = Invoke-Native az $oidcProbeNativeArguments 'Synthetic terminal read' -AllowFailure
                    Assert-OidcRegression ($oidcTerminalResult.ExitCode -eq 1 -and $oidcTerminalResult.AuthenticationFailed -eq $true) 'terminal result carries AuthenticationFailed'
                    Assert-OidcPrivate $oidcTerminalResult.FailureMessage
                }
                else {
                    $oidcTerminalFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic terminal Storage read' }
                    Assert-OidcRegression ($oidcTerminalFailure.Message -match 'no Storage retry was attempted' -and
                        $oidcTerminalFailure.Message -notmatch 'after six bounded attempts') 'Storage recognizes terminal authentication instead of propagation failure'
                    Assert-OidcPrivate ($oidcTerminalFailure.Message + $oidcTerminalFailure.Rendered)
                }
                Assert-OidcRegression ($oidcRegression.HttpCalls.Count -eq 2 -and $oidcRegression.NativeCalls.Count -eq 6 -and
                    $oidcRegression.Delays.Count -eq 0 -and $oidcRegression.Logs.Count -eq 1) 'only one forced renewal and one final masked failure diagnostic'
            }
        }
        foreach ($oidcAuthText in @('AADSTS700016: application not found', 'AADSTS500011: invalid resource',
            'ClientAuthenticationError', 'AuthenticationFailed', 'please run az login', 'az login is required',
            'could not retrieve credential', 'client_assertion rejected')) {
            foreach ($oidcAuthStream in @('stdout', 'stderr')) {
                Invoke-OidcCase "Non-expiry authentication from $oidcAuthStream is classified without forced refresh or delay" {
                    Add-OidcRenewal
                    $oidcAuthOut = if ($oidcAuthStream -ceq 'stdout') { $oidcAuthText } else { '' }
                    $oidcAuthErr = if ($oidcAuthStream -ceq 'stderr') { $oidcAuthText } else { '' }
                    Add-OidcNative $oidcProbeNativeArguments -Stdout $oidcAuthOut -Stderr $oidcAuthErr -ExitCode 3
                    $oidcAuthFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic authentication failure' }
                    Assert-OidcRegression ($oidcAuthFailure.Message -match 'no Storage retry was attempted' -and
                        $oidcRegression.HttpCalls.Count -eq 1 -and $oidcRegression.NativeCalls.Count -eq 3 -and
                        $oidcRegression.Delays.Count -eq 0) 'non-expiry AADSTS and credential errors stop immediately with no forced authentication'
                    Assert-OidcPrivate ($oidcAuthFailure.Message + $oidcAuthFailure.Rendered)
                }
            }
        }

        foreach ($oidcRenewalPhase in @('login', 'account set', 'REST')) {
            foreach ($oidcRenewalPosition in @('initial', 'forced')) {
                Invoke-OidcCase "Failed $oidcRenewalPosition renewal at $oidcRenewalPhase stops Storage with no fallback or credentials" {
                    if ($oidcRenewalPosition -ceq 'forced') {
                        Add-OidcRenewal
                        Update-AzureCliGitHubOidcLogin
                        Add-OidcNative $oidcProbeNativeArguments -Stdout '' -Stderr 'AADSTS700024: StaticAssertionExpired' -ExitCode 1
                    }
                    switch ($oidcRenewalPhase) {
                        'login' { Add-OidcRenewal -LoginExit 7 }
                        'account set' { Add-OidcRenewal -SelectExit 8 }
                        'REST' { Add-OidcRenewal -HttpMode throw }
                    }
                    $oidcRenewFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic blocked Storage operation' }
                    Assert-OidcRegression ($oidcRenewFailure.Message -match '^Azure CLI GitHub OIDC renewal failed\.' -and
                        $oidcRegression.Logs.Count -eq 0 -and $oidcRegression.Delays.Count -eq 0 -and $oidcRegression.Displays.Count -eq 0) 'renewal errors suppress all native and REST details without Storage retries'
                    $oidcExpectedWorkCalls = if ($oidcRenewalPosition -ceq 'forced') { 1 } else { 0 }
                    Assert-OidcRegression (@($oidcRegression.NativeCalls | Where-Object Kind -CEQ work).Count -eq $oidcExpectedWorkCalls) 'no Storage operation follows failed login, subscription selection or assertion fetch'
                    if ($oidcRenewalPosition -ceq 'initial') {
                        Assert-OidcRegression ($null -eq (Get-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue)) 'failed initial authentication cannot establish a cache entry'
                    }
                    Assert-OidcPrivate ($oidcRenewFailure.Message + $oidcRenewFailure.Rendered)
                }
            }
        }

        foreach ($oidcSuppressExit in @(0, 17)) {
            foreach ($oidcSuppressAllow in @($false, $true)) {
                Invoke-OidcCase 'SuppressDiagnostics hides JWT and arbitrary opaque stdout/stderr on success and failure' {
                    $env:RAG_AZURE_CLI_OIDC_REFRESH = 'false'
                    $oidcEchoJwt = New-OidcFixtureJwt
                    Add-OidcNative @('synthetic-private-command') -Stdout ($oidcEchoJwt + $oidcRegression.OpaqueStdout) `
                        -Stderr ($oidcEchoJwt + $oidcRegression.OpaqueStderr) -ExitCode $oidcSuppressExit
                    if ($oidcSuppressExit -ne 0 -and -not $oidcSuppressAllow) {
                        $oidcSuppressedFailure = Get-OidcFailure {
                            Invoke-Native az @('synthetic-private-command') 'Synthetic private operation' -SkipOidcRefresh -SuppressDiagnostics
                        }
                        Assert-OidcRegression ($oidcSuppressedFailure.Message -ceq 'Private authentication command failed; output suppressed.') 'suppressed thrown failure contains only fixed guidance'
                        Assert-OidcPrivate ($oidcSuppressedFailure.Message + $oidcSuppressedFailure.Rendered)
                    }
                    else {
                        $oidcSuppressedResult = Invoke-Native az @('synthetic-private-command') 'Synthetic private operation' -SkipOidcRefresh -SuppressDiagnostics -AllowFailure:$oidcSuppressAllow
                        Assert-OidcRegression ($oidcSuppressedResult.Output -ceq '' -and $oidcSuppressedResult.ExitCode -eq $oidcSuppressExit -and
                            -not $oidcSuppressedResult.ContainsKey('LogPath') -and -not $oidcSuppressedResult.ContainsKey('FailureMessage')) 'suppressed result retains status only, with no tail or log path'
                        Assert-OidcPrivate ($oidcSuppressedResult | ConvertTo-Json -Compress)
                    }
                    Assert-OidcRegression ($oidcRegression.Logs.Count -eq 0 -and $oidcRegression.Displays.Count -eq 0) 'suppression bypasses diagnostics even for opaque unlabelled canaries'
                }
            }
        }
        foreach ($oidcNoStartAllow in @($false, $true)) {
            Invoke-OidcCase 'Suppressed pre-start discovery failure never launches a process or logs opaque errors' {
                $env:RAG_AZURE_CLI_OIDC_REFRESH = 'false'
                $oidcRegression.DiscoveryFailure = $true
                $oidcRegression.DiscoveryNonStarts = 1
                if ($oidcNoStartAllow) {
                    $oidcNoStart = Invoke-Native az @('synthetic-private-command') 'Synthetic unavailable mock' -SkipOidcRefresh -SuppressDiagnostics -AllowFailure
                    Assert-OidcRegression ($oidcNoStart.ExitCode -eq -1 -and $oidcNoStart.Output -ceq '') 'startup failure returns only a private status when allowed'
                    Assert-OidcPrivate ($oidcNoStart | ConvertTo-Json -Compress)
                }
                else {
                    $oidcNoStartFailure = Get-OidcFailure {
                        Invoke-Native az @('synthetic-private-command') 'Synthetic unavailable mock' -SkipOidcRefresh -SuppressDiagnostics
                    }
                    Assert-OidcRegression ($oidcNoStartFailure.Message -ceq 'Private authentication command failed; output suppressed.') 'startup failure throws only fixed private guidance'
                    Assert-OidcPrivate ($oidcNoStartFailure.Message + $oidcNoStartFailure.Rendered)
                }
                Assert-OidcRegression ($oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'discovery failure cannot execute a process or persist output'
            }
        }
        foreach ($oidcSeparationExit in @(0, 9)) {
            Invoke-OidcCase 'Real native wrapper keeps stderr out of JSON stdout and preserves exit/error preferences' {
                $env:RAG_AZURE_CLI_OIDC_REFRESH = 'false'
                $oidcPreviousPreference = $ErrorActionPreference
                Add-OidcNative @('synthetic-json-command') -Stdout '{"ok":true}' -Stderr 'synthetic-stderr-only' -ExitCode $oidcSeparationExit
                $oidcSeparated = Invoke-Native az @('synthetic-json-command') 'Synthetic stream separation' -AllowFailure
                Assert-OidcRegression (($oidcSeparated.Output | ConvertFrom-Json).ok -eq $true -and
                    -not $oidcSeparated.Output.Contains('synthetic-stderr-only') -and
                    $oidcSeparated.ExitCode -eq $oidcSeparationExit -and $ErrorActionPreference -ceq $oidcPreviousPreference) 'stdout, stderr, status and caller error preference stay independent'
                if ($oidcSeparationExit -ne 0) {
                    Assert-OidcRegression ($oidcRegression.Logs.Count -eq 1 -and
                        $oidcRegression.Logs[0].Text.Contains('synthetic-stderr-only') -and
                        $oidcSeparated.FailureMessage.Contains('synthetic-stderr-only')) 'non-suppressed failures still capture stderr in masked diagnostics'
                }
            }
        }

        foreach ($oidcPrecondition in @(@('--if-match', '"synthetic-etag-exact-01"'), @('--if-none-match', '*'))) {
            Invoke-OidcCase 'Expired-auth upload replay preserves every argument and original concurrency precondition' {
                $oidcUploadArguments = @('storage', 'blob', 'upload', '--name', 'folder/synthetic document.pdf',
                    '--file', (Join-Path $script:RepositoryRoot '__oidc_fixture_never_created__/synthetic document.pdf'),
                    '--overwrite', 'true', '--content-type', 'application/pdf', '--no-progress',
                    '--account-name', 'syntheticstorage', '--container-name', 'documents', '--auth-mode', 'login',
                    '--subscription', $env:AZURE_SUBSCRIPTION_ID) + $oidcPrecondition + @('--metadata',
                    ('sha256=' + ('a' * 64)), 'rag_uploader=webapp-aspireragtemplate', 'rag_environment=synthetic', 'category=synthetic')
                $oidcUploadOriginal = $oidcUploadArguments.Clone()
                $oidcUploadNative = $oidcUploadArguments + @('--only-show-errors', '--output', 'json')
                Add-OidcRenewal
                # Authentication rejection happens before any simulated remote mutation.
                Add-OidcNative $oidcUploadNative -Stdout '' -Stderr 'AADSTS700024: StaticAssertionExpired before remote operation' -ExitCode 1 -Effect $false
                Add-OidcRenewal
                Add-OidcNative $oidcUploadNative -Stdout '{"etag":"synthetic-new-etag"}' -Effect $true
                $oidcUploadResult = Invoke-StorageCli $oidcUploadArguments 'Synthetic guarded upload'
                $oidcUploadCalls = @($oidcRegression.NativeCalls | Where-Object Kind -CEQ work)
                Assert-OidcArguments $oidcUploadArguments $oidcUploadOriginal
                Assert-OidcArguments $oidcUploadCalls[0].Arguments $oidcUploadNative
                Assert-OidcArguments $oidcUploadCalls[1].Arguments $oidcUploadNative
                Assert-OidcRegression ($oidcUploadCalls.Count -eq 2 -and $oidcRegression.Effects -eq 1 -and
                    $oidcUploadResult.etag -ceq 'synthetic-new-etag' -and $oidcRegression.Delays.Count -eq 0) 'auth-only replay has one simulated remote effect and never drops ETag protection'
            }
        }
        Invoke-OidcCase 'Native wrapper does not introduce generic network retries for an unguarded write' {
            Add-OidcRenewal
            $oidcUnguardedArguments = @('storage', 'blob', 'upload', '--name', 'synthetic.pdf', '--auth-mode', 'login')
            Add-OidcNative $oidcUnguardedArguments -Stdout '' -Stderr 'synthetic network timeout HTTP 503' -ExitCode 4
            $oidcNetworkResult = Invoke-Native az $oidcUnguardedArguments 'Synthetic non-auth timeout' -AllowFailure
            Assert-OidcRegression ($oidcNetworkResult.ExitCode -eq 4 -and -not $oidcNetworkResult.ContainsKey('AuthenticationFailed') -and
                $oidcRegression.HttpCalls.Count -eq 1 -and $oidcRegression.NativeCalls.Count -eq 3 -and
                $oidcRegression.Delays.Count -eq 0) 'non-auth failures never trigger a forced login or native replay'
        }
        foreach ($oidcGenericOutcome in @('exhausted', 'sixth succeeds')) {
            Invoke-OidcCase "Existing generic Storage six-attempt policy is unchanged when $oidcGenericOutcome" {
                Add-OidcRenewal
                $oidcGuardedArguments = $oidcProbeArguments + @('--if-match', '"synthetic-existing-etag"')
                $oidcGuardedNative = $oidcGuardedArguments + @('--only-show-errors', '--output', 'json')
                foreach ($oidcGenericAttempt in 1..6) {
                    if ($oidcGenericAttempt -eq 6 -and $oidcGenericOutcome -ceq 'sixth succeeds') {
                        Add-OidcNative $oidcGuardedNative -Stdout '{"ok":true}'
                    }
                    else { Add-OidcNative $oidcGuardedNative -Stdout '' -Stderr 'synthetic Storage propagation HTTP 503' -ExitCode 5 }
                }
                if ($oidcGenericOutcome -ceq 'exhausted') {
                    $oidcGenericFailure = Get-OidcFailure { Invoke-StorageCli $oidcGuardedArguments 'Synthetic generic Storage retry' }
                    Assert-OidcRegression ($oidcGenericFailure.Message -match 'after six bounded attempts' -and
                        $oidcGenericFailure.Message -notmatch 'authentication is unavailable') 'generic exhaustion retains the existing helper classification'
                }
                else {
                    $oidcGenericSuccess = Invoke-StorageCli $oidcGuardedArguments 'Synthetic generic Storage retry'
                    Assert-OidcRegression ($oidcGenericSuccess.ok -eq $true) 'sixth generic attempt can still succeed'
                }
                Assert-OidcRegression (($oidcRegression.Delays -join '|') -ceq '2|4|8|16|30' -and
                    @($oidcRegression.NativeCalls | Where-Object Kind -CEQ work).Count -eq 6 -and
                    $oidcRegression.HttpCalls.Count -eq 1) 'generic retry budget and backoff stay bounded and do not force fresh authentication'
            }
        }

        Invoke-OidcCase 'Real authentication exception helper marks Data without changing the public message' {
            $oidcHelperMessage = 'Synthetic terminal authentication failure.'
            $oidcHelperException = New-AzureCliAuthenticationException $oidcHelperMessage
            Assert-OidcRegression ($oidcHelperException -is [InvalidOperationException] -and
                $oidcHelperException.Message -ceq $oidcHelperMessage -and
                $oidcHelperException.Data.Count -eq 1 -and
                $oidcHelperException.Data['AzureCliAuthenticationFailed'] -is [bool] -and
                $oidcHelperException.Data['AzureCliAuthenticationFailed'] -eq $true) 'real common helper stores only the boolean authentication marker in exception Data'
            Assert-OidcRegression ($oidcHelperException.ToString() -notmatch 'AzureCliAuthenticationFailed') 'exception rendering does not expose internal authentication classification'
        }
        foreach ($oidcMarkedFetchMode in @('throw', 'custom')) {
            Invoke-OidcCase "Real assertion fetch $oidcMarkedFetchMode failure retains the private authentication Data marker" {
                Add-OidcHttp -Mode $oidcMarkedFetchMode -Response @{ value = $oidcRegression.ResponseCanary }
                $oidcMarkedFetchFailure = Get-OidcFailure { Get-GitHubOidcAssertion }
                Assert-OidcAuthenticationFailure $oidcMarkedFetchFailure
                Assert-OidcRegression ($oidcMarkedFetchFailure.Message -match '^Could not obtain a fresh GitHub OIDC assertion\.' -and
                    $oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0 -and
                    $oidcRegression.HttpCalls[0].HeaderReference.Count -eq 0) 'fetch failures are sanitized and marked before renewal wraps them'
            }
        }
        Invoke-OidcCase 'Real Storage final authentication failure throws the Data marker without propagation retries' {
            Add-OidcRenewal
            $oidcStorageFailureJwt = New-OidcFixtureJwt
            Add-OidcNative $oidcProbeNativeArguments -Stdout '' -Stderr (
                'AADSTS700016: synthetic rejected identity; client_assertion=' + $oidcRegression.ResponseCanary +
                "`nBearer " + $oidcRegression.RequestBearer + "`n" + $oidcStorageFailureJwt) -ExitCode 3
            $oidcMarkedStorageFailure = Get-OidcFailure { Invoke-StorageCli $oidcProbeArguments 'Synthetic marked Storage failure' }
            Assert-OidcAuthenticationFailure $oidcMarkedStorageFailure
            Assert-OidcRegression ($oidcMarkedStorageFailure.Message -match 'no Storage retry was attempted' -and
                ($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work' -and
                $oidcRegression.Logs.Count -eq 1) 'Storage preserves the terminal marker with one masked native diagnostic and no retry'
        }

        foreach ($oidcReadinessRenewalPhase in @('HTTP', 'login', 'selection')) {
            Invoke-OidcCase "Real readiness stops failed $oidcReadinessRenewalPhase renewal at its first backend CLI read" {
                $oidcReadinessValues = New-OidcHealthValues
                $oidcReadinessEnvironment = Get-OidcEnvironmentSnapshot
                switch ($oidcReadinessRenewalPhase) {
                    'HTTP' { Add-OidcRenewal -HttpMode throw; $oidcReadinessExpectedEvents = 'oidc' }
                    'login' { Add-OidcRenewal -LoginExit 7; $oidcReadinessExpectedEvents = 'oidc|login' }
                    'selection' { Add-OidcRenewal -SelectExit 8; $oidcReadinessExpectedEvents = 'oidc|login|select' }
                }
                $oidcReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcReadinessFailure
                Assert-OidcRegression ($oidcReadinessFailure.Message -match '^Azure CLI GitHub OIDC renewal failed\.' -and
                    ($oidcRegression.Events -join '|') -ceq $oidcReadinessExpectedEvents) 'readiness rethrows the original static renewal failure immediately'
                Assert-OidcRegression (@($oidcRegression.NativeCalls | Where-Object Kind -CEQ work).Count -eq 0 -and
                    @($oidcRegression.HttpCalls | Where-Object Kind -CEQ frontend).Count -eq 0 -and
                    $oidcRegression.Logs.Count -eq 0) 'failed first renewal performs no backend work, frontend HTTP or diagnostic writes'
                Assert-OidcRegression ($null -eq (Get-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue) -and
                    $oidcRegression.HttpCalls[0].HeaderReference.Count -eq 0) 'failed readiness renewal leaves no cache or retained authorization header'
                Assert-OidcEnvironment $oidcReadinessEnvironment
            }
        }
        foreach ($oidcReadinessMalformed in @('response', 'claims', 'stale assertion')) {
            Invoke-OidcCase "Real readiness treats malformed $oidcReadinessMalformed as terminal authentication not warm-up" {
                $oidcReadinessValues = New-OidcHealthValues
                switch ($oidcReadinessMalformed) {
                    'response' { Add-OidcHttp -Mode custom -Response @{ value = $oidcRegression.ResponseCanary } }
                    'claims' { Add-OidcHttp -Mode custom -Response @{ value = (New-OidcFixtureJwt -Payload '{}') } }
                    'stale assertion' { Add-OidcHttp -Lifetime 60 }
                }
                $oidcMalformedReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcMalformedReadinessFailure
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc' -and
                    $oidcRegression.NativeCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0 -and
                    $oidcRegression.HttpCalls[0].HeaderReference.Count -eq 0) 'invalid assertion cannot start login, backend work or frontend readiness HTTP'
            }
        }
        foreach ($oidcReadinessGuard in @('runner', 'client', 'tenant', 'subscription', 'config directory',
            'HTTP endpoint', 'audience override', 'request bearer')) {
            Invoke-OidcCase "Real readiness preserves the flagged $oidcReadinessGuard configuration guard" {
                switch ($oidcReadinessGuard) {
                    'runner' { $env:GITHUB_ACTIONS = 'false' }
                    'client' { $env:AZURE_CLIENT_ID = $oidcRegression.ResponseCanary }
                    'tenant' { $env:AZURE_TENANT_ID = $oidcRegression.ResponseCanary }
                    'subscription' { $env:AZURE_SUBSCRIPTION_ID = $oidcRegression.ResponseCanary }
                    'config directory' { $env:AZURE_CONFIG_DIR = ' ' }
                    'HTTP endpoint' { $env:ACTIONS_ID_TOKEN_REQUEST_URL = 'http://oidc.example.invalid/token' }
                    'audience override' { $env:ACTIONS_ID_TOKEN_REQUEST_URL += '&audience=other' }
                    'request bearer' { Remove-Item Env:ACTIONS_ID_TOKEN_REQUEST_TOKEN }
                }
                $oidcReadinessValues = New-OidcHealthValues
                $oidcGuardReadinessEnvironment = Get-OidcEnvironmentSnapshot
                $oidcGuardReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcGuardReadinessFailure
                Assert-OidcRegression ($oidcGuardReadinessFailure.Message -match '^GitHub OIDC refresh requires|^Azure CLI GitHub OIDC renewal failed\.' -and
                    $oidcRegression.Events.Count -eq 0 -and $oidcRegression.NativeCalls.Count -eq 0 -and
                    $oidcRegression.HttpCalls.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'configuration guards fail closed before any authentication, application work or request'
                Assert-OidcEnvironment $oidcGuardReadinessEnvironment
            }
        }

        foreach ($oidcReadinessForcedPhase in @('HTTP', 'login', 'selection', 'second expiry')) {
            Invoke-OidcCase "Real readiness terminates after one forced renewal fails at $oidcReadinessForcedPhase" {
                $oidcReadinessValues = New-OidcHealthValues
                Add-OidcRenewal
                $oidcReadinessExpiredJwt = New-OidcFixtureJwt
                $oidcReadinessExpiredError = 'AADSTS700024: StaticAssertionExpired; client_assertion=' +
                    $oidcRegression.ResponseCanary + "`nBearer " + $oidcRegression.RequestBearer + "`n" + $oidcReadinessExpiredJwt
                Add-OidcHealthRead $oidcReadinessValues -Stderr $oidcReadinessExpiredError -ExitCode 1
                switch ($oidcReadinessForcedPhase) {
                    'HTTP' { Add-OidcRenewal -HttpMode throw; $oidcForcedExpectedEvents = 'oidc|login|select|work|oidc' }
                    'login' { Add-OidcRenewal -LoginExit 7; $oidcForcedExpectedEvents = 'oidc|login|select|work|oidc|login' }
                    'selection' { Add-OidcRenewal -SelectExit 8; $oidcForcedExpectedEvents = 'oidc|login|select|work|oidc|login|select' }
                    'second expiry' {
                        Add-OidcRenewal
                        Add-OidcHealthRead $oidcReadinessValues -Stderr $oidcReadinessExpiredError -ExitCode 1
                        $oidcForcedExpectedEvents = 'oidc|login|select|work|oidc|login|select|work'
                    }
                }
                $oidcForcedReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcForcedReadinessFailure
                $oidcExpectedReadinessWork = if ($oidcReadinessForcedPhase -ceq 'second expiry') { 2 } else { 1 }
                $oidcExpectedReadinessLogs = if ($oidcReadinessForcedPhase -ceq 'second expiry') { 1 } else { 0 }
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq $oidcForcedExpectedEvents -and
                    @($oidcRegression.NativeCalls | Where-Object Kind -CEQ work).Count -eq $oidcExpectedReadinessWork -and
                    @($oidcRegression.HttpCalls | Where-Object Kind -CEQ oidc).Count -eq 2) 'one failed backend read forces exactly one assertion fetch with no readiness replay'
                Assert-OidcRegression (@($oidcRegression.HttpCalls | Where-Object Kind -CEQ frontend).Count -eq 0 -and
                    $oidcRegression.Logs.Count -eq $oidcExpectedReadinessLogs) 'terminal expiry never reaches frontend health and only final native failure gets a masked diagnostic'
                foreach ($oidcReadinessRequest in $oidcRegression.HttpCalls) {
                    Assert-OidcRegression ($oidcReadinessRequest.HeaderReference.Count -eq 0) 'forced renewal clears every OIDC authorization header'
                }
            }
        }
        foreach ($oidcReadinessAuthStream in @('stdout', 'stderr')) {
            Invoke-OidcCase "Real readiness recognizes non-expiry native authentication in $oidcReadinessAuthStream without forced renewal" {
                $oidcReadinessValues = New-OidcHealthValues
                Add-OidcRenewal
                $oidcReadinessAuthJwt = New-OidcFixtureJwt
                $oidcReadinessAuthError = 'AADSTS700016: synthetic rejected identity; client_assertion=' +
                    $oidcRegression.ResponseCanary + "`nBearer " + $oidcRegression.RequestBearer + "`n" + $oidcReadinessAuthJwt
                $oidcReadinessAuthOutput = if ($oidcReadinessAuthStream -ceq 'stdout') { $oidcReadinessAuthError } else { '' }
                $oidcReadinessAuthStderr = if ($oidcReadinessAuthStream -ceq 'stderr') { $oidcReadinessAuthError } else { '' }
                Add-OidcHealthRead $oidcReadinessValues -Stdout $oidcReadinessAuthOutput -Stderr $oidcReadinessAuthStderr -ExitCode 3
                $oidcNativeReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcNativeReadinessFailure
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work' -and
                    $oidcRegression.Logs.Count -eq 1 -and $oidcRegression.HttpCalls.Count -eq 1) 'native final authentication is terminal without another fetch, frontend HTTP or readiness delay'
            }
        }

        foreach ($oidcReadinessWrapperDepth in @(0, 1, 2)) {
            Invoke-OidcCase "Real readiness finds authentication Data through $oidcReadinessWrapperDepth inner exception wrappers" {
                $oidcReadinessValues = New-OidcHealthValues
                Add-OidcRenewal
                Add-OidcHealthRead $oidcReadinessValues
                $oidcWrappedAuthentication = New-AzureCliAuthenticationException 'Synthetic terminal authentication failure.'
                for ($oidcReadinessWrapper = 0; $oidcReadinessWrapper -lt $oidcReadinessWrapperDepth; $oidcReadinessWrapper++) {
                    $oidcWrappedAuthentication = [InvalidOperationException]::new('Synthetic transport wrapper.', $oidcWrappedAuthentication)
                }
                Add-OidcFrontendHttp $oidcReadinessValues -Failure $oidcWrappedAuthentication
                $oidcWrappedReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcAuthenticationFailure $oidcWrappedReadinessFailure
                Assert-OidcRegression ([object]::ReferenceEquals($oidcWrappedReadinessFailure.Exception, $oidcWrappedAuthentication) -and
                    ($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work|frontend' -and
                    $oidcRegression.Logs.Count -eq 0) 'readiness preserves the original wrapper and does not continue to the frontend CLI read'
                if ($oidcReadinessWrapperDepth -gt 0) {
                    Assert-OidcRegression (-not $oidcWrappedReadinessFailure.Exception.Data.Contains('AzureCliAuthenticationFailed')) 'an unmarked outer exception requires traversing InnerException rather than matching public text'
                }
            }
        }

        foreach ($oidcReadinessHealthyMode in @('healthy', 'expired backend recovers')) {
            Invoke-OidcCase "Real readiness completes all revision and authentication challenge checks when $oidcReadinessHealthyMode" {
                $oidcReadinessValues = New-OidcHealthValues
                $oidcHealthyReadinessEnvironment = Get-OidcEnvironmentSnapshot
                Add-OidcRenewal
                if ($oidcReadinessHealthyMode -ceq 'expired backend recovers') {
                    Add-OidcHealthRead $oidcReadinessValues -Stderr 'AADSTS700024: StaticAssertionExpired' -ExitCode 1
                    Add-OidcRenewal
                }
                Add-OidcHealthRead $oidcReadinessValues
                Add-OidcFrontendHttp $oidcReadinessValues
                Add-OidcHealthRead $oidcReadinessValues -Application frontend
                Add-OidcFrontendChallenges $oidcReadinessValues
                Assert-DeployedApplications -Values $oidcReadinessValues
                $oidcHealthyExpectedEvents = 'oidc|login|select|work|frontend|work' + ('|frontend' * 11)
                if ($oidcReadinessHealthyMode -ceq 'expired backend recovers') {
                    $oidcHealthyExpectedEvents = 'oidc|login|select|work|' + $oidcHealthyExpectedEvents
                    Assert-OidcRegression ($oidcRegression.PendingJwt -cne $oidcRegression.JwtFixtures[0]) 'successful backend replay obtains a fresh assertion even inside the cached refresh window'
                }
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq $oidcHealthyExpectedEvents -and
                    $oidcRegression.Delays.Count -eq 0 -and $oidcRegression.Logs.Count -eq 0) 'full healthy path and one successful auth replay never enter readiness backoff'
                Assert-OidcRegression ($oidcRegression.Displays.Count -eq 3 -and
                    $oidcRegression.Displays[0] -ceq 'Deployment readiness passed. Authenticated functional acceptance pending; no model request was made.' -and
                    $oidcRegression.Displays[1] -ceq ('Frontend URL: ' + $oidcReadinessValues.FRONTEND_URL) -and
                    $oidcRegression.Displays[2] -ceq ('Foundry project: ' + $oidcReadinessValues.AZURE_AI_PROJECT_ENDPOINT) -and
                    ($oidcRegression.Displays -join '|') -notmatch 'AzureCliAuthenticationFailed|AuthenticationFailed') 'success prints only the existing safe readiness status, never an internal authentication marker'
                Assert-OidcEnvironment $oidcHealthyReadinessEnvironment
            }
        }
        foreach ($oidcOrdinaryReadiness in @('backend revision', 'frontend revision', 'health status', 'challenge status')) {
            Invoke-OidcCase "Real readiness retains bounded delay for ordinary $oidcOrdinaryReadiness mismatch" {
                $oidcReadinessValues = New-OidcHealthValues
                Add-OidcRenewal
                Add-OidcHealthRead $oidcReadinessValues -NotReady:($oidcOrdinaryReadiness -ceq 'backend revision')
                $oidcOrdinaryHealthStatus = if ($oidcOrdinaryReadiness -ceq 'health status') { 503 } else { 200 }
                Add-OidcFrontendHttp $oidcReadinessValues -StatusCode $oidcOrdinaryHealthStatus
                Add-OidcHealthRead $oidcReadinessValues -Application frontend -NotReady:($oidcOrdinaryReadiness -ceq 'frontend revision')
                if ($oidcOrdinaryReadiness -ceq 'challenge status') {
                    Add-OidcFrontendHttp $oidcReadinessValues -Path '/' -StatusCode 200
                    foreach ($oidcRemainingChallenge in @('/api', '/api/analysis/jobs', '/api/categories', '/api/chat',
                        '/api/service-search', '/api/service-search/chat',
                        '/api/documents/verification/content', '/assets/verification.js', '/pdfjs/verification.mjs', '/health/')) {
                        Add-OidcFrontendHttp $oidcReadinessValues -Path $oidcRemainingChallenge -StatusCode 401 -Content ''
                    }
                }
                $oidcOrdinaryReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcReadinessDelay $oidcOrdinaryReadinessFailure
                $oidcOrdinaryExpectedEvents = 'oidc|login|select|work|frontend|work'
                if ($oidcOrdinaryReadiness -ceq 'challenge status') { $oidcOrdinaryExpectedEvents += ('|frontend' * 11) }
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq ($oidcOrdinaryExpectedEvents + '|delay:10') -and
                    $oidcRegression.Logs.Count -eq 0) 'normal revision, health and challenge mismatches do not become terminal authentication'
            }
        }
        foreach ($oidcReadinessNonAuthPosition in @('backend', 'frontend', 'backend JSON')) {
            Invoke-OidcCase "Real readiness keeps bounded delay for non-auth $oidcReadinessNonAuthPosition CLI failure" {
                $oidcReadinessValues = New-OidcHealthValues
                Add-OidcRenewal
                if ($oidcReadinessNonAuthPosition -ceq 'frontend') {
                    Add-OidcHealthRead $oidcReadinessValues
                    Add-OidcFrontendHttp $oidcReadinessValues
                }
                $oidcFailedHealthApplication = if ($oidcReadinessNonAuthPosition -ceq 'frontend') { 'frontend' } else { 'backend' }
                if ($oidcReadinessNonAuthPosition -ceq 'backend JSON') {
                    Add-OidcHealthRead $oidcReadinessValues -Stdout ('invalid-json-' + $oidcRegression.ResponseCanary)
                }
                else {
                    Add-OidcHealthRead $oidcReadinessValues -Application $oidcFailedHealthApplication -ExitCode 5 -Stderr 'synthetic control-plane HTTP 503'
                }
                $oidcNonAuthReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
                Assert-OidcReadinessDelay $oidcNonAuthReadinessFailure -CaughtFailure $true
                $oidcNonAuthExpectedEvents = if ($oidcReadinessNonAuthPosition -ceq 'frontend') {
                    'oidc|login|select|work|frontend|work|delay:10'
                } else { 'oidc|login|select|work|delay:10' }
                $oidcNonAuthExpectedLogs = if ($oidcReadinessNonAuthPosition -ceq 'backend JSON') { 0 } else { 1 }
                Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq $oidcNonAuthExpectedEvents -and
                    $oidcRegression.Logs.Count -eq $oidcNonAuthExpectedLogs) 'non-auth CLI status and JSON errors retain readiness policy without a forced login or native replay'
            }
        }
        Invoke-OidcCase 'Real readiness ignores authentication-like HTTP error text unless exception Data is flagged' {
            $oidcReadinessValues = New-OidcHealthValues
            Add-OidcRenewal
            Add-OidcHealthRead $oidcReadinessValues
            $oidcUnmarkedHttpFailure = [InvalidOperationException]::new(
                'AADSTS700024 AuthenticationFailed AzureCliAuthenticationFailed HTTP 503 ' +
                $oidcRegression.ResponseCanary + $oidcRegression.RequestBearer)
            Add-OidcFrontendHttp $oidcReadinessValues -Failure $oidcUnmarkedHttpFailure
            $oidcUnmarkedReadinessFailure = Get-OidcHealthFailure $oidcReadinessValues
            Assert-OidcReadinessDelay $oidcUnmarkedReadinessFailure -CaughtFailure $true
            Assert-OidcRegression (($oidcRegression.Events -join '|') -ceq 'oidc|login|select|work|frontend|delay:10' -and
                $oidcRegression.Logs.Count -eq 0 -and $oidcRegression.HttpCalls.Count -eq 2) 'unflagged frontend HTTP failure remains readiness, with private response details suppressed'
        }
    }
    finally {
        foreach ($oidcRestoreName in $oidcRegression.Names) {
            if ($oidcSavedEnvironment[$oidcRestoreName].Present) {
                [Environment]::SetEnvironmentVariable($oidcRestoreName, $oidcSavedEnvironment[$oidcRestoreName].Value, 'Process')
            }
            else { Remove-Item -LiteralPath "Env:$oidcRestoreName" -ErrorAction SilentlyContinue }
        }
        if ($oidcSavedExit.Present) { $global:LASTEXITCODE = $oidcSavedExit.Value }
        else { Remove-Variable LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
        if ($oidcSavedCache.Present) { $script:AzureCliOidcRenewal = $oidcSavedCache.Value }
        else { Remove-Variable AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue }
        Assert-OidcEnvironment $oidcSavedEnvironment
        $oidcRestoredExit = Get-Variable LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
        Assert-OidcRegression (($null -ne $oidcRestoredExit) -eq $oidcSavedExit.Present) 'global exit-code presence is restored in finally'
        if ($oidcSavedExit.Present) {
            Assert-OidcRegression ($oidcRestoredExit.Value -eq $oidcSavedExit.Value) 'global exit-code value is restored from a snapshot, not a live PSVariable'
        }
    }
    Microsoft.PowerShell.Utility\Write-Host ("OIDC strict offline regressions: {0} cases; {1} assertions; {2} failures. No external processes, HTTP, waits or file writes." -f
        $oidcRegression.Cases, $oidcRegression.Assertions, $oidcRegression.Failures.Count)
    if ($oidcRegression.Failures.Count) {
        throw ("OIDC offline failures ({0}): {1}" -f $oidcRegression.Failures.Count, ($oidcRegression.Failures -join '; '))
    }
}