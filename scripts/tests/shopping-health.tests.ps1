#requires -Version 7.0
# Standalone and invoked by offline.tests.ps1. All process, HTTP, secret and delay
# boundaries are mocked; only synthetic container/configuration data is inspected.
& {
    . (Join-Path $PSScriptRoot '../common.ps1')
    . (Join-Path $PSScriptRoot '../health-checks.ps1')
    $shoppingHealthTest = @{
        Cases = 0; Assertions = 0
        Reads = [Collections.Generic.List[string]]::new()
        Requests = [Collections.Generic.List[string]]::new()
        Messages = [Collections.Generic.List[string]]::new()
        Violations = [Collections.Generic.List[string]]::new()
        Delays = [Collections.Generic.List[int]]::new()
        ProtectedPaths = @('/', '/api', '/api/analysis/jobs', '/api/categories', '/api/chat', '/api/service-search', '/api/service-search/chat',
            '/api/documents/verification/content', '/assets/verification.js', '/pdfjs/verification.mjs', '/health/')
        Canary = 'SYNTHETIC-PRIVATE-HEALTH-VALUE'
    }
    function Assert-ShoppingHealth {
        param([bool]$Condition, [string]$Label)
        $shoppingHealthTest.Assertions++
        if (-not $Condition) { throw "Shopping health assertion failed: $Label" }
    }
    function Deny-ShoppingHealthBoundary {
        param([string]$Label)
        $shoppingHealthTest.Violations.Add($Label)
        throw "Forbidden shopping health boundary: $Label"
    }
    function Assert-ShoppingHealthBoundary {
        param([bool]$Condition, [string]$Label)
        if (-not $Condition) { Deny-ShoppingHealthBoundary $Label }
    }
    function Invoke-Native { Deny-ShoppingHealthBoundary 'no external processes' }
    function Invoke-Azd { Deny-ShoppingHealthBoundary 'no azd operation' }
    function Invoke-RestMethod { Deny-ShoppingHealthBoundary 'no model or other REST request' }
    function Get-FrontendBasicAuthSecret { Deny-ShoppingHealthBoundary 'no password/hash retrieval' }
    function Start-Process { Deny-ShoppingHealthBoundary 'no process launch' }
    function Start-Sleep { Deny-ShoppingHealthBoundary 'no real delay' }
    function Write-Host {
        param([object[]]$Object)
        $shoppingHealthTest.Messages.Add(($Object -join ' '))
    }
    function Wait-BoundedDelay {
        param([int]$Seconds)
        $shoppingHealthTest.Delays.Add($Seconds)
        throw 'Stop synthetic shopping readiness retry.'
    }
    function Invoke-AzJson {
        param([string[]]$Arguments, [string]$Operation)
        $shoppingHealthTest.Reads.Add(($Arguments -join '|'))
        $shoppingHealthApplication = if ($shoppingHealthTest.Reads.Count -eq 1) { 'backend' } else { 'frontend' }
        $shoppingHealthExpectedArguments = @('containerapp', 'show', '--name', "synthetic-$shoppingHealthApplication",
            '--resource-group', 'synthetic-group', '--subscription', '11111111-2222-3333-4444-555555555555',
            '--query', '{state:properties.provisioningState,ready:properties.latestReadyRevisionName,latest:properties.latestRevisionName,containers:properties.template.containers}')
        Assert-ShoppingHealthBoundary ($shoppingHealthTest.Reads.Count -le 2 -and
            ($Arguments -join '|') -ceq ($shoppingHealthExpectedArguments -join '|')) 'only two scoped, projected containerapp show reads; no secrets, identities, models or ingress query'
        if ($shoppingHealthTest.FailRead -ceq $shoppingHealthApplication) { throw $shoppingHealthTest.ReadException }
        return $shoppingHealthTest[$shoppingHealthApplication]
    }
    function Invoke-WebRequest {
        [CmdletBinding()]
        param([string]$Uri, [int]$TimeoutSec, [int]$MaximumRedirection, [switch]$SkipHttpErrorCheck)
        $shoppingHealthTest.Requests.Add($Uri)
        Assert-ShoppingHealthBoundary ($TimeoutSec -eq 30 -and $MaximumRedirection -eq 0 -and
            $PSBoundParameters.ContainsKey('Verbose') -and -not $PSBoundParameters.Verbose -and
            $PSBoundParameters.ContainsKey('Debug') -and -not $PSBoundParameters.Debug) 'bounded anonymous HTTP with redirects and verbose/debug disabled'
        $shoppingHealthExpectedPath = if ($shoppingHealthTest.Requests.Count -eq 1) { '/health' }
            elseif ($shoppingHealthTest.Requests.Count -le ($shoppingHealthTest.ProtectedPaths.Count + 1)) { $shoppingHealthTest.ProtectedPaths[$shoppingHealthTest.Requests.Count - 2] }
            else { Deny-ShoppingHealthBoundary 'no extra HTTP request' }
        Assert-ShoppingHealthBoundary ($Uri -ceq ('https://synthetic-frontend.azurecontainerapps.io' + $shoppingHealthExpectedPath) -and
            $SkipHttpErrorCheck.IsPresent -eq ($shoppingHealthExpectedPath -cne '/health')) 'only frontend health and exact protected paths; no backend or /api/ready request'
        if ($shoppingHealthExpectedPath -ceq '/health') {
            return @{ StatusCode = $shoppingHealthTest.HealthStatus; Content = $shoppingHealthTest.HealthContent; Headers = @{} }
        }
        $shoppingHealthStatus = if ($shoppingHealthExpectedPath -ceq $shoppingHealthTest.UnprotectedPath) { $shoppingHealthTest.ChallengeStatus } else { 401 }
        return @{ StatusCode = $shoppingHealthStatus; Headers = @{ 'WWW-Authenticate' = $shoppingHealthTest.ChallengeHeader } }
    }
    function Reset-ShoppingHealth {
        $shoppingHealthTest.Cases++
        foreach ($shoppingHealthList in @('Reads', 'Requests', 'Messages', 'Violations', 'Delays')) { $shoppingHealthTest[$shoppingHealthList].Clear() }
        $shoppingHealthTest.Values = @{
            FRONTEND_URL = 'https://synthetic-frontend.azurecontainerapps.io'
            AZURE_AI_PROJECT_ENDPOINT = 'https://synthetic-foundry.services.ai.azure.com/api/projects/synthetic-project'
            CHAT_MODEL_DEPLOYMENT_NAME = 'chat-model.v1_0'
            AZURE_SUBSCRIPTION_ID = '11111111-2222-3333-4444-555555555555'
            AZURE_RESOURCE_GROUP = 'synthetic-group'
            BACKEND_APP_NAME = 'synthetic-backend'; FRONTEND_APP_NAME = 'synthetic-frontend'
            # Operator/principal identifiers are deliberately different from the backend MI client ID.
            AZURE_CLIENT_ID = '99999999-2222-3333-4444-555555555555'
            AZURE_PRINCIPAL_ID = '88888888-2222-3333-4444-555555555555'
        }
        $shoppingHealthTest.Backend = @{
            state = 'Succeeded'; ready = 'backend--001'; latest = 'backend--001'
            containers = @(@{
                image = 'synthetic.azurecr.io/backend:published'
                probes = @(
                    @{ type = 'Startup'; httpGet = @{ path = '/health'; port = 8000 } },
                    @{ type = 'Readiness'; httpGet = @{ path = '/ready'; port = 8000 } },
                    @{ type = 'Liveness'; httpGet = @{ path = '/health'; port = 8000 } })
                env = @(
                    @{ name = 'AZURE_AI_PROJECT_ENDPOINT'; value = $shoppingHealthTest.Values.AZURE_AI_PROJECT_ENDPOINT },
                    @{ name = 'CHAT_MODEL_DEPLOYMENT_NAME'; value = $shoppingHealthTest.Values.CHAT_MODEL_DEPLOYMENT_NAME },
                    @{ name = 'AZURE_CLIENT_ID'; value = '12345678-ABCD-4321-ABCD-1234567890AB' },
                    @{ name = 'ANALYSIS_DATA_DIR'; value = '/app/data' },
                    @{ name = 'ANALYSIS_DB_PATH'; value = '/app/data/sales.db' },
                    @{ name = 'ANALYSIS_WORK_DIR'; value = '/app/data/analysis-jobs' })
            })
        }
        $shoppingHealthTest.Frontend = @{
            state = 'Succeeded'; ready = 'frontend--001'; latest = 'frontend--001'
            containers = @(@{ image = 'synthetic.azurecr.io/frontend:published'
                env = @(@{ name = 'FRONTEND_BASIC_AUTH_SECRET'; secretRef = 'frontend-basic-auth' }) })
        }
        $shoppingHealthTest.HealthStatus = 200; $shoppingHealthTest.HealthContent = "ok`n"
        $shoppingHealthTest.UnprotectedPath = ''; $shoppingHealthTest.ChallengeStatus = 200
        $shoppingHealthTest.ChallengeHeader = 'Basic realm="Knowledge Assistant"'
        $shoppingHealthTest.FailRead = ''; $shoppingHealthTest.ReadException = $null
    }
    function Assert-ShoppingHealthPrivate {
        param([string]$Failure = '')
        Assert-ShoppingHealth ($shoppingHealthTest.Violations.Count -eq 0) 'no swallowed forbidden boundary'
        Assert-ShoppingHealth (-not ($Failure + ($shoppingHealthTest.Messages -join '|')).Contains($shoppingHealthTest.Canary)) 'unknown/unsafe values are never echoed'
    }
    function Assert-ShoppingHealthPass {
        Assert-DeployedApplications $shoppingHealthTest.Values
        Assert-ShoppingHealth ($shoppingHealthTest.Reads.Count -eq 2 -and $shoppingHealthTest.Requests.Count -eq ($shoppingHealthTest.ProtectedPaths.Count + 1) -and
            $shoppingHealthTest.Delays.Count -eq 0) 'readiness succeeds with only two control-plane reads, health and the exact protected frontend paths'
        Assert-ShoppingHealth (($shoppingHealthTest.Messages -join '|') -ceq (
            'Deployment readiness passed. Authenticated functional acceptance pending; no model request was made.|' +
            'Frontend URL: https://synthetic-frontend.azurecontainerapps.io|Foundry project: ' + $shoppingHealthTest.Values.AZURE_AI_PROJECT_ENDPOINT)) 'success prints only readiness, frontend and safe Foundry project; no inference/MI/Language/Search claim'
        Assert-ShoppingHealthPrivate
    }
    function Get-ShoppingHealthFailure {
        $shoppingHealthFailure = ''
        try { Assert-DeployedApplications $shoppingHealthTest.Values } catch { $shoppingHealthFailure = $_.Exception.Message }
        Assert-ShoppingHealth (-not [string]::IsNullOrWhiteSpace($shoppingHealthFailure)) 'unsafe or unhealthy deployment fails closed'
        Assert-ShoppingHealthPrivate $shoppingHealthFailure
        return $shoppingHealthFailure
    }
    function Assert-ShoppingHealthRetry {
        $shoppingHealthFailure = Get-ShoppingHealthFailure
        Assert-ShoppingHealth ($shoppingHealthFailure -ceq 'Stop synthetic shopping readiness retry.' -and
            ($shoppingHealthTest.Delays -join '|') -ceq '10') 'ordinary readiness failure uses only a mocked bounded delay'
        Assert-ShoppingHealth (@($shoppingHealthTest.Messages | Where-Object { $_ -like '*passed*' -or $_ -like 'Foundry project:*' }).Count -eq 0) 'failed readiness never prints success or settings'
    }

    Reset-ShoppingHealth
    Assert-ShoppingHealthPass
    Reset-ShoppingHealth
    # Retained, unused PDF settings must not be validated or printed, including on success.
    foreach ($shoppingHealthUnusedName in @('AZURE_LANGUAGE_ENDPOINT', 'AZURE_SEARCH_ENDPOINT', 'BACKEND_URL', 'UNRECOGNIZED_ENV')) {
        $shoppingHealthTest.Values[$shoppingHealthUnusedName] = $shoppingHealthTest.Canary
        $shoppingHealthTest.Backend.containers[0].env += @{ name = $shoppingHealthUnusedName; value = $shoppingHealthTest.Canary }
    }
    Assert-ShoppingHealthPass
    Reset-ShoppingHealth
    $shoppingHealthTest.Backend.containers[0].probes = @($shoppingHealthTest.Backend.containers[0].probes | Where-Object { $_.type -cne 'Startup' })
    Assert-ShoppingHealthPass
    Reset-ShoppingHealth
    $shoppingHealthTest.Values.AZURE_AI_PROJECT_ENDPOINT = 'https://synthetic-foundry.services.ai.azure.com:443/api/projects/Project_1.v2'
    $shoppingHealthTest.Backend.containers[0].env[0].value = $shoppingHealthTest.Values.AZURE_AI_PROJECT_ENDPOINT
    Assert-ShoppingHealthPass
    Reset-ShoppingHealth
    $shoppingHealthTest.Values.CHAT_MODEL_DEPLOYMENT_NAME = 'a' * 128
    $shoppingHealthTest.Backend.containers[0].env[1].value = $shoppingHealthTest.Values.CHAT_MODEL_DEPLOYMENT_NAME
    Assert-ShoppingHealthPass

    $shoppingHealthProjectRoot = 'https://synthetic-foundry.services.ai.azure.com'
    foreach ($shoppingHealthInvalidProject in @($null, '', ' ',
        'http://synthetic-foundry.services.ai.azure.com/api/projects/synthetic-project',
        $shoppingHealthProjectRoot, "$shoppingHealthProjectRoot/", "$shoppingHealthProjectRoot/api/projects/",
        "$shoppingHealthProjectRoot/api/projects/synthetic-project/", "$shoppingHealthProjectRoot/api/projects/a/extra",
        "$shoppingHealthProjectRoot/API/projects/a", "$shoppingHealthProjectRoot/api/projects/../a",
        "$shoppingHealthProjectRoot/api/projects/.", "$shoppingHealthProjectRoot/api/projects/..",
        "$shoppingHealthProjectRoot/api/projects/a%2fb", "$shoppingHealthProjectRoot/api/projects/%61",
        "$shoppingHealthProjectRoot/api/projects/a?token=SYNTHETIC-PRIVATE-HEALTH-VALUE",
        "$shoppingHealthProjectRoot/api/projects/a#SYNTHETIC-PRIVATE-HEALTH-VALUE",
        'https://user:SYNTHETIC-PRIVATE-HEALTH-VALUE@synthetic-foundry.services.ai.azure.com/api/projects/a',
        'https://synthetic-foundry.services.ai.azure.com:444/api/projects/a',
        'https://synthetic-foundry.services.ai.azure.com.attacker.invalid/api/projects/a',
        'https://foreign.invalid/api/projects/a', 'https://synthetic-foundry.cognitiveservices.azure.com/api/projects/a',
        'https://synthetic-foundry.openai.azure.com/api/projects/a',
        'https://nested.synthetic-foundry.services.ai.azure.com/api/projects/a',
        'https://-invalid.services.ai.azure.com/api/projects/a', 'https://invalid-.services.ai.azure.com/api/projects/a',
        "https://$('a' * 64).services.ai.azure.com/api/projects/a",
        " $shoppingHealthProjectRoot/api/projects/a", "$shoppingHealthProjectRoot/api/projects/a`n",
        "$shoppingHealthProjectRoot\api\projects\a", "$shoppingHealthProjectRoot/api/projects/a b",
        "$shoppingHealthProjectRoot/api/projects/日本語", "$shoppingHealthProjectRoot/api/projects/$('a' * 65)")) {
        Reset-ShoppingHealth
        if ($null -eq $shoppingHealthInvalidProject) { $shoppingHealthTest.Values.Remove('AZURE_AI_PROJECT_ENDPOINT') }
        else { $shoppingHealthTest.Values.AZURE_AI_PROJECT_ENDPOINT = $shoppingHealthInvalidProject }
        $shoppingHealthFailure = Get-ShoppingHealthFailure
        Assert-ShoppingHealth ($shoppingHealthFailure -match '^(Missing azd output/setting AZURE_AI_PROJECT_ENDPOINT\.|Invalid HTTPS endpoint for AZURE_AI_PROJECT_ENDPOINT\.)') 'invalid Foundry project produces only a static setting-name diagnostic'
        Assert-ShoppingHealth ($shoppingHealthTest.Reads.Count -eq 0 -and $shoppingHealthTest.Requests.Count -eq 0 -and
            $shoppingHealthTest.Delays.Count -eq 0) 'unsafe project fails before Azure/HTTP/backoff'
    }
    foreach ($shoppingHealthInvalidModel in @($null, '', ' ', 'a/b', 'a?token=SYNTHETIC-PRIVATE-HEALTH-VALUE',
        '-chat', '.chat', '_chat', "chat`n", 'chat model', '日本語', ('a' * 129))) {
        Reset-ShoppingHealth
        if ($null -eq $shoppingHealthInvalidModel) { $shoppingHealthTest.Values.Remove('CHAT_MODEL_DEPLOYMENT_NAME') }
        else { $shoppingHealthTest.Values.CHAT_MODEL_DEPLOYMENT_NAME = $shoppingHealthInvalidModel }
        $shoppingHealthFailure = Get-ShoppingHealthFailure
        Assert-ShoppingHealth ($shoppingHealthFailure -match '^(Missing azd output/setting CHAT_MODEL_DEPLOYMENT_NAME\.|Invalid deployment name for CHAT_MODEL_DEPLOYMENT_NAME\.)') 'invalid deployment name produces only a static setting-name diagnostic'
        Assert-ShoppingHealth ($shoppingHealthTest.Reads.Count -eq 0 -and $shoppingHealthTest.Requests.Count -eq 0 -and
            $shoppingHealthTest.Delays.Count -eq 0) 'missing or unsafe model fails before Azure/HTTP/backoff'
    }

    foreach ($shoppingHealthEnvName in @('AZURE_AI_PROJECT_ENDPOINT', 'CHAT_MODEL_DEPLOYMENT_NAME', 'AZURE_CLIENT_ID', 'ANALYSIS_DATA_DIR', 'ANALYSIS_DB_PATH', 'ANALYSIS_WORK_DIR')) {
        foreach ($shoppingHealthEnvFault in @('missing', 'empty', 'blank', 'foreign', 'duplicate', 'secret', 'value and secret', 'wrong case', 'case duplicate')) {
            Reset-ShoppingHealth
            $shoppingHealthOriginalEnv = @($shoppingHealthTest.Backend.containers[0].env | Where-Object { $_.name -ceq $shoppingHealthEnvName })[0]
            $shoppingHealthReplacement = $shoppingHealthOriginalEnv.Clone()
            switch ($shoppingHealthEnvFault) {
                'missing' { $shoppingHealthReplacement = $null }
                'empty' { $shoppingHealthReplacement.value = '' }
                'blank' { $shoppingHealthReplacement.value = ' ' }
                'foreign' { $shoppingHealthReplacement.value = $shoppingHealthTest.Canary }
                'duplicate' { }
                'secret' { $shoppingHealthReplacement.Remove('value'); $shoppingHealthReplacement.secretRef = $shoppingHealthTest.Canary }
                'value and secret' { $shoppingHealthReplacement.secretRef = $shoppingHealthTest.Canary }
                'wrong case' { $shoppingHealthReplacement.name = $shoppingHealthEnvName.ToLowerInvariant() }
                'case duplicate' { $shoppingHealthReplacement.name = $shoppingHealthEnvName.ToLowerInvariant() }
            }
            $shoppingHealthTest.Backend.containers[0].env = @($shoppingHealthTest.Backend.containers[0].env | Where-Object { $_.name -cne $shoppingHealthEnvName })
            if ($shoppingHealthEnvFault -in @('duplicate', 'case duplicate')) { $shoppingHealthTest.Backend.containers[0].env += $shoppingHealthOriginalEnv }
            if ($null -ne $shoppingHealthReplacement) { $shoppingHealthTest.Backend.containers[0].env += $shoppingHealthReplacement }
            Assert-ShoppingHealthRetry
            Assert-ShoppingHealth ($shoppingHealthTest.Reads.Count -ge 1) 'backend environment is inspected, not inferred from local settings'
        }
    }
    foreach ($shoppingHealthForeignSetting in @(
        @{ Index = 0; Value = 'https://foreign.services.ai.azure.com/api/projects/synthetic-project' },
        @{ Index = 0; Value = 'https://synthetic-foundry.services.ai.azure.com/api/projects/foreign-project' },
        @{ Index = 0; Value = 'https://synthetic-foundry.services.ai.azure.com/api/projects/SYNTHETIC-project' },
        @{ Index = 1; Value = 'other-valid-deployment' },
        @{ Index = 1; Value = 'CHAT-model.v1_0' },
        @{ Index = 3; Value = '/app/other-data' },
        @{ Index = 3; Value = '/app/other/../data' },
        @{ Index = 4; Value = '/app/data/other.db' },
        @{ Index = 4; Value = '/app/data/sales.db?token=SYNTHETIC-PRIVATE-HEALTH-VALUE' },
        @{ Index = 5; Value = '/app/data/other-jobs' })) {
        Reset-ShoppingHealth
        $shoppingHealthTest.Backend.containers[0].env[$shoppingHealthForeignSetting.Index].value = $shoppingHealthForeignSetting.Value
        Assert-ShoppingHealthRetry
    }
    foreach ($shoppingHealthInvalidClient in @('00000000-0000-0000-0000-000000000000',
        '{12345678-abcd-4321-abcd-1234567890ab}', '12345678abcd4321abcd1234567890ab',
        "12345678-abcd-4321-abcd-1234567890ab`n", ' 12345678-abcd-4321-abcd-1234567890ab',
        '12345678-abcd-4321-abcd-1234567890ag', '/identities/backend', $null)) {
        Reset-ShoppingHealth
        $shoppingHealthTest.Backend.containers[0].env[2].value = $shoppingHealthInvalidClient
        Assert-ShoppingHealthRetry
    }

    foreach ($shoppingHealthProbeType in @('Readiness', 'Liveness', 'Startup')) {
        foreach ($shoppingHealthProbeFault in @('missing', 'wrong path', 'wrong port', 'duplicate')) {
            if ($shoppingHealthProbeType -ceq 'Startup' -and $shoppingHealthProbeFault -ceq 'missing') { continue }
            Reset-ShoppingHealth
            $shoppingHealthProbe = @($shoppingHealthTest.Backend.containers[0].probes | Where-Object { $_.type -ceq $shoppingHealthProbeType })[0]
            switch ($shoppingHealthProbeFault) {
                'missing' { $shoppingHealthTest.Backend.containers[0].probes = @($shoppingHealthTest.Backend.containers[0].probes | Where-Object { $_.type -cne $shoppingHealthProbeType }) }
                'wrong path' { $shoppingHealthProbe.httpGet.path = if ($shoppingHealthProbeType -ceq 'Readiness') { '/health' } else { '/ready' } }
                'wrong port' { $shoppingHealthProbe.httpGet.port = 80 }
                'duplicate' { $shoppingHealthTest.Backend.containers[0].probes += $shoppingHealthProbe }
            }
            Assert-ShoppingHealthRetry
        }
    }
    foreach ($shoppingHealthApplication in @('Backend', 'Frontend')) {
        foreach ($shoppingHealthRevisionFault in @('state', 'no ready', 'not latest', 'bootstrap', 'empty image', 'no container', 'duplicate container')) {
            Reset-ShoppingHealth
            switch ($shoppingHealthRevisionFault) {
                'state' { $shoppingHealthTest[$shoppingHealthApplication].state = 'Provisioning' }
                'no ready' { $shoppingHealthTest[$shoppingHealthApplication].ready = '' }
                'not latest' { $shoppingHealthTest[$shoppingHealthApplication].latest = 'application--failed' }
                'bootstrap' { $shoppingHealthTest[$shoppingHealthApplication].containers[0].image = 'mcr.microsoft.com/k8se/quickstart:latest' }
                'empty image' { $shoppingHealthTest[$shoppingHealthApplication].containers[0].image = '' }
                'no container' { $shoppingHealthTest[$shoppingHealthApplication].containers = @() }
                'duplicate container' { $shoppingHealthTest[$shoppingHealthApplication].containers += $shoppingHealthTest[$shoppingHealthApplication].containers[0] }
            }
            Assert-ShoppingHealthRetry
        }
    }
    Reset-ShoppingHealth
    $shoppingHealthTest.Backend.containers += @{ image = 'synthetic.azurecr.io/sidecar:published'; probes = @(); env = @() }
    Assert-ShoppingHealthRetry
    foreach ($shoppingHealthAuthFault in @('missing', 'wrong secret', 'plaintext', 'duplicate')) {
        Reset-ShoppingHealth
        switch ($shoppingHealthAuthFault) {
            'missing' { $shoppingHealthTest.Frontend.containers[0].env = @() }
            'wrong secret' { $shoppingHealthTest.Frontend.containers[0].env[0].secretRef = 'wrong-secret' }
            'plaintext' { $shoppingHealthTest.Frontend.containers[0].env[0].value = $shoppingHealthTest.Canary }
            'duplicate' { $shoppingHealthTest.Frontend.containers[0].env += $shoppingHealthTest.Frontend.containers[0].env[0] }
        }
        Assert-ShoppingHealthRetry
    }
    foreach ($shoppingHealthHealthFault in @('status', 'content')) {
        Reset-ShoppingHealth
        if ($shoppingHealthHealthFault -ceq 'status') { $shoppingHealthTest.HealthStatus = 503 }
        else { $shoppingHealthTest.HealthContent = 'not ok' }
        Assert-ShoppingHealthRetry
    }
    foreach ($shoppingHealthProtectedPath in $shoppingHealthTest.ProtectedPaths) {
        foreach ($shoppingHealthRejectedStatus in @(200, 302, 403)) {
            Reset-ShoppingHealth
            $shoppingHealthTest.UnprotectedPath = $shoppingHealthProtectedPath
            $shoppingHealthTest.ChallengeStatus = $shoppingHealthRejectedStatus
            Assert-ShoppingHealthRetry
        }
    }
    foreach ($shoppingHealthInvalidChallenge in @('', 'Bearer', 'Basic realm="other"')) {
        Reset-ShoppingHealth
        $shoppingHealthTest.ChallengeHeader = $shoppingHealthInvalidChallenge
        Assert-ShoppingHealthRetry
    }
    foreach ($shoppingHealthFailurePosition in @('backend', 'frontend')) {
        foreach ($shoppingHealthExceptionDepth in @(0, 1, 2)) {
            Reset-ShoppingHealth
            $shoppingHealthTest.FailRead = $shoppingHealthFailurePosition
            $shoppingHealthAuthException = [InvalidOperationException]::new('Synthetic terminal CLI authentication failure.')
            $shoppingHealthAuthException.Data['AzureCliAuthenticationFailed'] = $true
            for ($shoppingHealthDepth = 0; $shoppingHealthDepth -lt $shoppingHealthExceptionDepth; $shoppingHealthDepth++) {
                $shoppingHealthAuthException = [InvalidOperationException]::new('Synthetic wrapper.', $shoppingHealthAuthException)
            }
            $shoppingHealthTest.ReadException = $shoppingHealthAuthException
            $shoppingHealthFailure = Get-ShoppingHealthFailure
            Assert-ShoppingHealth ($shoppingHealthFailure -match '^Synthetic (terminal CLI authentication failure|wrapper)\.' -and
                $shoppingHealthTest.Delays.Count -eq 0 -and $shoppingHealthTest.Messages.Count -eq 0) 'flagged CLI authentication remains terminal through inner exceptions, never readiness backoff'
        }
    }
    Reset-ShoppingHealth
    $shoppingHealthTest.FailRead = 'backend'
    $shoppingHealthTest.ReadException = [InvalidOperationException]::new($shoppingHealthTest.Canary)
    Assert-ShoppingHealthRetry
    Assert-ShoppingHealth ($shoppingHealthTest.Messages.Count -eq 1 -and
        $shoppingHealthTest.Messages[0] -ceq 'Application not reachable/healthy yet; check ingress, DNS/proxy connectivity, image revisions and probes.') 'unmarked errors retain only generic retry guidance'

    Reset-ShoppingHealth
    $shoppingHealthTest.Frontend.containers[0].env += @{ name = 'FRONTEND_AUTH_MODE'; value = 'entra' }
    Assert-ShoppingHealthRetry

    # Entra mode: one extra configuration-only auth read; Microsoft sign-in replaces the Basic realm.
    $shoppingHealthAuthQuery = '{enabled:platform.enabled,action:globalValidation.unauthenticatedClientAction,excluded:globalValidation.excludedPaths,clientId:identityProviders.azureActiveDirectory.registration.clientId,secretName:identityProviders.azureActiveDirectory.registration.clientSecretSettingName}'
    function Invoke-AzJson {
        param([string[]]$Arguments, [string]$Operation)
        $shoppingHealthTest.Reads.Add(($Arguments -join '|'))
        if ($shoppingHealthTest.Reads.Count -le 2) {
            $shoppingHealthApplication = if ($shoppingHealthTest.Reads.Count -eq 1) { 'backend' } else { 'frontend' }
            Assert-ShoppingHealthBoundary (($Arguments[0..3] -join '|') -ceq "containerapp|show|--name|synthetic-$shoppingHealthApplication") 'Entra mode keeps the two scoped app reads'
            return $shoppingHealthTest[$shoppingHealthApplication]
        }
        Assert-ShoppingHealthBoundary ($shoppingHealthTest.Reads.Count -eq 3 -and ($Arguments -join '|') -ceq (@('containerapp', 'auth', 'show',
            '--name', 'synthetic-frontend', '--resource-group', 'synthetic-group', '--subscription', '11111111-2222-3333-4444-555555555555',
            '--query', $shoppingHealthAuthQuery) -join '|')) 'Entra mode adds one projected auth configuration read and never reads secret values'
        return $shoppingHealthTest.Auth
    }
    function Invoke-WebRequest {
        [CmdletBinding()]
        param([string]$Uri, [int]$TimeoutSec, [int]$MaximumRedirection, [switch]$SkipHttpErrorCheck, [string]$UserAgent)
        $shoppingHealthTest.Requests.Add($Uri)
        $shoppingHealthPath = $Uri.Substring('https://synthetic-frontend.azurecontainerapps.io'.Length)
        if ($shoppingHealthPath -ceq '/health') { return @{ StatusCode = 200; Content = "ok`n"; Headers = @{} } }
        Assert-ShoppingHealthBoundary ($UserAgent -ceq 'ds-app-readiness/1.0' -and $MaximumRedirection -eq 0 -and $SkipHttpErrorCheck.IsPresent -and
            $PSBoundParameters.ContainsKey('Verbose') -and -not $PSBoundParameters.Verbose) 'Entra protected-path probes use a non-browser agent so sign-in answers with 401, not a redirect'
        if ($shoppingHealthTest.EntraResponses.ContainsKey($shoppingHealthPath)) { return $shoppingHealthTest.EntraResponses[$shoppingHealthPath] }
        return @{ StatusCode = 401; Headers = @{ 'WWW-Authenticate' = 'Bearer realm="synthetic-frontend"' } }
    }
    function Reset-EntraShoppingHealth {
        Reset-ShoppingHealth
        $shoppingHealthTest.Values.FRONTEND_AUTH_MODE = 'entra'
        $shoppingHealthTest.Values.ENTRA_CLIENT_ID = 'c0000000-0000-0000-0000-000000000001'
        $shoppingHealthTest.Frontend.containers[0].env = @(@{ name = 'FRONTEND_AUTH_MODE'; value = 'entra' })
        $shoppingHealthTest.Auth = @{ enabled = $true; action = 'RedirectToLoginPage'; excluded = @('/health')
            clientId = 'c0000000-0000-0000-0000-000000000001'; secretName = 'microsoft-provider-authentication-secret' }
        $shoppingHealthTest.EntraResponses = @{}
    }
    function Assert-EntraShoppingHealthPass {
        Assert-DeployedApplications $shoppingHealthTest.Values
        Assert-ShoppingHealth ($shoppingHealthTest.Reads.Count -eq 3 -and $shoppingHealthTest.Requests.Count -eq ($shoppingHealthTest.ProtectedPaths.Count + 1) -and
            $shoppingHealthTest.Delays.Count -eq 0 -and $shoppingHealthTest.Messages[0] -like 'Deployment readiness passed.*') 'Entra readiness passes with anonymous health and every other path challenged'
        Assert-ShoppingHealthPrivate
    }
    Reset-EntraShoppingHealth
    Assert-EntraShoppingHealthPass
    Reset-EntraShoppingHealth
    $shoppingHealthTest.EntraResponses['/'] = @{ StatusCode = 302; Headers = @{ Location = 'https://login.microsoftonline.com/tenant/oauth2/v2.0/authorize' } }
    $shoppingHealthTest.EntraResponses['/api'] = @{ StatusCode = 302; Headers = @{ Location = '/.auth/login/aad?post_login_redirect_uri=/api' } }
    $shoppingHealthTest.EntraResponses['/api/chat'] = @{ StatusCode = 302; Headers = @{ Location = 'https://synthetic-frontend.azurecontainerapps.io/.auth/login/aad' } }
    $shoppingHealthTest.EntraResponses['/health/'] = @{ StatusCode = 401; Headers = @{} }
    Assert-EntraShoppingHealthPass
    foreach ($shoppingHealthEntraBreak in @(
        { $shoppingHealthTest.Auth.excluded = @() },
        { $shoppingHealthTest.Auth.excluded = @('/health', '/api') },
        { $shoppingHealthTest.Auth.enabled = $false },
        { $shoppingHealthTest.Auth.action = 'AllowAnonymous' },
        { $shoppingHealthTest.Auth.clientId = 'c0000000-0000-0000-0000-000000000002' },
        { $shoppingHealthTest.Auth.secretName = 'other-secret' },
        { $shoppingHealthTest.Frontend.containers[0].env += @{ name = 'FRONTEND_BASIC_AUTH_SECRET'; secretRef = 'frontend-basic-auth' } },
        { $shoppingHealthTest.Frontend.containers[0].env = @() },
        { $shoppingHealthTest.EntraResponses['/api/analysis/jobs'] = @{ StatusCode = 200; Headers = @{} } },
        { $shoppingHealthTest.EntraResponses['/'] = @{ StatusCode = 302; Headers = @{ Location = 'https://login.example.com/authorize' } } },
        { $shoppingHealthTest.EntraResponses['/'] = @{ StatusCode = 302; Headers = @{ Location = 'https://other.example.com/.auth/login/aad' } } }
    )) {
        Reset-EntraShoppingHealth
        & $shoppingHealthEntraBreak
        Assert-ShoppingHealthRetry
    }
    Reset-EntraShoppingHealth
    $shoppingHealthTest.Values.Remove('ENTRA_CLIENT_ID')
    Assert-ShoppingHealth ((Get-ShoppingHealthFailure) -match 'ENTRA_CLIENT_ID' -and $shoppingHealthTest.Reads.Count -eq 0) 'Entra mode requires its saved client ID before any read'
    Reset-EntraShoppingHealth
    $shoppingHealthTest.Values.FRONTEND_AUTH_MODE = 'saml'
    Assert-ShoppingHealth ((Get-ShoppingHealthFailure) -ceq 'FRONTEND_AUTH_MODE must be basic or entra.') 'unknown frontend auth modes fail closed'

    Microsoft.PowerShell.Utility\Write-Host ("Shopping health offline tests: {0} cases; {1} assertions; 0 failures. No external processes, HTTP, secrets or waits." -f
        $shoppingHealthTest.Cases, $shoppingHealthTest.Assertions)
}