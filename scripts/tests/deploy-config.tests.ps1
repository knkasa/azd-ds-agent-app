#requires -Version 7.0
<#
Offline deployment configuration regressions. Only temporary fixtures are written,
and finally removes them. No Azure, azd, Python, network or installation is invoked.
The orchestration tests execute the real deploy AST's MOCKED BODY ONLY, never the
deployment script. A command-empty runspace exposes explicit mocks and pure cmdlets;
only the three exact dot-sources are removed. Child scripts are never executed.
Resolved-file I/O is tested directly against a temporary repository, not the checkout.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../common.ps1')
. (Join-Path $PSScriptRoot '../deploy-config.ps1')
$deployConfigTestRoot = $script:RepositoryRoot
$script:deployConfigTestState = @{
    Assertions = 0; Scenarios = 0; Failures = [Collections.Generic.List[string]]::new()
    Violations = [Collections.Generic.List[string]]::new(); Prompts = 0
    Calls = [Collections.Generic.List[object]]::new(); Mode = ''; Catalog = @(); ReadFailure = $false
    Subscription = '11111111-2222-3333-4444-555555555555'
    Principal = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    Tenant = '99999999-8888-7777-6666-555555555555'
    AccountType = 'user'; AccountState = 'Enabled'; ObjectId = ''; Accessible = $true
    HostMessages = [Collections.Generic.List[string]]::new()
    # Format-shaped test strings only: these are not usable bcrypt credentials.
    AuthFixtures = @{
        CallerSecret = 'synthetic-caller:$2b$12$' + ('A' * 53)
        RecoveredSecret = 'synthetic-recovered:$2y$12$' + ('B' * 53)
        InvalidEnvironmentSecret = 'synthetic-invalid-environment-secret'
        Explicit = @{
            Username = 'synthetic-explicit'; Password = 'synthetic-password-never-use'
            Secret = 'synthetic-explicit:$2b$12$' + ('C' * 53)
        }
        EntraSecret = 'synthetic-entra-provider-secret-never-use'
    }
}
# Independent extension contract: do not derive expected loader/saver keys from
# the production mapper (which would hide a dropped setting on a fresh runner).
$deployConfigRuntimeMap = [ordered]@{
    searchIndexName = 'AZURE_SEARCH_INDEX_NAME'; searchQueryMode = 'SEARCH_QUERY_MODE'
    semanticRankerEnabled = 'SEMANTIC_RANKER_ENABLED'; semanticConfiguration = 'SEARCH_SEMANTIC_CONFIGURATION'
    semanticScoreThreshold = 'SEMANTIC_SCORE_THRESHOLD'; maxRetrievedDocuments = 'MAX_RETRIEVED_DOCUMENTS'
    maxPagesPerDocument = 'MAX_PAGES_PER_DOCUMENT'; pdfPreviewEnabled = 'PDF_PREVIEW_ENABLED'
    preserveFoundryProjectAssociation = 'PRESERVE_FOUNDRY_PROJECT_ASSOCIATION'
    additionalStorageIpCidrs = 'ADDITIONAL_STORAGE_IP_CIDRS'
    frontendAuthMode = 'FRONTEND_AUTH_MODE'
}
$deployConfigRuntimeBooleans = @('semanticRankerEnabled', 'pdfPreviewEnabled', 'preserveFoundryProjectAssociation')
$deployConfigLegacySearchKeys = @('searchSku', 'searchIndexName', 'searchQueryMode', 'semanticRankerEnabled',
    'semanticConfiguration', 'semanticScoreThreshold', 'maxRetrievedDocuments', 'maxPagesPerDocument')
