#requires -Version 7.0
<#
.SYNOPSIS
Offline workflow retry/security regressions; no compiler, processes, HTTP or disk writes.
.DESCRIPTION
Reads production YAML without modifying it. Extracts exact labelled steps by indentation,
parses every run block, and allowlists commands before executing ready/config/validation and mocked deployment
wiring in a command-empty runspace. Environment, REST, file entries/content and output appends use
synthetic fixtures. The two exact dot-sources load only the real configuration reader/map and auth validator;
authentication, installation and real deployment are never executed. All streams are
captured, failure labels are fixed, and process environment presence/values are restored.
#>
[CmdletBinding()]
param()

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $workflowRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
    $workflowText = [IO.File]::ReadAllText((Join-Path $workflowRoot '.github/workflows/deploy-rag.yml')).Replace("`r`n", "`n")
    $workflowTests = @{ Assertions = 0; Cases = 0; Parsed = 0; Failures = [Collections.Generic.List[string]]::new() }
    function Assert-Workflow {
        param([bool]$Condition, [string]$Label)
        $workflowTests.Assertions++
        if (-not $Condition) { throw [InvalidOperationException]::new($Label) }
    }
    function Invoke-WorkflowCase {
        param([string]$Label, [scriptblock]$Action)
        $workflowTests.Cases++
        try {
            $workflowCaseOutput = @(& $Action *>&1)
            Assert-Workflow ($workflowCaseOutput.Count -eq 0) 'unexpected case output'
        }
        catch { $workflowTests.Failures.Add($Label) } # Never render fixture values or raw exceptions.
    }
    function Get-WorkflowStep {
        param([string]$Label)
        $workflowStepMatches = [regex]::Matches($workflowText,
            '(?m)^      - name: ' + [regex]::Escape($Label) + '\n(?<body>(?:(?!^      - name: )[^\n]*(?:\n|\z))*)')
        if ($workflowStepMatches.Count -ne 1) { throw 'Expected exactly one labelled workflow step.' }
        return $workflowStepMatches[0]
    }
    function Get-WorkflowRun {
        param([string]$Step)
        $workflowRunMatches = [regex]::Matches($Step, '(?m)^        run: \|\n(?<body>(?:^          [^\n]*(?:\n|\z)|^\n)+)')
        if ($workflowRunMatches.Count -ne 1) { throw 'Expected exactly one indented run block.' }
        return [regex]::Replace($workflowRunMatches[0].Groups['body'].Value, '(?m)^          ', '')
    }
    function Get-WorkflowAst {
        param([string]$Source)
        $workflowTokens = $null; $workflowErrors = $null
        $workflowAst = [Management.Automation.Language.Parser]::ParseInput($Source, [ref]$workflowTokens, [ref]$workflowErrors)
        if ($workflowErrors.Count) { throw 'Workflow PowerShell parse failed.' }
        return $workflowAst
    }
    function Assert-WorkflowCommands {
        param([string]$Source, [string[]]$Allowed)
        $workflowAst = Get-WorkflowAst $Source
        foreach ($workflowCommand in $workflowAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true)) {
            $workflowCommandName = $workflowCommand.GetCommandName()
            if (-not $workflowCommandName -or $workflowCommandName -cnotin $Allowed -or
                $workflowCommand.InvocationOperator -eq [Management.Automation.Language.TokenKind]::Ampersand) {
                throw 'Workflow command is outside the offline allowlist.'
            }
            if ($workflowCommand.InvocationOperator -eq [Management.Automation.Language.TokenKind]::Dot -and
                $workflowCommand.Extent.Text -cnotin @('. ./scripts/common.ps1', '. ./scripts/deploy-config.ps1')) {
                throw 'Unexpected workflow dot-source.'
            }
        }
        foreach ($workflowRedirect in $workflowAst.FindAll({ param($node) $node -is [Management.Automation.Language.FileRedirectionAst] }, $true)) {
            if (-not $workflowRedirect.Append -or $workflowRedirect.Location.Extent.Text -cne '$env:GITHUB_OUTPUT') {
                throw 'Only the mocked GitHub output append boundary is permitted.'
            }
        }
    }

    $workflowReadyStep = Get-WorkflowStep 'Validate manual retry inputs before artifact download'
    $workflowDownload = Get-WorkflowStep 'Download the prior resolved configuration for an explicit retry'
    $workflowConfigStep = Get-WorkflowStep 'Select deployment configuration without generating names'
    $workflowValidationStep = Get-WorkflowStep 'Validate deployment configuration and required secrets'
    $workflowDeployStep = Get-WorkflowStep 'Deploy Benefit Search'
    $workflowUpload = Get-WorkflowStep 'Retain non-secret resolved deployment configuration'
    $workflowReady = Get-WorkflowRun $workflowReadyStep.Value
    $workflowSelection = Get-WorkflowRun $workflowConfigStep.Value
    $workflowValidation = Get-WorkflowRun $workflowValidationStep.Value
    $workflowDeployment = Get-WorkflowRun $workflowDeployStep.Value
    Assert-WorkflowCommands $workflowReady @('Invoke-RestMethod', 'Test-Path', 'Get-Item', 'Get-ChildItem')
    Assert-WorkflowCommands $workflowSelection @('Get-ChildItem', 'Get-Content', 'ConvertFrom-Json',
        './scripts/common.ps1', './scripts/deploy-config.ps1', 'Read-DeploymentConfig')
    Assert-WorkflowCommands $workflowValidation @('Get-Content', 'ConvertFrom-Json',
        './scripts/common.ps1', 'Assert-FrontendBasicAuthSecret')
    Assert-WorkflowCommands $workflowDeployment @('pwsh')

    # Read only definitions needed by Read-DeploymentConfig, never dot-source production scripts.
    $workflowCommonAst = Get-WorkflowAst ([IO.File]::ReadAllText((Join-Path $workflowRoot 'scripts/common.ps1')))
    $workflowMap = @($workflowCommonAst.FindAll({ param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:ConfigEnvironmentMap'
    }, $true))
    if ($workflowMap.Count -ne 1) { throw 'Expected one configuration environment map.' }
    Assert-WorkflowCommands $workflowMap[0].Extent.Text @()
    $workflowConfigAst = Get-WorkflowAst ([IO.File]::ReadAllText((Join-Path $workflowRoot 'scripts/deploy-config.ps1')))
    $workflowHelpers = @($workflowMap[0].Extent.Text)
    $workflowAuthDefinitions = @($workflowCommonAst.FindAll({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Assert-FrontendBasicAuthSecret'
    }, $true))
    if ($workflowAuthDefinitions.Count -ne 1) { throw 'Expected one pure frontend credential validator.' }
    Assert-WorkflowCommands $workflowAuthDefinitions[0].Extent.Text @()
    $workflowHelpers += $workflowAuthDefinitions[0].Extent.Text
    foreach ($workflowHelperName in @('Get-DeploymentFileEnvironmentMap', 'Read-DeploymentConfig')) {
        $workflowDefinitions = @($workflowConfigAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $workflowHelperName
        }, $true))
        if ($workflowDefinitions.Count -ne 1) { throw 'Expected one pure configuration helper.' }
        Assert-WorkflowCommands $workflowDefinitions[0].Extent.Text @('Join-Path', 'Get-Content', 'Get-DeploymentFileEnvironmentMap')
        $workflowHelpers += $workflowDefinitions[0].Extent.Text.Replace('function Read-DeploymentConfig {', 'function Read-WorkflowRealConfig {')
    }
    # Replace only the AST-checked literal import boundaries, not the selection logic.
    $workflowSelection = $workflowSelection.Replace('. ./scripts/common.ps1', 'Import-WorkflowFixture common').
        Replace('. ./scripts/deploy-config.ps1', 'Import-WorkflowFixture deploy-config')
    $workflowValidation = $workflowValidation.Replace('. ./scripts/common.ps1', 'Import-WorkflowFixture common')

    $workflowSandbox = @'
