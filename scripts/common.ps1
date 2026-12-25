#requires -Version 7.0
# Dot-sourcing this file defines helpers only. It does not authenticate or change Azure.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:RepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:SearchApiVersion = '2026-04-01'
$script:OwnershipTagName = 'pdf-rag-template'
$script:OwnershipTagValue = 'true'
$script:BlobUploaderValue = 'webapp-aspireragtemplate'
# argv: backend directory, data directory. Builds a throwaway SQLite snapshot exactly like backend startup.
$script:AnalysisDataValidationCode = 'import sys; sys.path.insert(0, sys.argv[1]); from src.analysis_data import validate; sys.exit(validate(sys.argv[2]))'
$script:AllowedSearchSkus = @('basic', 'standard', 'standard2', 'standard3', 'storage_optimized_l1', 'storage_optimized_l2')
$script:ConfigEnvironmentMap = [ordered]@{
    environmentName = 'AZURE_ENV_NAME'
    resourceGroupName = 'AZURE_RESOURCE_GROUP'
    subscriptionId = 'AZURE_SUBSCRIPTION_ID'
    location = 'AZURE_LOCATION'
    allowedFrontendIpCidr = 'ALLOWED_FRONTEND_IP_CIDR'
    searchSku = 'SEARCH_SKU'
    chatModelName = 'CHAT_MODEL_NAME'
    chatModelVersion = 'CHAT_MODEL_VERSION'
    chatModelDeploymentName = 'CHAT_MODEL_DEPLOYMENT_NAME'
    chatModelSku = 'CHAT_MODEL_SKU'
    chatModelCapacity = 'CHAT_MODEL_CAPACITY'
    embeddingModelName = 'EMBEDDING_MODEL_NAME'
    embeddingModelVersion = 'EMBEDDING_MODEL_VERSION'
    embeddingModelDeploymentName = 'EMBEDDING_MODEL_DEPLOYMENT_NAME'
    embeddingModelCapacity = 'EMBEDDING_MODEL_CAPACITY'
    embeddingDimensions = 'EMBEDDING_DIMENSIONS'
    containerMinReplicas = 'CONTAINER_MIN_REPLICAS'
    containerMaxReplicas = 'CONTAINER_MAX_REPLICAS'
    storageNetworkAccess = 'STORAGE_NETWORK_ACCESS'
}

function Assert-Command {
    param([Parameter(Mandatory)][string]$Name)
    $executable = if ($Name -eq 'npm' -and $env:OS -eq 'Windows_NT') { 'npm.cmd' } else { $Name }
    if (-not (Get-Command $executable -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' was not found. Install the documented prerequisite manually."
    }
}

function Protect-NativeDiagnostic {
    param([AllowEmptyString()][string]$Text, [string[]]$SensitiveValues = @())
    # Strip terminal escapes before masking; never persist an unredacted intermediate file.
    $masked = [regex]::Replace($Text, '\x1B\[[0-?]*[ -/]*[@-~]', '')
    $masked = [regex]::Replace($masked, '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]', '')
    $masked = $masked.Replace("`r`n", "`n").Replace("`r", "`n")
    $values = @($SensitiveValues) + @(
        Get-ChildItem Env: | Where-Object { $_.Name -match '(?i)secret|password|token|(?:api|account|access|shared|primary|secondary|private)[_-]?key|(?:^|_)key$|connection[_-]?string|sas' } |
            ForEach-Object { $_.Value }
    )
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($value in @($values | Where-Object { -not [string]::IsNullOrEmpty($_) -and $seen.Add($_) } | Sort-Object Length -Descending)) {
        $masked = $masked.Replace($value, '[REDACTED]')
        $masked = $masked.Replace([Uri]::EscapeDataString($value), '[REDACTED]')
        $jsonValue = ConvertTo-Json -InputObject ([string]$value) -Compress
        $masked = $masked.Replace($jsonValue.Substring(1, $jsonValue.Length - 2), '[REDACTED]')
    }
    $masked = [regex]::Replace($masked, '(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----', '[REDACTED PRIVATE KEY]')
    $masked = [regex]::Replace($masked, '(?im)\b(?:proxy-authorization|authorization|set-cookie|cookie)["'' ]*[:=][^\n]*', 'Sensitive header: [REDACTED]')
    $masked = [regex]::Replace($masked, '(?i)\b(Bearer|Basic)\s+[A-Za-z0-9_./+=-]+', '$1 [REDACTED]')
    $masked = [regex]::Replace($masked, '\beyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b', '[REDACTED JWT]')
    $masked = [regex]::Replace($masked, '(?i)(https?://)[^\s/"''<>@]+@', '$1[REDACTED]@')
    # Mask all URL query strings, not just a particular SAS parameter spelling/order.
    $masked = [regex]::Replace($masked, '(?i)(https?://[^\s?"''<>]+)\?[^\s"''<>]*', '$1?[REDACTED]')
    $secretName = '(?:key|[\w.-]*(?:password|secret|token|signature|(?:api|account|access|shared|primary|secondary|private)[_-]?key|connection[_-]?string|sas|sig|client[_-]?assertion)[\w.-]*)'
    $assignment = '(?i)(["'']?' + $secretName + '["'']?\s*[:=]\s*)("(?:\\.|[^"\\])*"|''(?:\\.|[^''\\])*''|[^\s,;}\]]+)'
    return [regex]::Replace($masked, $assignment, '$1[REDACTED]')
}

function Write-NativeLogFile {
    param([string]$Path, [string]$Text)
    # A separate boundary lets offline tests capture the masked text without disk writes.
    foreach ($directory in @((Join-Path $script:RepositoryRoot 'scripts'), (Split-Path -Parent $Path))) {
        $item = Get-Item -LiteralPath $directory -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) {
            $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
            $item = Get-Item -LiteralPath $directory -Force -ErrorAction Stop
        }
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Diagnostic log directories must be real directories, not links or files.'
        }
    }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
        $stream.Write($bytes, 0, $bytes.Length)
    }
    finally { $stream.Dispose() }
}

