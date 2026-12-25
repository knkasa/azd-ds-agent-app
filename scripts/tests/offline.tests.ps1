#requires -Version 7.0
# Invoked ONLY by validate.ps1. All CLI boundaries are mocked; no external commands or writes.
. (Join-Path $PSScriptRoot '../common.ps1')
. (Join-Path $PSScriptRoot '../search/definitions.ps1')
$realAzJson = ${function:Invoke-AzJson}
$realAzd = ${function:Invoke-Azd}
$testCount = 0
function Assert-Offline {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Offline test failed: $Message" }
    $script:testCount++
}
function Assert-OfflineThrows {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { $null = & $Action } catch { $threw = $true }
    Assert-Offline $threw $Message
}
# Default-deny every external boundary, even if a future test accidentally reaches one.
function Invoke-Native { throw 'Offline tests must never invoke an external process.' }
function Invoke-AzJson { throw 'Unexpected Azure read in offline tests.' }
function Invoke-Azd { throw 'Unexpected azd operation in offline tests.' }
$script:mockAzdOutput = ''
function Invoke-Azd {
    param([string[]]$Arguments, [string]$Operation)
    Assert-Offline (($Arguments -join ' ') -ceq 'env list --output json --no-prompt') 'only environment enumeration is mocked'
    return @{ ExitCode = 0; Output = $script:mockAzdOutput }
}
$script:mockAzdOutput = '[]'
$environments = @(Get-AzdEnvironments)
Assert-Offline ($environments.Count -eq 0) 'first run [] produces no null environment record'
$script:mockAzdOutput = '[{"Name":"one","IsDefault":true}]'
$environments = @(Get-AzdEnvironments)
Assert-Offline ($environments.Count -eq 1 -and $environments[0].Name -ceq 'one' -and $environments[0].IsDefault) 'singleton JSON array remains one environment'
$script:mockAzdOutput = '[{"Name":"one","IsDefault":false},{"Name":"two","IsDefault":true}]'
$environments = @(Get-AzdEnvironments)
Assert-Offline ($environments.Count -eq 2 -and $null -ne $environments[0] -and $environments[1].Name -ceq 'two') 'multiple environments retain order without null records'
foreach ($invalid in @('', 'not json', 'null', '{}', '"scalar"', '1', '[null]', '[[]]',
    '{"Name":"one","IsDefault":true}', '[{"Name":"one"}]', '[{"IsDefault":false}]',
    '[{"Name":"","IsDefault":false}]', '[{"Name":7,"IsDefault":false}]',
    '[{"Name":"one","IsDefault":"false"}]', '[{"Name":"one","IsDefault":null}]',
    '[{"Name":"one","IsDefault":false},{"Name":"ONE","IsDefault":false}]',
    '[{"Name":"one","IsDefault":true},{"Name":"two","IsDefault":true}]')) {
    $script:mockAzdOutput = $invalid
    Assert-OfflineThrows { Get-AzdEnvironments } 'malformed environment response rejected without printing raw content'
}
& {
    $languageOutputSyncTest = @{
        Calls = 0
        Output = '{"AZURE_LANGUAGE_ENDPOINT":"https://synthetic-foundry.cognitiveservices.azure.com","AZURE_AI_PROJECT_ENDPOINT":"https://synthetic-foundry.services.ai.azure.com/api/projects/test","CHAT_MODEL_DEPLOYMENT_NAME":"chat"}'
    }
    function Invoke-Azd {
        param([string[]]$Arguments, [string]$Operation)
        Assert-Offline (($Arguments -join '|') -ceq 'env|get-values|--output|json|--no-prompt|--environment|test') 'local runtime settings read only the explicitly selected azd environment'
        $languageOutputSyncTest.Calls++
        return @{ ExitCode = 0; Output = $languageOutputSyncTest.Output }
    }
    $languageOutputValues = Get-AzdValues 'test'
    Assert-Offline ($languageOutputValues.AZURE_LANGUAGE_ENDPOINT -ceq 'https://synthetic-foundry.cognitiveservices.azure.com') 'generated Language output survives the existing local environment reader without a config override or copy allowlist'
    Assert-Offline ($languageOutputValues.AZURE_AI_PROJECT_ENDPOINT -ceq 'https://synthetic-foundry.services.ai.azure.com/api/projects/test' -and
        $languageOutputValues.CHAT_MODEL_DEPLOYMENT_NAME -ceq 'chat' -and $languageOutputValues.Count -eq 3 -and $languageOutputSyncTest.Calls -eq 1) 'Language output preservation does not discard existing runtime settings'
}
function Invoke-Azd {
    param([string[]]$Arguments, [string]$Operation)
    Assert-Offline (($Arguments[0..2] -join ' ') -ceq 'env set SERVICE_BACKEND_IMAGE_NAME') 'image-state test mocks only the local azd image setting'
    $script:savedImageArguments = $Arguments
    return @{ ExitCode = 0; Output = '' }
}
Set-AzdValue 'test' 'SERVICE_BACKEND_IMAGE_NAME' ''
$legacyPassing = $PSVersionTable.PSVersion -lt [version]'7.3'
if (-not $legacyPassing) { $legacyPassing = $PSNativeCommandArgumentPassing -eq 'Legacy' }
$emptyArgument = if ($legacyPassing) { '""' } else { '' }
Assert-Offline ($script:savedImageArguments.Count -eq 7 -and $script:savedImageArguments[3] -ceq $emptyArgument) 'explicit empty bootstrap image state survives native argument passing'
Set-AzdValue 'test' 'SERVICE_BACKEND_IMAGE_NAME' 'owned.azurecr.io/backend:ready'
Assert-Offline ($script:savedImageArguments[3] -ceq 'owned.azurecr.io/backend:ready') 'nonempty image state is preserved verbatim'

Assert-Offline ((ConvertTo-NormalizedCidr '203.0.113.17/24') -ceq '203.0.113.0/24') 'CIDR host bits normalized'
Assert-Offline ((ConvertTo-NormalizedCidr '203.0.113.17/32') -ceq '203.0.113.17/32') 'single operator IP preserved'
Assert-Offline (Test-CidrContains '203.0.113.0/24' '203.0.113.17/32') 'firewall covers operator address'
Assert-Offline (-not (Test-CidrContains '203.0.113.17/32' '203.0.113.0/24')) 'firewall cannot cover a wider operator CIDR'
Assert-Offline ((Get-StorageOperatorCidr @{}) -ceq '') 'default identity mode needs no operator CIDR'
Assert-Offline ((Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'identity'; ALLOWED_FRONTEND_IP_CIDR = '' }) -ceq '') 'empty retained CIDR is accepted in identity mode'
Assert-Offline ((Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'restricted'; ALLOWED_FRONTEND_IP_CIDR = '8.8.8.9/24' }) -ceq '8.8.8.0/24') 'restricted Storage preserves normalized public operator rules'
Assert-Offline ((Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'identity'; ALLOWED_FRONTEND_IP_CIDR = '8.8.8.8/32' }) -ceq '8.8.8.8/32') 'identity mode retains an explicitly supplied Storage rule'
Assert-OfflineThrows { Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'restricted' } } 'restricted Storage requires an explicit CIDR'
Assert-OfflineThrows { Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'restricted'; ALLOWED_FRONTEND_IP_CIDR = ' ' } } 'restricted Storage rejects a blank CIDR'
Assert-OfflineThrows { Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'unknown' } } 'invalid Storage mode fails closed'
foreach ($invalid in @('0.0.0.0/0', '10.0.0.1/32', '203.0.113.1/32', '::1/128')) {
    Assert-OfflineThrows { Get-StorageOperatorCidr @{ STORAGE_NETWORK_ACCESS = 'restricted'; ALLOWED_FRONTEND_IP_CIDR = $invalid } } 'restricted Storage rejects unrestricted or nonpublic operator CIDRs'
}
foreach ($invalid in @('0.0.0.0/0', '999.0.0.1/24', '::1/128', '127.1/32', '1.2.3.4/33', '1.2.3.4', 'https://example.com')) {
    Assert-OfflineThrows { ConvertTo-NormalizedCidr $invalid } "invalid CIDR rejected: $invalid"
}
Assert-OfflineThrows { Assert-HttpsEndpoint 'https://example.com/?token=secret' 'test' '' } 'query credential endpoint rejected'
Assert-OfflineThrows { Assert-HttpsEndpoint 'http://example.com' 'test' '' } 'plaintext endpoint rejected'
Assert-OfflineThrows { Assert-HttpsEndpoint 'https://attacker.example' 'Search' '\.search\.windows\.net$' } 'Search audience host constrained'
Assert-Offline ((Get-Sha256Text 'abc') -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') 'deterministic SHA256'
$group = @{ tags = @{ 'azd-env-name' = 'test'; 'pdf-rag-template' = 'true' } }
Assert-Offline (Test-OwnedResourceGroup $group 'test') 'both ownership tags match'
Assert-Offline (-not (Test-OwnedResourceGroup $group 'other')) 'different environment not owned'
Assert-Offline (-not (Test-OwnedResourceGroup @{ tags = @{ 'azd-env-name' = 'test' } } 'test')) 'environment tag alone insufficient'
$permissions = @(@{ actions = @('*'); notActions = @('Microsoft.Authorization/*/write') })
Assert-Offline (Test-PermissionAction $permissions 'Microsoft.Storage/storageAccounts/write') 'effective wildcard permissions'
Assert-Offline (-not (Test-PermissionAction $permissions 'Microsoft.Authorization/roleAssignments/write')) 'Contributor is not sufficient for RBAC writes'
Assert-Offline (Test-PermissionAction $permissions 'Microsoft.ContainerRegistry/registries/runs/write') 'Contributor allows remote ACR build runs without a special build role'

& {
    $permissionReads = [Collections.Generic.List[string]]::new()
    function Invoke-AzJson {
        param([string[]]$Arguments, [string]$Operation)
        $permissionReads.Add($Arguments -join ' ')
        return @{ value = @(@{ actions = @('*'); notActions = @('Microsoft.Search/*') }) }
    }
    Assert-DeploymentPermissions '11111111-2222-3333-4444-555555555555' 'test' $false
    Assert-DeploymentPermissions '11111111-2222-3333-4444-555555555555' 'test' $true
    Assert-Offline ($permissionReads.Count -eq 3) 'new/existing app deployment requires no Search write permission while preserving subscription/target permission reads'
}

# Isolate provider mocks/state so the real delay helper and earlier CLI mocks survive unchanged.
& {
    Set-StrictMode -Version Latest
    $requiredProviders = @('Microsoft.Resources', 'Microsoft.App', 'Microsoft.OperationalInsights', 'Microsoft.ContainerRegistry',
        'Microsoft.Storage', 'Microsoft.CognitiveServices', 'Microsoft.ManagedIdentity')
    $providerTest = @{
        SubscriptionId = '11111111-2222-3333-4444-555555555555'
        Snapshots = [Collections.Generic.Queue[object]]::new()
        Requests = [Collections.Generic.List[string]]::new()
        Delays = [Collections.Generic.List[int]]::new()
        Events = [Collections.Generic.List[string]]::new()
        Violations = [Collections.Generic.List[string]]::new()
        Reads = 0; ReadFailureAt = 0; RequestFailureAt = 0; RequestThrowAt = 0
    }
    function New-ProviderInventory {
        param([hashtable]$States = @{}, [string[]]$Omit = @(), [string]$DefaultState = 'Registered')
        foreach ($namespace in $requiredProviders) {
            if ($namespace -in $Omit) { continue }
            $state = if ($States.ContainsKey($namespace)) { $States[$namespace] } else { $DefaultState }
            @{ namespace = $namespace; registrationState = $state }
        }
        # Neither unrelated missing providers nor unrelated unregistration may affect this template.
        @{ namespace = 'Contoso.Unrelated'; registrationState = 'NotRegistered' }
        @{ namespace = 'Contoso.Removing'; registrationState = 'Unregistering' }
        @{ namespace = 'Microsoft.Search'; registrationState = 'NotRegistered' }
    }
    function Reset-ProviderScenario {
        $providerTest.Snapshots.Clear(); $providerTest.Requests.Clear(); $providerTest.Delays.Clear()
        $providerTest.Events.Clear(); $providerTest.Violations.Clear()
        $providerTest.Reads = 0; $providerTest.ReadFailureAt = 0
        $providerTest.RequestFailureAt = 0; $providerTest.RequestThrowAt = 0
    }
    function Assert-ProviderBoundary {
        param([bool]$Condition, [string]$Message)
        if (-not $Condition) {
            # Assert outside the SUT's catches as well, so an unexpected boundary is never an expected failure.
            $providerTest.Violations.Add($Message)
            throw "Unexpected provider-test boundary: $Message"
        }
    }
    function Invoke-AzJson {
        param([string[]]$Arguments, [string]$Operation)
        Assert-ProviderBoundary (($Arguments -join ' ') -ceq "provider list --subscription $($providerTest.SubscriptionId)") 'only provider list in the selected subscription is allowed'
        $providerTest.Reads++
        $providerTest.Events.Add('read')
        if ($providerTest.Reads -eq $providerTest.ReadFailureAt) { throw 'Synthetic provider inventory read failure.' }
        Assert-ProviderBoundary ($providerTest.Snapshots.Count -gt 0) 'no extra inventory reads or retry fallback'
        return $providerTest.Snapshots.Dequeue()
    }
    function Invoke-Native {
        param([string]$Command, [string[]]$Arguments, [string]$Operation, [switch]$AllowFailure)
        Assert-ProviderBoundary ($Arguments.Count -eq 9) 'registration has exactly the scoped, quiet CLI arguments'
        $namespace = $Arguments[3]
        Assert-ProviderBoundary ($Command -ceq 'az' -and $namespace -cin $requiredProviders -and $AllowFailure.IsPresent -and
            ($Arguments -join ' ') -ceq "provider register --namespace $namespace --subscription $($providerTest.SubscriptionId) --only-show-errors --output none") 'only allowlisted registration is permitted, never unregister, auth, global changes or fallback'
        $providerTest.Requests.Add($namespace)
        $providerTest.Events.Add("register:$namespace")
        if ($providerTest.Requests.Count -eq $providerTest.RequestThrowAt) { throw 'Synthetic registration process could not start.' }
        $exitCode = if ($providerTest.Requests.Count -eq $providerTest.RequestFailureAt) { 17 } else { 0 }
        # ExitCode, not stdout parsing or ambient native-process state, determines request success.
        return @{ ExitCode = $exitCode; Output = 'Registered (synthetic non-JSON stdout, not a readiness result)' }
    }
    function Invoke-Azd { Assert-ProviderBoundary $false 'provider checks must not invoke azd' }
    function Wait-BoundedDelay {
        param([int]$Seconds)
        $providerTest.Delays.Add($Seconds)
        $providerTest.Events.Add("delay:$Seconds")
    }
    function Get-ProviderFailure {
        param([scriptblock]$Action)
        $message = ''
        try { $null = & $Action } catch { $message = $_.Exception.Message }
        Assert-Offline (-not [string]::IsNullOrWhiteSpace($message)) 'provider scenario must fail closed'
        return $message
    }
    function Assert-ProviderScenario {
        param([int]$Reads, [string[]]$Requests = @(), [int[]]$Delays = @())
        Assert-Offline ($providerTest.Violations.Count -eq 0) 'no forbidden provider boundary, command, unscoped read or fallback was attempted'
        Assert-Offline ($providerTest.Reads -eq $Reads -and $providerTest.Snapshots.Count -eq 0) 'provider inventory reads stop at the expected bounded attempt'
        Assert-Offline (($providerTest.Requests -join '|') -ceq ($Requests -join '|')) 'exact required registration requests, with no duplicate, unrelated or registered namespace'
        Assert-Offline (($providerTest.Delays -join '|') -ceq ($Delays -join '|')) 'only mocked bounded delays occur, with no wait after success or terminal failure'
    }

    foreach ($optIn in @($false, $true)) {
        Reset-ProviderScenario
        $providerTest.Snapshots.Enqueue(@(New-ProviderInventory))
        Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing:$optIn
        Assert-ProviderScenario -Reads 1
    }

    Reset-ProviderScenario
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.App' = 'Registering'; 'Microsoft.Storage' = 'NotRegistered' } -Omit 'Microsoft.ManagedIdentity'))
    $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId }
    Assert-Offline ($message -match '-RegisterProviders' -and $message.Contains($providerTest.SubscriptionId) -and
        $message.Contains('Microsoft.App') -and $message.Contains('Microsoft.Storage') -and $message.Contains('Microsoft.ManagedIdentity') -and
        $message -notmatch 'Contoso\.') 'default read-only failure names all missing providers and subscription-scoped opt-in guidance, not unrelated providers'
    Assert-ProviderScenario -Reads 1

    Reset-ProviderScenario
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -DefaultState 'NotRegistered'))
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory))
    Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing
    Assert-Offline ($requiredProviders.Count -eq 7) 'registration allowlist excludes unused Search and retains the seven required namespaces'
    Assert-ProviderScenario -Reads 2 -Requests $requiredProviders
    $expectedEvents = @('read') + @($requiredProviders | ForEach-Object { "register:$_" }) + @('read')
    Assert-Offline (($providerTest.Events -join '|') -ceq ($expectedEvents -join '|')) 'all allowlisted requests precede readiness polling; successful requests still require a fresh read'

    Reset-ProviderScenario
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'NotRegistered' } -Omit 'Microsoft.CognitiveServices'))
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'Registering' }))
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory))
    Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing -MaxAttempts 2 -DelaySeconds 2
    Assert-ProviderScenario -Reads 3 -Requests @('Microsoft.Storage', 'Microsoft.CognitiveServices') -Delays @(2)
    Assert-Offline (($providerTest.Events -join '|') -ceq 'read|register:Microsoft.Storage|register:Microsoft.CognitiveServices|read|delay:2|read') 'registered namespaces are skipped, absent namespaces requested and pending readiness polled between bounded waits'

    Reset-ProviderScenario
    $pending = @(New-ProviderInventory -States @{ 'Microsoft.App' = 'Registering' })
    $providerTest.Snapshots.Enqueue($pending); $providerTest.Snapshots.Enqueue($pending)
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory))
    Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing -MaxAttempts 2 -DelaySeconds 2
    Assert-ProviderScenario -Reads 3 -Delays @(2)

    Reset-ProviderScenario
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Resources' = 'NotRegistered'; 'Microsoft.ManagedIdentity' = 'Unregistering' }))
    $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing }
    Assert-Offline ($message -match 'being unregistered') 'a later allowlisted Unregistering provider stops all registration requests before the first write'
    Assert-ProviderScenario -Reads 1

    Reset-ProviderScenario
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'NotRegistered'; 'Microsoft.App' = 'Registering' }))
    $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.App' = 'Unregistering' }))
    $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing }
    Assert-Offline ($message -match 'started unregistering') 'unregistration beginning during polling stops deployment without reversal or further waiting'
    Assert-ProviderScenario -Reads 2 -Requests @('Microsoft.Storage')

    Reset-ProviderScenario
    $pending = @(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'Registering' })
    $providerTest.Snapshots.Enqueue($pending)
    foreach ($attempt in 1..61) { $providerTest.Snapshots.Enqueue($pending) }
    $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing }
    Assert-Offline ($message -match 'Timed out' -and $message.Contains('Microsoft.Storage') -and $message.Contains($providerTest.SubscriptionId)) 'default timeout fails with the pending namespace and selected subscription'
    Assert-ProviderScenario -Reads 62 -Delays @(1..60 | ForEach-Object { 10 })

    foreach ($maxAttempts in @(1, 3)) {
        Reset-ProviderScenario
        $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'NotRegistered' }))
        foreach ($attempt in 1..$maxAttempts) { $providerTest.Snapshots.Enqueue($pending) }
        $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing -MaxAttempts $maxAttempts -DelaySeconds 2 }
        Assert-Offline ($message -match 'Timed out') 'explicit attempt budget is enforced even after an accepted registration request'
        $expectedDelays = @(for ($attempt = 1; $attempt -lt $maxAttempts; $attempt++) { 2 })
        Assert-ProviderScenario -Reads (1 + $maxAttempts) -Requests @('Microsoft.Storage') -Delays $expectedDelays
    }

    foreach ($failure in @('exit-code', 'nonstart')) {
        foreach ($failureAt in @(1, 2)) {
            Reset-ProviderScenario
            $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Resources' = 'NotRegistered'; 'Microsoft.App' = 'NotRegistered'; 'Microsoft.Storage' = 'NotRegistered' }))
            if ($failure -ceq 'exit-code') { $providerTest.RequestFailureAt = $failureAt } else { $providerTest.RequestThrowAt = $failureAt }
            $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing }
            if ($failure -ceq 'exit-code') {
                Assert-Offline ($message -match 'exit 17' -and $message.Contains($requiredProviders[$failureAt - 1])) 'nonzero request ExitCode fails even when stdout claims Registered'
            }
            else { Assert-Offline ($message -match 'Could not request provider registration') 'a registration process that cannot start fails closed' }
            Assert-ProviderScenario -Reads 1 -Requests @($requiredProviders[0..($failureAt - 1)])
        }
    }

    foreach ($readFailureAt in @(1, 2, 3)) {
        Reset-ProviderScenario
        $providerTest.ReadFailureAt = $readFailureAt
        $expectedRequests = @(); $expectedDelays = @()
        if ($readFailureAt -gt 1) {
            $providerTest.Snapshots.Enqueue(@(New-ProviderInventory -States @{ 'Microsoft.Storage' = 'NotRegistered' }))
            $expectedRequests = @('Microsoft.Storage')
        }
        if ($readFailureAt -gt 2) { $providerTest.Snapshots.Enqueue($pending); $expectedDelays = @(2) }
        $message = Get-ProviderFailure { Assert-ProvidersRegistered -SubscriptionId $providerTest.SubscriptionId -RegisterMissing -MaxAttempts 3 -DelaySeconds 2 }
        Assert-Offline ($message -match 'Synthetic provider inventory read failure') 'initial or polling inventory failure stops immediately, without a retry or fallback'
        Assert-ProviderScenario -Reads $readFailureAt -Requests $expectedRequests -Delays $expectedDelays
    }
}