$deployConfigActiveRuntimeKeys = @('pdfPreviewEnabled', 'preserveFoundryProjectAssociation', 'additionalStorageIpCidrs', 'frontendAuthMode')
function Assert-DeployConfigTest {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Deployment config assertion failed: $Message" }
    $script:deployConfigTestState.Assertions++
}
function Invoke-DeployConfigCase {
    param([string]$Name, [scriptblock]$Action)
    $script:deployConfigTestState.Scenarios++
    $script:deployConfigTestState.Calls.Clear()
    $script:deployConfigTestState.Violations.Clear()
    $script:deployConfigTestState.HostMessages.Clear()
    try {
        $deployConfigCaseOutput = @(& $Action *>&1)
        Assert-DeployConfigTest ($deployConfigCaseOutput.Count -eq 0) 'cases emit no raw output or diagnostics'
        foreach ($deployConfigPrivateValue in @('synthetic-credential-canary', 'synthetic-never-persist', $script:deployConfigTestState.AuthFixtures.Explicit.Username, $script:deployConfigTestState.AuthFixtures.Explicit.Password)) {
            Assert-DeployConfigTest (-not ($script:deployConfigTestState.HostMessages -join "`n").Contains($deployConfigPrivateValue)) 'direct helper output contains no credential fixtures'
        }
        Assert-DeployConfigTest ($script:deployConfigTestState.Violations.Count -eq 0) 'no forbidden boundary was attempted, even inside a caught exception'
        Assert-DeployConfigTest ($script:deployConfigTestState.Prompts -eq 0) 'no interactive prompt was attempted'
    }
    catch {
        # Never render an unexpected exception: it may contain a rejected input.
        $script:deployConfigTestState.Failures.Add($Name)
        Write-Warning "FAIL: $Name"
    }
}
function Assert-DeployConfigThrows {
    param([scriptblock]$Action, [string]$Pattern)
    $deployConfigCaughtMessage = ''
    try { $null = & $Action } catch { $deployConfigCaughtMessage = $_.Exception.Message }
    Assert-DeployConfigTest (-not [string]::IsNullOrWhiteSpace($deployConfigCaughtMessage)) "expected failure matching $Pattern"
    Assert-DeployConfigTest ($deployConfigCaughtMessage -match $Pattern) 'failure matches the expected non-secret guidance'
    Assert-DeployConfigTest ($deployConfigCaughtMessage -notmatch 'synthetic-credential-canary|synthetic-never-persist') 'validation errors never echo a credential fixture value'
}
function Stop-DeployConfigBoundary {
    param([string]$Message)
    $script:deployConfigTestState.Violations.Add($Message)
    throw "Forbidden test boundary: $Message"
}
function Invoke-Native { Stop-DeployConfigBoundary 'external process' }
function Invoke-Azd { Stop-DeployConfigBoundary 'azd process' }
function Write-Host { param([string]$Object) $script:deployConfigTestState.HostMessages.Add($Object) }
function Read-Host { $script:deployConfigTestState.Prompts++; Stop-DeployConfigBoundary 'Read-Host' }
function Read-RequiredInput { $script:deployConfigTestState.Prompts++; Stop-DeployConfigBoundary 'Read-RequiredInput' }
function Invoke-AzJson {
    param([string[]]$Arguments, [string]$Operation)
    $script:deployConfigTestState.Calls.Add(@{ Arguments = $Arguments; Operation = $Operation })
    $deployConfigCommandText = $Arguments -join '|'
    if ($script:deployConfigTestState.Mode -ceq 'catalog') {
        $deployConfigExpected = 'cognitiveservices|model|list|--location|japaneast|--subscription|' + $script:deployConfigTestState.Subscription
        if ($deployConfigCommandText -cne $deployConfigExpected) { Stop-DeployConfigBoundary 'only the exact scoped model catalog read is allowed' }
        if ($script:deployConfigTestState.ReadFailure) { throw 'Synthetic catalog read failure.' }
        return $script:deployConfigTestState.Catalog
    }
    if ($script:deployConfigTestState.Mode -ceq 'principal') {
        switch -CaseSensitive ($deployConfigCommandText) {
            'account|list' {
                if ($script:deployConfigTestState.Accessible) { return @{ id = $script:deployConfigTestState.Subscription; state = $script:deployConfigTestState.AccountState } }
                return @()
            }
            ('account|show|--subscription|' + $script:deployConfigTestState.Subscription) {
                return @{ user = @{ type = $script:deployConfigTestState.AccountType; name = 'synthetic-client-id' }; tenantId = $script:deployConfigTestState.Tenant }
            }
            'ad|signed-in-user|show|--query|{id:id}' { return @{ id = $script:deployConfigTestState.ObjectId } }
            'ad|sp|show|--id|synthetic-client-id|--query|{id:id}' { return @{ id = $script:deployConfigTestState.ObjectId } }
            default { Stop-DeployConfigBoundary 'unscoped principal read, login or unexpected Azure command' }
        }
        return
    }
    Stop-DeployConfigBoundary 'unconfigured Azure read'
}
function New-DeployConfigFixture {
    return @{
        SubscriptionId = $script:deployConfigTestState.Subscription; Location = 'japaneast'
        CHAT_MODEL_NAME = 'gpt-5.4-mini'; CHAT_MODEL_VERSION = '2026-03-17'
        RegisterProviders = $true; AutoGenerateNames = $true; ModelsVerified = $true
    }
}
function Write-DeployConfigFixture {
    param([object]$Value, [string]$Raw, [switch]$UseRaw)
    $deployConfigFixturePath = Join-Path $script:RepositoryRoot 'config/input.json'
    $deployConfigFixtureText = if ($UseRaw) { $Raw } else { ConvertTo-Json -InputObject $Value -Depth 20 }
    [IO.File]::WriteAllText($deployConfigFixturePath, $deployConfigFixtureText, [Text.UTF8Encoding]::new($false))
    return $deployConfigFixturePath
}
function ConvertTo-DeployConfigValues {
    param([System.Collections.IDictionary]$Config)
    $deployConfigMappedValues = @{}
    $deployConfigFileMap = Get-DeploymentFileEnvironmentMap
    foreach ($deployConfigMappedKey in $deployConfigFileMap.Keys) {
        if ($Config.Contains($deployConfigMappedKey)) { $deployConfigMappedValues[$deployConfigFileMap[$deployConfigMappedKey]] = [string]$Config[$deployConfigMappedKey] }
    }
    return $deployConfigMappedValues
}
function New-DeployConfigRuntimeDefaults {
    return @{
        AZURE_SEARCH_INDEX_NAME = 'pdf-rag'; SEARCH_QUERY_MODE = 'hybrid'; SEMANTIC_RANKER_ENABLED = 'true'
        SEARCH_SEMANTIC_CONFIGURATION = 'default-semantic'; SEMANTIC_SCORE_THRESHOLD = '2.0'
        MAX_RETRIEVED_DOCUMENTS = '3'; MAX_PAGES_PER_DOCUMENT = '5'; PDF_PREVIEW_ENABLED = 'false'
        PRESERVE_FOUNDRY_PROJECT_ASSOCIATION = 'false'; ADDITIONAL_STORAGE_IP_CIDRS = ''
        FRONTEND_AUTH_MODE = 'basic'
    }
}
function New-DeployConfigCatalogEntry {
    param([string]$Name = 'gpt-5.4-mini', [string]$Version = '2026-03-17', [string]$Format = 'OpenAI', [string[]]$Skus = @('GlobalStandard'))
    return @{ model = @{ format = $Format; name = $Name; version = $Version; skus = @($Skus | ForEach-Object { @{ name = $_ } }) } }
}
function Assert-DeployConfigGeneratedNames {
    param(
        [System.Collections.IDictionary]$Config, [datetime]$BeforeUtc, [datetime]$AfterUtc,
        [string[]]$GeneratedKeys = @('environmentName', 'resourceGroupName', 'DeploymentId')
    )
    $deployConfigGeneratedPatterns = @{
        environmentName = '\Aenv-(?<suffix>[a-f0-9]{8})\z'
        resourceGroupName = '\Arg-nakatsukasa-ds-app-(?<suffix>[a-f0-9]{8})-(?<timestamp>[0-9]{12})\z'
        DeploymentId = '\Atg-dial-temp-(?<suffix>[a-f0-9]{8})-(?<timestamp>[0-9]{12})\z'
    }
    $deployConfigGeneratedSuffix = ''; $deployConfigGeneratedStamp = ''
    # Floor both bounds to UTC minutes, allowing a read to cross a minute/day boundary.
    $deployConfigEarliestMinute = $BeforeUtc.AddTicks(-($BeforeUtc.Ticks % [TimeSpan]::TicksPerMinute))
    $deployConfigLatestMinute = $AfterUtc.AddTicks(-($AfterUtc.Ticks % [TimeSpan]::TicksPerMinute))
    foreach ($deployConfigGeneratedKey in $GeneratedKeys) {
        $deployConfigGeneratedMatch = [regex]::Match($Config[$deployConfigGeneratedKey], $deployConfigGeneratedPatterns[$deployConfigGeneratedKey])
        Assert-DeployConfigTest $deployConfigGeneratedMatch.Success "generated $deployConfigGeneratedKey matches the exact lowercase-hex naming contract"
        $deployConfigGeneratedLength = switch -CaseSensitive ($deployConfigGeneratedKey) {
            'environmentName' { 12 }
            'resourceGroupName' { 43 }
            'DeploymentId' { 34 }
        }
        Assert-DeployConfigTest ($Config[$deployConfigGeneratedKey].Length -eq $deployConfigGeneratedLength) "generated $deployConfigGeneratedKey has the exact length"
        if (-not $deployConfigGeneratedSuffix) { $deployConfigGeneratedSuffix = $deployConfigGeneratedMatch.Groups['suffix'].Value }
        Assert-DeployConfigTest ($deployConfigGeneratedMatch.Groups['suffix'].Value -ceq $deployConfigGeneratedSuffix) 'all generated fields share one eight-lowercase-hex invocation suffix'
        if ($deployConfigGeneratedKey -ceq 'environmentName') { continue }
        if (-not $deployConfigGeneratedStamp) { $deployConfigGeneratedStamp = $deployConfigGeneratedMatch.Groups['timestamp'].Value }
        Assert-DeployConfigTest ($deployConfigGeneratedMatch.Groups['timestamp'].Value -ceq $deployConfigGeneratedStamp) 'generated RG and DeploymentId share the exact same UTC minute stamp'
        $deployConfigGeneratedUtc = [datetime]::MinValue
        $deployConfigTimestampValid = [datetime]::TryParseExact(
            $deployConfigGeneratedMatch.Groups['timestamp'].Value, 'yyyyMMddHHmm', [Globalization.CultureInfo]::InvariantCulture,
            ([Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal), [ref]$deployConfigGeneratedUtc
        )
        Assert-DeployConfigTest $deployConfigTimestampValid 'generated timestamp is a valid invariant calendar date and 24-hour minute, without seconds'
        Assert-DeployConfigTest ($deployConfigGeneratedUtc.Kind -eq [DateTimeKind]::Utc -and $deployConfigGeneratedUtc -ge $deployConfigEarliestMinute -and $deployConfigGeneratedUtc -le $deployConfigLatestMinute) 'generated timestamp is bounded by the UTC minutes immediately before and after the read'
    }
}

$deployConfigTemporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('deploy-config-tests-' + [guid]::NewGuid().ToString('N'))
$deployConfigHadSecret = Test-Path Env:FRONTEND_BASIC_AUTH_SECRET
$deployConfigPreviousSecret = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
$deployConfigHadCI = Test-Path Env:CI
$deployConfigPreviousCI = [Environment]::GetEnvironmentVariable('CI', 'Process')
try {
    $null = [IO.Directory]::CreateDirectory((Join-Path $deployConfigTemporaryRoot 'repository/config'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $deployConfigTemporaryRoot 'unrelated working directory'))
    $script:RepositoryRoot = Join-Path $deployConfigTemporaryRoot 'repository'
    $env:FRONTEND_BASIC_AUTH_SECRET = 'synthetic-credential-canary'
    Push-Location (Join-Path $deployConfigTemporaryRoot 'unrelated working directory')
    try {
        Invoke-DeployConfigCase 'ConfigFile mapper extends, but never changes, the legacy ConfigPath map' {
            $deployConfigLegacyMapBefore = ConvertTo-Json $script:ConfigEnvironmentMap -Compress
            $deployConfigExtendedMap = Get-DeploymentFileEnvironmentMap
            Assert-DeployConfigTest ($script:ConfigEnvironmentMap.Count -eq 19 -and $deployConfigExtendedMap.Count -eq 32) 'ConfigFile includes runtime and CU settings; legacy schema still has nineteen'
            Assert-DeployConfigTest ($deployConfigExtendedMap.contentUnderstandingModelName -ceq 'CONTENT_UNDERSTANDING_MODEL_NAME' -and
                $deployConfigExtendedMap.contentUnderstandingModelDeploymentName -ceq 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME') 'CU model settings have exact configuration/environment mappings'
            foreach ($deployConfigMapKey in $script:ConfigEnvironmentMap.Keys) {
                Assert-DeployConfigTest ($deployConfigExtendedMap[$deployConfigMapKey] -ceq $script:ConfigEnvironmentMap[$deployConfigMapKey]) "legacy mapping remains unchanged for $deployConfigMapKey"
            }
            foreach ($deployConfigMapKey in $deployConfigRuntimeMap.Keys) {
                Assert-DeployConfigTest (-not $script:ConfigEnvironmentMap.Contains($deployConfigMapKey) -and $deployConfigExtendedMap[$deployConfigMapKey] -ceq $deployConfigRuntimeMap[$deployConfigMapKey]) "ConfigFile-only mapping is exact for $deployConfigMapKey"
            }
            $deployConfigExtendedMap.searchIndexName = 'mutated-fixture'
            Assert-DeployConfigTest ((ConvertTo-Json $script:ConfigEnvironmentMap -Compress) -ceq $deployConfigLegacyMapBefore) 'building or changing the extended map never mutates the legacy map'
            Assert-DeployConfigTest ((Get-DeploymentFileEnvironmentMap).searchIndexName -ceq 'AZURE_SEARCH_INDEX_NAME') 'every call returns a fresh extended map'
            $deployConfigActiveMap = Get-DeploymentFileEnvironmentMap -ExcludeLegacySearch
            Assert-DeployConfigTest ($deployConfigActiveMap.Count -eq 24) 'effective app map excludes all eight obsolete Search settings'
            foreach ($deployConfigLegacyKey in $deployConfigLegacySearchKeys) {
                Assert-DeployConfigTest (-not $deployConfigActiveMap.Contains($deployConfigLegacyKey) -and $deployConfigExtendedMap.Contains($deployConfigLegacyKey)) 'legacy aliases remain readable but are excluded from app settings'
            }
        }
        foreach ($deployConfigAliasStyle in @('canonical', 'environment')) {
            Invoke-DeployConfigCase "loader recognizes every extended $deployConfigAliasStyle alias with typed booleans" {
                $deployConfigInput = New-DeployConfigFixture
                $deployConfigRuntimeDefaults = New-DeployConfigRuntimeDefaults
                foreach ($deployConfigMapKey in $deployConfigRuntimeMap.Keys) {
                    $deployConfigMapName = $deployConfigRuntimeMap[$deployConfigMapKey]
                    $deployConfigAlias = if ($deployConfigAliasStyle -ceq 'canonical') { $deployConfigMapKey } else { $deployConfigMapName }
                    $deployConfigInput[$deployConfigAlias] = if ($deployConfigMapKey -in $deployConfigRuntimeBooleans) { [bool]::Parse($deployConfigRuntimeDefaults[$deployConfigMapName]) } else { $deployConfigRuntimeDefaults[$deployConfigMapName] }
                }
                $deployConfigParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigInput)
                $deployConfigMapped = ConvertTo-DeployConfigValues $deployConfigParsed
                $deployConfigExpectedKeys = @('subscriptionId', 'location', 'chatModelName', 'chatModelVersion', 'RegisterProviders', 'AutoGenerateNames', 'ModelsVerified', 'environmentName', 'resourceGroupName', 'DeploymentId', 'AllowExistingResourceGroup', 'ResolvedConfiguration', 'ProvisionPageContainer') + @($deployConfigRuntimeMap.Keys)
                Assert-DeployConfigTest (@(Compare-Object @($deployConfigParsed.Keys) $deployConfigExpectedKeys -CaseSensitive).Count -eq 0) 'loader emits exactly the canonical extended fixture keys'
                foreach ($deployConfigMapKey in $deployConfigRuntimeMap.Keys) {
                    $deployConfigMapName = $deployConfigRuntimeMap[$deployConfigMapKey]
                    Assert-DeployConfigTest ($deployConfigParsed.ContainsKey($deployConfigMapKey) -and $deployConfigMapped.ContainsKey($deployConfigMapName)) "loader and helper mapper retain $deployConfigMapKey"
                    if ($deployConfigMapKey -in $deployConfigRuntimeBooleans) {
                        Assert-DeployConfigTest ($deployConfigParsed[$deployConfigMapKey] -is [bool] -and $deployConfigParsed[$deployConfigMapKey] -eq [bool]::Parse($deployConfigRuntimeDefaults[$deployConfigMapName])) "$deployConfigMapKey remains a typed JSON boolean, including false"
                    }
                    else { Assert-DeployConfigTest ($deployConfigMapped[$deployConfigMapName] -ceq $deployConfigRuntimeDefaults[$deployConfigMapName]) "$deployConfigMapKey is unchanged" }
                }
            }
        }
        foreach ($aliasStyle in @('canonical', 'environment')) {
            Invoke-DeployConfigCase "CU model settings survive loader and resolved-file roundtrip: $aliasStyle" {
                $fixture = New-DeployConfigFixture
                $modelKey = if ($aliasStyle -ceq 'canonical') { 'contentUnderstandingModelName' } else { 'CONTENT_UNDERSTANDING_MODEL_NAME' }
                $deploymentKey = if ($aliasStyle -ceq 'canonical') { 'contentUnderstandingModelDeploymentName' } else { 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME' }
                $fixture[$modelKey] = 'gpt-4.1-mini'; $fixture[$deploymentKey] = 'description-model'
                $parsed = Read-DeploymentConfig (Write-DeployConfigFixture $fixture)
                $mapped = ConvertTo-DeployConfigValues $parsed
                Assert-DeployConfigTest ($mapped.CONTENT_UNDERSTANDING_MODEL_NAME -ceq 'gpt-4.1-mini' -and $mapped.CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME -ceq 'description-model') 'CU fields are canonicalized without implicit model selection'
                $resolved = Save-ResolvedDeploymentConfig -Config $parsed -Values $mapped
                $reloaded = Read-DeploymentConfig $resolved
                Assert-DeployConfigTest ($reloaded.contentUnderstandingModelName -ceq 'gpt-4.1-mini' -and $reloaded.contentUnderstandingModelDeploymentName -ceq 'description-model') 'a fresh retry restores both CU model settings'
            }
        }
        foreach ($permission in @($false, $true)) {
            Invoke-DeployConfigCase "CU permission remains typed and survives resolved-file retry: $permission" {
                $fixture = New-DeployConfigFixture
                $fixture.ProvisionPageContainer = $permission
                $path = Write-DeployConfigFixture $fixture
                $parsed = Read-DeploymentConfig $path
                $mapped = ConvertTo-DeployConfigValues $parsed
                Assert-DeployConfigTest (-not $mapped.ContainsKey('ProvisionPageContainer')) 'CU permission is configuration metadata, not an azd environment setting'
                $resolved = Save-ResolvedDeploymentConfig -Config $parsed -Values $mapped
                $reloaded = Read-DeploymentConfig $resolved
                Assert-DeployConfigTest ($reloaded.ProvisionPageContainer -is [bool] -and $reloaded.ProvisionPageContainer -eq $permission) 'true and false permissions survive the saved configuration'
                $overridden = Read-DeploymentConfig $path -Overrides @{ ProvisionPageContainer = [switch]::new(-not $permission) }
                Assert-DeployConfigTest ($overridden.ProvisionPageContainer -eq (-not $permission)) 'explicit CLI true or false overrides configured permission'
            }
        }
        Invoke-DeployConfigCase 'repository sample uses the exact requested model and shared generated suffix and UTC minute' {
            $deployConfigSampleBeforeUtc = [DateTime]::UtcNow
            $deployConfigSample = Read-DeploymentConfig -Path (Join-Path $deployConfigTestRoot 'config/deploy.json')
            $deployConfigSampleAfterUtc = [DateTime]::UtcNow
            Assert-DeployConfigTest ($deployConfigSample.chatModelName -ceq 'gpt-5.4-mini') 'sample model is exact, with no fallback'
            Assert-DeployConfigTest ($deployConfigSample.chatModelVersion -ceq '2026-03-17') 'sample version is exact'
            Assert-DeployConfigTest ($deployConfigSample.RegisterProviders -is [bool] -and $deployConfigSample.RegisterProviders) 'sample registration approval is a JSON boolean'
            Assert-DeployConfigTest ($deployConfigSample.pdfPreviewEnabled -is [bool] -and -not $deployConfigSample.pdfPreviewEnabled) 'shopping sample explicitly disables PDF preview'
            Assert-DeployConfigTest ($deployConfigSample.ProvisionPageContainer -is [bool] -and -not $deployConfigSample.ProvisionPageContainer) 'shopping sample explicitly disables PDF container provisioning'
            Assert-DeployConfigTest (-not $deployConfigSample.ContainsKey('contentUnderstandingModelName') -and -not $deployConfigSample.ContainsKey('contentUnderstandingModelDeploymentName')) 'shopping sample has no obsolete CU model settings'
            Assert-DeployConfigGeneratedNames $deployConfigSample $deployConfigSampleBeforeUtc $deployConfigSampleAfterUtc
            Assert-DeployConfigTest (-not $deployConfigSample.AutoGenerateNames) 'resolved in-memory config disables regeneration'
            Assert-DeployConfigTest ($deployConfigSample.ResolvedConfiguration -is [bool] -and -not $deployConfigSample.ResolvedConfiguration) 'resolving original input names does not mark a new deployment as a retry'
            $deployConfigNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $null = $deployConfigNames.Add($deployConfigSample.environmentName.Substring(4))
            foreach ($deployConfigInvocation in 1..8) {
                $deployConfigNextBeforeUtc = [DateTime]::UtcNow
                $deployConfigNext = Read-DeploymentConfig -Path (Join-Path $deployConfigTestRoot 'config/deploy.json')
                $deployConfigNextAfterUtc = [DateTime]::UtcNow
                Assert-DeployConfigGeneratedNames $deployConfigNext $deployConfigNextBeforeUtc $deployConfigNextAfterUtc
                Assert-DeployConfigTest ($deployConfigNames.Add($deployConfigNext.environmentName.Substring(4)) -and $deployConfigNext.DeploymentId -cne $deployConfigSample.DeploymentId) 'rereading original input changes the random suffix, not merely the timestamp; environment naming stays unchanged'
            }
        }
        foreach ($deployConfigPartialKeyList in @('environmentName', 'resourceGroupName', 'DeploymentId', 'environmentName,resourceGroupName', 'environmentName,DeploymentId', 'resourceGroupName,DeploymentId', 'environmentName,resourceGroupName,DeploymentId')) {
            foreach ($deployConfigMissingNameShape in @('absent', 'empty')) {
                Invoke-DeployConfigCase "generation fills only $deployConfigMissingNameShape fields: $deployConfigPartialKeyList" {
                    $deployConfigPartialInput = New-DeployConfigFixture
                    $deployConfigExplicitNames = @{ environmentName = 'Exact-Env'; resourceGroupName = 'rg.Exact_(1)'; DeploymentId = 'tg-0123abcd' }
                    foreach ($deployConfigExplicitKey in $deployConfigExplicitNames.Keys) { $deployConfigPartialInput[$deployConfigExplicitKey] = $deployConfigExplicitNames[$deployConfigExplicitKey] }
                    $deployConfigPartialKeys = $deployConfigPartialKeyList.Split(',')
                    foreach ($deployConfigPartialKey in $deployConfigPartialKeys) {
                        if ($deployConfigMissingNameShape -ceq 'absent') { $deployConfigPartialInput.Remove($deployConfigPartialKey) }
                        else { $deployConfigPartialInput[$deployConfigPartialKey] = '' }
                    }
                    $deployConfigPartialPath = Write-DeployConfigFixture $deployConfigPartialInput
                    $deployConfigPartialBeforeUtc = [DateTime]::UtcNow
                    $deployConfigPartialParsed = Read-DeploymentConfig $deployConfigPartialPath
                    $deployConfigPartialAfterUtc = [DateTime]::UtcNow
                    Assert-DeployConfigGeneratedNames $deployConfigPartialParsed $deployConfigPartialBeforeUtc $deployConfigPartialAfterUtc -GeneratedKeys $deployConfigPartialKeys
                    foreach ($deployConfigExplicitKey in $deployConfigExplicitNames.Keys) {
                        if ($deployConfigExplicitKey -cnotin $deployConfigPartialKeys) {
                            Assert-DeployConfigTest ($deployConfigPartialParsed[$deployConfigExplicitKey] -ceq $deployConfigExplicitNames[$deployConfigExplicitKey]) "AutoGenerateNames true never replaces explicit $deployConfigExplicitKey"
                        }
                    }
                    Assert-DeployConfigTest ($deployConfigPartialParsed.AutoGenerateNames -is [bool] -and -not $deployConfigPartialParsed.AutoGenerateNames) 'partial name resolution disables further generation'
                }
            }
        }
        foreach ($deployConfigExplicitTag in @('tg-0123abcd', 'tg-dial-temp-0123abcd-200002292359', 'tg-dial-temp-89abcdef-200001010000', 'tg-dial-temp-fedcba98-209912312359')) {
            foreach ($deployConfigExplicitAuto in @($false, $true)) {
                Invoke-DeployConfigCase "explicit identity $deployConfigExplicitTag is unchanged with AutoGenerateNames=$deployConfigExplicitAuto" {
                    $deployConfigExplicitInput = New-DeployConfigFixture
                    $deployConfigExplicitInput.AutoGenerateNames = $deployConfigExplicitAuto
                    $deployConfigExplicitInput.environmentName = 'Exact-Env'; $deployConfigExplicitInput.resourceGroupName = 'rg.Exact_(1)'
                    $deployConfigExplicitInput.DeploymentId = $deployConfigExplicitTag
                    $deployConfigExplicitParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigExplicitInput)
                    Assert-DeployConfigTest ($deployConfigExplicitParsed.environmentName -ceq 'Exact-Env' -and $deployConfigExplicitParsed.resourceGroupName -ceq 'rg.Exact_(1)' -and $deployConfigExplicitParsed.DeploymentId -ceq $deployConfigExplicitTag) 'explicit legacy/new identities never gain a suffix or timestamp; leap day, midnight, 23:59 and non-current dates are accepted'
                    Assert-DeployConfigTest ($deployConfigExplicitParsed.AutoGenerateNames -is [bool] -and -not $deployConfigExplicitParsed.AutoGenerateNames) 'explicit resolution always returns typed false for name generation'
                }
            }
        }
        foreach ($deployConfigNameOverrideKey in @('EnvironmentName', 'ResourceGroupName')) {
            Invoke-DeployConfigCase "CLI $deployConfigNameOverrideKey overrides an absent name while other missing names are generated" {
                $deployConfigNameOverrideInput = New-DeployConfigFixture
                $deployConfigNameOverridePath = Write-DeployConfigFixture $deployConfigNameOverrideInput
                $deployConfigNameOverrideValue = if ($deployConfigNameOverrideKey -ceq 'EnvironmentName') { 'CLI-Exact-Env' } else { 'rg.CLI_Exact(1)' }
                $deployConfigNameOverrideBeforeUtc = [DateTime]::UtcNow
                $deployConfigNameOverrideParsed = Read-DeploymentConfig $deployConfigNameOverridePath -Overrides @{ $deployConfigNameOverrideKey = $deployConfigNameOverrideValue }
                $deployConfigNameOverrideAfterUtc = [DateTime]::UtcNow
                Assert-DeployConfigTest ($deployConfigNameOverrideParsed[$deployConfigNameOverrideKey] -ceq $deployConfigNameOverrideValue) 'AutoGenerateNames true retains the exact CLI name rather than generating over it'
                $deployConfigNameOverrideGeneratedKeys = @(@('environmentName', 'resourceGroupName', 'DeploymentId') | Where-Object { $_ -ine $deployConfigNameOverrideKey })
                Assert-DeployConfigGeneratedNames $deployConfigNameOverrideParsed $deployConfigNameOverrideBeforeUtc $deployConfigNameOverrideAfterUtc -GeneratedKeys $deployConfigNameOverrideGeneratedKeys
            }
        }
        Invoke-DeployConfigCase 'relative input is repository-relative outside cwd; CLI overrides win including false' {
            $deployConfigInput = New-DeployConfigFixture
            $deployConfigInput.environmentName = 'file-env'; $deployConfigInput.resourceGroupName = 'rg-file'
            $deployConfigInput.AllowExistingResourceGroup = $true; $deployConfigInput.DeploymentId = 'tg-1234abcd'
            $null = Write-DeployConfigFixture $deployConfigInput
            $deployConfigOverride = @{
                EnvironmentName = 'cli-env'; ResourceGroupName = 'rg-cli'; Location = 'eastus2'
                SubscriptionId = '22222222-3333-4444-5555-666666666666'
                RegisterProviders = [switch]::new($false); AllowExistingResourceGroup = [switch]::new($false)
            }
            $deployConfigParsed = Read-DeploymentConfig -Path 'config/input.json' -Overrides $deployConfigOverride
            foreach ($deployConfigOverrideKey in $deployConfigOverride.Keys) {
                Assert-DeployConfigTest ($deployConfigParsed[$deployConfigOverrideKey] -ceq $deployConfigOverride[$deployConfigOverrideKey]) "CLI wins for $deployConfigOverrideKey"
            }
            Assert-DeployConfigTest ($deployConfigParsed.DeploymentId -ceq 'tg-1234abcd') 'explicit identity is retained while generation is allowed'
        }
        Invoke-DeployConfigCase 'real PSBoundParameters dictionary supports explicit CLI false overrides' {
            $deployConfigInputPath = Write-DeployConfigFixture (New-DeployConfigFixture)
            $deployConfigParsed = & {
                [CmdletBinding()]
                param([string]$ConfigFile, [string]$EnvironmentName, [switch]$RegisterProviders)
                Read-DeploymentConfig -Path $ConfigFile -Overrides $PSBoundParameters
            } -ConfigFile $deployConfigInputPath -EnvironmentName 'bound-env' -RegisterProviders:$false
            Assert-DeployConfigTest ($deployConfigParsed.environmentName -ceq 'bound-env' -and -not $deployConfigParsed.RegisterProviders) 'actual bound-parameter collection is supported, not just a hashtable imitation'
        }
        Invoke-DeployConfigCase 'explicit names and default false approvals without generation' {
            $deployConfigInput = New-DeployConfigFixture
            $deployConfigInput.Remove('RegisterProviders'); $deployConfigInput.Remove('AutoGenerateNames')
            $deployConfigInput.environmentName = 'Exact-Env'; $deployConfigInput.resourceGroupName = 'rg.Exact_(1)'
            $deployConfigInput.DeploymentId = 'tg-0123abcd'
            $deployConfigParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigInput)
            Assert-DeployConfigTest ($deployConfigParsed.environmentName -ceq 'Exact-Env' -and $deployConfigParsed.resourceGroupName -ceq 'rg.Exact_(1)' -and $deployConfigParsed.DeploymentId -ceq 'tg-0123abcd') 'explicit names are byte-for-byte unchanged'
            foreach ($deployConfigBoolean in @('RegisterProviders', 'AllowExistingResourceGroup', 'AutoGenerateNames', 'ResolvedConfiguration', 'ProvisionPageContainer')) {
                Assert-DeployConfigTest ($deployConfigParsed[$deployConfigBoolean] -is [bool] -and -not $deployConfigParsed[$deployConfigBoolean]) "$deployConfigBoolean defaults to false"
            }
        }
        foreach ($deployConfigMissingKey in @('ModelsVerified', 'SubscriptionId', 'Location', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION')) {
            Invoke-DeployConfigCase "missing $deployConfigMissingKey fails without prompts" {
                $deployConfigInput = New-DeployConfigFixture; $deployConfigInput.Remove($deployConfigMissingKey)
                $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } '(requires ModelsVerified|Missing ConfigFile setting)'
            }
        }
        foreach ($deployConfigEmptyKey in @('SubscriptionId', 'Location', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION')) {
            Invoke-DeployConfigCase "empty required string $deployConfigEmptyKey fails without prompts" {
                $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigEmptyKey] = ''
                $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'Missing ConfigFile setting'
            }
        }
        foreach ($deployConfigMissingKey in @('environmentName', 'resourceGroupName', 'DeploymentId')) {
            Invoke-DeployConfigCase "generation disabled requires $deployConfigMissingKey" {
                $deployConfigInput = New-DeployConfigFixture; $deployConfigInput.AutoGenerateNames = $false
                $deployConfigInput.environmentName = 'fixed-env'; $deployConfigInput.resourceGroupName = 'rg-fixed'; $deployConfigInput.DeploymentId = 'tg-1234abcd'
                $deployConfigInput.Remove($deployConfigMissingKey)
                $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } "Missing ConfigFile setting $deployConfigMissingKey"
            }
        }
        foreach ($deployConfigBoolean in (@('RegisterProviders', 'AllowExistingResourceGroup', 'AutoGenerateNames', 'ModelsVerified', 'ResolvedConfiguration', 'ProvisionPageContainer') + $deployConfigRuntimeBooleans)) {
            foreach ($deployConfigBadBoolean in @('true', 'false', '', 0, 1, $null, @(), @{})) {
                Invoke-DeployConfigCase "strict boolean $deployConfigBoolean rejects $(ConvertTo-Json -InputObject $deployConfigBadBoolean -Compress)" {
                    $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigBoolean] = $deployConfigBadBoolean
                    $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                    Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } "$deployConfigBoolean must be a JSON boolean"
                }
            }
        }
        Invoke-DeployConfigCase 'ModelsVerified false is not approval' {
            $deployConfigInput = New-DeployConfigFixture; $deployConfigInput.ModelsVerified = $false
            $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
            Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'requires ModelsVerified: true'
        }
        foreach ($deployConfigUnknownKey in @('AZURE_CLIENT_SECRET', 'AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'FRONTEND_BASIC_AUTH_SECRET', 'ShowGeneratedCredentials', 'Username', 'Password', 'token', 'apiKey', 'connectionString', 'AZURE_PRINCIPAL_TYPE', 'RESOURCE_GROUP_TAGS_JSON', 'RESOURCE_GROUP_TAGS_BASE64', 'AZURE_LANGUAGE_ENDPOINT', 'languageEndpoint', 'piiCheckEnabled', 'piiConfidenceThreshold', 'unexpected')) {
            Invoke-DeployConfigCase "reject unknown or credential key $deployConfigUnknownKey" {
                $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigUnknownKey] = 'synthetic-never-persist'
                $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'Unknown ConfigFile setting.*Credentials, tokens and secrets are not allowed'
            }
        }
        foreach ($deployConfigAliasPair in @(@('CHAT_MODEL_NAME', 'chatModelName'), @('subscriptionId', 'AZURE_SUBSCRIPTION_ID'), @('location', 'LOCATION'), @('ModelsVerified', 'modelsverified'), @('ResolvedConfiguration', 'resolvedconfiguration'), @('searchIndexName', 'AZURE_SEARCH_INDEX_NAME'), @('semanticRankerEnabled', 'SEMANTIC_RANKER_ENABLED'), @('pdfPreviewEnabled', 'PDF_PREVIEW_ENABLED'), @('preserveFoundryProjectAssociation', 'PRESERVE_FOUNDRY_PROJECT_ASSOCIATION'))) {
            Invoke-DeployConfigCase "duplicate canonical alias $($deployConfigAliasPair -join '/')" {
                $deployConfigRaw = '{"' + $deployConfigAliasPair[0] + '":"first","' + $deployConfigAliasPair[1] + '":"second"}'
                if ($deployConfigAliasPair[0] -in (@('ModelsVerified', 'ResolvedConfiguration') + $deployConfigRuntimeBooleans)) { $deployConfigRaw = '{"' + $deployConfigAliasPair[0] + '":true,"' + $deployConfigAliasPair[1] + '":true}' }
                $deployConfigInputPath = Write-DeployConfigFixture -Raw $deployConfigRaw -UseRaw
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'Duplicate ConfigFile setting'
            }
        }
        foreach ($deployConfigDuplicateBoolean in @('ModelsVerified', 'ResolvedConfiguration')) {
            Invoke-DeployConfigCase "duplicate identical JSON property $deployConfigDuplicateBoolean is not silently overwritten" {
                $deployConfigInputPath = Write-DeployConfigFixture -Raw ('{"' + $deployConfigDuplicateBoolean + '":true,"' + $deployConfigDuplicateBoolean + '":false}') -UseRaw
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } "Duplicate ConfigFile setting '$deployConfigDuplicateBoolean'"
            }
        }
        foreach ($deployConfigMalformed in @('', '{', '{"ModelsVerified":true,}', '//comment', 'null', 'true', '1', '"scalar"', '[]', '[{}]', '{}')) {
            Invoke-DeployConfigCase "malformed or nonobject JSON: $deployConfigMalformed" {
                $deployConfigInputPath = Write-DeployConfigFixture -Raw $deployConfigMalformed -UseRaw
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } '(valid JSON|JSON object|requires ModelsVerified)'
            }
        }
        Invoke-DeployConfigCase 'missing file reports actionable error' {
            Assert-DeployConfigThrows { Read-DeploymentConfig 'config/absent.json' } 'Cannot read ConfigFile.*Supply an existing deployment JSON file'
        }
        foreach ($deployConfigStringKey in @('SubscriptionId', 'Location', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION', 'environmentName', 'resourceGroupName', 'DeploymentId', 'searchSku', 'searchIndexName', 'searchQueryMode', 'semanticConfiguration', 'semanticScoreThreshold', 'additionalStorageIpCidrs')) {
            foreach ($deployConfigBadString in @($null, 17, $false, @(), @{})) {
                Invoke-DeployConfigCase "mismatched type $deployConfigStringKey $(ConvertTo-Json -InputObject $deployConfigBadString -Compress)" {
                    $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigStringKey] = $deployConfigBadString
                    $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                    Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'must be a JSON string'
                }
            }
            foreach ($deployConfigWhitespace in @(' ', ' leading', 'trailing ', "tab`tinside", "newline`n", "nul$([char]0)inside", "delete$([char]127)inside")) {
                Invoke-DeployConfigCase "whitespace/control rejected for $deployConfigStringKey" {
                    $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigStringKey] = $deployConfigWhitespace
                    $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                    Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'surrounding whitespace or control characters'
                }
            }
        }
        foreach ($deployConfigNumberKey in @('chatModelCapacity', 'embeddingModelCapacity', 'embeddingDimensions', 'containerMinReplicas', 'containerMaxReplicas', 'maxRetrievedDocuments', 'maxPagesPerDocument')) {
            foreach ($deployConfigBadNumber in @($null, $true, @(), @{})) {
                Invoke-DeployConfigCase "integer shape rejects $deployConfigNumberKey $(ConvertTo-Json -InputObject $deployConfigBadNumber -Compress)" {
                    $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigNumberKey] = $deployConfigBadNumber
                    $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                    Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } 'must be an integer'
                }
            }
            foreach ($deployConfigIntegerRepresentation in @(2, '2')) {
                Invoke-DeployConfigCase "integer/string representation $deployConfigNumberKey $deployConfigIntegerRepresentation" {
                    $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigNumberKey] = $deployConfigIntegerRepresentation
                    $deployConfigParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigInput)
                    Assert-DeployConfigTest ($deployConfigParsed[$deployConfigNumberKey] -ceq '2') 'integer shape maps to the exact azd string'
                }
            }
        }
        foreach ($deployConfigInvalidSetting in @(
            @('SubscriptionId', 'not-a-guid', 'SubscriptionId must be a GUID'),
            @('Location', 'JapanEast', 'Location must be a lowercase'),
            @('Location', 'japan-east', 'Location must be a lowercase'),
            @('environmentName', '1bad', 'Invalid EnvironmentName'),
            @('environmentName', ('a' * 41), 'Invalid EnvironmentName'),
            @('resourceGroupName', 'rg-final.', 'Invalid ResourceGroupName'),
            @('resourceGroupName', 'rg/bad', 'Invalid ResourceGroupName'),
            @('DeploymentId', 'tg-ABCDEF12', 'DeploymentId must be'),
            @('DeploymentId', 'tg-1234567', 'DeploymentId must be'),
            @('DeploymentId', 'TG-dial-temp-0123abcd-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-Dial-temp-0123abcd-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123ABCD-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abc-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcde-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcg-200002292359', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcd-2000022923aa', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcd-2000022923', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcd-20000229235900', '\ADeploymentId must be '),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200000292359', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200013292359', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200002002359', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200002302359', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200102292359', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200002292400', '\ADeploymentId must contain a valid UTC timestamp'),
            @('DeploymentId', 'tg-dial-temp-0123abcd-200002292360', '\ADeploymentId must contain a valid UTC timestamp')
        )) {
            Invoke-DeployConfigCase "invalid setting $($deployConfigInvalidSetting[0]) $($deployConfigInvalidSetting[1])" {
                $deployConfigInput = New-DeployConfigFixture; $deployConfigInput[$deployConfigInvalidSetting[0]] = $deployConfigInvalidSetting[1]
                $deployConfigInputPath = Write-DeployConfigFixture $deployConfigInput
                Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigInputPath } $deployConfigInvalidSetting[2]
            }
        }
        Invoke-DeployConfigCase 'new-format DeploymentId rejects a trailing newline rather than trimming or accepting it' {
            $deployConfigNewlineInput = New-DeployConfigFixture
            $deployConfigNewlineInput.DeploymentId = "tg-dial-temp-0123abcd-200002292359`n"
            $deployConfigNewlinePath = Write-DeployConfigFixture $deployConfigNewlineInput
            Assert-DeployConfigThrows { Read-DeploymentConfig $deployConfigNewlinePath } '\ADeploymentId must not contain surrounding whitespace or control characters'
        }
        foreach ($deployConfigIdentityRoundtripKind in @('generated', 'beneone', 'historical-new', 'legacy')) {
            Invoke-DeployConfigCase "real saver and repeated later loads preserve $deployConfigIdentityRoundtripKind names and retry flags" {
                $deployConfigIdentityInput = New-DeployConfigFixture
                if ($deployConfigIdentityRoundtripKind -cne 'generated') {
                    $deployConfigIdentityInput.AutoGenerateNames = $false
                    $deployConfigIdentityInput.ResolvedConfiguration = $true
                    $deployConfigIdentityInput.environmentName = 'env-0123abcd'
                    $deployConfigIdentityInput.resourceGroupName = switch -CaseSensitive ($deployConfigIdentityRoundtripKind) {
                        'legacy' { 'rg-0123abcd' }
                        'beneone' { 'rg-beneone-template-0123abcd-200002292359' }
                        default { 'rg-dial-temp-0123abcd-200002292359' }
                    }
                    $deployConfigIdentityInput.DeploymentId = if ($deployConfigIdentityRoundtripKind -ceq 'legacy') { 'tg-0123abcd' } else { 'tg-dial-temp-0123abcd-200002292359' }
                }
                $deployConfigIdentityPath = Write-DeployConfigFixture $deployConfigIdentityInput
                $deployConfigIdentityBeforeUtc = [DateTime]::UtcNow
                $deployConfigIdentityParsed = Read-DeploymentConfig $deployConfigIdentityPath
                $deployConfigIdentityAfterUtc = [DateTime]::UtcNow
                if ($deployConfigIdentityRoundtripKind -ceq 'generated') {
                    Assert-DeployConfigGeneratedNames $deployConfigIdentityParsed $deployConfigIdentityBeforeUtc $deployConfigIdentityAfterUtc
                }
                else {
                    foreach ($deployConfigIdentityKey in @('environmentName', 'resourceGroupName', 'DeploymentId')) {
                        Assert-DeployConfigTest ($deployConfigIdentityParsed[$deployConfigIdentityKey] -ceq $deployConfigIdentityInput[$deployConfigIdentityKey]) 'saved legacy names and fixed historical timestamps are accepted unchanged, independently of the current UTC minute'
                    }
                }
                $deployConfigIdentitySavedPath = Save-ResolvedDeploymentConfig $deployConfigIdentityParsed (ConvertTo-DeployConfigValues $deployConfigIdentityParsed)
                $deployConfigIdentitySaved = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($deployConfigIdentitySavedPath)) -AsHashtable
                Assert-DeployConfigTest (@($deployConfigIdentitySaved.Keys) -ccontains 'DeploymentId') 'the saved identity key remains exactly DeploymentId, not a new tag key'
                foreach ($deployConfigIdentityReloadAttempt in 1..3) {
                    $deployConfigIdentityReload = Read-DeploymentConfig $deployConfigIdentitySavedPath
                    foreach ($deployConfigIdentityKey in @('environmentName', 'resourceGroupName', 'DeploymentId')) {
                        Assert-DeployConfigTest ($deployConfigIdentitySaved[$deployConfigIdentityKey] -ceq $deployConfigIdentityParsed[$deployConfigIdentityKey] -and $deployConfigIdentityReload[$deployConfigIdentityKey] -ceq $deployConfigIdentityParsed[$deployConfigIdentityKey]) "saved/reloaded $deployConfigIdentityKey is byte-for-byte identical, including its original suffix and timestamp"
                    }
                    Assert-DeployConfigTest ($deployConfigIdentitySaved.AutoGenerateNames -is [bool] -and -not $deployConfigIdentitySaved.AutoGenerateNames -and $deployConfigIdentityReload.AutoGenerateNames -is [bool] -and -not $deployConfigIdentityReload.AutoGenerateNames) 'saved and repeatedly loaded retry configurations keep typed false AutoGenerateNames'
                    Assert-DeployConfigTest ($deployConfigIdentitySaved.ResolvedConfiguration -is [bool] -and $deployConfigIdentitySaved.ResolvedConfiguration -and $deployConfigIdentityReload.ResolvedConfiguration -is [bool] -and $deployConfigIdentityReload.ResolvedConfiguration) 'saved and repeatedly loaded configurations keep typed true ResolvedConfiguration'
                }
                $deployConfigIdentityResavedPath = Save-ResolvedDeploymentConfig $deployConfigIdentityReload (ConvertTo-DeployConfigValues $deployConfigIdentityReload)
                $deployConfigIdentityResaved = Read-DeploymentConfig $deployConfigIdentityResavedPath
                foreach ($deployConfigIdentityKey in @('environmentName', 'resourceGroupName', 'DeploymentId')) {
                    Assert-DeployConfigTest ($deployConfigIdentityResaved[$deployConfigIdentityKey] -ceq $deployConfigIdentityParsed[$deployConfigIdentityKey]) "resaving a retry also preserves $deployConfigIdentityKey"
                }
            }
        }
        foreach ($deployConfigSavedBooleanValue in @($false, $true)) {
            Invoke-DeployConfigCase "resolved extended allowlist, typed bool $deployConfigSavedBooleanValue and identity-preserving roundtrip outside cwd" {
                $deployConfigInput = New-DeployConfigFixture
                $deployConfigInput.ResolvedConfiguration = $deployConfigSavedBooleanValue
                $deployConfigParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigInput)
                Assert-DeployConfigTest ($deployConfigParsed.ResolvedConfiguration -is [bool] -and $deployConfigParsed.ResolvedConfiguration -eq $deployConfigSavedBooleanValue) 'loader accepts and preserves either explicit retry-marker boolean'
                $deployConfigValues = ConvertTo-DeployConfigValues $deployConfigParsed
                Assert-DeployConfigTest (-not $deployConfigValues.ContainsKey('ResolvedConfiguration')) 'retry marker is config metadata, never an azd environment setting'
                foreach ($deployConfigMapKey in $script:ConfigEnvironmentMap.Keys) {
                    $deployConfigMapName = $script:ConfigEnvironmentMap[$deployConfigMapKey]
                    if (-not $deployConfigValues.ContainsKey($deployConfigMapName)) { $deployConfigValues[$deployConfigMapName] = 'synthetic-public-setting' }
                }
                $deployConfigValues.CHAT_MODEL_CAPACITY = '10'; $deployConfigValues.EMBEDDING_MODEL_CAPACITY = '10'
                $deployConfigValues.EMBEDDING_DIMENSIONS = '1536'; $deployConfigValues.CONTAINER_MIN_REPLICAS = '0'; $deployConfigValues.CONTAINER_MAX_REPLICAS = '1'
                $deployConfigRuntimeDefaults = New-DeployConfigRuntimeDefaults
                foreach ($deployConfigMapName in $deployConfigRuntimeDefaults.Keys) { $deployConfigValues[$deployConfigMapName] = $deployConfigRuntimeDefaults[$deployConfigMapName] }
                foreach ($deployConfigBoolean in $deployConfigRuntimeBooleans) {
                    # Effective Values, not the original Config or defaults, must win.
                    $deployConfigParsed[$deployConfigBoolean] = -not $deployConfigSavedBooleanValue
                    $deployConfigValues[$deployConfigRuntimeMap[$deployConfigBoolean]] = ([string]$deployConfigSavedBooleanValue).ToLowerInvariant()
                }
                foreach ($deployConfigInjectedKey in @('AZURE_CLIENT_SECRET', 'password', 'token', 'AZURE_TENANT_ID', 'AZURE_PRINCIPAL_ID', 'AZURE_PRINCIPAL_TYPE', 'RESOURCE_GROUP_TAGS_JSON', 'RESOURCE_GROUP_TAGS_BASE64', 'FRONTEND_BASIC_AUTH_SECRET', 'DEPLOYMENT_ID', 'RAG_TARGET_AZURE_LOCATION', 'AZURE_LANGUAGE_ENDPOINT', 'UNEXPECTED_OUTPUT')) {
                    $deployConfigValues[$deployConfigInjectedKey] = 'synthetic-credential-canary'
                    $deployConfigParsed[$deployConfigInjectedKey] = 'synthetic-credential-canary'
                }
                # The real DeploymentId is allowlisted from Config, not an arbitrary azd output.
                $deployConfigResolvedPath = Save-ResolvedDeploymentConfig $deployConfigParsed $deployConfigValues
                $deployConfigSecondPath = Save-ResolvedDeploymentConfig $deployConfigParsed $deployConfigValues
                Assert-DeployConfigTest ($deployConfigResolvedPath -cne $deployConfigSecondPath -and (Test-Path -LiteralPath $deployConfigSecondPath)) 'resolved saves never overwrite a previous file'
                Assert-DeployConfigTest ([IO.Path]::GetDirectoryName($deployConfigResolvedPath) -ceq (Join-Path $script:RepositoryRoot 'config/resolved')) 'save is repository-relative, not cwd-relative'
                $deployConfigSavedText = [IO.File]::ReadAllText($deployConfigResolvedPath)
                $deployConfigSaved = ConvertFrom-Json -InputObject $deployConfigSavedText -AsHashtable
                $deployConfigExpectedKeys = @($script:ConfigEnvironmentMap.Keys | Where-Object { $_ -notin $deployConfigLegacySearchKeys }) + $deployConfigActiveRuntimeKeys + @('RegisterProviders', 'AllowExistingResourceGroup', 'ModelsVerified', 'DeploymentId', 'AutoGenerateNames', 'ResolvedConfiguration', 'ProvisionPageContainer')
                Assert-DeployConfigTest (@(Compare-Object @($deployConfigSaved.Keys) $deployConfigExpectedKeys).Count -eq 0) 'resolved keys match the complete explicit allowlist only'
                Assert-DeployConfigTest (-not $deployConfigSaved.ContainsKey('RESOURCE_GROUP_TAGS_JSON') -and -not $deployConfigSaved.ContainsKey('RESOURCE_GROUP_TAGS_BASE64')) 'neither raw nor encoded tag transport is persisted as resolved configuration metadata'
                Assert-DeployConfigTest (-not $deployConfigSavedText.Contains('synthetic-credential-canary')) 'no arbitrary config/output/process credentials are serialized'
                Assert-DeployConfigTest ($deployConfigSaved.AutoGenerateNames -is [bool] -and -not $deployConfigSaved.AutoGenerateNames) 'saved AutoGenerateNames is boolean false'
                Assert-DeployConfigTest ($deployConfigSaved.ResolvedConfiguration -is [bool] -and $deployConfigSaved.ResolvedConfiguration) 'saver always writes boolean true, even when the source marker is false'
                $deployConfigSavedBytes = [IO.File]::ReadAllBytes($deployConfigResolvedPath)
                Assert-DeployConfigTest ($deployConfigSavedBytes[0] -ne 0xef -and $deployConfigSavedText.EndsWith("`n")) 'UTF-8 without BOM and with final newline'
                $deployConfigRoundtrip = Read-DeploymentConfig $deployConfigResolvedPath
                Assert-DeployConfigTest ($deployConfigRoundtrip.ResolvedConfiguration -is [bool] -and $deployConfigRoundtrip.ResolvedConfiguration) 'real saved-file reload retains a typed true retry marker'
                foreach ($deployConfigIdentityKey in @('environmentName', 'resourceGroupName', 'DeploymentId', 'subscriptionId', 'location', 'chatModelName', 'chatModelVersion')) {
                    Assert-DeployConfigTest ($deployConfigRoundtrip[$deployConfigIdentityKey] -ceq $deployConfigParsed[$deployConfigIdentityKey]) "resolved retry preserves $deployConfigIdentityKey"
                }
                foreach ($deployConfigMapKey in $deployConfigRuntimeMap.Keys) {
                    if ($deployConfigMapKey -in $deployConfigLegacySearchKeys) {
                        Assert-DeployConfigTest (-not $deployConfigSaved.ContainsKey($deployConfigMapKey) -and -not $deployConfigRoundtrip.ContainsKey($deployConfigMapKey)) 'obsolete Search settings never enter resolved retries'
                        continue
                    }
                    if ($deployConfigMapKey -in $deployConfigRuntimeBooleans) {
                        Assert-DeployConfigTest ($deployConfigSaved[$deployConfigMapKey] -is [bool] -and $deployConfigSaved[$deployConfigMapKey] -eq $deployConfigSavedBooleanValue) "saver serializes effective $deployConfigMapKey as a JSON boolean"
                        Assert-DeployConfigTest ($deployConfigRoundtrip[$deployConfigMapKey] -is [bool] -and $deployConfigRoundtrip[$deployConfigMapKey] -eq $deployConfigSavedBooleanValue) "loader preserves typed $deployConfigMapKey on retry"
                    }
                    else {
                        $deployConfigExpectedValue = $deployConfigValues[$deployConfigRuntimeMap[$deployConfigMapKey]]
                        Assert-DeployConfigTest ($deployConfigSaved[$deployConfigMapKey] -ceq $deployConfigExpectedValue -and $deployConfigRoundtrip[$deployConfigMapKey] -ceq $deployConfigExpectedValue) "saver and loader preserve extended $deployConfigMapKey, including empty optional strings"
                    }
                }
            }
        }
        Invoke-DeployConfigCase 'resolved directory is ignored and the path is documented' {
            $deployConfigIgnoreText = Get-Content -LiteralPath (Join-Path $deployConfigTestRoot '.gitignore') -Raw
            Assert-DeployConfigTest ($deployConfigIgnoreText -match '(?m)^/config/resolved/\r?$') 'resolved output directory has a root-anchored gitignore entry'
            $deployConfigDocumentation = @('README.md', 'README.en.md', 'scripts/README.md', 'docs/deployment.md', 'docs/deploy-and-cleanup.md', 'docs/security.md', 'docs/operations.md') | ForEach-Object {
                Get-Content -LiteralPath (Join-Path $deployConfigTestRoot $_) -Raw
            }
            Assert-DeployConfigTest (($deployConfigDocumentation -join "`n") -match 'config[/\\]resolved') 'operator documentation identifies the resolved configuration path'
        }

        $deployConfigCatalogValues = @{
            CHAT_MODEL_NAME = 'gpt-5.4-mini'; CHAT_MODEL_VERSION = '2026-03-17'
            AZURE_LOCATION = 'japaneast'; AZURE_SUBSCRIPTION_ID = $script:deployConfigTestState.Subscription; CHAT_MODEL_SKU = 'GlobalStandard'
        }
        $script:deployConfigTestState.Mode = 'catalog'
        foreach ($deployConfigSkuLayout in @('exact', 'multiple', 'absent', 'empty')) {
            Invoke-DeployConfigCase "catalog accepts exact model/version SKU metadata $deployConfigSkuLayout" {
                $deployConfigEntry = New-DeployConfigCatalogEntry
                if ($deployConfigSkuLayout -ceq 'multiple') { $deployConfigEntry = New-DeployConfigCatalogEntry -Skus @('Standard', 'GlobalStandard') }
                if ($deployConfigSkuLayout -ceq 'absent') { $deployConfigEntry.model.Remove('skus') }
                if ($deployConfigSkuLayout -ceq 'empty') { $deployConfigEntry.model.skus = @() }
                $script:deployConfigTestState.Catalog = @(New-DeployConfigCatalogEntry -Name 'gpt-fallback') + @($deployConfigEntry)
                Assert-RequestedChatModel $deployConfigCatalogValues
                Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 1) 'exact catalog verification is one read, never a deployment or substitution'
                Assert-DeployConfigTest ($deployConfigCatalogValues.CHAT_MODEL_NAME -ceq 'gpt-5.4-mini' -and $deployConfigCatalogValues.CHAT_MODEL_VERSION -ceq '2026-03-17') 'catalog never rewrites requested model/version'
            }
        }
        foreach ($deployConfigUnavailable in @('empty', 'name', 'version', 'name-case', 'version-near', 'format', 'sku', 'sku-case')) {
            Invoke-DeployConfigCase "catalog rejects unavailable exact $deployConfigUnavailable without fallback" {
                $deployConfigEntry = New-DeployConfigCatalogEntry
                switch ($deployConfigUnavailable) {
                    'name' { $deployConfigEntry.model.name = 'gpt-fallback' }
                    'version' { $deployConfigEntry.model.version = '2026-03-18' }
                    'name-case' { $deployConfigEntry.model.name = 'GPT-5.4-MINI' }
                    'version-near' { $deployConfigEntry.model.version = '2026-03-17-preview' }
                    'format' { $deployConfigEntry.model.format = 'openai' }
                    'sku' { $deployConfigEntry = New-DeployConfigCatalogEntry -Skus @('Standard') }
                    'sku-case' { $deployConfigEntry = New-DeployConfigCatalogEntry -Skus @('globalstandard') }
                }
                $script:deployConfigTestState.Catalog = @($deployConfigEntry)
                if ($deployConfigUnavailable -ceq 'empty') { $script:deployConfigTestState.Catalog = @() }
                Assert-DeployConfigThrows { Assert-RequestedChatModel $deployConfigCatalogValues } "Requested chat model 'gpt-5\.4-mini' version '2026-03-17'.*(unavailable|does not support SKU).*No (other model/version|substitution)"
                Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 1) 'unavailability never retries a different model/version/SKU'
            }
        }
        Invoke-DeployConfigCase 'catalog read failure is clear and never reported as availability' {
            $script:deployConfigTestState.ReadFailure = $true
            try {
                Assert-DeployConfigThrows { Assert-RequestedChatModel $deployConfigCatalogValues } "(?s)Could not verify requested chat model 'gpt-5\.4-mini' version '2026-03-17' in 'japaneast'.*No substitution or provisioning was attempted.*Synthetic catalog read failure"
                Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 1) 'failed catalog read makes no fallback call'
            }
            finally { $script:deployConfigTestState.ReadFailure = $false }
        }
        foreach ($deployConfigRequiredCatalogKey in $deployConfigCatalogValues.Keys) {
            Invoke-DeployConfigCase "catalog missing $deployConfigRequiredCatalogKey fails before Azure read" {
                $deployConfigIncompleteValues = $deployConfigCatalogValues.Clone(); $deployConfigIncompleteValues.Remove($deployConfigRequiredCatalogKey)
                Assert-DeployConfigThrows { Assert-RequestedChatModel $deployConfigIncompleteValues } "Missing azd output/setting $deployConfigRequiredCatalogKey"
                Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 0) 'required catalog inputs fail before boundary'
            }
        }
        $script:deployConfigTestState.Mode = 'principal'
        foreach ($deployConfigPrincipalType in @('user', 'servicePrincipal')) {
            foreach ($deployConfigPrincipalOptIn in @($false, $true)) {
                Invoke-DeployConfigCase "principal $deployConfigPrincipalType with opt-in $deployConfigPrincipalOptIn" {
                    $script:deployConfigTestState.AccountType = $deployConfigPrincipalType
                    $script:deployConfigTestState.ObjectId = $script:deployConfigTestState.Principal
                    if ($deployConfigPrincipalType -ceq 'servicePrincipal' -and -not $deployConfigPrincipalOptIn) {
                        Assert-DeployConfigThrows { Assert-Operator $script:deployConfigTestState.Subscription -AllowServicePrincipal:$deployConfigPrincipalOptIn } 'service principals are supported only in noninteractive deployment mode'
                        Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 2) 'legacy mode denies SP before directory lookup'
                    }
                    else {
                        $deployConfigOperator = Assert-Operator $script:deployConfigTestState.Subscription -AllowServicePrincipal:$deployConfigPrincipalOptIn
                        $deployConfigExpectedType = if ($deployConfigPrincipalType -ceq 'user') { 'User' } else { 'ServicePrincipal' }
                        Assert-DeployConfigTest ($deployConfigOperator.PrincipalType -ceq $deployConfigExpectedType) 'principalType matches the authenticated identity, not a hardcoded User'
                        Assert-DeployConfigTest ($deployConfigOperator.PrincipalId -ceq $script:deployConfigTestState.Principal -and $deployConfigOperator.TenantId -ceq $script:deployConfigTestState.Tenant) 'verified directory object and tenant are returned unchanged'
                        Assert-DeployConfigTest ($script:deployConfigTestState.Calls.Count -eq 3) 'only subscription inventory, selected account and exact directory lookup occur'
                        $deployConfigLookup = $script:deployConfigTestState.Calls[2].Arguments -join '|'
                        $deployConfigExpectedLookup = if ($deployConfigPrincipalType -ceq 'user') { 'ad|signed-in-user|show|--query|{id:id}' } else { 'ad|sp|show|--id|synthetic-client-id|--query|{id:id}' }
                        Assert-DeployConfigTest ($deployConfigLookup -ceq $deployConfigExpectedLookup) 'SP resolves object ID through ad sp, never application/client ID or browser auth'
                    }
                }
            }
        }
        foreach ($deployConfigBadIdentity in @('not-a-guid', '', '000-invalid')) {
            foreach ($deployConfigPrincipalType in @('user', 'servicePrincipal')) {
                Invoke-DeployConfigCase "invalid directory ID for $deployConfigPrincipalType" {
                    $script:deployConfigTestState.AccountType = $deployConfigPrincipalType; $script:deployConfigTestState.ObjectId = $deployConfigBadIdentity
                    Assert-DeployConfigThrows { Assert-Operator $script:deployConfigTestState.Subscription -AllowServicePrincipal } 'Could not verify the signed-in user object ID'
                }
            }
        }
        foreach ($deployConfigPrincipalFailure in @('inaccessible', 'Disabled', 'unknown-type')) {
            Invoke-DeployConfigCase "principal gate $deployConfigPrincipalFailure" {
                $script:deployConfigTestState.AccountType = 'user'; $script:deployConfigTestState.ObjectId = $script:deployConfigTestState.Principal
                if ($deployConfigPrincipalFailure -ceq 'inaccessible') { $script:deployConfigTestState.Accessible = $false }
                if ($deployConfigPrincipalFailure -ceq 'Disabled') { $script:deployConfigTestState.AccountState = 'Disabled' }
                if ($deployConfigPrincipalFailure -ceq 'unknown-type') { $script:deployConfigTestState.AccountType = 'managedIdentity' }
                try { Assert-DeployConfigThrows { Assert-Operator $script:deployConfigTestState.Subscription -AllowServicePrincipal } '(not an enabled subscription|Azure CLI user is required)' }
                finally { $script:deployConfigTestState.Accessible = $true; $script:deployConfigTestState.AccountState = 'Enabled' }
            }
        }
    }
    finally { Pop-Location }

    # Build a fail-closed source transform. No regex stripping of arbitrary code.
    $deployConfigTokens = $null; $deployConfigParseErrors = $null
    $deployConfigAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $deployConfigTestRoot 'scripts/deploy.ps1'), [ref]$deployConfigTokens, [ref]$deployConfigParseErrors)
    if ($deployConfigParseErrors.Count -or -not $deployConfigAst.ParamBlock -or $deployConfigAst.BeginBlock -or $deployConfigAst.ProcessBlock -or $deployConfigAst.DynamicParamBlock -or $deployConfigAst.EndBlock.Traps) {
        throw 'Unexpected deploy AST structure; review the offline sandbox. No production script was invoked.'
    }
    if ($deployConfigAst.ParamBlock.Attributes.Count -ne 1 -or $deployConfigAst.ParamBlock.Attributes[0].Extent.Text -cne '[CmdletBinding()]') {
        throw 'Unexpected deploy parameter-binding attributes; review the offline sandbox. No production script was invoked.'
    }
    $deployConfigReplacements = @{
        '. (Join-Path $PSScriptRoot ''common.ps1'')' = ''
        '. (Join-Path $PSScriptRoot ''deploy-config.ps1'')' = ''
        '. (Join-Path $PSScriptRoot ''health-checks.ps1'')' = ''
    }
    $deployConfigReplacementCounts = @{}
    $deployConfigBody = @(
        foreach ($deployConfigStatement in $deployConfigAst.EndBlock.Statements) {
            $deployConfigStatementText = $deployConfigStatement.Extent.Text
            if ($deployConfigReplacements.ContainsKey($deployConfigStatementText)) {
                if ($deployConfigReplacementCounts.ContainsKey($deployConfigStatementText)) { throw 'Repeated orchestration boundary; sandbox requires exact-once boundaries.' }
                $deployConfigReplacementCounts[$deployConfigStatementText] = 1
                $deployConfigReplacements[$deployConfigStatementText]
            }
            else { $deployConfigStatementText }
        }
    ) -join "`n"
    if ($deployConfigReplacementCounts.Count -ne 3) { throw 'A required exact dot-source boundary changed; update the sandbox deliberately.' }
    # Only this token-exact early try/finally permits removal of plaintext bindings.
    # Compare parsed tokens so indentation/comments/EOL cannot affect the review.
    $deployConfigExpectedCredentialTry = @'
