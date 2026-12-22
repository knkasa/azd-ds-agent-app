#requires -Version 7.0
<#
.SYNOPSIS
Upload only PDFs under sample-data, skipping unchanged SHA256 hashes and categories.
.DESCRIPTION
Changed local PDFs intentionally replace their exact matching blob; absent local PDFs never
delete remote blobs. Existing unrelated blobs (without this uploader's metadata) are refused.
No account keys, SAS tokens, public-IP lookup, container creation or firewall changes are used.
#>
[CmdletBinding()]
param([string]$EnvironmentName, [switch]$NonInteractive)
. (Join-Path $PSScriptRoot 'common.ps1')
$files = @(Get-LocalPdfFiles)
$categoryMap = Get-Content -LiteralPath (Join-Path $script:RepositoryRoot 'sample-data/category-map.json') -Raw | ConvertFrom-Json -AsHashtable
$categories = New-PdfCategoryAssignments -PdfKeys @($files | ForEach-Object { Get-RelativePdfKey $_.FullName }) -CategoryMap $categoryMap
$values = Get-AzdValues $EnvironmentName
Assert-RetainedTarget $values
$account = Get-RequiredValue $values 'AZURE_STORAGE_ACCOUNT_NAME'
$container = Get-RequiredValue $values 'AZURE_STORAGE_CONTAINER_NAME'
$subscription = Get-RequiredValue $values 'AZURE_SUBSCRIPTION_ID'
$environment = Get-RequiredValue $values 'AZURE_ENV_NAME'
$null = Assert-Operator $subscription -AllowServicePrincipal:$NonInteractive
Assert-StorageFirewall $values
$baseArguments = @('--account-name', $account, '--container-name', $container, '--auth-mode', 'login', '--subscription', $subscription)
$uploaded = 0
$skipped = 0
foreach ($file in $files) {
    $key = Get-RelativePdfKey $file.FullName
    $sha = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $probe = Invoke-StorageCli -Arguments (@('storage', 'blob', 'exists', '--name', $key) + $baseArguments) -Operation 'Check PDF blob access/existence'
    if ($probe -isnot [System.Collections.IDictionary] -or -not $probe.Contains('exists') -or $probe.exists -isnot [bool]) { throw 'Blob existence check did not return a boolean result.' }
    $exists = $probe.exists
    $blob = $null
    if ($exists) {
        $blob = Invoke-StorageCli -Arguments (@('storage', 'blob', 'show', '--name', $key) + $baseArguments) -Operation 'Read PDF blob hash/properties'
    }
    $plan = New-PdfUploadPlan -Sha256 $sha -EnvironmentName $environment -Exists:$exists -Blob $blob -Category $categories[$key]
    if ($plan.Skip) { Write-Host "Unchanged PDF: $key"; $skipped++; continue }
    if ($exists) { Write-Host "Changed local PDF or category intentionally replaces its matching blob: $key" }
    else { Write-Host "New PDF: $key" }
    $metadataArguments = @('--metadata')
    foreach ($name in $plan.Metadata.Keys) { $metadataArguments += "$name=$($plan.Metadata[$name])" }
    $null = Invoke-StorageCli -Arguments (@('storage', 'blob', 'upload', '--name', $key, '--file', $file.FullName,
        '--overwrite', 'true', '--content-type', 'application/pdf', '--no-progress') +
        $baseArguments + $plan.Preconditions + $metadataArguments) -Operation 'Upload PDF with hash metadata and concurrent-write protection'
    $uploaded++
}
Write-Host "PDF upload complete: uploaded=$uploaded; unchanged=$skipped. No remote files were deleted."