#requires -Version 7.0
<#
.SYNOPSIS
Delete the ENTIRE explicitly confirmed resource group, not only azd-managed resources.
.DESCRIPTION
Supports -WhatIf. Requires the exact subscription ID and resource group typed interactively;
-Confirm:$false does not bypass these checks. Unowned groups need -AllowUnmanagedResourceGroup
and a further full-group confirmation. azd state is preserved; no purge is ever attempted.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$ResourceGroupName,
    [string]$EnvironmentName,
    [string]$SubscriptionId,
    [switch]$AllowUnmanagedResourceGroup
)
. (Join-Path $PSScriptRoot 'common.ps1')
$values = @{}
if ($EnvironmentName -or -not $ResourceGroupName -or -not $SubscriptionId) { $values = Get-AzdValues $EnvironmentName }
if (-not $EnvironmentName -and $values.Contains('AZURE_ENV_NAME')) { $EnvironmentName = [string]$values.AZURE_ENV_NAME }
if (-not $ResourceGroupName) { $ResourceGroupName = Get-RequiredValue $values 'AZURE_RESOURCE_GROUP' }
if (-not $SubscriptionId) { $SubscriptionId = Get-RequiredValue $values 'AZURE_SUBSCRIPTION_ID' }
if ($values.Contains('AZURE_RESOURCE_GROUP') -and $values.AZURE_RESOURCE_GROUP -ine $ResourceGroupName) { throw 'Resource group differs from the selected environment. Refusing cross-environment teardown.' }
if ($values.Contains('AZURE_SUBSCRIPTION_ID') -and $values.AZURE_SUBSCRIPTION_ID -ine $SubscriptionId) { throw 'Subscription differs from the selected environment. Refusing teardown.' }
foreach ($name in @('AZURE_RESOURCE_GROUP', 'AZURE_SUBSCRIPTION_ID')) {
    $provided = if ($name -eq 'AZURE_RESOURCE_GROUP') { $ResourceGroupName } else { $SubscriptionId }
    if ($values.Contains('RAG_TARGET_' + $name) -and $values['RAG_TARGET_' + $name] -ine $provided) { throw 'Pinned deployment target differs. Refusing teardown.' }
}
$guid = [guid]::Empty
if (-not [guid]::TryParse($SubscriptionId, [ref]$guid)) { throw 'SubscriptionId must be an exact GUID.' }
$SubscriptionId = [string]$guid
if ($ResourceGroupName -notmatch '^[\p{L}\p{N}_().-]{1,90}$' -or $ResourceGroupName.EndsWith('.')) { throw 'Invalid ResourceGroupName.' }
$null = Assert-Operator $SubscriptionId
$group = Invoke-AzJson @('group', 'show', '--name', $ResourceGroupName, '--subscription', $SubscriptionId) -Operation 'Read exact teardown resource group'
if ($group.id -ine "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName") { throw 'Resource group ID/subscription did not match exactly.' }
$owned = Test-OwnedResourceGroup $group $EnvironmentName
if ($group.Contains('tags') -and $null -ne $group.tags -and $group.tags.Contains('azd-env-name') -and
    $EnvironmentName -and $group.tags['azd-env-name'] -cne $EnvironmentName) {
    throw 'Resource group belongs to a different marked environment; refusing cross-environment deletion even with the unmanaged switch.'
}
if (-not $owned -and -not $AllowUnmanagedResourceGroup) { throw 'Group lacks matching environment/template ownership tags. Refusing deletion without explicit -AllowUnmanagedResourceGroup.' }
$resources = @(Invoke-AzJson @('resource', 'list', '--resource-group', $ResourceGroupName, '--subscription', $SubscriptionId,
    '--query', '[].{name:name,type:type,location:location}') -Operation 'List every resource included in full-group deletion')
Write-Warning "ENTIRE resource group will be deleted, including unrelated resources: $($group.name) in $SubscriptionId"
foreach ($resource in $resources) { Write-Host "$($resource.type) | $($resource.name) | $($resource.location)" }
Write-Host "Listed resources: $($resources.Count). Resource group deletion also covers nested/hidden resources."
if ($WhatIfPreference) {
    $null = $PSCmdlet.ShouldProcess($group.id, 'Delete ENTIRE resource group and all of its resources')
    Write-Host 'WhatIf: no deletion, prompts, environment changes or purge performed.'
    return
}
if ((Read-RequiredInput 'Type the exact subscription GUID to confirm the deletion subscription') -cne $SubscriptionId) { throw 'Subscription confirmation did not match.' }
if ((Read-RequiredInput 'Type the exact resource group name to confirm deleting ALL its resources') -cne $group.name) { throw 'Resource group confirmation did not match.' }
if (-not $owned) {
    if ((Read-RequiredInput "UNMANAGED group: type DELETE ENTIRE RESOURCE GROUP $($group.name)") -cne "DELETE ENTIRE RESOURCE GROUP $($group.name)") {
        throw 'Unmanaged whole-group deletion confirmation did not match.'
    }
}
if ($PSCmdlet.ShouldProcess($group.id, 'Delete ENTIRE resource group and all of its resources')) {
    $null = Invoke-Native -Command az -Arguments @('group', 'delete', '--name', $ResourceGroupName, '--subscription', $SubscriptionId,
        '--yes', '--only-show-errors', '--output', 'none') -Operation 'Delete explicitly confirmed entire resource group'
    Write-Host 'Resource group deletion completed. Local azd state is preserved. Foundry/Storage soft-deleted resources and retained names may need manual recovery/purge review; nothing was purged.'
}