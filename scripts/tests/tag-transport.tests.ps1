#requires -Version 7.0
<#
Offline resource-group tag transport regressions. Read only the real azd parameter
mapping, then use synthetic tags and in-memory .NET UTF-8/Base64/JSON operations.
No deployment script is imported or executed; no process, Azure, azd lifecycle,
network, environment mutation, dependency installation or file write is performed.
Encoder integration into deploy.ps1 belongs to the deployment sandbox suite.
#>
[CmdletBinding()]
param()

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $tagTransportTestState = @{ Cases = 0; Assertions = 0 }
    $tagTransportRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
    $tagTransportMappingText = [IO.File]::ReadAllText((Join-Path $tagTransportRoot 'infra/main.parameters.json'), [Text.Encoding]::UTF8)
    $tagTransportMappings = ($tagTransportMappingText | ConvertFrom-Json -AsHashtable).parameters

    function Assert-TagTransport {
        param([bool]$Condition, [string]$Label)
        $tagTransportTestState.Assertions++
        if (-not $Condition) { throw "Tag transport assertion failed: $Label" }
    }

    function Invoke-TagTransportScalarSubstitution {
        param([System.Collections.IDictionary]$Mapping, [hashtable]$Environment)
        # Match azd 1.35.1 / 1.37.0 BicepProvider.loadParameters string Path B:
        # json.Marshal(param) -> envsubst.Eval(JSON text) -> json.Unmarshal.
        # This is intentionally NOT substitution into an already parsed value,
        # nor a general envsubst implementation: only repo ${NAME[=default]}.
        $tagTransportSerialized = ConvertTo-Json -InputObject $Mapping -Compress -Depth 10
        $tagTransportReplaced = [regex]::Replace($tagTransportSerialized,
            '\$\{([A-Z_][A-Z0-9_]*)(?:=([^}]*))?\}', [Text.RegularExpressions.MatchEvaluator]{
                param($tagTransportMatch)
                $tagTransportName = $tagTransportMatch.Groups[1].Value
                if ($Environment.ContainsKey($tagTransportName) -and [string]$Environment[$tagTransportName] -cne '') {
                    return [string]$Environment[$tagTransportName]
                }
                return $tagTransportMatch.Groups[2].Value
            })
        return ConvertFrom-Json -InputObject $tagTransportReplaced -AsHashtable
    }

    function Resolve-TagTransportMappings {
        param([hashtable]$Environment)
        $tagTransportResolved = @{}
        foreach ($tagTransportParameter in $tagTransportMappings.Keys) {
            $tagTransportResolved[$tagTransportParameter] = Invoke-TagTransportScalarSubstitution `
                -Mapping $tagTransportMappings[$tagTransportParameter] -Environment $Environment
        }
        return $tagTransportResolved
    }

    function Assert-TagTransportTagsEqual {
        param([System.Collections.IDictionary]$Actual, [System.Collections.IDictionary]$Expected)
        Assert-TagTransport ($Actual.Count -eq $Expected.Count) 'decoded tags have the exact caller key count'
        foreach ($tagTransportExpectedKey in $Expected.Keys) {
            Assert-TagTransport ($tagTransportExpectedKey -cin $Actual.Keys) 'caller key spelling is preserved'
            Assert-TagTransport ($Actual[$tagTransportExpectedKey] -ceq $Expected[$tagTransportExpectedKey]) 'caller string value is preserved exactly'
        }
    }

    $tagTransportTestState.Cases++
    Assert-TagTransport ($tagTransportMappings.ContainsKey('resourceGroupTagsBase64')) 'azd maps the new transport'
    Assert-TagTransport ($tagTransportMappings.resourceGroupTagsBase64.value -ceq '${RESOURCE_GROUP_TAGS_BASE64=}') 'Base64 mapping has the exact empty-default environment expression'
    Assert-TagTransport (-not $tagTransportMappings.ContainsKey('resourceGroupTagsJson')) 'legacy raw JSON is not an azd mapping'
    Assert-TagTransport (-not $tagTransportMappingText.Contains('RESOURCE_GROUP_TAGS_JSON')) 'no raw tag environment placeholder survives anywhere in the mapping file'

    $tagTransportLegacyMapping = @{ value = '${RESOURCE_GROUP_TAGS_JSON=}' }
    $tagTransportTestState.Cases++
    $tagTransportLegacyEmpty = Invoke-TagTransportScalarSubstitution $tagTransportLegacyMapping @{ RESOURCE_GROUP_TAGS_JSON = '{}' }
    Assert-TagTransport ($tagTransportLegacyEmpty.value -ceq '{}') 'old empty-object transport explains first-provision success'
    $tagTransportLegacyRejected = $false
    try {
        $null = Invoke-TagTransportScalarSubstitution $tagTransportLegacyMapping @{ RESOURCE_GROUP_TAGS_JSON = '{"CostCenter":"shared"}' }
    }
    catch [ArgumentException] { $tagTransportLegacyRejected = $true }
    Assert-TagTransport $tagTransportLegacyRejected 'old nonempty raw JSON breaks the JSON parse after textual replacement'

    foreach ($tagTransportEnvironment in @(
        @{},
        @{ RESOURCE_GROUP_TAGS_BASE64 = '' },
        @{ RESOURCE_GROUP_TAGS_JSON = 'stale "invalid raw JSON' },
        @{ RESOURCE_GROUP_TAGS_BASE64 = ''; RESOURCE_GROUP_TAGS_JSON = "stale `"invalid`nraw JSON" }
    )) {
        $tagTransportTestState.Cases++
        $tagTransportUnsetResolved = Resolve-TagTransportMappings $tagTransportEnvironment
        Assert-TagTransport ($tagTransportUnsetResolved.resourceGroupTagsBase64.value -ceq '') 'unset/empty transport remains an empty string, including with stale raw JSON'
        Assert-TagTransport (-not $tagTransportUnsetResolved.ContainsKey('resourceGroupTagsJson')) 'stale raw environment data is never substituted'
    }

    $tagTransportFixtures = @(
        [ordered]@{},
        [ordered]@{ CostCenter = 'shared'; Owner = 'retained' },
        [ordered]@{ 'azd-env-name' = 'previous'; 'pdf-rag-template' = 'false'; DeploymentId = 'previous-id'; CostCenter = 'shared' },
        [ordered]@{
            'quote"key' = 'say "hello", then \continue'
            Path = 'C:\shared\tags\'
            Lines = "first`nsecond`r`nthird`tend"
            Unicode = "日本語・café・🛒・e$([char]0x0301)"
            Empty = ''
            Literal = '${RESOURCE_GROUP_TAGS_JSON=},$1,},="'
        }
    )
    foreach ($tagTransportFixture in $tagTransportFixtures) {
        foreach ($tagTransportCompress in @($true, $false)) {
            $tagTransportTestState.Cases++
            $tagTransportRaw = ConvertTo-Json -InputObject $tagTransportFixture -Depth 10 -Compress:$tagTransportCompress
            $tagTransportOriginalBytes = [Text.Encoding]::UTF8.GetBytes($tagTransportRaw)
            $tagTransportEncoded = [Convert]::ToBase64String($tagTransportOriginalBytes)
            Assert-TagTransport ($tagTransportEncoded -cmatch '\A[A-Za-z0-9+/]+={0,2}\z') 'transport is single-line JSON-safe Base64'
            if ($tagTransportFixture.Count -eq 0) {
                Assert-TagTransport ($tagTransportEncoded -ceq 'e30=') 'empty object has the canonical nonempty transport value'
            }
            $tagTransportResolved = Resolve-TagTransportMappings @{
                RESOURCE_GROUP_TAGS_BASE64 = $tagTransportEncoded
                RESOURCE_GROUP_TAGS_JSON = "stale `"invalid\raw`nJSON"
            }
            Assert-TagTransport ($tagTransportResolved.resourceGroupTagsBase64.value -ceq $tagTransportEncoded) 'actual azd scalar mapping substitutes and reparses Base64 without escaping or corruption'
            Assert-TagTransport (-not $tagTransportResolved.ContainsKey('resourceGroupTagsJson')) 'poisoned old raw JSON does not participate in resolving any parameter'
            $tagTransportDecodedBytes = [Convert]::FromBase64String($tagTransportResolved.resourceGroupTagsBase64.value)
            Assert-TagTransport ([Convert]::ToHexString($tagTransportDecodedBytes) -ceq [Convert]::ToHexString($tagTransportOriginalBytes)) 'all UTF-8 bytes survive parameter JSON substitution exactly'
            $tagTransportDecoded = [Text.UTF8Encoding]::new($false, $true).GetString($tagTransportDecodedBytes)
            Assert-TagTransport ($tagTransportDecoded -ceq $tagTransportRaw) 'decoded JSON text preserves formatting as well as special characters'
            $tagTransportDecodedTags = ConvertFrom-Json -InputObject $tagTransportDecoded -AsHashtable
            Assert-TagTransportTagsEqual $tagTransportDecodedTags $tagTransportFixture
        }
    }

    Write-Host "Tag transport offline regressions: $($tagTransportTestState.Cases) cases, $($tagTransportTestState.Assertions) assertions passed; 0 failures. No Azure/azd process, network or file writes."
}