param($Fixture, $Source, $Helpers)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:WorkflowFixture = $Fixture
$script:RepositoryRoot = $Fixture.Root
function Stop-WorkflowBoundary {
    $script:WorkflowFixture.Violations++
    throw 'Forbidden offline workflow boundary.'
}
function pwsh {
    if (-not $Fixture.AllowDeployment) { Stop-WorkflowBoundary }
    $Fixture.DeployCalls.Add(@($args))
    $global:LASTEXITCODE = $Fixture.DeployExit
}
function Invoke-RestMethod {
    [CmdletBinding()]
    param([uri]$Uri, [string]$Method, [hashtable]$Headers, [int]$MaximumRedirection, [int]$TimeoutSec)
    $script:WorkflowFixture.Requests++
    $script:WorkflowFixture.HeaderReference = $Headers
    if ($Uri.AbsoluteUri -cne 'https://api.example.invalid/repos/offline/rag/actions/runs/123/attempts/2' -or
        $Method -cne 'Get' -or $Headers.Count -ne 3 -or
        $Headers.Authorization -cne ('Bearer ' + $Fixture.Token) -or
        $Headers.Accept -cne 'application/vnd.github+json' -or $Headers['X-GitHub-Api-Version'] -cne '2022-11-28' -or
        $MaximumRedirection -ne 0 -or $TimeoutSec -ne 60 -or
        -not $PSBoundParameters.ContainsKey('Verbose') -or $PSBoundParameters.Verbose -or
        -not $PSBoundParameters.ContainsKey('Debug') -or $PSBoundParameters.Debug -or
        [string]$PSBoundParameters.ErrorAction -cne 'Stop') { Stop-WorkflowBoundary }
    if ($Fixture.RestFailure) { throw ('HTTP 302 ' + $Fixture.Token + ' SYNTHETIC-PRIVATE-RESPONSE') }
    return ,$Fixture.Producer
}
function Test-Path {
    param([string]$LiteralPath)
    if ($LiteralPath -cnotin @('./config', './config/resolved', './config/resolved/retry')) { Stop-WorkflowBoundary }
    return $true
}
function Get-Item {
    param([string]$LiteralPath, [switch]$Force)
    if (-not $Force -or $LiteralPath -cnotin @('./config', './config/resolved', './config/resolved/retry')) { Stop-WorkflowBoundary }
    return [pscustomobject]@{ PSIsContainer = -not $Fixture.DestinationFile; Attributes = $Fixture.DestinationAttributes }
}
function Get-ChildItem {
    [CmdletBinding()]
    param([string]$LiteralPath, [switch]$Force)
    if ($LiteralPath -cne './config/resolved/retry' -or -not $Force) { Stop-WorkflowBoundary }
    if ($Fixture.MissingDirectory) { throw 'Synthetic missing directory.' }
    return $Fixture.Entries
}
function Get-Content {
    [CmdletBinding()]
    param([string]$LiteralPath, [switch]$Raw)
    $script:WorkflowFixture.Reads++
    if (-not $Raw -or $LiteralPath -cne $Fixture.FilePath) { Stop-WorkflowBoundary }
    return $Fixture.Json
}
function Import-WorkflowFixture {
    param([string]$Name)
    $script:WorkflowFixture.Imports.Add($Name)
    if ($Name -cnotin @('common', 'deploy-config')) { Stop-WorkflowBoundary }
}
function Read-DeploymentConfig {
    param([string]$Path)
    $script:WorkflowFixture.Loads++
    $script:WorkflowFixture.Loaded = Read-WorkflowRealConfig -Path $Path
    return $script:WorkflowFixture.Loaded
}
function Add-Content {
    param([string]$LiteralPath, [string]$Value)
    if ($LiteralPath -cne $Fixture.OutputPath -or $Value -cnotin $Fixture.ExpectedOutputs) { Stop-WorkflowBoundary }
    $script:WorkflowFixture.Outputs.Add($Value)
}
function Out-File {
    # PowerShell implements the workflow's >> operator via Out-File -Append.
    [CmdletBinding()]
    param([string]$FilePath, [switch]$Append, [Parameter(ValueFromPipeline)]$InputObject)
    process {
        if (-not $Append) { Stop-WorkflowBoundary }
        Add-Content -LiteralPath $FilePath -Value ([string]$InputObject)
    }
}
. ([scriptblock]::Create($Helpers))
$workflowFailure = ''
try { & ([scriptblock]::Create($Source)) *>&1 | ForEach-Object { $Fixture.Streams.Add([string]$_) } }
catch { $workflowFailure = $_.Exception.Message }
[pscustomobject]@{ Failure = $workflowFailure; Fixture = $Fixture }
'@
    function New-WorkflowFixture {
        $workflowFixturePath = Join-Path $workflowRoot '__workflow_fixture_never_created__/env-1234abcd-resolved.json'
        return @{
            Root = $workflowRoot; Token = 'SYNTHETIC-GH-TOKEN-NEVER-PRINT'; RestFailure = $false
            Producer = @{ repository = @{ full_name = 'offline/rag' }; head_repository = @{ full_name = 'offline/rag' }
                event = 'workflow_dispatch'; path = '.github/workflows/deploy-rag.yml'; head_branch = 'main'
                id = 123; run_attempt = 2; status = 'completed'; conclusion = 'failure' }
            Environment = @{ RAG_RESOLVED_CONFIG_RUN_ID = '123'; RAG_RESOLVED_CONFIG_RUN_ATTEMPT = '2'
                RAG_DEPLOY_CONFIG = $workflowFixturePath
                GITHUB_REPOSITORY = 'offline/rag'; GITHUB_REF_NAME = 'main'; GITHUB_API_URL = 'https://api.example.invalid'
                GH_TOKEN = 'SYNTHETIC-GH-TOKEN-NEVER-PRINT'; GITHUB_OUTPUT = 'workflow-fixture-output-never-created'
                AZURE_CLIENT_ID = '22222222-3333-4444-8555-666666666666'
                AZURE_TENANT_ID = '33333333-4444-4555-8666-777777777777'
                AZURE_SUBSCRIPTION_ID = '11111111-2222-4333-8444-555555555555'
                FRONTEND_BASIC_AUTH_SECRET = 'fixture:$2b$12$' + ('A' * 53) }
            Entries = @(); MissingDirectory = $false; DestinationFile = $false; DestinationAttributes = [IO.FileAttributes]::Directory
            FilePath = $workflowFixturePath; OutputPath = 'workflow-fixture-output-never-created'; Json = '{}'
            ExpectedOutputs = @("path=$workflowFixturePath", "artifact_path=$workflowFixturePath")
            Requests = 0; Reads = 0; Loads = 0; Loaded = $null; HeaderReference = $null; Violations = 0
            Imports = [Collections.Generic.List[string]]::new(); Outputs = [Collections.Generic.List[string]]::new()
            Streams = [Collections.Generic.List[string]]::new()
            AllowDeployment = $false; DeployExit = 0; DeployCalls = [Collections.Generic.List[object]]::new()
        }
    }
    function New-WorkflowConfig {
        param([switch]$Legacy)
        return @{
            subscriptionId = '11111111-2222-4333-8444-555555555555'; location = 'japaneast'
            environmentName = 'env-1234abcd'
            resourceGroupName = if ($Legacy) { 'rg-1234abcd' } else { 'rg-dial-temp-1234abcd-202611020930' }
            DeploymentId = if ($Legacy) { 'tg-1234abcd' } else { 'tg-dial-temp-1234abcd-202611020930' }
            chatModelName = 'synthetic-model'; chatModelVersion = 'fixture-version'
            AutoGenerateNames = $false; ResolvedConfiguration = $true; ModelsVerified = $true
            RegisterProviders = $false; AllowExistingResourceGroup = $false
        }
    }
    function Set-WorkflowConfig {
        param([hashtable]$Fixture, [object]$Config)
        $Fixture.Json = ConvertTo-Json -InputObject $Config -Depth 10 -Compress
        $Fixture.Entries = @([pscustomobject]@{ Name = 'env-1234abcd-resolved.json'; FullName = $Fixture.FilePath
            PSIsContainer = $false; Attributes = [IO.FileAttributes]::Normal })
    }
    function Invoke-WorkflowSandbox {
        param([hashtable]$Fixture, [string]$Source)
        $workflowInitialState = [Management.Automation.Runspaces.InitialSessionState]::Create()
        $workflowInitialState.LanguageMode = [Management.Automation.PSLanguageMode]::FullLanguage
        foreach ($workflowCmdletName in @('Set-StrictMode', 'ForEach-Object', 'ConvertFrom-Json', 'Join-Path')) {
            $workflowCmdlet = Get-Command $workflowCmdletName -CommandType Cmdlet
            $workflowInitialState.Commands.Add([Management.Automation.Runspaces.SessionStateCmdletEntry]::new(
                $workflowCmdletName, $workflowCmdlet.ImplementingType, $null))
        }
        $workflowInitialState.Providers.Add([Management.Automation.Runspaces.SessionStateProviderEntry]::new(
            'Environment', [Microsoft.PowerShell.Commands.EnvironmentProvider], $null))
        $workflowSavedEnvironment = @{}
        $workflowRunspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($workflowInitialState)
        $workflowPipeline = [Management.Automation.PowerShell]::Create()
        try {
            foreach ($workflowEnvName in $Fixture.Environment.Keys) {
                $workflowSavedEnvironment[$workflowEnvName] = @{ Present = Test-Path -LiteralPath "Env:$workflowEnvName"
                    Value = [Environment]::GetEnvironmentVariable($workflowEnvName, 'Process') }
                [Environment]::SetEnvironmentVariable($workflowEnvName, $Fixture.Environment[$workflowEnvName], 'Process')
            }
            $workflowRunspace.Open(); $workflowPipeline.Runspace = $workflowRunspace
            $null = $workflowPipeline.AddScript($workflowSandbox).AddArgument($Fixture).AddArgument($Source).AddArgument(($workflowHelpers -join "`n"))
            $workflowResults = @($workflowPipeline.Invoke())
            $workflowStreamCount = $workflowPipeline.Streams.Error.Count + $workflowPipeline.Streams.Warning.Count +
                $workflowPipeline.Streams.Verbose.Count + $workflowPipeline.Streams.Debug.Count + $workflowPipeline.Streams.Information.Count
            if ($workflowStreamCount -or $workflowResults.Count -ne 1) { throw 'Unexpected sandbox streams; details suppressed.' }
            $workflowResult = $workflowResults[0]
            if ($Fixture.Violations -or $Fixture.Streams.Count) { throw 'Sandbox attempted an unexpected boundary or emitted output.' }
            $workflowPrivateSurface = $workflowResult.Failure + ($Fixture.Outputs -join "`n")
            if ($workflowPrivateSurface.Contains($Fixture.Token) -or $workflowPrivateSurface.Contains('SYNTHETIC-PRIVATE-RESPONSE') -or
                (-not [string]::IsNullOrEmpty($Fixture.Environment.FRONTEND_BASIC_AUTH_SECRET) -and
                    $workflowPrivateSurface.Contains($Fixture.Environment.FRONTEND_BASIC_AUTH_SECRET))) {
                throw 'Synthetic private fixture escaped into diagnostics or outputs.'
            }
            if ($null -ne $Fixture.HeaderReference -and $Fixture.HeaderReference.Count -ne 0) { throw 'Request headers were not cleared.' }
            return $workflowResult
        }
        finally {
            $workflowPipeline.Dispose(); $workflowRunspace.Dispose()
            $workflowEnvironmentRestored = $true
            foreach ($workflowEnvName in $workflowSavedEnvironment.Keys) {
                $workflowSavedValue = $workflowSavedEnvironment[$workflowEnvName]
                if ($workflowSavedValue.Present) { [Environment]::SetEnvironmentVariable($workflowEnvName, $workflowSavedValue.Value, 'Process') }
                else { Remove-Item -LiteralPath "Env:$workflowEnvName" -ErrorAction SilentlyContinue }
                if ((Test-Path -LiteralPath "Env:$workflowEnvName") -ne $workflowSavedValue.Present -or
                    [Environment]::GetEnvironmentVariable($workflowEnvName, 'Process') -cne $workflowSavedValue.Value) {
                    $workflowEnvironmentRestored = $false
                }
            }
            if (-not $workflowEnvironmentRestored) { throw 'Caller environment restoration failed; values suppressed.' }
        }
    }
    function Assert-WorkflowRejected {
        param($Result, [int]$Requests = 0)
        Assert-Workflow (-not [string]::IsNullOrWhiteSpace($Result.Failure) -and
            $Result.Fixture.Requests -eq $Requests -and $Result.Fixture.Outputs.Count -eq 0) 'reject before any download/output fallback'
    }

    Invoke-WorkflowCase 'Every embedded PowerShell block parses without a YAML compiler' {
        foreach ($workflowRunMatch in [regex]::Matches($workflowText, '(?m)^        run: \|\n(?<body>(?:^          [^\n]*(?:\n|\z)|^\n)+)')) {
            $null = Get-WorkflowAst ([regex]::Replace($workflowRunMatch.Groups['body'].Value, '(?m)^          ', ''))
            $workflowTests.Parsed++
        }
        Assert-Workflow ($workflowTests.Parsed -gt 0) 'at least one workflow run block parsed'
    }
    Invoke-WorkflowCase 'Producer gate is before conditional immutable artifact download' {
        $workflowGate = [regex]::Matches($workflowReady, '(?ms)^  # BEGIN retry artifact producer verification\n.*?^  # END retry artifact producer verification$')
        Assert-Workflow ($workflowGate.Count -eq 1 -and $workflowReadyStep.Index -lt $workflowDownload.Index -and
            $workflowDownload.Index -lt $workflowConfigStep.Index) 'producer/input gate precedes download and selection'
        Assert-Workflow ($workflowDownload.Value -match '(?m)^        if: \$\{\{ inputs\.resolved_config_run_id != '''' \}\}$' -and
            $workflowDownload.Value -match '(?m)^          repository: \$\{\{ github.repository \}\}$' -and
            $workflowDownload.Value -match '(?m)^          run-id: \$\{\{ inputs.resolved_config_run_id \}\}$' -and
            $workflowDownload.Value -match '(?m)^          name: rag-resolved-\$\{\{ inputs.resolved_config_run_id \}\}-\$\{\{ inputs.resolved_config_run_attempt \}\}$' -and
            $workflowDownload.Value -match '(?m)^          path: config/resolved/retry$') 'download is explicitly scoped to repository/run/attempt/destination'
        foreach ($workflowUse in [regex]::Matches($workflowText, '(?m)^        uses: (?<use>[^\r\n#]+)')) {
            Assert-Workflow ($workflowUse.Groups['use'].Value.Trim() -cmatch '\A[^@\s]+@[a-f0-9]{40}\z') 'every action uses a 40-character commit pin'
        }
        Assert-Workflow ($workflowReadyStep.Value -match '(?m)^          GH_TOKEN: \$\{\{ github.token \}\}$' -and
            $workflowText -match '(?m)^  actions: read\b' -and $workflowText -match '(?m)^  id-token: write$') 'metadata uses the scoped GitHub token and existing OIDC permission'
    }
    Invoke-WorkflowCase 'Artifact and output contracts retain only non-secret resolved JSON' {
        Assert-Workflow ($workflowUpload.Value -match '(?m)^        if: \$\{\{ always\(\) && steps.config.outcome == ''success'' \}\}$' -and
            $workflowUpload.Value -match '(?m)^          path: \$\{\{ steps.config.outputs.artifact_path \}\}$' -and
            $workflowUpload.Value -match '(?m)^          name: rag-resolved-\$\{\{ github.run_id \}\}-\$\{\{ github.run_attempt \}\}$') 'only selected config artifact survives successful selection, even after deployment failure'
        $workflowUploadActive = [regex]::Replace($workflowUpload.Groups['body'].Value, '(?m)^\s*#.*$', '')
        Assert-Workflow ($workflowUploadActive -notmatch '(?i)\.azure|\.azd|logs|credentials|tokens|secret|\*\*' -and
            $workflowSelection -notmatch 'Save-Resolved|NewGuid|UtcNow|GITHUB_ENV|secrets\.|Write-(Host|Output)' -and
            $workflowReady -notmatch 'SkipCertificateCheck|AllowUnencryptedAuthentication|PreserveAuthorizationOnRedirect|SkipHttpErrorCheck|GITHUB_OUTPUT') 'no Azure state, credentials, regenerated names or metadata outputs'
    }
    Invoke-WorkflowCase 'OIDC provider and deployment refresh remain wired without executing authentication' {
        $workflowAuth = Get-WorkflowRun (Get-WorkflowStep 'Authenticate azd using the same OIDC identity').Value
        $workflowDeploy = $workflowDeployStep.Value
        Assert-Workflow ($workflowAuth -match '--federated-credential-provider github\b' -and $workflowAuth -match '--no-prompt\b' -and
            $workflowAuth -notmatch '--client-secret|--federated-token|--use-device-code|GITHUB_ENV|GITHUB_OUTPUT') 'azd uses renewable GitHub federation without exported credentials or interactive fallback'
        Assert-Workflow ($workflowDeploy -match '(?m)^          RAG_AZURE_CLI_OIDC_REFRESH: ''true''$' -and
            $workflowDeploy -match '(?m)^          RAG_DEPLOY_CONFIG: \$\{\{ steps.config.outputs.path \}\}$') 'deployment opts in to CLI renewal and uses the selected configuration'
    }
    Invoke-WorkflowCase 'Benefit Search display names preserve workflow ownership and immutable action pins' {
        Assert-Workflow ($workflowText -match '\Aname: Deploy Benefit Search\n' -and
            $workflowText -match '(?m)^  deploy:\n    name: Benefit Search$' -and
            $workflowText -match '(?m)^  group: deploy-rag-\$\{\{ github.repository \}\}$' -and
            $workflowText -match '(?m)^  cancel-in-progress: false$') 'display names do not change the job ID or deployment concurrency identity'
        $pins = @{
            'Checkout' = 'actions/checkout@34e114876b0b11c390a56381ad16ebd13914f8d5'
            'Download the prior resolved configuration for an explicit retry' = 'actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093'
            'Set up Python 3.12' = 'actions/setup-python@a26af69be951a213d495a4c3e4e4022e16d87065'
            'Install Azure Developer CLI' = 'Azure/setup-azd@c495e71ba59e44bfaaac10a32c8ee90d191ca4a3'
            'Authenticate Azure CLI using existing OIDC federation' = 'azure/login@8c334a195cbb38e46038007b304988d888bf676a'
            'Retain non-secret resolved deployment configuration' = 'actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02'
        }
        Assert-Workflow ([regex]::Matches($workflowText, '(?m)^        uses: ').Count -eq $pins.Count) 'the existing action set is unchanged'
        foreach ($label in $pins.Keys) {
            Assert-Workflow ((Get-WorkflowStep $label).Value -match ('(?m)^        uses: ' + [regex]::Escape($pins[$label]) + '(?: #|$)')) 'the existing immutable action pin is unchanged'
        }
        Assert-Workflow ((Get-WorkflowStep 'Checkout').Value -match '(?m)^          persist-credentials: false$') 'checkout cannot persist repository credentials'
    }
    Invoke-WorkflowCase 'Obsolete ingestion settings cannot become workflow inputs or deployment arguments' {
        $dispatch = $workflowText.Substring(0, $workflowText.IndexOf("`npermissions:"))
        $inputs = @([regex]::Matches($dispatch, '(?m)^      (?<name>[A-Za-z_][A-Za-z0-9_]*):$') | ForEach-Object { $_.Groups['name'].Value })
        Assert-Workflow (($inputs -join '|') -ceq 'resolved_config_run_id|resolved_config_run_attempt') 'only the existing retry inputs are exposed'
        foreach ($run in [regex]::Matches($workflowText, '(?m)^        run: \|\n(?<body>(?:^          [^\n]*(?:\n|\z)|^\n)+)')) {
            Assert-Workflow ($run.Groups['body'].Value -notmatch '\$\{\{') 'run blocks contain no GitHub input expressions'
        }
        Assert-Workflow ($workflowText -notmatch 'provision_page_container|RAG_CU_PROVISION_CONTAINER|inputs\.content_understanding_model|RAG_CU_MODEL') 'no workflow input or environment override can request ingestion'
        Assert-Workflow ($workflowText -notmatch 'upload-documents\.ps1|configure-search\.ps1|cu_pages\.py|requirements-pages\.txt|ProbeCUReadiness|setup-local\.ps1') 'workflow has no PDF upload, CU probe, indexing or development setup entry point'
    }
    Invoke-WorkflowCase 'Only the deployment SDK bootstrap installs dependencies' {
        $dependencies = Get-WorkflowRun (Get-WorkflowStep 'Install deployment-only Python dependencies').Value
        Assert-WorkflowCommands $dependencies @('pwsh')
        $commands = @((Get-WorkflowAst $dependencies).FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true))
        Assert-Workflow ($commands.Count -eq 1 -and
            $commands[0].Extent.Text -ceq 'pwsh -NoProfile -File ./scripts/setup-deployment.ps1 -PythonExecutable $env:PYTHON_EXECUTABLE' -and
            $dependencies -match 'if \(\$LASTEXITCODE -ne 0\) \{ throw ') 'the existing bootstrap is the only dependency command and failures stop the job'
        Assert-Workflow ((Get-WorkflowStep 'Install deployment-only Python dependencies').Value -match
            '(?m)^          PYTHON_EXECUTABLE: \$\{\{ steps.python.outputs.python-path \}\}$') 'setup uses the selected Python interpreter'
    }
    Invoke-WorkflowCase 'Diagnostics use a separate credential validated before Azure login and deployment' {
        $diagnosticsStep = Get-WorkflowStep 'Validate separate diagnostics authentication'
        $diagnosticsRun = Get-WorkflowRun $diagnosticsStep.Value
        Assert-Workflow ($diagnosticsStep.Value -match '(?m)^          DIAGNOSTICS_BASIC_AUTH_SECRET: \$\{\{ secrets.DIAGNOSTICS_AUTH \}\}$' -and
            $diagnosticsStep.Value -match '(?m)^          FRONTEND_BASIC_AUTH_SECRET: \$\{\{ secrets.FRONTEND_AUTH \}\}$' -and
            $diagnosticsRun -match 'Assert-FrontendBasicAuthSecret \$env:DIAGNOSTICS_BASIC_AUTH_SECRET' -and
            $diagnosticsRun -match 'DIAGNOSTICS_AUTH must use a different username from FRONTEND_AUTH') 'the diagnostics credential is validated and must differ from the frontend username'
        Assert-Workflow ($workflowValidationStep.Index -lt $diagnosticsStep.Index -and
            $diagnosticsStep.Index -lt (Get-WorkflowStep 'Authenticate Azure CLI using existing OIDC federation').Index -and
            $diagnosticsStep.Index -lt (Get-WorkflowStep 'Authenticate azd using the same OIDC identity').Index -and
            $diagnosticsStep.Index -lt $workflowDeployStep.Index) 'the credential is rejected before either Azure login or deployment'
        Assert-Workflow ($workflowDeployStep.Value -match '(?m)^          DIAGNOSTICS_ENABLED: ''true''$' -and
            $workflowDeployStep.Value -match '(?m)^          DIAGNOSTICS_BASIC_AUTH_SECRET: \$\{\{ secrets.DIAGNOSTICS_AUTH \}\}$') 'the deployment enables diagnostics and receives the credential only as a secret environment value'
        Assert-Workflow ([regex]::Matches($workflowText, 'secrets\.DIAGNOSTICS_AUTH').Count -eq 2) 'the diagnostics secret is read only by the validation and deployment steps'
        foreach ($step in @($workflowValidationStep.Value, $workflowDeployStep.Value)) {
            foreach ($name in @('AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID')) {
                Assert-Workflow ($step -match ('(?m)^          ' + $name + ': \$\{\{ secrets\.' + $name + ' \}\}$')) 'existing OIDC secrets remain unchanged'
            }
            Assert-Workflow ($step -match '(?m)^          FRONTEND_BASIC_AUTH_SECRET: \$\{\{ secrets.FRONTEND_AUTH \}\}$') 'existing frontend secret remains unchanged'
        }
    }
    Invoke-WorkflowCase 'Full configuration validation precedes all Azure authentication and deployment' {
        Assert-Workflow ($workflowConfigStep.Index -lt $workflowValidationStep.Index -and
            $workflowValidationStep.Index -lt (Get-WorkflowStep 'Authenticate Azure CLI using existing OIDC federation').Index -and
            $workflowValidationStep.Index -lt (Get-WorkflowStep 'Authenticate azd using the same OIDC identity').Index -and
            $workflowValidationStep.Index -lt $workflowDeployStep.Index) 'selected configuration is rejected before either Azure login or deployment'
        Assert-Workflow ($workflowValidation -notmatch 'Read-DeploymentConfig|NewGuid|UtcNow|GITHUB_OUTPUT|GITHUB_ENV' -and
            $workflowValidationStep.Value -match '(?m)^          RAG_DEPLOY_CONFIG: \$\{\{ steps.config.outputs.path \}\}$') 'early validation reads the selected file without generating or exporting names'
    }
    Invoke-WorkflowCase 'Selected configuration uses the original deployment CLI without overrides' {
        $fixture = New-WorkflowFixture; $fixture.AllowDeployment = $true
        $result = Invoke-WorkflowSandbox $fixture $workflowDeployment
        $expected = @('-NoProfile', '-File', './scripts/deploy.ps1', '-ConfigFile', $fixture.FilePath)
        Assert-Workflow ($result.Failure -ceq '' -and $fixture.DeployCalls.Count -eq 1) 'one mocked deployment invocation succeeds'
        Assert-Workflow (($fixture.DeployCalls[0] -join '|') -ceq ($expected -join '|')) 'only the selected file is forwarded; no model, PDF, resource or authentication override is added'
    }
    Invoke-WorkflowCase 'Native deployment failure fails the job' {
        $fixture = New-WorkflowFixture; $fixture.AllowDeployment = $true; $fixture.DeployExit = 1
        $result = Invoke-WorkflowSandbox $fixture $workflowDeployment
        Assert-Workflow ($result.Failure -cne '' -and $fixture.DeployCalls.Count -eq 1) 'nonzero child result never becomes job success'
    }
    function Assert-WorkflowValidationRejected {
        param([hashtable]$Fixture)
        Assert-WorkflowRejected (Invoke-WorkflowSandbox $Fixture $workflowValidation)
        Assert-Workflow ($Fixture.Reads -eq 1 -and $Fixture.Loads -eq 0 -and $Fixture.Imports.Count -eq 0 -and
            $Fixture.DeployCalls.Count -eq 0) 'obsolete or malformed settings stop before auth validation, name generation or deployment'
    }
    foreach ($newTarget in @($false, $true)) {
        foreach ($aliasStyle in @('canonical', 'environment', 'case-insensitive')) {
            foreach ($permission in @('omitted', $false)) {
                foreach ($preview in @('omitted', $false)) {
                    Invoke-WorkflowCase "Shopping configuration without CU is accepted: new=$newTarget aliases=$aliasStyle pages=$permission preview=$preview" {
                        $fixture = New-WorkflowFixture
                        $config = New-WorkflowConfig; $config.AutoGenerateNames = $newTarget
                        if ($newTarget) {
                            foreach ($key in @('environmentName', 'resourceGroupName', 'DeploymentId', 'ResolvedConfiguration')) { $config.Remove($key) }
                        }
                        $pageKey = if ($aliasStyle -ceq 'case-insensitive') { 'PROVISIONPAGECONTAINER' } else { 'ProvisionPageContainer' }
                        $previewKey = switch ($aliasStyle) {
                            'canonical' { 'pdfPreviewEnabled' }; 'environment' { 'PDF_PREVIEW_ENABLED' }; 'case-insensitive' { 'PdfPreviewEnabled' }
                        }
                        if ($permission -is [bool]) { $config[$pageKey] = $permission }
                        if ($preview -is [bool]) { $config[$previewKey] = $preview }
                        Set-WorkflowConfig $fixture $config
                        $result = Invoke-WorkflowSandbox $fixture $workflowValidation
                        Assert-Workflow ($result.Failure -ceq '' -and $fixture.Reads -eq 1 -and $fixture.Loads -eq 0 -and
                            $fixture.Requests -eq 0 -and $fixture.DeployCalls.Count -eq 0 -and
                            $fixture.Imports.Count -eq 1 -and $fixture.Outputs.Count -eq 0) 'new and resolved shopping configurations validate without CU or name generation'
                    }
                }
            }
        }
    }
    foreach ($key in @('ProvisionPageContainer', 'PROVISIONPAGECONTAINER', 'pdfPreviewEnabled', 'PDF_PREVIEW_ENABLED', 'PdfPreviewEnabled')) {
        foreach ($newTarget in @($false, $true)) {
            Invoke-WorkflowCase "Obsolete PDF feature rejected: $key new=$newTarget" {
                $fixture = New-WorkflowFixture
                $config = New-WorkflowConfig; $config.AutoGenerateNames = $newTarget; $config[$key] = $true
                Set-WorkflowConfig $fixture $config
                Assert-WorkflowValidationRejected $fixture
            }
        }
        foreach ($invalid in @('true', 'false', '', 0, 1, $null, @($false), @($true), @{}, @($false, $true))) {
            Invoke-WorkflowCase "Non-boolean PDF feature rejected: $key" {
                $fixture = New-WorkflowFixture
                $config = New-WorkflowConfig; $config[$key] = $invalid
                Set-WorkflowConfig $fixture $config
                Assert-WorkflowValidationRejected $fixture
            }
        }
    }
    foreach ($aliasStyle in @('canonical', 'environment')) {
        Invoke-WorkflowCase "Empty CU strings remain compatible: $aliasStyle" {
            $fixture = New-WorkflowFixture
            $config = New-WorkflowConfig; $config.ProvisionPageContainer = $false; $config.AutoGenerateNames = $true
            if ($aliasStyle -ceq 'canonical') {
                $config.contentUnderstandingModelName = ''; $config.contentUnderstandingModelDeploymentName = ''
            }
            else { $config.CONTENT_UNDERSTANDING_MODEL_NAME = ''; $config.CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME = '' }
            Set-WorkflowConfig $fixture $config
            $result = Invoke-WorkflowSandbox $fixture $workflowValidation
            Assert-Workflow ($result.Failure -ceq '' -and $fixture.Reads -eq 1 -and $fixture.Requests -eq 0 -and
                $fixture.Loads -eq 0) 'empty strings do not request Content Understanding'
        }
    }
    foreach ($key in @('contentUnderstandingModelName', 'contentUnderstandingModelDeploymentName',
        'CONTENT_UNDERSTANDING_MODEL_NAME', 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME',
        'ContentUnderstandingModelName', 'ContentUnderstandingModelDeploymentName')) {
        foreach ($invalid in @('gpt-4.1-mini', 'description-model', ' ', ' bad', "bad`nname", '-option', 'name;Write-Host',
            ('a' * 129), $null, $true, 1, @(''), @('description-model'), @{})) {
            Invoke-WorkflowCase "Nonempty or non-string CU model rejected: $key" {
                $fixture = New-WorkflowFixture
                $config = New-WorkflowConfig; $config.ProvisionPageContainer = $false; $config[$key] = $invalid
                Set-WorkflowConfig $fixture $config
                Assert-WorkflowValidationRejected $fixture
            }
        }
        foreach ($newTarget in @($false, $true)) {
            Invoke-WorkflowCase "Obsolete CU model rejected even with ingestion off: $key new=$newTarget" {
                $fixture = New-WorkflowFixture
                $config = New-WorkflowConfig; $config.AutoGenerateNames = $newTarget
                $config.ProvisionPageContainer = $false; $config.pdfPreviewEnabled = $false; $config[$key] = 'description-model'
                Set-WorkflowConfig $fixture $config
                Assert-WorkflowValidationRejected $fixture
            }
        }
    }
    foreach ($pair in @(@('pdfPreviewEnabled', 'PDF_PREVIEW_ENABLED'),
        @('contentUnderstandingModelName', 'CONTENT_UNDERSTANDING_MODEL_NAME'),
        @('contentUnderstandingModelDeploymentName', 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME'))) {
        foreach ($values in @(@('', ''), @($false, $false), @($false, $true), @($true, $false), @('description-model', ''))) {
            Invoke-WorkflowCase "Duplicate aliases rejected even for disabled or empty settings: $($pair[0])" {
                $fixture = New-WorkflowFixture
                $config = New-WorkflowConfig; $config[$pair[0]] = $values[0]; $config[$pair[1]] = $values[1]
                Set-WorkflowConfig $fixture $config
                Assert-WorkflowValidationRejected $fixture
            }
        }
    }
    foreach ($duplicate in @(
        '"ProvisionPageContainer":false,"ProvisionPageContainer":true',
        '"ProvisionPageContainer":true,"ProvisionPageContainer":false',
        '"ProvisionPageContainer":false,"provisionpagecontainer":false',
        '"pdfPreviewEnabled":true,"pdfPreviewEnabled":false',
        '"PDF_PREVIEW_ENABLED":false,"pdf_preview_enabled":false',
        '"contentUnderstandingModelName":"description-model","contentUnderstandingModelName":""',
        '"CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME":"","content_understanding_model_deployment_name":""',
        '"location":"japaneast","Location":"japaneast"')) {
        Invoke-WorkflowCase 'Raw duplicate JSON keys cannot bypass disabled feature validation' {
            $fixture = New-WorkflowFixture; Set-WorkflowConfig $fixture (New-WorkflowConfig)
            $fixture.Json = $fixture.Json.TrimEnd('}') + ',' + $duplicate + '}'
            Assert-WorkflowValidationRejected $fixture
        }
    }
    foreach ($malformed in @('{"private":"SYNTHETIC-PRIVATE-RESPONSE"', '[]', 'null', 'true', '1', '"SYNTHETIC-PRIVATE-RESPONSE"')) {
        Invoke-WorkflowCase 'Malformed or non-object configuration fails privately before login' {
            $fixture = New-WorkflowFixture; $fixture.Json = $malformed
            Assert-WorkflowValidationRejected $fixture
        }
    }
    foreach ($name in @('AZURE_CLIENT_ID', 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID')) {
        foreach ($invalid in @('', 'SYNTHETIC-PRIVATE-RESPONSE')) {
            Invoke-WorkflowCase "Missing or invalid OIDC secret fails before configuration read: $name" {
                $fixture = New-WorkflowFixture; Set-WorkflowConfig $fixture (New-WorkflowConfig)
                $fixture.Environment[$name] = $invalid
                Assert-WorkflowRejected (Invoke-WorkflowSandbox $fixture $workflowValidation)
                Assert-Workflow ($fixture.Reads -eq 0 -and $fixture.DeployCalls.Count -eq 0) 'OIDC secret validation cannot reach authentication or deployment'
            }
        }
    }
    foreach ($subscription in @('', 'invalid', '99999999-8888-4777-8666-555555555555')) {
        Invoke-WorkflowCase 'Configuration subscription mismatch never silently retargets deployment' {
            $fixture = New-WorkflowFixture; $config = New-WorkflowConfig; $config.subscriptionId = $subscription
            Set-WorkflowConfig $fixture $config
            Assert-WorkflowValidationRejected $fixture
        }
    }
    foreach ($invalid in @('', 'SYNTHETIC-PRIVATE-RESPONSE', ('fixture:$2b$11$' + ('A' * 53)), ('fixture:$2b$12$' + ('A' * 52)))) {
        Invoke-WorkflowCase 'Frontend shared credential still uses the real cost-12 validator' {
            $fixture = New-WorkflowFixture; Set-WorkflowConfig $fixture (New-WorkflowConfig)
            $fixture.Environment.FRONTEND_BASIC_AUTH_SECRET = $invalid
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $fixture $workflowValidation)
            Assert-Workflow ($fixture.Reads -eq 1 -and $fixture.Imports.Count -eq 1 -and $fixture.DeployCalls.Count -eq 0) 'invalid frontend credentials never reach deployment'
        }
    }
    $workflowInvalidIndex = 0
    foreach ($workflowInvalid in @('0', '-1', '+1', '01', ' 1', '1 ', "1`n", '1.0', '1e2', 'abc')) {
        foreach ($workflowInputName in @('RAG_RESOLVED_CONFIG_RUN_ID', 'RAG_RESOLVED_CONFIG_RUN_ATTEMPT')) {
            Invoke-WorkflowCase "Invalid positive integer rejected: $workflowInputName (fixture $workflowInvalidIndex)" {
                $workflowFixture = New-WorkflowFixture
                $workflowFixture.Environment[$workflowInputName] = $workflowInvalid
                Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady)
            }
        }
        $workflowInvalidIndex++
    }
    Invoke-WorkflowCase 'New deployment accepts default attempt without any metadata requests or config reads' {
        $workflowFixture = New-WorkflowFixture
        $workflowFixture.Environment.RAG_RESOLVED_CONFIG_RUN_ID = ''; $workflowFixture.Environment.RAG_RESOLVED_CONFIG_RUN_ATTEMPT = '1'
        $workflowFixture.Environment.GH_TOKEN = ''
        $workflowResult = Invoke-WorkflowSandbox $workflowFixture $workflowReady
        Assert-Workflow ($workflowResult.Failure -ceq '' -and $workflowFixture.Requests -eq 0) 'blank run uses no GitHub request'
        $workflowFixture.ExpectedOutputs = @('path=./config/deploy.json', 'artifact_path=config/resolved/*.json')
        $workflowResult = Invoke-WorkflowSandbox $workflowFixture $workflowSelection
        Assert-Workflow ($workflowResult.Failure -ceq '' -and $workflowFixture.Reads -eq 0 -and $workflowFixture.Loads -eq 0 -and
            $workflowFixture.Imports.Count -eq 0 -and ($workflowFixture.Outputs -join '|') -ceq ($workflowFixture.ExpectedOutputs -join '|')) 'new config is passed through unread without generating names'
    }
    Invoke-WorkflowCase 'Non-default attempt requires a run ID' {
        $workflowFixture = New-WorkflowFixture; $workflowFixture.Environment.RAG_RESOLVED_CONFIG_RUN_ID = ''
        Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady)
    }
    foreach ($workflowMissing in @('RAG_RESOLVED_CONFIG_RUN_ATTEMPT', 'GITHUB_REPOSITORY', 'GITHUB_REF_NAME', 'GITHUB_API_URL', 'GH_TOKEN')) {
        Invoke-WorkflowCase "Missing context rejected: $workflowMissing" {
            $workflowFixture = New-WorkflowFixture; $workflowFixture.Environment[$workflowMissing] = ''
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady)
        }
    }
    foreach ($workflowUnsafeApi in @('http://api.example.invalid', 'https://user:fixture@api.example.invalid', 'not-an-absolute-uri')) {
        Invoke-WorkflowCase 'Unsafe metadata API URL rejected before REST' {
            $workflowFixture = New-WorkflowFixture; $workflowFixture.Environment.GITHUB_API_URL = $workflowUnsafeApi
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady)
        }
    }
    foreach ($workflowConclusion in @('failure', 'success', 'cancelled')) {
        Invoke-WorkflowCase "Completed manual producer accepted regardless of conclusion: $workflowConclusion" {
            $workflowFixture = New-WorkflowFixture; $workflowFixture.Producer.conclusion = $workflowConclusion
            $workflowResult = Invoke-WorkflowSandbox $workflowFixture $workflowReady
            Assert-Workflow ($workflowResult.Failure -ceq '' -and $workflowFixture.Requests -eq 1) 'exact repository/ref/workflow/id/attempt accepted via one bounded HTTPS mock'
        }
    }
    foreach ($workflowMutation in @(
        @('repository', 'other/rag'), @('head_repository', 'fork/rag'), @('event', 'push'), @('event', 'pull_request'),
        @('event', 'pull_request_target'), @('path', '.github/workflows/other.yml'), @('head_branch', 'other'),
        @('id', 124), @('run_attempt', 3), @('status', 'in_progress'), @('status', 'queued'), @('status', 'Completed')
    )) {
        Invoke-WorkflowCase "Mismatched producer rejected: $($workflowMutation[0])/$($workflowMutation[1])" {
            $workflowFixture = New-WorkflowFixture
            if ($workflowMutation[0] -in @('repository', 'head_repository')) { $workflowFixture.Producer[$workflowMutation[0]].full_name = $workflowMutation[1] }
            else { $workflowFixture.Producer[$workflowMutation[0]] = $workflowMutation[1] }
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady) 1
        }
    }
    foreach ($workflowBadResponse in @('null', 'array', 'missing-id', 'missing-attempt', 'missing-repository', 'http-failure')) {
        Invoke-WorkflowCase "Malformed metadata or REST failure rejected privately: $workflowBadResponse" {
            $workflowFixture = New-WorkflowFixture
            switch ($workflowBadResponse) {
                'null' { $workflowFixture.Producer = $null }
                'array' { $workflowFixture.Producer = @($workflowFixture.Producer, $workflowFixture.Producer) }
                'missing-id' { $workflowFixture.Producer.Remove('id') }
                'missing-attempt' { $workflowFixture.Producer.Remove('run_attempt') }
                'missing-repository' { $workflowFixture.Producer.Remove('repository') }
                'http-failure' { $workflowFixture.RestFailure = $true }
            }
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady) 1
        }
    }
    foreach ($workflowBadDestination in @('file', 'link', 'nonempty')) {
        Invoke-WorkflowCase "Unsafe retry destination rejected: $workflowBadDestination" {
            $workflowFixture = New-WorkflowFixture
            switch ($workflowBadDestination) {
                'file' { $workflowFixture.DestinationFile = $true }
                'link' { $workflowFixture.DestinationAttributes = [IO.FileAttributes]::ReparsePoint }
                'nonempty' { $workflowFixture.Entries = @('unrelated-entry') }
            }
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowReady) 1
        }
    }
    foreach ($workflowLegacy in @($false, $true)) {
        Invoke-WorkflowCase "Resolved names survive actual reader unchanged; legacy=$workflowLegacy" {
            $workflowFixture = New-WorkflowFixture; $workflowConfig = New-WorkflowConfig -Legacy:$workflowLegacy
            Set-WorkflowConfig $workflowFixture $workflowConfig
            $workflowResult = Invoke-WorkflowSandbox $workflowFixture $workflowSelection
            Assert-Workflow ($workflowResult.Failure -ceq '' -and $workflowFixture.Loads -eq 1 -and $workflowFixture.Reads -eq 2 -and
                ($workflowFixture.Imports -join '|') -ceq 'common|deploy-config') 'selection validates through actual reader with mocked content only'
            foreach ($workflowName in $workflowConfig.Keys) {
                Assert-Workflow ($workflowFixture.Loaded[$workflowName] -ceq $workflowConfig[$workflowName]) 'resolved values round-trip unchanged'
            }
            Assert-Workflow (($workflowFixture.Outputs -join '|') -ceq ($workflowFixture.ExpectedOutputs -join '|')) 'only path and exact retry artifact path are appended'
        }
    }
    foreach ($workflowBadFile in @('missing-directory', 'empty', 'multiple', 'extra-entry', 'directory', 'link', 'unexpected-name', 'wrong-extension')) {
        Invoke-WorkflowCase "Invalid artifact entries rejected without fallback: $workflowBadFile" {
            $workflowFixture = New-WorkflowFixture; Set-WorkflowConfig $workflowFixture (New-WorkflowConfig)
            switch ($workflowBadFile) {
                'missing-directory' { $workflowFixture.MissingDirectory = $true }
                'empty' { $workflowFixture.Entries = @() }
                'multiple' { $workflowFixture.Entries += $workflowFixture.Entries[0] }
                'extra-entry' { $workflowFixture.Entries += 'extra.txt' }
                'directory' { $workflowFixture.Entries[0].PSIsContainer = $true }
                'link' { $workflowFixture.Entries[0].Attributes = [IO.FileAttributes]::ReparsePoint }
                'unexpected-name' { $workflowFixture.Entries[0].Name = '../escape.json' }
                'wrong-extension' { $workflowFixture.Entries[0].Name = 'config.txt' }
            }
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowSelection)
            Assert-Workflow ($workflowFixture.Reads -eq 0 -and $workflowFixture.Loads -eq 0) 'bad artifact cannot read default config or generate a target'
        }
    }
    foreach ($workflowBadConfig in @('invalid-json', 'array', 'resolved-missing', 'resolved-false', 'resolved-string', 'auto-missing', 'auto-true', 'auto-string',
        'missing-environment', 'empty-group', 'missing-id', 'invalid-id', 'unverified-models', 'secret-setting')) {
        Invoke-WorkflowCase "Invalid retry config rejected without fallback: $workflowBadConfig" {
            $workflowFixture = New-WorkflowFixture; $workflowConfig = New-WorkflowConfig
            switch ($workflowBadConfig) {
                'resolved-missing' { $workflowConfig.Remove('ResolvedConfiguration') }
                'resolved-false' { $workflowConfig.ResolvedConfiguration = $false }
                'resolved-string' { $workflowConfig.ResolvedConfiguration = 'true' }
                'auto-missing' { $workflowConfig.Remove('AutoGenerateNames') }
                'auto-true' { $workflowConfig.AutoGenerateNames = $true }
                'auto-string' { $workflowConfig.AutoGenerateNames = 'false' }
                'missing-environment' { $workflowConfig.Remove('environmentName') }
                'empty-group' { $workflowConfig.resourceGroupName = ' ' }
                'missing-id' { $workflowConfig.Remove('DeploymentId') }
                'invalid-id' { $workflowConfig.DeploymentId = 'not-a-resolved-tag' }
                'unverified-models' { $workflowConfig.ModelsVerified = $false }
                'secret-setting' { $workflowConfig.AZURE_CLIENT_SECRET = $workflowFixture.Token }
            }
            Set-WorkflowConfig $workflowFixture $workflowConfig
            if ($workflowBadConfig -ceq 'invalid-json') { $workflowFixture.Json = '{"private":"SYNTHETIC-PRIVATE-RESPONSE"' }
            if ($workflowBadConfig -ceq 'array') { $workflowFixture.Json = '[]' }
            Assert-WorkflowRejected (Invoke-WorkflowSandbox $workflowFixture $workflowSelection)
            if ($workflowBadConfig -in @('auto-missing', 'auto-true', 'auto-string', 'resolved-missing', 'resolved-false', 'resolved-string')) {
                Assert-Workflow ($workflowFixture.Loads -eq 0) 'retry flags fail before the real reader can generate names'
            }
        }
    }
    if ($workflowTests.Failures.Count) {
        throw ("Offline workflow tests failed ($($workflowTests.Failures.Count)/$($workflowTests.Cases)); fixed case labels only:`n" + ($workflowTests.Failures -join "`n"))
    }
    Write-Host "Offline workflow tests passed: $($workflowTests.Cases) cases, $($workflowTests.Assertions) assertions, $($workflowTests.Parsed) parsed run blocks. No compiler, processes, network or file writes."
}