# Firewall inspection is tested against synthetic Azure CLI output only.
$script:mockStorage = @{ publicNetworkAccess = 'Enabled'; allowBlobPublicAccess = $false; allowSharedKeyAccess = $false; networkRuleSet = @{ defaultAction = 'Deny'; ipRules = @() } }
function Invoke-AzJson {
    param([string[]]$Arguments, [string]$Operation)
    Assert-Offline (($Arguments[0..2] -join ' ') -ceq 'storage account show') 'firewall mock is read-only'
    return $script:mockStorage
}
$firewallValues = @{ AZURE_STORAGE_RESOURCE_ID = 'fake-storage-id'; AZURE_SUBSCRIPTION_ID = 'fake-subscription'; ALLOWED_FRONTEND_IP_CIDR = '203.0.113.19/31'; STORAGE_NETWORK_ACCESS = 'restricted' }
$script:mockStorage.networkRuleSet.ipRules = @(@{ action = 'Allow'; ipAddressOrRange = '203.0.113.18' }, @{ action = 'Allow'; ipAddressOrRange = '203.0.113.19' })
Assert-StorageFirewall $firewallValues
Assert-Offline $true 'two individual Storage host rules cover a normalized /31'
$script:mockStorage.networkRuleSet.ipRules = @(@{ action = 'Allow'; ipAddressOrRange = '203.0.113.18' })
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } '/31 requires both hosts, not only its network address'
$script:mockStorage.networkRuleSet.ipRules = @(@{ action = 'Allow'; ipAddressOrRange = '203.0.113.19' })
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } '/31 requires both hosts, not only its broadcast address'
$script:mockStorage.networkRuleSet.ipRules = @(@{ action = 'Allow'; ipAddressOrRange = '203.0.113.0/24' })
Assert-StorageFirewall $firewallValues
Assert-Offline $true 'a broader allowed rule also covers /31'
$firewallValues.ALLOWED_FRONTEND_IP_CIDR = '203.0.113.19/32'
$script:mockStorage.networkRuleSet.ipRules = @(@{ action = 'Allow'; ipAddressOrRange = '203.0.113.19' })
Assert-StorageFirewall $firewallValues
Assert-Offline $true 'single-host rule covers /32'
$script:mockStorage.networkRuleSet.ipRules[0].action = 'Deny'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'denied host rule is not coverage'
$firewallValues.ALLOWED_FRONTEND_IP_CIDR = '203.0.113.0/24'
$script:mockStorage.networkRuleSet.ipRules[0].action = 'Allow'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'one host never covers a /24'
$script:mockStorage.publicNetworkAccess = 'Disabled'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'disabled public access is not repaired automatically'
$script:mockStorage.publicNetworkAccess = 'Enabled'
$firewallValues.STORAGE_NETWORK_ACCESS = 'identity'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'identity mode rejects unapplied firewall changes'
$script:mockStorage.networkRuleSet.defaultAction = 'Allow'
$script:mockStorage.networkRuleSet.ipRules = @()
$null = $firewallValues.Remove('ALLOWED_FRONTEND_IP_CIDR')
Assert-StorageFirewall $firewallValues
Assert-Offline $true 'identity mode permits network connectivity without operator IP rules'
foreach ($flag in @('allowBlobPublicAccess', 'allowSharedKeyAccess')) {
    foreach ($unsafeValue in @($true, $null, 'false')) {
        $script:mockStorage[$flag] = $unsafeValue
        Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'anonymous access, shared keys and ambiguous flags fail closed'
    }
    $script:mockStorage[$flag] = $false
}
$firewallValues.STORAGE_NETWORK_ACCESS = 'restricted'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'restricted mode rejects network Allow'
$null = $firewallValues.Remove('STORAGE_NETWORK_ACCESS')
Assert-StorageFirewall $firewallValues
Assert-Offline $true 'omitted storage mode matches the identity template default'
$firewallValues.STORAGE_NETWORK_ACCESS = 'invalid'
Assert-OfflineThrows { Assert-StorageFirewall $firewallValues } 'unknown storage modes are rejected'

$imageValues = @{ AZURE_ENV_NAME = 'test'; AZURE_RESOURCE_GROUP = 'test'; AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000000' }
$resourcePrefix = '/subscriptions/' + $imageValues.AZURE_SUBSCRIPTION_ID + '/resourceGroups/test/providers/'
$templateToken = 'abc123def4567'
$registryHost = "acr$templateToken.azurecr.io"
$registry = @{ name = "acr$templateToken"; id = $resourcePrefix + "Microsoft.ContainerRegistry/registries/acr$templateToken"; loginServer = $registryHost; tags = $group.tags.Clone() }
function New-FakeContainerApp {
    param([string]$Service, [string]$Image, [int]$Port)
    $name = "ca-$Service-$templateToken"
    $tags = $group.tags.Clone(); $tags['azd-service-name'] = $Service
    return @{ name = $name; id = $resourcePrefix + "Microsoft.App/containerApps/$name"; tags = $tags
        properties = @{ latestRevisionName = "$name--ready"; latestReadyRevisionName = "$name--ready"
            configuration = @{ activeRevisionsMode = 'Single'; ingress = @{ targetPort = $Port } }
            template = @{ containers = @(@{ name = $Service; image = $Image }) } } }
}
$backend = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 8000
$frontend = New-FakeContainerApp 'frontend' "$registryHost/frontend:deployed" 8080
$recovered = Resolve-ProvisionImageSettings $imageValues @($backend, $frontend) @($registry)
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend:deployed" -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq "$registryHost/frontend:deployed") 'missing local image values recovered from both live apps'
$imageValues.SERVICE_BACKEND_IMAGE_NAME = "$registryHost/backend:packaged-not-deployed"
$imageValues.SERVICE_FRONTEND_IMAGE_NAME = 'untrusted.example/frontend:old'
$recovered = Resolve-ProvisionImageSettings $imageValues @($backend, $frontend) @($registry)
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend:deployed" -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq "$registryHost/frontend:deployed") 'live images win even when stale retained values are nonempty'
$bootstrap = New-FakeContainerApp 'backend' 'mcr.microsoft.com/k8se/quickstart:latest' 80
$recovered = Resolve-ProvisionImageSettings $imageValues @($bootstrap) @($registry)
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq '' -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq '') 'bootstrap remains empty state so Bicep retains port 80; absent frontend bootstraps'
$recovered = Resolve-ProvisionImageSettings $imageValues
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq '' -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq '') 'new resources do not reuse stale packaged image values'
$digest = 'a' * 64
$digestApp = New-FakeContainerApp 'backend' "$registryHost/backend@sha256:$digest" 8000
$recovered = Resolve-ProvisionImageSettings $imageValues @($digestApp) @($registry)
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend@sha256:$digest") 'digest-pinned live image preserved'
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($backend) @() } 'missing owned registry fails closed'
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($backend) @($registry, $registry) } 'ambiguous registry fails closed'
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($backend, $backend) @($registry) } 'duplicate service fails closed'
foreach ($badImage in @('', 'foreign.azurecr.io/backend:latest', 'mcr.microsoft.com/azuredocs/containerapps-helloworld:latest',
    'mcr.microsoft.com/k8se/quickstart:other', 'https://example.com/backend:latest', "$registryHost/backend", "$registryHost/backend:tag?secret=value")) {
    $bad = New-FakeContainerApp 'backend' $badImage 8000
    Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'unresolved/foreign/non-placeholder image fails closed'
}
$bad = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 80
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'real image cannot accidentally use bootstrap port'
$bad = New-FakeContainerApp 'frontend' 'mcr.microsoft.com/k8se/quickstart:latest' 8080
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'bootstrap image cannot accidentally use application port'
$bad = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 8000
$bad.tags.Remove('pdf-rag-template')
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'missing template marker fails closed'
$bad.tags['pdf-rag-template'] = 'true'; $bad.tags['azd-env-name'] = 'other'
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'foreign environment fails closed'
$bad = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 8000
$bad.name = 'unrelated-name'
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'unexpected deterministic name fails closed'
$bad = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 8000
$bad.id = $bad.id.Replace('/resourceGroups/test/', '/resourceGroups/other/')
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'foreign resource ID fails closed'
$bad = New-FakeContainerApp 'backend' "$registryHost/backend:deployed" 8000
$bad.properties.template.containers += @{ name = 'sidecar'; image = "$registryHost/sidecar:latest" }
Assert-OfflineThrows { Resolve-ProvisionImageSettings $imageValues @($bad) @($registry) } 'unknown sidecar is not silently discarded'