function New-NativeFailureDiagnostic {
    param([string]$Operation, [int]$ExitCode, [AllowEmptyString()][string]$Output, [string[]]$SensitiveValues = @())
    $masked = Protect-NativeDiagnostic -Text $Output -SensitiveValues $SensitiveValues
    $safeOperation = Protect-NativeDiagnostic -Text $Operation -SensitiveValues $SensitiveValues
    $slug = [regex]::Replace($safeOperation.ToLowerInvariant(), '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { $slug = 'native-operation' }
    $slug = $slug.Substring(0, [Math]::Min(80, $slug.Length))
    $timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ', [Globalization.CultureInfo]::InvariantCulture)
    $path = Join-Path $script:RepositoryRoot "scripts/logs/$slug-$timestamp.log"
    $logStatus = "Full masked log: $path"
    try { Write-NativeLogFile -Path $path -Text "$safeOperation failed (exit $ExitCode).`n$masked`n" }
    catch { $logStatus = "Could not write masked log: $path. Check directory permissions; raw diagnostics were not saved." }
    $tail = (($masked.TrimEnd("`n") -split "`n") | Select-Object -Last 30) -join "`n"
    if ([string]::IsNullOrWhiteSpace($tail)) { $tail = '(No CLI output.)' }
    return @{ LogPath = $path; FailureMessage = "$safeOperation failed (exit $ExitCode).`n$logStatus`nLast 30 lines (masked):`n$tail" }
}

function Get-NativeFailureDetail {
    param([System.Collections.IDictionary]$Result)
    if ($Result.Contains('FailureMessage')) { return "`n" + $Result.FailureMessage }
    return ''
}

function Get-AzureCliOidcUtcNow { return [DateTimeOffset]::UtcNow }

function New-AzureCliAuthenticationException {
    param([string]$Message)
    $exception = [InvalidOperationException]::new($Message)
    $exception.Data['AzureCliAuthenticationFailed'] = $true
    return $exception
}

function Get-GitHubOidcAssertion {
    # Fetch on demand, never reuse the assertion from azure/login or write it to
    # GITHUB_ENV/outputs/artifacts. Entra performs signature/issuer/trust validation.
    $headers = @{}
    try {
        $uri = [Uri]$env:ACTIONS_ID_TOKEN_REQUEST_URL
        if ($uri.Scheme -cne 'https' -or -not $uri.IsDefaultPort -or $uri.UserInfo -or $uri.Fragment -or
            [string]::IsNullOrWhiteSpace($env:ACTIONS_ID_TOKEN_REQUEST_TOKEN)) { throw 'Invalid OIDC endpoint.' }
        if ($uri.Query -match '(?i)(?:^|[?&])audience=') { throw 'Unexpected OIDC audience override.' }
        $separator = if ($uri.Query) { '&' } else { '?' }
        $headers.Authorization = 'Bearer ' + $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN
        $response = Invoke-RestMethod -Uri ($uri.AbsoluteUri + $separator + 'audience=' + [Uri]::EscapeDataString('api://AzureADTokenExchange')) `
            -Headers $headers -Method Get -TimeoutSec 60 -MaximumRedirection 0 -Verbose:$false -Debug:$false -ErrorAction Stop
        if ($response.value -isnot [string] -or $response.value -cnotmatch '\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z') { throw 'Invalid OIDC response.' }
        return $response.value
    }
    catch { throw (New-AzureCliAuthenticationException 'Could not obtain a fresh GitHub OIDC assertion. Verify id-token: write and runner OIDC availability. Response, endpoint and credential details were suppressed.') }
    finally { $headers.Clear(); $response = $null }
}

function Update-AzureCliGitHubOidcLogin {
    param([switch]$Force)
    # Explicit workflow opt-in only: normal local user/CLI authentication is untouched.
    if ($env:RAG_AZURE_CLI_OIDC_REFRESH -cne 'true') { return }
    if ($env:GITHUB_ACTIONS -ine 'true') { throw (New-AzureCliAuthenticationException 'GitHub OIDC refresh requires a GitHub Actions runner.') }
    foreach ($name in @('AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID')) {
        $id = [guid]::Empty
        if (-not [guid]::TryParse([Environment]::GetEnvironmentVariable($name), [ref]$id)) { throw (New-AzureCliAuthenticationException "GitHub OIDC refresh requires a valid $name.") }
    }
    if ([string]::IsNullOrWhiteSpace($env:AZURE_CONFIG_DIR)) { throw (New-AzureCliAuthenticationException 'GitHub OIDC refresh requires an isolated AZURE_CONFIG_DIR.') }
    $identityKey = "$env:AZURE_CLIENT_ID|$env:AZURE_TENANT_ID|$env:AZURE_SUBSCRIPTION_ID|$env:AZURE_CONFIG_DIR"
    $now = Get-AzureCliOidcUtcNow
    $cached = Get-Variable -Name AzureCliOidcRenewal -Scope Script -ErrorAction SilentlyContinue
    if (-not $Force -and $null -ne $cached -and $cached.Value.IdentityKey -ceq $identityKey -and
        $now -lt $cached.Value.RefreshAt) { return }
    $assertion = $null
    try {
        $assertion = Get-GitHubOidcAssertion
        # Inspect only expiry in memory to bound reuse; never log assertion claims.
        $payload = $assertion.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $payload = $payload.PadRight($payload.Length + ((4 - $payload.Length % 4) % 4), '=')
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json -AsHashtable
        $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$claims.exp)
        if ($expires -le $now.AddSeconds(60)) { throw 'OIDC assertion is not fresh enough.' }
        $login = Invoke-Native -Command az -Arguments @('login', '--service-principal', '--username', $env:AZURE_CLIENT_ID,
            '--tenant', $env:AZURE_TENANT_ID, '--federated-token', $assertion, '--only-show-errors', '--output', 'none') `
            -Operation 'Renew Azure CLI GitHub OIDC login' -AllowFailure -SkipOidcRefresh -SuppressDiagnostics
        if ($login.ExitCode -ne 0) { throw 'OIDC login failed.' }
        $selected = Invoke-Native -Command az -Arguments @('account', 'set', '--subscription', $env:AZURE_SUBSCRIPTION_ID,
            '--only-show-errors', '--output', 'none') -Operation 'Restore OIDC deployment subscription' -AllowFailure -SkipOidcRefresh -SuppressDiagnostics
        if ($selected.ExitCode -ne 0) { throw 'OIDC subscription selection failed.' }
        # Renew at most two minutes apart (earlier for a short-lived assertion).
        # Called before every wrapped az operation, not just before provisioning.
        $refreshAt = $now.AddMinutes(2)
        if ($expires.AddSeconds(-60) -lt $refreshAt) { $refreshAt = $expires.AddSeconds(-60) }
        $script:AzureCliOidcRenewal = @{ IdentityKey = $identityKey; RefreshAt = $refreshAt }
    }
    catch { throw (New-AzureCliAuthenticationException 'Azure CLI GitHub OIDC renewal failed. Deployment stopped; credentials and authentication output were suppressed. Retry using the saved resolved configuration after checking federation and identity permissions.') }
    finally { $assertion = $null; $payload = $null; $claims = $null; $login = $null; $selected = $null }
}

function Invoke-Native {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$Operation,
        [switch]$AllowFailure,
        [switch]$SkipOidcRefresh,
        [switch]$SuppressDiagnostics
    )
    # Keep stdout separate for JSON/token consumers. Capture stderr as ErrorRecords in memory.
    $Arguments = @($Arguments | Where-Object { $null -ne $_ })
    $renewOidc = $Command -eq 'az' -and -not $SkipOidcRefresh -and $env:RAG_AZURE_CLI_OIDC_REFRESH -ceq 'true'
    if ($renewOidc) {
        $subscriptionIndex = [array]::IndexOf($Arguments, '--subscription')
        if ($subscriptionIndex -ge 0 -and ($subscriptionIndex + 1 -ge $Arguments.Count -or
            $Arguments[$subscriptionIndex + 1] -ine $env:AZURE_SUBSCRIPTION_ID)) { throw 'Azure CLI command subscription differs from the OIDC renewal target.' }
        Update-AzureCliGitHubOidcLogin
    }
    $records = [Collections.Generic.List[object]]::new()
    $previousErrorAction = $ErrorActionPreference
    $PSNativeCommandUseErrorActionPreference = $false
    $global:LASTEXITCODE = -1
    $code = -1
    $authenticationFailed = $false
    try {
        Assert-Command $Command
        for ($authAttempt = 0; $authAttempt -lt 2; $authAttempt++) {
            $records.Clear()
            $global:LASTEXITCODE = -1
            $ErrorActionPreference = 'Continue'
            & $Command @Arguments 2>&1 | ForEach-Object { $records.Add($_) }
            $code = $global:LASTEXITCODE
            $ErrorActionPreference = $previousErrorAction
            $failureText = $records -join "`n"
            $authenticationFailed = $code -ne 0 -and $Command -eq 'az' -and
                $failureText -match '(?i)AADSTS\d+|client[_ ]assertion|ClientAuthenticationError|AuthenticationFailed|please run .?az login|az login.*(?:required|needed)|could not retrieve credential'
            # One fresh-assertion recovery, separate from Storage propagation retries.
            if ($code -ne 0 -and $renewOidc -and $authAttempt -eq 0 -and
                $failureText -match '(?i)AADSTS700024|AADSTS7000222[34]|client assertion.*(?:expired|valid time range)') {
                Update-AzureCliGitHubOidcLogin -Force
                continue
            }
            break
        }
    }
    catch { if ($renewOidc) { throw }; $records.Add($_) }
    finally { $ErrorActionPreference = $previousErrorAction }
    $stdout = (@($records | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n")
    $result = @{ ExitCode = $code; Output = $stdout }
    if ($authenticationFailed) { $result.AuthenticationFailed = $true }
    if ($SuppressDiagnostics) {
        # Authentication subprocesses never produce logs, stdout or diagnostic tails,
        # including malformed/echoed assertions and failures before process startup.
        $result.Output = ''
        if ($code -ne 0 -and -not $AllowFailure) { throw 'Private authentication command failed; output suppressed.' }
        return $result
    }
    if ($code -ne 0) {
        $sensitiveValues = [Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $Arguments.Count; $i++) {
            if ($Arguments[$i] -match '^(?:--[^=]*(?:secret|password|token|key|connection-string)|-p)(?:=(.*))?$') {
                if ($Arguments[$i].Contains('=')) { $sensitiveValues.Add($Matches[1]) }
                elseif ($i + 1 -lt $Arguments.Count) { $sensitiveValues.Add($Arguments[$i + 1]) }
            }
        }
        # These commands can return opaque/unlabelled credentials; mask their entire stdout.
        if (@($Arguments | Where-Object { $_ -in @('get-access-token', 'get-values', '--expose-token', 'credential', 'credentials', 'secret') }).Count -and $stdout) {
            foreach ($line in ($stdout -split "`r?`n")) {
                if ($line) { $sensitiveValues.Add($line) }
            }
        }
        $diagnostic = New-NativeFailureDiagnostic -Operation $Operation -ExitCode $code -Output ($records -join "`n") -SensitiveValues $sensitiveValues.ToArray()
        $result.LogPath = $diagnostic.LogPath
        $result.FailureMessage = $diagnostic.FailureMessage
        if (-not $AllowFailure -and $authenticationFailed) { throw (New-AzureCliAuthenticationException $result.FailureMessage) }
        if (-not $AllowFailure) { throw $result.FailureMessage }
    }
    return $result
}

function Invoke-AzJson {
    param([Parameter(Mandatory)][string[]]$Arguments, [string]$Operation = 'Azure CLI read')
    $result = Invoke-Native -Command az -Arguments ($Arguments + @('--only-show-errors', '--output', 'json')) -Operation $Operation
    try {
        $value = ConvertFrom-Json -InputObject $result.Output -AsHashtable -NoEnumerate
        if ($value -isnot [array] -and $value -isnot [System.Collections.IDictionary]) { throw 'Expected JSON object or array' }
        # An empty inventory must emit no records, not one null record.
        return $value
    }
    catch { throw "$Operation returned invalid JSON; the response was not printed." }
}

function Invoke-Azd {
    param([Parameter(Mandatory)][AllowEmptyString()][string[]]$Arguments, [string]$Operation = 'Azure Developer CLI operation', [switch]$AllowFailure)
    # Read-only env/auth commands, including teardown's env reads, need no Bicep or cache writes.
    $usesBicep = $Arguments.Count -gt 0 -and $Arguments[0] -in @('provision', 'deploy', 'down')
    $previousToolPath = $env:AZD_BICEP_TOOL_PATH
    try {
        if ($usesBicep) {
            $toolPath = Get-AzdBicepToolPath
            if ($toolPath) { $env:AZD_BICEP_TOOL_PATH = $toolPath }
        }
        return Invoke-Native -Command azd -Arguments (@('--cwd', $script:RepositoryRoot) + $Arguments) -Operation $Operation -AllowFailure:$AllowFailure
    }
    finally {
        # Never persist a process-local workaround in user/machine settings or azd environment state.
        if ($usesBicep) { $env:AZD_BICEP_TOOL_PATH = $previousToolPath }
    }
}

function Get-AzdEnvironments {
    $result = Invoke-Azd -Arguments @('env', 'list', '--output', 'json', '--no-prompt') -Operation 'Read local azd environments'
    try {
        # Preserve [] and [record] during parsing, then enumerate only validated records.
        $items = ConvertFrom-Json -InputObject $result.Output -AsHashtable -NoEnumerate
        if ($items -isnot [array]) { throw 'Expected array' }
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $defaultCount = 0
        foreach ($item in $items) {
            if ($item -isnot [System.Collections.IDictionary] -or -not $item.Contains('Name') -or
                $item.Name -isnot [string] -or [string]::IsNullOrWhiteSpace($item.Name) -or
                -not $item.Contains('IsDefault') -or $item.IsDefault -isnot [bool] -or -not $names.Add($item.Name)) {
                throw 'Expected unique Name/boolean IsDefault environment records'
            }
            if ($item.IsDefault) { $defaultCount++ }
        }
        if ($defaultCount -gt 1) { throw 'Multiple default environments' }
        return $items
    }
    catch { throw 'azd env list did not return a valid JSON environment array. Update azd manually; raw output was not printed.' }
}

function Get-AzdValues {
    param([string]$EnvironmentName)
    $arguments = @('env', 'get-values', '--output', 'json', '--no-prompt')
    if ($EnvironmentName) { $arguments += @('--environment', $EnvironmentName) }
    $result = Invoke-Azd -Arguments $arguments -Operation 'Read local azd environment values'
    try {
        $values = ConvertFrom-Json -InputObject $result.Output -AsHashtable
        if ($values -isnot [System.Collections.IDictionary]) { throw 'Expected object' }
        return $values
    }
    catch { throw 'azd env get-values must support --output json. Update azd manually; values were not printed.' }
}

function Set-AzdValue {
    param([string]$EnvironmentName, [string]$Name, [string]$Value)
    # Legacy native argument passing drops empty strings. Explicit empty image state
    # must still clear a stale packaged value (modern azd.exe receives '' directly).
    $legacyPassing = $PSVersionTable.PSVersion -lt [version]'7.3'
    if (-not $legacyPassing) { $legacyPassing = $PSNativeCommandArgumentPassing -eq 'Legacy' }
    if ($legacyPassing -and $Value.Length -eq 0) { $Value = '""' }
    $null = Invoke-Azd -Arguments @('env', 'set', $Name, $Value, '--environment', $EnvironmentName, '--no-prompt') -Operation "Save azd setting $Name"
}

function Get-RequiredValue {
    param([System.Collections.IDictionary]$Values, [string]$Name)
    if (-not $Values.Contains($Name) -or [string]::IsNullOrWhiteSpace([string]$Values[$Name])) {
        throw "Missing azd output/setting $Name. Complete infrastructure provisioning with the agreed output contract."
    }
    return [string]$Values[$Name]
}

function Read-RequiredInput {
    param([string]$Prompt)
    $value = Read-Host $Prompt
    if ([string]::IsNullOrWhiteSpace($value)) { throw "$Prompt is required; nothing was changed by this prompt." }
    return $value.Trim()
}

function ConvertTo-NormalizedCidr {
    param([Parameter(Mandatory)][string]$Value)
    if ($Value -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$') {
        throw 'ALLOWED_FRONTEND_IP_CIDR must be an explicit IPv4 CIDR, for example 203.0.113.4/32.'
    }
    $octets = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4])
    $prefix = [int]$Matches[5]
    if (@($octets | Where-Object { $_ -gt 255 }).Count -or $prefix -lt 1 -or $prefix -gt 32) {
        throw 'Invalid IPv4 CIDR. An unrestricted /0 is not allowed.'
    }
    $network = for ($i = 0; $i -lt 4; $i++) {
        $bits = [Math]::Min(8, [Math]::Max(0, $prefix - 8 * $i))
        $mask = if ($bits -eq 0) { 0 } else { 256 - [int][Math]::Pow(2, 8 - $bits) }
        $octets[$i] -band $mask
    }
    return ($network -join '.') + '/' + $prefix
}

