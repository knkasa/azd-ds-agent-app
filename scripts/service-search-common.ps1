#requires -Version 7.0
. (Join-Path $PSScriptRoot 'common.ps1')

function Read-ServiceSearchAzureJson {
    param([guid]$SubscriptionId, [string[]]$Arguments, [string]$Query)
    $result = Invoke-Native -Command az -Arguments ($Arguments + @('--subscription', $SubscriptionId.ToString(),
        '--query', $Query, '--only-show-errors', '--output', 'json')) -Operation 'Read preview deployment target'
    try { return ConvertFrom-Json -InputObject $result.Output -AsHashtable -ErrorAction Stop }
    catch { throw 'Azure returned an invalid deployment target response; its contents were suppressed.' }
}

function Wait-ServiceSearchRevision {
    param([guid]$SubscriptionId, [string]$ResourceGroupName, [string]$AppName, [string]$ImageTag)
    $expected = "$AppName--$ImageTag"
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes(5)
    do {
        $status = Read-ServiceSearchAzureJson -SubscriptionId $SubscriptionId `
            -Arguments @('containerapp', 'show', '--resource-group', $ResourceGroupName, '--name', $AppName) `
            -Query '{latest:properties.latestRevisionName,ready:properties.latestReadyRevisionName,state:properties.provisioningState}'
        if ($status.state -eq 'Failed') { throw "App update failed: $AppName. Inspect the revision before recovery." }
        if ($status.latest -eq $expected -and $status.ready -eq $expected -and $status.state -eq 'Succeeded') { return }
        Start-Sleep -Seconds 5
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw "Revision did not become ready: $expected. No automatic rollback or further app update was attempted."
}

function Build-ServiceSearchImages {
    param([guid]$SubscriptionId, [string]$RegistryName, [string]$ImageTag)
    Push-Location $script:RepositoryRoot
    try {
        foreach ($build in @(
            @{ Image = "service-search-backend:$ImageTag"; File = 'apps\backend\Dockerfile.preview'; Context = '.' },
            @{ Image = "service-search-frontend:$ImageTag"; File = 'apps\frontend\Dockerfile'; Context = 'apps\frontend' }
        )) {
            $null = Invoke-Native -Command az -Arguments @('acr', 'build', '--subscription', $SubscriptionId.ToString(),
                '--registry', $RegistryName, '--image', $build.Image, '--file', $build.File, $build.Context,
                '--no-logs', '--only-show-errors', '--output', 'none') -Operation 'Build preview image in existing ACR'
        }
    }
    finally { Pop-Location }
}

function Invoke-ServiceSearchPrivateDeployment {
    param([guid]$SubscriptionId, [string]$ResourceGroupName, [System.Collections.IDictionary]$Parameters)
    $directory = Join-Path ([IO.Path]::GetTempPath()) ('benefit-search-' + [guid]::NewGuid().ToString('N'))
    $file = Join-Path $directory 'parameters.json'
    try {
        if ($IsWindows) {
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $acl.SetAccessRuleProtection($true, $false)
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl',
                'ContainerInherit,ObjectInherit', 'None', 'Allow'))
            $null = [IO.FileSystemAclExtensions]::CreateDirectory($acl, $directory)
        }
        else {
            $null = [IO.Directory]::CreateDirectory($directory)
            [IO.File]::SetUnixFileMode($directory, [IO.UnixFileMode]::UserRead -bor
                [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        }
        $values = @{}
        foreach ($key in $Parameters.Keys) { $values[$key] = @{ value = $Parameters[$key] } }
        $json = @{
            '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters = $values
        } | ConvertTo-Json -Depth 10 -Compress
        [IO.File]::WriteAllText($file, $json, [Text.UTF8Encoding]::new($false))
        $result = Invoke-Native -Command az -Arguments @('deployment', 'group', 'create',
            '--subscription', $SubscriptionId.ToString(), '--resource-group', $ResourceGroupName,
            '--name', 'benefit-search-apps', '--template-file', (Join-Path $script:RepositoryRoot 'infra\service-search\apps.bicep'),
            '--parameters', "@$file", '--only-show-errors', '--output', 'none') `
            -Operation 'Provision authenticated preview applications' -SuppressDiagnostics -AllowFailure
        if ($result.ExitCode -ne 0) {
            throw 'Preview application provisioning failed. Output was suppressed to protect credentials; inspect the benefit-search-apps deployment in Azure Portal.'
        }
    }
    finally {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Force }
    }
}