foreach ($app in @($backend, $frontend)) {
    $app.properties.configuration.ingress.external = $app.tags['azd-service-name'] -ceq 'frontend'
    $app.properties.configuration.ingress.fqdn = "$($app.name).example.azurecontainerapps.io"
}
$targets = Resolve-AppTargets $imageValues @($backend, $frontend) @($registry)
$savedTargets = $imageValues.Clone()
foreach ($key in $targets.Keys) { $savedTargets[$key] = $targets[$key] }
Assert-AppDeploymentTargets $savedTargets $targets
Assert-Offline $true 'consistent application names and URL are accepted'
$frontend.properties.configuration.ingress.fqdn = 'https://foreign.example/path'
Assert-OfflineThrows { Resolve-AppTargets $imageValues @($backend, $frontend) @($registry) } 'invalid frontend FQDN fails closed'
$frontend.properties.configuration.ingress.fqdn = "$($frontend.name).example.azurecontainerapps.io"
$backend.properties.configuration.ingress.external = $true
Assert-OfflineThrows { Resolve-AppTargets $imageValues @($backend, $frontend) @($registry) } 'public backend is not accepted'
$backend.properties.configuration.ingress.external = $false
Assert-OfflineThrows { Resolve-AppTargets $imageValues @($backend) @($registry) } 'application-only deployment requires both real services'
& {
    $script:appDeployValues = $savedTargets.Clone()
    $script:appDeployValues.AZURE_LOCATION = 'eastus'
    $script:appDeployCount = 0
    $script:appDeployFails = $false
    $script:appDeployService = 'backend'
    $script:appSecretReads = 0
    $authFixture = 'fixture-user:$2b$12$' + ('a' * 53)
    function Get-FrontendBasicAuthSecret { param($Values) $script:appSecretReads++; return $authFixture }
    function Get-AzdValues { param($EnvironmentName) return $script:appDeployValues.Clone() }
    function Get-LiveAppInventory { param($Values) return @{ ContainerApps = @($backend, $frontend); Registries = @($registry) } }
    function Set-AzdValue {
        param($EnvironmentName, $Name, $Value)
        Assert-Offline ($EnvironmentName -ceq 'test') 'image synchronization binds the explicit environment'
        Assert-Offline ($Name -cin @('SERVICE_BACKEND_IMAGE_NAME', 'SERVICE_FRONTEND_IMAGE_NAME')) 'only current application images are synchronized'
        $script:appDeployValues[$Name] = $Value
    }
    function Invoke-Azd {
        param($Arguments, $Operation)
        $serviceArgument = if ($script:appDeployService -ceq 'all') { '--all' } else { $script:appDeployService }
        Assert-Offline (($Arguments -join '|') -ceq "deploy|$serviceArgument|--environment|test|--no-prompt") 'application helper publishes only the requested services'
        if ($script:appDeployService -ceq 'backend') {
            Assert-Offline ($script:appSecretReads -eq 0) 'backend-only deployment never reads authentication secrets'
        }
        else { Assert-Offline ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $authFixture) 'frontend deployment receives the hash only in process memory' }
        $script:appDeployCount++
        $backend.properties.template.containers[0].image = "$registryHost/backend:published"
        if ($script:appDeployFails) { throw 'Synthetic deployment failure.' }
    }
    Invoke-AppDeploy -EnvironmentName test -Service backend
    Assert-Offline ($script:appDeployCount -eq 1 -and $script:appDeployValues.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend:published") 'successful publish synchronizes the live image'
    $script:appDeployFails = $true
    Assert-OfflineThrows { Invoke-AppDeploy -EnvironmentName test -Service backend } 'publisher failures propagate'
    Assert-Offline ($script:appDeployValues.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend:published") 'failed deployment also preserves the live image'
    $script:appDeployFails = $false
    foreach ($service in @('frontend', 'all')) {
        $script:appDeployService = $service
        $previousSecret = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
        Invoke-AppDeploy -EnvironmentName test -Service $service
        Assert-Offline ([string][Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process') -ceq [string]$previousSecret) 'frontend/all deployment restores caller-owned credential state'
    }
    Assert-Offline ($script:appSecretReads -eq 2) 'only frontend/all deployments recover the retained secret'
    $script:appDeployValues.FRONTEND_APP_NAME = 'foreign-app'
    $deployCount = $script:appDeployCount
    Assert-OfflineThrows { Invoke-AppDeploy -EnvironmentName test -Service backend } 'inconsistent saved deployment target fails before publishing'
    Assert-Offline ($script:appDeployCount -eq $deployCount) 'mismatched target never reaches the publisher'
    $backend.properties.template.containers[0].image = "$registryHost/backend:deployed"
}
# Standalone health-contract regressions replace the former Language-only fixtures.
& (Join-Path $PSScriptRoot 'shopping-health.tests.ps1')
& {
    $previous = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
    $fixture = 'test-user:$2b$12$' + ('a' * 53)
    $authValues = $savedTargets.Clone()
    $authValues.AZURE_LOCATION = 'japaneast'
    function Invoke-AzJson {
        param($Arguments, $Operation)
        Assert-Offline (($Arguments[0..3] -join '|') -ceq 'containerapp|secret|list|--show-values') 'authentication reads only the existing ACA Secret'
        Assert-Offline ($Arguments -contains $savedTargets.FRONTEND_APP_NAME) 'authentication secret read binds the selected frontend'
        return @(@{ name = 'frontend-basic-auth'; value = $fixture })
    }
    try {
        [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $null, 'Process')
        Invoke-WithFrontendBasicAuth $authValues {
            Assert-Offline ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $fixture) 'redeploy temporarily restores the existing hash'
        }
        Assert-Offline ([string]::IsNullOrEmpty($env:FRONTEND_BASIC_AUTH_SECRET)) 'redeploy clears the recovered hash afterwards'
        Assert-OfflineThrows { Invoke-WithFrontendBasicAuth $authValues { throw 'mock deploy failure' } } 'deployment failure is preserved'
        Assert-Offline ([string]::IsNullOrEmpty($env:FRONTEND_BASIC_AUTH_SECRET)) 'failure also clears the recovered hash'
        $env:FRONTEND_BASIC_AUTH_SECRET = $fixture
        Invoke-WithFrontendBasicAuth $authValues { Assert-Offline ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $fixture) 'explicit credential rotation uses the supplied hash' }
        Assert-Offline ($env:FRONTEND_BASIC_AUTH_SECRET -ceq $fixture) 'caller-owned process state is restored'
        foreach ($invalid in @('', 'user:plaintext', ($fixture + "`r"), ($fixture + "`n"), $fixture.Replace('$12$', '$04$'))) {
            Assert-OfflineThrows { Assert-FrontendBasicAuthSecret $invalid } 'invalid credentials cannot reach deployment'
        }
        function Invoke-AzJson { return @() }
        [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $null, 'Process')
        Assert-OfflineThrows { Get-FrontendBasicAuthSecret $authValues } 'missing retained secret fails closed'
    }
    finally { [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $previous, 'Process') }
}
& {
    $previousEntra = [Environment]::GetEnvironmentVariable('ENTRA_CLIENT_SECRET', 'Process')
    $previousBasic = [Environment]::GetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', 'Process')
    $entraFixture = 'synthetic-entra-provider-value'
    $basicFixture = 'test-user:$2b$12$' + ('a' * 53)
    $entraValues = $savedTargets.Clone()
    $entraValues.AZURE_LOCATION = 'japaneast'
    $entraValues.FRONTEND_AUTH_MODE = 'entra'
    $entraValues.ENTRA_CLIENT_ID = 'c0000000-0000-0000-0000-000000000001'
    $entraValues.ENTRA_TENANT_ID = 't0000000-0000-0000-0000-000000000001'
    $script:entraSecretReads = 0
    function Invoke-AzJson {
        param($Arguments, $Operation)
        Assert-Offline (($Arguments[0..3] -join '|') -ceq 'containerapp|secret|list|--show-values' -and
            $Arguments -contains $savedTargets.FRONTEND_APP_NAME) 'Entra mode reads only the selected frontend ACA Secrets'
        $script:entraSecretReads++
        return @(@{ name = 'frontend-basic-auth'; value = $basicFixture }, @{ name = 'microsoft-provider-authentication-secret'; value = $entraFixture })
    }
    function Invoke-WithFrontendBasicAuth { throw 'Entra mode must not use the Basic credential wrapper.' }
    try {
        [Environment]::SetEnvironmentVariable('ENTRA_CLIENT_SECRET', $null, 'Process')
        $env:FRONTEND_BASIC_AUTH_SECRET = $basicFixture
        Invoke-WithFrontendAuth $entraValues {
            Assert-Offline ($env:ENTRA_CLIENT_SECRET -ceq $entraFixture) 'Entra redeploy temporarily restores the existing provider secret'
            Assert-Offline ([string]::IsNullOrEmpty($env:FRONTEND_BASIC_AUTH_SECRET)) 'Entra redeploy never passes the Basic hash to Bicep'
        }
        Assert-Offline ([string]::IsNullOrEmpty($env:ENTRA_CLIENT_SECRET) -and $env:FRONTEND_BASIC_AUTH_SECRET -ceq $basicFixture) 'Entra wrapper restores caller-owned process state'
        Assert-OfflineThrows { Invoke-WithFrontendAuth $entraValues { throw 'mock deploy failure' } } 'Entra deployment failure is preserved'
        Assert-Offline ([string]::IsNullOrEmpty($env:ENTRA_CLIENT_SECRET)) 'failure also clears the recovered provider secret'
        $env:ENTRA_CLIENT_SECRET = 'explicit-rotation-value'
        $reads = $script:entraSecretReads
        Invoke-WithFrontendAuth $entraValues { Assert-Offline ($env:ENTRA_CLIENT_SECRET -ceq 'explicit-rotation-value') 'explicit provider secret rotation is honored' }
        Assert-Offline ($script:entraSecretReads -eq $reads -and $env:ENTRA_CLIENT_SECRET -ceq 'explicit-rotation-value') 'explicit secret avoids Azure reads and is restored'
        [Environment]::SetEnvironmentVariable('ENTRA_CLIENT_SECRET', $null, 'Process')
        foreach ($name in @('ENTRA_CLIENT_ID', 'ENTRA_TENANT_ID')) {
            $missing = $entraValues.Clone(); $missing.Remove($name)
            Assert-OfflineThrows { Invoke-WithFrontendAuth $missing { throw 'must not run' } } "Entra mode requires $name before deployment"
        }
        $invalid = $entraValues.Clone(); $invalid.FRONTEND_AUTH_MODE = 'saml'
        Assert-OfflineThrows { Invoke-WithFrontendAuth $invalid { throw 'must not run' } } 'unknown frontend auth modes fail closed'
        function Invoke-AzJson { return @(@{ name = 'frontend-basic-auth'; value = $basicFixture }) }
        Assert-OfflineThrows { Get-FrontendEntraClientSecret $entraValues } 'missing provider secret fails closed'
        Assert-Offline ((Get-FrontendAuthMode @{}) -ceq 'basic') 'unset frontend auth mode keeps Basic'
        # The credential resolver is mode-aware: Entra never needs or accepts a Basic login.
        Assert-Offline ($null -eq (Resolve-DeploymentFrontendBasicAuth -Values @{ FRONTEND_AUTH_MODE = 'entra'; DIAGNOSTICS_ENABLED = 'false' })) 'Entra resolution returns no Basic secret'
        Assert-OfflineThrows { Resolve-DeploymentFrontendBasicAuth -Values @{ FRONTEND_AUTH_MODE = 'entra' } -Secret $basicFixture } 'Entra mode rejects supplied Basic credentials'
        Assert-OfflineThrows { Resolve-DeploymentFrontendBasicAuth -Values @{ FRONTEND_AUTH_MODE = 'entra'; DIAGNOSTICS_ENABLED = 'true' } } 'Entra mode rejects diagnostics Basic authentication'

        # Real app-registration helpers with only the az/azd boundaries mocked.
        $tenant = '96000000-0000-0000-0000-000000000001'
        $newClient = 'c1000000-0000-0000-0000-000000000001'
        $script:entraNative = [Collections.Generic.List[string]]::new()
        $script:entraWrites = [Collections.Generic.List[string]]::new()
        $script:entraSpExists = $false
        $script:entraListResult = @()
        function Set-AzdValue { param($EnvironmentName, $Name, $Value) Assert-Offline ($EnvironmentName -ceq 'env-entra' -and $Name -cin @('ENTRA_CLIENT_ID', 'ENTRA_TENANT_ID')) 'only Entra IDs are saved'; $script:entraWrites.Add("$Name=$Value") }
        function Write-Host { param([object[]]$Object) }
        function Write-Warning { param([string]$Message) }
        function Invoke-AzJson {
            param($Arguments, $Operation)
            switch -CaseSensitive ($Arguments -join '|') {
                'ad|app|create|--display-name|env-entra-frontend-auth|--sign-in-audience|AzureADMyOrg|--enable-id-token-issuance|true|--query|{appId:appId}' { return @{ appId = $newClient } }
                "ad|app|list|--app-id|$($entraValues.ENTRA_CLIENT_ID)|--query|[].{appId:appId,displayName:displayName}" { return @($script:entraListResult) }
                default {
                    Assert-Offline (($Arguments[0..3] -join '|') -ceq 'containerapp|secret|list|--show-values') 'only scoped app-registration and existing-secret reads occur'
                    return @(@{ name = 'microsoft-provider-authentication-secret'; value = $entraFixture })
                }
            }
        }
        function Invoke-Native {
            param($Command, $Arguments, $Operation, [switch]$AllowFailure)
            Assert-Offline ($Command -ceq 'az') 'Entra helpers call only Azure CLI'
            $joined = $Arguments -join '|'
            $script:entraNative.Add($joined)
            if ($joined -like 'ad|sp|show|*') { Assert-Offline $AllowFailure.IsPresent 'service-principal probe tolerates absence'; return @{ ExitCode = $(if ($script:entraSpExists) { 0 } else { 3 }); Output = $(if ($script:entraSpExists) { 'sp-object-id' } else { '' }) } }
            if ($joined -like 'ad|app|credential|reset|*') {
                Assert-Offline ($script:entraWrites -contains "ENTRA_CLIENT_ID=$($Arguments[5])") 'the app ID is saved before any secret is created'
                return @{ ExitCode = 0; Output = "new-secret-value`n" }
            }
            return @{ ExitCode = 0; Output = '' }
        }
        $entraValues = $savedTargets.Clone()
        $entraValues.AZURE_LOCATION = 'japaneast'; $entraValues.AZURE_TENANT_ID = $tenant
        $entraValues.Remove('FRONTEND_APP_NAME')
        $secret = Initialize-FrontendEntraApplication -EnvironmentName 'env-entra' -Values $entraValues
        Assert-Offline ($secret -ceq 'new-secret-value' -and $entraValues.ENTRA_CLIENT_ID -ceq $newClient -and $entraValues.ENTRA_TENANT_ID -ceq $tenant) 'a new environment gets its own registration and a process-only secret'
        Assert-Offline (($script:entraWrites -join ';') -ceq "ENTRA_CLIENT_ID=$newClient;ENTRA_TENANT_ID=$tenant") 'IDs are saved; the secret never is'
        Assert-Offline ($script:entraNative -contains "ad|app|update|--id|$newClient|--identifier-uris|api://$newClient|--only-show-errors" -and
            $script:entraNative -contains "ad|sp|create|--id|$newClient|--output|none|--only-show-errors") 'identifier URI and enterprise application are configured'
        $reset = @($script:entraNative | Where-Object { $_ -like 'ad|app|credential|reset|*' })
        Assert-Offline ($reset.Count -eq 1 -and $reset[0] -like "ad|app|credential|reset|--id|$newClient|--append|--display-name|container-apps-auth|--end-date|*|--query|password|--output|tsv|--only-show-errors") 'one appended, named secret is created'
        $end = [DateTime]::Parse($reset[0].Split('|')[10], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        Assert-Offline ([Math]::Abs(($end - [DateTime]::UtcNow.AddMonths(6)).TotalHours) -lt 1) 'the secret expires after six months'

        # Retry: reuse the saved registration and the running app's secret; never mint another.
        $script:entraNative.Clear(); $script:entraWrites.Clear(); $script:entraSpExists = $true
        $entraValues.FRONTEND_APP_NAME = $savedTargets.FRONTEND_APP_NAME
        $script:entraListResult = @(@{ appId = $newClient; displayName = 'env-entra-frontend-auth' })
        Assert-Offline ((Initialize-FrontendEntraApplication -EnvironmentName 'env-entra' -Values $entraValues) -ceq $entraFixture) 'retries reuse the existing provider secret'
        Assert-Offline (@($script:entraNative | Where-Object { $_ -like 'ad|app|credential|*' -or $_ -like 'ad|sp|create|*' }).Count -eq 0 -and ($script:entraWrites -join ';') -ceq "ENTRA_TENANT_ID=$tenant") 'no new registration, principal or secret on retry'

        $script:entraListResult = @(@{ appId = $newClient; displayName = 'someone-else' })
        Assert-OfflineThrows { Initialize-FrontendEntraApplication -EnvironmentName 'env-entra' -Values $entraValues } 'a foreign app registration is never reused or changed'
        $script:entraNative.Clear()
        $script:entraListResult = @()
        $entraValues.Remove('FRONTEND_APP_NAME')
        $null = Initialize-FrontendEntraApplication -EnvironmentName 'env-entra' -Values $entraValues
        Assert-Offline (@($script:entraNative | Where-Object { $_ -like 'ad|app|credential|reset|*' }).Count -eq 1) 'a deleted saved registration is recreated with a new secret'

        $script:entraNative.Clear()
        $entraValues.FRONTEND_URL = 'https://ca-frontend-x.region.azurecontainerapps.io'
        Set-FrontendEntraRedirectUri -Values $entraValues
        Assert-Offline (($script:entraNative -join ';') -ceq "ad|app|update|--id|$newClient|--web-redirect-uris|https://ca-frontend-x.region.azurecontainerapps.io/.auth/login/aad/callback|--enable-id-token-issuance|true|--only-show-errors") 'the exact Container Apps callback is registered with ID-token sign-in'
        $entraValues.FRONTEND_URL = 'https://evil.example.com'
        Assert-OfflineThrows { Set-FrontendEntraRedirectUri -Values $entraValues } 'callbacks are only registered for Container Apps hosts'
    }
    finally {
        [Environment]::SetEnvironmentVariable('ENTRA_CLIENT_SECRET', $previousEntra, 'Process')
        [Environment]::SetEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', $previousBasic, 'Process')
    }
}
foreach ($key in @('BACKEND_APP_NAME', 'FRONTEND_APP_NAME', 'FRONTEND_URL')) {
    $mismatch = $savedTargets.Clone(); $mismatch[$key] = 'wrong'
    Assert-OfflineThrows { Assert-AppDeploymentTargets $mismatch $targets } 'mismatched target cannot publish'
}

# Exercise the read-only wrapper with synthetic inventory/show results, not deploy.ps1.
$script:mockApps = @($backend, $frontend)
$script:mockResources = @(
    @{ name = $backend.name; id = $backend.id; type = 'Microsoft.App/containerApps' },
    @{ name = $frontend.name; id = $frontend.id; type = 'Microsoft.App/containerApps' },
    @{ name = $registry.name; id = $registry.id; type = 'Microsoft.ContainerRegistry/registries'; tags = $registry.tags })
$script:mockRevision = @{ name = $backend.properties.latestReadyRevisionName; properties = @{ template = $backend.properties.template } }
$script:mockReads = [Collections.Generic.List[string]]::new()
function Invoke-AzJson {
    param([string[]]$Arguments, [string]$Operation)
    $verb = $Arguments[0..1] -join ' '
    $script:mockReads.Add($Arguments -join ' ')
    if ($verb -ceq 'resource list') { return $script:mockResources }
    if ($verb -ceq 'containerapp show') {
        $id = $Arguments[[array]::IndexOf($Arguments, '--ids') + 1]
        return @($script:mockApps | Where-Object { $_.id -ceq $id })[0]
    }
    if ($verb -ceq 'containerapp revision' -and $Arguments[2] -ceq 'show') { return $script:mockRevision }
    if ($verb -ceq 'acr show') {
        Assert-Offline (($Arguments -join '|') -ceq "acr|show|--name|$($registry.name)|--resource-group|$($imageValues.AZURE_RESOURCE_GROUP)|--subscription|$($imageValues.AZURE_SUBSCRIPTION_ID)") 'ACR lookup uses nonempty name/group/subscription arguments, never unsupported --ids or a shell-escaped query'
        return $registry
    }
    throw 'Unexpected/non-read CLI operation in image recovery.'
}
$recovered = Get-LiveProvisionImageSettings $imageValues
Assert-Offline ($recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq "$registryHost/frontend:deployed" -and $script:mockReads.Count -eq 4) 'read-only inventory discovers both services and the owned ACR'
$script:mockResources = @($script:mockResources | Where-Object { $_.type -eq 'Microsoft.ContainerRegistry/registries' })
$recovered = Get-LiveProvisionImageSettings $imageValues
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq '' -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq '') 'an existing owned ACR without apps permits bootstrap, without retained ACR settings'
$script:mockResources = @(
    @{ name = $backend.name; id = $backend.id; type = 'Microsoft.App/containerApps' },
    @{ name = $frontend.name; id = $frontend.id; type = 'Microsoft.App/containerApps' })
Assert-OfflineThrows { Get-LiveProvisionImageSettings $imageValues } 'existing live apps without their owned registry still fail closed'
$script:mockResources += @{ name = $registry.name; id = $registry.id; type = 'Microsoft.ContainerRegistry/registries'; tags = $registry.tags }
foreach ($required in @('AZURE_ENV_NAME', 'AZURE_RESOURCE_GROUP', 'AZURE_SUBSCRIPTION_ID')) {
    $emptyValues = $imageValues.Clone(); $emptyValues[$required] = ''
    $readsBefore = $script:mockReads.Count
    Assert-OfflineThrows { Get-LiveProvisionImageSettings $emptyValues } 'empty rerun target settings fail before any CLI call'
    Assert-Offline ($script:mockReads.Count -eq $readsBefore) 'no empty target parameter reaches Azure CLI'
}
$backend.properties.latestRevisionName = "$($backend.name)--failed"
$backend.properties.template = @{ containers = @(@{ name = 'backend'; image = "$registryHost/backend:failed" }) }
$recovered = Get-LiveProvisionImageSettings $imageValues
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq "$registryHost/backend:deployed" -and @($script:mockReads | Where-Object { $_ -like 'containerapp revision show *' }).Count -eq 1) 'failed newer revision never replaces currently ready image for provision'
$backend.properties.configuration.activeRevisionsMode = 'Multiple'
Assert-OfflineThrows { Get-LiveProvisionImageSettings $imageValues } 'ambiguous multiple-revision traffic fails closed'
$backend.properties.configuration.activeRevisionsMode = 'Single'
$backend.properties.latestReadyRevisionName = ''
Assert-OfflineThrows { Get-LiveProvisionImageSettings $imageValues } 'existing app without ready revision fails closed'
$script:mockResources = @()
$recovered = Get-LiveProvisionImageSettings $imageValues
Assert-Offline ($recovered.SERVICE_BACKEND_IMAGE_NAME -ceq '' -and $recovered.SERVICE_FRONTEND_IMAGE_NAME -ceq '') 'empty existing approved group permits first bootstrap'

# Check the real JSON boundary with a fake native process, including empty resource lists.
function Invoke-Native {
    param([string]$Command, [string[]]$Arguments, [string]$Operation)
    Assert-Offline ($Command -ceq 'az' -and ($Arguments -join ' ') -ceq 'resource list --only-show-errors --output json') 'JSON adapter fake native call is an inventory read only'
    return @{ ExitCode = 0; Output = $script:mockAzOutput }
}
foreach ($fixture in @(@{ Json = '[]'; Count = 0 }, @{ Json = '[{"name":"one"}]'; Count = 1 },
    @{ Json = '[{"name":"one"},{"name":"two"}]'; Count = 2 })) {
    $script:mockAzOutput = $fixture.Json
    $inventory = @(& $realAzJson -Arguments @('resource', 'list'))
    Assert-Offline ($inventory.Count -eq $fixture.Count) 'real Azure JSON parser preserves inventory cardinality without null records'
}
foreach ($invalid in @('null', 'invalid', 'true', '"scalar"')) {
    $script:mockAzOutput = $invalid
    Assert-OfflineThrows { & $realAzJson -Arguments @('resource', 'list') } 'invalid Azure inventory response rejected'
}
function Invoke-Native { throw 'Offline tests must never invoke an external process.' }