function Test-CidrContains {
    param([string]$Outer, [string]$Inner)
    $outerCidr = ConvertTo-NormalizedCidr $Outer
    $innerCidr = ConvertTo-NormalizedCidr $Inner
    $outerPrefix = [int]($outerCidr.Split('/')[1])
    $innerPrefix = [int]($innerCidr.Split('/')[1])
    return $outerPrefix -le $innerPrefix -and (ConvertTo-NormalizedCidr ($innerCidr.Split('/')[0] + '/' + $outerPrefix)) -eq $outerCidr
}

function Assert-PublicEgressCidr {
    param([Parameter(Mandatory)][string]$Value)
    $cidr = ConvertTo-NormalizedCidr $Value
    # Storage public-IP firewall rules cannot represent private/VNet addresses.
    # Reject overlaps, not just the first address of a broad network.
    foreach ($reserved in @('0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
        '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24', '192.0.2.0/24',
        '192.88.99.0/24', '192.168.0.0/16', '198.18.0.0/15', '198.51.100.0/24',
        '203.0.113.0/24', '224.0.0.0/3')) {
        if ((Test-CidrContains $reserved $cidr) -or (Test-CidrContains $cidr $reserved)) {
            throw 'ALLOWED_FRONTEND_IP_CIDR must be your actual public IPv4 egress range, not a private, loopback, documentation, multicast or reserved range.'
        }
    }
}

function Get-StorageOperatorCidr {
    param([System.Collections.IDictionary]$Values)
    $mode = if ($Values.Contains('STORAGE_NETWORK_ACCESS')) { Get-RequiredValue $Values 'STORAGE_NETWORK_ACCESS' } else { 'identity' }
    if ($mode -cnotin @('identity', 'restricted')) { throw 'STORAGE_NETWORK_ACCESS must be identity or restricted.' }
    $value = if ($Values.Contains('ALLOWED_FRONTEND_IP_CIDR')) { [string]$Values['ALLOWED_FRONTEND_IP_CIDR'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($value)) {
        if ($mode -ceq 'restricted') { throw 'ALLOWED_FRONTEND_IP_CIDR is required for restricted Storage access, not frontend ingress.' }
        return ''
    }
    $cidr = ConvertTo-NormalizedCidr $value
    Assert-PublicEgressCidr $cidr
    return $cidr
}

function Assert-HttpsEndpoint {
    param([string]$Value, [string]$Name, [string]$HostPattern)
    $uri = $null
    if (-not [Uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or
        -not $uri.IsDefaultPort -or ($HostPattern -and $uri.Host -notmatch $HostPattern) -or
        $Value -match '[\s\\]') {
        throw "Invalid HTTPS endpoint for $Name. No request was sent."
    }
    return $uri.AbsoluteUri.TrimEnd('/')
}

function Get-Sha256Text {
    param([Parameter(Mandatory)][string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-LocalPdfFiles {
    $directory = Join-Path $script:RepositoryRoot 'sample-data'
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw 'sample-data is missing.' }
    # Reject reparse points rather than following links outside the explicitly authorized tree.
    if ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Links/reparse points in sample-data are not allowed for document upload.'
    }
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($directory)
    $pdfs = [Collections.Generic.List[IO.FileInfo]]::new()
    while ($pending.Count) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $pending.Pop() -Force)) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Links/reparse points in sample-data are not allowed for document upload.' }
            if ($entry.PSIsContainer) { $pending.Push($entry.FullName) }
            elseif ($entry.Extension -ieq '.pdf') { $pdfs.Add($entry) }
        }
    }
    $files = @($pdfs | Sort-Object FullName)
    if ($files.Count -eq 0) { throw 'No PDF files found recursively in sample-data. Upload and deployment stopped.' }
    return $files
}

function Get-PythonEnvironmentPath {
    # Activation, not the directory name or the global Python on PATH, selects the environment.
    if ($env:VIRTUAL_ENV) { return $env:VIRTUAL_ENV }
    return Join-Path $script:RepositoryRoot '.venv'
}

function Get-RootPython {
    param([string]$EnvironmentPath)
    if (-not $EnvironmentPath) {
        $EnvironmentPath = Get-PythonEnvironmentPath
        # Preserve the backend-local fallback only when no environment is active and no root exists.
        if (-not $env:VIRTUAL_ENV -and -not (Test-Path -LiteralPath $EnvironmentPath)) {
            $EnvironmentPath = Join-Path $script:RepositoryRoot 'apps/backend/.venv'
        }
    }
    if (-not (Test-Path -LiteralPath $EnvironmentPath -PathType Container) -or
        -not (Test-Path -LiteralPath (Join-Path $EnvironmentPath 'pyvenv.cfg') -PathType Leaf)) {
        throw "Selected Python environment '$EnvironmentPath' is missing or incomplete. Activate a valid Python 3.12 virtual environment, or deactivate it and run scripts/setup-deployment.ps1 (SDKs only) or scripts/setup-local.ps1 (development). No other environment or global Python was selected."
    }
    foreach ($relative in @('Scripts/python.exe', 'bin/python')) {
        $path = Join-Path $EnvironmentPath $relative
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
    }
    throw "Selected Python environment '$EnvironmentPath' has no Python executable. Repair or deactivate it; no fallback to another environment or global Python was attempted."
}

function Test-WindowsToolPath {
    param([Parameter(Mandatory)][string]$Path)
    # azd versions using cmd.exe need more than PowerShell's normal Unicode/argument quoting.
    # Keep the actual executable path ASCII-only, with no spaces, parentheses or shell metacharacters.
    return $Path -cmatch '^[A-Za-z]:[\\/](?:[A-Za-z0-9_.-]+[\\/])*[A-Za-z0-9_.-]+$'
}

function Copy-BicepExecutable {
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)
    # Fail if another writer creates the destination after inspection; never overwrite it.
    [IO.File]::Copy($Source, $Destination, $false)
}

