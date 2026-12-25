#requires -Version 7.0
# Definitions only: dot-sourcing does not perform health requests.
function Assert-DeployedApplications {
    param([System.Collections.IDictionary]$Values)
    $frontend = Assert-HttpsEndpoint (Get-RequiredValue $Values 'FRONTEND_URL') 'FRONTEND_URL' '\.azurecontainerapps\.io$'
    $projectEndpoint = Get-RequiredValue $Values 'AZURE_AI_PROJECT_ENDPOINT'
    # Validate the original text as well as the URI: URI normalization must not hide
    # escaped separators, dot segments, credentials, query strings or a foreign DNS suffix.
    if ($projectEndpoint -cnotmatch '\Ahttps://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.services\.ai\.azure\.com(?::443)?/api/projects/[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z') {
        throw 'Invalid HTTPS endpoint for AZURE_AI_PROJECT_ENDPOINT. No request was sent.'
    }
    $null = Assert-HttpsEndpoint $projectEndpoint 'AZURE_AI_PROJECT_ENDPOINT' '\A[a-z0-9-]+\.services\.ai\.azure\.com\z'
    $modelDeployment = Get-RequiredValue $Values 'CHAT_MODEL_DEPLOYMENT_NAME'
    if ($modelDeployment -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') {
        throw 'Invalid deployment name for CHAT_MODEL_DEPLOYMENT_NAME. No request was sent.'
    }
    $requiredBackendEnvironment = @{
        AZURE_AI_PROJECT_ENDPOINT = $projectEndpoint
        CHAT_MODEL_DEPLOYMENT_NAME = $modelDeployment
        ANALYSIS_DATA_DIR = '/app/data'
        ANALYSIS_DB_PATH = '/app/data/sales.db'
        ANALYSIS_WORK_DIR = '/app/data/analysis-jobs'
    }
    $subscription = Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID'
    $group = Get-RequiredValue $Values 'AZURE_RESOURCE_GROUP'
    $backendName = Get-RequiredValue $Values 'BACKEND_APP_NAME'
    $frontendName = Get-RequiredValue $Values 'FRONTEND_APP_NAME'
    $entraMode = (Get-FrontendAuthMode $Values) -ceq 'entra'
    $entraClientId = if ($entraMode) { Get-RequiredValue $Values 'ENTRA_CLIENT_ID' } else { '' }
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(10)
    do {
        try {
            $backend = Invoke-AzJson @('containerapp', 'show', '--name', $backendName,
                '--resource-group', $group, '--subscription', $subscription,
                '--query', '{state:properties.provisioningState,ready:properties.latestReadyRevisionName,latest:properties.latestRevisionName,containers:properties.template.containers}') -Operation 'Read backend latest healthy revision/probe state'
            $backendReady = $backend.state -ceq 'Succeeded' -and $backend.ready -and $backend.ready -ceq $backend.latest
            # Inspect only the deployed container contract. No model, Language, Search,
            # Storage, password or managed-identity resource request belongs in readiness.
            $applicationContainers = @($backend.containers | Where-Object {
                $container = $_
                if ([string]::IsNullOrWhiteSpace([string]$container.image) -or
                    $container.image -match '^mcr\.microsoft\.com/(azuredocs|k8se)/') { return $false }
                foreach ($probeType in @('Readiness', 'Liveness', 'Startup')) {
                    $probes = @($container.probes | Where-Object { $_.type -ieq $probeType })
                    # Some platform responses omit Startup. If present it must match Bicep.
                    if ($probeType -ceq 'Startup' -and $probes.Count -eq 0) { continue }
                    $probePath = if ($probeType -ceq 'Readiness') { '/ready' } else { '/health' }
                    if ($probes.Count -ne 1 -or $probes[0].type -cne $probeType -or
                        $probes[0].httpGet.path -cne $probePath -or $probes[0].httpGet.port -ne 8000) { return $false }
                }
                foreach ($name in $requiredBackendEnvironment.Keys) {
                    $entries = @($container.env | Where-Object { $_.name -ieq $name })
                    if ($entries.Count -ne 1 -or $entries[0].name -cne $name -or
                        $entries[0]['secretRef'] -or $entries[0]['value'] -cne $requiredBackendEnvironment[$name]) { return $false }
                }
                $clientIds = @($container.env | Where-Object { $_.name -ieq 'AZURE_CLIENT_ID' })
                if ($clientIds.Count -ne 1 -or $clientIds[0].name -cne 'AZURE_CLIENT_ID' -or
                    $clientIds[0]['secretRef']) { return $false }
                # This is the backend user-assigned MI client ID, not an operator client
                # ID or the MI principal/object ID. Do not fetch identities or print it.
                $clientId = $clientIds[0]['value']
                $parsedClientId = [guid]::Empty
                return $clientId -is [string] -and
                    $clientId -cmatch '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z' -and
                    [guid]::TryParse($clientId, [ref]$parsedClientId) -and $parsedClientId -ne [guid]::Empty
            })
            $backendReady = $backendReady -and @($backend.containers).Count -eq 1 -and $applicationContainers.Count -eq 1
            $health = Invoke-WebRequest -Uri "$frontend/health" -TimeoutSec 30 -MaximumRedirection 0 -Verbose:$false -Debug:$false
            $app = Invoke-AzJson @('containerapp', 'show', '--name', $frontendName,
                '--resource-group', $group, '--subscription', $subscription,
                '--query', '{state:properties.provisioningState,ready:properties.latestReadyRevisionName,latest:properties.latestRevisionName,containers:properties.template.containers}') -Operation 'Read authenticated frontend revision/probe state'
            $frontendContainers = @($app.containers | Where-Object {
                $authEnv = @($_.env | Where-Object { $_.name -ieq 'FRONTEND_BASIC_AUTH_SECRET' })
                $modeEnv = @($_.env | Where-Object { $_.name -ieq 'FRONTEND_AUTH_MODE' })
                $authContract = if ($entraMode) {
                    $authEnv.Count -eq 0 -and $modeEnv.Count -eq 1 -and $modeEnv[0].name -ceq 'FRONTEND_AUTH_MODE' -and
                        $modeEnv[0]['value'] -ceq 'entra' -and -not $modeEnv[0]['secretRef']
                }
                else {
                    $modeEnv.Count -eq 0 -and $authEnv.Count -eq 1 -and $authEnv[0].name -ceq 'FRONTEND_BASIC_AUTH_SECRET' -and
                        $authEnv[0]['secretRef'] -ceq 'frontend-basic-auth' -and -not $authEnv[0]['value']
                }
                -not [string]::IsNullOrWhiteSpace([string]$_.image) -and
                    $_.image -notmatch '^mcr\.microsoft\.com/(azuredocs|k8se)/' -and $authContract
            })
            $frontendReady = $app.state -ceq 'Succeeded' -and $app.ready -and $app.ready -ceq $app.latest -and $frontendContainers.Count -eq 1
            if ($frontendReady -and $entraMode) {
                # Configuration only: never read the provider secret value here.
                $auth = Invoke-AzJson @('containerapp', 'auth', 'show', '--name', $frontendName,
                    '--resource-group', $group, '--subscription', $subscription,
                    '--query', '{enabled:platform.enabled,action:globalValidation.unauthenticatedClientAction,excluded:globalValidation.excludedPaths,clientId:identityProviders.azureActiveDirectory.registration.clientId,secretName:identityProviders.azureActiveDirectory.registration.clientSecretSettingName}') -Operation 'Read frontend Entra authentication settings'
                $frontendReady = $auth.enabled -eq $true -and $auth.action -ceq 'RedirectToLoginPage' -and
                    @($auth.excluded).Count -eq 1 -and @($auth.excluded)[0] -ceq '/health' -and
                    $auth.clientId -ceq $entraClientId -and $auth.secretName -ceq 'microsoft-provider-authentication-secret'
            }
            if ($backendReady -and $frontendReady -and $health.StatusCode -eq 200 -and ([string]$health.Content).Trim() -eq 'ok') {
                $protected = $true
                foreach ($path in @('/', '/api', '/api/analysis/jobs', '/api/categories', '/api/chat', '/api/service-search', '/api/service-search/chat', '/api/documents/verification/content', '/assets/verification.js', '/pdfjs/verification.mjs', '/health/')) {
                    $request = @{ Uri = $frontend + $path; TimeoutSec = 30; MaximumRedirection = 0; SkipHttpErrorCheck = $true; Verbose = $false; Debug = $false }
                    # A non-browser agent receives Entra's plain 401 rather than a sign-in redirect;
                    # PowerShell 7.7 throws on 302 responses when MaximumRedirection is 0.
                    if ($entraMode) { $request.UserAgent = 'ds-app-readiness/1.0' }
                    $response = Invoke-WebRequest @request
                    if ($entraMode) {
                        # Entra answers non-browser clients with 401 or a Microsoft sign-in redirect;
                        # Nginx answers 401 when a request bypasses it without a principal.
                        $location = [string]$response.Headers['Location']
                        $signInRedirect = $response.StatusCode -eq 302 -and (
                            $location -match '\Ahttps://login\.(microsoftonline\.com|windows\.net)/' -or
                            $location -match '\A/\.auth/login/aad' -or
                            $location.StartsWith("$frontend/.auth/login/aad", [StringComparison]::OrdinalIgnoreCase))
                        if ($response.StatusCode -ne 401 -and -not $signInRedirect) { $protected = $false }
                    }
                    elseif ($response.StatusCode -ne 401 -or $response.Headers['WWW-Authenticate'] -notmatch 'Basic realm="Knowledge Assistant"') { $protected = $false }
                }
                if ($protected) {
                    Write-Host 'Deployment readiness passed. Authenticated functional acceptance pending; no model request was made.'
                    Write-Host "Frontend URL: $frontend"
                    Write-Host "Foundry project: $projectEndpoint"
                    return
                }
            }
        }
        catch {
            # Authentication is terminal, not application warm-up/readiness. Preserve
            # the renewal failure instead of retrying it for another ten minutes.
            $cause = $_.Exception
            while ($null -ne $cause) {
                if ($cause.Data.Contains('AzureCliAuthenticationFailed')) { throw }
                $cause = $cause.InnerException
            }
            Write-Host 'Application not reachable/healthy yet; check ingress, DNS/proxy connectivity, image revisions and probes.'
        }
        Wait-BoundedDelay 10
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw 'Application readiness timed out. Check frontend ingress, authentication challenges and backend probes. /ready is NOT proxied by the frontend; no unsupported /api/ready check was attempted.'
}