# Stable PDF keys are absolute-root based; no filesystem or Storage operation is used.
$pdfPath = Join-Path $script:RepositoryRoot 'sample-data/nested/Benefits [2026].PDF'
Assert-Offline ((Get-RelativePdfKey $pdfPath) -ceq 'nested/Benefits [2026].PDF') 'nested PDF key retains case/spaces with forward slashes'
$beforeKey = Get-RelativePdfKey $pdfPath
Push-Location $PSScriptRoot
try { Assert-Offline ((Get-RelativePdfKey $pdfPath) -ceq $beforeKey) 'repeat key is independent of caller working directory' }
finally { Pop-Location }
foreach ($badPath in @((Join-Path $script:RepositoryRoot 'outside.pdf'), (Join-Path $script:RepositoryRoot 'sample-data2/escape.pdf'),
    (Join-Path $script:RepositoryRoot 'sample-data/not-a-pdf.txt'), (Join-Path $script:RepositoryRoot "sample-data/bad`nname.pdf"))) {
    Assert-OfflineThrows { Get-RelativePdfKey $badPath } 'unsafe/non-PDF relative key rejected'
}
$sha = Get-Sha256Text 'PDF fixture'
$governanceCategory, $hrLaborCategory, $systemsCategory = Get-PdfCategoryIds
$encodedGovernance = [Uri]::EscapeDataString($governanceCategory)
$assignments = New-PdfCategoryAssignments -PdfKeys @('a.pdf', 'nested/b.pdf') -CategoryMap @{ 'nested/b.pdf' = $hrLaborCategory }
Assert-Offline ($assignments['a.pdf'] -ceq $governanceCategory -and $assignments['nested/b.pdf'] -ceq $hrLaborCategory) 'manifest categories and first-category default share the backend catalog'
foreach ($category in @(Get-PdfCategoryIds)) {
    $categoryPlan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Category $category
    Assert-Offline ($categoryPlan.Metadata.category -cmatch '^[\x20-\x7e]+$' -and [Uri]::UnescapeDataString($categoryPlan.Metadata.category) -ceq $category) 'category metadata is ASCII transport encoding of the unchanged display name'
}
foreach ($invalidMap in @(@{ 'missing.pdf' = 'common' }, @{ 'a.pdf' = 'COMMON' }, @{ 'a.pdf' = "common' or true" }, @{ 'a.pdf' = 1 }, @{ 'A.pdf' = 'common' })) {
    Assert-OfflineThrows { New-PdfCategoryAssignments -PdfKeys @('a.pdf') -CategoryMap $invalidMap } 'unknown paths, casing and category injection rejected before Azure access'
}
Assert-OfflineThrows { New-PdfCategoryAssignments -PdfKeys @('a.pdf') -CategoryMap $null } 'null category map is not silently treated as the default'
$plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test'
Assert-Offline (-not $plan.Skip -and ($plan.Preconditions -join ' ') -ceq '--if-none-match *' -and
    $plan.Metadata.sha256 -ceq $sha -and $plan.Metadata.rag_environment -ceq 'test' -and
    $plan.Metadata.rag_uploader -ceq $script:BlobUploaderValue) 'new upload includes SHA256/environment ownership and create-only guard'
$blob = @{ metadata = @{ sha256 = $sha; rag_environment = 'test'; rag_uploader = $script:BlobUploaderValue; custom = 'retained'; category = $encodedGovernance }; properties = @{ etag = '"etag"' } }
$plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob
Assert-Offline $plan.Skip 'repeat upload with matching hash skips without rewriting metadata'
$plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob -Category $systemsCategory
Assert-Offline (-not $plan.Skip -and [Uri]::UnescapeDataString($plan.Metadata.category) -ceq $systemsCategory -and $plan.Metadata.custom -ceq 'retained' -and ($plan.Preconditions -join ' ') -ceq '--if-match "etag"') 'category-only changes are uploaded with concurrency and metadata protection'
$blob.metadata.Remove('category')
$plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob
Assert-Offline (-not $plan.Skip -and $plan.Metadata.category -ceq $encodedGovernance) 'legacy matching-hash PDFs receive category metadata on re-upload'
foreach ($legacyCategory in @('common', 'governance')) {
    $blob.metadata.category = $legacyCategory
    $plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob
    Assert-Offline (-not $plan.Skip -and $plan.Metadata.category -ceq $encodedGovernance -and ($plan.Preconditions -join ' ') -ceq '--if-match "etag"') 'legacy category IDs migrate under the same ownership and ETag guards'
}
$blob.metadata.category = $encodedGovernance
Assert-OfflineThrows { New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Category 'unknown' } 'unknown category cannot be uploaded'
$newSha = Get-Sha256Text 'changed PDF fixture'
$plan = New-PdfUploadPlan -Sha256 $newSha -EnvironmentName 'test' -Exists -Blob $blob
Assert-Offline (-not $plan.Skip -and ($plan.Preconditions -join ' ') -ceq '--if-match "etag"' -and
    $plan.Metadata.custom -ceq 'retained' -and $plan.Metadata.sha256 -ceq $newSha -and $blob.metadata.sha256 -ceq $sha) 'changed PDF preserves custom metadata, updates hash and requires original ETag without mutating input'
$blob.metadata.rag_environment = 'other'
Assert-OfflineThrows { New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob } 'same hash never claims a blob from another environment'
$blob.metadata.rag_environment = 'test'; $blob.metadata.Remove('rag_uploader')
Assert-OfflineThrows { New-PdfUploadPlan -Sha256 $sha -EnvironmentName 'test' -Exists -Blob $blob } 'same hash never claims an unrelated blob'
$blob.metadata.rag_uploader = $script:BlobUploaderValue; $blob.properties.etag = ''
Assert-OfflineThrows { New-PdfUploadPlan -Sha256 $newSha -EnvironmentName 'test' -Exists -Blob $blob } 'missing ETag cannot permit unguarded replacement'
Assert-OfflineThrows { New-PdfUploadPlan -Sha256 'not-a-hash' -EnvironmentName 'test' } 'malformed upload hash rejected'