function Get-AzdBicepToolPath {
    # This helper performs local file work only when explicitly called, never on dot-source.
    # AZD_BICEP_TOOL_PATH is honored by azd's Bicep CLI before its managed tool/version lookup:
    # https://github.com/Azure/azure-dev/blob/main/cli/azd/pkg/tools/bicep/bicep.go
    if ($env:OS -ne 'Windows_NT') { return $null }
    $configDirectory = if ($env:AZD_CONFIG_DIR) { $env:AZD_CONFIG_DIR } else { Join-Path $HOME '.azd' }
    $source = if ($env:AZD_BICEP_TOOL_PATH) {
        [IO.Path]::GetFullPath($env:AZD_BICEP_TOOL_PATH)
    }
    else { [IO.Path]::GetFullPath((Join-Path $configDirectory 'bin/bicep.exe')) }
    $safeSource = Test-WindowsToolPath $source
    if ($safeSource -and -not $env:AZD_BICEP_TOOL_PATH) {
        return $null # Leave unaffected azd installations and their managed tool updates alone.
    }
    if ([IO.Path]::GetExtension($source) -ine '.exe') {
        throw 'AZD_BICEP_TOOL_PATH must point to an existing standalone Bicep .exe, not a .cmd/.bat launcher. Set it to a plain absolute ASCII path; no fallback or download was attempted.'
    }
    $sourceItem = Get-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
    if ($null -eq $sourceItem -or $sourceItem.PSIsContainer -or ($sourceItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The selected Bicep source is missing or is not a regular file. Set AZD_BICEP_TOOL_PATH to an existing standalone Bicep .exe at a plain absolute ASCII path; no fallback or download was attempted.'
    }
    if ($safeSource) { return $source } # A safe explicit override remains caller-owned, never copied.
    if (Get-Item -LiteralPath ([IO.Path]::ChangeExtension($source, '.shim')) -Force -ErrorAction SilentlyContinue) {
        throw 'The Bicep source to copy must be a regular standalone .exe, not a link or shim. Set AZD_BICEP_TOOL_PATH to an existing standalone compiler at a plain absolute ASCII path; no fallback or download was attempted.'
    }
    $digest = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    $repository = [IO.Path]::GetFullPath($script:RepositoryRoot)
    $cacheRoot = Join-Path $repository '.azd'
    $toolDirectory = Join-Path $cacheRoot "tools/bicep/$digest"
    $destination = [IO.Path]::GetFullPath((Join-Path $toolDirectory 'bicep.exe'))
    if (-not (Test-WindowsToolPath $destination)) {
        throw 'The azd Bicep path and repository tool-cache path are not cmd.exe-safe. Set AZD_BICEP_TOOL_PATH to an existing Bicep executable at a plain absolute ASCII path (no spaces or parentheses), or move the repository to a plain path. No azd configuration or authentication files were moved.'
    }
    try {
        # Require the existing repository and its entire ancestry before any cache writes.
        $directory = $repository
        while ($null -ne $directory) {
            $item = Get-Item -LiteralPath $directory -Force -ErrorAction SilentlyContinue
            if ($null -eq $item -or -not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Repository ancestry must consist of existing real directories, not links or files.'
            }
            $parent = [IO.Directory]::GetParent($directory)
            $directory = if ($null -ne $parent) { $parent.FullName } else { $null }
        }
        foreach ($directory in @($cacheRoot, (Join-Path $cacheRoot 'tools'), (Join-Path $cacheRoot 'tools/bicep'), $toolDirectory)) {
            # Get-Item detects dangling links that Test-Path can mistake for absent entries.
            $item = Get-Item -LiteralPath $directory -Force -ErrorAction SilentlyContinue
            if ($null -eq $item) {
                $null = New-Item -ItemType Directory -Path $directory
                $item = Get-Item -LiteralPath $directory -Force -ErrorAction SilentlyContinue
            }
            if ($null -eq $item -or -not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Tool-cache directories must be real directories, not links or files.'
            }
        }
        $cached = Get-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
        if ($null -eq $cached) {
            Copy-BicepExecutable -Source $source -Destination $destination
            $cached = Get-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
        }
        if ($null -eq $cached -or $cached.PSIsContainer -or ($cached.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant() -cne $digest) {
            throw 'Cached Bicep is not a regular file matching the installed source executable.'
        }
    }
    catch {
        throw 'Could not prepare the local cmd.exe-safe Bicep cache. Check repository write access and cache integrity, or set AZD_BICEP_TOOL_PATH to an existing compiler at a plain ASCII path. No tool download, authentication copy, or azd configuration relocation was attempted.'
    }
    Write-Host "Using a local cmd.exe-safe Bicep copy for azd: $destination"
    return $destination
}

function Get-BicepCompiler {
    if ($env:AZD_BICEP_TOOL_PATH) {
        if (-not (Test-Path -LiteralPath $env:AZD_BICEP_TOOL_PATH -PathType Leaf)) {
            throw 'AZD_BICEP_TOOL_PATH must point to an existing Bicep executable; no fallback or download was attempted.'
        }
        return [IO.Path]::GetFullPath($env:AZD_BICEP_TOOL_PATH)
    }
    $command = Get-Command bicep -CommandType Application -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $directories = @((Join-Path $HOME '.azure/bin'), (Join-Path $HOME '.azd/bin'))
    if ($env:AZD_CONFIG_DIR) { $directories = @((Join-Path $env:AZD_CONFIG_DIR 'bin')) + $directories }
    if ($env:AZURE_CONFIG_DIR) { $directories = @((Join-Path $env:AZURE_CONFIG_DIR 'bin')) + $directories }
    foreach ($directory in $directories) {
        foreach ($name in @('bicep.exe', 'bicep')) {
            $path = Join-Path $directory $name
            if (Test-Path -LiteralPath $path -PathType Leaf) { return $path }
        }
    }
    throw 'No existing Bicep compiler was found via AZD_BICEP_TOOL_PATH, PATH, AZURE_CONFIG_DIR/bin, AZD_CONFIG_DIR/bin, HOME/.azure/bin or HOME/.azd/bin. Install it manually or set AZD_BICEP_TOOL_PATH; no compiler was downloaded.'
}

function Resolve-ProvisionImageSettings {
    # Pure resolver. Never trust retained package image values over the live deployment.
    param([System.Collections.IDictionary]$Values, [object[]]$ContainerApps = @(), [object[]]$Registries = @())
    $environment = Get-RequiredValue $Values 'AZURE_ENV_NAME'
    $prefix = '/subscriptions/' + (Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID') +
        '/resourceGroups/' + (Get-RequiredValue $Values 'AZURE_RESOURCE_GROUP') + '/providers/'
    $settings = @{ SERVICE_BACKEND_IMAGE_NAME = ''; SERVICE_FRONTEND_IMAGE_NAME = '' }
    $ownedRegistries = @($Registries | Where-Object { Test-OwnedResourceGroup $_ $environment })
    $apps = @{}
    $token = ''
    foreach ($app in $ContainerApps) {
        if ($app -isnot [System.Collections.IDictionary] -or -not (Test-OwnedResourceGroup $app $environment) -or
            -not $app.tags.Contains('azd-service-name') -or $app.tags['azd-service-name'] -cnotin @('backend', 'frontend')) {
            throw 'Existing Container App ownership/service cannot be resolved safely. Restore the template tags manually; provisioning was not attempted.'
        }
        $service = [string]$app.tags['azd-service-name']
        if ($app.name -cnotmatch ('^ca-' + $service + '-([a-z0-9]{13})$')) {
            throw 'Ambiguous or non-template Container App name. Refusing to guess the image used by deterministic provisioning.'
        }
        $appToken = $Matches[1]
        if ($apps.ContainsKey($service)) {
            throw 'Duplicate application service ownership. Refusing image recovery.'
        }
        if ($token -and $token -cne $appToken) { throw 'Container Apps do not share the deterministic template resource token.' }
        $token = $appToken
        if ($app.id -ine ($prefix + 'Microsoft.App/containerApps/' + $app.name)) { throw 'Container App is outside the pinned target resource group.' }
        $expectedEnvironment = $prefix + "Microsoft.App/managedEnvironments/cae-$appToken"
        $environmentId = if ($app.properties.Contains('environmentId')) { [string]$app.properties.environmentId }
            elseif ($app.properties.Contains('managedEnvironmentId')) { [string]$app.properties.managedEnvironmentId } else { '' }
        if ($environmentId -and $environmentId -ine $expectedEnvironment) {
            throw 'Container App does not belong to its expected environment.'
        }
        $apps[$service] = $app
    }
    if (-not $apps.Count) { return $settings }
    if ($ownedRegistries.Count -ne 1) { throw 'Existing Container Apps require exactly one owned target ACR before image recovery.' }
    $registry = $ownedRegistries[0]
    if ($registry.name -cne ('acr' + $token) -or $registry.id -ine ($prefix + 'Microsoft.ContainerRegistry/registries/' + $registry.name) -or
        $registry.loginServer -notmatch '^[a-z0-9][a-z0-9-]*\.azurecr\.io$') {
        throw 'Owned ACR does not match the Container Apps and pinned target.'
    }
    foreach ($service in $apps.Keys) {
        $app = $apps[$service]
        if ($app.properties.configuration.activeRevisionsMode -cne 'Single') { throw 'Multiple-revision traffic cannot be safely represented by one provision image.' }
        $containers = @($app.properties.template.containers)
        if ($containers.Count -ne 1 -or $containers[0].name -cne $service) { throw 'Container App must have exactly its named application container; refusing to discard unknown containers.' }
        $image = [string]$containers[0].image
        $placeholder = $image -ceq 'mcr.microsoft.com/k8se/quickstart:latest'
        $port = if ($placeholder) { 80 } elseif ($service -eq 'backend') { 8000 } else { 8080 }
        if ($app.properties.configuration.ingress.targetPort -ne $port) { throw 'Live Container App port is incompatible with the template image/port contract. Reconcile it manually before provisioning.' }
        if (-not $placeholder) {
            # Only a tagged/digested image in the live, owned ACR is a valid real image.
            if ($image -cnotmatch '^(?<host>[a-z0-9][a-z0-9-]*\.azurecr\.io)/[a-z0-9][a-z0-9._/-]*(?::[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}|@sha256:[a-fA-F0-9]{64})$' -or
                $Matches['host'] -ine $registry.loginServer) { throw 'Live image is neither the exact public bootstrap image nor an image in the owned target ACR.' }
            $settings['SERVICE_' + $service.ToUpperInvariant() + '_IMAGE_NAME'] = $image
        }
        # Empty image selects BOTH the bootstrap image and port 80 in Bicep.
    }
    return $settings
}

function Get-LiveAppInventory {
    param([System.Collections.IDictionary]$Values)
    $subscription = Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID'
    $group = Get-RequiredValue $Values 'AZURE_RESOURCE_GROUP'
    $environment = Get-RequiredValue $Values 'AZURE_ENV_NAME'
    $prefix = "/subscriptions/$subscription/resourceGroups/$group/providers/"
    $resources = @(Invoke-AzJson @('resource', 'list', '--resource-group', $group, '--subscription', $subscription) -Operation 'Read target resources for image recovery')
    $apps = @()
    $registries = @()
    foreach ($resource in $resources) {
        if ($resource.type -notin @('Microsoft.App/containerApps', 'Microsoft.ContainerRegistry/registries')) { continue }
        if ($resource.id -ine ($prefix + $resource.type + '/' + $resource.name)) { throw 'Image recovery inventory contains a resource outside the pinned target.' }
        if ($resource.type -ieq 'Microsoft.App/containerApps') {
            $app = Invoke-AzJson @('containerapp', 'show', '--ids', $resource.id, '--subscription', $subscription) -Operation 'Read live Container App image and port'
            # A failed deployment can leave the template newer than the serving revision.
            $properties = $app.properties
            if (-not $properties.Contains('latestReadyRevisionName') -or -not $properties.latestReadyRevisionName -or
                -not $properties.Contains('latestRevisionName') -or -not $properties.latestRevisionName) {
                throw 'Existing Container App has no verifiable ready revision. Resolve its state manually before provisioning.'
            }
            if ($properties.latestReadyRevisionName -cne $properties.latestRevisionName) {
                $revision = Invoke-AzJson @('containerapp', 'revision', 'show', '--name', $resource.name,
                    '--resource-group', $group, '--revision', $properties.latestReadyRevisionName, '--subscription', $subscription) -Operation 'Read currently ready Container App revision'
                if ($revision.name -cne $properties.latestReadyRevisionName) { throw 'Ready revision response did not match the requested Container App revision.' }
                $app.properties.template = $revision.properties.template
            }
            $apps += $app
        }
        elseif (Test-OwnedResourceGroup $resource $environment) {
            if ([string]::IsNullOrWhiteSpace([string]$resource.name)) { throw 'Owned ACR inventory entry has no registry name; image recovery stopped before lookup.' }
            # acr show requires --name; unlike containerapp show, it does not accept --ids.
            # Pass discrete arguments, with no JMESPath quoting or retained ACR output required.
            $registries += Invoke-AzJson @('acr', 'show', '--name', $resource.name, '--resource-group', $group,
                '--subscription', $subscription) -Operation 'Read owned target ACR login server'
        }
    }
    return @{ ContainerApps = $apps; Registries = $registries }
}

function Get-LiveProvisionImageSettings {
    param([System.Collections.IDictionary]$Values)
    $inventory = Get-LiveAppInventory $Values
    $settings = Resolve-ProvisionImageSettings -Values $Values -ContainerApps $inventory.ContainerApps -Registries $inventory.Registries
    # Export only names from the ownership/scope-validated live inventory, never stale local outputs.
    foreach ($app in $inventory.ContainerApps) {
        $settings[([string]$app.tags['azd-service-name']).ToUpperInvariant() + '_APP_NAME'] = [string]$app.name
    }
    return $settings
}

function Resolve-AppTargets {
    param([System.Collections.IDictionary]$Values, [object[]]$ContainerApps, [object[]]$Registries)
    $settings = Resolve-ProvisionImageSettings -Values $Values -ContainerApps $ContainerApps -Registries $Registries
    foreach ($service in @('backend', 'frontend')) {
        $selected = @($ContainerApps | Where-Object {
            $_.tags['azd-service-name'] -ceq $service
        })
        if ($selected.Count -ne 1 -or [string]::IsNullOrWhiteSpace([string]$settings['SERVICE_' + $service.ToUpperInvariant() + '_IMAGE_NAME'])) {
            throw 'Application deployment requires two real, verified application images.'
        }
        $app = $selected[0]
        if (-not $app.properties.configuration.ingress.Contains('external') -or
            $app.properties.configuration.ingress.external -ne ($service -ceq 'frontend')) { throw 'Live ingress does not match the application boundary.' }
        $settings[$service.ToUpperInvariant() + '_APP_NAME'] = [string]$app.name
        if ($service -ceq 'frontend') {
            $fqdn = [string]$app.properties.configuration.ingress.fqdn
            if ($fqdn -cnotmatch '^[a-z0-9][a-z0-9.-]*\.azurecontainerapps\.io$') { throw 'Selected frontend has no valid platform FQDN.' }
            $settings.FRONTEND_URL = 'https://' + $fqdn
        }
    }
    return $settings
}

function Get-LiveAppTargets {
    param([System.Collections.IDictionary]$Values)
    $inventory = Get-LiveAppInventory $Values
    return Resolve-AppTargets -Values $Values -ContainerApps $inventory.ContainerApps -Registries $inventory.Registries
}

function Get-RelativePdfKey {
    param([Parameter(Mandatory)][string]$Path)
    $base = [IO.Path]::GetFullPath((Join-Path $script:RepositoryRoot 'sample-data'))
    $fullPath = [IO.Path]::GetFullPath($Path)
    $key = [IO.Path]::GetRelativePath($base, $fullPath).Replace('\', '/')
    if ([IO.Path]::IsPathRooted($key) -or $key -match '(^|/)\.\.?(/|$)|[\x00-\x1f\x7f]' -or
        -not $key.EndsWith('.pdf', [StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe relative PDF key.' }
    return $key
}

function Get-PdfCategoryIds {
    $catalog = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'apps/backend/src/category_catalog.json') -Raw | ConvertFrom-Json
    return @($catalog | ForEach-Object { $_.id })
}

function New-PdfCategoryAssignments {
    param([string[]]$PdfKeys, [System.Collections.IDictionary]$CategoryMap)
    if ($null -eq $CategoryMap) { throw 'PDF category map must be a JSON object.' }
    $allowed = @(Get-PdfCategoryIds)
    foreach ($key in $CategoryMap.Keys) {
        if ($key -cnotin $PdfKeys -or $CategoryMap[$key] -isnot [string] -or $CategoryMap[$key] -cnotin $allowed) {
            throw 'PDF category map contains an unknown PDF path or category. Use exact relative PDF paths and category IDs from /api/categories.'
        }
    }
    $assignments = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($key in $PdfKeys) {
        $category = if ($CategoryMap.Contains($key)) { $CategoryMap[$key] } else { $allowed[0] }
        $assignments.Add($key, $category)
    }
    return $assignments
}

function New-PdfUploadPlan {
    # Pure repeat-upload policy: reserved hash/ownership metadata always wins.
    param([string]$Sha256, [string]$EnvironmentName, [switch]$Exists, [System.Collections.IDictionary]$Blob, [string]$Category = (Get-PdfCategoryIds)[0])
    if ($Sha256 -cnotmatch '^[a-f0-9]{64}$' -or $EnvironmentName -notmatch '^[a-zA-Z][a-zA-Z0-9-]{0,39}$') { throw 'Invalid PDF hash or upload environment.' }
    if ($Category -cnotin @(Get-PdfCategoryIds)) { throw 'Invalid PDF category.' }
    $encodedCategory = [Uri]::EscapeDataString($Category)
    $metadata = @{ sha256 = $Sha256; rag_uploader = $script:BlobUploaderValue; rag_environment = $EnvironmentName; category = $encodedCategory }
    $plan = @{ Skip = $false; Metadata = $metadata; Preconditions = @('--if-none-match', '*') }
    if ($Exists) {
        if ($null -eq $Blob -or -not $Blob.Contains('metadata') -or $null -eq $Blob.metadata -or
            $Blob.metadata['rag_uploader'] -cne $script:BlobUploaderValue -or $Blob.metadata['rag_environment'] -cne $EnvironmentName) {
            throw 'Refusing unrelated existing blob: matching uploader/environment metadata is required. Review and migrate it manually.'
        }
        if ($Blob.metadata['sha256'] -ceq $Sha256 -and $Blob.metadata['category'] -ceq $encodedCategory) { $plan.Skip = $true; return $plan }
        $etag = [string]$Blob.properties.etag
        if ([string]::IsNullOrWhiteSpace($etag) -or $etag -match '[\x00-\x1f\x7f]') { throw 'Existing blob has no safe ETag; refusing an unguarded replacement.' }
        foreach ($name in $Blob.metadata.Keys) { if (-not $metadata.ContainsKey($name)) { $metadata[$name] = [string]$Blob.metadata[$name] } }
        $plan.Preconditions = @('--if-match', $etag)
    }
    return $plan
}

function Assert-Operator {
    param([string]$SubscriptionId, [switch]$AllowServicePrincipal)
    $accounts = @(Invoke-AzJson @('account', 'list') -Operation 'Read accessible subscriptions')
    if (-not @($accounts | Where-Object { $_.id -eq $SubscriptionId -and $_.state -eq 'Enabled' }).Count) {
        throw 'Selected subscription is not an enabled subscription accessible to the Azure CLI user. Sign in manually.'
    }
    $account = Invoke-AzJson @('account', 'show', '--subscription', $SubscriptionId) -Operation 'Read selected subscription'
    $principalType = 'User'
    if ($account.user.type -eq 'user') {
        $user = Invoke-AzJson @('ad', 'signed-in-user', 'show', '--query', '{id:id}') -Operation 'Read signed-in user object ID'
    }
    elseif ($AllowServicePrincipal -and $account.user.type -eq 'servicePrincipal') {
        # Reuse the caller's CLI session (including OIDC). No browser/device-code login.
        $user = Invoke-AzJson @('ad', 'sp', 'show', '--id', [string]$account.user.name, '--query', '{id:id}') -Operation 'Read authenticated service principal object ID'
        $principalType = 'ServicePrincipal'
    }
    else { throw 'An Azure CLI user is required; service principals are supported only in noninteractive deployment mode.' }
    $id = [guid]::Empty
    if (-not [guid]::TryParse([string]$user.id, [ref]$id)) { throw 'Could not verify the signed-in user object ID.' }
    return @{ PrincipalId = [string]$id; TenantId = [string]$account.tenantId; PrincipalType = $principalType }
}

function Assert-AppDeploymentTargets {
    param([System.Collections.IDictionary]$Values, [System.Collections.IDictionary]$Targets)
    foreach ($key in @('BACKEND_APP_NAME', 'FRONTEND_APP_NAME', 'FRONTEND_URL')) {
        $saved = Get-RequiredValue $Values $key
        if ($saved -cne $Targets[$key]) { throw "Saved $key disagrees with the verified live deployment. Reconcile targets before publishing." }
    }
}

function Sync-AppImageSettings {
    param([string]$EnvironmentName)
    $values = Get-AzdValues $EnvironmentName
    Assert-RetainedTarget $values
    $targets = Get-LiveAppTargets -Values $values
    Assert-AppDeploymentTargets $values $targets
    foreach ($key in $targets.Keys) {
        if ($key.EndsWith('_IMAGE_NAME', [StringComparison]::Ordinal)) { Set-AzdValue $EnvironmentName $key ([string]$targets[$key]) }
    }
}

function Assert-FrontendBasicAuthSecret {
    param([AllowEmptyString()][string]$Secret)
    if ($Secret -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}:\$2[by]\$12\$[./A-Za-z0-9]{53}\z') {
        throw 'A valid shared ID and bcrypt cost-12 hash are required. Run Initialize-FrontendBasicAuth in your terminal; never put credentials in azd env or chat.'
    }
}

function Assert-DiagnosticsBasicAuthSecret {
    param([AllowEmptyString()][string]$Secret, [Parameter(Mandatory)][string]$FrontendSecret)
    if ([string]::IsNullOrEmpty($Secret)) {
        throw 'Diagnostics requires DIAGNOSTICS_BASIC_AUTH_SECRET supplied securely as username:bcrypt-cost-12. No provisioning was attempted.'
    }
    Assert-FrontendBasicAuthSecret $Secret
    if ($Secret.Split(':')[0] -ceq $FrontendSecret.Split(':')[0]) {
        throw 'DIAGNOSTICS_BASIC_AUTH_SECRET must use a different username from the frontend credential.'
    }
}

function Assert-FrontendBasicAuthInput {
    param([string]$Username, [string]$Password)
    # Mirror hash-basic-auth.mjs without echoing rejected inputs in validation errors.
    if ($Username -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z') {
        throw 'Username must start with an ASCII letter/digit and contain 1-64 letters, digits, dots, underscores or hyphens.'
    }
    if ($Password.Length -lt 16 -or [Text.Encoding]::UTF8.GetByteCount($Password) -gt 72 -or $Password -match '[\x00-\x1f\x7f]') {
        throw 'Password must contain at least 16 characters, at most 72 UTF-8 bytes, and no control characters.'
    }
}

function Invoke-FrontendBasicAuthHash {
    param([string]$Username, [string]$Password, [string]$Confirmation, [string]$NodePath = 'node')
    $process = [Diagnostics.Process]::new()
    try {
        # Never route this process through diagnostic logging. Even on failure the
        # child stdout/stderr can contain credentials and must remain private.
        $process.StartInfo.FileName = (Get-Command $NodePath -ErrorAction Stop).Source
        $process.StartInfo.ArgumentList.Add((Join-Path $script:RepositoryRoot 'apps/frontend/scripts/hash-basic-auth.mjs'))
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.RedirectStandardInput = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        $process.StartInfo.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
        $null = $process.Start()
        $payload = @{
            username = $Username
            password = $Password
            confirmation = $Confirmation
        } | ConvertTo-Json -Compress
        $process.StandardInput.Write($payload)
        $process.StandardInput.Close()
        $secret = $process.StandardOutput.ReadToEnd()
        $null = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -eq 2) {
            throw 'Invalid credentials. Use a 1-64 character ASCII ID (letters/digits, dot, underscore or hyphen; start with a letter/digit) and matching passwords of at least 16 characters, at most 72 UTF-8 bytes, without control characters.'
        }
        if ($process.ExitCode -ne 0) { throw 'Credential generator could not run. Check Node.js and run npm ci in apps/frontend before retrying.' }
        Assert-FrontendBasicAuthSecret $secret
        if (-not $secret.StartsWith($Username + ':', [StringComparison]::Ordinal)) { throw 'Credential helper returned an unexpected username.' }
        return $secret
    }
    catch {
        # Do not echo native output, exception details, stdin, or the credential hash.
        throw 'Credential hashing failed. Check Node.js, installed frontend dependencies and credential validation (matching passwords, 16+ characters, at most 72 UTF-8 bytes). Helper output was suppressed.'
    }
    finally {
        $payload = $null
        $secret = $null
        $Password = $null
        $Confirmation = $null
        $process.Dispose()
    }
}

function Initialize-FrontendBasicAuth {
    param([string]$NodePath = 'node')
    Assert-Command $NodePath
    $username = Read-Host 'Shared ID (ASCII letters, digits, dot, underscore or hyphen; 1-64 characters)' -AsSecureString
    $password = Read-Host 'Shared password (16+ characters; at most 72 UTF-8 bytes)' -AsSecureString
    $confirmation = Read-Host 'Confirm shared password' -AsSecureString
    try {
        $env:FRONTEND_BASIC_AUTH_SECRET = Invoke-FrontendBasicAuthHash -Username (ConvertFrom-SecureString $username -AsPlainText) `
            -Password (ConvertFrom-SecureString $password -AsPlainText) -Confirmation (ConvertFrom-SecureString $confirmation -AsPlainText) -NodePath $NodePath
        Write-Host 'Hashed credentials are ready in this terminal process only. No credentials were written to disk or Azure.'
    }
    finally {
        $username.Dispose()
        $password.Dispose()
        $confirmation.Dispose()
    }
}

function Resolve-DeploymentFrontendBasicAuth {
    param([System.Collections.IDictionary]$Values, [switch]$ExistingDeployment, [string]$Secret)
    if ((Get-FrontendAuthMode $Values) -ceq 'entra') {
        if ($PSBoundParameters.ContainsKey('Secret')) { throw 'FrontendAuthMode entra uses Entra ID sign-in. Omit -Username and -Password. No changes were made.' }
        if ($Values['DIAGNOSTICS_ENABLED'] -ceq 'true') { throw 'Diagnostics Basic authentication is not supported with FrontendAuthMode entra. No changes were made.' }
        return $null
    }
    if ($PSBoundParameters.ContainsKey('Secret')) {
        Assert-FrontendBasicAuthSecret $Secret
        return $Secret
    }
    if ($null -ne $env:FRONTEND_BASIC_AUTH_SECRET) {
        Assert-FrontendBasicAuthSecret $env:FRONTEND_BASIC_AUTH_SECRET
        return $env:FRONTEND_BASIC_AUTH_SECRET
    }
    # A local azd environment, existing target group or verified app denotes a retry,
    # including partially provisioned bootstrap apps. Never replace its credentials.
    if ($ExistingDeployment -or $Values.Contains('FRONTEND_APP_NAME')) {
        try { return Get-FrontendBasicAuthSecret $Values }
        catch { throw 'Existing frontend credentials could not be retrieved or reused. Verify secret-read permission or securely supply the original FRONTEND_BASIC_AUTH_SECRET. Credentials were not regenerated; existing plaintext passwords cannot be recovered from their hashes.' }
    }
    throw 'A new deployment requires both -Username and -Password, or FRONTEND_BASIC_AUTH_SECRET supplied securely. No credentials were generated and no provisioning was attempted.'
}

function Get-FrontendBasicAuthSecret {
    param([System.Collections.IDictionary]$Values)
    if (-not [string]::IsNullOrEmpty($env:FRONTEND_BASIC_AUTH_SECRET)) {
        Assert-FrontendBasicAuthSecret $env:FRONTEND_BASIC_AUTH_SECRET
        return $env:FRONTEND_BASIC_AUTH_SECRET
    }
    Assert-RetainedTarget $Values
    $appName = Get-RequiredValue $Values 'FRONTEND_APP_NAME'
    $secrets = @(Invoke-AzJson @('containerapp', 'secret', 'list', '--show-values', '--name', $appName,
        '--resource-group', (Get-RequiredValue $Values 'AZURE_RESOURCE_GROUP'), '--subscription', (Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID')) -Operation 'Read retained frontend authentication secret')
    $selected = @($secrets | Where-Object { $_.name -ceq 'frontend-basic-auth' })
    if ($selected.Count -ne 1 -or -not $selected[0].Contains('value')) {
        throw 'The target frontend has no authentication secret. Run Initialize-FrontendBasicAuth in your terminal before deploying.'
    }
    Assert-FrontendBasicAuthSecret $selected[0].value
    return [string]$selected[0].value
}

function Invoke-WithFrontendBasicAuth {
    param([System.Collections.IDictionary]$Values, [scriptblock]$Action, [string]$Secret)
    $hadPrevious = Test-Path Env:FRONTEND_BASIC_AUTH_SECRET
    $previous = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
    try {
        if ($PSBoundParameters.ContainsKey('Secret')) {
            Assert-FrontendBasicAuthSecret $Secret
            $env:FRONTEND_BASIC_AUTH_SECRET = $Secret
        }
        else { $env:FRONTEND_BASIC_AUTH_SECRET = Get-FrontendBasicAuthSecret $Values }
        & $Action
    }
    finally {
        if ($hadPrevious) { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $previous, 'Process') }
        else { Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue }
        $Secret = $null
    }
}

function Get-FrontendAuthMode {
    param([System.Collections.IDictionary]$Values)
    $mode = if ($Values.Contains('FRONTEND_AUTH_MODE') -and -not [string]::IsNullOrEmpty([string]$Values.FRONTEND_AUTH_MODE)) {
        [string]$Values.FRONTEND_AUTH_MODE
    }
    else { 'basic' }
    if ($mode -cnotin @('basic', 'entra')) { throw 'FRONTEND_AUTH_MODE must be basic or entra.' }
    return $mode
}

function Get-FrontendEntraClientSecret {
    param([System.Collections.IDictionary]$Values)
    if (-not [string]::IsNullOrEmpty($env:ENTRA_CLIENT_SECRET)) { return $env:ENTRA_CLIENT_SECRET }
    Assert-RetainedTarget $Values
    $appName = Get-RequiredValue $Values 'FRONTEND_APP_NAME'
    $secrets = @(Invoke-AzJson @('containerapp', 'secret', 'list', '--show-values', '--name', $appName,
        '--resource-group', (Get-RequiredValue $Values 'AZURE_RESOURCE_GROUP'), '--subscription', (Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID')) -Operation 'Read retained frontend Entra provider secret')
    $selected = @($secrets | Where-Object { $_.name -ceq 'microsoft-provider-authentication-secret' })
    if ($selected.Count -ne 1 -or -not $selected[0].Contains('value') -or [string]::IsNullOrEmpty([string]$selected[0].value)) {
        throw 'The target frontend has no Entra provider secret. Enable Entra ID authentication on the app first, or supply ENTRA_CLIENT_SECRET securely in this process. Nothing was deployed.'
    }
    return [string]$selected[0].value
}

function Test-FrontendEntraGuid {
    param([AllowEmptyString()][string]$Value)
    $parsed = [guid]::Empty
    return $Value -cmatch '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z' -and
        [guid]::TryParse($Value, [ref]$parsed) -and $parsed -ne [guid]::Empty
}

function New-FrontendEntraClientSecret {
    param([Parameter(Mandatory)][string]$ClientId, [int]$Months = 6)
    $end = [DateTime]::UtcNow.AddMonths($Months).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    # Failure diagnostics mask stdout because the arguments include 'credential'.
    $result = Invoke-Native -Command az -Arguments @('ad', 'app', 'credential', 'reset', '--id', $ClientId, '--append',
        '--display-name', 'container-apps-auth', '--end-date', $end, '--query', 'password', '--output', 'tsv', '--only-show-errors') `
        -Operation "Create a $Months-month Entra client secret for the frontend"
    $secret = ([string]$result.Output).Trim()
    if ([string]::IsNullOrEmpty($secret) -or $secret.Contains("`n")) { throw 'Azure CLI did not return one Entra client secret; output was suppressed. Nothing was provisioned.' }
    return $secret
}

# Creates (or reuses) this environment's own Entra app registration and returns a
# client secret for the current process only. IDs are saved; the secret never is.
function Initialize-FrontendEntraApplication {
    param([Parameter(Mandatory)][string]$EnvironmentName, [Parameter(Mandatory)][System.Collections.IDictionary]$Values)
    $tenantId = Get-RequiredValue $Values 'AZURE_TENANT_ID'
    if (-not (Test-FrontendEntraGuid $tenantId)) { throw 'AZURE_TENANT_ID must be the tenant GUID for Entra mode.' }
    $displayName = "$EnvironmentName-frontend-auth"
    $clientId = if ($Values.Contains('ENTRA_CLIENT_ID')) { [string]$Values.ENTRA_CLIENT_ID } else { '' }
    $created = $false
    if ($clientId) {
        if (-not (Test-FrontendEntraGuid $clientId)) { throw 'Saved ENTRA_CLIENT_ID is not a GUID. Reconcile the environment before deploying.' }
        $existing = @(Invoke-AzJson @('ad', 'app', 'list', '--app-id', $clientId, '--query', '[].{appId:appId,displayName:displayName}') -Operation 'Read the saved frontend Entra app registration')
        if ($existing.Count -eq 0) { $clientId = '' }
        elseif ($existing.Count -ne 1 -or $existing[0].displayName -cne $displayName) {
            throw "Saved ENTRA_CLIENT_ID does not belong to this environment's app registration ($displayName). It was not reused or changed."
        }
    }
    if (-not $clientId) {
        $application = Invoke-AzJson @('ad', 'app', 'create', '--display-name', $displayName, '--sign-in-audience', 'AzureADMyOrg',
            '--enable-id-token-issuance', 'true', '--query', '{appId:appId}') -Operation 'Create the frontend Entra app registration'
        $clientId = [string]$application.appId
        if (-not (Test-FrontendEntraGuid $clientId)) { throw 'Azure CLI returned an invalid app registration ID. Nothing was provisioned.' }
        $created = $true
        # Save at once so a retry reuses, rather than orphans, this registration.
        Set-AzdValue $EnvironmentName 'ENTRA_CLIENT_ID' $clientId
        Write-Host "Created Entra app registration $displayName ($clientId). Deleting the resource group does not delete it."
    }
    $null = Invoke-Native -Command az -Arguments @('ad', 'app', 'update', '--id', $clientId, '--identifier-uris', "api://$clientId", '--only-show-errors') `
        -Operation 'Set the frontend Entra application ID URI'
    # Sign-in requires the tenant's enterprise application (service principal).
    $principal = Invoke-Native -Command az -Arguments @('ad', 'sp', 'show', '--id', $clientId, '--query', 'id', '--output', 'tsv', '--only-show-errors') `
        -Operation 'Read the frontend Entra enterprise application' -AllowFailure
    if ($principal.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace([string]$principal.Output)) {
        $null = Invoke-Native -Command az -Arguments @('ad', 'sp', 'create', '--id', $clientId, '--output', 'none', '--only-show-errors') `
            -Operation 'Create the frontend Entra enterprise application'
    }
    Set-AzdValue $EnvironmentName 'ENTRA_TENANT_ID' $tenantId
    $Values.ENTRA_CLIENT_ID = $clientId
    $Values.ENTRA_TENANT_ID = $tenantId
    if (-not [string]::IsNullOrEmpty($env:ENTRA_CLIENT_SECRET)) { return $env:ENTRA_CLIENT_SECRET }
    if (-not $created -and $Values.Contains('FRONTEND_APP_NAME')) {
        # Retry/redeploy: keep the secret the running app already uses.
        try { return Get-FrontendEntraClientSecret $Values }
        catch { Write-Warning 'The existing Entra client secret could not be reused; a new 6-month secret will be added.' }
    }
    return New-FrontendEntraClientSecret -ClientId $clientId
}

function Set-FrontendEntraRedirectUri {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Values)
    $clientId = Get-RequiredValue $Values 'ENTRA_CLIENT_ID'
    if (-not (Test-FrontendEntraGuid $clientId)) { throw 'ENTRA_CLIENT_ID must be a GUID.' }
    $frontend = Assert-HttpsEndpoint (Get-RequiredValue $Values 'FRONTEND_URL') 'FRONTEND_URL' '\.azurecontainerapps\.io$'
    $null = Invoke-Native -Command az -Arguments @('ad', 'app', 'update', '--id', $clientId, '--web-redirect-uris',
        "$frontend/.auth/login/aad/callback", '--enable-id-token-issuance', 'true', '--only-show-errors') `
        -Operation 'Register the frontend Entra sign-in callback URL'
    Write-Host "Registered Entra sign-in callback: $frontend/.auth/login/aad/callback"
}

# Supplies the selected frontend mode's secure deployment input only for the action.
# Basic mode forwards an explicit Secret unchanged; Entra mode uses EntraClientSecret
# (or recovers the existing provider secret) and never passes a Basic hash to Bicep.
function Invoke-WithFrontendAuth {
    param([System.Collections.IDictionary]$Values, [scriptblock]$Action, [string]$Secret, [string]$EntraClientSecret)
    if ((Get-FrontendAuthMode $Values) -cne 'entra') {
        if ($PSBoundParameters.ContainsKey('Secret')) { return Invoke-WithFrontendBasicAuth -Values $Values -Secret $Secret -Action $Action }
        return Invoke-WithFrontendBasicAuth -Values $Values -Action $Action
    }
    foreach ($name in @('ENTRA_CLIENT_ID', 'ENTRA_TENANT_ID')) { $null = Get-RequiredValue $Values $name }
    $hadSecret = Test-Path Env:ENTRA_CLIENT_SECRET
    $previousSecret = [Environment]::GetEnvironmentVariable('ENTRA_CLIENT_SECRET', 'Process')
    $hadBasic = Test-Path Env:FRONTEND_BASIC_AUTH_SECRET
    $previousBasic = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
    try {
        $env:ENTRA_CLIENT_SECRET = if ([string]::IsNullOrEmpty($EntraClientSecret)) { Get-FrontendEntraClientSecret $Values } else { $EntraClientSecret }
        Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue
        & $Action
    }
    finally {
        if ($hadSecret) { [Environment]::SetEnvironmentVariable('ENTRA_CLIENT_SECRET', $previousSecret, 'Process') }
        else { Remove-Item Env:ENTRA_CLIENT_SECRET -ErrorAction SilentlyContinue }
        if ($hadBasic) { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $previousBasic, 'Process') }
        $previousSecret = $null
        $previousBasic = $null
    }
}

function Invoke-AppDeploy {
    param([string]$EnvironmentName, [ValidateSet('backend', 'frontend', 'all')][string]$Service = 'all')
    Sync-AppImageSettings $EnvironmentName
    $arguments = if ($Service -ceq 'all') { @('deploy', '--all') } else { @('deploy', $Service) }
    try {
        $deploy = { $null = Invoke-Azd -Arguments ($arguments + @('--environment', $EnvironmentName, '--no-prompt')) -Operation 'Deploy verified applications only' }
        if ($Service -ceq 'backend') { & $deploy }
        else { Invoke-WithFrontendAuth -Values (Get-AzdValues $EnvironmentName) -Action $deploy }
    }
    finally { Sync-AppImageSettings $EnvironmentName }
}

function Assert-ProvidersRegistered {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [switch]$RegisterMissing,
        [ValidateRange(1, 121)][int]$MaxAttempts = 61,
        [ValidateRange(1, 60)][int]$DelaySeconds = 10
    )
    $providers = @(Invoke-AzJson @('provider', 'list', '--subscription', $SubscriptionId) -Operation 'Read provider registration states')
    $required = @('Microsoft.Resources', 'Microsoft.App', 'Microsoft.OperationalInsights', 'Microsoft.ContainerRegistry',
        'Microsoft.Storage', 'Microsoft.CognitiveServices', 'Microsoft.ManagedIdentity')
    $findMissing = {
        param([object[]]$States)
        $required | Where-Object {
            $namespace = $_
            -not @($States | Where-Object { $_.namespace -eq $namespace -and $_.registrationState -eq 'Registered' }).Count
        }
    }
    $missing = @(& $findMissing $providers)
    if (-not $missing.Count) { return }
    if (-not $RegisterMissing) {
        throw "Providers not registered: $($missing -join ', '). Rerun deploy.ps1 with -RegisterProviders to register required providers in subscription $SubscriptionId, or ask a subscription administrator to register them using Azure CLI, PowerShell or the portal. Registration requires subscription-level permissions."
    }
    # Register only this template's allowlisted namespaces in the explicitly selected subscription.
    # Do not reverse a concurrent unregistration or submit duplicate in-progress requests.
    $unregistering = @($providers | Where-Object { $_.namespace -in $required -and $_.registrationState -eq 'Unregistering' })
    if ($unregistering.Count) { throw 'A required provider is being unregistered. Ask a subscription administrator to resolve it before retrying; no registration requests were made.' }
    Write-Host "Provider registration is subscription-wide: $SubscriptionId. Registrations are not undone on deployment failure or teardown."
    foreach ($namespace in $missing) {
        if (@($providers | Where-Object { $_.namespace -eq $namespace -and $_.registrationState -eq 'Registering' }).Count) { continue }
        Write-Host "Requesting registration: $namespace"
        try {
            $result = Invoke-Native -Command az -Arguments @('provider', 'register', '--namespace', $namespace,
                '--subscription', $SubscriptionId, '--only-show-errors', '--output', 'none') -Operation "Register required provider $namespace" -AllowFailure
        }
        catch { throw "Could not request provider registration for $namespace in subscription $SubscriptionId. Check Azure CLI access and subscription permissions; deployment stopped and earlier registration requests were not undone.`n$($_.Exception.Message)" }
        if ($result.ExitCode -ne 0) {
            throw "Provider registration failed for $namespace in subscription $SubscriptionId (exit $($result.ExitCode)). Subscription-level $namespace/register/action permission is required (normally Owner or Contributor); check PIM and Azure Policy. Deployment stopped; earlier registration requests were not undone.$(Get-NativeFailureDetail $result)"
        }
    }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $providers = @(Invoke-AzJson @('provider', 'list', '--subscription', $SubscriptionId) -Operation 'Verify required provider registrations')
        $missing = @(& $findMissing $providers)
        if (-not $missing.Count) {
            Write-Host 'All required resource providers are registered.'
            return
        }
        if (@($providers | Where-Object { $_.namespace -in $required -and $_.registrationState -eq 'Unregistering' }).Count) {
            throw 'A required provider started unregistering while waiting. Deployment stopped; ask a subscription administrator to resolve it. No providers were unregistered by this script.'
        }
        if ($attempt -lt $MaxAttempts) {
            Write-Host "Waiting for provider registration ($attempt/$MaxAttempts): $($missing -join ', ')"
            Wait-BoundedDelay $DelaySeconds
        }
    }
    throw "Timed out waiting for required provider registration: $($missing -join ', '). Deployment stopped before provisioning. Check registration states in subscription $SubscriptionId and rerun; registration requests may still finish in Azure."
}

function Test-PermissionAction {
    param([object[]]$Permissions, [string]$Action)
    foreach ($permission in $Permissions) {
        $allowed = @($permission.actions | Where-Object { $Action -like $_ }).Count -gt 0
        $denied = @($permission.notActions | Where-Object { $Action -like $_ }).Count -gt 0
        if ($allowed -and -not $denied) { return $true }
    }
    return $false
}

function Assert-DeploymentPermissions {
    param([string]$SubscriptionId, [string]$ResourceGroupName, [bool]$GroupExists)
    $scope = "/subscriptions/$SubscriptionId"
    # Subscription-scope azd Bicep deployment and resource-group create/update.
    $subPermissions = Invoke-AzJson @('rest', '--method', 'get', '--url', "https://management.azure.com$scope/providers/Microsoft.Authorization/permissions?api-version=2022-04-01") -Operation 'Read effective subscription permissions'
    # The template declares the group even when it already exists (location/tags are updated).
    $subActions = @('Microsoft.Resources/deployments/write', 'Microsoft.Resources/subscriptions/resourceGroups/write')
    foreach ($action in $subActions) {
        if (-not (Test-PermissionAction @($subPermissions.value) $action)) { throw "Missing effective subscription permission: $action. No permissions are granted automatically." }
    }
    $permissions = $subPermissions
    if ($GroupExists) {
        $permissions = Invoke-AzJson @('rest', '--method', 'get', '--url', "https://management.azure.com$scope/resourceGroups/$ResourceGroupName/providers/Microsoft.Authorization/permissions?api-version=2022-04-01") -Operation 'Read effective resource-group permissions'
    }
    $actions = @('Microsoft.Resources/deployments/write', 'Microsoft.Authorization/roleAssignments/write',
        'Microsoft.App/containerApps/write', 'Microsoft.Storage/storageAccounts/write',
        'Microsoft.CognitiveServices/accounts/write', 'Microsoft.ContainerRegistry/registries/write',
        'Microsoft.OperationalInsights/workspaces/write', 'Microsoft.ManagedIdentity/userAssignedIdentities/write')
    foreach ($action in $actions) {
        if (-not (Test-PermissionAction @($permissions.value) $action)) { throw "Missing effective target-scope permission: $action. Activate PIM/roles manually, then retry." }
    }
}

function Test-OwnedResourceGroup {
    param([System.Collections.IDictionary]$Group, [string]$EnvironmentName)
    return $EnvironmentName -and $Group.Contains('tags') -and $null -ne $Group.tags -and
        $Group.tags['azd-env-name'] -ceq $EnvironmentName -and
        $Group.tags[$script:OwnershipTagName] -ceq $script:OwnershipTagValue
}

function Wait-BoundedDelay {
    param([int]$Seconds)
    [Threading.Tasks.Task]::Delay([TimeSpan]::FromSeconds($Seconds)).GetAwaiter().GetResult()
}

function Initialize-PageIngestionContainer {
    param([System.Collections.IDictionary]$Values, [System.Collections.IDictionary]$Plan, [System.Collections.IDictionary]$Operator)
    if ($Plan.ContainerName -cnotmatch '^cu-pages-[a-f0-9]{24}$' -or $Plan.ContainerName -ceq $Values.AZURE_STORAGE_CONTAINER_NAME) { throw 'Only a new derived-page container can be provisioned.' }
    $scope = (Get-RequiredValue $Values 'AZURE_STORAGE_RESOURCE_ID') + '/blobServices/default/containers/' + $Plan.ContainerName
    $uri = 'https://management.azure.com' + $scope + '?api-version=2023-05-01'
    $subscription = Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID'
    $token = Invoke-Native -Command az -Arguments @('account', 'get-access-token', '--subscription', $subscription, '--resource', 'https://management.azure.com/', '--query', 'accessToken', '--output', 'tsv', '--only-show-errors') -Operation 'Acquire page-container management token'
    $headers = @{ Authorization = 'Bearer ' + $token.Output.Trim() }
    $token = $null
    try {
        $absent = $false
        try { $null = Invoke-RestMethod -Uri $uri -Method GET -Headers $headers -TimeoutSec 60 -MaximumRedirection 0 }
        catch {
            if ($_.Exception.PSObject.Properties['Response'] -and $null -ne $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { $absent = $true }
            else { throw 'Could not verify the new page container; management response suppressed.' }
        }
        if (-not $absent) { throw 'Derived-page container already exists; choose a new index name.' }
        $headers['If-None-Match'] = '*'
        $body = @{ properties = @{ publicAccess = 'None'; metadata = @{ rag_page_index = $Plan.IndexName } } } | ConvertTo-Json -Depth 5 -Compress
        try { $null = Invoke-RestMethod -Uri $uri -Method PUT -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 60 -MaximumRedirection 0 }
        catch { throw 'Could not create the private page container; management response suppressed.' }
    }
    finally { $headers.Clear() }
    $searchName = ([uri](Get-RequiredValue $Values 'AZURE_SEARCH_ENDPOINT')).Host.Split('.')[0]
    $search = Invoke-AzJson @('search', 'service', 'show', '--name', $searchName, '--resource-group', $Values.AZURE_RESOURCE_GROUP, '--subscription', $subscription) -Operation 'Read Search identity for page container'
    $assignments = @(
        @{ Principal = [string]$search.identity.principalId; Type = 'ServicePrincipal'; Role = '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1' }
        @{ Principal = [string]$Operator.PrincipalId; Type = $Operator.PrincipalType; Role = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe' }
    )
    foreach ($assignment in $assignments) {
        $id = [guid]::Empty
        if (-not [guid]::TryParse($assignment.Principal, [ref]$id)) { throw 'Verified principal ID required for page-container roles.' }
        $null = Invoke-AzJson @('role', 'assignment', 'create', '--assignee-object-id', $assignment.Principal, '--assignee-principal-type', $assignment.Type, '--role', $assignment.Role, '--scope', $scope, '--subscription', $subscription) -Operation 'Grant explicit page-container-only role'
    }
    Write-Host 'Private derived-page container and container-scoped Search Reader/operator Contributor created. Existing container/model roles were not changed.'
}

function Invoke-SearchRequest {
    [CmdletBinding()]
    param(
        [System.Collections.IDictionary]$Values,
        [ValidateSet('GET', 'PUT', 'POST')][string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [int[]]$AcceptedStatus = @(),
        [ValidateSet('2026-04-01', '2026-05-01-preview')][string]$ApiVersion = $script:SearchApiVersion,
        [ValidateRange(1, 600)][int]$RequestTimeoutSeconds = 60,
        [ValidateRange(1, 10)][int]$MaxAttempts = 6
    )
    $endpoint = Assert-HttpsEndpoint (Get-RequiredValue $Values 'AZURE_SEARCH_ENDPOINT') 'AZURE_SEARCH_ENDPOINT' '^[a-z0-9-]+\.search\.windows\.net$'
    if ($Path -notmatch '^(indexes|indexers|datasources|skillsets)(/|\(|$)' -or $Path.Contains('?')) { throw 'Invalid Search relative path.' }
    $subscription = Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID'
    $tokenResult = Invoke-Native -Command az -Arguments @('account', 'get-access-token', '--subscription', $subscription,
        '--resource', 'https://search.azure.com', '--query', 'accessToken', '--output', 'tsv', '--only-show-errors') -Operation 'Acquire Search access token'
    $headers = @{ Authorization = 'Bearer ' + $tokenResult.Output.Trim(); Prefer = 'return=representation' }
    $tokenResult = $null
    try {
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            try {
                $request = @{ Uri = "$endpoint/$Path`?api-version=$ApiVersion"; Method = $Method
                    Headers = $headers; TimeoutSec = $RequestTimeoutSeconds; ErrorAction = 'Stop'; MaximumRedirection = 0
                    Verbose = $false; Debug = $false }
                if ($PSBoundParameters.ContainsKey('Body')) {
                    $request.Body = ConvertTo-Json -InputObject $Body -Depth 60 -Compress
                    $request.ContentType = 'application/json; charset=utf-8'
                }
                return Invoke-RestMethod @request
            }
            catch {
                $status = 0
                if ($_.Exception.PSObject.Properties['Response'] -and $null -ne $_.Exception.Response) {
                    $status = [int]$_.Exception.Response.StatusCode
                }
                if ($AcceptedStatus -contains $status) { return @{ AcceptedStatus = $status } }
                if (($status -eq 403 -or $status -eq 429 -or $status -ge 500) -and $attempt -lt $MaxAttempts) {
                    Write-Host "Search returned HTTP $status; bounded retry $attempt/$MaxAttempts (check RBAC/firewall if persistent)."
                    Wait-BoundedDelay ([Math]::Min(30, [int][Math]::Pow(2, $attempt)))
                    continue
                }
                $exception = [InvalidOperationException]::new("Search $Method request failed (HTTP $status). Response/headers suppressed. Verify RBAC, firewall, schema and service availability. Incompatible indexes must be migrated manually; no delete/reset is attempted.")
                $exception.Data['HttpStatus'] = $status
                throw $exception
            }
        }
    }
    finally { $headers.Clear() }
}

function Get-SearchPageRecords {
    param([System.Collections.IDictionary]$Values, [string]$IndexName, [int]$RequestTimeoutSeconds = 60, [switch]$LegacyPageMetadata, [switch]$IncludeContent)
    if ($IndexName -notmatch '^[a-z0-9][a-z0-9-]{0,126}[a-z0-9]$' -or $IndexName.Contains('--')) { throw 'Invalid Search index name.' }
    $records = [Collections.Generic.List[object]]::new()
    $expected = $null
    do {
        $response = Invoke-SearchRequest -Values $Values -Method POST -Path "indexes('$IndexName')/docs/search.post.search" -RequestTimeoutSeconds $RequestTimeoutSeconds -Body @{
            search = '*'; count = $true; top = 1000; skip = $records.Count
            select = $(if ($IncludeContent) { 'chunk_id,parent_id,page_number,page_number_end,content,title,url,category' } elseif ($LegacyPageMetadata) { 'chunk_id,parent_id,page_number' } else { 'chunk_id,parent_id,page_number,page_number_end' })
        }
        $count = $response.'@odata.count'
        if ($null -eq $count -or [long]$count -lt 0 -or [long]$count -gt 100000) { throw 'Page verification requires a valid count of at most 100000 records.' }
        if ($null -eq $expected) { $expected = [long]$count }
        if ([long]$count -ne $expected) { throw 'Search record count changed during page verification. Stop concurrent ingestion and verify again.' }
        $batch = @($response.value)
        foreach ($row in $batch) {
            if ($LegacyPageMetadata) {
                $row = [pscustomobject]@{ chunk_id = $row.chunk_id; parent_id = $row.parent_id; page_number = $row.page_number; page_number_end = $row.page_number }
            }
            $records.Add($row)
        }
        if ($records.Count -gt $expected -or ($batch.Count -eq 0 -and $records.Count -lt $expected)) { throw 'Search returned an incomplete or inconsistent page metadata scan.' }
    } while ($records.Count -lt $expected)
    return $records.ToArray()
}

function Get-IndexerResults {
    param([object]$Status)
    $results = @()
    if ($Status.PSObject.Properties['lastResult'] -and $null -ne $Status.lastResult) { $results += $Status.lastResult }
    if ($Status.PSObject.Properties['executionHistory']) { $results += @($Status.executionHistory) }
    return @($results | Where-Object { $null -ne $_ })
}

function Assert-IndexerIncrementalState {
    param([object]$Status)
    if ($Status.PSObject.Properties['currentState'] -and $null -ne $Status.currentState) {
        $state = $Status.currentState
        if ($state.PSObject.Properties['mode'] -and $state.mode -cne 'indexingAllDocs') { throw 'Indexer has pending reset/resync state; no acceptance permitted.' }
        foreach ($name in @('resetDocumentKeys', 'resetDatasourceDocumentIds', 'resetDocsInitialTrackingState', 'resetDocsFinalTrackingState', 'resyncInitialTrackingState', 'resyncFinalTrackingState')) {
            if ($state.PSObject.Properties[$name] -and $state.$name) { throw 'Indexer has pending selective reset/resync state; no acceptance permitted.' }
        }
    }
    $latest = @(Get-IndexerResults $Status | Sort-Object { ConvertTo-IndexerTimestamp $_.startTime } -Descending | Select-Object -First 1)
    if ($latest.Count -ne 1 -or $latest[0].status -cne 'success') { throw 'Indexer is not in an accepted terminal state.' }
}

function Get-FreshIndexerResult {
    param([object]$Status, [DateTimeOffset]$NotBefore, [DateTimeOffset]$PreviousStart = [DateTimeOffset]::MinValue)
    return @(Get-IndexerResults $Status | Where-Object {
        $_.PSObject.Properties['startTime'] -and $_.startTime -and
        (ConvertTo-IndexerTimestamp $_.startTime) -ge $NotBefore -and
        (ConvertTo-IndexerTimestamp $_.startTime) -gt $PreviousStart
    } | Sort-Object { ConvertTo-IndexerTimestamp $_.startTime } -Descending | Select-Object -First 1)
}

function ConvertTo-IndexerTimestamp {
    param([Parameter(Mandatory)][object]$Value)
    # Newer PowerShell JSON readers may materialize ISO timestamps as DateTime. Do not
    # stringify these (which discards their UTC kind and can introduce local clock skew).
    if ($Value -is [DateTimeOffset]) { return $Value }
    if ($Value -is [DateTime]) { return [DateTimeOffset]$Value }
    return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Wait-IndexerIdle {
    param([System.Collections.IDictionary]$Values, [string]$Name, [DateTimeOffset]$Deadline, [int]$RequestTimeoutSeconds = 60)
    do {
        $status = Invoke-SearchRequest -Values $Values -Path "indexers('$Name')/search.status" -AcceptedStatus @(404) -RequestTimeoutSeconds $RequestTimeoutSeconds
        if ($status -is [System.Collections.IDictionary] -and $status.Contains('AcceptedStatus')) { return }
        $running = @(Get-IndexerResults $status | Where-Object { $_.status -eq 'inProgress' }).Count -gt 0
        if (-not $running) { return }
        Write-Host 'Waiting for the existing indexer execution before updating its resources.'
        Wait-BoundedDelay 10
    } while ([DateTimeOffset]::UtcNow -lt $Deadline)
    throw 'Indexer is still running after the polling deadline. See scripts/README.md for status/run recovery; no reset was performed.'
}

function Assert-StorageFirewall {
    param([System.Collections.IDictionary]$Values)
    $mode = if ($Values.Contains('STORAGE_NETWORK_ACCESS')) { Get-RequiredValue $Values 'STORAGE_NETWORK_ACCESS' } else { 'identity' }
    if ($mode -cnotin @('identity', 'restricted')) { throw 'STORAGE_NETWORK_ACCESS must be identity or restricted.' }
    $storage = Invoke-AzJson @('storage', 'account', 'show', '--ids', (Get-RequiredValue $Values 'AZURE_STORAGE_RESOURCE_ID'),
        '--subscription', (Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID')) -Operation 'Read Storage firewall configuration'
    if ($storage.publicNetworkAccess -cne 'Enabled') { throw 'Storage public access is not enabled. Use an explicitly authorized network path; the script never changes firewall rules.' }
    foreach ($name in @('allowBlobPublicAccess', 'allowSharedKeyAccess')) {
        if (-not $storage.Contains($name) -or $storage[$name] -isnot [bool] -or $storage[$name]) {
            throw 'Storage must explicitly disable anonymous Blob access and shared-key authentication. No settings were changed.'
        }
    }
    $expectedAction = if ($mode -ceq 'restricted') { 'Deny' } else { 'Allow' }
    if ($storage.networkRuleSet.defaultAction -cne $expectedAction) {
        throw 'Storage firewall disagrees with STORAGE_NETWORK_ACCESS. Apply the reviewed infrastructure before uploading; no settings were changed.'
    }
    if ($storage.networkRuleSet.defaultAction -eq 'Deny') {
        $operatorCidr = ConvertTo-NormalizedCidr (Get-RequiredValue $Values 'ALLOWED_FRONTEND_IP_CIDR')
        $requiredCidrs = @($operatorCidr)
        if ($operatorCidr.EndsWith('/31')) {
            # Storage rejects /31 notation; Bicep expands it into the two /32 hosts.
            $octets = $operatorCidr.Split('/')[0].Split('.')
            $requiredCidrs = @($octets -join '.') + @(($octets[0..2] -join '.') + '.' + ([int]$octets[3] + 1))
            $requiredCidrs = @($requiredCidrs | ForEach-Object { $_ + '/32' })
        }
        foreach ($requiredCidr in $requiredCidrs) {
            $matching = @($storage.networkRuleSet.ipRules | Where-Object {
                $rule = [string]$_.ipAddressOrRange
                if (-not $rule.Contains('/')) { $rule += '/32' }
                $_.action -eq 'Allow' -and (Test-CidrContains $rule $requiredCidr)
            })
            if (-not $matching.Count) { throw 'Storage firewall does not cover ALLOWED_FRONTEND_IP_CIDR. Ask the infrastructure owner to permit the operator network; no public IP lookup or firewall change is performed.' }
        }
    }
}

function Invoke-LocalTool {
    param([string]$Command, [string[]]$Arguments, [string]$Operation)
    Assert-Command $Command
    # Avoid selecting npm.ps1 and introducing a separate unsigned-script policy dependency.
    if ($Command -eq 'npm' -and $env:OS -eq 'Windows_NT') { $Command = 'npm.cmd' }
    # Validation/dependency tool output is not an Azure credential response; preserve diagnostics.
    $PSNativeCommandUseErrorActionPreference = $false
    $global:LASTEXITCODE = -1
    & $Command @Arguments
    if ($global:LASTEXITCODE -ne 0) { throw "$Operation failed (exit $global:LASTEXITCODE)." }
}

function Assert-RetainedTarget {
    param([System.Collections.IDictionary]$Values)
    foreach ($name in @('AZURE_RESOURCE_GROUP', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID')) {
        $value = Get-RequiredValue $Values $name
        $pin = 'RAG_TARGET_' + $name
        if ($Values.Contains($pin) -and $Values[$pin] -ine $value) { throw "Environment target $name differs from its retained marker. Refusing an operation on a repointed environment." }
    }
    if ($Values.Contains('AZURE_STORAGE_RESOURCE_ID')) {
        $id = [string]$Values.AZURE_STORAGE_RESOURCE_ID
        $prefix = "/subscriptions/$($Values.AZURE_SUBSCRIPTION_ID)/resourceGroups/$($Values.AZURE_RESOURCE_GROUP)/providers/Microsoft.Storage/storageAccounts/"
        if (-not $id.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
            $id.Substring($prefix.Length) -cne (Get-RequiredValue $Values 'AZURE_STORAGE_ACCOUNT_NAME')) {
            throw 'Storage resource ID/account does not belong to the selected subscription/resource group.'
        }
    }
}

function Invoke-StorageCli {
    param([string[]]$Arguments, [string]$Operation)
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $result = Invoke-Native -Command az -Arguments ($Arguments + @('--only-show-errors', '--output', 'json')) -Operation $Operation -AllowFailure
        if ($result.ExitCode -eq 0) {
            if ([string]::IsNullOrWhiteSpace($result.Output)) { return $null }
            try { return ConvertFrom-Json -InputObject $result.Output -AsHashtable }
            catch { throw "$Operation returned invalid JSON. Raw output was suppressed." }
        }
        if ($result.Contains('AuthenticationFailed') -and $result.AuthenticationFailed) {
            throw (New-AzureCliAuthenticationException "$Operation failed because Azure CLI authentication is unavailable. This is not a transient Storage/RBAC propagation failure; no Storage retry was attempted. Retry with the saved resolved deployment configuration after fixing OIDC authentication.$(Get-NativeFailureDetail $result)")
        }
        # Only authentication markers are classified; raw CLI output is never printed.
        # Retry conservatively for RBAC propagation, throttling and 5xx; other errors also
        # remain bounded. ETag/if-none-match prevent retries from clobbering concurrent writers.
        if ($attempt -eq 6) { throw "$Operation failed after six bounded attempts. Check Storage RBAC, firewall, concurrency preconditions and service availability.$(Get-NativeFailureDetail $result)" }
        Write-Host "Storage operation not ready; bounded retry $attempt/6."
        Wait-BoundedDelay ([Math]::Min(30, [int][Math]::Pow(2, $attempt)))
    }
}