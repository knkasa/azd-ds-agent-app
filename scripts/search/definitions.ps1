#requires -Version 7.0
# Pure payload builder; no network calls, tokens, files or resource changes.
function New-PageSearchDefinitions {
    param([System.Collections.IDictionary]$Values)
    $base = New-SearchDefinitions $Values
    if ($base.IndexName.Length -gt 90) { throw 'Physical-page index names must be at most 90 characters.' }
    $work = "$($base.IndexName)-page-work"
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$($Values.AZURE_STORAGE_RESOURCE_ID)/$($base.IndexName)"))).ToLowerInvariant()
    $container = 'cu-pages-' + $hash.Substring(0, 24)
    $skill = $base.Skillset.skills[0]
    $skill.chunkingProperties = @{ method = 'fixedSize'; unit = 'characters'; maximumLength = 50000; overlapLength = 0 }
    $context = '/document/text_sections/*'
    $skillset = "$work-content-skills"
    $source = "$work-pdf-source"
    $indexer = "$work-pdf-indexer"
    $fields = @($base.Index.fields | Where-Object { $_.name -in @('chunk_id', 'parent_id', 'content', 'url', 'page_number', 'page_number_end') })
    $fields += @{ name = 'ordinal'; type = 'Edm.Int32'; retrievable = $true }
    $embedding = $base.Skillset.skills[1]
    $embedding.context = '/document'
    $embedding.inputs = @(@{ name = 'text'; source = '/document/content' })
    $embedding.outputs = @(@{ name = 'embedding'; targetName = 'page_vector' })
    $embeddingSkillset = "$($base.IndexName)-page-embedding-skills"
    $embeddingSource = "$($base.IndexName)-page-json-source"
    return [ordered]@{
        IndexName = $base.IndexName; Index = $base.Index
        WorkIndexName = $work; ContainerName = $container
        WorkIndex = @{ name = $work; fields = $fields }
        DataSource = @{
            name = $source; type = 'azureblob'; credentials = $base.DataSource.credentials
            container = @{ name = $container; query = 'pages/' }; dataDeletionDetectionPolicy = $null
        }
        Skillset = @{
            name = $skillset; cognitiveServices = $base.Skillset.cognitiveServices; skills = @($skill)
            indexProjections = @{
                selectors = @(@{
                    targetIndexName = $work; parentKeyFieldName = 'parent_id'; sourceContext = $context
                    mappings = @(
                        @{ name = 'content'; source = "$context/content" }
                        @{ name = 'url'; source = '/document/metadata_storage_path' }
                        @{ name = 'page_number'; source = "$context/locationMetadata/pageNumberFrom" }
                        @{ name = 'page_number_end'; source = "$context/locationMetadata/pageNumberTo" }
                        @{ name = 'ordinal'; source = "$context/locationMetadata/ordinalPosition" }
                    )
                })
                parameters = @{ projectionMode = 'skipIndexingParentDocuments' }
            }
        }
        Indexer = @{
            name = $indexer; dataSourceName = $source; targetIndexName = $work; skillsetName = $skillset
            disabled = $false; schedule = $null; fieldMappings = @(); parameters = $base.Indexer.parameters
        }
        EmbeddingDataSource = @{
            name = $embeddingSource; type = 'azureblob'; credentials = $base.DataSource.credentials
            container = @{ name = $container; query = 'assembled/' }; dataDeletionDetectionPolicy = $null
        }
        EmbeddingSkillset = @{ name = $embeddingSkillset; skills = @($embedding) }
        EmbeddingIndexer = @{
            name = "$($base.IndexName)-page-json-indexer"; dataSourceName = $embeddingSource
            targetIndexName = $base.IndexName; skillsetName = $embeddingSkillset
            disabled = $false; schedule = $null
            fieldMappings = @($base.Index.fields | Where-Object { $_.name -ne 'content_vector' } | ForEach-Object {
                @{ sourceFieldName = $_.name; targetFieldName = $_.name }
            })
            outputFieldMappings = @(@{ sourceFieldName = '/document/page_vector'; targetFieldName = 'content_vector' })
            parameters = @{
                maxFailedItems = 0; maxFailedItemsPerBatch = 0
                configuration = @{
                    parsingMode = 'json'; indexedFileNameExtensions = '.json'
                    failOnUnsupportedContentType = $true; failOnUnprocessableDocument = $true
                }
            }
        }
    }
}

function Assert-ContentUnderstandingIndex {
    param([object]$Existing)
    if ($Existing -is [System.Collections.IDictionary] -and $Existing.Contains('AcceptedStatus') -and $Existing.AcceptedStatus -eq 404) { return }
    if ('page_number_end' -notin @($Existing.fields.name)) {
        throw 'Use -IndexName with a new Content Understanding index; retain the legacy index and pipeline for rollback.'
    }
}