# Mock only path existence to verify discovery, without creating/moving environments.
$script:mockPaths = @()
function Test-Path {
    param([string]$LiteralPath, [string]$PathType)
    return $script:mockPaths -contains $LiteralPath
}
function Get-Command {
    param([string]$Name, [string]$CommandType, [object]$ErrorAction)
    if ($Name -cne 'bicep') { throw 'Only compiler discovery may query commands in this test.' }
    return $script:mockBicepCommand
}
$previousVirtualEnvironment = $env:VIRTUAL_ENV
$previousCompilerEnvironment = @{}
foreach ($name in @('AZD_BICEP_TOOL_PATH', 'AZD_CONFIG_DIR', 'AZURE_CONFIG_DIR')) {
    $previousCompilerEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
try {
    $env:VIRTUAL_ENV = $null
    foreach ($name in $previousCompilerEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
    $rootEnvironment = Join-Path $script:RepositoryRoot '.venv'
    $backendEnvironment = Join-Path $script:RepositoryRoot 'apps/backend/.venv'
    $rootConfig = Join-Path $rootEnvironment 'pyvenv.cfg'
    $backendConfig = Join-Path $backendEnvironment 'pyvenv.cfg'
    $rootPython = Join-Path $rootEnvironment 'Scripts/python.exe'
    $backendPython = Join-Path $backendEnvironment 'Scripts/python.exe'
    Assert-Offline ((Get-PythonEnvironmentPath) -ceq $rootEnvironment) 'setup defaults to the root environment when none is active'
    $script:mockPaths = @($rootEnvironment, $rootConfig, $rootPython, $backendEnvironment, $backendConfig, $backendPython)
    Assert-Offline ((Get-RootPython) -ceq $rootPython) 'root Python takes priority when both environments exist'
    $fallbackPaths = @($backendEnvironment, $backendConfig, $backendPython)
    foreach ($name in @('venv', 'venv312', 'custom Python environment')) {
        $env:VIRTUAL_ENV = Join-Path $HOME $name
        $activeConfig = Join-Path $env:VIRTUAL_ENV 'pyvenv.cfg'
        $activePython = Join-Path $env:VIRTUAL_ENV 'Scripts/python.exe'
        $script:mockPaths = @($rootEnvironment, $rootConfig, $rootPython, $env:VIRTUAL_ENV, $activeConfig, $activePython) + $fallbackPaths
        Assert-Offline ((Get-PythonEnvironmentPath) -ceq $env:VIRTUAL_ENV) 'active environment path wins regardless of its directory name or location'
        Assert-Offline ((Get-RootPython) -ceq $activePython) 'deployment and validation select the same active interpreter as setup'
        $activePosixPython = Join-Path $env:VIRTUAL_ENV 'bin/python'
        $script:mockPaths = @($env:VIRTUAL_ENV, $activeConfig, $activePosixPython)
        Assert-Offline ((Get-RootPython) -ceq $activePosixPython) 'POSIX active environment is supported'
        foreach ($damage in @('missing-directory', 'missing-config', 'missing-python')) {
            $script:mockPaths = @($rootEnvironment, $rootConfig, $rootPython) + $fallbackPaths
            if ($damage -cne 'missing-directory') { $script:mockPaths += $env:VIRTUAL_ENV }
            if ($damage -cne 'missing-config') { $script:mockPaths += $activeConfig }
            if ($damage -cne 'missing-python') { $script:mockPaths += $activePython }
            Assert-OfflineThrows { Get-RootPython } 'invalid active environment fails instead of using valid root or backend interpreters'
        }
    }
    $env:VIRTUAL_ENV = $null
    $script:mockPaths = $fallbackPaths
    Assert-Offline ((Get-RootPython) -ceq $backendPython) 'backend-local Python fallback uses the existing environment in place'
    Assert-OfflineThrows { Get-RootPython -EnvironmentPath $rootEnvironment } 'setup never uses the backend fallback for an explicitly selected environment'
    $backendPosixPython = Join-Path $backendEnvironment 'bin/python'
    $script:mockPaths = @($backendEnvironment, $backendConfig, $backendPosixPython)
    Assert-Offline ((Get-RootPython) -ceq $backendPosixPython) 'POSIX backend-local Python fallback'
    $script:mockPaths = @($rootEnvironment) + $fallbackPaths
    Assert-OfflineThrows { Get-RootPython } 'an incomplete existing root is not bypassed for a backend environment'
    $script:mockPaths = @()
    Assert-OfflineThrows { Get-RootPython } 'missing local environment never falls back to global Python'
    $script:mockBicepCommand = [pscustomobject]@{ Source = 'preexisting-bicep-on-path' }
    Assert-Offline ((Get-BicepCompiler) -ceq $script:mockBicepCommand.Source) 'compiler on PATH preferred'
    $script:mockBicepCommand = $null
    $script:mockPaths = @((Join-Path $HOME '.azd/bin/bicep.exe'))
    Assert-Offline ((Get-BicepCompiler) -ceq $script:mockPaths[0]) 'preexisting azd compiler discovered without Azure CLI bootstrap'
    $script:mockPaths = @((Join-Path $HOME '.azure/bin/bicep'))
    Assert-Offline ((Get-BicepCompiler) -ceq $script:mockPaths[0]) 'preexisting Azure compiler without exe suffix discovered'
    $env:AZD_CONFIG_DIR = Join-Path $script:RepositoryRoot 'mock-azd-config'
    $env:AZURE_CONFIG_DIR = Join-Path $script:RepositoryRoot 'mock-azure-config'
    $azdCompiler = Join-Path $env:AZD_CONFIG_DIR 'bin/bicep.exe'
    $azureCompiler = Join-Path $env:AZURE_CONFIG_DIR 'bin/bicep'
    $homeCompiler = Join-Path $HOME '.azd/bin/bicep.exe'
    $script:mockPaths = @($azureCompiler, $azdCompiler, $homeCompiler)
    Assert-Offline ((Get-BicepCompiler) -ceq $azureCompiler) 'custom Azure config compiler precedes custom azd config and HOME'
    $script:mockPaths = @($azdCompiler, $homeCompiler)
    Assert-Offline ((Get-BicepCompiler) -ceq $azdCompiler) 'custom azd config compiler precedes HOME'
    $script:mockPaths = @($homeCompiler)
    Assert-Offline ((Get-BicepCompiler) -ceq $homeCompiler) 'absent custom config compilers retain the HOME fallback'
    $script:mockBicepCommand = [pscustomobject]@{ Source = 'preexisting-bicep-on-path' }
    foreach ($relative in @('tools/bicep.exe', 'tools with spaces(中務)/bicep.exe')) {
        $env:AZD_BICEP_TOOL_PATH = Join-Path $script:RepositoryRoot $relative
        $script:mockPaths = @($env:AZD_BICEP_TOOL_PATH, $azureCompiler, $azdCompiler, $homeCompiler)
        Assert-Offline ((Get-BicepCompiler) -ceq [IO.Path]::GetFullPath($env:AZD_BICEP_TOOL_PATH)) 'existing explicit compiler overrides PATH and every config directory without copying'
        $script:mockPaths = @($azureCompiler, $azdCompiler, $homeCompiler)
        Assert-OfflineThrows { Get-BicepCompiler } 'missing explicit compiler fails even when PATH and config fallbacks exist'
    }
    $env:AZD_BICEP_TOOL_PATH = $null
    $script:mockBicepCommand = $null
    $script:mockPaths = @()
    Assert-OfflineThrows { Get-BicepCompiler } 'missing compiler fails instead of triggering a download'
}
finally {
    $env:VIRTUAL_ENV = $previousVirtualEnvironment
    foreach ($name in $previousCompilerEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $previousCompilerEnvironment[$name], 'Process') }
    Remove-Item Function:\Test-Path; Remove-Item Function:\Get-Command
}

# Workaround boundaries are child-scope mocks; restore the shared root and caller environment.
& {
    Set-StrictMode -Version Latest
    $savedRoot = $script:RepositoryRoot
    $copyDefinition = ${function:Copy-BicepExecutable}.ToString()
    Assert-Offline ($copyDefinition -match '\[IO\.File\]::Copy\(\$Source,\s*\$Destination,\s*\$false\)' -and
        $copyDefinition -notmatch '\bCopy-Item\b') 'real copy boundary fails if the destination exists, including a concurrent creation'
    $savedEnvironment = @{}
    foreach ($name in @('OS', 'AZD_BICEP_TOOL_PATH', 'AZD_CONFIG_DIR', 'AZURE_CONFIG_DIR')) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }
    $toolTest = @{
        Items = @{}; Allowed = @(); Ancestors = @(); Directories = @(); Source = ''; SourceShim = ''; Destination = ''; Fallback = ''
        Copies = 0; Creates = 0; FallbackCalls = 0; WriteFailure = ''; CopiedHash = 'A' * 64
        Events = [Collections.Generic.List[string]]::new()
        ItemReads = [Collections.Generic.List[string]]::new()
        HashReads = [Collections.Generic.List[string]]::new()
        Violations = [Collections.Generic.List[string]]::new()
    }
    function Assert-ToolBoundary {
        param([bool]$Condition, [string]$Message)
        if (-not $Condition) { $toolTest.Violations.Add($Message); throw "Unexpected tool-test boundary: $Message" }
    }
    function Test-Path {
        param([string]$LiteralPath, [string]$PathType)
        $path = [IO.Path]::GetFullPath($LiteralPath)
        Assert-ToolBoundary ($path -in $toolTest.Allowed) 'only source, shim sidecar, repository ancestry and exact cache paths may be inspected'
        $toolTest.Events.Add("exists:$path")
        return $toolTest.Items.ContainsKey($path) -and
            -not ($toolTest.Items[$path].ContainsKey('Dangling') -and $toolTest.Items[$path].Dangling) -and
            ($PathType -ne 'Leaf' -or -not $toolTest.Items[$path].PSIsContainer)
    }
    function Get-Item {
        param([string]$LiteralPath, [switch]$Force, [string]$ErrorAction)
        $path = [IO.Path]::GetFullPath($LiteralPath)
        Assert-ToolBoundary ($Force -and $ErrorAction -ceq 'SilentlyContinue' -and $path -in $toolTest.Allowed) 'source/cache inspection, including absent or dangling entries, must stay in the synthetic inventory'
        $toolTest.Events.Add("item:$path"); $toolTest.ItemReads.Add($path)
        if ($toolTest.Items.ContainsKey($path)) { return $toolTest.Items[$path] }
        return $null
    }
    function Get-FileHash {
        param([string]$LiteralPath, [string]$Algorithm)
        $path = [IO.Path]::GetFullPath($LiteralPath)
        Assert-ToolBoundary ($Algorithm -ceq 'SHA256' -and $path -in @($toolTest.Source, $toolTest.Destination) -and
            $path -in $toolTest.ItemReads -and $toolTest.Items.ContainsKey($path) -and
            -not $toolTest.Items[$path].PSIsContainer -and -not ($toolTest.Items[$path].Attributes -band [IO.FileAttributes]::ReparsePoint)) 'hash only inspected regular compiler/cache files with SHA256'
        $toolTest.Events.Add("hash:$path"); $toolTest.HashReads.Add($path)
        return @{ Hash = $toolTest.Items[$path].Hash }
    }
    function New-Item {
        param([string]$ItemType, [string]$Path)
        $path = [IO.Path]::GetFullPath($Path)
        Assert-ToolBoundary ($ItemType -ceq 'Directory' -and $path -in $toolTest.Directories -and
            -not $toolTest.Items.ContainsKey($path) -and $toolTest.Events[-1] -ceq "item:$path" -and
            @($toolTest.Ancestors | Where-Object { $_ -notin $toolTest.ItemReads }).Count -eq 0) 'create only inspected absent cache children after inspecting the full existing repository ancestry, never create the repository'
        $toolTest.Events.Add("mkdir:$path"); $toolTest.Creates++
        if ($toolTest.WriteFailure -ceq 'mkdir') { throw 'Synthetic directory access denied.' }
        $toolTest.Items[$path] = @{ PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory }
    }
    function Copy-BicepExecutable {
        param([string]$Source, [string]$Destination)
        Assert-ToolBoundary ($Source -ceq $toolTest.Source -and $Destination -ceq $toolTest.Destination -and
            -not $toolTest.Items.ContainsKey($Destination) -and $toolTest.Events[-1] -ceq "item:$Destination") 'copy only the compiler after inspecting the destination, never overwrite a cached binary or copy configuration/authentication'
        $toolTest.Events.Add('copy'); $toolTest.Copies++
        if ($toolTest.WriteFailure -ceq 'copy') { throw 'Synthetic copy access denied.' }
        if ($toolTest.WriteFailure -ceq 'race') {
            $toolTest.Items[$Destination] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = 'B' * 64 }
            throw 'Synthetic destination already exists; fail-if-exists copy did not overwrite it.'
        }
        $toolTest.Items[$Destination] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = $toolTest.CopiedHash }
    }
    function Get-BicepCompiler {
        $toolTest.FallbackCalls++
        Assert-ToolBoundary $false 'workaround must not discover or relocate PATH launchers or other fallback compilers'
    }
    function Copy-Item { Assert-ToolBoundary $false 'no overwrite-capable copy' }
    function Invoke-Native { Assert-ToolBoundary $false 'no external process' }
    function Invoke-AzJson { Assert-ToolBoundary $false 'no Azure access' }
    function Get-Command { Assert-ToolBoundary $false 'no real command discovery' }
    function Invoke-WebRequest { Assert-ToolBoundary $false 'no download' }
    function Invoke-RestMethod { Assert-ToolBoundary $false 'no network' }
    function Start-Process { Assert-ToolBoundary $false 'no process launch' }
    function Get-Content { Assert-ToolBoundary $false 'no configuration/authentication read' }
    function Get-ChildItem { Assert-ToolBoundary $false 'no directory enumeration' }
    function Set-Content { Assert-ToolBoundary $false 'no configuration write' }
    function Move-Item { Assert-ToolBoundary $false 'no relocation' }
    function Remove-Item { Assert-ToolBoundary $false 'no deletion' }
    function Assert-ToolActivity {
        param([int]$Copies = 0, [int]$Creates = 0, [string[]]$Hashes = @())
        Assert-Offline ($toolTest.Violations.Count -eq 0) 'no forbidden tool boundary was swallowed by an expected failure'
        Assert-Offline ($toolTest.Copies -eq $Copies -and $toolTest.Creates -eq $Creates -and
            $toolTest.FallbackCalls -eq 0) 'exact local cache writes with no compiler discovery fallback'
        Assert-Offline (@($toolTest.Events | Where-Object { $_ -like 'exists:*' }).Count -eq 0) 'entry inspection uses Get-Item, never Test-Path which can miss dangling links'
        Assert-Offline (($toolTest.HashReads -join '|') -ceq ($Hashes -join '|')) 'source and destination hashes are checked at the expected boundary'
    }
    function Get-ToolFailure {
        param([scriptblock]$Action)
        $message = ''
        try { $null = & $Action } catch { $message = $_.Exception.Message }
        Assert-Offline (-not [string]::IsNullOrWhiteSpace($message)) 'unsafe tool setup must fail closed'
        return $message
    }
    function Reset-ToolScenario {
        param([string]$Config = $unsafeConfig, [string]$Root = $safeRoot, [string]$Source = '')
        $env:OS = 'Windows_NT'; $env:AZD_BICEP_TOOL_PATH = $null; $env:AZD_CONFIG_DIR = $Config; $env:AZURE_CONFIG_DIR = $null
        $script:RepositoryRoot = $Root
        $toolTest.Items = @{}; $toolTest.Copies = 0; $toolTest.Creates = 0; $toolTest.FallbackCalls = 0
        $toolTest.WriteFailure = ''; $toolTest.CopiedHash = 'A' * 64
        $toolTest.Events.Clear(); $toolTest.ItemReads.Clear(); $toolTest.HashReads.Clear(); $toolTest.Violations.Clear()
        $configRoot = if ($Config) { $Config } else { Join-Path $HOME '.azd' }
        $toolTest.Source = [IO.Path]::GetFullPath($(if ($Source) { $Source } else { Join-Path $configRoot 'bin/bicep.exe' }))
        $toolTest.SourceShim = [IO.Path]::ChangeExtension($toolTest.Source, '.shim')
        $cache = Join-Path $Root '.azd'
        $toolTest.Directories = @($cache, (Join-Path $cache 'tools'), (Join-Path $cache 'tools/bicep'),
            (Join-Path $cache ('tools/bicep/' + ('a' * 64)))) | ForEach-Object { [IO.Path]::GetFullPath($_) }
        $toolTest.Destination = [IO.Path]::GetFullPath((Join-Path $toolTest.Directories[-1] 'bicep.exe'))
        $toolTest.Fallback = [IO.Path]::GetFullPath((Join-Path $safeRoot 'tools/bicep.exe'))
        $toolTest.Ancestors = @()
        $ancestor = [IO.Path]::GetFullPath($Root)
        while ($null -ne $ancestor) {
            $toolTest.Ancestors += $ancestor
            $toolTest.Items[$ancestor] = @{ PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory }
            $parent = [IO.Directory]::GetParent($ancestor)
            $ancestor = if ($null -ne $parent) { $parent.FullName } else { $null }
        }
        $toolTest.Allowed = @($toolTest.Source, $toolTest.SourceShim, $toolTest.Destination) + $toolTest.Directories + $toolTest.Ancestors
        $toolTest.Items[$toolTest.Source] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = 'A' * 64 }
    }
    function Add-CachedTool {
        foreach ($directory in $toolTest.Directories) { $toolTest.Items[$directory] = @{ PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory } }
        $toolTest.Items[$toolTest.Destination] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = 'A' * 64 }
    }
    try {
        foreach ($path in @('C:\tools\bicep.exe', 'c:/repo/.azd/tools/bicep/abc-123/bicep.exe', 'D:\Users\Ken_N\v1.2\bicep.exe')) {
            Assert-Offline (Test-WindowsToolPath $path) 'plain absolute ASCII drive paths are cmd-safe'
        }
        foreach ($path in @('C:\Users\Ken User\bicep.exe', 'C:\Users\Ken(User)\bicep.exe', 'C:\Users\中務\bicep.exe',
            "C:\tools\bad`tname\bicep.exe", "C:\tools\bad`nname\bicep.exe", '\\server\tools\bicep.exe',
            'tools\bicep.exe', 'C:bicep.exe', '/usr/bin/bicep', 'C:\tools\', 'C:\tools\bicep.exe&whoami',
            'C:\tools\a|b.exe', 'C:\tools\a<b.exe', 'C:\tools\a>b.exe', 'C:\tools\%TEMP%\bicep.exe',
            'C:\tools\a^b.exe', 'C:\tools\a!b.exe', 'C:\tools\a;b.exe', 'C:\tools\a$b.exe', 'C:\tools\a`b.exe', 'C:\tools\"bicep.exe"')) {
            Assert-Offline (-not (Test-WindowsToolPath $path)) 'Unicode, whitespace, parentheses, metacharacters and non-drive paths are rejected'
        }
        foreach ($os in @('Linux', 'Darwin', $null)) {
            $env:OS = $os; $env:AZD_BICEP_TOOL_PATH = 'missing explicit compiler'; $env:AZD_CONFIG_DIR = 'unsafe config'
            Assert-Offline ($null -eq (Get-AzdBicepToolPath)) 'non-Windows ignores even a missing unsafe override'
            Assert-ToolActivity
            Assert-Offline ($toolTest.Events.Count -eq 0) 'non-Windows performs no file inspection, hashing, copy or discovery'
        }
        # Real regex/GetFullPath integration requires Windows path semantics, not a host-path mock.
        if ($IsWindows) {
            $drive = [IO.Path]::GetPathRoot($savedRoot)
            $safeRoot = [IO.Path]::GetFullPath((Join-Path $drive 'offline-bicep-parent/repo'))
            $safeConfig = Join-Path $drive 'offline-azd-config'
            $unsafeConfig = Join-Path $drive 'Users/Test User(中務)/.azd'
            Reset-ToolScenario -Config $safeConfig
            Assert-Offline (($toolTest.Ancestors -join '|') -ceq (@($safeRoot, (Join-Path $drive 'offline-bicep-parent'), $drive) -join '|')) 'synthetic inventory includes repository, intermediate parent and filesystem root'
            Assert-Offline ($null -eq (Get-AzdBicepToolPath)) 'safe default remains azd-managed without an override'
            Assert-ToolActivity
            Assert-Offline ($toolTest.Events.Count -eq 0) 'safe default does not inspect, copy or discover compilers'
            $null = $toolTest.Items.Remove($toolTest.Source)
            Assert-Offline ($null -eq (Get-AzdBicepToolPath)) 'missing safe default remains azd-managed without fallback'
            Assert-ToolActivity

            Reset-ToolScenario
            $source = $toolTest.Source; $destination = $toolTest.Destination
            Assert-Offline ((Get-AzdBicepToolPath) -ceq $destination) 'unsafe custom AZD_CONFIG_DIR uses only the installed executable in the source-hash repository cache'
            Assert-ToolActivity -Copies 1 -Creates 4 -Hashes @($source, $destination)
            $expectedEvents = @("item:$source", "item:$($toolTest.SourceShim)", "hash:$source") +
                @($toolTest.Ancestors | ForEach-Object { "item:$_" }) +
                @(foreach ($directory in $toolTest.Directories) { "item:$directory"; "mkdir:$directory"; "item:$directory" }) +
                @("item:$destination", 'copy', "item:$destination", "hash:$destination")
            Assert-Offline (($toolTest.Events -join '|') -ceq ($expectedEvents -join '|')) 'inspect source before hashing, inspect all existing ancestors before writes, inspect every child before creation and inspect destination before fail-if-exists copy and hash verification'
            Assert-Offline ($destination -ceq [IO.Path]::GetFullPath((Join-Path $safeRoot ('.azd/tools/bicep/' + ('a' * 64) + '/bicep.exe')))) 'cache stays outside the .azure environment namespace'
            Assert-Offline ((Get-AzdBicepToolPath) -ceq $destination) 'matching cached copy is idempotent'
            Assert-ToolActivity -Copies 1 -Creates 4 -Hashes @($source, $destination, $source, $destination)
            Assert-Offline ($toolTest.Items[$source].Hash -ceq ('A' * 64)) 'source executable is unchanged'
            $newDirectory = [IO.Path]::GetFullPath((Join-Path $safeRoot ('.azd/tools/bicep/' + ('b' * 64))))
            $newDestination = [IO.Path]::GetFullPath((Join-Path $newDirectory 'bicep.exe'))
            $toolTest.Items[$source].Hash = 'B' * 64; $toolTest.CopiedHash = 'B' * 64
            $toolTest.Directories[-1] = $newDirectory; $toolTest.Destination = $newDestination
            $toolTest.Allowed += @($newDirectory, $newDestination)
            Assert-Offline ((Get-AzdBicepToolPath) -ceq $newDestination) 'changed source hash selects a new cache directory instead of reusing the old binary'
            Assert-ToolActivity -Copies 2 -Creates 5 -Hashes @($source, $destination, $source, $destination, $source, $newDestination)
            Assert-Offline ($toolTest.Items[$destination].Hash -ceq ('A' * 64)) 'source upgrades do not overwrite a previous cached executable'

            Reset-ToolScenario -Config ''
            $result = Get-AzdBicepToolPath
            Assert-Offline ($toolTest.Source -ceq [IO.Path]::GetFullPath((Join-Path $HOME '.azd/bin/bicep.exe'))) 'unset AZD_CONFIG_DIR resolves HOME/.azd'
            if (Test-WindowsToolPath $toolTest.Source) {
                Assert-Offline ($null -eq $result) 'safe HOME default remains unchanged'
                Assert-ToolActivity
            }
            else {
                Assert-Offline ($result -ceq $toolTest.Destination) 'affected HOME default uses the safe local cache'
                Assert-ToolActivity -Copies 1 -Creates 4 -Hashes @($toolTest.Source, $toolTest.Destination)
            }
            foreach ($overrideDirectory in @($safeConfig, $unsafeConfig)) {
                $override = Join-Path $overrideDirectory 'explicit/bicep.exe'
                Reset-ToolScenario -Source $override
                $env:AZD_BICEP_TOOL_PATH = $toolTest.Source
                $result = Get-AzdBicepToolPath
                if (Test-WindowsToolPath $toolTest.Source) {
                    Assert-Offline ($result -ceq $toolTest.Source) 'existing safe explicit override is honored unchanged'
                    Assert-ToolActivity
                }
                else {
                    Assert-Offline ($result -ceq $toolTest.Destination) 'existing unsafe explicit override is copied, not replaced by fallback discovery'
                    Assert-ToolActivity -Copies 1 -Creates 4 -Hashes @($toolTest.Source, $toolTest.Destination)
                }
                Reset-ToolScenario -Source $override
                $env:AZD_BICEP_TOOL_PATH = $toolTest.Source
                $null = $toolTest.Items.Remove($toolTest.Source)
                $toolTest.Items[$toolTest.Fallback] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = 'A' * 64 }
                $message = Get-ToolFailure { Get-AzdBicepToolPath }
                Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'existing standalone Bicep \.exe') 'missing override gives manual guidance and never selects an installed fallback'
                Assert-ToolActivity
            }
            foreach ($overrideDirectory in @($safeConfig, $unsafeConfig)) {
                foreach ($launcher in @('bicep.cmd', 'bicep.bat', 'bicep.ps1', 'bicep')) {
                    Reset-ToolScenario -Source (Join-Path $overrideDirectory $launcher)
                    $env:AZD_BICEP_TOOL_PATH = $toolTest.Source
                    $message = Get-ToolFailure { Get-AzdBicepToolPath }
                    Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'standalone Bicep \.exe') 'Windows explicit overrides must have .exe extension, never launcher/script extensions'
                    Assert-ToolActivity
                    Assert-Offline ($toolTest.Events.Count -eq 0) 'reject launcher extensions without file inspection, execution or copying'
                }
            }
            Reset-ToolScenario -Source (Join-Path $safeConfig 'explicit/BICEP.EXE')
            $env:AZD_BICEP_TOOL_PATH = $toolTest.Source
            $toolTest.Items[$toolTest.SourceShim] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal }
            Assert-Offline ((Get-AzdBicepToolPath) -ceq $toolTest.Source) 'safe explicit .EXE remains caller-owned even with a shim sidecar; it is never relocated'
            Assert-ToolActivity
            Assert-Offline (($toolTest.ItemReads -join '|') -ceq $toolTest.Source) 'safe explicit override only checks its existing regular file, not cache or sidecars'

            foreach ($fallback in @('safe', 'unsafe', 'missing')) {
                Reset-ToolScenario
                $null = $toolTest.Items.Remove($toolTest.Source)
                if ($fallback -ceq 'unsafe') { $toolTest.Fallback = [IO.Path]::GetFullPath((Join-Path $unsafeConfig 'other/bicep.exe')) }
                if ($fallback -cne 'missing') { $toolTest.Items[$toolTest.Fallback] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal; Hash = 'A' * 64 } }
                $message = Get-ToolFailure { Get-AzdBicepToolPath }
                Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'existing standalone Bicep \.exe' -and
                    $message -match 'no fallback or download') 'missing affected source fails with standalone manual guidance, regardless of other installed compilers'
                Assert-ToolActivity
                Assert-Offline (($toolTest.ItemReads -join '|') -ceq $toolTest.Source) 'missing affected source never discovers, inspects, copies or runs a PATH shim or fallback'
            }
            foreach ($explicit in @($false, $true)) {
                foreach ($damage in @('link', 'dangling-link', 'directory', 'shim', 'dangling-shim')) {
                    Reset-ToolScenario
                    if ($explicit) { $env:AZD_BICEP_TOOL_PATH = $toolTest.Source }
                    $item = $toolTest.Items[$toolTest.Source]
                    if ($damage -in @('link', 'dangling-link')) {
                        $item.Attributes = [IO.FileAttributes]::ReparsePoint
                        if ($damage -ceq 'dangling-link') { $item.Dangling = $true }
                    }
                    elseif ($damage -ceq 'directory') { $item.PSIsContainer = $true }
                    else {
                        $toolTest.Items[$toolTest.SourceShim] = @{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal }
                        if ($damage -ceq 'dangling-shim') { $toolTest.Items[$toolTest.SourceShim].Attributes = [IO.FileAttributes]::ReparsePoint; $toolTest.Items[$toolTest.SourceShim].Dangling = $true }
                    }
                    $message = Get-ToolFailure { Get-AzdBicepToolPath }
                    Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'standalone' -and
                        $message -match 'no fallback or download') 'copy sources must be regular nonreparse standalone executables, without shim sidecars'
                    Assert-ToolActivity
                    $expectedReads = @($toolTest.Source)
                    if ($damage -in @('shim', 'dangling-shim')) { $expectedReads += $toolTest.SourceShim }
                    Assert-Offline (($toolTest.ItemReads -join '|') -ceq ($expectedReads -join '|')) 'unsafe source is rejected via Get-Item before hashing or cache access'
                }
            }
            Reset-ToolScenario -Root (Join-Path $drive 'unsafe repository(中務)')
            $message = Get-ToolFailure { Get-AzdBicepToolPath }
            Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'ASCII' -and $message -match 'move the repository') 'unsafe repository fails before writes with manual override/relocation guidance'
            Assert-ToolActivity -Hashes @($toolTest.Source)

            foreach ($index in 0..2) {
                foreach ($damage in @('missing', 'link', 'dangling-link', 'file')) {
                    Reset-ToolScenario
                    $ancestor = $toolTest.Ancestors[$index]
                    if ($damage -ceq 'missing') { $null = $toolTest.Items.Remove($ancestor) }
                    elseif ($damage -ceq 'file') { $toolTest.Items[$ancestor].PSIsContainer = $false }
                    else { $toolTest.Items[$ancestor].Attributes = [IO.FileAttributes]::ReparsePoint; $toolTest.Items[$ancestor].Dangling = $damage -ceq 'dangling-link' }
                    $message = Get-ToolFailure { Get-AzdBicepToolPath }
                    Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'cache integrity') 'missing, file or linked repository and full filesystem ancestry fail before any writes'
                    Assert-ToolActivity -Hashes @($toolTest.Source)
                    Assert-Offline ($ancestor -in $toolTest.ItemReads -and $toolTest.Directories[0] -notin $toolTest.ItemReads) 'inspect every repository ancestor through filesystem root before any cache-child access'
                }
            }
            foreach ($index in 0..3) {
                foreach ($damage in @('link', 'dangling-link', 'file')) {
                    Reset-ToolScenario
                    Add-CachedTool
                    $item = $toolTest.Items[$toolTest.Directories[$index]]
                    if ($damage -ceq 'file') { $item.PSIsContainer = $false }
                    else { $item.Attributes = [IO.FileAttributes]::ReparsePoint; $item.Dangling = $damage -ceq 'dangling-link' }
                    $message = Get-ToolFailure { Get-AzdBicepToolPath }
                    Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'cache integrity') 'every cache child must be a real directory; dangling links are not missing directories to create'
                    Assert-ToolActivity -Hashes @($toolTest.Source)
                }
            }
            foreach ($damage in @('mismatch', 'link', 'dangling-link', 'directory', 'copied-mismatch', 'mkdir', 'copy', 'race')) {
                Reset-ToolScenario
                $copies = 0; $creates = 0; $hashes = @($toolTest.Source)
                if ($damage -in @('mismatch', 'link', 'dangling-link', 'directory')) {
                    Add-CachedTool
                    $item = $toolTest.Items[$toolTest.Destination]
                    if ($damage -ceq 'mismatch') { $item.Hash = 'B' * 64; $hashes += $toolTest.Destination }
                    elseif ($damage -in @('link', 'dangling-link')) { $item.Attributes = [IO.FileAttributes]::ReparsePoint; $item.Dangling = $damage -ceq 'dangling-link' }
                    else { $item.PSIsContainer = $true }
                }
                elseif ($damage -ceq 'copied-mismatch') { $toolTest.CopiedHash = 'B' * 64; $copies = 1; $creates = 4; $hashes += $toolTest.Destination }
                elseif ($damage -ceq 'mkdir') { $toolTest.WriteFailure = 'mkdir'; $creates = 1 }
                else { Add-CachedTool; $null = $toolTest.Items.Remove($toolTest.Destination); $toolTest.WriteFailure = $damage; $copies = 1 }
                $message = Get-ToolFailure { Get-AzdBicepToolPath }
                Assert-Offline ($message -match 'AZD_BICEP_TOOL_PATH' -and $message -match 'No tool download, authentication copy, or azd configuration relocation') 'cache corruption, links and write failures fail closed with manual recovery guidance'
                Assert-ToolActivity -Copies $copies -Creates $creates -Hashes $hashes
                if ($damage -ceq 'mismatch') { Assert-Offline ($item.Hash -ceq ('B' * 64)) 'stale cached binary is never overwritten' }
                if ($damage -ceq 'race') { Assert-Offline ($toolTest.Items[$toolTest.Destination].Hash -ceq ('B' * 64)) 'destination created after inspection is never overwritten or reused without verification' }
            }
        }

        # Exercise the real azd binder/finally with a fake native child, on every host OS.
        & {
            $wrapperTest = @{ ToolPath = 'C:\tools\bicep.exe'; HelperCalls = 0; NativeCalls = 0; Mode = 'success'; Arguments = @(); AllowFailure = $false; ExpectedPath = $null }
            function Get-AzdBicepToolPath {
                $wrapperTest.HelperCalls++
                if ($wrapperTest.Mode -ceq 'helper-throw') { throw 'Synthetic tool preflight failure.' }
                return $wrapperTest.ToolPath
            }
            function Invoke-Native {
                param([string]$Command, [string[]]$Arguments, [string]$Operation, [switch]$AllowFailure)
                $wrapperTest.NativeCalls++
                Assert-Offline ($Command -ceq 'azd' -and ($Arguments -join '|') -ceq ((@('--cwd', $script:RepositoryRoot) + $wrapperTest.Arguments) -join '|') -and
                    $Operation -ceq 'Tool wrapper regression' -and $AllowFailure.IsPresent -eq $wrapperTest.AllowFailure) 'azd wrapper preserves command, cwd, arguments, operation and AllowFailure'
                Assert-Offline ([object]::Equals([Environment]::GetEnvironmentVariable('AZD_BICEP_TOOL_PATH', 'Process'), $wrapperTest.ExpectedPath)) 'native child observes only the expected process-local compiler override'
                if ($wrapperTest.Mode -ceq 'throw') { throw 'Synthetic native start failure.' }
                return @{ ExitCode = $(if ($wrapperTest.Mode -ceq 'nonzero') { 7 } else { 0 }); Output = 'synthetic-child-output' }
            }
            foreach ($previous in @($null, '', 'original compiler(中務).exe')) {
                foreach ($verb in @('provision', 'deploy', 'down')) {
                    foreach ($mode in @('success', 'nonzero', 'throw', 'helper-throw', 'no-override')) {
                        [Environment]::SetEnvironmentVariable('AZD_BICEP_TOOL_PATH', $previous, 'Process')
                        $before = [Environment]::GetEnvironmentVariable('AZD_BICEP_TOOL_PATH', 'Process')
                        $wrapperTest.Mode = $mode; $wrapperTest.HelperCalls = 0; $wrapperTest.NativeCalls = 0
                        $wrapperTest.ToolPath = if ($mode -ceq 'no-override') { $null } else { 'C:\tools\bicep.exe' }
                        $wrapperTest.ExpectedPath = if ($wrapperTest.ToolPath) { $wrapperTest.ToolPath } else { $before }
                        $wrapperTest.Arguments = @($verb, '--environment', 'test', '--no-prompt'); $wrapperTest.AllowFailure = $mode -ceq 'nonzero'
                        $result = $null; $message = ''
                        try { $result = & $realAzd -Arguments $wrapperTest.Arguments -Operation 'Tool wrapper regression' -AllowFailure:$wrapperTest.AllowFailure }
                        catch { $message = $_.Exception.Message }
                        if ($mode -in @('throw', 'helper-throw')) {
                            $expectedMessage = if ($mode -ceq 'throw') { 'Synthetic native start failure.' } else { 'Synthetic tool preflight failure.' }
                            Assert-Offline ($message -ceq $expectedMessage) 'azd wrapper propagates native/preflight exceptions'
                        }
                        else {
                            $exitCode = if ($mode -ceq 'nonzero') { 7 } else { 0 }
                            Assert-Offline ($message -ceq '' -and $result.ExitCode -eq $exitCode -and $result.Output -ceq 'synthetic-child-output') 'azd wrapper preserves success/nonzero results and allows a null helper result'
                        }
                        $nativeCalls = if ($mode -ceq 'helper-throw') { 0 } else { 1 }
                        Assert-Offline ($wrapperTest.HelperCalls -eq 1 -and $wrapperTest.NativeCalls -eq $nativeCalls) 'only provision/deploy/down prepare Bicep, and preflight failure stops the child'
                        Assert-Offline ([object]::Equals([Environment]::GetEnvironmentVariable('AZD_BICEP_TOOL_PATH', 'Process'), $before)) 'finally restores unset, empty or nonempty caller overrides after every outcome'
                    }
                }
                foreach ($arguments in @(@('env', 'list', '--output', 'json', '--no-prompt'), @('env', 'get-values', '--output', 'json', '--no-prompt'),
                    @('auth', 'login', '--check-status', '--no-prompt'), @('env', 'set', 'SETTING', '', '--environment', 'test', '--no-prompt'))) {
                    [Environment]::SetEnvironmentVariable('AZD_BICEP_TOOL_PATH', $previous, 'Process')
                    $before = [Environment]::GetEnvironmentVariable('AZD_BICEP_TOOL_PATH', 'Process')
                    $wrapperTest.Mode = 'success'; $wrapperTest.HelperCalls = 0; $wrapperTest.NativeCalls = 0
                    $wrapperTest.Arguments = $arguments; $wrapperTest.AllowFailure = $false; $wrapperTest.ExpectedPath = $before
                    $null = & $realAzd -Arguments $arguments -Operation 'Tool wrapper regression'
                    Assert-Offline ($wrapperTest.HelperCalls -eq 0 -and $wrapperTest.NativeCalls -eq 1 -and
                        [object]::Equals([Environment]::GetEnvironmentVariable('AZD_BICEP_TOOL_PATH', 'Process'), $before)) 'env/auth reads used by destroy/teardown and env settings never prepare a cache or replace the caller override'
                }
            }
        }
    }
    finally {
        $script:RepositoryRoot = $savedRoot
        foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    }
}