try {
    $hasUsername = $PSBoundParameters.ContainsKey('Username')
    $hasPassword = $PSBoundParameters.ContainsKey('Password')
    if ($hasUsername -ne $hasPassword) { throw 'Supply both -Username and -Password together, or omit both to reuse existing/supplied credentials.' }
    if ($hasUsername) {
        Assert-FrontendBasicAuthInput -Username $Username -Password $Password
        $frontendCredentialParameters.Secret = Invoke-FrontendBasicAuthHash -Username $Username -Password $Password -Confirmation $Password
    }
}
finally {
    $null = $PSBoundParameters.Remove('Username')
    $null = $PSBoundParameters.Remove('Password')
    $Username = $null
    $Password = $null
}
'@
    $deployConfigCredentialTries = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.TryStatementAst] }, $true))
    if ($deployConfigCredentialTries.Count -ne 1 -or $deployConfigCredentialTries[0].Parent -ne $deployConfigAst.EndBlock) { throw 'Unreviewed early try/finally structure.' }
    $deployConfigExpectedTryTokens = $null; $deployConfigActualTryTokens = $null
    $null = [Management.Automation.Language.Parser]::ParseInput($deployConfigExpectedCredentialTry, [ref]$deployConfigExpectedTryTokens, [ref]$deployConfigParseErrors)
    $null = [Management.Automation.Language.Parser]::ParseInput($deployConfigCredentialTries[0].Extent.Text, [ref]$deployConfigActualTryTokens, [ref]$deployConfigParseErrors)
    $deployConfigExpectedTrySignature = @($deployConfigExpectedTryTokens | Where-Object { $_.Kind -notin @('Comment', 'NewLine', 'EndOfInput') } | ForEach-Object { $_.Text }) -join [char]0
    $deployConfigActualTrySignature = @($deployConfigActualTryTokens | Where-Object { $_.Kind -notin @('Comment', 'NewLine', 'EndOfInput') } | ForEach-Object { $_.Text }) -join [char]0
    if ($deployConfigActualTrySignature -cne $deployConfigExpectedTrySignature) { throw 'Unreviewed credential try/finally; no sandbox execution was attempted.' }
    # ParamBlock.Extent excludes CmdletBinding; retain it so removed switches fail
    # in the real binder before any mocked body statement can run.
    $deployConfigSource = $deployConfigAst.ParamBlock.Attributes[0].Extent.Text + "`n" + $deployConfigAst.ParamBlock.Extent.Text + "`n" + '$PSScriptRoot = $script:DeploySandboxScriptsRoot' + "`n" + $deployConfigBody
    $deployConfigCheckedAst = [Management.Automation.Language.Parser]::ParseInput($deployConfigSource, [ref]$deployConfigTokens, [ref]$deployConfigParseErrors)
    if ($deployConfigParseErrors.Count) { throw ($deployConfigParseErrors.Message -join '; ') }
    $deployConfigAllowedCommands = @('Assert-FrontendBasicAuthInput', 'Invoke-FrontendBasicAuthHash', 'Resolve-DeploymentFrontendBasicAuth', 'Read-DeploymentConfig', 'Get-DeploymentFileEnvironmentMap', 'Assert-Command', 'Test-Path', 'Join-Path', 'Get-Content', 'Get-RootPython', 'Invoke-Native', 'Get-AzdBicepToolPath', 'ConvertFrom-Json', 'Get-AzdEnvironments', 'Where-Object', 'Read-RequiredInput', 'Get-AzdValues', 'Read-Host', 'Write-Warning', 'Get-StorageOperatorCidr', 'Assert-PublicEgressCidr', 'Save-ResolvedDeploymentConfig', 'Assert-Operator', 'Invoke-AzJson', 'Invoke-Azd', 'Get-NativeFailureDetail', 'Assert-ProvidersRegistered', 'ConvertTo-Json', 'Test-OwnedResourceGroup', 'Assert-DeploymentPermissions', 'Get-LiveProvisionImageSettings', 'Resolve-ProvisionImageSettings', 'Write-Host', 'Assert-RequestedChatModel', 'Set-AzdValue', 'Invoke-WithFrontendAuth', 'Initialize-FrontendEntraApplication', 'Set-FrontendEntraRedirectUri', 'Get-RequiredValue', 'Assert-DeployedApplications', 'Assert-DiagnosticsBasicAuthSecret')
    foreach ($deployConfigCommandAst in $deployConfigCheckedAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] }, $true)) {
        if ($deployConfigCommandAst.GetCommandName() -cnotin $deployConfigAllowedCommands -or $deployConfigCommandAst.InvocationOperator -ne [Management.Automation.Language.TokenKind]::Unknown) {
            throw 'Unmocked/dynamic command in deploy body; source details suppressed. Review the offline sandbox.'
        }
    }
    function Assert-DeployConfigReviewedExpressions {
        param([Management.Automation.Language.ScriptBlockAst]$Ast)
        $deployConfigExactTagAssignment = '$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))'
        foreach ($deployConfigMethodAst in $Ast.FindAll({ param($Node) $Node -is [Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
            if ($deployConfigMethodAst.Member.Extent.Text -ceq 'Remove' -and $deployConfigMethodAst.Extent.Text -cin @('$PSBoundParameters.Remove(''Username'')', '$PSBoundParameters.Remove(''Password'')')) { continue }
            # Only the reviewed prefix filter and exact, pure nested encoder are
            # additions. Never allow GetBytes/ToBase64String by method name alone.
            if ($deployConfigMethodAst.Extent.Text -ceq '$name.StartsWith(''CONTENT_'', [StringComparison]::Ordinal)') { continue }
            if ($deployConfigMethodAst.Extent.Text -cin @('[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))', '[Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson)')) {
                $deployConfigEncoderAncestor = $deployConfigMethodAst.Parent
                while ($null -ne $deployConfigEncoderAncestor -and $deployConfigEncoderAncestor -isnot [Management.Automation.Language.AssignmentStatementAst]) { $deployConfigEncoderAncestor = $deployConfigEncoderAncestor.Parent }
                if ($null -ne $deployConfigEncoderAncestor -and $deployConfigEncoderAncestor.Extent.Text -ceq $deployConfigExactTagAssignment) { continue }
            }
            if ($deployConfigMethodAst.Member.Extent.Text -cnotin @('ContainsKey', 'Contains', 'IsNullOrWhiteSpace', 'IsPathRooted', 'Trim', 'EndsWith', 'TryParse', 'IsNaN', 'Split', 'Matches')) {
                throw 'Unreviewed method in deploy body; source details suppressed. Review the offline sandbox.'
            }
        }
        foreach ($deployConfigTypeAst in $Ast.FindAll({ param($Node) $Node -is [Management.Automation.Language.TypeExpressionAst] }, $true)) {
            if ($deployConfigTypeAst.Extent.Text -ceq '[StringComparison]' -and $deployConfigTypeAst.Parent.Extent.Text -ceq '[StringComparison]::Ordinal' -and $deployConfigTypeAst.Parent.Parent.Extent.Text -ceq '$name.StartsWith(''CONTENT_'', [StringComparison]::Ordinal)') { continue }
            if (($deployConfigTypeAst.Extent.Text -ceq '[Convert]' -and $deployConfigTypeAst.Parent.Extent.Text -ceq '[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))') -or
                ($deployConfigTypeAst.Extent.Text -ceq '[Text.Encoding]' -and $deployConfigTypeAst.Parent.Extent.Text -ceq '[Text.Encoding]::UTF8')) {
                $deployConfigEncoderAncestor = $deployConfigTypeAst.Parent
                while ($null -ne $deployConfigEncoderAncestor -and $deployConfigEncoderAncestor -isnot [Management.Automation.Language.AssignmentStatementAst]) { $deployConfigEncoderAncestor = $deployConfigEncoderAncestor.Parent }
                if ($null -ne $deployConfigEncoderAncestor -and $deployConfigEncoderAncestor.Extent.Text -ceq $deployConfigExactTagAssignment) { continue }
            }
            if ($deployConfigTypeAst.TypeName.FullName -cnotin @('IO.Path', 'string', 'regex', 'guid', 'int', 'double', 'bool', 'Globalization.NumberStyles', 'Globalization.CultureInfo', 'System.Collections.IDictionary')) { throw 'Unreviewed type expression in deploy body; source details suppressed. Review the offline sandbox.' }
        }
    }
    Assert-DeployConfigReviewedExpressions $deployConfigCheckedAst
    foreach ($deployConfigContinueAst in $deployConfigCheckedAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.ContinueStatementAst] }, $true)) {
        $deployConfigFilterIf = $deployConfigContinueAst.Parent.Parent
        $deployConfigFilterLoop = $deployConfigFilterIf.Parent.Parent
        if ($deployConfigContinueAst.Extent.Text -cne 'continue' -or
            $deployConfigFilterIf -isnot [Management.Automation.Language.IfStatementAst] -or
            $deployConfigFilterIf.Clauses.Count -ne 1 -or $null -ne $deployConfigFilterIf.ElseClause -or
            $deployConfigFilterIf.Clauses[0].Item1.Extent.Text -cne '$name.StartsWith(''CONTENT_'', [StringComparison]::Ordinal) -or -not $effectiveEnvironmentMap.Contains($key)' -or
            $deployConfigFilterIf.Clauses[0].Item2.Statements.Count -ne 1 -or
            $deployConfigFilterLoop -isnot [Management.Automation.Language.ForEachStatementAst] -or
            $deployConfigFilterLoop.Variable.Extent.Text -cne '$key' -or $deployConfigFilterLoop.Condition.Extent.Text -cne '$environmentMap.Keys') {
            throw 'Unreviewed continue outside the CU/legacy Search environment-map filter; no sandbox execution was attempted.'
        }
    }
    if ($deployConfigCheckedAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true).Count) { throw 'Deploy body may not introduce functions inside the mock sandbox.' }

    Invoke-DeployConfigCase 'sandbox permits only the reviewed tag encoder assignment and CONTENT prefix filter' {
        $deployConfigExpressionTokens = $null; $deployConfigExpressionErrors = $null
        $deployConfigReviewedAst = [Management.Automation.Language.Parser]::ParseInput('$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson)); $name.StartsWith(''CONTENT_'', [StringComparison]::Ordinal)', [ref]$deployConfigExpressionTokens, [ref]$deployConfigExpressionErrors)
        Assert-DeployConfigTest ($deployConfigExpressionErrors.Count -eq 0) 'reviewed expression fixture parses without executing anything'
        Assert-DeployConfigReviewedExpressions $deployConfigReviewedAst
    }
    foreach ($deployConfigRejectedExpression in @(
        '[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))',
        '$other = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson))',
        '$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($other))',
        '$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($resourceGroupTagsJson))',
        '$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson.Trim()))',
        '$values.RESOURCE_GROUP_TAGS_BASE64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson), 0)',
        '[Convert]::FromBase64String($resourceGroupTagsJson)',
        '[Convert]::IsDBNull($resourceGroupTagsJson)',
        '[Convert]',
        '[Text.Encoding]',
        '[Text.Encoding]::UTF8',
        '[Text.Encoding]::UTF8.GetBytes($resourceGroupTagsJson)',
        '[Text.Encoding]::UTF8.GetString($resourceGroupTagsJson)',
        '$other.ToBase64String($resourceGroupTagsJson)',
        '$other.GetBytes($resourceGroupTagsJson)',
        '$name.StartsWith(''CONTENT_UNDERSTANDING_'', [StringComparison]::Ordinal)',
        '$other.StartsWith(''CONTENT_'', [StringComparison]::Ordinal)',
        '$name.StartsWith(''CONTENT_'', [StringComparison]::OrdinalIgnoreCase)'
    )) {
        Invoke-DeployConfigCase "sandbox rejects unreviewed encoding/filter expression: $deployConfigRejectedExpression" {
            $deployConfigExpressionTokens = $null; $deployConfigExpressionErrors = $null
            $deployConfigRejectedAst = [Management.Automation.Language.Parser]::ParseInput($deployConfigRejectedExpression, [ref]$deployConfigExpressionTokens, [ref]$deployConfigExpressionErrors)
            Assert-DeployConfigTest ($deployConfigExpressionErrors.Count -eq 0) 'negative fixture is valid PowerShell but is never executed'
            Assert-DeployConfigThrows { Assert-DeployConfigReviewedExpressions $deployConfigRejectedAst } 'Unreviewed (method|type expression) in deploy body'
        }
    }

    Invoke-DeployConfigCase 'real AST validates and hashes before configuration, removes plaintext, then resolves once for both stages' {
        $deployConfigSaveCalls = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Save-ResolvedDeploymentConfig' }, $true))
        $deployConfigResolverCalls = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Resolve-DeploymentFrontendBasicAuth' }, $true))
        $deployConfigProviderWrites = @($deployConfigAst.FindAll({
            param($Node)
            $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Assert-ProvidersRegistered' -and
                @($Node.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'RegisterMissing' }).Count -eq 1
        }, $true))
        Assert-DeployConfigTest ($deployConfigSaveCalls.Count -eq 1 -and $deployConfigResolverCalls.Count -eq 1 -and $deployConfigProviderWrites.Count -eq 1) 'exactly one resolver, resolved save and provider-registration call exist'
        Assert-DeployConfigTest ($deployConfigResolverCalls[0].Extent.EndOffset -lt $deployConfigSaveCalls[0].Extent.StartOffset -and $deployConfigResolverCalls[0].Extent.EndOffset -lt $deployConfigProviderWrites[0].Extent.StartOffset) 'resolver precedes resolved-file writes and provider registration (not the read-only provider check)'
        $deployConfigResolverElements = $deployConfigResolverCalls[0].CommandElements
        Assert-DeployConfigTest ($deployConfigResolverElements.Count -eq 5 -and $deployConfigResolverElements[1].Extent.Text -ceq '-Values' -and $deployConfigResolverElements[2].Extent.Text -ceq '$values' -and $deployConfigResolverElements[3].Extent.Text -ceq '-ExistingDeployment:($existingEnvironment -or $groupExists -or ($nonInteractive -and $config.ResolvedConfiguration))' -and $deployConfigResolverElements[4] -is [Management.Automation.Language.VariableExpressionAst] -and $deployConfigResolverElements[4].Splatted -and $deployConfigResolverElements[4].Extent.Text -ceq '@frontendCredentialParameters') 'resolver receives original values, all three guarded retry signals and only the credential splat'
        $deployConfigReadCalls = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Read-DeploymentConfig' }, $true))
        Assert-DeployConfigTest ($deployConfigReadCalls.Count -eq 1 -and $deployConfigCredentialTries[0].Extent.EndOffset -lt $deployConfigReadCalls[0].Extent.StartOffset) 'validation/hash and finally cleanup precede the real config loader'
        foreach ($deployConfigCredentialName in @('Username', 'Password')) {
            $deployConfigCredentialParameter = @($deployConfigAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq $deployConfigCredentialName })
            Assert-DeployConfigTest ($deployConfigCredentialParameter.Count -eq 1 -and $deployConfigCredentialParameter[0].StaticType -eq [string]) 'both CLI credential parameters are strings'
        }
        $deployConfigSelectedSecretAssignments = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.AssignmentStatementAst] -and $Node.Left.Extent.Text -ceq '$deploymentFrontendSecret' }, $true))
        Assert-DeployConfigTest ($deployConfigSelectedSecretAssignments.Count -eq 1 -and $deployConfigSelectedSecretAssignments[0].Right.Extent.Text.Contains('Resolve-DeploymentFrontendBasicAuth')) 'selected secret is assigned once to a local, not the persisted values map'
        $deployConfigDisplayGuards = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Assert-GeneratedCredentialDisplayAllowed' }, $true))
        $deployConfigShowParameters = @($deployConfigAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'ShowGeneratedCredentials' })
        Assert-DeployConfigTest ($deployConfigShowParameters.Count -eq 0) 'no credential display switch exists'
        Assert-DeployConfigTest ($deployConfigDisplayGuards.Count -eq 0) 'the obsolete early display guard is absent'
        $deployConfigAuthWrappers = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Invoke-WithFrontendAuth' }, $true))
        Assert-DeployConfigTest ($deployConfigAuthWrappers.Count -eq 2) 'provision and deploy are the only secure-parameter wrapper calls'
        foreach ($deployConfigAuthWrapper in $deployConfigAuthWrappers) {
            $deployConfigSecretParameters = @($deployConfigAuthWrapper.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'Secret' })
            Assert-DeployConfigTest ($deployConfigSecretParameters.Count -eq 1) 'each wrapper explicitly binds Secret rather than resolving again'
            $deployConfigSecretParameterIndex = [array]::IndexOf(@($deployConfigAuthWrapper.CommandElements), $deployConfigSecretParameters[0])
            Assert-DeployConfigTest ($deployConfigAuthWrapper.CommandElements[$deployConfigSecretParameterIndex + 1].Extent.Text -ceq '$deploymentFrontendSecret' -and $deployConfigResolverCalls[0].Extent.EndOffset -lt $deployConfigAuthWrapper.Extent.StartOffset) 'both wrappers receive the same selected local after resolution'
            $deployConfigEntraParameters = @($deployConfigAuthWrapper.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'EntraClientSecret' })
            Assert-DeployConfigTest ($deployConfigEntraParameters.Count -eq 1 -and $deployConfigAuthWrapper.CommandElements[[array]::IndexOf(@($deployConfigAuthWrapper.CommandElements), $deployConfigEntraParameters[0]) + 1].Extent.Text -ceq '$entraClientSecret') 'both wrappers receive the same initialized Entra secret local'
        }
        $deployConfigEntraSecretAssignments = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.AssignmentStatementAst] -and $Node.Left.Extent.Text -ceq '$entraClientSecret' }, $true))
        Assert-DeployConfigTest ($deployConfigEntraSecretAssignments.Count -eq 2 -and $deployConfigEntraSecretAssignments[0].Right.Extent.Text -ceq '$null' -and $deployConfigEntraSecretAssignments[1].Right.Extent.Text.StartsWith('Initialize-FrontendEntraApplication', [StringComparison]::Ordinal)) 'the Entra secret local is cleared, then set only by the app-registration initializer'
    }

    # Review the real auth helpers separately; never import the native hash helper,
    # secret reader or process wrapper into the command-empty orchestration runspace.
    $deployConfigAuthHelperNames = @('Assert-FrontendBasicAuthInput', 'Resolve-DeploymentFrontendBasicAuth')
    $deployConfigAuthHelperSource = $deployConfigAuthHelperNames | ForEach-Object {
        'function ' + $_ + " {`n" + (Get-Item -LiteralPath "Function:$_").Definition + "`n}"
    }
    $deployConfigAuthHelperAst = [Management.Automation.Language.Parser]::ParseInput(($deployConfigAuthHelperSource -join "`n"), [ref]$deployConfigTokens, [ref]$deployConfigParseErrors)
    if ($deployConfigParseErrors.Count) { throw 'Real auth helpers no longer parse; no sandbox execution was attempted.' }
    foreach ($deployConfigAuthCommand in $deployConfigAuthHelperAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] }, $true)) {
        if ($deployConfigAuthCommand.GetCommandName() -cnotin @('Assert-FrontendBasicAuthSecret', 'Get-FrontendBasicAuthSecret', 'Get-FrontendAuthMode') -or $deployConfigAuthCommand.InvocationOperator -ne [Management.Automation.Language.TokenKind]::Unknown) { throw 'Unreviewed command in real auth helpers; review the offline sandbox.' }
    }
    foreach ($deployConfigAuthMethod in $deployConfigAuthHelperAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
        if ($deployConfigAuthMethod.Extent.Text -cnotin @('$PSBoundParameters.ContainsKey(''Secret'')', '$Values.Contains(''FRONTEND_APP_NAME'')', '[Text.Encoding]::UTF8.GetByteCount($Password)')) { throw 'Unreviewed method in real auth helpers; review the offline sandbox.' }
    }
    foreach ($deployConfigAuthType in $deployConfigAuthHelperAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.TypeExpressionAst] }, $true)) {
        if ($deployConfigAuthType.TypeName.FullName -cnotin @('Text.Encoding')) { throw 'Unreviewed type expression in real auth helpers; review the offline sandbox.' }
    }
    Invoke-DeployConfigCase 'real validator/resolver are imported and no automatic-generation or CI helper remains' {
        $deployConfigRealResolver = @($deployConfigAuthHelperAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -ceq 'Resolve-DeploymentFrontendBasicAuth' }, $true))
        Assert-DeployConfigTest ($deployConfigRealResolver.Count -eq 1) 'sandbox imports exactly one real resolver'
        $deployConfigResolverParameters = $deployConfigRealResolver[0].Body.ParamBlock.Parameters
        Assert-DeployConfigTest ($deployConfigResolverParameters.Count -eq 3 -and $deployConfigResolverParameters[0].Name.VariablePath.UserPath -ceq 'Values' -and $deployConfigResolverParameters[1].Name.VariablePath.UserPath -ceq 'ExistingDeployment' -and $deployConfigResolverParameters[2].Name.VariablePath.UserPath -ceq 'Secret') 'resolver has exactly Values, ExistingDeployment and optional explicit Secret'
        Assert-DeployConfigTest (@($deployConfigAuthHelperAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -ceq 'Assert-FrontendBasicAuthInput' }, $true)).Count -eq 1) 'sandbox imports the real input validator'
        $deployConfigCommonAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $deployConfigTestRoot 'scripts/common.ps1'), [ref]$deployConfigTokens, [ref]$deployConfigParseErrors)
        Assert-DeployConfigTest ($deployConfigParseErrors.Count -eq 0) 'common helper source parses without execution'
        $deployConfigRemovedHelpers = @($deployConfigCommonAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -cin @('Assert-GeneratedCredentialDisplayAllowed', 'New-FrontendBasicAuthCredentials', 'Test-FrontendCIEnvironment') }, $true))
        Assert-DeployConfigTest ($deployConfigRemovedHelpers.Count -eq 0) 'obsolete display, automatic-generation and CI-detection helpers are absent from production source'
    }

    # Reuse real configuration/model/identity and auth helpers, but mock every I/O boundary.
    $deployConfigHelperSource = @('Get-DeploymentFileEnvironmentMap', 'Read-DeploymentConfig', 'Assert-RequestedChatModel', 'Get-RequiredValue', 'Assert-Operator', 'Test-OwnedResourceGroup', 'Get-StorageOperatorCidr', 'ConvertTo-NormalizedCidr', 'Assert-PublicEgressCidr', 'Test-CidrContains', 'Get-FrontendAuthMode') | ForEach-Object {
        $deployConfigImportedName = if ($_ -ceq 'Read-DeploymentConfig') { 'Read-SandboxDeploymentConfig' } else { $_ }
        'function ' + $deployConfigImportedName + " {`n" + (Get-Item -LiteralPath "Function:$_").Definition + "`n}"
    }
    $deployConfigHelperSource = @($deployConfigHelperSource) + @($deployConfigAuthHelperSource)
    $deployConfigSandbox = @'