function Assert-PageChunks {
    param([AllowEmptyCollection()][object[]]$Rows)
    $pages = [Collections.Generic.Dictionary[string, Collections.Generic.HashSet[int]]]::new([StringComparer]::Ordinal)
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($row in $Rows) {
        $parent = [string]$row.parent_id
        $page = [int]$row.page_number
        if ([string]::IsNullOrWhiteSpace($parent) -or [string]::IsNullOrWhiteSpace([string]$row.chunk_id) -or
            $page -lt 1 -or [int]$row.page_number_end -ne $page -or -not $ids.Add([string]$row.chunk_id)) {
            throw 'Page ingestion requires unique chunk IDs, a parent ID and identical positive page endpoints. No automatic reset or conversion is performed.'
        }
        if (-not $pages.ContainsKey($parent)) { $pages[$parent] = [Collections.Generic.HashSet[int]]::new() }
        if (-not $pages[$parent].Add($page)) { throw 'Multiple chunks exist for the same document/page. Use a new page-level index.' }
    }
}

function New-SearchDefinitions {
    param([System.Collections.IDictionary]$Values)
    $index = Get-RequiredValue $Values 'AZURE_SEARCH_INDEX_NAME'
    $dataSource = "$index-pdf-source"
    $skillset = "$index-content-skills"
    $indexer = "$index-pdf-indexer"
    foreach ($name in @($index, $dataSource, $skillset, $indexer)) {
        if ($name -notmatch '^[a-z0-9][a-z0-9-]{0,126}[a-z0-9]$' -or $name.Contains('--')) { throw 'Search names must be 2-128 lowercase letters/digits/hyphens without consecutive hyphens.' }
    }
    $resourceUri = Assert-HttpsEndpoint (Get-RequiredValue $Values 'AZURE_OPENAI_ENDPOINT') 'AZURE_OPENAI_ENDPOINT' '^[a-z0-9-]+\.(services\.ai|openai)\.azure\.com$'
    $billing = Assert-HttpsEndpoint (Get-RequiredValue $Values 'FOUNDRY_ACCOUNT_ENDPOINT') 'FOUNDRY_ACCOUNT_ENDPOINT' '^[a-z0-9-]+\.(services\.ai|cognitiveservices)\.azure\.com$'
    $deployment = Get-RequiredValue $Values 'EMBEDDING_MODEL_DEPLOYMENT_NAME'
    $descriptionModel = Get-RequiredValue $Values 'CONTENT_UNDERSTANDING_MODEL_NAME'
    $descriptionDeployment = Get-RequiredValue $Values 'CONTENT_UNDERSTANDING_MODEL_DEPLOYMENT_NAME'
    $model = Get-RequiredValue $Values 'EMBEDDING_MODEL_NAME'
    $dimensions = [int](Get-RequiredValue $Values 'EMBEDDING_DIMENSIONS')
    $maximum = switch ($model) {
        'text-embedding-3-small' { 1536 }
        'text-embedding-3-large' { 3072 }
        'text-embedding-ada-002' { 1536 }
        default { throw 'Unsupported embedding model for the Azure OpenAI skill/vectorizer.' }
    }
    if ($dimensions -lt 1 -or $dimensions -gt $maximum -or ($model -eq 'text-embedding-ada-002' -and $dimensions -ne 1536)) { throw 'Embedding dimensions do not match the model.' }
    $storageId = Get-RequiredValue $Values 'AZURE_STORAGE_RESOURCE_ID'
    if ($storageId -notmatch '^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/;]+/providers/Microsoft.Storage/storageAccounts/[a-z0-9]+$') { throw 'Invalid Storage resource ID; no connection keys or SAS credentials are accepted.' }
    $embeddingParameters = @{ resourceUri = $resourceUri; deploymentId = $deployment; modelName = $model }
    $context = '/document/text_sections/*'
    return [ordered]@{
        IndexName = $index
        DataSourceName = $dataSource
        SkillsetName = $skillset
        IndexerName = $indexer
        Index = [ordered]@{
            name = $index
            fields = @(
                @{ name = 'chunk_id'; type = 'Edm.String'; key = $true; searchable = $true; retrievable = $true; analyzer = 'keyword' }
                @{ name = 'parent_id'; type = 'Edm.String'; filterable = $true; retrievable = $true }
                @{ name = 'content'; type = 'Edm.String'; searchable = $true; retrievable = $true }
                @{ name = 'title'; type = 'Edm.String'; searchable = $true; retrievable = $true }
                @{ name = 'url'; type = 'Edm.String'; retrievable = $true; filterable = $true }
                @{ name = 'page_number'; type = 'Edm.Int32'; retrievable = $true; filterable = $true }
                @{ name = 'content_vector'; type = 'Collection(Edm.Single)'; searchable = $true; retrievable = $false
                    dimensions = $dimensions; vectorSearchProfile = 'vector-profile' }
                @{ name = 'category'; type = 'Edm.String'; filterable = $true; retrievable = $true }
                @{ name = 'page_number_end'; type = 'Edm.Int32'; retrievable = $true; filterable = $true }
            )
            vectorSearch = @{
                algorithms = @(@{ name = 'hnsw-algorithm'; kind = 'hnsw'; hnswParameters = @{ metric = 'cosine'; m = 4; efConstruction = 400; efSearch = 100 } })
                profiles = @(@{ name = 'vector-profile'; algorithm = 'hnsw-algorithm'; vectorizer = 'embedding-vectorizer' })
                vectorizers = @(@{ name = 'embedding-vectorizer'; kind = 'azureOpenAI'; azureOpenAIParameters = $embeddingParameters })
            }
            semantic = @{
                defaultConfiguration = 'default-semantic'
                configurations = @(@{ name = 'default-semantic'; prioritizedFields = @{
                    titleField = @{ fieldName = 'title' }; prioritizedContentFields = @(@{ fieldName = 'content' })
                } })
            }
        }
        DataSource = [ordered]@{
            name = $dataSource; type = 'azureblob'
            credentials = @{ connectionString = "ResourceId=$storageId;" }
            container = @{ name = (Get-RequiredValue $Values 'AZURE_STORAGE_CONTAINER_NAME') }
            # No deletion policy: neither local omissions nor soft-deleted blobs trigger automatic deletion.
            dataDeletionDetectionPolicy = $null
        }
        Skillset = [ordered]@{
            name = $skillset
            cognitiveServices = @{
                '@odata.type' = '#Microsoft.Azure.Search.AIServicesByIdentity'
                subdomainUrl = $billing
                identity = $null
            }
            skills = @(
                @{
                    '@odata.type' = '#Microsoft.Skills.Util.ContentUnderstandingSkill'
                    name = 'pdf-content'; context = '/document'
                    modelName = $descriptionModel; modelDeployment = $descriptionDeployment
                    extractionOptions = @('locationMetadata')
                    inputs = @(@{ name = 'file_data'; source = '/document/file_data' })
                    outputs = @(@{ name = 'text_sections'; targetName = 'text_sections' })
                }
                @{
                    '@odata.type' = '#Microsoft.Skills.Text.AzureOpenAIEmbeddingSkill'
                    name = 'chunk-embedding'; context = $context; resourceUri = $resourceUri
                    deploymentId = $deployment; modelName = $model; dimensions = $dimensions
                    inputs = @(@{ name = 'text'; source = "$context/content" })
                    outputs = @(@{ name = 'embedding'; targetName = 'vector' })
                }
            )
            indexProjections = @{
                selectors = @(@{
                    targetIndexName = $index; parentKeyFieldName = 'parent_id'; sourceContext = $context
                    mappings = @(
                        @{ name = 'content'; source = "$context/content" }
                        @{ name = 'title'; source = '/document/metadata_storage_name' }
                        @{ name = 'url'; source = '/document/metadata_storage_path' }
                        @{ name = 'page_number'; source = "$context/locationMetadata/pageNumberFrom" }
                        @{ name = 'content_vector'; source = "$context/vector" }
                        @{ name = 'category'; source = '/document/category' }
                        @{ name = 'page_number_end'; source = "$context/locationMetadata/pageNumberTo" }
                    )
                })
                parameters = @{ projectionMode = 'skipIndexingParentDocuments' }
            }
        }
        Indexer = [ordered]@{
            name = $indexer; dataSourceName = $dataSource; targetIndexName = $index; skillsetName = $skillset
            fieldMappings = @(@{
                sourceFieldName = 'category'; targetFieldName = 'category'
                mappingFunction = @{ name = 'urlDecode' }
            })
            disabled = $false; schedule = $null
            parameters = @{
                maxFailedItems = 0; maxFailedItemsPerBatch = 0
                configuration = @{
                    allowSkillsetToReadFileData = $true; dataToExtract = 'allMetadata'; indexedFileNameExtensions = '.pdf'
                    failOnUnsupportedContentType = $true; failOnUnprocessableDocument = $true
                }
            }
        }
    }
}