$values = @{
    AZURE_SEARCH_INDEX_NAME = 'test-pdf'; AZURE_OPENAI_ENDPOINT = 'https://test.services.ai.azure.com'
    FOUNDRY_ACCOUNT_ENDPOINT = 'https://test.cognitiveservices.azure.com'
    CONTENT_UNDERSTANDING_MODEL_NAME = 'gpt-4.1'; CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME = 'image-descriptions'
    EMBEDDING_MODEL_DEPLOYMENT_NAME = 'embedding'; EMBEDDING_MODEL_NAME = 'text-embedding-3-small'; EMBEDDING_DIMENSIONS = '1536'
    AZURE_STORAGE_RESOURCE_ID = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/test/providers/Microsoft.Storage/storageAccounts/teststorage'
    AZURE_STORAGE_CONTAINER_NAME = 'documents'
}
$definition = New-SearchDefinitions $values
$pageDefinition = New-PageSearchDefinitions $values
Assert-Offline ($pageDefinition.IndexName -ceq 'test-pdf' -and $pageDefinition.WorkIndexName -ceq 'test-pdf-page-work') 'page work index is separate from the final index'
Assert-Offline ($pageDefinition.ContainerName -cmatch '^cu-pages-[a-f0-9]{24}$' -and $pageDefinition.DataSource.container.name -ceq $pageDefinition.ContainerName) 'derived PDFs use a distinct deterministic container'
Assert-Offline ($pageDefinition.Skillset.skills.Count -eq 1 -and $pageDefinition.Skillset.skills[0]['@odata.type'] -ceq '#Microsoft.Skills.Util.ContentUnderstandingSkill') 'work pipeline uses CU without wasteful chunk embeddings'
Assert-Offline ($pageDefinition.Skillset.skills[0].chunkingProperties.method -ceq 'fixedSize' -and $pageDefinition.Skillset.skills[0].chunkingProperties.overlapLength -eq 0 -and $pageDefinition.Skillset.skills[0].chunkingProperties.maximumLength -eq 50000) 'page work chunks have explicit zero overlap, never semantic chunking'
Assert-Offline ('ordinal' -cin @($pageDefinition.WorkIndex.fields.name) -and 'content_vector' -cnotin @($pageDefinition.WorkIndex.fields.name)) 'intermediate chunks retain ordering and no embeddings'
Assert-Offline ($pageDefinition.Skillset.indexProjections.selectors[0].mappings[4].source -ceq '/document/text_sections/*/locationMetadata/ordinalPosition') 'CU ordinal is retained for exact page assembly'
Assert-Offline ($pageDefinition.Index.fields.Count -eq 9 -and $pageDefinition.Index.fields[6].name -ceq 'content_vector') 'assembled page index retains the existing application contract'
Assert-Offline ($null -eq $pageDefinition.Indexer.schedule -and $pageDefinition.Indexer.parameters.maxFailedItems -eq 0) 'page work runs have no schedule or tolerated failures'
Assert-Offline ($pageDefinition.DataSource.container.query -ceq 'pages/' -and $pageDefinition.EmbeddingDataSource.container.query -ceq 'assembled/') 'PDF and assembled JSON inputs cannot mix'
Assert-Offline ($pageDefinition.EmbeddingSkillset.skills[0].context -ceq '/document' -and $pageDefinition.EmbeddingSkillset.skills[0].inputs[0].source -ceq '/document/content') 'Search identity embeds the complete assembled page, not intermediate chunks'
Assert-Offline ($pageDefinition.EmbeddingIndexer.parameters.configuration.parsingMode -ceq 'json' -and $pageDefinition.EmbeddingIndexer.outputFieldMappings[0].targetFieldName -ceq 'content_vector') 'typed page JSON and full-page vectors retain the existing schema'
& {
    $tokens = $null; $parseErrors = $null
    $configureAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../configure-search.ps1'), [ref]$tokens, [ref]$parseErrors)
    Assert-Offline ($parseErrors.Count -eq 0) 'actual configure-search script parses'
    $dotSources = @($configureAst.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.PipelineAst] -and $_.PipelineElements[0] -is [Management.Automation.Language.CommandAst] -and
        $_.PipelineElements[0].InvocationOperator -eq [Management.Automation.Language.TokenKind]::Dot
    })
    Assert-Offline ($dotSources.Count -eq 2) 'configure sandbox removes only the two dependency imports'
    $body = @($configureAst.EndBlock.Statements | Where-Object { $_ -notin $dotSources } | ForEach-Object { $_.Extent.Text }) -join "`n"
    $configure = [scriptblock]::Create($configureAst.ParamBlock.Attributes[0].Extent.Text + "`n" + $configureAst.ParamBlock.Extent.Text + "`n" + '$PSScriptRoot = Join-Path $script:RepositoryRoot ''scripts''' + "`n" + $body)
    $savedValues = $values.Clone()
    $savedValues.AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000000'
    $savedValues.AZURE_SEARCH_ENDPOINT = 'https://test.search.windows.net'
    $savedValues.AZURE_STORAGE_ACCOUNT_NAME = 'teststorage'
    $savedValues.AZURE_RESOURCE_GROUP = 'test'
    $savedValues.CHAT_MODEL_NAME = 'gpt-4.1'
    $savedValues.CHAT_MODEL_DEPLOYMENT_NAME = 'image-descriptions'
    $savedValues.CHAT_MODEL_VERSION = '2025-04-14'
    $probe = @{
        Missing = $false; Schema = $definition.Index; Rows = @(@{ chunk_id = 'page-1'; parent_id = 'original'; page_number = 1; page_number_end = 1 })
        SearchCalls = 0; PythonCalls = 0; Grants = 0; ExitCode = 0; Config = $null; FailRead = $false; Processed = 1; MissingReport = $false; HashFault = ''; ReadbackChanged = $false; ResetState = $false
    }
    function Get-AzdValues { return $savedValues.Clone() }
    function Assert-RetainedTarget {}
    function Assert-Operator { return @{ PrincipalId = 'offline'; PrincipalType = 'ServicePrincipal' } }
    function Invoke-SearchRequest {
        param($Values, $Path, $Method = 'GET', $Body, $AcceptedStatus, $RequestTimeoutSeconds)
        $probe.SearchCalls++
        if ($probe.FailRead) { throw 'Offline Search read failure.' }
        if ($Path -ceq "indexes('test-pdf')" -and $Method -ceq 'GET') {
            if ($probe.Missing) { return @{ AcceptedStatus = 404 } }
            return $probe.Schema
        }
        if ($Path -ceq "indexers('test-pdf-page-json-indexer')/search.status" -and $Method -ceq 'GET') {
            return [pscustomobject]@{ currentState = [pscustomobject]@{ mode = $(if ($probe.ResetState) { 'indexingResetDocs' } else { 'indexingAllDocs' }) }; lastResult = [pscustomobject]@{ status = $(if ($probe.ReadbackChanged) { 'inProgress' } else { 'success' }); startTime = '2026-11-09T06:00:00Z'; itemsProcessed = $probe.Processed; itemsFailed = 0; errors = @(); warnings = @() } }
        }
        Assert-Offline ($Path -ceq "indexes('test-pdf')/docs/search.post.search" -and $Method -ceq 'POST') 'reuse performs only schema and metadata reads against the saved index'
        $includeContent = $Body.select -ceq 'chunk_id,parent_id,page_number,page_number_end,content,title,url,category'
        $expectedSelect = if ($includeContent) { 'chunk_id,parent_id,page_number,page_number_end,content,title,url,category' } elseif ('page_number_end' -cin @($probe.Schema.fields.name)) { 'chunk_id,parent_id,page_number,page_number_end' } else { 'chunk_id,parent_id,page_number' }
        Assert-Offline ($Body.select -ceq $expectedSelect) 'legacy reuse never queries an absent end-page field'
        if ($includeContent) {
            $contentRows = @($probe.Rows | ForEach-Object { $_ + @{ content = 'accepted'; title = 'fixture.pdf'; url = 'https://test.blob.core.windows.net/documents/fixture.pdf'; category = 'manuals' } })
            if ($probe.HashFault -ceq 'duplicate-scan') { $contentRows = @($contentRows[0], $contentRows[0]) }
            if ($probe.HashFault -ceq 'content') { $contentRows[0].content = 'changed' }
            if ($probe.HashFault -ceq 'new-execution') { $probe.ReadbackChanged = $true }
            return @{ '@odata.count' = $contentRows.Count; value = $contentRows }
        }
        return @{ '@odata.count' = $probe.Rows.Count; value = $probe.Rows }
    }
    function Assert-StorageFirewall {}
    function Get-LocalPdfFiles { return [pscustomobject]@{ FullName = 'C:\offline\fixture.pdf' } }
    function Get-RelativePdfKey { return 'fixture.pdf' }
    function Test-Path { return -not $probe.MissingReport }
    function Get-Content {
        param($LiteralPath, [switch]$Raw)
        if ($LiteralPath.Replace('\', '/').Contains('/.azd/cu-pages/')) {
            $hashes = @($probe.Rows | ForEach-Object {
                @{ chunk_id = $_.chunk_id; parent_id = $_.parent_id; page = $_.page_number; title = 'fixture.pdf'; url = 'https://test.blob.core.windows.net/documents/fixture.pdf'; category = 'manuals'; sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('accepted'))).ToLowerInvariant() }
            })
            if ($probe.HashFault -ceq 'duplicate-report') { $hashes = @($hashes[0], $hashes[0]) }
            return (@{ index = 'test-pdf'; pages = $probe.Rows.Count; search_endpoint = $savedValues.AZURE_SEARCH_ENDPOINT; storage_endpoint = 'https://teststorage.blob.core.windows.net'; subscription_id = $savedValues.AZURE_SUBSCRIPTION_ID; embedding_execution = @{ startTime = '2026-11-09T06:00:00Z' }; page_hashes = $hashes } | ConvertTo-Json -Depth 10)
        }
        return '{}'
    }
    function New-PdfCategoryAssignments { return @{ 'fixture.pdf' = 'offline-category' } }
    function Get-RootPython { return 'Invoke-OfflinePagePython' }
    function Initialize-PageIngestionContainer {
        Assert-Offline ($probe.PythonCalls -eq 1 -and $probe.ExitCode -eq 0) 'container provisioning follows a successful read-only Python preflight'
        $probe.Grants++
    }
    function Invoke-OfflinePagePython {
        $probe.PythonCalls++
        $probe.Config = (@($input) -join '') | ConvertFrom-Json -AsHashtable
        Assert-Offline ($args.Count -in @(1, 2) -and $args[0].Replace('\', '/').EndsWith('/search/cu_pages.py')) 'configure invokes only the physical-page ingestion entry point'
        if ($args.Count -eq 2) { Assert-Offline ($args[1] -ceq '--preflight') 'only the first provisioning invocation is read-only preflight' }
        $global:LASTEXITCODE = $probe.ExitCode
    }
    foreach ($provision in @($false, $true)) {
        & $configure -EnvironmentName 'offline' -NonInteractive -ProvisionPageContainer:$provision
        Assert-Offline ($probe.PythonCalls -eq 0 -and $probe.Grants -eq 0) 'existing CU index is reused without ingestion or role changes, even with initial provisioning opt-in'
    }
    $probe.Processed = 2
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive } 'a partially published CU index cannot be reused'
    $probe.Processed = 1
    $probe.MissingReport = $true
    Assert-OfflineThrows { & $configure -NonInteractive } 'full-count success without exact acceptance report cannot reuse partial publication'
    $probe.MissingReport = $false; $probe.Processed = 0
    & $configure -NonInteractive
    Assert-Offline ($probe.PythonCalls -eq 0 -and $probe.Grants -eq 0) 'clean incremental embedding reuse requires exact hash and metadata proof'
    $probe.Processed = 1
    foreach ($fault in @('content', 'duplicate-report', 'duplicate-scan', 'new-execution')) {
        $probe.HashFault = $fault
        Assert-OfflineThrows { & $configure -NonInteractive } 'changed content and repeated page IDs never pass report acceptance'
    }
    $probe.HashFault = ''; $probe.ReadbackChanged = $false; $probe.ResetState = $true
    Assert-OfflineThrows { & $configure -NonInteractive } 'pending reset state prevents saved-index acceptance'
    $probe.ResetState = $false
    $probe.Schema = @{ fields = @($definition.Index.fields | Where-Object { $_.name -cne 'page_number_end' }) }
    & $configure -EnvironmentName 'offline' -NonInteractive
    Assert-Offline ($probe.PythonCalls -eq 0 -and $probe.Grants -eq 0) 'legacy Layout page index is retained without CU configuration or conversion'
    $probe.Rows = @($probe.Rows[0], $probe.Rows[0])
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive } 'legacy same-page fragments cannot be reused'
    $probe.Schema = $definition.Index
    foreach ($rows in @(@(), @(@{ chunk_id = 'range'; parent_id = 'original'; page_number = 1; page_number_end = 2 }))) {
        $probe.Rows = @($rows)
        Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive } 'empty and cross-page indexes fail without destructive fallback'
    }
    $probe.Schema = @{ fields = @($definition.Index.fields | Where-Object { $_.name -cne 'content' }) }
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive } 'incompatible serving schema cannot be reused'
    $probe.Schema = $definition.Index
    $probe.FailRead = $true
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive -ProvisionPageContainer } 'read failures never imply a missing index or permit creation'
    $probe.FailRead = $false; $probe.Missing = $true
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive } 'missing saved index requires explicit initial ingestion consent'
    Assert-Offline ($probe.PythonCalls -eq 0 -and $probe.Grants -eq 0) 'all failed reuse checks leave ingestion and roles untouched'
    & $configure -EnvironmentName 'offline' -NonInteractive -ProvisionPageContainer
    Assert-Offline ($probe.PythonCalls -eq 2 -and $probe.Grants -eq 1 -and $probe.Config.Plan.IndexName -ceq 'test-pdf' -and $probe.Config.ReportPath.EndsWith('test-pdf.json')) 'initial deployment creates only the absent saved index after preflight and scoped provisioning'
    $probe.PythonCalls = 0; $probe.Grants = 0
    & $configure -EnvironmentName 'offline' -NonInteractive -UseProvisionedPageContainer
    Assert-Offline ($probe.PythonCalls -eq 1 -and $probe.Grants -eq 0 -and $probe.Config.ProvisionPageContainer) 'initial ingestion can use an explicitly pre-provisioned owned private container without grants'
    $probe.PythonCalls = 0; $probe.ExitCode = 1
    Assert-OfflineThrows { & $configure -EnvironmentName 'offline' -NonInteractive -ProvisionPageContainer } 'failed initial preflight stops before container creation'
    Assert-Offline ($probe.PythonCalls -eq 1 -and $probe.Grants -eq 0) 'failed preflight never starts ingestion or grants roles'
    $probe.PythonCalls = 0; $probe.ExitCode = 0; $probe.Missing = $false
    & $configure -EnvironmentName 'offline' -NonInteractive -IndexName 'new-pages'
    Assert-Offline ($probe.Config.Plan.IndexName -ceq 'new-pages' -and $savedValues.AZURE_SEARCH_INDEX_NAME -ceq 'test-pdf' -and $probe.Grants -eq 0) 'explicit migration targets a separate index and never changes the saved serving name'
    Assert-OfflineThrows { & $configure -ProvisionPageContainer -UseProvisionedPageContainer } 'contradictory container modes fail before any work'
    $probe.PythonCalls = 0; $probe.Grants = 0
    & $configure -EnvironmentName 'offline' -NonInteractive -ResumePageIngestion -ProbeCUReadiness
    Assert-Offline ($probe.PythonCalls -eq 1 -and $probe.Grants -eq 0 -and $probe.Config.ResumePageIngestion -and $probe.Config.ProvisionPageContainer -and $probe.Config.ProbeCUReadiness) 'resume is explicit, permits a separately opted-in probe and never reprovisions'
    Assert-Offline ($probe.Config.FoundryResourceId.EndsWith('/resourceGroups/test/providers/Microsoft.CognitiveServices/accounts/test') -and $probe.Config.DescriptionModelVersion -ceq '2025-04-14') 'readiness is pinned to selected account and exact version'
    foreach ($incompatible in @('ProvisionPageContainer', 'UseProvisionedPageContainer', 'RawChunks')) {
        $switches = @{ ResumePageIngestion = $true; $incompatible = $true }
        Assert-OfflineThrows { & $configure @switches } 'resume cannot mix with initial provisioning or raw chunks'
    }
    $savedValues.CONTENT_UNDERSTANDING_MODEL_NAME = 'gpt-4.1-mini'
    Assert-OfflineThrows { & $configure -ResumePageIngestion } 'separate CU model without explicit version fails before Python'
    $savedValues.CONTENT_UNDERSTANDING_MODEL_VERSION = '2025-04-14'
    & $configure -ResumePageIngestion
    Assert-Offline ($probe.Config.DescriptionModel -ceq 'gpt-4.1-mini' -and $probe.Config.DescriptionModelVersion -ceq '2025-04-14') 'separate existing CU deployments can supply an explicit version without substitution'
}
& {
    $provisionProbe = @{ Exists = $false; Created = 0; Roles = 0 }
    $provisionValues = $values.Clone()
    $provisionValues.AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000000'
    $provisionValues.AZURE_RESOURCE_GROUP = 'test'
    $provisionValues.AZURE_SEARCH_ENDPOINT = 'https://test.search.windows.net'
    $expectedScope = $values.AZURE_STORAGE_RESOURCE_ID + '/blobServices/default/containers/' + $pageDefinition.ContainerName
    function Invoke-Native { return @{ Output = 'offline-token' } }
    function Invoke-RestMethod {
        param($Uri, $Method, $Headers, $Body)
        Assert-Offline ($Uri -ceq ('https://management.azure.com' + $expectedScope + '?api-version=2023-05-01')) 'container provisioning cannot address the source or account scope'
        if ($Method -eq 'GET') {
            if ($provisionProbe.Exists) { return @{} }
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('missing', [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound))
        }
        $payload = $Body | ConvertFrom-Json
        Assert-Offline ($Headers['If-None-Match'] -ceq '*' -and $payload.properties.publicAccess -ceq 'None' -and $payload.properties.metadata.rag_page_index -ceq $pageDefinition.IndexName) 'new container creation is conditional, private and ownership-marked'
        $provisionProbe.Created++
        return @{}
    }
    function Invoke-AzJson {
        param([string[]]$Arguments, $Operation)
        if ($Arguments[0] -eq 'search') { return @{ identity = @{ principalId = '33333333-3333-3333-3333-333333333333' } } }
        $scopePosition = [Array]::IndexOf($Arguments, '--scope')
        Assert-Offline ($scopePosition -gt 0 -and $Arguments[$scopePosition + 1] -ceq $expectedScope) 'RBAC grants target only the new container'
        Assert-Offline (($Arguments -contains '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1') -or ($Arguments -contains 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')) 'only Reader and Contributor data roles are granted'
        $provisionProbe.Roles++
        return @{}
    }
    $provisionOperator = @{ PrincipalId = '22222222-2222-2222-2222-222222222222'; PrincipalType = 'User' }
    Initialize-PageIngestionContainer $provisionValues $pageDefinition $provisionOperator
    Assert-Offline ($provisionProbe.Created -eq 1 -and $provisionProbe.Roles -eq 2) 'explicit provisioning creates one private container and two limited roles'
    $provisionProbe.Exists = $true
    Assert-OfflineThrows { Initialize-PageIngestionContainer $provisionValues $pageDefinition $provisionOperator } 'existing containers cannot be overwritten by provisioning'
    Assert-Offline ($provisionProbe.Created -eq 1 -and $provisionProbe.Roles -eq 2) 'refused existing container causes no creation or role change'
}
Assert-ContentUnderstandingIndex @{ AcceptedStatus = 404 }
Assert-ContentUnderstandingIndex ([pscustomobject]@{ fields = $definition.Index.fields })
Assert-OfflineThrows { Assert-ContentUnderstandingIndex ([pscustomobject]@{ fields = @(@{ name = 'page_number' }) }) } 'legacy index is retained'
$pageRows = @(
    @{ chunk_id = 'first'; parent_id = 'document-a'; page_number = 1; page_number_end = 1 }
    @{ chunk_id = 'second'; parent_id = 'document-a'; page_number = 2; page_number_end = 2 }
    @{ chunk_id = 'other'; parent_id = 'DOCUMENT-A'; page_number = 1; page_number_end = 1 }
)
Assert-PageChunks $pageRows
Assert-PageChunks @()
foreach ($change in @(@{ page_number_end = 2 }, @{ page_number = 0; page_number_end = 0 }, @{ parent_id = '' }, @{ chunk_id = '' })) {
    $invalid = $pageRows[0].Clone()
    foreach ($key in $change.Keys) { $invalid[$key] = $change[$key] }
    Assert-OfflineThrows { Assert-PageChunks @($invalid) } 'page ingestion rejects invalid metadata and page ranges'
}
$duplicatePage = $pageRows[0].Clone(); $duplicatePage.chunk_id = 'another-chunk'
Assert-OfflineThrows { Assert-PageChunks @($pageRows[0], $duplicatePage) } 'same-page fragments are rejected'
Assert-OfflineThrows { Assert-PageChunks @($pageRows[0], $pageRows[0]) } 'repeated records cannot hide incomplete pagination'
& {
    $pageProbe = @{ Calls = 0; Drift = $false }
    function Invoke-SearchRequest {
        param($Body)
        $pageProbe.Calls++
        Assert-Offline ($Body.select -ceq 'chunk_id,parent_id,page_number,page_number_end') 'page verification retrieves metadata only'
        $count = if ($pageProbe.Drift -and $Body.skip -gt 0) { 1002 } else { 1001 }
        return @{ '@odata.count' = $count; value = @(
            for ($page = $Body.skip + 1; $page -le [Math]::Min(1001, $Body.skip + $Body.top); $page++) {
                @{ chunk_id = "page-$page"; parent_id = 'document'; page_number = $page; page_number_end = $page }
            }
        ) }
    }
    $allPages = @(Get-SearchPageRecords -Values @{} -IndexName 'test-pages')
    Assert-PageChunks $allPages
    Assert-Offline ($allPages.Count -eq 1001 -and $pageProbe.Calls -eq 2) 'verification scans every page beyond the first batch'
    $pageProbe.Drift = $true
    Assert-OfflineThrows { Get-SearchPageRecords -Values @{} -IndexName 'test-pages' } 'changing Search counts fail closed'
}
$searchRequest = ${function:Invoke-SearchRequest}
& {
    function Invoke-Native { return @{ Output = 'offline-token' } }
    function Invoke-RestMethod { param($Uri); return $Uri }
    $requestValues = @{ AZURE_SEARCH_ENDPOINT = 'https://test.search.windows.net'; AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000000' }
    $stableUri = & $searchRequest -Values $requestValues -Path "indexes('test-pdf')"
    $previewUri = & $searchRequest -Values $requestValues -Path "skillsets('test-content')" -ApiVersion '2026-05-01-preview'
    Assert-Offline ($stableUri.EndsWith('?api-version=2026-04-01')) 'other Search callers retain stable API'
    Assert-Offline ($previewUri.EndsWith('?api-version=2026-05-01-preview')) 'image descriptions explicitly use preview API'
}
$json = ConvertTo-Json $definition -Depth 60 -Compress
$roundTrip = ConvertFrom-Json $json -AsHashtable
Assert-Offline ($roundTrip.Index.fields.Count -eq 9) 'page endpoint retained for ingestion verification only'
Assert-Offline ($definition.Index.fields[7].name -ceq 'category' -and $definition.Index.fields[7].filterable -and $definition.Index.fields[7].retrievable -and $definition.Index.fields[7].type -ceq 'Edm.String') 'category is a filterable retrievable string'
Assert-Offline ($definition.Skillset.indexProjections.selectors[0].mappings[5].name -ceq 'category' -and $definition.Skillset.indexProjections.selectors[0].mappings[5].source -ceq '/document/category') 'Blob category metadata is projected into every chunk'
Assert-Offline ($definition.Indexer.fieldMappings[0].sourceFieldName -ceq 'category' -and $definition.Indexer.fieldMappings[0].targetFieldName -ceq 'category' -and $definition.Indexer.fieldMappings[0].mappingFunction.name -ceq 'urlDecode') 'indexer restores the category name before projecting chunks'
Assert-Offline ($definition.Index.fields[0].key -and $definition.Index.fields[0].analyzer -eq 'keyword') 'projection key analyzer'
Assert-Offline ($definition.Index.fields[1].filterable -and $definition.Index.fields[1].name -eq 'parent_id') 'filterable projection parent key'
Assert-Offline ($definition.Skillset.skills[0]['@odata.type'] -ceq '#Microsoft.Skills.Util.ContentUnderstandingSkill') 'Content Understanding extracts enriched text'
Assert-Offline (-not $roundTrip.Skillset.skills[0].ContainsKey('chunkingProperties')) 'no semantic or fixed-size chunking configured'
Assert-Offline ($definition.Skillset.skills[0].modelName -ceq 'gpt-4.1' -and $definition.Skillset.skills[0].modelDeployment -ceq 'image-descriptions') 'image description model explicitly enabled'
Assert-Offline (-not $roundTrip.Skillset.skills[0].ContainsKey('outputFormat') -and -not $roundTrip.Skillset.skills[0].ContainsKey('outputMode')) 'Layout-only options omitted'
Assert-Offline ($definition.Skillset.skills[0].extractionOptions -notcontains 'images') 'no unnecessary image extraction/storage'
Assert-Offline ($definition.Skillset.skills[0].outputs[0].name -ceq 'text_sections' -and $definition.Skillset.skills[0].outputs[0].targetName -ceq 'text_sections') 'Layout page text is available to downstream skills'
Assert-Offline ($definition.Skillset.skills[1].context -ceq '/document/text_sections/*' -and $definition.Skillset.skills[1].inputs[0].source -ceq '/document/text_sections/*/content') 'each PDF page is embedded independently'
Assert-Offline ($definition.Skillset.indexProjections.selectors[0].sourceContext -ceq '/document/text_sections/*' -and $definition.Skillset.indexProjections.selectors[0].mappings[0].source -ceq '/document/text_sections/*/content') 'each PDF page is projected as one search record'
Assert-Offline ($definition.Skillset.skills[0].extractionOptions -contains 'locationMetadata') 'page metadata extraction'
Assert-Offline ($definition.Skillset.skills[0].inputs[0].source -eq '/document/file_data') 'Layout gets original PDF file_data'
Assert-Offline ($definition.Indexer.parameters.configuration.allowSkillsetToReadFileData -and $definition.Indexer.parameters.configuration.dataToExtract -eq 'allMetadata') 'indexer enables file_data without separate text extraction'
Assert-Offline ($definition.Skillset.skills[1].dimensions -eq $definition.Index.fields[6].dimensions) 'index/embedding dimensions match'
Assert-Offline ($definition.Skillset.indexProjections.parameters.projectionMode -eq 'skipIndexingParentDocuments') 'parents not indexed as empty chunks'
Assert-Offline ($definition.Skillset.indexProjections.selectors[0].mappings[3].source -eq '/document/text_sections/*/locationMetadata/pageNumberFrom') 'citation page number projection'
Assert-Offline ($definition.Skillset.indexProjections.selectors[0].mappings[6].source -eq '/document/text_sections/*/locationMetadata/pageNumberTo') 'end page available for page-unit verification'
foreach ($required in @('CONTENT_UNDERSTANDING_MODEL_NAME', 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME')) {
    $missing = $values.Clone(); $missing.Remove($required)
    Assert-OfflineThrows { New-SearchDefinitions $missing } 'missing description model fails before Azure writes'
}
Assert-Offline ($definition.Skillset.cognitiveServices['@odata.type'] -eq '#Microsoft.Azure.Search.AIServicesByIdentity') 'keyless layout billing'
Assert-Offline ($definition.DataSource.credentials.connectionString -eq ('ResourceId=' + $values.AZURE_STORAGE_RESOURCE_ID + ';')) 'managed identity storage connection'
Assert-Offline ($json -notmatch '"apiKey"|"accountKey"|"sasToken"|nativeBlobSoftDeleteDeletionDetectionPolicy') 'no keys/SAS or automatic deletion policy'
Assert-Offline ($null -eq $definition.Indexer.schedule -and $definition.Indexer.parameters.maxFailedItems -eq 0) 'no schedule or silently ignored failed items'
$values.EMBEDDING_DIMENSIONS = '3072'
Assert-OfflineThrows { New-SearchDefinitions $values } 'small model dimensions cannot exceed 1536'
$values.EMBEDDING_DIMENSIONS = '1536'
$values.AZURE_SEARCH_INDEX_NAME = 'unsafe''/name'
Assert-OfflineThrows { New-SearchDefinitions $values } 'Search path injection rejected'
$cutoff = [DateTimeOffset]::Parse('2026-01-01T00:00:00Z')
Assert-Offline ((ConvertTo-IndexerTimestamp $cutoff.UtcDateTime) -eq $cutoff) 'JSON-materialized DateTime preserves UTC instant'
$status = [pscustomobject]@{ lastResult = [pscustomobject]@{ status = 'success'; startTime = '2025-12-31T23:59:00Z' }; executionHistory = @() }
Assert-Offline (@(Get-FreshIndexerResult $status $cutoff).Count -eq 0) 'stale successful lastResult is never accepted'
$status.executionHistory = @([pscustomobject]@{ status = 'inProgress'; startTime = '2026-01-01T00:00:01Z' })
Assert-Offline (@(Get-FreshIndexerResult $status $cutoff).Count -eq 1) 'fresh execution history found'
Assert-Offline (@(Get-FreshIndexerResult $status $cutoff ([DateTimeOffset]::Parse('2026-01-01T00:00:01Z'))).Count -eq 0) 'an existing future-clock result is not a new execution'
$target = @{ AZURE_RESOURCE_GROUP = 'test'; AZURE_LOCATION = 'eastus'; AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000000'; RAG_TARGET_AZURE_RESOURCE_GROUP = 'other' }
Assert-OfflineThrows { Assert-RetainedTarget $target } 'standalone operations refuse a repointed target'

# Exact, independently specified config/environment/parameter contract catches drift.
$expectedMap = [ordered]@{
    environmentName = 'AZURE_ENV_NAME'; resourceGroupName = 'AZURE_RESOURCE_GROUP'; subscriptionId = 'AZURE_SUBSCRIPTION_ID'; location = 'AZURE_LOCATION'
    allowedFrontendIpCidr = 'ALLOWED_FRONTEND_IP_CIDR'; searchSku = 'SEARCH_SKU'; chatModelName = 'CHAT_MODEL_NAME'; chatModelVersion = 'CHAT_MODEL_VERSION'
    chatModelDeploymentName = 'CHAT_MODEL_DEPLOYMENT_NAME'; chatModelSku = 'CHAT_MODEL_SKU'; chatModelCapacity = 'CHAT_MODEL_CAPACITY'
    embeddingModelName = 'EMBEDDING_MODEL_NAME'; embeddingModelVersion = 'EMBEDDING_MODEL_VERSION'; embeddingModelDeploymentName = 'EMBEDDING_MODEL_DEPLOYMENT_NAME'
    embeddingModelCapacity = 'EMBEDDING_MODEL_CAPACITY'; embeddingDimensions = 'EMBEDDING_DIMENSIONS'
    containerMinReplicas = 'CONTAINER_MIN_REPLICAS'; containerMaxReplicas = 'CONTAINER_MAX_REPLICAS'
    storageNetworkAccess = 'STORAGE_NETWORK_ACCESS'
}
Assert-Offline ($script:ConfigEnvironmentMap.Count -eq $expectedMap.Count) 'exact recognized config/environment key count'
foreach ($key in $expectedMap.Keys) { Assert-Offline ($script:ConfigEnvironmentMap[$key] -ceq $expectedMap[$key]) "configuration environment mapping: $key" }
$config = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/environments/poc/config.example.json') -Raw | ConvertFrom-Json -AsHashtable
Assert-Offline (@(Compare-Object @($expectedMap.Keys | Where-Object { $_ -ne 'searchSku' }) @($config.Keys)).Count -eq 0) 'configuration example omits the compatibility-only Search SKU'
$arm = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/main.parameters.json') -Raw | ConvertFrom-Json -AsHashtable
$parameterNames = @{ chatModelDeploymentName = 'chatDeploymentName'; embeddingModelDeploymentName = 'embeddingDeploymentName' }
foreach ($key in $expectedMap.Keys) {
    if ($key -in @('subscriptionId', 'searchSku')) { continue }
    $parameter = if ($parameterNames.ContainsKey($key)) { $parameterNames[$key] } else { $key }
    Assert-Offline ($arm.parameters.Contains($parameter) -and
        [string]$arm.parameters[$parameter].value -cmatch ('^\$\{' + [regex]::Escape($expectedMap[$key]) + '(=[^}]*)?\}$')) "ARM environment substitution: $key"
}
foreach ($service in @('backend', 'frontend')) {
    Assert-Offline ($arm.parameters[$service + 'ImageName'].value -ceq ('${SERVICE_' + $service.ToUpperInvariant() + '_IMAGE_NAME=}')) 'image parameter supports explicit empty bootstrap state'
    $serviceText = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot "infra/modules/container-apps/$service.bicep") -Raw
    $expectedPort = if ($service -eq 'backend') { '8000' } else { '8080' }
    Assert-Offline ($serviceText -match ('var port = bootstrap \? 80 : ' + $expectedPort) -and
        $serviceText.Contains("'mcr.microsoft.com/k8se/quickstart:latest'")) 'image/placeholder ports match live recovery contract'
}
Assert-Offline (-not $arm.parameters.Contains('searchSku') -and -not $arm.parameters.Contains('searchIndexName')) 'default ARM deployment accepts no Search provisioning settings'
foreach ($relative in @('infra/modules/ai-search/main.bicep')) {
    $bicepText = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot $relative) -Raw
    $skuBlock = [regex]::Match($bicepText, '@allowed\(\[(?<skus>[^\]]+)\]\)\s*param (?:searchSku|sku) string')
    Assert-Offline $skuBlock.Success 'Search SKU allowed decorator is present'
    $allowed = @([regex]::Matches($skuBlock.Groups['skus'].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
    Assert-Offline (@(Compare-Object $script:AllowedSearchSkus $allowed -CaseSensitive).Count -eq 0) 'script Search SKU validation exactly matches infrastructure'
}
$naming = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/naming.bicep') -Raw
Assert-Offline ($naming.Contains("backend: 'ca-backend-" + '${token}' + "'") -and
    $naming.Contains("frontend: 'ca-frontend-" + '${token}' + "'") -and $naming.Contains("registry: 'acr" + '${token}' + "'")) 'recovery resource-name patterns match deterministic Bicep naming'
$storageText = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'infra/modules/storage/main.bicep') -Raw
Assert-Offline ($storageText -match 'operatorNetwork!\.cidr >= 31 \? operatorNetwork!\.network' -and
    $storageText -match 'operatorNetwork!\.cidr == 31' -and $storageText -match 'value: operatorNetwork!\.broadcast') 'firewall regression follows Bicep two-host /31 expansion'

$deployText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../deploy.ps1') -Raw
$tokens = $null; $parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($deployText, [ref]$tokens, [ref]$parseErrors)
Assert-Offline (@($parseErrors).Count -eq 0) 'deployment source parses before its safety gates are inspected'
$deployCommands = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
$toolPreflights = @($deployCommands | Where-Object { $_.GetCommandName() -eq 'Get-AzdBicepToolPath' })
Assert-Offline ($toolPreflights.Count -eq 1) 'deployment has exactly one explicit early Bicep tool-path preflight'
$preflightStatement = $toolPreflights[0].Parent
while ($null -ne $preflightStatement.Parent -and $preflightStatement.Parent -ne $ast.EndBlock) { $preflightStatement = $preflightStatement.Parent }
Assert-Offline ($preflightStatement.Parent -eq $ast.EndBlock -and
    $preflightStatement -is [Management.Automation.Language.AssignmentStatementAst] -and
    $preflightStatement.Extent.Text -cmatch '^\$null\s*=\s*Get-AzdBicepToolPath\s*$') 'Bicep preflight is unconditional and fail-closed, not hidden in a conditional, catch or function'
$earlyBoundaries = @($deployCommands | Where-Object { $_.GetCommandName() -in @('Get-AzdEnvironments', 'Get-AzdValues',
    'Assert-Operator', 'Invoke-AzJson', 'Invoke-Azd', 'Assert-ProvidersRegistered', 'Assert-DeploymentPermissions', 'Set-AzdValue', 'Get-LiveProvisionImageSettings') })
Assert-Offline (@($earlyBoundaries | Where-Object { $_.GetCommandName() -eq 'Get-AzdEnvironments' }).Count -eq 1) 'preflight order includes the real environment enumeration call'
foreach ($boundary in $earlyBoundaries) {
    Assert-Offline ($toolPreflights[0].Extent.EndOffset -lt $boundary.Extent.StartOffset) 'tool preflight precedes environment reads, Azure checks/changes and provider registration'
}
$provisionCalls = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and
    $node.GetCommandName() -eq 'Invoke-Azd' -and $node.Extent.Text -match "@\('provision'" }, $true))
Assert-Offline ($provisionCalls.Count -eq 1) 'one and only one azd provision invocation'
Assert-Offline ($deployText -notmatch "@\('up'|@\('acr',\s*'build'|@\('provider',\s*'(?:un)?register'|@\('config',\s*'set'") 'no double provisioning, separate image build, inline provider registration/unregistration or global auth mutation'
$inlineProviderWrites = @(foreach ($command in $deployCommands) {
    $words = @($command.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] }, $true) |
        ForEach-Object { $_.Value })
    if ($words -contains 'provider' -and ($words -contains 'register' -or $words -contains 'unregister')) { $command }
})
Assert-Offline ($inlineProviderWrites.Count -eq 0) 'deploy contains no direct provider write, including raw az or differently quoted native argument arrays; only the shared opt-in helper may register'
$registerParameters = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'RegisterProviders' })
Assert-Offline ($registerParameters.Count -eq 1) 'deployment exposes exactly one explicit RegisterProviders parameter'
Assert-Offline ($registerParameters[0].StaticType -eq [switch] -and $null -eq $registerParameters[0].DefaultValue) 'RegisterProviders is a switch with no default expression, never enabled by default'
$providerCalls = @($deployCommands | Where-Object { $_.GetCommandName() -eq 'Assert-ProvidersRegistered' })
$registrationCalls = @($providerCalls | Where-Object {
    @($_.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'RegisterMissing' }).Count -gt 0
})
Assert-Offline ($providerCalls.Count -eq 2 -and $registrationCalls.Count -eq 1) 'deploy retains one read-only provider check and exactly one actual shared registration call'
$registrationCall = $registrationCalls[0]
$registerMissingParameter = @($registrationCall.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'RegisterMissing' })
Assert-Offline ($null -eq $registerMissingParameter[0].Argument -and
    $registrationCall.Extent.Text -match '(?:-SubscriptionId\s+)?\$values\.AZURE_SUBSCRIPTION_ID(?:\s|$)') 'actual helper call enables RegisterMissing for the selected subscription'
