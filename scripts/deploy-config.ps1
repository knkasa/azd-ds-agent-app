#requires -Version 7.0
# Configuration helpers only. Loading this file performs no Azure operations.
function Get-DeploymentFileEnvironmentMap {
    param([switch]$ExcludeLegacySearch)
    # Keep ConfigPath's legacy schema unchanged. Capture all non-secret runtime knobs
    # consumed by root/service templates so retries also work on a fresh runner.
    $map = [ordered]@{}
    foreach ($key in $script:ConfigEnvironmentMap.Keys) { $map[$key] = $script:ConfigEnvironmentMap[$key] }
    $extra = [ordered]@{
        searchIndexName = 'AZURE_SEARCH_INDEX_NAME'; searchQueryMode = 'SEARCH_QUERY_MODE'
        semanticRankerEnabled = 'SEMANTIC_RANKER_ENABLED'; semanticConfiguration = 'SEARCH_SEMANTIC_CONFIGURATION'
        semanticScoreThreshold = 'SEMANTIC_SCORE_THRESHOLD'; maxRetrievedDocuments = 'MAX_RETRIEVED_DOCUMENTS'
        maxPagesPerDocument = 'MAX_PAGES_PER_DOCUMENT'; pdfPreviewEnabled = 'PDF_PREVIEW_ENABLED'
        preserveFoundryProjectAssociation = 'PRESERVE_FOUNDRY_PROJECT_ASSOCIATION'
        additionalStorageIpCidrs = 'ADDITIONAL_STORAGE_IP_CIDRS'
        frontendAuthMode = 'FRONTEND_AUTH_MODE'
        contentUnderstandingModelName = 'CONTENT_UNDERSTANDING_MODEL_NAME'
        contentUnderstandingModelDeploymentName = 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME'
    }
    foreach ($key in $extra.Keys) { $map[$key] = $extra[$key] }
    if ($ExcludeLegacySearch) {
        foreach ($key in @('searchSku', 'searchIndexName', 'searchQueryMode', 'semanticRankerEnabled',
            'semanticConfiguration', 'semanticScoreThreshold', 'maxRetrievedDocuments', 'maxPagesPerDocument')) {
            $map.Remove($key)
        }
    }
    return $map
}

