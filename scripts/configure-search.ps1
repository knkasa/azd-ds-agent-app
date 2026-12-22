#requires -Version 7.0
<#
.SYNOPSIS
Verify/reuse the saved page index, or build a new keyless physical-page CU index explicitly.
.DESCRIPTION
Uses Search REST 2026-05-01-preview for image descriptions. Never deletes/recreates an incompatible index, never resets
indexer checkpoints, never adds a schedule. Request timeout and 30-minute indexing deadline differ.
Without IndexName, existing page indexes are verified and retained; creating an absent saved index requires explicit container consent.
Content Understanding, image descriptions and embeddings incur charges. See scripts/README.md.
.PARAMETER ResumePageIngestion
Explicit work-stage recovery: validate all existing page bytes and CU definitions, run one incremental
CU execution without reset, then create the still-absent final embedding pipeline. No reprovisioning.
.PARAMETER ProbeCUReadiness
Allow one small synthetic CU image analysis before page uploads or an incremental CU run.
This incurs a small charge; no source PDFs, model/default changes or extra role grants.
#>
[CmdletBinding()]
param(
    [string]$EnvironmentName,
    [string]$IndexName,
    [switch]$RawChunks,
    [switch]$ProvisionPageContainer,
    [switch]$UseProvisionedPageContainer,
    [switch]$ResumePageIngestion,
    [switch]$ProbeCUReadiness,
    [switch]$NonInteractive,
    [ValidateRange(1, 600)][int]$RequestTimeoutSeconds = 60,
    [ValidateRange(1, 120)][int]$IndexingTimeoutMinutes = 30
)
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'search/definitions.ps1')
if ($ProvisionPageContainer -and $UseProvisionedPageContainer) { throw 'Choose either initial provisioning or an already provisioned private container, not both.' }
if ($ResumePageIngestion -and ($ProvisionPageContainer -or $UseProvisionedPageContainer -or $RawChunks)) { throw 'ResumePageIngestion is a separate recovery mode; do not combine it with provisioning or RawChunks.' }
if ($ProbeCUReadiness -and $RawChunks) { throw 'ProbeCUReadiness applies only to physical-page ingestion.' }
$values = Get-AzdValues $EnvironmentName
Assert-RetainedTarget $values
if ($IndexName) { $values['AZURE_SEARCH_INDEX_NAME'] = $IndexName }
$operator = Assert-Operator (Get-RequiredValue $values 'AZURE_SUBSCRIPTION_ID') -AllowServicePrincipal:$NonInteractive
if (-not $RawChunks) {
    if (-not $IndexName -and $ResumePageIngestion) { $IndexName = Get-RequiredValue $values 'AZURE_SEARCH_INDEX_NAME' }
    if (-not $IndexName) {
        $index = Get-RequiredValue $values 'AZURE_SEARCH_INDEX_NAME'
        if ($index -notmatch '^[a-z0-9][a-z0-9-]{0,126}[a-z0-9]$' -or $index.Contains('--')) { throw 'Invalid Search index name.' }
        $existing = Invoke-SearchRequest -Values $values -Path "indexes('$index')" -AcceptedStatus @(404) -RequestTimeoutSeconds $RequestTimeoutSeconds
        if (-not ($existing -is [System.Collections.IDictionary] -and $existing.Contains('AcceptedStatus') -and $existing.AcceptedStatus -eq 404)) {
            $requiredFields = @{
                chunk_id = 'Edm.String'; parent_id = 'Edm.String'; content = 'Edm.String'; title = 'Edm.String'
                url = 'Edm.String'; page_number = 'Edm.Int32'; category = 'Edm.String'; content_vector = 'Collection(Edm.Single)'
            }
            foreach ($name in $requiredFields.Keys) {
                $field = @($existing.fields | Where-Object { $_.name -ceq $name })
                if ($field.Count -ne 1 -or $field[0].type -cne $requiredFields[$name]) { throw 'Saved index is incompatible. Retain it and use -IndexName with a new index for explicit migration.' }
            }
            $vector = @($existing.fields | Where-Object { $_.name -ceq 'content_vector' })[0]
            if ([int]$vector.dimensions -ne [int](Get-RequiredValue $values 'EMBEDDING_DIMENSIONS')) { throw 'Saved index embedding dimensions differ from the application configuration.' }
            $legacy = 'page_number_end' -cnotin @($existing.fields.name)
            $rows = @(Get-SearchPageRecords -Values $values -IndexName $index -LegacyPageMetadata:$legacy -RequestTimeoutSeconds $RequestTimeoutSeconds)
            if ($rows.Count -eq 0) { throw 'Saved index is empty. Inspect the failed ingestion; no automatic reset or retry is performed.' }
            Assert-PageChunks $rows
            if (-not $legacy) {
                $status = Invoke-SearchRequest -Values $values -Path "indexers('$index-page-json-indexer')/search.status" -AcceptedStatus @(404) -RequestTimeoutSeconds $RequestTimeoutSeconds
                Assert-IndexerIncrementalState $status
                $latest = @(Get-IndexerResults $status | Sort-Object { ConvertTo-IndexerTimestamp $_.startTime } -Descending | Select-Object -First 1)
                $completed = @($latest | Where-Object {
                    $_.status -eq 'success' -and [long]$_.itemsProcessed -ge 0 -and [long]$_.itemsProcessed -le $rows.Count -and [long]$_.itemsFailed -eq 0 -and
                    @($_.errors | Where-Object { $null -ne $_ }).Count -eq 0 -and @($_.warnings | Where-Object { $null -ne $_ }).Count -eq 0
                })
                if ($completed.Count -eq 0) { throw 'Saved CU index has no fresh warning-free embedding completion. No reuse or automatic retry is permitted.' }
                $reportFile = Join-Path $script:RepositoryRoot ".azd/cu-pages/$index.json"
                if (-not (Test-Path -LiteralPath $reportFile -PathType Leaf)) { throw 'Saved CU index has no exact acceptance report. Inspect the partial ingestion; no automatic retry is performed.' }
                $report = Get-Content -LiteralPath $reportFile -Raw | ConvertFrom-Json -AsHashtable
                if ($report.index -cne $index -or [long]$report.pages -ne $rows.Count -or -not $report.embedding_execution -or
                    (ConvertTo-IndexerTimestamp $report.embedding_execution.startTime) -ne (ConvertTo-IndexerTimestamp $latest[0].startTime) -or $report.search_endpoint -cne $values.AZURE_SEARCH_ENDPOINT -or
                    $report.subscription_id -cne $values.AZURE_SUBSCRIPTION_ID -or $report.storage_endpoint -cne ('https://' + $values.AZURE_STORAGE_ACCOUNT_NAME + '.blob.core.windows.net')) { throw 'Saved acceptance report does not match the selected environment and completed execution.' }
                $acceptedRows = @(Get-SearchPageRecords -Values $values -IndexName $index -IncludeContent -RequestTimeoutSeconds $RequestTimeoutSeconds)
                $acceptedHashes = @($report.page_hashes)
                Assert-PageChunks $acceptedRows
                $hashIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach ($hash in $acceptedHashes) {
                    if ([string]::IsNullOrWhiteSpace([string]$hash.chunk_id) -or -not $hashIds.Add([string]$hash.chunk_id)) { throw 'Acceptance report has repeated or missing page IDs.' }
                }
                if ($acceptedRows.Count -ne $rows.Count -or $acceptedHashes.Count -ne $rows.Count -or
                    -not $hashIds.SetEquals([string[]]@($acceptedRows.chunk_id)) -or -not $hashIds.SetEquals([string[]]@($rows.chunk_id))) { throw 'Acceptance report and readback do not contain the exact same unique pages.' }
                foreach ($row in $acceptedRows) {
                    $hashRow = @($acceptedHashes | Where-Object { $_.chunk_id -ceq $row.chunk_id })
                    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$row.content))).ToLowerInvariant()
                    if ($hashRow.Count -ne 1 -or $hashRow[0].sha256 -cne $digest -or $hashRow[0].url -cne $row.url -or [int]$hashRow[0].page -ne [int]$row.page_number -or $hashRow[0].parent_id -cne $row.parent_id -or $hashRow[0].title -cne $row.title -or $hashRow[0].category -cne $row.category -or [string]::IsNullOrWhiteSpace([string]$row.content)) { throw 'Saved acceptance report does not match every final page; no reuse permitted.' }
                }
                $after = Invoke-SearchRequest -Values $values -Path "indexers('$index-page-json-indexer')/search.status" -RequestTimeoutSeconds $RequestTimeoutSeconds
                Assert-IndexerIncrementalState $after
                $afterRun = @(Get-IndexerResults $after | Sort-Object { ConvertTo-IndexerTimestamp $_.startTime } -Descending | Select-Object -First 1)[0]
                if ((ConvertTo-IndexerTimestamp $afterRun.startTime) -ne (ConvertTo-IndexerTimestamp $latest[0].startTime) -or
                    [long]$afterRun.itemsFailed -ne 0 -or @($afterRun.errors | Where-Object { $null -ne $_ }).Count -ne 0 -or
                    @($afterRun.warnings | Where-Object { $null -ne $_ }).Count -ne 0) { throw 'Accepted embedding execution changed during readback; reuse stopped.' }
                    }
            Write-Host "Reusing verified saved index '$index' ($($rows.Count) page records). No Search resources, container roles or serving settings were changed; no reingestion was performed."
            return
        }
        if (-not ($ProvisionPageContainer -or $UseProvisionedPageContainer)) { throw 'Saved index does not exist. Initial physical-page ingestion requires explicit -ProvisionPageContainer or -UseProvisionedPageContainer. Use -IndexName with a new index for migration.' }
        $IndexName = $index
    }
    Assert-StorageFirewall $values
    $files = @(Get-LocalPdfFiles)
    $categoryMap = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'sample-data/category-map.json') -Raw | ConvertFrom-Json -AsHashtable
    $categories = New-PdfCategoryAssignments -PdfKeys @($files | ForEach-Object { Get-RelativePdfKey $_.FullName }) -CategoryMap $categoryMap
    $sources = @($files | ForEach-Object {
        $key = Get-RelativePdfKey $_.FullName
        @{ Path = $_.FullName; Key = $key; Category = $categories[$key] }
    })
    $plan = New-PageSearchDefinitions $values
    $foundryEndpoint = Get-RequiredValue $values 'FOUNDRY_ACCOUNT_ENDPOINT'
    $foundryName = ([uri]$foundryEndpoint).Host.Split('.')[0]
    $foundryResourceId = '/subscriptions/' + (Get-RequiredValue $values 'AZURE_SUBSCRIPTION_ID') + '/resourceGroups/' + (Get-RequiredValue $values 'AZURE_RESOURCE_GROUP') + '/providers/Microsoft.CognitiveServices/accounts/' + $foundryName
    if (-not $values.Contains('CONTENT_UNDERSTANDING_MODEL_VERSION') -and
        ((Get-RequiredValue $values 'CONTENT_UNDERSTANDING_MODEL_NAME') -cne (Get-RequiredValue $values 'CHAT_MODEL_NAME') -or
        (Get-RequiredValue $values 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME') -cne (Get-RequiredValue $values 'CHAT_MODEL_DEPLOYMENT_NAME'))) {
        throw 'CU readiness requires the description model version. For a separate existing model, provide matching CONTENT_UNDERSTANDING_MODEL_VERSION in the selected environment.'
    }
    $descriptionVersion = if ($values.Contains('CONTENT_UNDERSTANDING_MODEL_VERSION')) { Get-RequiredValue $values 'CONTENT_UNDERSTANDING_MODEL_VERSION' } else { Get-RequiredValue $values 'CHAT_MODEL_VERSION' }
    $config = @{
        Plan = $plan; Sources = $sources
        SubscriptionId = (Get-RequiredValue $values 'AZURE_SUBSCRIPTION_ID')
        SearchEndpoint = (Get-RequiredValue $values 'AZURE_SEARCH_ENDPOINT')
        StorageEndpoint = ('https://' + (Get-RequiredValue $values 'AZURE_STORAGE_ACCOUNT_NAME') + '.blob.core.windows.net')
        SourceContainer = (Get-RequiredValue $values 'AZURE_STORAGE_CONTAINER_NAME')
        RequestTimeoutSeconds = $RequestTimeoutSeconds
        ProvisionPageContainer = [bool]($ProvisionPageContainer -or $UseProvisionedPageContainer -or $ResumePageIngestion)
        ResumePageIngestion = [bool]$ResumePageIngestion
        ProbeCUReadiness = [bool]$ProbeCUReadiness
        FoundryEndpoint = $foundryEndpoint; FoundryResourceId = $foundryResourceId
        DescriptionModel = (Get-RequiredValue $values 'CONTENT_UNDERSTANDING_MODEL_NAME')
        DescriptionDeployment = (Get-RequiredValue $values 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME')
        DescriptionModelVersion = $descriptionVersion
        TimeoutSeconds = $IndexingTimeoutMinutes * 60
        ReportPath = (Join-Path $script:RepositoryRoot ".azd/cu-pages/$IndexName.json")
    }
    $python = Get-RootPython
    $previousEncoding = $OutputEncoding
    try {
        $OutputEncoding = [Text.UTF8Encoding]::new($false)
        if ($ProvisionPageContainer) {
            ConvertTo-Json -InputObject $config -Depth 60 -Compress | & $python (Join-Path $PSScriptRoot 'search/cu_pages.py') --preflight
            if ($LASTEXITCODE -ne 0) { throw 'Physical-page preflight failed; no container or role was created.' }
            Initialize-PageIngestionContainer -Values $values -Plan $plan -Operator $operator
        }
        ConvertTo-Json -InputObject $config -Depth 60 -Compress | & $python (Join-Path $PSScriptRoot 'search/cu_pages.py')
        if ($LASTEXITCODE -ne 0) { throw 'Physical-page ingestion failed; inspect the preceding sanitized stage error and scripts/README.md recovery guidance. Resources were retained; no automatic reset, cleanup, retry or application switch was attempted.' }
    }
    finally { $OutputEncoding = $previousEncoding }
    return
}
$definitions = New-SearchDefinitions $values
$index = $definitions.IndexName
$indexer = $definitions.IndexerName
$deadline = [DateTimeOffset]::UtcNow.AddMinutes($IndexingTimeoutMinutes)
Wait-IndexerIdle -Values $values -Name $indexer -Deadline $deadline -RequestTimeoutSeconds $RequestTimeoutSeconds
$request = @{ Values = $values; RequestTimeoutSeconds = $RequestTimeoutSeconds; ApiVersion = '2026-05-01-preview' }
$existing = Invoke-SearchRequest @request -Path "indexes('$index')" -AcceptedStatus @(404)
Assert-ContentUnderstandingIndex $existing
if (-not ($existing -is [System.Collections.IDictionary] -and $existing.Contains('AcceptedStatus'))) {
    $existingPages = @(Get-SearchPageRecords -Values $values -IndexName $index -RequestTimeoutSeconds $RequestTimeoutSeconds)
    Assert-PageChunks $existingPages
}
Write-Host "Updating Search pipeline '$index' incrementally; no delete or reset."
$null = Invoke-SearchRequest @request -Method PUT -Path "indexes('$index')" -Body $definitions.Index
$null = Invoke-SearchRequest @request -Method PUT -Path "datasources('$($definitions.DataSourceName)')" -Body $definitions.DataSource
$null = Invoke-SearchRequest @request -Method PUT -Path "skillsets('$($definitions.SkillsetName)')" -Body $definitions.Skillset

# PUT may immediately start the indexer. Capture a local clock bound before PUT, rather than
# accepting an old lastResult or requiring a second run after the automatically started run.
$baseline = Invoke-SearchRequest @request -Path "indexers('$indexer')/search.status" -AcceptedStatus @(404)
$previousStart = [DateTimeOffset]::MinValue
if (-not ($baseline -is [System.Collections.IDictionary] -and $baseline.Contains('AcceptedStatus'))) {
    $starts = @(Get-IndexerResults $baseline | Where-Object { $_.startTime } | ForEach-Object { ConvertTo-IndexerTimestamp $_.startTime } | Sort-Object -Descending)
    $previousStart = if ($starts.Count) { $starts[0] } else { [DateTimeOffset]::MinValue }
}
$triggerStart = [DateTimeOffset]::UtcNow
$null = Invoke-SearchRequest @request -Method PUT -Path "indexers('$indexer')" -Body $definitions.Indexer
$null = Invoke-SearchRequest @request -Method POST -Path "indexers('$indexer')/search.run" -AcceptedStatus @(409)
$deadline = [DateTimeOffset]::UtcNow.AddMinutes($IndexingTimeoutMinutes)
$observedNewRun = $false
do {
    $status = Invoke-SearchRequest @request -Path "indexers('$indexer')/search.status"
    $fresh = @(Get-FreshIndexerResult $status $triggerStart $previousStart)
    # Tolerate bounded clock skew only after observing a new in-progress execution.
    if (-not $fresh.Count) {
        $fresh = @(Get-IndexerResults $status | Where-Object {
            $_.startTime -and (ConvertTo-IndexerTimestamp $_.startTime) -gt $previousStart -and
            (ConvertTo-IndexerTimestamp $_.startTime) -ge $triggerStart.AddSeconds(-5) -and
            ($_.status -eq 'inProgress' -or $observedNewRun)
        } | Sort-Object { ConvertTo-IndexerTimestamp $_.startTime } -Descending | Select-Object -First 1)
    }
    if ($fresh.Count) {
        $run = $fresh[0]
        $observedNewRun = $true
        if ($run.status -ne 'inProgress') {
            $errors = @($run.errors | Where-Object { $null -ne $_ }).Count
            $warnings = @($run.warnings | Where-Object { $null -ne $_ }).Count
            Write-Host "Fresh indexer execution: status=$($run.status); processed=$($run.itemsProcessed); failed=$($run.itemsFailed); errors=$errors; warnings=$warnings."
            if ($run.status -ne 'success' -or [int]$run.itemsFailed -ne 0 -or $errors -gt 0) { throw 'Fresh indexer execution failed. Inspect execution history manually for sanitized diagnostics; no automatic reset/rebilling is attempted.' }
            break
        }
    }
    if ([DateTimeOffset]::UtcNow -ge $deadline) { throw "Indexer polling timed out after $IndexingTimeoutMinutes minutes (new execution observed=$observedNewRun). See scripts/README.md for manual status/run instructions. No reset was attempted." }
    Wait-BoundedDelay 10
} while ($true)

# Eventual visibility can lag a successful run; use a separate bounded query check.
$populated = $false
$categoryIds = (Get-PdfCategoryIds) -join ','
for ($attempt = 1; $attempt -le 6; $attempt++) {
    $count = Invoke-SearchRequest @request -Path "indexes('$index')/docs/`$count"
    $query = Invoke-SearchRequest @request -Method POST -Path "indexes('$index')/docs/search.post.search" -Body @{
        search = '*'; queryType = 'simple'; count = $true; top = 1; select = 'chunk_id,content,title,url,page_number,category'
    }
    $invalidCategories = Invoke-SearchRequest @request -Method POST -Path "indexes('$index')/docs/search.post.search" -Body @{
        search = '*'; count = $true; top = 0
        filter = "category eq null or not search.in(category, '$categoryIds', ',')"
    }
    if ([long]$count -gt 0 -and @($query.value).Count -gt 0 -and
        $null -ne $invalidCategories.'@odata.count' -and [long]$invalidCategories.'@odata.count' -eq 0 -and
        -not [string]::IsNullOrWhiteSpace([string]$query.value[0].content) -and
        -not [string]::IsNullOrWhiteSpace([string]$query.value[0].title) -and
        -not [string]::IsNullOrWhiteSpace([string]$query.value[0].url) -and [int]$query.value[0].page_number -gt 0) {
        $populated = $true
        Write-Host "Search verified: $count chunks, citation metadata and known categories on every chunk. Document content was not logged."
        break
    }
    if ($attempt -lt 6) { Wait-BoundedDelay ([Math]::Min(30, [int][Math]::Pow(2, $attempt))) }
}
if (-not $populated) { throw 'Indexer reported success but verification did not prove populated chunks, citation metadata and known categories on every chunk. Re-upload existing PDFs with category metadata and reprocess them. Agent/app deployment stopped; no reset or deletion was attempted.' }
$pageRecords = @(Get-SearchPageRecords -Values $values -IndexName $index -RequestTimeoutSeconds $RequestTimeoutSeconds)
if ($pageRecords.Count -eq 0) { throw 'Page verification returned no records. No application switch is permitted.' }
Assert-PageChunks $pageRecords
Write-Host "Page ingestion verified: $($pageRecords.Count) records; one chunk per document/page with identical positive page endpoints."