$registrationGate = $registrationCall.Parent
while ($null -ne $registrationGate -and $registrationGate -isnot [Management.Automation.Language.IfStatementAst]) { $registrationGate = $registrationGate.Parent }
Assert-Offline ($null -ne $registrationGate -and $registrationGate.Clauses.Count -eq 1 -and
    $registrationGate.Clauses[0].Item1.Extent.Text -cmatch '^\s*\$RegisterProviders\s*$' -and $null -eq $registrationGate.ElseClause -and
    $registrationCall.Extent.StartOffset -gt $registrationGate.Clauses[0].Item2.Extent.StartOffset -and
    $registrationCall.Extent.EndOffset -lt $registrationGate.Clauses[0].Item2.Extent.EndOffset) 'registration is inside the positive if ($RegisterProviders) body, not unconditional, negated or in an else branch'
$readOnlyCall = @($providerCalls | Where-Object { $_.Extent.StartOffset -ne $registrationCall.Extent.StartOffset })[0]
$readOnlyGate = $readOnlyCall.Parent
while ($null -ne $readOnlyGate -and $readOnlyGate -isnot [Management.Automation.Language.IfStatementAst]) { $readOnlyGate = $readOnlyGate.Parent }
Assert-Offline ($null -ne $readOnlyGate -and $readOnlyGate.Clauses.Count -eq 1 -and
    $readOnlyGate.Clauses[0].Item1.Extent.Text -cmatch '^\s*-not\s+\$RegisterProviders\s*$' -and
    $readOnlyCall.Extent.StartOffset -gt $readOnlyGate.Clauses[0].Item2.Extent.StartOffset -and
    $readOnlyCall.Extent.EndOffset -lt $readOnlyGate.Clauses[0].Item2.Extent.EndOffset) 'default deployment still calls the read-only provider guard when opt-in is absent'