function Read-DeploymentConfig {
    param([string]$Path, [System.Collections.IDictionary]$Overrides = @{})
    $path = if ([IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $script:RepositoryRoot $Path }
    try { $text = Get-Content -LiteralPath $path -Raw -ErrorAction Stop }
    catch { throw "Cannot read ConfigFile '$path'. Supply an existing deployment JSON file." }
    try { $document = [System.Text.Json.JsonDocument]::Parse($text) }
    catch { throw 'ConfigFile must contain valid JSON.' }
    $aliases = @{}
    $map = Get-DeploymentFileEnvironmentMap
    foreach ($key in $map.Keys) {
        $aliases[$key] = $key
        $aliases[$map[$key]] = $key
    }
    foreach ($key in @('RegisterProviders', 'AllowExistingResourceGroup', 'AutoGenerateNames', 'ModelsVerified', 'DeploymentId', 'ResolvedConfiguration', 'ProvisionPageContainer')) { $aliases[$key] = $key }
    $config = @{}
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'ConfigFile must contain a JSON object.' }
        foreach ($property in $document.RootElement.EnumerateObject()) {
            if (-not $aliases.ContainsKey($property.Name)) { throw "Unknown ConfigFile setting '$($property.Name)'. Credentials, tokens and secrets are not allowed." }
            $key = $aliases[$property.Name]
            if ($config.ContainsKey($key)) { throw "Duplicate ConfigFile setting '$key' (including aliases)." }
            $element = $property.Value
            if ($key -in @('RegisterProviders', 'AllowExistingResourceGroup', 'AutoGenerateNames', 'ModelsVerified', 'ResolvedConfiguration', 'ProvisionPageContainer', 'semanticRankerEnabled', 'pdfPreviewEnabled', 'preserveFoundryProjectAssociation')) {
                if ($element.ValueKind -notin @([System.Text.Json.JsonValueKind]::True, [System.Text.Json.JsonValueKind]::False)) { throw "$key must be a JSON boolean." }
                $config[$key] = $element.GetBoolean()
            }
            elseif ($key -in @('chatModelCapacity', 'embeddingModelCapacity', 'embeddingDimensions', 'containerMinReplicas', 'containerMaxReplicas', 'maxRetrievedDocuments', 'maxPagesPerDocument')) {
                if ($element.ValueKind -notin @([System.Text.Json.JsonValueKind]::Number, [System.Text.Json.JsonValueKind]::String)) { throw "$key must be an integer." }
                $config[$key] = $element.ToString()
            }
            else {
                if ($element.ValueKind -ne [System.Text.Json.JsonValueKind]::String) { throw "$key must be a JSON string." }
                $config[$key] = $element.GetString()
                if ($config[$key] -cne $config[$key].Trim() -or $config[$key] -match '[\x00-\x1f\x7f]') { throw "$key must not contain surrounding whitespace or control characters; values are never silently trimmed." }
            }
        }
    }
    finally { $document.Dispose() }
    foreach ($key in @('EnvironmentName', 'ResourceGroupName', 'SubscriptionId', 'Location', 'RegisterProviders', 'AllowExistingResourceGroup', 'ProvisionPageContainer')) {
        if ($key -in $Overrides.Keys) { $config[$key] = if ($key -in @('RegisterProviders', 'AllowExistingResourceGroup', 'ProvisionPageContainer')) { [bool]$Overrides[$key] } else { [string]$Overrides[$key] } }
    }
    foreach ($key in @('RegisterProviders', 'AllowExistingResourceGroup', 'AutoGenerateNames', 'ResolvedConfiguration', 'ProvisionPageContainer')) { if (-not $config.ContainsKey($key)) { $config[$key] = $false } }
    foreach ($key in @('contentUnderstandingModelName', 'contentUnderstandingModelDeploymentName')) {
        if ($config.ContainsKey($key) -and $config[$key] -ne '' -and $config[$key] -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') {
            throw "$key must be 1-128 letters, digits, dots, underscores or hyphens, starting with a letter or digit."
        }
    }
    if (-not $config.ContainsKey('ModelsVerified') -or -not $config.ModelsVerified) {
        throw 'ConfigFile requires ModelsVerified: true to acknowledge model selection, regional availability, quota and costs without a prompt.'
    }
    foreach ($key in @('subscriptionId', 'location', 'chatModelName', 'chatModelVersion')) {
        if (-not $config.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config[$key])) { throw "Missing ConfigFile setting $key. Noninteractive deployment never prompts." }
    }
    $guid = [guid]::Empty
    if (-not [guid]::TryParse($config.subscriptionId, [ref]$guid)) { throw 'SubscriptionId must be a GUID.' }
    if ($config.location -cnotmatch '\A[a-z0-9]+\z') { throw 'Location must be a lowercase Azure location code.' }
    # Keep environment/DeploymentId naming unchanged. New resource groups use the
    # app prefix; all generated fields still share one suffix and UTC minute.
    # Explicit names and resolved retries retain their original resource groups.
    $suffix = if ($config.AutoGenerateNames) { [guid]::NewGuid().ToString('N').Substring(0, 8) } else { '' }
    $timestamp = if ($config.AutoGenerateNames) { [DateTime]::UtcNow.ToString('yyyyMMddHHmm', [Globalization.CultureInfo]::InvariantCulture) } else { '' }
    foreach ($entry in @(@('environmentName', 'env-'), @('resourceGroupName', 'rg-nakatsukasa-ds-app-'), @('DeploymentId', 'tg-dial-temp-'))) {
        $key = $entry[0]
        if (-not $config.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config[$key])) {
            if (-not $config.AutoGenerateNames) { throw "Missing ConfigFile setting $key. Supply it explicitly or set AutoGenerateNames: true." }
            $config[$key] = $entry[1] + $suffix + $(if ($key -ne 'environmentName') { "-$timestamp" } else { '' })
        }
    }
    if ($config.environmentName -cnotmatch '\A[a-zA-Z][a-zA-Z0-9-]{0,39}\z') { throw 'Invalid EnvironmentName in ConfigFile.' }
    if ($config.resourceGroupName -notmatch '\A[\p{L}\p{N}_().-]{1,90}\z' -or $config.resourceGroupName.EndsWith('.')) { throw 'Invalid ResourceGroupName in ConfigFile.' }
    # Retain legacy explicit/saved tags so existing deployments are not renamed.
    if ($config.DeploymentId -cnotmatch '\Atg-(?:[a-f0-9]{8}|dial-temp-[a-f0-9]{8}-[0-9]{12})\z') { throw 'DeploymentId must be tg-dial-temp-<eight lowercase hexadecimal characters>-<YYYYMMDDhhmm> (UTC), or the legacy tg-<eight lowercase hexadecimal characters>.' }
    if ($config.DeploymentId.StartsWith('tg-dial-temp-', [StringComparison]::Ordinal)) {
        $tagTimestamp = [DateTime]::MinValue
        $timestampText = $config.DeploymentId.Substring($config.DeploymentId.Length - 12)
        if (-not [DateTime]::TryParseExact($timestampText, 'yyyyMMddHHmm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$tagTimestamp) -or
            $tagTimestamp.ToString('yyyyMMddHHmm', [Globalization.CultureInfo]::InvariantCulture) -cne $timestampText) { throw 'DeploymentId must contain a valid UTC timestamp in YYYYMMDDhhmm format.' }
    }
    $config.AutoGenerateNames = $false
    return $config
}