param($DeploySandboxInput, [string]$DeploySandboxSource, [string]$DeploySandboxHelpers)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ExecutionContext.SessionState.Applications.Clear()
$ExecutionContext.SessionState.Scripts.Clear()
$script:DeploySandboxState = @{
    Input = $DeploySandboxInput; Events = [Collections.Generic.List[string]]::new()
    Violations = [Collections.Generic.List[string]]::new(); Writes = @{}; Saves = [Collections.Generic.List[object]]::new()
    AzdCalls = [Collections.Generic.List[object]]::new(); Prompts = 0; HashCalls = 0
    HostMessages = [Collections.Generic.List[string]]::new(); Warnings = [Collections.Generic.List[string]]::new()
    AuthCalls = [Collections.Generic.List[object]]::new(); StageSecrets = [Collections.Generic.List[object]]::new()
    RecoveryCalls = [Collections.Generic.List[object]]::new(); LoaderSnapshots = [Collections.Generic.List[object]]::new()
    Output = [Collections.Generic.List[object]]::new()
    ActiveSecret = ''; InitialSecret = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
}
$script:RepositoryRoot = $DeploySandboxInput.Root
$script:DeploySandboxScriptsRoot = [IO.Path]::Combine($DeploySandboxInput.Root, 'scripts')
$script:ConfigEnvironmentMap = $DeploySandboxInput.Map
$script:AllowedSearchSkus = @('basic', 'standard', 'standard2', 'standard3', 'storage_optimized_l1', 'storage_optimized_l2')
$script:OwnershipTagName = 'pdf-rag-template'; $script:OwnershipTagValue = 'true'
$script:AnalysisDataValidationCode = $DeploySandboxInput.AnalysisDataValidationCode
function Stop-SandboxBoundary {
    param([string]$Message)
    $script:DeploySandboxState.Violations.Add($Message)
    throw "Sandbox boundary violation: $Message"
}
function Add-SandboxEvent {
    param([string]$Event)
    $script:DeploySandboxState.Events.Add($Event)
    if ($Event -ceq $script:DeploySandboxState.Input.FailAt) { throw "Synthetic failure at $Event" }
}
function Join-Path { param([string]$Path, [string]$ChildPath) [IO.Path]::Combine($Path, $ChildPath).Replace('/', [IO.Path]::DirectorySeparatorChar) }
function Assert-Command {
    param([string]$Name)
    if ($Name -cnotin @('az', 'azd')) { Stop-SandboxBoundary 'unexpected executable discovery' }
    Add-SandboxEvent "preflight:$Name"
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    $relative = [IO.Path]::GetRelativePath($script:RepositoryRoot, $LiteralPath).Replace('\', '/')
    if ($PathType -cne 'Leaf' -or $relative -cnotin $script:DeploySandboxState.Input.RequiredFiles) { Stop-SandboxBoundary "unexpected file check $relative" }
    Add-SandboxEvent "file:$relative"
    return $relative -cne $script:DeploySandboxState.Input.MissingFile
}
function Get-Content {
    [CmdletBinding()]
    param([string]$LiteralPath, [switch]$Raw)
    if (-not $Raw) { Stop-SandboxBoundary 'only raw fixture reads are allowed' }
    $relative = [IO.Path]::GetRelativePath($script:RepositoryRoot, $LiteralPath).Replace('\', '/')
    Add-SandboxEvent "read:$relative"
    switch -CaseSensitive ($relative) {
        'config/input.json' { return $script:DeploySandboxState.Input.Json }
        'config/deploy.json' { return $script:DeploySandboxState.Input.Json }
        'config/legacy.json' { return $script:DeploySandboxState.Input.LegacyJson }
        'azure.yaml' { return $script:DeploySandboxState.Input.AzureYaml }
        default { Stop-SandboxBoundary "unexpected fixture read $relative" }
    }
}
function Get-RootPython { Add-SandboxEvent 'python-selection'; return 'NEVER-EXECUTE-PYTHON' }
function Invoke-Native {
    param([string]$Command, [string[]]$Arguments, [string]$Operation)
    $baseImport = 'import sys; sys.exit(1) if sys.version_info[:2] != (3, 12) else None; import azure.ai.projects, azure.identity, pydantic_settings'
    if ($Command -ceq 'NEVER-EXECUTE-PYTHON' -and $Arguments.Count -eq 4 -and $Arguments[0] -ceq '-c' -and
        $Arguments[1] -ceq $script:AnalysisDataValidationCode -and $Arguments[2] -ceq (Join-Path $script:RepositoryRoot 'apps/backend') -and
        $Arguments[3] -ceq (Join-Path $script:RepositoryRoot 'sample-data')) {
        Add-SandboxEvent 'analysis-data-preflight'; return @{ ExitCode = 0; Output = 'fact_sales: 5000 rows, 5 columns' }
    }
    if ($Command -cne 'NEVER-EXECUTE-PYTHON' -or $Arguments.Count -ne 2 -or $Arguments[0] -cne '-c' -or $Arguments[1] -cne $baseImport) { Stop-SandboxBoundary 'unexpected native operation, PDF dependency or AI call; no process can be started' }
    Add-SandboxEvent 'native-preflight'; return @{ ExitCode = 0; Output = '' }
}
function Get-LocalPdfFiles { Stop-SandboxBoundary 'PDF enumeration is forbidden' }
function Get-ChildItem { Stop-SandboxBoundary 'filesystem enumeration is forbidden' }
function Get-AzdBicepToolPath { Add-SandboxEvent 'bicep-preflight' }
function Get-AzdEnvironments { Add-SandboxEvent 'env-list'; return $script:DeploySandboxState.Input.Environments }
function Get-AzdValues {
    param([string]$EnvironmentName)
    Add-SandboxEvent 'env-values'
    if ($script:DeploySandboxState.Writes.Count) {
        $snapshot = $script:DeploySandboxState.Writes.Clone()
        foreach ($outputName in $script:DeploySandboxState.Input.ProvisionOutputs.Keys) { $snapshot[$outputName] = $script:DeploySandboxState.Input.ProvisionOutputs[$outputName] }
        return $snapshot
    }
    return $script:DeploySandboxState.Input.Retained.Clone()
}
function Read-DeploymentConfig {
    param([string]$Path, [System.Collections.IDictionary]$Overrides)
    $snapshot = @{}
    foreach ($key in $Overrides.Keys) { $snapshot[$key] = $Overrides[$key] }
    $script:DeploySandboxState.LoaderSnapshots.Add(@{
        Overrides = $snapshot; BoundDictionary = $Overrides.GetType().FullName -ceq 'System.Management.Automation.PSBoundParametersDictionary'
        UsernameCleared = [string]::IsNullOrEmpty($Username); PasswordCleared = [string]::IsNullOrEmpty($Password)
    })
    Add-SandboxEvent 'config-loader'
    return Read-SandboxDeploymentConfig -Path $Path -Overrides $Overrides
}
function Save-ResolvedDeploymentConfig {
    param($Config, $Values)
    Add-SandboxEvent 'resolved-save'
    $script:DeploySandboxState.Saves.Add(@{ Config = $Config.Clone(); Values = $Values.Clone() })
    return 'mock-resolved-path.json'
}
function Invoke-AzJson {
    param([string[]]$Arguments, [string]$Operation)
    $key = $Arguments -join '|'
    switch -CaseSensitive ($key) {
        'account|list' { Add-SandboxEvent 'account-list'; return @{ id = $script:DeploySandboxState.Input.Subscription; state = 'Enabled' } }
        ('account|show|--subscription|' + $script:DeploySandboxState.Input.Subscription) {
            Add-SandboxEvent 'account-selected'
            return @{ user = @{ type = $script:DeploySandboxState.Input.AccountType; name = 'synthetic-client-id' }; tenantId = '99999999-8888-7777-6666-555555555555' }
        }
        'ad|sp|show|--id|synthetic-client-id|--query|{id:id}' { Add-SandboxEvent 'principal-sp'; return @{ id = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' } }
        'ad|signed-in-user|show|--query|{id:id}' { Add-SandboxEvent 'principal-user'; return @{ id = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' } }
        'account|show' { Add-SandboxEvent 'account-default'; return @{ id = $script:DeploySandboxState.Input.DefaultSubscription } }
        ('group|list|--subscription|' + $script:DeploySandboxState.Input.Subscription) { Add-SandboxEvent 'groups-read'; return $script:DeploySandboxState.Input.Groups }
        ('cognitiveservices|model|list|--location|japaneast|--subscription|' + $script:DeploySandboxState.Input.Subscription) { Add-SandboxEvent 'model-catalog'; return $script:DeploySandboxState.Input.Catalog }
        default { Stop-SandboxBoundary "unexpected Azure read or authentication: $key" }
    }
}
function Invoke-Azd {
    param([string[]]$Arguments, [string]$Operation, [switch]$AllowFailure)
    $script:DeploySandboxState.AzdCalls.Add(@{ Arguments = $Arguments; Operation = $Operation; AllowFailure = [bool]$AllowFailure })
    $key = $Arguments -join '|'
    if ($key -ceq 'auth|login|--check-status|--no-prompt' -and $AllowFailure) {
        Add-SandboxEvent 'auth-check'; return @{ ExitCode = $script:DeploySandboxState.Input.AuthExit; Output = '' }
    }
    $environment = $script:DeploySandboxState.Input.ExpectedEnvironment
    $subscription = $script:DeploySandboxState.Input.Subscription
    if ($key -ceq "env|new|$environment|--subscription|$subscription|--location|japaneast|--no-prompt") { Add-SandboxEvent 'env-new' }
    elseif ($key -ceq "env|select|$environment|--no-prompt") { Add-SandboxEvent 'env-select' }
    elseif ($key -ceq "provision|--environment|$environment|--no-prompt" -or $key -ceq "deploy|--all|--environment|$environment|--no-prompt") {
        if (-not $script:DeploySandboxState.ActiveSecret) { Stop-SandboxBoundary 'provision/deploy must use the explicit secure-parameter wrapper' }
        $script:DeploySandboxState.StageSecrets.Add(@{ Stage = $Arguments[0]; Secret = $script:DeploySandboxState.ActiveSecret })
        Add-SandboxEvent $Arguments[0]
    }
    else { Stop-SandboxBoundary "unexpected azd operation or browser login: $key" }
    return @{ ExitCode = 0; Output = '' }
}
function Get-NativeFailureDetail { param($Result) return ' synthetic authentication failure' }
function Assert-ProvidersRegistered {
    param([string]$SubscriptionId, [switch]$RegisterMissing)
    if ($SubscriptionId -cne $script:DeploySandboxState.Input.Subscription) { Stop-SandboxBoundary 'provider scope changed' }
    if ($RegisterMissing) { Add-SandboxEvent 'providers-register' } else { Add-SandboxEvent 'providers-read' }
}
function Assert-DeploymentPermissions {
    param([string]$SubscriptionId, [string]$ResourceGroupName, [bool]$GroupExists)
    if ($SubscriptionId -cne $script:DeploySandboxState.Input.Subscription -or $ResourceGroupName -cne 'rg-fixed' -or $GroupExists -ne ($script:DeploySandboxState.Input.Groups.Count -gt 0)) { Stop-SandboxBoundary 'permission target changed' }
    Add-SandboxEvent 'permissions'
}
function Resolve-ProvisionImageSettings { param($Values) Add-SandboxEvent 'images-new'; return @{ SERVICE_BACKEND_IMAGE_NAME = ''; SERVICE_FRONTEND_IMAGE_NAME = '' } }
function Get-LiveProvisionImageSettings { param($Values) Add-SandboxEvent 'images-live'; return $script:DeploySandboxState.Input.LiveImages.Clone() }
function Assert-FrontendBasicAuthSecret {
    param([string]$Secret)
    Add-SandboxEvent 'secret-validation'
    if ($Secret -ceq $script:DeploySandboxState.Input.AuthFixtures.InvalidEnvironmentSecret) { throw 'A valid shared ID and bcrypt cost-12 hash are required.' }
    if ($Secret -cnotin @($script:DeploySandboxState.Input.AuthFixtures.CallerSecret, $script:DeploySandboxState.Input.AuthFixtures.RecoveredSecret, $script:DeploySandboxState.Input.AuthFixtures.Explicit.Secret) -or
        $Secret -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}:\$2[by]\$12\$[./A-Za-z0-9]{53}\z') { Stop-SandboxBoundary 'unexpected secret; tests must never consume real credentials' }
}
function Invoke-FrontendBasicAuthHash {
    param([string]$Username, [string]$Password, [string]$Confirmation)
    if ($Username -cne $script:DeploySandboxState.Input.AuthFixtures.Explicit.Username -or
        $Password -cne $script:DeploySandboxState.Input.AuthFixtures.Explicit.Password -or
        $Confirmation -cne $script:DeploySandboxState.Input.AuthFixtures.Explicit.Password) { Stop-SandboxBoundary 'hash stub accepts only the exact synthetic username, password and matching confirmation' }
    $script:DeploySandboxState.HashCalls++
    Add-SandboxEvent 'credential-hash'
    if ($script:DeploySandboxState.Input.HashFailure) { throw 'Credential hashing failed. Helper output was suppressed.' }
    return $script:DeploySandboxState.Input.AuthFixtures.Explicit.Secret
}
function Get-FrontendBasicAuthSecret {
    param([System.Collections.IDictionary]$Values)
    if ($null -ne $env:FRONTEND_BASIC_AUTH_SECRET -or $Values.AZURE_RESOURCE_GROUP -cne 'rg-fixed' -or $Values.AZURE_SUBSCRIPTION_ID -cne $script:DeploySandboxState.Input.Subscription) {
        Stop-SandboxBoundary 'secret recovery requires the exact synthetic existing frontend and no process secret'
    }
    Add-SandboxEvent 'secret-recovery'
    $script:DeploySandboxState.RecoveryCalls.Add(@{ Values = $Values.Clone() })
    if (-not $Values.Contains('FRONTEND_APP_NAME')) { throw 'Synthetic missing frontend app; no credential can be recovered.' }
    if ($Values.FRONTEND_APP_NAME -cne 'ca-frontend-live') { Stop-SandboxBoundary 'unconfigured synthetic frontend app' }
    switch -CaseSensitive ($script:DeploySandboxState.Input.SecretRecovery) {
        'valid' {
            if ($script:DeploySandboxState.Input.StoredSecret -cnotin @($script:DeploySandboxState.Input.AuthFixtures.RecoveredSecret, $script:DeploySandboxState.Input.AuthFixtures.Explicit.Secret)) { Stop-SandboxBoundary 'stored secret must be an allowlisted synthetic recovery fixture' }
            return $script:DeploySandboxState.Input.StoredSecret
        }
        'missing' { throw 'The target frontend has no authentication secret. Run Initialize-FrontendBasicAuth in your terminal before deploying.' }
        'malformed' { throw 'A valid shared ID and bcrypt cost-12 hash are required.' }
        'permission' { throw ('Synthetic permission denied; unsafe recovery diagnostic: ' + $script:DeploySandboxState.Input.AuthFixtures.RecoveredSecret + ' ' + $script:DeploySandboxState.Input.AuthFixtures.Explicit.Password) }
        default { Stop-SandboxBoundary 'unconfigured synthetic secret recovery' }
    }
}
function Set-AzdValue {
    param([string]$EnvironmentName, [string]$Name, [string]$Value)
    if ($EnvironmentName -cne $script:DeploySandboxState.Input.ExpectedEnvironment -or $Name -match '(?i)secret|password|token') { Stop-SandboxBoundary 'unexpected environment write or persisted secret' }
    Add-SandboxEvent "env-set:$Name"
    $script:DeploySandboxState.Writes[$Name] = $Value
}
function Invoke-WithFrontendAuth {
    param($Values, [scriptblock]$Action, [string]$Secret, [string]$EntraClientSecret)
    if ($Values.FRONTEND_AUTH_MODE -ceq 'entra') {
        if ($EntraClientSecret -cne $script:DeploySandboxState.Input.AuthFixtures.EntraSecret -or -not [string]::IsNullOrEmpty($Secret)) { Stop-SandboxBoundary 'Entra wrapper requires only the initialized Entra fixture secret, never a Basic hash' }
        $selectedSecret = $EntraClientSecret
    }
    else {
        if (-not $PSBoundParameters.ContainsKey('Secret') -or $Secret -cnotin @($script:DeploySandboxState.Input.AuthFixtures.CallerSecret, $script:DeploySandboxState.Input.AuthFixtures.RecoveredSecret, $script:DeploySandboxState.Input.AuthFixtures.Explicit.Secret) -or -not [string]::IsNullOrEmpty($EntraClientSecret)) { Stop-SandboxBoundary 'wrapper requires an explicit selected fixture secret' }
        $selectedSecret = $Secret
    }
    Add-SandboxEvent 'auth-wrapper'
    $script:DeploySandboxState.AuthCalls.Add(@{ Secret = $selectedSecret; Values = $Values.Clone() })
    $script:DeploySandboxState.ActiveSecret = $selectedSecret
    try { & $Action }
    finally { $script:DeploySandboxState.ActiveSecret = '' }
}
function Initialize-FrontendEntraApplication {
    param([string]$EnvironmentName, [System.Collections.IDictionary]$Values)
    if ($EnvironmentName -cne $script:DeploySandboxState.Input.ExpectedEnvironment -or $Values.FRONTEND_AUTH_MODE -cne 'entra') { Stop-SandboxBoundary 'Entra app registration only for the selected Entra-mode environment' }
    Add-SandboxEvent 'entra-app'
    if ($Values.Contains('ENTRA_CLIENT_ID')) { Add-SandboxEvent ('entra-app-reuse:' + $Values.ENTRA_CLIENT_ID) }
    $Values.ENTRA_CLIENT_ID = 'c0000000-0000-0000-0000-000000000001'
    $Values.ENTRA_TENANT_ID = $Values.AZURE_TENANT_ID
    $script:DeploySandboxState.Writes['ENTRA_CLIENT_ID'] = $Values.ENTRA_CLIENT_ID
    $script:DeploySandboxState.Writes['ENTRA_TENANT_ID'] = $Values.ENTRA_TENANT_ID
    return $script:DeploySandboxState.Input.AuthFixtures.EntraSecret
}
function Set-FrontendEntraRedirectUri {
    param([System.Collections.IDictionary]$Values)
    if ($Values.FRONTEND_AUTH_MODE -cne 'entra' -or $Values.ENTRA_CLIENT_ID -cne 'c0000000-0000-0000-0000-000000000001') { Stop-SandboxBoundary 'callback registration only for the initialized Entra app' }
    Add-SandboxEvent 'entra-redirect'
}
function Invoke-TestUpload { Stop-SandboxBoundary 'PDF upload child is forbidden' }
function Invoke-TestConfigure { Stop-SandboxBoundary 'Search/CU configuration child is forbidden' }
function Assert-DeployedApplications { param($Values) Add-SandboxEvent 'health' }
function Assert-DiagnosticsBasicAuthSecret {
    param([string]$Secret, [string]$FrontendSecret)
    Add-SandboxEvent 'diagnostics-auth'
}
function Read-Host { $script:DeploySandboxState.Prompts++; Stop-SandboxBoundary 'interactive prompt' }
function Read-RequiredInput { $script:DeploySandboxState.Prompts++; Stop-SandboxBoundary 'interactive required input' }
function Write-Host { param([string]$Object) $script:DeploySandboxState.HostMessages.Add($Object) }
function Write-Warning { param([string]$Message) $script:DeploySandboxState.Warnings.Add($Message) }
. ([scriptblock]::Create($DeploySandboxHelpers))
$deploySandboxFailure = ''; $deploySandboxFailurePosition = ''
try {
    $deploySandboxParameters = $script:DeploySandboxState.Input.Parameters
    & ([scriptblock]::Create($DeploySandboxSource)) @deploySandboxParameters *>&1 | ForEach-Object { $script:DeploySandboxState.Output.Add($_) }
}
catch { $deploySandboxFailure = $_.Exception.Message; $deploySandboxFailurePosition = $_.ScriptStackTrace }
[pscustomobject]@{
    Error = $deploySandboxFailure; ErrorPosition = $deploySandboxFailurePosition; Events = $script:DeploySandboxState.Events.ToArray()
    Violations = $script:DeploySandboxState.Violations.ToArray(); Prompts = $script:DeploySandboxState.Prompts
    Writes = $script:DeploySandboxState.Writes; Saves = $script:DeploySandboxState.Saves.ToArray()
    AzdCalls = $script:DeploySandboxState.AzdCalls.ToArray(); HashCalls = $script:DeploySandboxState.HashCalls
    HostMessages = $script:DeploySandboxState.HostMessages.ToArray(); Warnings = $script:DeploySandboxState.Warnings.ToArray()
    AuthCalls = $script:DeploySandboxState.AuthCalls.ToArray(); StageSecrets = $script:DeploySandboxState.StageSecrets.ToArray()
    RecoveryCalls = $script:DeploySandboxState.RecoveryCalls.ToArray()
    LoaderSnapshots = $script:DeploySandboxState.LoaderSnapshots.ToArray(); Output = $script:DeploySandboxState.Output.ToArray()
    InitialSecret = $script:DeploySandboxState.InitialSecret
    FinalSecret = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
}
'@
    function New-DeploySandboxInput {
        $deployConfigSandboxFixture = New-DeployConfigFixture
        $deployConfigSandboxFixture.AutoGenerateNames = $false; $deployConfigSandboxFixture.RegisterProviders = $false
        $deployConfigSandboxFixture.environmentName = 'fixed-env'; $deployConfigSandboxFixture.resourceGroupName = 'rg-fixed'; $deployConfigSandboxFixture.DeploymentId = 'tg-1234abcd'
        return @{
            Root = Join-Path $deployConfigTemporaryRoot 'virtual-only-no-files'
            Map = $script:ConfigEnvironmentMap; Json = ConvertTo-Json $deployConfigSandboxFixture; Fixture = $deployConfigSandboxFixture
            Parameters = @{ ConfigFile = 'config/input.json' }; LegacyJson = '{}'; ExpectedEnvironment = 'fixed-env'
            Subscription = $script:deployConfigTestState.Subscription; DefaultSubscription = $script:deployConfigTestState.Subscription
            Environments = @(); Retained = @{}; Groups = @(); ProvisionOutputs = @{}; AccountType = 'servicePrincipal'; AuthExit = 0; MissingFile = ''; FailAt = ''
            Catalog = @(New-DeployConfigCatalogEntry); HasSecret = $true; SecretRecovery = 'valid'; IsCI = $false; HashFailure = $false
            AuthFixtures = $script:deployConfigTestState.AuthFixtures
            EnvironmentSecret = $script:deployConfigTestState.AuthFixtures.CallerSecret
            StoredSecret = $script:deployConfigTestState.AuthFixtures.RecoveredSecret
            RequiredFiles = @(
                'azure.yaml', 'infra/main.bicep', 'infra/main.parameters.json', 'infra/resources.bicep',
                'apps/backend/src/clients.py', 'apps/backend/Dockerfile.preview', 'apps/backend/requirements.txt',
                'apps/backend/src/preview.py', 'apps/backend/src/service_agent.py', 'apps/backend/src/service_mcp.py',
                'apps/backend/src/service_catalog.py', 'apps/backend/src/analysis_worker.py',
                'sample-data/ontology.json', '.dockerignore',
                'apps/frontend/Dockerfile', 'apps/frontend/package-lock.json'
            )
            AnalysisDataValidationCode = $script:AnalysisDataValidationCode
            AzureYaml = [IO.File]::ReadAllText((Join-Path $deployConfigTestRoot 'azure.yaml'))
            LiveImages = @{ FRONTEND_APP_NAME = 'ca-frontend-live'; SERVICE_BACKEND_IMAGE_NAME = 'owned.azurecr.io/backend:ready'; SERVICE_FRONTEND_IMAGE_NAME = 'owned.azurecr.io/frontend:ready' }
        }
    }
    function Invoke-DeploySandbox {
        param([hashtable]$InputConfiguration)
        $deployConfigInitialState = [Management.Automation.Runspaces.InitialSessionState]::Create()
        $deployConfigInitialState.LanguageMode = [Management.Automation.PSLanguageMode]::FullLanguage
        foreach ($deployConfigPureCommand in @('Set-StrictMode', 'Where-Object', 'ForEach-Object', 'ConvertFrom-Json', 'ConvertTo-Json')) {
            $deployConfigCmdlet = Get-Command $deployConfigPureCommand -CommandType Cmdlet
            $deployConfigInitialState.Commands.Add([Management.Automation.Runspaces.SessionStateCmdletEntry]::new($deployConfigPureCommand, $deployConfigCmdlet.ImplementingType, $null))
        }
        $deployConfigInitialState.Providers.Add([Management.Automation.Runspaces.SessionStateProviderEntry]::new('Environment', [Microsoft.PowerShell.Commands.EnvironmentProvider], $null))
        $deployConfigRunspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($deployConfigInitialState)
        $deployConfigPipeline = [Management.Automation.PowerShell]::Create()
        try {
            if ($InputConfiguration.EnvironmentSecret -cnotin @($script:deployConfigTestState.AuthFixtures.CallerSecret, $script:deployConfigTestState.AuthFixtures.InvalidEnvironmentSecret)) { throw 'Environment fixture is not allowlisted.' }
            if ($InputConfiguration.HasSecret) { $env:FRONTEND_BASIC_AUTH_SECRET = $InputConfiguration.EnvironmentSecret }
            else { Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue }
            $env:CI = if ($InputConfiguration.IsCI) { 'true' } else { 'false' }
            $deployConfigRunspace.Open(); $deployConfigPipeline.Runspace = $deployConfigRunspace
            $null = $deployConfigPipeline.AddScript($deployConfigSandbox).AddArgument($InputConfiguration).AddArgument($deployConfigSource).AddArgument(($deployConfigHelperSource -join "`n"))
            $deployConfigSandboxResults = @($deployConfigPipeline.Invoke())
            if ($deployConfigPipeline.Streams.Error.Count -or $deployConfigPipeline.Streams.Warning.Count -or $deployConfigPipeline.Streams.Information.Count -or $deployConfigPipeline.Streams.Verbose.Count -or $deployConfigPipeline.Streams.Debug.Count -or $deployConfigSandboxResults.Count -ne 1) { throw 'Sandbox infrastructure failed; unexpected stream contents suppressed.' }
            $deployConfigSandboxResult = $deployConfigSandboxResults[0]
            Assert-DeployConfigTest ($deployConfigSandboxResult.Violations.Count -eq 0) 'sandbox did not attempt an unmocked boundary'
            Assert-DeployConfigTest ($deployConfigSandboxResult.Prompts -eq 0) 'sandbox never attempted a prompt'
            Assert-DeployConfigTest (@($deployConfigSandboxResult.Events | Where-Object { $_ -match '^(?:pdf-|page-|upload[:\-]|configure[:\-]|container-opt-in:|cu[:\-]|ai[:\-]|indexer[:\-]|inference[:\-])' }).Count -eq 0) 'no PDF enumeration, page dependency, ingestion, indexing or AI inference event occurs on any path'
            Assert-DeployConfigTest ($deployConfigSandboxResult.InitialSecret -ceq $deployConfigSandboxResult.FinalSecret) 'resolver and mocked stage handoff do not change the supplied process secret or create one'
            Assert-DeploySandboxCredentialIsolation $deployConfigSandboxResult
            return $deployConfigSandboxResult
        }
        finally { $deployConfigPipeline.Dispose(); $deployConfigRunspace.Dispose() }
    }
    function Assert-DeploySandboxCredentialIsolation {
        param($Result)
        $deployConfigCapturedWrites = ConvertTo-Json -InputObject @($Result.LoaderSnapshots, $Result.Saves, $Result.Writes, $Result.AzdCalls, @($Result.AuthCalls | ForEach-Object { $_.Values }), @($Result.RecoveryCalls | ForEach-Object { $_.Values })) -Depth 20
        $deployConfigCapturedOutput = ($Result.HostMessages + $Result.Warnings + $Result.Output + @($Result.Error, $Result.ErrorPosition)) -join "`n"
        foreach ($deployConfigFixtureSecret in @($script:deployConfigTestState.AuthFixtures.CallerSecret, $script:deployConfigTestState.AuthFixtures.RecoveredSecret, $script:deployConfigTestState.AuthFixtures.Explicit.Secret)) {
            $deployConfigFixtureHash = $deployConfigFixtureSecret.Split(':', 2)[1]
            Assert-DeployConfigTest (-not $deployConfigCapturedWrites.Contains($deployConfigFixtureSecret) -and -not $deployConfigCapturedWrites.Contains($deployConfigFixtureHash)) 'neither the full secret nor its hash enters resolved snapshots, azd values/arguments or either stage values map'
            Assert-DeployConfigTest (-not $deployConfigCapturedOutput.Contains($deployConfigFixtureSecret) -and -not $deployConfigCapturedOutput.Contains($deployConfigFixtureHash)) 'neither terminal capture nor sanitized failure contains the full secret or its hash alone'
        }
        foreach ($deployConfigPlainFixture in @($script:deployConfigTestState.AuthFixtures.Explicit.Username, $script:deployConfigTestState.AuthFixtures.Explicit.Password, $script:deployConfigTestState.AuthFixtures.InvalidEnvironmentSecret, $script:deployConfigTestState.AuthFixtures.EntraSecret)) {
            Assert-DeployConfigTest (-not $deployConfigCapturedWrites.Contains($deployConfigPlainFixture)) 'no plaintext fixture enters config-loader overrides, resolved snapshots, logs or azd writes'
            Assert-DeployConfigTest (-not $deployConfigCapturedOutput.Contains($deployConfigPlainFixture)) 'success, failure and final output never display a credential fixture'
        }
        Assert-DeployConfigTest ($Result.Output.Count -eq 0) 'no uncaptured success, error, diagnostic or log stream escapes the mocked body'
        Assert-DeployConfigTest ($Result.HashCalls -le 1 -and @($Result.Events | Where-Object { $_ -ceq 'credential-hash' }).Count -eq $Result.HashCalls) 'explicit credentials are hashed at most once per invocation'
        foreach ($deployConfigLoaderSnapshot in $Result.LoaderSnapshots) {
            Assert-DeployConfigTest ($deployConfigLoaderSnapshot.BoundDictionary -and -not $deployConfigLoaderSnapshot.Overrides.ContainsKey('Username') -and -not $deployConfigLoaderSnapshot.Overrides.ContainsKey('Password')) 'real bound-parameter dictionary reaches config loading only after credential removal'
            Assert-DeployConfigTest ($deployConfigLoaderSnapshot.UsernameCleared -and $deployConfigLoaderSnapshot.PasswordCleared) 'both typed plaintext locals are cleared before config loading'
        }
        foreach ($deployConfigCapturedMap in @($Result.Writes) + @($Result.Saves | ForEach-Object { $_.Values }) + @($Result.AuthCalls | ForEach-Object { $_.Values }) + @($Result.RecoveryCalls | ForEach-Object { $_.Values })) {
            Assert-DeployConfigTest (-not $deployConfigCapturedMap.ContainsKey('RESOURCE_GROUP_TAGS_JSON')) 'raw tag JSON never enters azd writes, resolved-save values, recovery or either secure stage map'
            Assert-DeployConfigTest (@($deployConfigCapturedMap.Keys | Where-Object { $_ -clike 'CONTENT_*' }).Count -eq 0) 'all CONTENT-prefixed settings are excluded at every captured orchestration boundary'
        }
        foreach ($deployConfigSaveSnapshot in $Result.Saves) {
            Assert-DeployConfigTest (-not $deployConfigSaveSnapshot.Config.ContainsKey('RESOURCE_GROUP_TAGS_JSON') -and -not $deployConfigSaveSnapshot.Config.ContainsKey('RESOURCE_GROUP_TAGS_BASE64')) 'tag transport never becomes input configuration metadata'
        }
    }
    function Assert-DeploySandboxTags {
        param($Result, [System.Collections.IDictionary]$Expected)
        # Decode only in the outer test process. These methods/types are never
        # added to the command-empty deploy-body sandbox's expression allowlist.
        foreach ($deployConfigTagMap in @($Result.Writes, $Result.Saves[0].Values) + @($Result.AuthCalls | ForEach-Object { $_.Values })) {
            $deployConfigTagBase64 = $deployConfigTagMap.RESOURCE_GROUP_TAGS_BASE64
            Assert-DeployConfigTest ($deployConfigTagBase64 -cmatch '\A[A-Za-z0-9+/]+={0,2}\z') 'tags use nonempty single-line JSON-safe Base64 at the saver, azd and both stage boundaries'
            $deployConfigTagJson = [Text.UTF8Encoding]::new($false, $true).GetString([Convert]::FromBase64String($deployConfigTagBase64))
            $deployConfigDecodedTags = ConvertFrom-Json -InputObject $deployConfigTagJson -AsHashtable
            Assert-DeployConfigTest ($deployConfigDecodedTags.Count -eq $Expected.Count) 'decoded tags contain exactly the live group tag keys, not stale retained transport'
            foreach ($deployConfigExpectedTagKey in $Expected.Keys) {
                Assert-DeployConfigTest ($deployConfigExpectedTagKey -cin $deployConfigDecodedTags.Keys -and $deployConfigDecodedTags[$deployConfigExpectedTagKey] -ceq $Expected[$deployConfigExpectedTagKey]) 'tag key spelling and Unicode/special-character values survive the real encoder unchanged'
            }
            if ($Expected.Count -eq 0) {
                Assert-DeployConfigTest ($deployConfigTagBase64 -ceq 'e30=' -and $deployConfigTagJson -ceq '{}') 'no live tags produces canonical encoded empty object, never empty or stale transport'
            }
            Assert-DeployConfigTest ($deployConfigTagBase64 -ceq $Result.Writes.RESOURCE_GROUP_TAGS_BASE64) 'one fresh transport value reaches resolved-save values, azd and both stages unchanged'
        }
    }
    function Assert-DeploySandboxNoWrites {
        param($Result)
        Assert-DeployConfigTest ($Result.Saves.Count -eq 0 -and $Result.Writes.Count -eq 0 -and $Result.AuthCalls.Count -eq 0) 'failure occurs before resolved saves, azd setting writes or secure stage handoff'
        foreach ($deployConfigForbiddenWriteStage in @('resolved-save', 'providers-register', 'model-catalog', 'env-new', 'env-select', 'provision', 'deploy', 'health')) {
            Assert-DeployConfigTest ($Result.Events -cnotcontains $deployConfigForbiddenWriteStage) "no $deployConfigForbiddenWriteStage after credential preflight rejection"
        }
    }
    function Assert-DeploySandboxUpfrontRejection {
        param($Result, [string]$Pattern, [switch]$WithoutConfigFile)
        Assert-DeployConfigTest ($Result.Error -match $Pattern) 'obsolete input receives actionable non-secret rejection guidance'
        $deployConfigExpectedEarlyEvents = if ($WithoutConfigFile) { @() } else { @('config-loader', 'read:config/input.json') }
        Assert-DeployConfigTest (($Result.Events -join '|') -ceq ($deployConfigExpectedEarlyEvents -join '|')) 'rejection precedes executable discovery, required-file checks, SDK checks, filesystem scans and all Azure/environment reads'
        Assert-DeployConfigTest ($Result.AzdCalls.Count -eq 0 -and $Result.RecoveryCalls.Count -eq 0 -and $Result.HashCalls -eq 0) 'no azd authentication, environment operation or secret recovery occurs for obsolete input'
        Assert-DeployConfigTest ($Result.HostMessages.Count -eq 0 -and $Result.Warnings.Count -eq 0) 'upfront rejection emits no orchestration diagnostics'
        Assert-DeploySandboxNoWrites $Result
    }
    function Assert-DeploySandboxExplicitOnce {
        param($Result)
        Assert-DeployConfigTest ($Result.HashCalls -eq 1 -and $Result.RecoveryCalls.Count -eq 0) 'supplied username/password hash exactly once and never trigger recovery'
        Assert-DeployConfigTest ($Result.LoaderSnapshots.Count -eq 1 -and [array]::IndexOf($Result.Events, 'credential-hash') -lt [array]::IndexOf($Result.Events, 'config-loader')) 'hashing precedes config loading'
        foreach ($deployConfigExplicitBoundary in @('preflight:az', 'preflight:azd', 'resolved-save')) {
            Assert-DeployConfigTest ([array]::IndexOf($Result.Events, 'credential-hash') -lt [array]::IndexOf($Result.Events, $deployConfigExplicitBoundary)) 'hashing precedes prerequisites and writes'
        }
    }
    function Assert-DeploySandboxSuccess {
        param($Result, [string]$ExpectedSecret = '', [string]$ExpectedDiagnostics = 'false')
        Assert-DeployConfigTest ([string]::IsNullOrEmpty($Result.Error)) 'mocked orchestration succeeds without rendering unexpected diagnostics'
        foreach ($deployConfigStage in @('provision', 'deploy', 'health')) {
            Assert-DeployConfigTest (@($Result.Events | Where-Object { $_ -ceq $deployConfigStage }).Count -eq 1) "exactly one $deployConfigStage stage"
        }
        Assert-DeployConfigTest ([array]::IndexOf($Result.Events, 'resolved-save') -lt [array]::IndexOf($Result.Events, 'provision')) 'resolved save precedes provision'
        Assert-DeployConfigTest ([array]::IndexOf($Result.Events, 'provision') -lt [array]::IndexOf($Result.Events, 'deploy') -and [array]::IndexOf($Result.Events, 'deploy') -lt [array]::IndexOf($Result.Events, 'health')) 'only provision/deploy/health run, in order, without PDF or Search ingestion'
        Assert-DeployConfigTest ($Result.Writes.PDF_PREVIEW_ENABLED -ceq 'false' -and $Result.Writes.DIAGNOSTICS_ENABLED -ceq $ExpectedDiagnostics) 'shopping deployment always writes false for PDF preview, and diagnostics only after an explicit opt-in'
        Assert-DeployConfigTest (@($Result.Writes.Keys | Where-Object { $_ -clike 'CONTENT_*' }).Count -eq 0 -and @($Result.Saves[0].Values.Keys | Where-Object { $_ -clike 'CONTENT_*' }).Count -eq 0) 'obsolete CU environment settings are neither written nor passed to the resolved saver'
        Assert-DeployConfigTest ($Result.Writes.CONTAINER_MAX_REPLICAS -ceq '1' -and $Result.Writes.CONTAINER_MIN_REPLICAS -cin @('0', '1')) 'every successful shopping deployment keeps exactly one maximum replica and zero or one minimum replica'
        Assert-DeployConfigTest ($Result.Writes.CHAT_MODEL_NAME -ceq 'gpt-5.4-mini' -and $Result.Writes.CHAT_MODEL_VERSION -ceq '2026-03-17') 'azd receives the exact requested model and version'
        Assert-DeployConfigTest ($Result.Writes.DEPLOYMENT_ID -ceq 'tg-1234abcd') 'azd receives the explicit deployment identity'
        Assert-DeployConfigTest ($Result.Writes.AZURE_PRINCIPAL_TYPE -ceq 'ServicePrincipal') 'config mode opts in to SP and persists the correct principal type'
        Assert-DeployConfigTest ($Result.Saves.Count -eq 1 -and $Result.Saves[0].Values.CHAT_MODEL_NAME -ceq 'gpt-5.4-mini' -and $Result.Saves[0].Values.CHAT_MODEL_VERSION -ceq '2026-03-17') 'resolved save captures the exact requested model before cloud writes'
        $deployConfigExpectedStageSecret = if ($ExpectedSecret) { $ExpectedSecret } elseif ($Result.HashCalls -eq 1) { $script:deployConfigTestState.AuthFixtures.Explicit.Secret } elseif ($null -ne $Result.InitialSecret) { $script:deployConfigTestState.AuthFixtures.CallerSecret } else { $script:deployConfigTestState.AuthFixtures.RecoveredSecret }
        Assert-DeployConfigTest ($Result.AuthCalls.Count -eq 2 -and $Result.StageSecrets.Count -eq 2) 'both provision and deploy receive exactly one explicit secret handoff'
        foreach ($deployConfigAuthCall in $Result.AuthCalls) { Assert-DeployConfigTest ($deployConfigAuthCall.Secret -ceq $deployConfigExpectedStageSecret) 'the same selected hash is passed unchanged through both wrappers' }
        foreach ($deployConfigStageSecret in $Result.StageSecrets) { Assert-DeployConfigTest ($deployConfigStageSecret.Secret -ceq $deployConfigExpectedStageSecret) 'the native boundary is reached only under the selected secure-parameter wrapper' }
        Assert-DeployConfigTest ($Result.StageSecrets[0].Stage -ceq 'provision' -and $Result.StageSecrets[1].Stage -ceq 'deploy') 'selected hash covers the correct provision/deploy actions'
        foreach ($deployConfigAzdCall in $Result.AzdCalls) {
            Assert-DeployConfigTest ($deployConfigAzdCall.Arguments -ccontains '--no-prompt') 'every azd operation is noninteractive'
            if ($deployConfigAzdCall.Arguments[0] -ceq 'auth') { Assert-DeployConfigTest (($deployConfigAzdCall.Arguments -join '|') -ceq 'auth|login|--check-status|--no-prompt') 'authentication only checks status, never opens browser/device-code login' }
        }
    }
    Invoke-DeployConfigCase 'mocked full config orchestration with read-only provider checks' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'providers-read' -and $deployConfigResult.Events -cnotcontains 'providers-register') 'no provider registration without explicit approval'
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'secret-validation' -and $deployConfigResult.Events -cnotcontains 'secret-recovery') 'a new app with a caller secret never attempts retained secret recovery'
        $deployConfigRuntimeDefaults = New-DeployConfigRuntimeDefaults
        foreach ($deployConfigMapName in @($deployConfigActiveRuntimeKeys | ForEach-Object { $deployConfigRuntimeMap[$_] })) {
            Assert-DeployConfigTest ($deployConfigResult.Writes.ContainsKey($deployConfigMapName) -and $deployConfigResult.Writes[$deployConfigMapName] -ceq $deployConfigRuntimeDefaults[$deployConfigMapName]) "omitted runtime option receives the exact default for $deployConfigMapName"
            Assert-DeployConfigTest ($deployConfigResult.Saves[0].Values.ContainsKey($deployConfigMapName) -and $deployConfigResult.Saves[0].Values[$deployConfigMapName] -ceq $deployConfigRuntimeDefaults[$deployConfigMapName]) "resolved save receives the effective default for $deployConfigMapName"
        }
        Assert-DeploySandboxTags $deployConfigResult @{}
        Assert-DeployConfigTest ($deployConfigResult.Writes.CONTAINER_MIN_REPLICAS -ceq '0' -and $deployConfigResult.Saves[0].Values.CONTAINER_MAX_REPLICAS -ceq '1') 'omitted scale settings default to min zero and max one before any save or write'
        $deployConfigTargetMessage = "Target: environment=fixed-env; group=rg-fixed; subscription=$($deployConfigSandboxInput.Subscription); location=japaneast"
        Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -ceq $deployConfigTargetMessage }).Count -eq 1) 'target summary is unchanged and emitted exactly once without tag transport values'
        foreach ($deployConfigLegacyKey in $deployConfigLegacySearchKeys) {
            $deployConfigLegacyName = if ($deployConfigLegacyKey -ceq 'searchSku') { 'SEARCH_SKU' } else { $deployConfigRuntimeMap[$deployConfigLegacyKey] }
            Assert-DeployConfigTest (-not $deployConfigResult.Writes.ContainsKey($deployConfigLegacyName) -and -not $deployConfigResult.Saves[0].Values.ContainsKey($deployConfigLegacyName)) 'new deployments neither default nor persist Search settings'
        }
    }
    Invoke-DeployConfigCase 'Entra mode deploys without Basic credentials and hands only the Entra secret to provision/deploy' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Fixture.frontendAuthMode = 'entra'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult -ExpectedSecret $deployConfigSandboxInput.AuthFixtures.EntraSecret
        Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'secret-validation' -and $deployConfigResult.Events -cnotcontains 'secret-recovery' -and $deployConfigResult.HashCalls -eq 0) 'Entra mode never validates, recovers or hashes a Basic credential'
        $deployConfigEntraEvents = @($deployConfigResult.Events)
        Assert-DeployConfigTest ([array]::IndexOf($deployConfigEntraEvents, 'resolved-save') -lt [array]::IndexOf($deployConfigEntraEvents, 'entra-app') -and
            [array]::IndexOf($deployConfigEntraEvents, 'env-set:FRONTEND_AUTH_MODE') -lt [array]::IndexOf($deployConfigEntraEvents, 'entra-app') -and
            [array]::IndexOf($deployConfigEntraEvents, 'entra-app') -lt [array]::IndexOf($deployConfigEntraEvents, 'provision') -and
            [array]::IndexOf($deployConfigEntraEvents, 'provision') -lt [array]::IndexOf($deployConfigEntraEvents, 'entra-redirect') -and
            [array]::IndexOf($deployConfigEntraEvents, 'entra-redirect') -lt [array]::IndexOf($deployConfigEntraEvents, 'deploy')) 'app registration follows saved settings and precedes provision; the callback is registered before app deployment'
        Assert-DeployConfigTest ($deployConfigResult.Writes.FRONTEND_AUTH_MODE -ceq 'entra' -and $deployConfigResult.Saves[0].Values.FRONTEND_AUTH_MODE -ceq 'entra' -and $deployConfigResult.Writes.ENTRA_CLIENT_ID -ceq 'c0000000-0000-0000-0000-000000000001') 'Entra mode and app ID persist for retries; the secret does not'
        Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -like '*Entra ID sign-in (this tenant) is required*' }).Count -eq 1 -and
            @($deployConfigResult.HostMessages | Where-Object { $_ -like '*az ad app delete --id c0000000-0000-0000-0000-000000000001*' }).Count -eq 1) 'operator sees the access mode and the out-of-group app cleanup command'
    }
    Invoke-DeployConfigCase 'Entra mode rejects Username/Password before any write' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Fixture.frontendAuthMode = 'entra'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigSandboxInput.Parameters.Username = $deployConfigSandboxInput.AuthFixtures.Explicit.Username
        $deployConfigSandboxInput.Parameters.Password = $deployConfigSandboxInput.AuthFixtures.Explicit.Password
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ($deployConfigResult.Error -match 'FrontendAuthMode entra uses Entra ID sign-in\. Omit -Username and -Password') 'Basic credentials are rejected rather than silently ignored'
        Assert-DeploySandboxNoWrites $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'entra-app') 'no app registration is created after rejection'
    }
    Invoke-DeployConfigCase 'unknown FrontendAuthMode fails before any write' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Fixture.frontendAuthMode = 'saml'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ($deployConfigResult.Error -ceq 'FrontendAuthMode must be basic or entra.') 'only basic or entra are accepted'
        Assert-DeploySandboxNoWrites $deployConfigResult
    }
    Invoke-DeployConfigCase 'existing Entra-mode environment cannot be switched back to Basic' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Fixture.frontendAuthMode = 'basic'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
        $deployConfigSandboxInput.Retained = @{ FRONTEND_AUTH_MODE = 'entra' }
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ($deployConfigResult.Error -match 'Switching it back to Basic authentication is not supported') 'Entra environments are never silently downgraded to the shared Basic login'
        Assert-DeploySandboxNoWrites $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.RecoveryCalls.Count -eq 0) 'no Basic secret recovery is attempted for Entra-mode environments'
    }
    Invoke-DeployConfigCase 'retained Entra mode is kept when the ConfigFile omits FrontendAuthMode' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
        $deployConfigSandboxInput.Retained = @{ FRONTEND_AUTH_MODE = 'entra'; ENTRA_CLIENT_ID = 'c0000000-0000-0000-0000-000000000001'; ENTRA_TENANT_ID = '99999999-8888-7777-6666-555555555555' }
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult -ExpectedSecret $deployConfigSandboxInput.AuthFixtures.EntraSecret
        Assert-DeployConfigTest ($deployConfigResult.Writes.FRONTEND_AUTH_MODE -ceq 'entra' -and $deployConfigResult.RecoveryCalls.Count -eq 0) 'retries stay in Entra mode without Basic secret recovery'
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'entra-app-reuse:c0000000-0000-0000-0000-000000000001') 'reruns hand the saved app registration ID to the initializer so no second registration is created'
    }
    Invoke-DeployConfigCase 'a new Entra environment starts without a saved app registration ID' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Fixture.frontendAuthMode = 'entra'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ([string]::IsNullOrEmpty($deployConfigResult.Error) -and @($deployConfigResult.Events | Where-Object { $_ -clike 'entra-app-reuse:*' }).Count -eq 0) 'only a retained ID is reused'
    }
    foreach ($deployConfigEmptyTagGroup in @('no-group', 'absent-tags', 'null-tags', 'empty-tags')) {
        Invoke-DeployConfigCase "empty tags are recomputed safely with stale retained transport: $deployConfigEmptyTagGroup" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
            $deployConfigSandboxInput.Retained = @{ RESOURCE_GROUP_TAGS_JSON = 'stale "invalid\raw'; RESOURCE_GROUP_TAGS_BASE64 = 'not-valid-base64' }
            if ($deployConfigEmptyTagGroup -cne 'no-group') {
                $deployConfigSandboxInput.Fixture.AllowExistingResourceGroup = $true
                $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast' })
                if ($deployConfigEmptyTagGroup -ceq 'null-tags') { $deployConfigSandboxInput.Groups[0].tags = $null }
                if ($deployConfigEmptyTagGroup -ceq 'empty-tags') { $deployConfigSandboxInput.Groups[0].tags = @{} }
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeploySandboxTags $deployConfigResult @{}
            Assert-DeployConfigTest ($deployConfigSandboxInput.Retained.RESOURCE_GROUP_TAGS_JSON -ceq 'stale "invalid\raw' -and $deployConfigSandboxInput.Retained.RESOURCE_GROUP_TAGS_BASE64 -ceq 'not-valid-base64') 'ignoring stale transport does not mutate retained caller values'
        }
    }
    foreach ($deployConfigPermissionCLI in @('absent', 'true', 'false')) {
        foreach ($deployConfigPermissionJSON in @('absent', 'true', 'false')) {
            Invoke-DeployConfigCase "shopping CU permission gate CLI=$deployConfigPermissionCLI ConfigFile=$deployConfigPermissionJSON" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                if ($deployConfigPermissionJSON -cne 'absent') { $deployConfigSandboxInput.Fixture.ProvisionPageContainer = $deployConfigPermissionJSON -ceq 'true' }
                if ($deployConfigPermissionCLI -cne 'absent') { $deployConfigSandboxInput.Parameters.ProvisionPageContainer = [switch]::new($deployConfigPermissionCLI -ceq 'true') }
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                $deployConfigEffectivePermission = if ($deployConfigPermissionCLI -ceq 'absent') { $deployConfigPermissionJSON -ceq 'true' } else { $deployConfigPermissionCLI -ceq 'true' }
                if ($deployConfigEffectivePermission) {
                    Assert-DeploySandboxUpfrontRejection $deployConfigResult 'without PDF ingestion.*ProvisionPageContainer: false.*standalone PDF utilities'
                }
                else {
                    Assert-DeploySandboxSuccess $deployConfigResult
                    Assert-DeployConfigTest ($deployConfigResult.Saves[0].Config.ProvisionPageContainer -is [bool] -and -not $deployConfigResult.Saves[0].Config.ProvisionPageContainer) 'the effective false CLI/default/config permission, not an overridden true, is passed to the retry saver'
                }
            }
        }
    }
    foreach ($deployConfigObsoleteCLI in @('ProvisionPageContainer', 'ProbeCUReadiness', 'ContentUnderstandingModelName', 'ContentUnderstandingModelDeploymentName', 'combined')) {
        foreach ($deployConfigUseConfigFile in @($false, $true)) {
            Invoke-DeployConfigCase "obsolete CLI $deployConfigObsoleteCLI rejects before external preflight with ConfigFile=$deployConfigUseConfigFile" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                if (-not $deployConfigUseConfigFile) { $deployConfigSandboxInput.Parameters.Remove('ConfigFile') }
                foreach ($deployConfigObsoleteKey in @('ProvisionPageContainer', 'ProbeCUReadiness', 'ContentUnderstandingModelName', 'ContentUnderstandingModelDeploymentName')) {
                    if ($deployConfigObsoleteCLI -ceq $deployConfigObsoleteKey -or $deployConfigObsoleteCLI -ceq 'combined') {
                        $deployConfigSandboxInput.Parameters[$deployConfigObsoleteKey] = if ($deployConfigObsoleteKey -like '*Model*') { 'synthetic-obsolete-model' } else { [switch]::new($true) }
                    }
                }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                Assert-DeploySandboxUpfrontRejection $deployConfigResult 'without PDF ingestion.*Remove CU switches/model arguments.*ProvisionPageContainer: false' -WithoutConfigFile:(-not $deployConfigUseConfigFile)
                Assert-DeployConfigTest (-not $deployConfigResult.Error.Contains('synthetic-obsolete-model')) 'obsolete CLI argument values never enter rejection diagnostics'
            }
        }
    }
    foreach ($deployConfigAliasStyle in @('canonical', 'environment')) {
        foreach ($deployConfigObsoleteJSON in @('ProvisionPageContainer', 'pdfPreviewEnabled', 'contentUnderstandingModelName', 'contentUnderstandingModelDeploymentName', 'combined')) {
            Invoke-DeployConfigCase "obsolete ConfigFile $deployConfigObsoleteJSON rejects upfront with $deployConfigAliasStyle aliases" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                foreach ($deployConfigObsoleteKey in @('ProvisionPageContainer', 'pdfPreviewEnabled', 'contentUnderstandingModelName', 'contentUnderstandingModelDeploymentName')) {
                    if ($deployConfigObsoleteJSON -ceq $deployConfigObsoleteKey -or $deployConfigObsoleteJSON -ceq 'combined') {
                        $deployConfigAlias = if ($deployConfigAliasStyle -ceq 'canonical' -or $deployConfigObsoleteKey -ceq 'ProvisionPageContainer') { $deployConfigObsoleteKey } else { $deployConfigObsoleteKey -creplace 'pdfPreviewEnabled', 'PDF_PREVIEW_ENABLED' -creplace 'contentUnderstandingModelName', 'CONTENT_UNDERSTANDING_MODEL_NAME' -creplace 'contentUnderstandingModelDeploymentName', 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME' }
                        $deployConfigSandboxInput.Fixture[$deployConfigAlias] = if ($deployConfigObsoleteKey -like '*Model*') { 'synthetic-obsolete-model' } else { $true }
                    }
                }
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                $deployConfigRejectionPattern = switch ($deployConfigObsoleteJSON) {
                    'pdfPreviewEnabled' { 'does not expose PDF preview.*pdfPreviewEnabled: false' }
                    { $_ -like '*Model*' } { 'does not use Content Understanding.*Remove contentUnderstandingModelName and contentUnderstandingModelDeploymentName' }
                    default { 'without PDF ingestion.*ProvisionPageContainer: false' }
                }
                Assert-DeploySandboxUpfrontRejection $deployConfigResult $deployConfigRejectionPattern
                Assert-DeployConfigTest (-not $deployConfigResult.Error.Contains('synthetic-obsolete-model')) 'obsolete JSON model values never enter rejection diagnostics'
            }
        }
    }
    foreach ($deployConfigFalseOverrideConflict in @('preview', 'configured-model', 'cli-model', 'probe')) {
        Invoke-DeployConfigCase "CLI permission false cannot bypass obsolete $deployConfigFalseOverrideConflict request" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Fixture.ProvisionPageContainer = $true
            $deployConfigSandboxInput.Parameters.ProvisionPageContainer = [switch]::new($false)
            switch ($deployConfigFalseOverrideConflict) {
                'preview' { $deployConfigSandboxInput.Fixture.pdfPreviewEnabled = $true; $deployConfigPattern = 'pdfPreviewEnabled: false' }
                'configured-model' { $deployConfigSandboxInput.Fixture.contentUnderstandingModelName = 'synthetic-obsolete-model'; $deployConfigPattern = 'Remove contentUnderstandingModelName' }
                'cli-model' { $deployConfigSandboxInput.Parameters.ContentUnderstandingModelDeploymentName = 'synthetic-obsolete-model'; $deployConfigPattern = 'Remove CU switches/model arguments' }
                'probe' { $deployConfigSandboxInput.Parameters.ProbeCUReadiness = [switch]::new($true); $deployConfigPattern = 'Remove CU switches/model arguments' }
            }
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxUpfrontRejection $deployConfigResult $deployConfigPattern
        }
    }
    Invoke-DeployConfigCase 'empty legacy CU model fields and explicit false switches do not write CONTENT settings' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Parameters.ProvisionPageContainer = [switch]::new($false)
        $deployConfigSandboxInput.Parameters.ProbeCUReadiness = [switch]::new($false)
        $deployConfigSandboxInput.Parameters.ContentUnderstandingModelName = ''
        $deployConfigSandboxInput.Parameters.ContentUnderstandingModelDeploymentName = ''
        $deployConfigSandboxInput.Fixture.contentUnderstandingModelName = ''
        $deployConfigSandboxInput.Fixture.contentUnderstandingModelDeploymentName = ''
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
    }
    foreach ($deployConfigContentSource in @('configured', 'retained', 'both')) {
        Invoke-DeployConfigCase "reviewed prefix filter excludes every CONTENT setting from $deployConfigContentSource values" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Map = [ordered]@{}
            foreach ($deployConfigOriginalMapKey in $script:ConfigEnvironmentMap.Keys) { $deployConfigSandboxInput.Map[$deployConfigOriginalMapKey] = $script:ConfigEnvironmentMap[$deployConfigOriginalMapKey] }
            $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
            foreach ($deployConfigContentFixture in @(
                @('obsoleteContentFlag', 'CONTENT_DIAGNOSTICS_ENABLED'),
                @('obsoleteContentFuture', 'CONTENT_FUTURE_SETTING')
            )) {
                # Synthetic mapper entries prove prefix behavior beyond the two
                # current CU fields; the production/global mapper is untouched.
                $deployConfigSandboxInput.Map[$deployConfigContentFixture[0]] = $deployConfigContentFixture[1]
                if ($deployConfigContentSource -cin @('configured', 'both')) { $deployConfigSandboxInput.Fixture[$deployConfigContentFixture[0]] = 'obsolete-configured-content' }
                if ($deployConfigContentSource -cin @('retained', 'both')) { $deployConfigSandboxInput.Retained[$deployConfigContentFixture[1]] = 'obsolete-retained-content' }
            }
            $deployConfigSandboxInput.Map.ordinaryContentName = 'CUSTOM_CONTENT_SETTING'
            $deployConfigSandboxInput.Retained.CUSTOM_CONTENT_SETTING = 'ordinary-public-setting'
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeployConfigTest ($deployConfigResult.Writes.CUSTOM_CONTENT_SETTING -ceq 'ordinary-public-setting' -and $deployConfigResult.Saves[0].Values.CUSTOM_CONTENT_SETTING -ceq 'ordinary-public-setting') 'CONTENT inside a non-prefixed name is not overfiltered'
            Assert-DeployConfigTest ($script:ConfigEnvironmentMap.Count -eq 19) 'synthetic prefix coverage never changes the real configuration schema'
        }
    }
    foreach ($deployConfigStaleSetting in @('permission', 'preview', 'model', 'combined')) {
        Invoke-DeployConfigCase "real stale resolved $deployConfigStaleSetting retry rejects rather than silently changing the requested deployment" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigStaleFixture = $deployConfigSandboxInput.Fixture.Clone()
            if ($deployConfigStaleSetting -in @('permission', 'combined')) { $deployConfigStaleFixture.ProvisionPageContainer = $true }
            if ($deployConfigStaleSetting -in @('preview', 'combined')) { $deployConfigStaleFixture.pdfPreviewEnabled = $true }
            if ($deployConfigStaleSetting -in @('model', 'combined')) { $deployConfigStaleFixture.contentUnderstandingModelName = 'gpt-4.1-mini'; $deployConfigStaleFixture.contentUnderstandingModelDeploymentName = 'description-model' }
            $deployConfigStaleParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigStaleFixture)
            $deployConfigStalePath = Save-ResolvedDeploymentConfig $deployConfigStaleParsed (ConvertTo-DeployConfigValues $deployConfigStaleParsed)
            $deployConfigStaleText = [IO.File]::ReadAllText($deployConfigStalePath)
            $deployConfigStaleReload = Read-DeploymentConfig $deployConfigStalePath
            Assert-DeployConfigTest ($deployConfigStaleReload.ResolvedConfiguration -and -not $deployConfigStaleReload.AutoGenerateNames) 'pure loader/saver still accept legacy PDF utility settings without rewriting the saved retry'
            $deployConfigSandboxInput.Json = $deployConfigStaleText
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            $deployConfigStalePattern = switch ($deployConfigStaleSetting) {
                'preview' { 'pdfPreviewEnabled: false' }
                'model' { 'Remove contentUnderstandingModelName and contentUnderstandingModelDeploymentName' }
                default { 'ProvisionPageContainer: false' }
            }
            Assert-DeploySandboxUpfrontRejection $deployConfigResult $deployConfigStalePattern
            Assert-DeployConfigTest ([IO.File]::ReadAllText($deployConfigStalePath) -ceq $deployConfigStaleText) 'rejected stale resolved input is not overwritten or silently migrated'
        }
    }
    Invoke-DeployConfigCase 'root shopping packaging retains Foundry without Search or a new deployment-mode switch' {
        $deployConfigRootYaml = [IO.File]::ReadAllText((Join-Path $deployConfigTestRoot 'azure.yaml'))
        Assert-DeployConfigTest ($deployConfigRootYaml -match '(?m)^infra:\s*\r?\n\s+provider: bicep\s*\r?\n\s+path: infra\s*\r?\n\s+module: main\s*$') 'root azd still provisions the existing root infrastructure, not the separate preview-only stack'
        Assert-DeployConfigTest ($deployConfigRootYaml -match '(?ms)^  backend:\s*\r?\n    project: \.\s*\r?\n(?:(?!^  \w).)*?^      path: apps/backend/Dockerfile\.preview\s*\r?\n      context: \.\s*\r?\n      remoteBuild: true\s*$') 'backend remote build uses the shopping Dockerfile with repository-root project and context'
        Assert-DeployConfigTest ([regex]::Matches($deployConfigRootYaml, '(?m)^      remoteBuild: true\s*$').Count -eq 2 -and $deployConfigRootYaml -notmatch '(?m)^\s*hooks\s*:') 'both images retain remote builds with no hidden orchestration hooks'
        $deployConfigResourcesText = [IO.File]::ReadAllText((Join-Path $deployConfigTestRoot 'infra/resources.bicep'))
        Assert-DeployConfigTest ($deployConfigResourcesText -match "module foundry 'modules/foundry/main\.bicep'" -and $deployConfigResourcesText -notmatch 'modules/ai-search|searchRoles|searchPrincipalId') 'Foundry/model provisioning remains without Search resources, roles or identity dependencies'
        $deployConfigExpectedParameters = @('ResourceGroupName', 'Location', 'SubscriptionId', 'EnvironmentName', 'ConfigPath', 'ConfigFile', 'Username', 'Password', 'AllowExistingResourceGroup', 'RegisterProviders', 'ProvisionPageContainer', 'ProbeCUReadiness', 'ContentUnderstandingModelName', 'ContentUnderstandingModelDeploymentName')
        $deployConfigActualParameters = @($deployConfigAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        Assert-DeployConfigTest (@(Compare-Object $deployConfigActualParameters $deployConfigExpectedParameters -CaseSensitive).Count -eq 0) 'same public CLI, including rejection-only CU parameters, with no shopping/preview mode flag'
    }
    Invoke-DeployConfigCase 'mocked shopping deployment succeeds with no local PDF directory or PDF tooling' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        Assert-DeployConfigTest (-not [IO.Directory]::Exists($deployConfigSandboxInput.Root)) 'the mocked repository has no physical files, PDF corpus or sample-data directory'
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
        $deployConfigCheckedFiles = @($deployConfigResult.Events | Where-Object { $_.StartsWith('file:', [StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(5) })
        Assert-DeployConfigTest (($deployConfigCheckedFiles -join '|') -ceq ($deployConfigSandboxInput.RequiredFiles -join '|')) 'all and only the independent shopping build file contract is checked, exactly once'
        Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'native-preflight' }).Count -eq 1) 'only the retained Python SDK import check occurs, never pypdf or a paid AI probe'
        $deployConfigDataIndex = $deployConfigResult.Events.IndexOf('analysis-data-preflight')
        Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'analysis-data-preflight' }).Count -eq 1 -and
            $deployConfigDataIndex -gt $deployConfigResult.Events.IndexOf('native-preflight') -and $deployConfigDataIndex -lt $deployConfigResult.Events.IndexOf('env-list')) 'ontology/CSV validation runs once, after the SDK check and before any Azure read'
        Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match 'Validated analysis data:\s+fact_sales: 5000 rows' }).Count -eq 1) 'validated table summary is shown'
    }
    foreach ($deployConfigRequiredShoppingFile in (New-DeploySandboxInput).RequiredFiles) {
        Invoke-DeployConfigCase "missing shopping build file $deployConfigRequiredShoppingFile stops before provisioning" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.MissingFile = $deployConfigRequiredShoppingFile
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -ceq "Required deployment file $deployConfigRequiredShoppingFile is not ready. No provisioning was attempted.") 'missing CSV or shopping build source has exact actionable prerequisite guidance'
            Assert-DeployConfigTest ($deployConfigResult.Events -ccontains "file:$deployConfigRequiredShoppingFile" -and $deployConfigResult.Events -cnotcontains 'python-selection' -and $deployConfigResult.Events -cnotcontains 'env-list' -and $deployConfigResult.AzdCalls.Count -eq 0) 'required-file failure precedes SDK preflight, Azure reads and azd authentication'
            Assert-DeploySandboxNoWrites $deployConfigResult
        }
    }
    Invoke-DeployConfigCase 'exact documented ConfigFile command deploys with Entra ID and no username/password using mocks only' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Parameters = @{ ConfigFile = './config/deploy.json' }
        $deployConfigSandboxInput.HasSecret = $false
        $deployConfigSandboxInput.Fixture = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $deployConfigTestRoot 'config/deploy.json'))) -AsHashtable
        # Preserve the actual sample payload except its target identity: scoped
        # synthetic names/subscription keep all cloud boundaries mock-only.
        $deployConfigSandboxInput.Fixture.SubscriptionId = $deployConfigSandboxInput.Subscription
        $deployConfigSandboxInput.Fixture.AutoGenerateNames = $false
        $deployConfigSandboxInput.Fixture.environmentName = 'fixed-env'
        $deployConfigSandboxInput.Fixture.resourceGroupName = 'rg-fixed'
        $deployConfigSandboxInput.Fixture.DeploymentId = 'tg-1234abcd'
        $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult -ExpectedSecret $deployConfigSandboxInput.AuthFixtures.EntraSecret
        Assert-DeployConfigTest ($deployConfigResult.HashCalls -eq 0 -and $deployConfigResult.RecoveryCalls.Count -eq 0 -and $deployConfigResult.Writes.FRONTEND_AUTH_MODE -ceq 'entra') 'the repository sample selects Entra mode and needs no Basic credential'
        $deployConfigExpectedAzdCommands = @(
            'auth|login|--check-status|--no-prompt',
            "env|new|fixed-env|--subscription|$($deployConfigSandboxInput.Subscription)|--location|japaneast|--no-prompt",
            'provision|--environment|fixed-env|--no-prompt', 'deploy|--all|--environment|fixed-env|--no-prompt'
        )
        Assert-DeployConfigTest ((@($deployConfigResult.AzdCalls | ForEach-Object { $_.Arguments -join '|' }) -join "`n") -ceq ($deployConfigExpectedAzdCommands -join "`n")) 'exact scoped auth/env-new/provision/deploy commands, with no extra ACR build, azd up or PDF stages'
        Assert-DeployConfigTest ($deployConfigResult.Writes.CHAT_MODEL_CAPACITY -ceq [string]$deployConfigSandboxInput.Fixture.chatModelCapacity) 'actual repository sample model capacity reaches the mocked deployment unchanged'
        Assert-DeploySandboxTags $deployConfigResult @{}
    }
    Invoke-DeployConfigCase 'obsolete credential display switch is rejected by parameter binding before the mocked body' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.HasSecret = $false
        $deployConfigSandboxInput.Parameters.ShowGeneratedCredentials = $true
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ($deployConfigResult.Error -match 'ShowGeneratedCredentials') 'removed switch is rejected rather than silently accepted'
        Assert-DeployConfigTest ($deployConfigResult.Events.Count -eq 0 -and $deployConfigResult.AzdCalls.Count -eq 0 -and $deployConfigResult.HostMessages.Count -eq 0 -and $deployConfigResult.Warnings.Count -eq 0) 'parameter binding stops before config reads, mocked commands or credential display'
        Assert-DeploySandboxNoWrites $deployConfigResult
    }
    foreach ($deployConfigSimulatedCI in @($false, $true)) {
        foreach ($deployConfigCLIEnvironment in @('absent', 'valid', 'invalid')) {
            foreach ($deployConfigCLIRegistration in @($false, $true)) {
                Invoke-DeployConfigCase "CLI credentials hash once silently with CI=$deployConfigSimulatedCI environment=$deployConfigCLIEnvironment registration=$deployConfigCLIRegistration" {
                    $deployConfigSandboxInput = New-DeploySandboxInput
                    $deployConfigSandboxInput.IsCI = $deployConfigSimulatedCI
                    $deployConfigSandboxInput.HasSecret = $deployConfigCLIEnvironment -cne 'absent'
                    if ($deployConfigCLIEnvironment -ceq 'invalid') { $deployConfigSandboxInput.EnvironmentSecret = $deployConfigSandboxInput.AuthFixtures.InvalidEnvironmentSecret }
                    $deployConfigSandboxInput.Parameters.Username = $deployConfigSandboxInput.AuthFixtures.Explicit.Username
                    $deployConfigSandboxInput.Parameters.Password = $deployConfigSandboxInput.AuthFixtures.Explicit.Password
                    $deployConfigSandboxInput.Fixture.RegisterProviders = $deployConfigCLIRegistration
                    $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                    $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                    Assert-DeploySandboxSuccess $deployConfigResult -ExpectedSecret $deployConfigSandboxInput.AuthFixtures.Explicit.Secret
                    Assert-DeploySandboxExplicitOnce $deployConfigResult
                    Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-validation' }).Count -eq 1) 'only the explicit hash is validated; valid or malformed environment secrets cannot override it'
                    Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'credentials are never printed, including at the end of successful deployment'
                    if (-not $deployConfigSandboxInput.HasSecret) {
                        Assert-DeployConfigTest ($null -eq $deployConfigResult.InitialSecret -and $null -eq $deployConfigResult.FinalSecret -and -not (Test-Path Env:FRONTEND_BASIC_AUTH_SECRET)) 'CLI hashing leaves no process secret for the next invocation'
                    }
                }
            }
        }
        foreach ($deployConfigInvalidCredential in @(
            @{ Label = 'username-only'; Omit = 'Password'; Pattern = 'Supply both -Username and -Password together' },
            @{ Label = 'password-only'; Omit = 'Username'; Pattern = 'Supply both -Username and -Password together' },
            @{ Label = 'both-empty'; Username = ''; Password = ''; Pattern = 'Username must start' },
            @{ Label = 'blank-username'; Username = ''; Pattern = 'Username must start' },
            @{ Label = 'whitespace-username'; Username = ' '; Pattern = 'Username must start' },
            @{ Label = 'invalid-username'; Username = 'synthetic:invalid'; Pattern = 'Username must start' },
            @{ Label = 'username-leading-symbol'; Username = '-synthetic-invalid'; Pattern = 'Username must start' },
            @{ Label = 'username-non-ascii'; Username = 'synthetic-é'; Pattern = 'Username must start' },
            @{ Label = 'username-too-long'; Username = ('u' * 65); Pattern = 'Username must start' },
            @{ Label = 'username-final-newline'; Username = "synthetic-invalid`n"; Pattern = 'Username must start' },
            @{ Label = 'blank-password'; Password = ''; Pattern = 'Password must contain' },
            @{ Label = 'whitespace-password'; Password = ' '; Pattern = 'Password must contain' },
            @{ Label = 'short-password'; Password = 'synthetic-short'; Pattern = 'Password must contain' },
            @{ Label = 'password-over72-ascii'; Password = ('p' * 73); Pattern = 'Password must contain' },
            @{ Label = 'password-over72-utf8'; Password = ('é' * 37); Pattern = 'Password must contain' },
            @{ Label = 'password-newline'; Password = "synthetic-password`n"; Pattern = 'Password must contain' },
            @{ Label = 'password-nul'; Password = ("synthetic-password" + [char]0); Pattern = 'Password must contain' },
            @{ Label = 'password-delete'; Password = ("synthetic-password" + [char]127); Pattern = 'Password must contain' }
        )) {
            Invoke-DeployConfigCase "invalid CLI $($deployConfigInvalidCredential.Label) fails before any read with CI=$deployConfigSimulatedCI" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                $deployConfigSandboxInput.IsCI = $deployConfigSimulatedCI
                $deployConfigSandboxInput.Parameters.Username = $deployConfigSandboxInput.AuthFixtures.Explicit.Username
                $deployConfigSandboxInput.Parameters.Password = $deployConfigSandboxInput.AuthFixtures.Explicit.Password
                foreach ($deployConfigCredentialKey in @('Username', 'Password')) {
                    if ($deployConfigInvalidCredential.ContainsKey($deployConfigCredentialKey)) { $deployConfigSandboxInput.Parameters[$deployConfigCredentialKey] = $deployConfigInvalidCredential[$deployConfigCredentialKey] }
                }
                if ($deployConfigInvalidCredential.ContainsKey('Omit')) { $deployConfigSandboxInput.Parameters.Remove($deployConfigInvalidCredential.Omit) }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                Assert-DeployConfigTest ($deployConfigResult.Error -match $deployConfigInvalidCredential.Pattern) 'real validator/pair gate supplies sanitized actionable guidance'
                Assert-DeployConfigTest ($deployConfigResult.Events.Count -eq 0 -and $deployConfigResult.HashCalls -eq 0 -and $deployConfigResult.LoaderSnapshots.Count -eq 0 -and $deployConfigResult.AzdCalls.Count -eq 0) 'invalid credentials stop before hashing, config reads, prerequisites, cloud mocks or environment writes even with a valid environment secret'
                Assert-DeployConfigTest ($deployConfigResult.HostMessages.Count -eq 0 -and $deployConfigResult.Warnings.Count -eq 0 -and $deployConfigResult.Output.Count -eq 0) 'early failure emits no host, warning or log output'
                foreach ($deployConfigRejectedValue in @($deployConfigSandboxInput.Parameters.Values)) {
                    if ([string]$deployConfigRejectedValue -cne 'config/input.json' -and ([string]$deployConfigRejectedValue).Length -ge 8) {
                        Assert-DeployConfigTest (-not $deployConfigResult.Error.Contains([string]$deployConfigRejectedValue)) 'rejected values never enter validation error text'
                    }
                }
                Assert-DeploySandboxNoWrites $deployConfigResult
            }
        }
        Invoke-DeployConfigCase "hash-helper failure stops silently before config read with CI=$deployConfigSimulatedCI" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.IsCI = $deployConfigSimulatedCI; $deployConfigSandboxInput.HashFailure = $true
            $deployConfigSandboxInput.Parameters.Username = $deployConfigSandboxInput.AuthFixtures.Explicit.Username
            $deployConfigSandboxInput.Parameters.Password = $deployConfigSandboxInput.AuthFixtures.Explicit.Password
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match 'Credential hashing failed.*Helper output was suppressed') 'sanitized hash failure propagates; native-output sanitization is covered by the helper suite'
            Assert-DeployConfigTest ($deployConfigResult.HashCalls -eq 1 -and $deployConfigResult.Events.Count -eq 1 -and $deployConfigResult.LoaderSnapshots.Count -eq 0 -and $deployConfigResult.AzdCalls.Count -eq 0) 'hash failure never reaches config, prerequisites or cloud mocks'
            Assert-DeploySandboxNoWrites $deployConfigResult
        }
        Invoke-DeployConfigCase "invalid environment secret without CLI fails before writes with CI=$deployConfigSimulatedCI" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.IsCI = $deployConfigSimulatedCI
            $deployConfigSandboxInput.EnvironmentSecret = $deployConfigSandboxInput.AuthFixtures.InvalidEnvironmentSecret
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match 'valid shared ID and bcrypt cost-12 hash are required' -and $deployConfigResult.HashCalls -eq 0 -and $deployConfigResult.RecoveryCalls.Count -eq 0) 'invalid provided hash fails closed without hashing, recovery or replacement'
            Assert-DeploySandboxNoWrites $deployConfigResult
        }
    }
    foreach ($deployConfigEarlyFailure in @('providers-register', 'model-catalog')) {
        Invoke-DeployConfigCase "real resolved retry after CLI credentials and early $deployConfigEarlyFailure failure requires the same supplied credentials" {
            # Fixed deployment names isolate retry behavior; the earlier loader tests
            # independently prove shared auto-name suffixes and distinct invocations.
            $deployConfigFirstInput = New-DeploySandboxInput
            $deployConfigFirstInput.HasSecret = $false
            $deployConfigFirstInput.Parameters.Username = $deployConfigFirstInput.AuthFixtures.Explicit.Username
            $deployConfigFirstInput.Parameters.Password = $deployConfigFirstInput.AuthFixtures.Explicit.Password
            $deployConfigFirstInput.Fixture.RegisterProviders = $true
            $deployConfigFirstInput.Json = ConvertTo-Json $deployConfigFirstInput.Fixture
            $deployConfigFirstInput.FailAt = $deployConfigEarlyFailure
            Assert-DeployConfigTest (-not $deployConfigFirstInput.Fixture.ContainsKey('ResolvedConfiguration') -and $deployConfigFirstInput.Environments.Count -eq 0 -and $deployConfigFirstInput.Groups.Count -eq 0 -and $deployConfigFirstInput.Retained.Count -eq 0) 'first invocation is original input with no retry marker, environment, group or retained settings'
            $deployConfigFirstResult = Invoke-DeploySandbox $deployConfigFirstInput
            $deployConfigEarlyFailurePattern = if ($deployConfigEarlyFailure -ceq 'model-catalog') { '(?s)Could not verify requested chat model.*No substitution or provisioning was attempted.*Synthetic failure at model-catalog' } else { 'Synthetic failure at providers-register' }
            Assert-DeployConfigTest ($deployConfigFirstResult.Error -match $deployConfigEarlyFailurePattern) 'first attempt fails at the requested post-save provider/model boundary, not credential preflight'
            Assert-DeploySandboxExplicitOnce $deployConfigFirstResult
            Assert-DeployConfigTest ([array]::IndexOf($deployConfigFirstResult.Events, 'resolved-save') -lt [array]::IndexOf($deployConfigFirstResult.Events, $deployConfigEarlyFailure)) 'first attempt captures its resolved config before the injected failure'
            Assert-DeployConfigTest (@($deployConfigFirstResult.Events | Where-Object { $_ -ceq $deployConfigEarlyFailure }).Count -eq 1) 'injected early failure boundary is reached exactly once'
            Assert-DeployConfigTest ($deployConfigFirstResult.Writes.Count -eq 0 -and $deployConfigFirstResult.AuthCalls.Count -eq 0 -and $deployConfigFirstResult.StageSecrets.Count -eq 0) 'early failure leaves no azd values or provision/deploy secret handoff'
            foreach ($deployConfigAbsentStage in @('env-new', 'env-select', 'env-values', 'provision', 'deploy', 'health')) {
                Assert-DeployConfigTest ($deployConfigFirstResult.Events -cnotcontains $deployConfigAbsentStage) "first failure occurs before $deployConfigAbsentStage and creates no local environment or application resources"
            }
            Assert-DeployConfigTest ($deployConfigFirstResult.AzdCalls.Count -eq 1 -and ($deployConfigFirstResult.AzdCalls[0].Arguments -join '|') -ceq 'auth|login|--check-status|--no-prompt') 'first attempt only checks mocked authentication status, never invokes an azd lifecycle operation'

            # Exercise the REAL saver with the exact captured first Config + Values,
            # not a hand-authored retry flag or a fixture resolved before the attempt.
            $deployConfigEarlyRetryPath = Save-ResolvedDeploymentConfig $deployConfigFirstResult.Saves[0].Config $deployConfigFirstResult.Saves[0].Values
            $deployConfigEarlyRetryText = [IO.File]::ReadAllText($deployConfigEarlyRetryPath)
            $deployConfigEarlyReload = Read-DeploymentConfig $deployConfigEarlyRetryPath
            Assert-DeployConfigTest ($deployConfigEarlyReload.ResolvedConfiguration -is [bool] -and $deployConfigEarlyReload.ResolvedConfiguration -and -not $deployConfigEarlyReload.AutoGenerateNames) 'real saved-file reload marks the interrupted attempt as a retry and disables name generation'
            Assert-DeployConfigTest ($deployConfigEarlyRetryText -notmatch 'synthetic-(caller|recovered|explicit|password|credential-canary)') 'the real interrupted-attempt file contains no credentials'
            foreach ($deployConfigIdentityKey in @('environmentName', 'resourceGroupName', 'DeploymentId', 'subscriptionId', 'location', 'chatModelName', 'chatModelVersion')) {
                Assert-DeployConfigTest ($deployConfigEarlyReload[$deployConfigIdentityKey] -ceq $deployConfigFirstResult.Saves[0].Config[$deployConfigIdentityKey]) "saved early retry retains the first attempt's $deployConfigIdentityKey"
            }
            $deployConfigEarlyRetryInput = New-DeploySandboxInput
            $deployConfigEarlyRetryInput.Json = $deployConfigEarlyRetryText
            $deployConfigEarlyRetryInput.HasSecret = $false
            Assert-DeployConfigTest ($deployConfigEarlyRetryInput.Environments.Count -eq 0 -and $deployConfigEarlyRetryInput.Groups.Count -eq 0 -and $deployConfigEarlyRetryInput.Retained.Count -eq 0 -and -not $deployConfigEarlyRetryInput.HasSecret -and -not $deployConfigEarlyRetryInput.FailAt) 'fresh runspace retry has no environment, group, retained values, caller secret or injected failure'
            $deployConfigEarlyRetryResult = Invoke-DeploySandbox $deployConfigEarlyRetryInput
            Assert-DeployConfigTest ($deployConfigEarlyRetryResult.Error -match 'Existing frontend credentials could not be retrieved or reused.*Credentials were not regenerated.*plaintext passwords cannot be recovered') 'the saved marker alone forces failed recovery instead of automatic regeneration'
            Assert-DeployConfigTest ($deployConfigEarlyRetryResult.RecoveryCalls.Count -eq 1 -and @($deployConfigEarlyRetryResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1) 'fresh-state retry attempts existing-credential recovery exactly once'
            Assert-DeployConfigTest ($deployConfigEarlyRetryResult.Events -ccontains 'images-new' -and $deployConfigEarlyRetryResult.Events -cnotcontains 'images-live' -and $deployConfigEarlyRetryResult.Events -cnotcontains 'env-values') 'no existing app or local state supplies the retry signal'
            $deployConfigEarlyRecoveryValues = $deployConfigEarlyRetryResult.RecoveryCalls[0].Values
            Assert-DeployConfigTest (-not $deployConfigEarlyRecoveryValues.ContainsKey('FRONTEND_APP_NAME')) 'missing frontend app is the reason the fresh-state recovery fails'
            foreach ($deployConfigIdentityName in @('AZURE_ENV_NAME', 'AZURE_RESOURCE_GROUP', 'AZURE_SUBSCRIPTION_ID', 'AZURE_LOCATION', 'DEPLOYMENT_ID', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION')) {
                Assert-DeployConfigTest ($deployConfigEarlyRecoveryValues[$deployConfigIdentityName] -ceq $deployConfigFirstResult.Saves[0].Values[$deployConfigIdentityName]) "retry recovery targets the identical original $deployConfigIdentityName"
            }
            Assert-DeploySandboxNoWrites $deployConfigEarlyRetryResult
            Assert-DeployConfigTest ($deployConfigEarlyRetryResult.StageSecrets.Count -eq 0 -and $deployConfigEarlyRetryResult.AzdCalls.Count -eq 1 -and ($deployConfigEarlyRetryResult.AzdCalls[0].Arguments -join '|') -ceq 'auth|login|--check-status|--no-prompt') 'failed retry neither hands off a secret nor invokes an azd lifecycle operation'
            Assert-DeployConfigTest ($null -eq $deployConfigEarlyRetryResult.InitialSecret -and $null -eq $deployConfigEarlyRetryResult.FinalSecret) 'retry cannot reuse a process secret left by the first attempt'
            Assert-DeployConfigTest (@($deployConfigEarlyRetryResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'retry never displays replacement or original credentials'
            $deployConfigEarlyRetryInput.Parameters.Username = $deployConfigEarlyRetryInput.AuthFixtures.Explicit.Username
            $deployConfigEarlyRetryInput.Parameters.Password = $deployConfigEarlyRetryInput.AuthFixtures.Explicit.Password
            $deployConfigExplicitRetryResult = Invoke-DeploySandbox $deployConfigEarlyRetryInput
            Assert-DeploySandboxSuccess $deployConfigExplicitRetryResult -ExpectedSecret $deployConfigEarlyRetryInput.AuthFixtures.Explicit.Secret
            Assert-DeploySandboxExplicitOnce $deployConfigExplicitRetryResult
            foreach ($deployConfigIdentityName in @('AZURE_ENV_NAME', 'AZURE_RESOURCE_GROUP', 'AZURE_SUBSCRIPTION_ID', 'AZURE_LOCATION', 'DEPLOYMENT_ID', 'CHAT_MODEL_NAME', 'CHAT_MODEL_VERSION')) {
                Assert-DeployConfigTest ($deployConfigExplicitRetryResult.Writes[$deployConfigIdentityName] -ceq $deployConfigFirstResult.Saves[0].Values[$deployConfigIdentityName]) 'retry with the same username/password preserves the exact original identity and model'
            }
        }
    }
    Invoke-DeployConfigCase 'mocked bootstrap retry reuses the first supplied hash silently with empty images through provision and deploy' {
        $deployConfigBootstrapFirstInput = New-DeploySandboxInput
        $deployConfigBootstrapFirstInput.HasSecret = $false
        $deployConfigBootstrapFirstInput.Parameters.Username = $deployConfigBootstrapFirstInput.AuthFixtures.Explicit.Username
        $deployConfigBootstrapFirstInput.Parameters.Password = $deployConfigBootstrapFirstInput.AuthFixtures.Explicit.Password
        $deployConfigBootstrapFirstInput.Fixture.RegisterProviders = $true
        $deployConfigBootstrapFirstInput.Json = ConvertTo-Json $deployConfigBootstrapFirstInput.Fixture
        $deployConfigBootstrapFirstInput.FailAt = 'env-values'
        $deployConfigBootstrapFirstResult = Invoke-DeploySandbox $deployConfigBootstrapFirstInput
        Assert-DeployConfigTest ($deployConfigBootstrapFirstResult.Error -match 'Synthetic failure at env-values') 'first supplied-credential attempt stops reading outputs after mocked bootstrap provision and before app deployment'
        Assert-DeploySandboxExplicitOnce $deployConfigBootstrapFirstResult
        Assert-DeployConfigTest ($deployConfigBootstrapFirstResult.StageSecrets.Count -eq 1 -and $deployConfigBootstrapFirstResult.StageSecrets[0].Stage -ceq 'provision' -and $deployConfigBootstrapFirstResult.AuthCalls.Count -eq 1 -and $deployConfigBootstrapFirstResult.Events -cnotcontains 'deploy') 'only the first bootstrap provision receives the supplied secure parameter'
        $deployConfigBootstrapSecret = $deployConfigBootstrapFirstResult.StageSecrets[0].Secret
        Assert-DeployConfigTest ($deployConfigBootstrapSecret -ceq $deployConfigBootstrapFirstInput.AuthFixtures.Explicit.Secret -and $deployConfigBootstrapFirstResult.AuthCalls[0].Secret -ceq $deployConfigBootstrapSecret) 'first provision receives the exact supplied fixture hash'
        foreach ($deployConfigImageName in @('SERVICE_BACKEND_IMAGE_NAME', 'SERVICE_FRONTEND_IMAGE_NAME')) {
            Assert-DeployConfigTest ($deployConfigBootstrapFirstResult.AuthCalls[0].Values[$deployConfigImageName] -ceq '') "first provision has an empty bootstrap $deployConfigImageName"
        }
        $deployConfigBootstrapPath = Save-ResolvedDeploymentConfig $deployConfigBootstrapFirstResult.Saves[0].Config $deployConfigBootstrapFirstResult.Saves[0].Values
        $deployConfigBootstrapReload = Read-DeploymentConfig $deployConfigBootstrapPath
        Assert-DeployConfigTest ($deployConfigBootstrapReload.ResolvedConfiguration -is [bool] -and $deployConfigBootstrapReload.ResolvedConfiguration) 'bootstrap interruption roundtrips through a real marked resolved file'
        $deployConfigBootstrapRetryInput = New-DeploySandboxInput
        $deployConfigBootstrapRetryInput.Json = [IO.File]::ReadAllText($deployConfigBootstrapPath)
        $deployConfigBootstrapRetryInput.HasSecret = $false
        $deployConfigBootstrapRetryInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
        $deployConfigBootstrapRetryInput.LiveImages = @{ FRONTEND_APP_NAME = 'ca-frontend-live'; SERVICE_BACKEND_IMAGE_NAME = ''; SERVICE_FRONTEND_IMAGE_NAME = '' }
        # Model a stored valid Secret explicitly. Actual template persistence is
        # independently covered by the infrastructure contract, not this mock.
        $deployConfigBootstrapRetryInput.StoredSecret = $deployConfigBootstrapSecret
        Assert-DeployConfigTest ($deployConfigBootstrapRetryInput.Environments.Count -eq 0 -and $deployConfigBootstrapRetryInput.Retained.Count -eq 0) 'bootstrap retry starts without local azd state or retained values'
        $deployConfigBootstrapRetryResult = Invoke-DeploySandbox $deployConfigBootstrapRetryInput
        Assert-DeploySandboxSuccess $deployConfigBootstrapRetryResult -ExpectedSecret $deployConfigBootstrapSecret
        Assert-DeployConfigTest ($deployConfigBootstrapRetryResult.HashCalls -eq 0 -and $deployConfigBootstrapRetryResult.RecoveryCalls.Count -eq 1 -and @($deployConfigBootstrapRetryResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1) 'existing bootstrap secret is recovered once without hashing new credentials'
        Assert-DeployConfigTest ($deployConfigBootstrapRetryResult.Events -ccontains 'images-live' -and $deployConfigBootstrapRetryResult.Events -cnotcontains 'images-new') 'retry uses the existing owned group bootstrap images, not new-deployment image resolution'
        Assert-DeployConfigTest ([array]::IndexOf($deployConfigBootstrapRetryResult.Events, 'secret-recovery') -lt [array]::IndexOf($deployConfigBootstrapRetryResult.Events, 'resolved-save') -and [array]::IndexOf($deployConfigBootstrapRetryResult.Events, 'secret-recovery') -lt [array]::IndexOf($deployConfigBootstrapRetryResult.Events, 'providers-register')) 'bootstrap recoverability is proven before any resolved or provider write'
        foreach ($deployConfigImageName in @('SERVICE_BACKEND_IMAGE_NAME', 'SERVICE_FRONTEND_IMAGE_NAME')) {
            Assert-DeployConfigTest ($deployConfigBootstrapRetryResult.RecoveryCalls[0].Values[$deployConfigImageName] -ceq '' -and $deployConfigBootstrapRetryResult.Writes[$deployConfigImageName] -ceq '') "retry retains the empty bootstrap $deployConfigImageName"
            foreach ($deployConfigBootstrapAuthCall in $deployConfigBootstrapRetryResult.AuthCalls) {
                Assert-DeployConfigTest ($deployConfigBootstrapAuthCall.Values[$deployConfigImageName] -ceq '') "both retry wrappers preserve bootstrap $deployConfigImageName"
            }
        }
        foreach ($deployConfigIdentityName in @('AZURE_ENV_NAME', 'AZURE_RESOURCE_GROUP', 'AZURE_SUBSCRIPTION_ID', 'AZURE_LOCATION', 'DEPLOYMENT_ID')) {
            Assert-DeployConfigTest ($deployConfigBootstrapRetryResult.Writes[$deployConfigIdentityName] -ceq $deployConfigBootstrapFirstResult.Saves[0].Values[$deployConfigIdentityName]) "bootstrap retry retains the original $deployConfigIdentityName"
        }
        Assert-DeployConfigTest (@($deployConfigBootstrapRetryResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0 -and $null -eq $deployConfigBootstrapRetryResult.InitialSecret -and $null -eq $deployConfigBootstrapRetryResult.FinalSecret) 'recovered bootstrap credentials are never displayed or retained in the process'
    }
    Invoke-DeployConfigCase 'caller secret remains unchanged and is never displayed on a new local deployment' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.InitialSecret -ceq $deployConfigSandboxInput.AuthFixtures.CallerSecret -and $env:FRONTEND_BASIC_AUTH_SECRET -ceq $deployConfigSandboxInput.AuthFixtures.CallerSecret) 'caller-supplied hash is byte-for-byte unchanged after both mocked stages'
        Assert-DeployConfigTest ($deployConfigResult.HashCalls -eq 0 -and $deployConfigResult.Events -cnotcontains 'secret-recovery') 'caller secret takes priority over recovery without hashing new credentials'
        Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'automatic delivery never displays caller credentials'
    }
    foreach ($deployConfigRetrySignal in @('resource-group', 'local-and-group')) {
        Invoke-DeployConfigCase "local deployment reuses existing credentials once without display for $deployConfigRetrySignal" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.HasSecret = $false
            if ($deployConfigRetrySignal -cne 'resource-group') { $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false }) }
            $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1 -and $deployConfigResult.HashCalls -eq 0) 'retry recovers the original hash once and never hashes replacement credentials'
            Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'reuse never reveals existing credentials'
        }
    }
    foreach ($deployConfigSimulatedCI in @($false, $true)) {
        foreach ($deployConfigCISecretMode in @('fresh', 'caller', 'reuse')) {
            Invoke-DeployConfigCase "provided/reused/missing credentials behave identically for CI=$deployConfigSimulatedCI mode=$deployConfigCISecretMode" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                $deployConfigSandboxInput.IsCI = $deployConfigSimulatedCI; $deployConfigSandboxInput.HasSecret = $deployConfigCISecretMode -ceq 'caller'
                $deployConfigSandboxInput.Fixture.RegisterProviders = $true
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                if ($deployConfigCISecretMode -ceq 'reuse') {
                    $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
                }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                if ($deployConfigCISecretMode -ceq 'fresh') {
                    Assert-DeployConfigTest ($deployConfigResult.Error -match 'new deployment requires both -Username and -Password, or FRONTEND_BASIC_AUTH_SECRET supplied securely.*No credentials were generated and no provisioning was attempted') 'new local and CI deployments require supplied credentials with identical guidance'
                    Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'secret-recovery') 'fresh deployment never attempts recovery for a nonexistent app'
                    Assert-DeploySandboxNoWrites $deployConfigResult
                }
                else {
                    Assert-DeploySandboxSuccess $deployConfigResult
                    Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq [int]($deployConfigCISecretMode -ceq 'reuse')) 'only absent caller secrets require a single recovery'
                }
                Assert-DeployConfigTest ($deployConfigResult.HashCalls -eq 0 -and @($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'local and CI never hash unsolicited credentials or display plaintext on success or failure'
            }
        }
    }
    foreach ($deployConfigPartialMode in @('local-environment-only', 'owned-group-no-app', 'local-and-group-no-app', 'partial-bootstrap')) {
        Invoke-DeployConfigCase "existing $deployConfigPartialMode fails without generation or display" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.HasSecret = $false
            $deployConfigSandboxInput.Fixture.RegisterProviders = $true
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            if ($deployConfigPartialMode -cne 'owned-group-no-app') { $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false }) }
            if ($deployConfigPartialMode -cne 'local-environment-only') {
                $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
                $deployConfigSandboxInput.LiveImages = @{ SERVICE_BACKEND_IMAGE_NAME = ''; SERVICE_FRONTEND_IMAGE_NAME = '' }
            }
            if ($deployConfigPartialMode -ceq 'partial-bootstrap') {
                $deployConfigSandboxInput.LiveImages.FRONTEND_APP_NAME = 'ca-frontend-live'
                $deployConfigSandboxInput.LiveImages.SERVICE_FRONTEND_IMAGE_NAME = 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest'
                $deployConfigSandboxInput.SecretRecovery = 'missing'
            }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match 'Existing frontend credentials could not be retrieved or reused.*Credentials were not regenerated.*plaintext passwords cannot be recovered') 'missing app/bootstrap secret is an existing-deployment recovery failure, not permission to generate'
            Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1) 'all existing-state signals attempt reuse exactly once, including a missing app'
            Assert-DeploySandboxNoWrites $deployConfigResult
            Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'automatic local generation cannot rotate or reveal existing deployment credentials'
            Assert-DeployConfigTest ($deployConfigResult.HashCalls -eq 0) 'failed recovery never invokes a hash helper as an automatic replacement'
            $deployConfigSandboxInput.Parameters.Username = $deployConfigSandboxInput.AuthFixtures.Explicit.Username
            $deployConfigSandboxInput.Parameters.Password = $deployConfigSandboxInput.AuthFixtures.Explicit.Password
            $deployConfigSuppliedPartialResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigSuppliedPartialResult -ExpectedSecret $deployConfigSandboxInput.AuthFixtures.Explicit.Secret
            Assert-DeploySandboxExplicitOnce $deployConfigSuppliedPartialResult
            Assert-DeployConfigTest ($deployConfigSuppliedPartialResult.RecoveryCalls.Count -eq 0) 'explicit username/password permit retry even when the partial deployment has no recoverable app'
        }
    }
    foreach ($deployConfigRegisterMode in @('approved', 'cli-false', 'cli-true', 'permission-denied')) {
        Invoke-DeployConfigCase "mocked registration approval and permission gates $deployConfigRegisterMode" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Fixture.RegisterProviders = $deployConfigRegisterMode -cne 'cli-true'
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            if ($deployConfigRegisterMode -ceq 'cli-false') { $deployConfigSandboxInput.Parameters.RegisterProviders = $false }
            if ($deployConfigRegisterMode -ceq 'cli-true') { $deployConfigSandboxInput.Parameters.RegisterProviders = $true }
            if ($deployConfigRegisterMode -ceq 'permission-denied') { $deployConfigSandboxInput.FailAt = 'permissions' }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            if ($deployConfigRegisterMode -ceq 'permission-denied') {
                Assert-DeployConfigTest ($deployConfigResult.Error -match 'Synthetic failure at permissions') 'permission failure is not masked'
                Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'providers-register' -and $deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'provision') 'no registration, azd writes or provision without permission'
            }
            else {
                Assert-DeploySandboxSuccess $deployConfigResult
                if ($deployConfigRegisterMode -ceq 'cli-false') { Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'providers-register' -and $deployConfigResult.Events -ccontains 'providers-read') 'explicit CLI false overrides file true' }
                else {
                    Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'providers-register' -and $deployConfigResult.Events -cnotcontains 'providers-read') 'approved registration uses only the write-capable gate'
                    Assert-DeployConfigTest ([array]::IndexOf($deployConfigResult.Events, 'permissions') -lt [array]::IndexOf($deployConfigResult.Events, 'providers-register') -and [array]::IndexOf($deployConfigResult.Events, 'secret-validation') -lt [array]::IndexOf($deployConfigResult.Events, 'providers-register') -and [array]::IndexOf($deployConfigResult.Events, 'providers-register') -lt [array]::IndexOf($deployConfigResult.Events, 'provision')) 'registration follows permissions and caller secret validation, before provision'
                }
            }
        }
    }
    Invoke-DeployConfigCase 'mocked retry from real resolved roundtrip preserves target, identity, live images and existing RG tags' {
        $deployConfigRetryConfig = New-DeployConfigFixture
        $deployConfigRetryConfig.AutoGenerateNames = $false; $deployConfigRetryConfig.environmentName = 'fixed-env'; $deployConfigRetryConfig.resourceGroupName = 'rg-fixed'; $deployConfigRetryConfig.DeploymentId = 'tg-1234abcd'
        $deployConfigRetryParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigRetryConfig)
        $deployConfigRetryPath = Save-ResolvedDeploymentConfig $deployConfigRetryParsed (ConvertTo-DeployConfigValues $deployConfigRetryParsed)
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Json = [IO.File]::ReadAllText($deployConfigRetryPath)
        $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
        $deployConfigSandboxInput.Retained = ConvertTo-DeployConfigValues $deployConfigRetryParsed
        $deployConfigSandboxInput.Retained.DEPLOYMENT_ID = 'tg-1234abcd'
        $deployConfigSandboxInput.Retained.CHAT_MODEL_NAME = 'stale-model'; $deployConfigSandboxInput.Retained.CHAT_MODEL_VERSION = 'stale-version'
        $deployConfigSandboxInput.Retained.RESOURCE_GROUP_TAGS_JSON = 'stale "invalid\raw'
        $deployConfigSandboxInput.Retained.RESOURCE_GROUP_TAGS_BASE64 = 'not-valid-base64'
        $deployConfigSandboxInput.Retained.SERVICE_FRONTEND_IMAGE_NAME = 'stale.azurecr.io/frontend:not-serving'
        $deployConfigSandboxInput.Retained.SERVICE_BACKEND_IMAGE_NAME = 'stale.azurecr.io/backend:not-serving'
        $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{
            'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd'
            CostCenter = 'keep-me'; 'unrelated-tag' = 'preserve'; 'quote"key' = 'say "hello", then \continue'
            Path = 'C:\shared\tags\'; Lines = "first`nsecond`r`nthird`tend"; Unicode = "日本語・café・🛒・e$([char]0x0301)"
            Empty = ''; Literal = '${RESOURCE_GROUP_TAGS_JSON=},$1,},="'
        } })
        $deployConfigSandboxInput.HasSecret = $false
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'env-select' -and $deployConfigResult.Events -cnotcontains 'env-new') 'retry selects existing environment instead of regenerating names'
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'images-live' -and $deployConfigResult.Events -cnotcontains 'images-new') 'retry recovers live image settings'
        Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1 -and $deployConfigResult.Events -cnotcontains 'secret-validation') 'retry without a process secret proves existing frontend secret recoverability exactly once'
        Assert-DeployConfigTest ([array]::IndexOf($deployConfigResult.Events, 'secret-recovery') -lt [array]::IndexOf($deployConfigResult.Events, 'resolved-save')) 'secret recovery precedes even local resolved configuration writes'
        foreach ($deployConfigImageName in @('SERVICE_FRONTEND_IMAGE_NAME', 'SERVICE_BACKEND_IMAGE_NAME')) {
            Assert-DeployConfigTest ($deployConfigResult.Writes[$deployConfigImageName] -ceq $deployConfigSandboxInput.LiveImages[$deployConfigImageName]) 'live serving images override stale local package values'
            foreach ($deployConfigStageValues in @($deployConfigResult.AuthCalls | ForEach-Object { $_.Values })) {
                Assert-DeployConfigTest ($deployConfigStageValues[$deployConfigImageName] -ceq $deployConfigSandboxInput.LiveImages[$deployConfigImageName]) 'both secure provision/deploy stages preserve live serving images with the new tag transport'
            }
        }
        Assert-DeploySandboxTags $deployConfigResult $deployConfigSandboxInput.Groups[0].tags
        $deployConfigTaggedRetryPath = Save-ResolvedDeploymentConfig $deployConfigResult.Saves[0].Config $deployConfigResult.Saves[0].Values
        $deployConfigTaggedRetryText = [IO.File]::ReadAllText($deployConfigTaggedRetryPath)
        $deployConfigTaggedReload = Read-DeploymentConfig $deployConfigTaggedRetryPath
        Assert-DeployConfigTest ($deployConfigTaggedRetryText -notmatch 'RESOURCE_GROUP_TAGS_(?:JSON|BASE64)' -and -not $deployConfigTaggedReload.ContainsKey('resourceGroupTagsJson') -and -not $deployConfigTaggedReload.ContainsKey('resourceGroupTagsBase64')) 'real resolved retry stores no transport or tag snapshot; tags must be read live next time'
        $deployConfigTaggedNextInput = New-DeploySandboxInput
        $deployConfigTaggedNextInput.Json = $deployConfigTaggedRetryText
        $deployConfigTaggedNextInput.HasSecret = $false
        $deployConfigTaggedNextTags = $deployConfigSandboxInput.Groups[0].tags.Clone()
        $deployConfigTaggedNextTags.CostCenter = 'changed-after-save'
        $deployConfigTaggedNextInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = $deployConfigTaggedNextTags })
        $deployConfigTaggedNextResult = Invoke-DeploySandbox $deployConfigTaggedNextInput
        Assert-DeploySandboxSuccess $deployConfigTaggedNextResult
        Assert-DeploySandboxTags $deployConfigTaggedNextResult $deployConfigTaggedNextTags
        Assert-DeployConfigTest ($deployConfigTaggedNextResult.Writes.RESOURCE_GROUP_TAGS_BASE64 -cne $deployConfigResult.Writes.RESOURCE_GROUP_TAGS_BASE64) 'fresh-runner retry refetches current group tags instead of replaying the previous snapshot'
    }
    Invoke-DeployConfigCase 'fresh-runner resolved retry preserves runtime options except forced-off PDF and diagnostics without local azd state' {
        $deployConfigRuntimeOptions = @{
            AZURE_SEARCH_INDEX_NAME = 'pdf-rag-pages'; SEARCH_QUERY_MODE = 'hybrid'; SEMANTIC_RANKER_ENABLED = 'True'
            SEARCH_SEMANTIC_CONFIGURATION = 'custom-semantic'; SEMANTIC_SCORE_THRESHOLD = '3.25'
            MAX_RETRIEVED_DOCUMENTS = '9'; MAX_PAGES_PER_DOCUMENT = '7'; PDF_PREVIEW_ENABLED = 'True'
            PRESERVE_FOUNDRY_PROJECT_ASSOCIATION = 'True'; ADDITIONAL_STORAGE_IP_CIDRS = '8.8.8.0/24,1.1.1.1/32'
            FRONTEND_AUTH_MODE = 'basic'
        }
        $deployConfigRetainedInput = New-DeploySandboxInput
        $deployConfigRetainedInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
        $deployConfigRetainedInput.Retained = $deployConfigRuntimeOptions.Clone()
        $deployConfigRetainedInput.Retained.DIAGNOSTICS_ENABLED = 'True'
        $deployConfigRetainedInput.Retained.CONTENT_UNDERSTANDING_MODEL_NAME = 'obsolete-retained-model'
        $deployConfigRetainedInput.Retained.CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME = 'obsolete-retained-deployment'
        $deployConfigRetainedInput.Retained.CONTENT_UNDERSTANDING_MODEL_VERSION = 'obsolete-retained-version'
        $deployConfigRetainedInput.Retained.DEPLOYMENT_ID = 'tg-1234abcd'
        $deployConfigRetainedInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd'; CostCenter = 'keep-me' } })
        $deployConfigRetainedInput.Fixture.RegisterProviders = $true
        $deployConfigRetainedInput.Json = ConvertTo-Json $deployConfigRetainedInput.Fixture
        $deployConfigRetainedInput.HasSecret = $false
        $deployConfigRetainedResult = Invoke-DeploySandbox $deployConfigRetainedInput
        Assert-DeploySandboxSuccess $deployConfigRetainedResult
        Assert-DeployConfigTest ($deployConfigRetainedInput.Retained.PDF_PREVIEW_ENABLED -ceq 'True' -and $deployConfigRetainedInput.Retained.DIAGNOSTICS_ENABLED -ceq 'True') 'forced-off settings do not mutate the caller retained snapshot'
        $deployConfigRuntimeOptions.PDF_PREVIEW_ENABLED = 'false'
        $deployConfigRetryPath = Save-ResolvedDeploymentConfig $deployConfigRetainedResult.Saves[0].Config $deployConfigRetainedResult.Saves[0].Values
        $deployConfigRetryText = [IO.File]::ReadAllText($deployConfigRetryPath)
        $deployConfigRetryParsed = Read-DeploymentConfig $deployConfigRetryPath
        $deployConfigFreshInput = New-DeploySandboxInput
        $deployConfigFreshInput.Json = $deployConfigRetryText
        $deployConfigFreshInput.Groups = $deployConfigRetainedInput.Groups
        $deployConfigFreshInput.HasSecret = $false
        Assert-DeployConfigTest ($deployConfigFreshInput.Environments.Count -eq 0 -and $deployConfigFreshInput.Retained.Count -eq 0) 'fresh runner has no azd environments, retained settings or target pins'
        $deployConfigFreshResult = Invoke-DeploySandbox $deployConfigFreshInput
        Assert-DeploySandboxSuccess $deployConfigFreshResult
        Assert-DeployConfigTest ($deployConfigFreshResult.Events -ccontains 'env-new' -and $deployConfigFreshResult.Events -cnotcontains 'env-select') 'fresh runner recreates only local environment state for the same resolved identity'
        Assert-DeployConfigTest ([array]::IndexOf($deployConfigFreshResult.Events, 'env-values') -gt [array]::IndexOf($deployConfigFreshResult.Events, 'provision')) 'no local retained state is consulted before provision on the fresh runner'
        Assert-DeployConfigTest ($deployConfigFreshResult.Events -ccontains 'images-live' -and $deployConfigFreshResult.Events -cnotcontains 'images-new') 'existing owned group/apps, not bootstrap images, are reused on a fresh runner'
        Assert-DeployConfigTest ($deployConfigFreshResult.Writes.SERVICE_FRONTEND_IMAGE_NAME -ceq $deployConfigFreshInput.LiveImages.SERVICE_FRONTEND_IMAGE_NAME -and $deployConfigFreshResult.Writes.SERVICE_BACKEND_IMAGE_NAME -ceq $deployConfigFreshInput.LiveImages.SERVICE_BACKEND_IMAGE_NAME) 'both serving images survive the fresh-runner retry'
        Assert-DeployConfigTest ($deployConfigFreshResult.Writes.AZURE_ENV_NAME -ceq 'fixed-env' -and $deployConfigFreshResult.Writes.AZURE_RESOURCE_GROUP -ceq 'rg-fixed' -and $deployConfigFreshResult.Writes.AZURE_LOCATION -ceq 'japaneast' -and $deployConfigFreshResult.Writes.AZURE_SUBSCRIPTION_ID -ceq $deployConfigFreshInput.Subscription) 'resolved environment and all target coordinates remain unchanged'
        Assert-DeploySandboxTags $deployConfigFreshResult $deployConfigFreshInput.Groups[0].tags
        $deployConfigFreshPath = Save-ResolvedDeploymentConfig $deployConfigFreshResult.Saves[0].Config $deployConfigFreshResult.Saves[0].Values
        $deployConfigFreshText = [IO.File]::ReadAllText($deployConfigFreshPath)
        $deployConfigFreshParsed = Read-DeploymentConfig $deployConfigFreshPath
        $deployConfigExpectedKeys = @($script:ConfigEnvironmentMap.Keys | Where-Object { $_ -notin $deployConfigLegacySearchKeys }) + $deployConfigActiveRuntimeKeys + @('RegisterProviders', 'AllowExistingResourceGroup', 'ModelsVerified', 'DeploymentId', 'AutoGenerateNames', 'ResolvedConfiguration', 'ProvisionPageContainer')
        Assert-DeployConfigTest (@(Compare-Object @($deployConfigFreshParsed.Keys) $deployConfigExpectedKeys).Count -eq 0) 'fresh-runner loader returns the complete extended resolved schema, not the legacy map'
        foreach ($deployConfigMapKey in $deployConfigActiveRuntimeKeys) {
            $deployConfigMapName = $deployConfigRuntimeMap[$deployConfigMapKey]
            Assert-DeployConfigTest ($deployConfigRetainedResult.Saves[0].Values[$deployConfigMapName] -ceq $deployConfigRuntimeOptions[$deployConfigMapName]) "initial effective save captures retained $deployConfigMapKey, not its default"
            Assert-DeployConfigTest ($deployConfigFreshResult.Writes[$deployConfigMapName] -ceq $deployConfigRuntimeOptions[$deployConfigMapName] -and $deployConfigFreshResult.Saves[0].Values[$deployConfigMapName] -ceq $deployConfigRuntimeOptions[$deployConfigMapName]) "fresh runner persists unchanged $deployConfigMapKey without retained state"
            if ($deployConfigMapKey -in $deployConfigRuntimeBooleans) {
                $deployConfigExpectedBoolean = [bool]::Parse($deployConfigRuntimeOptions[$deployConfigMapName])
                Assert-DeployConfigTest ($deployConfigRetryParsed[$deployConfigMapKey] -is [bool] -and $deployConfigRetryParsed[$deployConfigMapKey] -eq $deployConfigExpectedBoolean -and $deployConfigFreshParsed[$deployConfigMapKey] -is [bool] -and $deployConfigFreshParsed[$deployConfigMapKey] -eq $deployConfigExpectedBoolean) "both real resolved roundtrips preserve the effective typed boolean for $deployConfigMapKey, including forced false PDF preview"
            }
            else { Assert-DeployConfigTest ($deployConfigRetryParsed[$deployConfigMapKey] -ceq $deployConfigRuntimeOptions[$deployConfigMapName] -and $deployConfigFreshParsed[$deployConfigMapKey] -ceq $deployConfigRuntimeOptions[$deployConfigMapName]) "both real resolved roundtrips preserve exact $deployConfigMapKey" }
        }
        Assert-DeployConfigTest ($deployConfigFreshParsed.DeploymentId -ceq 'tg-1234abcd' -and -not $deployConfigFreshParsed.AutoGenerateNames) 'a fresh runner never regenerates resolved deployment identity'
        foreach ($deployConfigLegacyKey in $deployConfigLegacySearchKeys) {
            $deployConfigLegacyName = if ($deployConfigLegacyKey -ceq 'searchSku') { 'SEARCH_SKU' } else { $deployConfigRuntimeMap[$deployConfigLegacyKey] }
            Assert-DeployConfigTest (-not $deployConfigRetryParsed.ContainsKey($deployConfigLegacyKey) -and -not $deployConfigFreshParsed.ContainsKey($deployConfigLegacyKey) -and -not $deployConfigRetainedResult.Writes.ContainsKey($deployConfigLegacyName) -and -not $deployConfigFreshResult.Writes.ContainsKey($deployConfigLegacyName)) 'stale Search settings do not survive effective saves or fresh-runner retries'
        }
        Assert-DeployConfigTest (@($deployConfigRetainedResult.Warnings | Where-Object { $_ -match 'Legacy Search settings are ignored' }).Count -eq 1) 'existing Search configuration is explicitly reported as ignored'
        foreach ($deployConfigRecoveryResult in @($deployConfigRetainedResult, $deployConfigFreshResult)) {
            Assert-DeployConfigTest (@($deployConfigRecoveryResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1) 'existing app secret recovery is attempted exactly once at preflight'
            Assert-DeployConfigTest ([array]::IndexOf($deployConfigRecoveryResult.Events, 'secret-recovery') -lt [array]::IndexOf($deployConfigRecoveryResult.Events, 'resolved-save') -and [array]::IndexOf($deployConfigRecoveryResult.Events, 'secret-recovery') -lt [array]::IndexOf($deployConfigRecoveryResult.Events, 'providers-register')) 'recoverability is proven before resolved writes and provider registration'
            Assert-DeployConfigTest ((ConvertTo-Json @($deployConfigRecoveryResult.Saves, $deployConfigRecoveryResult.Writes) -Depth 10) -notmatch 'synthetic-(recovered|caller|explicit|password|credential-canary)') 'recovered or caller credentials never enter captured configuration or azd writes'
        }
        Assert-DeployConfigTest (($deployConfigRetryText + $deployConfigFreshText) -notmatch 'synthetic-(recovered|caller|explicit|password|credential-canary)' -and -not (Test-Path Env:FRONTEND_BASIC_AUTH_SECRET)) 'real resolved files contain no synthetic credential, and preflight leaves the process secret absent'
    }
    foreach ($deployConfigRecoveryFailure in @('missing', 'malformed', 'permission')) {
        foreach ($deployConfigRecoveryRegistration in @($false, $true)) {
            Invoke-DeployConfigCase "secret recovery $deployConfigRecoveryFailure fails before writes with registration $deployConfigRecoveryRegistration" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
                $deployConfigSandboxInput.Fixture.RegisterProviders = $deployConfigRecoveryRegistration
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                $deployConfigSandboxInput.HasSecret = $false; $deployConfigSandboxInput.SecretRecovery = $deployConfigRecoveryFailure
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                Assert-DeployConfigTest ($deployConfigResult.Error -match 'Existing frontend credentials could not be retrieved or reused.*Verify secret-read permission or securely supply the original FRONTEND_BASIC_AUTH_SECRET.*Credentials were not regenerated.*plaintext passwords cannot be recovered') "secret recovery reports sanitized actionable guidance for $deployConfigRecoveryFailure"
                Assert-DeployConfigTest ($deployConfigResult.Error -notmatch 'target frontend has no authentication secret|valid shared ID and bcrypt cost-12 hash are required|Synthetic permission denied|unsafe recovery diagnostic') 'underlying recovery diagnostics are suppressed rather than exposing their contents'
                Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'secret-recovery' }).Count -eq 1 -and $deployConfigResult.Events -ccontains 'images-live') 'an existing frontend name is insufficient; preflight must attempt recovery'
                Assert-DeployConfigTest ($deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Writes.Count -eq 0) 'failed secret recovery writes neither resolved files nor azd settings'
                foreach ($deployConfigForbiddenStage in @('resolved-save', 'providers-register', 'model-catalog', 'env-new', 'env-select', 'provision', 'deploy', 'health')) {
                    Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains $deployConfigForbiddenStage) "no $deployConfigForbiddenStage after failed recovery"
                }
                Assert-DeployConfigTest ($deployConfigResult.AzdCalls.Count -eq 1 -and $deployConfigResult.AzdCalls[0].Arguments[0] -ceq 'auth') 'only mocked read-only authentication status was checked before failure'
                Assert-DeploySandboxNoWrites $deployConfigResult
            }
        }
    }
    Invoke-DeployConfigCase 'caller process secret bypasses unavailable stored secret on an existing frontend' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ 'azd-env-name' = 'fixed-env'; 'pdf-rag-template' = 'true'; DeploymentId = 'tg-1234abcd' } })
        $deployConfigSandboxInput.SecretRecovery = 'permission'
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeploySandboxSuccess $deployConfigResult
        Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'secret-validation' -and $deployConfigResult.Events -cnotcontains 'secret-recovery') 'a caller-supplied synthetic secret is validated without reading retained credentials'
    }
    Invoke-DeployConfigCase 'main numeric guard uses absolute .NET anchors and rejects permissive integer conversions' {
        $deployConfigNumericLoops = @($deployConfigAst.FindAll({
            param($Node)
            $Node -is [Management.Automation.Language.ForEachStatementAst] -and
                $Node.Condition.Extent.Text -ceq '@(''CHAT_MODEL_CAPACITY'', ''EMBEDDING_MODEL_CAPACITY'', ''EMBEDDING_DIMENSIONS'', ''CONTAINER_MAX_REPLICAS'', ''CONTAINER_MIN_REPLICAS'')'
        }, $true))
        Assert-DeployConfigTest ($deployConfigNumericLoops.Count -eq 1) 'the real main numeric loop covers exactly the five independent settings'
        $deployConfigNumericMatches = @($deployConfigNumericLoops[0].Body.FindAll({
            param($Node)
            $Node -is [Management.Automation.Language.BinaryExpressionAst] -and
                $Node.Operator -eq [Management.Automation.Language.TokenKind]::Cnotmatch
        }, $true))
        Assert-DeployConfigTest ($deployConfigNumericMatches.Count -eq 1 -and $deployConfigNumericMatches[0].Left.Extent.Text -ceq '$values[$name]' -and $deployConfigNumericMatches[0].Right -is [Management.Automation.Language.StringConstantExpressionAst]) 'canonicality is checked case-sensitively against the effective value, not a coerced integer'
        $deployConfigCanonicalPattern = $deployConfigNumericMatches[0].Right.Value
        Assert-DeployConfigTest ($deployConfigCanonicalPattern -ceq '\A(?:0|[1-9][0-9]*)\z') 'the actual regex uses absolute .NET anchors and ASCII decimal digits, not dollar or Unicode digit classes'
        Assert-DeployConfigTest ([regex]::IsMatch("1`n", '^(?:0|[1-9][0-9]*)$') -and -not [regex]::IsMatch("1`n", $deployConfigCanonicalPattern)) 'a final LF exposes the dollar-anchor loophole but is rejected by the actual absolute end anchor'
        foreach ($deployConfigPermissiveInteger in @('1 ', ' 1', '+1', '01', "1`n", "1`r", "1`r`n", "`t1", "1`t")) {
            $deployConfigPermissiveNumber = 0
            Assert-DeployConfigTest ([int]::TryParse($deployConfigPermissiveInteger, [ref]$deployConfigPermissiveNumber) -and $deployConfigPermissiveNumber -eq 1) 'TryParse alone accepts the regression fixture as one'
            Assert-DeployConfigTest ([int]$deployConfigPermissiveInteger -eq 1 -and -not [regex]::IsMatch($deployConfigPermissiveInteger, $deployConfigCanonicalPattern)) 'PowerShell conversion must not bypass the canonical azd decimal representation'
        }
    }
    Invoke-DeployConfigCase 'PoC sample and root CLI defaults use maximum one instead of the historical two' {
        $deployConfigPocSample = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Join-Path $deployConfigTestRoot 'infra/environments/poc/config.example.json'))) -AsHashtable
        Assert-DeployConfigTest ($deployConfigPocSample.containerMaxReplicas -is [long] -and $deployConfigPocSample.containerMaxReplicas -eq 1 -and $deployConfigPocSample.containerMinReplicas -eq 0) 'the actual PoC sample uses JSON integer max one and min zero'
        $deployConfigRootDefaults = @($deployConfigAst.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -ceq '$defaults'
        })
        Assert-DeployConfigTest ($deployConfigRootDefaults.Count -eq 1) 'root CLI and ConfigFile share exactly one unconditional defaults assignment'
        $deployConfigDefaultScales = @{}
        foreach ($deployConfigDefaultEntry in $deployConfigRootDefaults[0].Right.Expression.KeyValuePairs) {
            if ($deployConfigDefaultEntry.Item1.Value -cin @('CONTAINER_MAX_REPLICAS', 'CONTAINER_MIN_REPLICAS')) {
                $deployConfigDefaultScales[$deployConfigDefaultEntry.Item1.Value] = $deployConfigDefaultEntry.Item2.PipelineElements[0].Expression.Value
            }
        }
        Assert-DeployConfigTest ($deployConfigDefaultScales.Count -eq 2 -and $deployConfigDefaultScales.CONTAINER_MAX_REPLICAS -ceq '1' -and $deployConfigDefaultScales.CONTAINER_MIN_REPLICAS -ceq '0') 'legacy root CLI defaults are min zero and max one, never the historical max two'
    }

    function New-DeployConfigNumericSandboxInput {
        param([string]$Source, [string]$Key, [string]$Name, [object]$Value)
        $deployConfigNumericInput = New-DeploySandboxInput
        $deployConfigNumericInput.Fixture.RegisterProviders = $true
        if ($Source -ceq 'retained') {
            $deployConfigNumericInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
            $deployConfigNumericInput.Retained[$Name] = [string]$Value
        }
        else { $deployConfigNumericInput.Fixture[$Key] = $Value }
        $deployConfigNumericInput.Json = ConvertTo-Json $deployConfigNumericInput.Fixture
        if ($Source -cne 'retained') {
            $deployConfigNumericParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigNumericInput.Fixture)
            $deployConfigNumericValues = ConvertTo-DeployConfigValues $deployConfigNumericParsed
            Assert-DeployConfigTest ($deployConfigNumericParsed[$Key] -is [string] -and $deployConfigNumericParsed[$Key] -ceq [string]$Value -and $deployConfigNumericValues[$Name] -ceq [string]$Value) 'the pure loader/mapper preserve numeric strings verbatim; orchestration owns canonical validation'
            if ($Source -ceq 'resolved') {
                $deployConfigNumericInput.NumericResolvedPath = Save-ResolvedDeploymentConfig $deployConfigNumericParsed $deployConfigNumericValues
                $deployConfigNumericInput.Json = [IO.File]::ReadAllText($deployConfigNumericInput.NumericResolvedPath)
                $deployConfigNumericReload = Read-DeploymentConfig $deployConfigNumericInput.NumericResolvedPath
                Assert-DeployConfigTest ($deployConfigNumericReload[$Key] -ceq [string]$Value -and $deployConfigNumericReload.ResolvedConfiguration -and -not $deployConfigNumericReload.AutoGenerateNames) 'real saved-file retries retain the exact numeric string and retry metadata without trimming or coercion'
                Assert-DeployConfigTest ($deployConfigNumericInput.Environments.Count -eq 0 -and $deployConfigNumericInput.Retained.Count -eq 0) 'resolved numeric validation starts without any local azd state'
            }
        }
        return $deployConfigNumericInput
    }
    $deployConfigMainNumericSettings = @(
        @{ Key = 'chatModelCapacity'; Name = 'CHAT_MODEL_CAPACITY'; Minimum = 1 },
        @{ Key = 'embeddingModelCapacity'; Name = 'EMBEDDING_MODEL_CAPACITY'; Minimum = 1 },
        @{ Key = 'embeddingDimensions'; Name = 'EMBEDDING_DIMENSIONS'; Minimum = 1 },
        @{ Key = 'containerMaxReplicas'; Name = 'CONTAINER_MAX_REPLICAS'; Minimum = 1 },
        @{ Key = 'containerMinReplicas'; Name = 'CONTAINER_MIN_REPLICAS'; Minimum = 0 }
    )
    $deployConfigMainNumericCases = @(
        @{ Label = 'trailing-space'; Value = '1 '; Kind = 'invalid' },
        @{ Label = 'leading-space'; Value = ' 1'; Kind = 'invalid' },
        @{ Label = 'plus-sign'; Value = '+1'; Kind = 'invalid' },
        @{ Label = 'leading-zero'; Value = '01'; Kind = 'invalid' },
        @{ Label = 'final-LF'; Value = "1`n"; Kind = 'invalid' },
        @{ Label = 'final-CR'; Value = "1`r"; Kind = 'invalid' },
        @{ Label = 'final-CRLF'; Value = "1`r`n"; Kind = 'invalid' },
        @{ Label = 'leading-tab'; Value = "`t1"; Kind = 'invalid' },
        @{ Label = 'trailing-tab'; Value = "1`t"; Kind = 'invalid' },
        @{ Label = 'embedded-tab'; Value = "1`t0"; Kind = 'invalid' },
        @{ Label = 'leading-nonbreaking-space'; Value = "$([char]0x00a0)1"; Kind = 'invalid' },
        @{ Label = 'trailing-nonbreaking-space'; Value = "1$([char]0x00a0)"; Kind = 'invalid' },
        @{ Label = 'fullwidth-one'; Value = [string][char]0xff11; Kind = 'invalid' },
        @{ Label = 'fullwidth-zero'; Value = [string][char]0xff10; Kind = 'invalid' },
        @{ Label = 'Arabic-Indic-digit'; Value = [string][char]0x0661; Kind = 'invalid' },
        @{ Label = 'trailing-NUL'; Value = "1$([char]0)"; Kind = 'invalid' },
        @{ Label = 'negative'; Value = '-1'; Kind = 'invalid' },
        @{ Label = 'negative-zero'; Value = '-0'; Kind = 'invalid' },
        @{ Label = 'repeated-zero'; Value = '00'; Kind = 'invalid' },
        @{ Label = 'fractional'; Value = '1.5'; Kind = 'invalid' },
        @{ Label = 'exponent'; Value = '1e0'; Kind = 'invalid' },
        @{ Label = 'int32-overflow'; Value = '2147483648'; Kind = 'invalid' },
        @{ Label = 'nonnumeric'; Value = 'not-an-integer'; Kind = 'invalid' },
        @{ Label = 'canonical-zero'; Value = '0'; Kind = 'zero' },
        @{ Label = 'canonical-one'; Value = '1'; Kind = 'one' },
        @{ Label = 'computed-fifty'; Value = (5 * 10); Kind = 'fifty' },
        @{ Label = 'canonical-int32-maximum'; Value = '2147483647'; Kind = 'int32-maximum' }
    )
    foreach ($deployConfigNumericSource in @('configured', 'retained', 'resolved')) {
        foreach ($deployConfigNumericSetting in $deployConfigMainNumericSettings) {
            foreach ($deployConfigNumericCase in $deployConfigMainNumericCases) {
                Invoke-DeployConfigCase "main numeric guard $($deployConfigNumericSetting.Name) $($deployConfigNumericCase.Label) from $deployConfigNumericSource" {
                    $deployConfigSandboxInput = New-DeployConfigNumericSandboxInput -Source $deployConfigNumericSource -Key $deployConfigNumericSetting.Key -Name $deployConfigNumericSetting.Name -Value $deployConfigNumericCase.Value
                    $deployConfigNumericExpected = ''
                    if ($deployConfigNumericCase.Kind -ceq 'invalid' -or ($deployConfigNumericCase.Kind -ceq 'zero' -and $deployConfigNumericSetting.Minimum -eq 1)) {
                        $deployConfigNumericExpected = "$($deployConfigNumericSetting.Name) must be an integer >= $($deployConfigNumericSetting.Minimum), written as decimal digits without whitespace or signs."
                    }
                    elseif ($deployConfigNumericCase.Kind -cin @('fifty', 'int32-maximum')) {
                        if ($deployConfigNumericSetting.Name -ceq 'CONTAINER_MAX_REPLICAS') { $deployConfigNumericExpected = 'The demo deployment requires containerMaxReplicas: 1 and containerMinReplicas: 0 or 1. The analysis backend is always kept at one running replica for local jobs and artifacts.' }
                        elseif ($deployConfigNumericSetting.Name -ceq 'CONTAINER_MIN_REPLICAS') { $deployConfigNumericExpected = 'Maximum replicas must be >= minimum replicas.' }
                        elseif ($deployConfigNumericSetting.Name -ceq 'EMBEDDING_DIMENSIONS' -and $deployConfigNumericCase.Kind -ceq 'int32-maximum') { $deployConfigNumericExpected = 'Embedding dimensions are incompatible with the selected model.' }
                    }
                    $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                    if ($deployConfigNumericExpected) {
                        $deployConfigNumericErrorPattern = '\A' + [regex]::Escape($deployConfigNumericExpected) + '\z'
                        Assert-DeployConfigTest ($deployConfigResult.Error -cmatch $deployConfigNumericErrorPattern) 'invalid numeric syntax/range fails at the main guard; canonical integers still reach the existing semantic constraints'
                        Assert-DeployConfigTest ($deployConfigResult.AzdCalls.Count -eq 0 -and $deployConfigResult.RecoveryCalls.Count -eq 0 -and $deployConfigResult.HashCalls -eq 0) 'numeric rejection precedes azd authentication, credential recovery and hashing'
                        $deployConfigNumericCloudEvents = @('account-list', 'account-selected', 'principal-user', 'principal-sp', 'account-default', 'auth-check', 'providers-read', 'groups-read', 'permissions', 'images-new', 'images-live', 'secret-validation', 'secret-recovery')
                        Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -cin $deployConfigNumericCloudEvents }).Count -eq 0) 'all cloud/authentication reads are absent after invalid effective numeric input'
                        Assert-DeploySandboxNoWrites $deployConfigResult
                    }
                    else {
                        Assert-DeploySandboxSuccess $deployConfigResult
                        Assert-DeployConfigTest ($deployConfigResult.Writes[$deployConfigNumericSetting.Name] -ceq [string]$deployConfigNumericCase.Value -and $deployConfigResult.Saves[0].Values[$deployConfigNumericSetting.Name] -ceq [string]$deployConfigNumericCase.Value) 'canonical zero/one, computed fifty and in-range capacities reach saver and azd unchanged, never Atoi/default fallback'
                    }
                    if ($deployConfigNumericSource -ceq 'retained') {
                        Assert-DeployConfigTest ($deployConfigSandboxInput.Retained[$deployConfigNumericSetting.Name] -ceq [string]$deployConfigNumericCase.Value) 'numeric validation never rewrites retained input to a default or trimmed value'
                    }
                    elseif ($deployConfigNumericSource -ceq 'resolved') {
                        Assert-DeployConfigTest ([IO.File]::ReadAllText($deployConfigSandboxInput.NumericResolvedPath) -ceq $deployConfigSandboxInput.Json) 'numeric validation never overwrites or silently migrates the real resolved input'
                    }
                }
            }
        }
    }
    foreach ($deployConfigReplicaSource in @('configured-number', 'configured-string', 'retained', 'resolved')) {
        foreach ($deployConfigMinimumReplicas in @(0, 1)) {
            Invoke-DeployConfigCase "single-process replica gate accepts min=$deployConfigMinimumReplicas max=1 from $deployConfigReplicaSource" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                if ($deployConfigReplicaSource -ceq 'retained') {
                    $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
                    $deployConfigSandboxInput.Retained.CONTAINER_MIN_REPLICAS = [string]$deployConfigMinimumReplicas
                    $deployConfigSandboxInput.Retained.CONTAINER_MAX_REPLICAS = '1'
                }
                else {
                    $deployConfigSandboxInput.Fixture.containerMinReplicas = if ($deployConfigReplicaSource -ceq 'configured-number') { $deployConfigMinimumReplicas } else { [string]$deployConfigMinimumReplicas }
                    $deployConfigSandboxInput.Fixture.containerMaxReplicas = if ($deployConfigReplicaSource -ceq 'configured-number') { 1 } else { '1' }
                    $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                    if ($deployConfigReplicaSource -ceq 'resolved') {
                        $deployConfigReplicaParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigSandboxInput.Fixture)
                        $deployConfigReplicaPath = Save-ResolvedDeploymentConfig $deployConfigReplicaParsed (ConvertTo-DeployConfigValues $deployConfigReplicaParsed)
                        $deployConfigSandboxInput.Json = [IO.File]::ReadAllText($deployConfigReplicaPath)
                    }
                }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                Assert-DeploySandboxSuccess $deployConfigResult
                Assert-DeployConfigTest ($deployConfigResult.Writes.CONTAINER_MIN_REPLICAS -ceq [string]$deployConfigMinimumReplicas -and $deployConfigResult.Saves[0].Values.CONTAINER_MIN_REPLICAS -ceq [string]$deployConfigMinimumReplicas -and $deployConfigResult.Saves[0].Values.CONTAINER_MAX_REPLICAS -ceq '1') 'both supported minimums survive config, retry, saver and azd without silently changing scale'
            }
        }
    }
    foreach ($deployConfigReplicaSource in @('configured', 'retained', 'resolved')) {
        foreach ($deployConfigInvalidReplicas in @(
            @{ Label = 'legacy-max-two'; Min = 0; Max = 2; Pattern = '\AThe demo deployment requires containerMaxReplicas: 1 and containerMinReplicas: 0 or 1\. The analysis backend is always kept at one running replica for local jobs and artifacts\.\z' },
            @{ Label = 'one-to-two'; Min = 1; Max = 2; Pattern = '\AThe demo deployment requires containerMaxReplicas: 1 and containerMinReplicas: 0 or 1\.' },
            @{ Label = 'two-to-two'; Min = 2; Max = 2; Pattern = '\AThe demo deployment requires containerMaxReplicas: 1 and containerMinReplicas: 0 or 1\.' },
            @{ Label = 'maximum-below-minimum'; Min = 2; Max = 1; Pattern = '\AMaximum replicas must be >= minimum replicas\.\z' },
            @{ Label = 'zero-maximum'; Min = 0; Max = 0; Pattern = '\ACONTAINER_MAX_REPLICAS must be an integer >= 1, written as decimal digits without whitespace or signs\.\z' },
            @{ Label = 'negative-maximum'; Min = 0; Max = -1; Pattern = '\ACONTAINER_MAX_REPLICAS must be an integer >= 1, written as decimal digits without whitespace or signs\.\z' },
            @{ Label = 'fractional-maximum'; Min = 0; Max = '1.5'; Pattern = '\ACONTAINER_MAX_REPLICAS must be an integer >= 1, written as decimal digits without whitespace or signs\.\z' },
            @{ Label = 'overflow-maximum'; Min = 0; Max = '2147483648'; Pattern = '\ACONTAINER_MAX_REPLICAS must be an integer >= 1, written as decimal digits without whitespace or signs\.\z' },
            @{ Label = 'negative-minimum'; Min = -1; Max = 1; Pattern = '\ACONTAINER_MIN_REPLICAS must be an integer >= 0, written as decimal digits without whitespace or signs\.\z' },
            @{ Label = 'noninteger-minimum'; Min = 'not-an-integer'; Max = 1; Pattern = '\ACONTAINER_MIN_REPLICAS must be an integer >= 0, written as decimal digits without whitespace or signs\.\z' }
        )) {
            Invoke-DeployConfigCase "replica gate rejects $($deployConfigInvalidReplicas.Label) from $deployConfigReplicaSource before authentication or writes" {
                $deployConfigSandboxInput = New-DeploySandboxInput
                $deployConfigSandboxInput.Fixture.RegisterProviders = $true
                if ($deployConfigReplicaSource -ceq 'retained') {
                    $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
                    $deployConfigSandboxInput.Retained.CONTAINER_MIN_REPLICAS = [string]$deployConfigInvalidReplicas.Min
                    $deployConfigSandboxInput.Retained.CONTAINER_MAX_REPLICAS = [string]$deployConfigInvalidReplicas.Max
                }
                else {
                    $deployConfigSandboxInput.Fixture.containerMinReplicas = $deployConfigInvalidReplicas.Min
                    $deployConfigSandboxInput.Fixture.containerMaxReplicas = $deployConfigInvalidReplicas.Max
                }
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                if ($deployConfigReplicaSource -ceq 'resolved') {
                    $deployConfigReplicaParsed = Read-DeploymentConfig (Write-DeployConfigFixture $deployConfigSandboxInput.Fixture)
                    $deployConfigReplicaPath = Save-ResolvedDeploymentConfig $deployConfigReplicaParsed (ConvertTo-DeployConfigValues $deployConfigReplicaParsed)
                    $deployConfigSandboxInput.Json = [IO.File]::ReadAllText($deployConfigReplicaPath)
                }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
                Assert-DeployConfigTest ($deployConfigResult.Error -match $deployConfigInvalidReplicas.Pattern) 'positive-integer and min/max validation precede the actionable single-process conversation-store rule'
                Assert-DeployConfigTest ($deployConfigResult.AzdCalls.Count -eq 0 -and $deployConfigResult.RecoveryCalls.Count -eq 0) 'invalid scale never checks azd authentication or attempts credential recovery'
                foreach ($deployConfigForbiddenReplicaEvent in @('account-list', 'account-selected', 'principal-user', 'principal-sp', 'account-default', 'auth-check', 'providers-read', 'groups-read', 'permissions', 'images-new', 'images-live', 'secret-validation', 'secret-recovery')) {
                    Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains $deployConfigForbiddenReplicaEvent) 'replica rejection precedes Assert-Operator and every cloud/authentication read'
                }
                Assert-DeploySandboxNoWrites $deployConfigResult
                if ($deployConfigReplicaSource -ceq 'retained') {
                    Assert-DeployConfigTest ($deployConfigSandboxInput.Retained.CONTAINER_MIN_REPLICAS -ceq [string]$deployConfigInvalidReplicas.Min -and $deployConfigSandboxInput.Retained.CONTAINER_MAX_REPLICAS -ceq [string]$deployConfigInvalidReplicas.Max) 'old retained max two is rejected with guidance, never silently rewritten to one'
                }
                if ($deployConfigReplicaSource -ceq 'resolved') {
                    Assert-DeployConfigTest ([IO.File]::ReadAllText($deployConfigReplicaPath) -ceq $deployConfigSandboxInput.Json) 'invalid historical resolved scale is not overwritten or silently migrated'
                }
            }
        }
    }
    foreach ($deployConfigOutputTarget in @(
        @('AZURE_RESOURCE_GROUP', 'rg-repointed'),
        @('AZURE_LOCATION', 'eastus2'),
        @('AZURE_SUBSCRIPTION_ID', '22222222-3333-4444-5555-666666666666')
    )) {
        Invoke-DeployConfigCase "post-provision output cannot repoint $($deployConfigOutputTarget[0])" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.ProvisionOutputs[$deployConfigOutputTarget[0]] = $deployConfigOutputTarget[1]
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -ceq 'Provisioned output changed the pinned target; refusing to upload or deploy.') 'the existing pinned-output guard remains unchanged'
            Assert-DeployConfigTest (@($deployConfigResult.Events | Where-Object { $_ -ceq 'provision' }).Count -eq 1 -and $deployConfigResult.Events -cnotcontains 'deploy' -and $deployConfigResult.Events -cnotcontains 'health') 'changed outputs stop after exactly one provision and before app deployment/health'
            Assert-DeployConfigTest ($deployConfigResult.AuthCalls.Count -eq 1 -and $deployConfigResult.StageSecrets.Count -eq 1 -and $deployConfigResult.StageSecrets[0].Stage -ceq 'provision') 'no secret handoff to a repointed deployment stage'
            Assert-DeployConfigTest ($deployConfigResult.Writes.AZURE_RESOURCE_GROUP -ceq 'rg-fixed' -and $deployConfigResult.Writes.AZURE_LOCATION -ceq 'japaneast' -and $deployConfigResult.Writes.AZURE_SUBSCRIPTION_ID -ceq $deployConfigSandboxInput.Subscription) 'synthetic changed outputs do not alter the original saved environment targets'
        }
    }
    foreach ($deployConfigSearchSkuSource in @('config', 'retained')) {
        Invoke-DeployConfigCase "obsolete Search SKU is ignored from $deployConfigSearchSkuSource" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            if ($deployConfigSearchSkuSource -ceq 'config') {
                $deployConfigSandboxInput.Fixture.searchSku = 'obsolete-not-a-sku'
                $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            }
            else {
                $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
                $deployConfigSandboxInput.Retained.SEARCH_SKU = 'free'
            }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeployConfigTest (-not $deployConfigResult.Writes.ContainsKey('SEARCH_SKU') -and -not $deployConfigResult.Saves[0].Values.ContainsKey('SEARCH_SKU')) 'unused Search SKU cannot trigger validation, provision or resolved-config persistence'
            Assert-DeployConfigTest (@($deployConfigResult.Warnings | Where-Object { $_ -match 'Legacy Search settings are ignored' }).Count -eq 1) 'obsolete Search SKU is explicitly reported without echoing its value'
        }
    }
    foreach ($deployConfigRuntimeBoundary in @('minimum', 'maximum')) {
        Invoke-DeployConfigCase "obsolete Search bounds are ignored while active typed boolean overrides remain" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigAtMaximum = $deployConfigRuntimeBoundary -ceq 'maximum'
            $deployConfigSandboxInput.Fixture.maxRetrievedDocuments = if ($deployConfigAtMaximum) { 10 } else { 1 }
            $deployConfigSandboxInput.Fixture.maxPagesPerDocument = if ($deployConfigAtMaximum) { '10' } else { '1' }
            $deployConfigSandboxInput.Fixture.semanticScoreThreshold = if ($deployConfigAtMaximum) { '4' } else { '0' }
            foreach ($deployConfigBoolean in $deployConfigRuntimeBooleans) { $deployConfigSandboxInput.Fixture[$deployConfigBoolean] = $deployConfigAtMaximum }
            $deployConfigSandboxInput.Fixture.pdfPreviewEnabled = $false
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeployConfigTest (-not $deployConfigResult.Writes.ContainsKey('MAX_RETRIEVED_DOCUMENTS') -and -not $deployConfigResult.Writes.ContainsKey('MAX_PAGES_PER_DOCUMENT') -and -not $deployConfigResult.Writes.ContainsKey('SEMANTIC_SCORE_THRESHOLD')) 'obsolete retrieval/semantic options never reach app deployment'
            foreach ($deployConfigBoolean in @('pdfPreviewEnabled', 'preserveFoundryProjectAssociation')) {
                $deployConfigExpectedBooleanText = if ($deployConfigBoolean -ceq 'pdfPreviewEnabled') { 'false' } else { [string]$deployConfigAtMaximum }
                Assert-DeployConfigTest ($deployConfigResult.Writes[$deployConfigRuntimeMap[$deployConfigBoolean]] -ceq $deployConfigExpectedBooleanText) "explicit typed $deployConfigBoolean retains its effective value, with PDF preview always false"
            }
        }
    }
    foreach ($deployConfigInvalidRuntime in @(
        @('searchQueryMode', 'vector', 'SEARCH_QUERY_MODE must be hybrid'),
        @('searchQueryMode', 'Hybrid', 'SEARCH_QUERY_MODE must be hybrid'),
        @('searchIndexName', 'a', 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('searchIndexName', 'Pdf-rag', 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('searchIndexName', '-pdf-rag', 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('searchIndexName', 'pdf-rag-', 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('searchIndexName', 'pdf--rag', 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('searchIndexName', ('a' * 115), 'Invalid AZURE_SEARCH_INDEX_NAME'),
        @('maxRetrievedDocuments', 0, 'MAX_RETRIEVED_DOCUMENTS must be an integer from 1 to 10'),
        @('maxRetrievedDocuments', 11, 'MAX_RETRIEVED_DOCUMENTS must be an integer from 1 to 10'),
        @('maxRetrievedDocuments', '1.5', 'MAX_RETRIEVED_DOCUMENTS must be an integer from 1 to 10'),
        @('maxRetrievedDocuments', '2147483648', 'MAX_RETRIEVED_DOCUMENTS must be an integer from 1 to 10'),
        @('maxPagesPerDocument', 0, 'MAX_PAGES_PER_DOCUMENT must be an integer from 1 to 10'),
        @('maxPagesPerDocument', 11, 'MAX_PAGES_PER_DOCUMENT must be an integer from 1 to 10'),
        @('maxPagesPerDocument', 'not-an-integer', 'MAX_PAGES_PER_DOCUMENT must be an integer from 1 to 10'),
        @('semanticScoreThreshold', '-0.1', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', '4.1', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', 'NaN', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', 'Infinity', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', '-Infinity', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', '2,5', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('semanticScoreThreshold', 'not-a-number', 'SEMANTIC_SCORE_THRESHOLD must be a number from 0 to 4'),
        @('additionalStorageIpCidrs', '10.0.0.0/24', 'actual public IPv4 egress range'),
        @('additionalStorageIpCidrs', '203.0.113.4/32', 'actual public IPv4 egress range'),
        @('additionalStorageIpCidrs', '8.8.8.8/0', 'unrestricted /0 is not allowed'),
        @('additionalStorageIpCidrs', 'not-a-cidr', 'explicit IPv4 CIDR'),
        @('additionalStorageIpCidrs', '8.8.8.0/24,10.0.0.0/24', 'actual public IPv4 egress range')
    )) {
        Invoke-DeployConfigCase "runtime validation rejects $($deployConfigInvalidRuntime[0])=$($deployConfigInvalidRuntime[1]) before writes" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Fixture[$deployConfigInvalidRuntime[0]] = $deployConfigInvalidRuntime[1]
            $deployConfigSandboxInput.Fixture.RegisterProviders = $true
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            if ($deployConfigInvalidRuntime[0] -in $deployConfigLegacySearchKeys) {
                Assert-DeploySandboxSuccess $deployConfigResult
                Assert-DeployConfigTest (-not $deployConfigResult.Writes.ContainsKey($deployConfigRuntimeMap[$deployConfigInvalidRuntime[0]])) 'unused legacy Search values are not forwarded or validated against a nonexistent Search service'
                Assert-DeployConfigTest (@($deployConfigResult.Warnings | Where-Object { $_ -match 'Legacy Search settings are ignored' }).Count -eq 1) 'ignored legacy Search inputs receive explicit non-secret guidance'
                return
            }
            Assert-DeployConfigTest ($deployConfigResult.Error -match $deployConfigInvalidRuntime[2]) 'runtime validation reports the expected non-secret guidance'
            Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'account-list' -and $deployConfigResult.Events -cnotcontains 'providers-register' -and $deployConfigResult.Events -cnotcontains 'env-new') 'invalid runtime settings fail before identity/provider gates or any local configuration/environment writes'
        }
    }
    foreach ($deployConfigBoolean in @('preserveFoundryProjectAssociation')) {
        Invoke-DeployConfigCase "retained invalid $deployConfigBoolean is rejected by runtime boolean validation" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
            $deployConfigSandboxInput.Retained[$deployConfigRuntimeMap[$deployConfigBoolean]] = 'not-a-boolean'
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match ($deployConfigRuntimeMap[$deployConfigBoolean] + ' must be true or false')) 'retained strings are validated even though ConfigFile booleans are already typed'
            Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'account-list') 'invalid retained booleans fail before all configuration/environment writes'
        }
    }
    foreach ($deployConfigRetainedPDF in @('true', 'True', 'not-a-boolean')) {
        Invoke-DeployConfigCase "retained PDF preview $deployConfigRetainedPDF and diagnostics cannot reactivate removed endpoints" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
            $deployConfigSandboxInput.Retained.PDF_PREVIEW_ENABLED = $deployConfigRetainedPDF
            $deployConfigSandboxInput.Retained.DIAGNOSTICS_ENABLED = 'true'
            $deployConfigSandboxInput.Retained.CONTENT_UNDERSTANDING_MODEL_NAME = 'obsolete-retained-model'
            $deployConfigSandboxInput.Retained.CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME = 'obsolete-retained-deployment'
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeploySandboxSuccess $deployConfigResult
            Assert-DeployConfigTest ($deployConfigResult.Saves[0].Values.PDF_PREVIEW_ENABLED -ceq 'false' -and $deployConfigResult.Saves[0].Values.DIAGNOSTICS_ENABLED -ceq 'false') 'even invalid retained PDF values are replaced before validation and resolved save'
        }
    }
    foreach ($deployConfigDiagnosticsMode in @('enabled', 'rejected', 'absent', 'wrong-case')) {
        Invoke-DeployConfigCase "diagnostics is enabled only by an exact process opt-in and validated before any write: $deployConfigDiagnosticsMode" {
            $deployConfigPreviousDiagnostics = [Environment]::GetEnvironmentVariable('DIAGNOSTICS_ENABLED', 'Process')
            try {
                $deployConfigSandboxInput = New-DeploySandboxInput
                $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false })
                $deployConfigSandboxInput.Retained.DIAGNOSTICS_ENABLED = 'true'
                [Environment]::SetEnvironmentVariable('DIAGNOSTICS_ENABLED', @{ enabled = 'true'; rejected = 'true'; 'wrong-case' = 'True' }[$deployConfigDiagnosticsMode], 'Process')
                if ($deployConfigDiagnosticsMode -ceq 'rejected') { $deployConfigSandboxInput.FailAt = 'diagnostics-auth' }
                $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            }
            finally { [Environment]::SetEnvironmentVariable('DIAGNOSTICS_ENABLED', $deployConfigPreviousDiagnostics, 'Process') }
            if ($deployConfigDiagnosticsMode -ceq 'enabled') {
                Assert-DeploySandboxSuccess $deployConfigResult -ExpectedDiagnostics 'true'
                $deployConfigDiagnosticsEvent = [array]::IndexOf($deployConfigResult.Events, 'diagnostics-auth')
                Assert-DeployConfigTest ($deployConfigDiagnosticsEvent -ge 0 -and $deployConfigDiagnosticsEvent -lt [array]::IndexOf($deployConfigResult.Events, 'resolved-save') -and
                    $deployConfigDiagnosticsEvent -lt [array]::IndexOf($deployConfigResult.Events, 'env-set:DIAGNOSTICS_ENABLED')) 'the credential is validated before the resolved save and any azd write'
                Assert-DeployConfigTest ($deployConfigResult.Saves[0].Values.DIAGNOSTICS_ENABLED -ceq 'true' -and $deployConfigResult.Writes.DIAGNOSTICS_ENABLED -ceq 'true') 'an explicit opt-in enables diagnostics in the resolved values and azd environment'
            }
            elseif ($deployConfigDiagnosticsMode -ceq 'rejected') {
                Assert-DeployConfigTest ($deployConfigResult.Error -match 'Synthetic failure at diagnostics-auth') 'an invalid diagnostics credential stops the deployment'
                Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'auth-wrapper') 'no azd write, resolved save or provisioning precedes the rejection'
            }
            else {
                Assert-DeploySandboxSuccess $deployConfigResult
                Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'diagnostics-auth') 'no diagnostics credential is required unless diagnostics was requested'
                Assert-DeployConfigTest ($deployConfigResult.Saves[0].Values.DIAGNOSTICS_ENABLED -ceq 'false' -and $deployConfigResult.Writes.DIAGNOSTICS_ENABLED -ceq 'false') 'absent or non-exact opt-in forces diagnostics off even when azd retained true'
            }
        }
    }
    Invoke-DeployConfigCase 'real diagnostics credential validator requires a valid hash and a username different from the frontend' {
        $deployConfigFrontendFixture = $script:deployConfigTestState.AuthFixtures.CallerSecret
        $deployConfigDiagnosticsFixture = 'synthetic-diagnostics:$2b$12$' + ('D' * 53)
        Assert-DiagnosticsBasicAuthSecret -Secret $deployConfigDiagnosticsFixture -FrontendSecret $deployConfigFrontendFixture
        $deployConfigDiagnosticsRejections = @(
            @{ Secret = ''; Pattern = 'requires DIAGNOSTICS_BASIC_AUTH_SECRET' }
            @{ Secret = 'synthetic-plaintext-password'; Pattern = 'valid shared ID and bcrypt cost-12 hash' }
            @{ Secret = 'synthetic-caller:$2b$12$' + ('E' * 53); Pattern = 'different username' }
        )
        foreach ($deployConfigRejection in $deployConfigDiagnosticsRejections) {
            $deployConfigRejectionMessage = ''
            try { Assert-DiagnosticsBasicAuthSecret -Secret $deployConfigRejection.Secret -FrontendSecret $deployConfigFrontendFixture }
            catch { $deployConfigRejectionMessage = $_.Exception.Message }
            Assert-DeployConfigTest ($deployConfigRejectionMessage -match $deployConfigRejection.Pattern) 'invalid, missing or same-username diagnostics credentials are rejected'
            Assert-DeployConfigTest ($deployConfigRejection.Secret -eq '' -or -not $deployConfigRejectionMessage.Contains($deployConfigRejection.Secret)) 'the rejection never echoes the credential'
        }
    }
    foreach ($deployConfigGroupMode in @('approved', 'not-approved', 'mismatched-id', 'wrong-environment')) {
        Invoke-DeployConfigCase "mocked existing resource group gate: $deployConfigGroupMode" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Groups = @(@{ name = 'rg-fixed'; location = 'japaneast'; tags = @{ CostCenter = 'keep-me' } })
            $deployConfigSandboxInput.Fixture.AllowExistingResourceGroup = $deployConfigGroupMode -ceq 'approved'
            if ($deployConfigGroupMode -ceq 'mismatched-id') { $deployConfigSandboxInput.Groups[0].tags.DeploymentId = 'tg-ffffffff' }
            if ($deployConfigGroupMode -ceq 'wrong-environment') { $deployConfigSandboxInput.Groups[0].tags['azd-env-name'] = 'another-env' }
            $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            if ($deployConfigGroupMode -ceq 'approved') {
                Assert-DeploySandboxSuccess $deployConfigResult
                Assert-DeploySandboxTags $deployConfigResult $deployConfigSandboxInput.Groups[0].tags
            }
            else {
                $deployConfigGroupError = switch ($deployConfigGroupMode) {
                    'not-approved' { 'Existing group does not carry matching ownership tags' }
                    'mismatched-id' { 'Existing resource group DeploymentId does not match ConfigFile' }
                    'wrong-environment' { 'Existing resource group carries a different azd environment marker' }
                }
                Assert-DeployConfigTest ($deployConfigResult.Error -match $deployConfigGroupError) "group gate rejects with $deployConfigGroupError"
                Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'provision') 'group conflict prevents azd writes and provision'
            }
        }
    }
    foreach ($deployConfigFailureCase in @('ci-missing-secret', 'ci-missing-secret-registration-approved', 'model-unavailable', 'catalog-read', 'groups-read', 'auth-check', 'native-preflight', 'analysis-data-preflight', 'env-new', 'provision', 'deploy', 'health', 'empty-config', 'both-config-modes', 'restricted-no-cidr', 'invalid-capacity', 'target-pin', 'deployment-id')) {
        Invoke-DeployConfigCase "mocked orchestration fails closed: $deployConfigFailureCase" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigExpectedFailure = 'Synthetic failure at ' + [regex]::Escape($deployConfigFailureCase)
            switch ($deployConfigFailureCase) {
                'ci-missing-secret' {
                    $deployConfigSandboxInput.HasSecret = $false; $deployConfigSandboxInput.IsCI = $true
                    $deployConfigExpectedFailure = 'new deployment requires both -Username and -Password, or FRONTEND_BASIC_AUTH_SECRET supplied securely.*No credentials were generated and no provisioning was attempted'
                }
                'ci-missing-secret-registration-approved' {
                    $deployConfigSandboxInput.HasSecret = $false
                    $deployConfigSandboxInput.IsCI = $true
                    $deployConfigSandboxInput.Fixture.RegisterProviders = $true
                    $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture
                    $deployConfigExpectedFailure = 'new deployment requires both -Username and -Password, or FRONTEND_BASIC_AUTH_SECRET supplied securely.*No credentials were generated and no provisioning was attempted'
                }
                'model-unavailable' { $deployConfigSandboxInput.Catalog = @(); $deployConfigExpectedFailure = 'unavailable.*No other model/version' }
                'catalog-read' { $deployConfigSandboxInput.FailAt = 'model-catalog'; $deployConfigExpectedFailure = '(?s)Could not verify requested chat model.*No substitution or provisioning.*Synthetic failure at model-catalog' }
                'auth-check' { $deployConfigSandboxInput.AuthExit = 17; $deployConfigExpectedFailure = 'azd is not authenticated' }
                'empty-config' { $deployConfigSandboxInput.Parameters.ConfigFile = ''; $deployConfigExpectedFailure = 'ConfigFile requires a JSON file path' }
                'both-config-modes' { $deployConfigSandboxInput.Parameters.ConfigPath = 'config/legacy.json'; $deployConfigExpectedFailure = 'Use ConfigFile or legacy ConfigPath, not both' }
                'restricted-no-cidr' { $deployConfigSandboxInput.Fixture.storageNetworkAccess = 'restricted'; $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture; $deployConfigExpectedFailure = 'Restricted Storage requires allowedFrontendIpCidr' }
                'invalid-capacity' { $deployConfigSandboxInput.Fixture.chatModelCapacity = 'not-an-integer'; $deployConfigSandboxInput.Json = ConvertTo-Json $deployConfigSandboxInput.Fixture; $deployConfigExpectedFailure = 'CHAT_MODEL_CAPACITY must be an integer' }
                'target-pin' {
                    $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false }); $deployConfigSandboxInput.Retained = @{ RAG_TARGET_AZURE_RESOURCE_GROUP = 'rg-other' }
                    $deployConfigExpectedFailure = 'Refusing to repoint existing environment'
                }
                'deployment-id' {
                    $deployConfigSandboxInput.Environments = @(@{ Name = 'fixed-env'; IsDefault = $false }); $deployConfigSandboxInput.Retained = @{ DEPLOYMENT_ID = 'tg-ffffffff' }
                    $deployConfigExpectedFailure = 'DeploymentId differs from the retained deployment'
                }
                default { $deployConfigSandboxInput.FailAt = $deployConfigFailureCase }
            }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match $deployConfigExpectedFailure) 'orchestration reports the expected non-secret failure guidance'
            if ($deployConfigFailureCase -ceq 'groups-read') {
                Assert-DeploySandboxNoWrites $deployConfigResult
                Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'images-new' -and $deployConfigResult.Events -cnotcontains 'images-live' -and $deployConfigResult.Events -cnotcontains 'permissions') 'failed group reads propagate instead of being treated as an empty tag object or a nonexistent group'
            }
            if ($deployConfigFailureCase -in @('ci-missing-secret', 'ci-missing-secret-registration-approved')) {
                Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'providers-register') 'new CI deployment without a supplied secret fails before ALL writes, including the resolved configuration file'
                Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains 'secret-recovery') 'a new app without a process secret cannot attempt existing-app recovery'
                Assert-DeployConfigTest (@($deployConfigResult.HostMessages | Where-Object { $_ -match '^Frontend (username|password):' }).Count -eq 0) 'fresh CI failure displays no credentials'
                Assert-DeploySandboxNoWrites $deployConfigResult
            }
            $deployConfigDownstream = @('env-new', 'provision', 'deploy', 'health')
            $deployConfigFailureStageIndex = [array]::IndexOf($deployConfigDownstream, $deployConfigFailureCase)
            if ($deployConfigFailureStageIndex -ge 0) { $deployConfigDownstream = @($deployConfigDownstream | Select-Object -Skip ($deployConfigFailureStageIndex + 1)) }
            foreach ($deployConfigForbiddenStage in $deployConfigDownstream) { Assert-DeployConfigTest ($deployConfigResult.Events -cnotcontains $deployConfigForbiddenStage) "no downstream $deployConfigForbiddenStage after $deployConfigFailureCase" }
            if ($deployConfigFailureStageIndex -lt 0) { Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0) 'failure before environment creation writes no azd values' }
        }
    }
    foreach ($deployConfigLegacyExtra in $deployConfigRuntimeMap.Keys) {
        Invoke-DeployConfigCase "legacy ConfigPath still rejects ConfigFile-only setting $deployConfigLegacyExtra" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Parameters = @{ ConfigPath = 'config/legacy.json'; EnvironmentName = 'fixed-env'; ResourceGroupName = 'rg-fixed'; Location = 'japaneast'; SubscriptionId = $script:deployConfigTestState.Subscription }
            $deployConfigSandboxInput.LegacyJson = ConvertTo-Json @{ $deployConfigLegacyExtra = 'synthetic-public-setting' }
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match "Unknown configuration key '$deployConfigLegacyExtra'") 'extended loader support never silently expands the legacy schema'
            Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'env-list') 'legacy extension rejection happens before environment reads or writes'
        }
    }
    Invoke-DeployConfigCase 'legacy ConfigPath retains user-only mode and mandatory interactive model acknowledgement' {
        $deployConfigSandboxInput = New-DeploySandboxInput
        $deployConfigSandboxInput.Parameters = @{ ConfigPath = 'config/legacy.json'; EnvironmentName = 'fixed-env'; ResourceGroupName = 'rg-fixed'; Location = 'japaneast'; SubscriptionId = $script:deployConfigTestState.Subscription }
        $deployConfigSandboxInput.LegacyJson = '{"chatModelName":"gpt-5.4-mini","chatModelVersion":"2026-03-17"}'
        # Stop just before the expected legacy confirmation, without allowing a prompt.
        $deployConfigSandboxInput.AccountType = 'servicePrincipal'
        $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
        Assert-DeployConfigTest ($deployConfigResult.Error -match 'service principals are supported only in noninteractive deployment mode') 'legacy path does not opt in to service principals'
        Assert-DeployConfigTest ($deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Writes.Count -eq 0) 'legacy mode writes no resolved config or azd state before operator verification'
        $deployConfigPromptAsts = @($deployConfigAst.FindAll({ param($Node) $Node -is [Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -ceq 'Read-RequiredInput' -and $Node.Extent.Text -match 'MODELS VERIFIED' }, $true))
        Assert-DeployConfigTest ($deployConfigPromptAsts.Count -eq 1) 'legacy model acknowledgement remains exactly once in the real AST'
        $deployConfigPromptAncestor = $deployConfigPromptAsts[0].Parent
        while ($null -ne $deployConfigPromptAncestor -and $deployConfigPromptAncestor -isnot [Management.Automation.Language.IfStatementAst]) { $deployConfigPromptAncestor = $deployConfigPromptAncestor.Parent }
        # The nearest if validates the response; the outer if is the mode gate.
        $deployConfigPromptAncestor = $deployConfigPromptAncestor.Parent
        while ($null -ne $deployConfigPromptAncestor -and $deployConfigPromptAncestor -isnot [Management.Automation.Language.IfStatementAst]) { $deployConfigPromptAncestor = $deployConfigPromptAncestor.Parent }
        Assert-DeployConfigTest ($null -ne $deployConfigPromptAncestor -and $deployConfigPromptAncestor.Clauses[0].Item1.Extent.Text.Trim() -ceq '-not $nonInteractive') 'legacy acknowledgement is guarded by the non-config mode condition'
    }
    foreach ($deployConfigLegacyFailure in @('native-preflight', 'permissions')) {
        Invoke-DeployConfigCase "mocked legacy orchestration trace stops at $deployConfigLegacyFailure" {
            $deployConfigSandboxInput = New-DeploySandboxInput
            $deployConfigSandboxInput.Parameters = @{ ConfigPath = 'config/legacy.json'; EnvironmentName = 'fixed-env'; ResourceGroupName = 'rg-fixed'; Location = 'japaneast'; SubscriptionId = $script:deployConfigTestState.Subscription }
            $deployConfigSandboxInput.LegacyJson = '{"chatModelName":"gpt-5.4-mini","chatModelVersion":"2026-03-17"}'
            $deployConfigSandboxInput.AccountType = 'user'; $deployConfigSandboxInput.FailAt = $deployConfigLegacyFailure
            $deployConfigResult = Invoke-DeploySandbox $deployConfigSandboxInput
            Assert-DeployConfigTest ($deployConfigResult.Error -match ('Synthetic failure at ' + [regex]::Escape($deployConfigLegacyFailure))) 'legacy boundary failure propagates without prompting or being masked'
            Assert-DeployConfigTest ($deployConfigResult.Writes.Count -eq 0 -and $deployConfigResult.Saves.Count -eq 0 -and $deployConfigResult.Events -cnotcontains 'provision' -and $deployConfigResult.Events -cnotcontains 'deploy') 'legacy failure stops all downstream writes and stages'
            if ($deployConfigLegacyFailure -ceq 'permissions') {
                Assert-DeployConfigTest ($deployConfigResult.Events -ccontains 'principal-user' -and $deployConfigResult.Events -ccontains 'auth-check' -and $deployConfigResult.Events -ccontains 'providers-read' -and $deployConfigResult.Events -ccontains 'groups-read') 'legacy user/auth/provider/group trace executes the real body with mocks only'
            }
        }
    }
}
finally {
    $script:RepositoryRoot = $deployConfigTestRoot
    if ($deployConfigHadSecret) { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $deployConfigPreviousSecret, 'Process') }
    else { Remove-Item Env:FRONTEND_BASIC_AUTH_SECRET -ErrorAction SilentlyContinue }
    if ($deployConfigHadCI) { [Environment]::SetEnvironmentVariable('CI', $deployConfigPreviousCI, 'Process') }
    else { Remove-Item Env:CI -ErrorAction SilentlyContinue }
    if ([IO.Directory]::Exists($deployConfigTemporaryRoot)) { [IO.Directory]::Delete($deployConfigTemporaryRoot, $true) }
}
Write-Output "Deployment config offline tests: $($script:deployConfigTestState.Scenarios) scenarios, $($script:deployConfigTestState.Assertions) passed assertions, $($script:deployConfigTestState.Failures.Count) failed scenarios. Orchestration executes the mocked real AST body only; no deployment, Azure, azd, Python, network or installs. Temporary fixtures removed."
if ($script:deployConfigTestState.Failures.Count) { throw 'Deployment config offline tests failed; see scenario labels and counts above. Exception details suppressed.' }