$permissionCalls = @($deployCommands | Where-Object { $_.GetCommandName() -eq 'Assert-DeploymentPermissions' })
$modelConfirmations = @($deployCommands | Where-Object { $_.GetCommandName() -eq 'Read-RequiredInput' -and $_.Extent.Text -cmatch 'MODELS VERIFIED' })
Assert-Offline ($permissionCalls.Count -eq 1 -and $modelConfirmations.Count -eq 1) 'registration ordering is measured against actual permission and model-confirmation calls, not comments'
$modelGate = $modelConfirmations[0].Parent
while ($null -ne $modelGate -and $modelGate -isnot [Management.Automation.Language.IfStatementAst]) { $modelGate = $modelGate.Parent }
Assert-Offline ($null -ne $modelGate -and $modelGate.Clauses[0].Item1.Extent.Text -cmatch "-cne\s*'MODELS VERIFIED'" -and
    @($modelGate.Clauses[0].Item2.FindAll({ param($node) $node -is [Management.Automation.Language.ThrowStatementAst] }, $true)).Count -gt 0) 'MODELS VERIFIED remains a fail-closed confirmation gate before subscription writes'
$environmentNewCalls = @($deployCommands | Where-Object { $_.GetCommandName() -eq 'Invoke-Azd' -and $_.Extent.Text -match "@\('env',\s*'new'" })
Assert-Offline ($environmentNewCalls.Count -eq 1 -and
    $registrationGate.Extent.StartOffset -gt $permissionCalls[0].Extent.EndOffset -and
    $registrationGate.Extent.StartOffset -gt $modelGate.Extent.EndOffset -and
    $registrationGate.Extent.EndOffset -lt $environmentNewCalls[0].Extent.StartOffset -and
    $registrationGate.Extent.EndOffset -lt $provisionCalls[0].Extent.StartOffset) 'opt-in registration follows permission and completed model-confirmation gates and precedes azd env new and provision'
Assert-Offline ($deployText.IndexOf('Get-LiveProvisionImageSettings', [StringComparison]::Ordinal) -lt $deployText.IndexOf("@('provision'", [StringComparison]::Ordinal) -and
    $deployText.IndexOf('foreach ($name in $values.Keys) { Set-AzdValue', [StringComparison]::Ordinal) -lt $deployText.IndexOf("@('provision'", [StringComparison]::Ordinal)) 'recovered live images are stored in azd before provision'
Assert-Offline ($deployText -notmatch 'src\.configure_agent|RAG_AGENT_CONFIG_HASH|agent_reference') 'hybrid-only deployment never configures a legacy Agent'
$validateText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../validate.ps1') -Raw
Assert-Offline ($validateText.Contains("@('-m', 'ruff', 'format', '--check', '--no-cache', 'src', 'tests')")) 'backend format validation is check-only'
Assert-Offline ($validateText.Contains('$compiler = Get-BicepCompiler') -and
    $validateText.Contains('-Command $compiler -Arguments @(''--version'')') -and
    $validateText.Contains('@(''build'', (Join-Path $script:RepositoryRoot ''infra/main.bicep''), ''--stdout'')') -and
    $validateText -notmatch "@\('bicep',\s*'(install|upgrade|build|version)'") 'Bicep validation calls only the preexisting executable, never a CLI bootstrap'
$uploadText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../upload-documents.ps1') -Raw
Assert-Offline ($uploadText.Contains('Get-RelativePdfKey $file.FullName') -and $uploadText.Contains('New-PdfUploadPlan -Sha256 $sha -EnvironmentName $environment')) 'uploader uses tested stable-key/hash/environment policy'
$searchDeployCalls = @($deployCommands | Where-Object { $_.Extent.Text -match "Join-Path.+?'configure-search.ps1'" })
Assert-Offline ($ast.ParamBlock.Parameters.Name.VariablePath.UserPath -contains 'ProvisionPageContainer') 'obsolete ingestion switch is retained for explicit rejection, not silently rebound'
Assert-Offline ($searchDeployCalls.Count -eq 0 -and $deployText -notmatch 'Get-LocalPdfFiles|upload-documents\.ps1|import pypdf') 'shopping deployment never requires PDFs, uploads or configures a Search pipeline'
$orderedStages = @("@('provision'", "@('deploy', '--all'", 'Assert-DeployedApplications $values')
$last = -1
foreach ($stage in $orderedStages) {
    $position = $deployText.IndexOf($stage, [StringComparison]::Ordinal)
    Assert-Offline ($position -gt $last) "deployment stage order: $stage"
    $last = $position
}
foreach ($alias in @('destroy.ps1')) {
    $text = Get-Content -LiteralPath (Join-Path $PSScriptRoot "../$alias") -Raw
    Assert-Offline ($text -match "'teardown.ps1'\) @PSBoundParameters" -and $text -notmatch 'Confirm:\$false|group.+delete|azd.+down') "alias preserves all teardown gates: $alias"
}
Write-Host "Offline scripts tests passed: $testCount assertions. No CLI/network calls or files written."