function Save-ResolvedDeploymentConfig {
    param([System.Collections.IDictionary]$Config, [System.Collections.IDictionary]$Values)
    # Deliberate allowlist: never serialize process credentials or arbitrary azd outputs.
    $resolved = @{}
    $map = Get-DeploymentFileEnvironmentMap -ExcludeLegacySearch
    foreach ($key in $map.Keys) {
        $name = $map[$key]
        if ($Values.Contains($name)) {
            $resolved[$key] = if ($key -in @('semanticRankerEnabled', 'pdfPreviewEnabled', 'preserveFoundryProjectAssociation')) { [bool]::Parse([string]$Values[$name]) } else { [string]$Values[$name] }
        }
    }
    foreach ($key in @('RegisterProviders', 'AllowExistingResourceGroup', 'ModelsVerified', 'DeploymentId', 'ProvisionPageContainer')) { $resolved[$key] = $Config[$key] }
    $resolved.AutoGenerateNames = $false
    # A retry remains an existing deployment attempt even if its first run failed
    # before creating an azd environment or storing the frontend Secret in Azure.
    $resolved.ResolvedConfiguration = $true
    $directory = Join-Path $script:RepositoryRoot 'config/resolved'
    $null = [IO.Directory]::CreateDirectory($directory)
    if ((Get-Item -LiteralPath $directory).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Resolved configuration directory must not be a link.' }
    $path = Join-Path $directory ("{0}-{1}.json" -f $Values.AZURE_ENV_NAME, [guid]::NewGuid().ToString('N'))
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($resolved | ConvertTo-Json -Depth 5) + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
    }
    finally { $stream.Dispose() }
    Write-Host "Resolved deployment configuration: $path"
    return $path
}

function Assert-RequestedChatModel {
    param([System.Collections.IDictionary]$Values)
    $name = Get-RequiredValue $Values 'CHAT_MODEL_NAME'
    $version = Get-RequiredValue $Values 'CHAT_MODEL_VERSION'
    $location = Get-RequiredValue $Values 'AZURE_LOCATION'
    $sku = Get-RequiredValue $Values 'CHAT_MODEL_SKU'
    try {
        $models = @(Invoke-AzJson @('cognitiveservices', 'model', 'list', '--location', $location,
            '--subscription', (Get-RequiredValue $Values 'AZURE_SUBSCRIPTION_ID')) -Operation 'Check exact requested chat model/version availability')
    }
    catch { throw "Could not verify requested chat model '$name' version '$version' in '$location'. No substitution or provisioning was attempted.`n$($_.Exception.Message)" }
    $matches = @($models | Where-Object {
        $_.model.format -ceq 'OpenAI' -and $_.model.name -ceq $name -and $_.model.version -ceq $version
    })
    if (-not $matches.Count) { throw "Requested chat model '$name' version '$version' is unavailable in '$location' for this subscription. No other model/version will be substituted." }
    $skus = @($matches | ForEach-Object { if ($_.model.Contains('skus')) { $_.model.skus } })
    if ($skus.Count -and -not @($skus | Where-Object { $_.name -ceq $sku }).Count) { throw "Requested chat model '$name' version '$version' does not support SKU '$sku' in '$location'. No substitution will be made." }
    Write-Host "Verified catalog entry: chat model=$name; version=$version; location=$location; SKU=$sku. Quota/capacity is still enforced by Azure provisioning."
}