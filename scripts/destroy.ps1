#requires -Version 7.0
# Compatibility alias only. Never bypass teardown ownership or typed confirmations.
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param([string]$ResourceGroupName, [string]$EnvironmentName, [string]$SubscriptionId, [switch]$AllowUnmanagedResourceGroup)
& (Join-Path $PSScriptRoot 'teardown.ps1') @PSBoundParameters
