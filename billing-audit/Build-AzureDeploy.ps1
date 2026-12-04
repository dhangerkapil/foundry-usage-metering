#Requires -Version 7.0
<#
.SYNOPSIS
    Builds azuredeploy.json, the template behind the Deploy to Azure button, from azuredeploy.bicep.

.DESCRIPTION
    azuredeploy.json contains the workbook and both dashboards from this repository, so build it again after changing
    any of them, azuredeploy.bicep, main.bicep, audit-tables.bicep, grafana-dashboard.bicep or modules/. The
    Validate workflow fails when the committed azuredeploy.json differs from a fresh build.

    Needs the Azure CLI's Bicep (az bicep install). The workflow pins the Bicep version this file was last built with,
    so build it with that version: az bicep install --version v0.49.2.

.PARAMETER Check
    Don't write the file: compare a fresh build with the committed azuredeploy.json, and fail if they differ. The Bicep
    version and template hash in metadata._generator are ignored.

.EXAMPLE
    ./billing-audit/Build-AzureDeploy.ps1
#>
[CmdletBinding()]
param([switch] $Check)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'azuredeploy.bicep'
$target = Join-Path $PSScriptRoot 'azuredeploy.json'
$built = Join-Path ([IO.Path]::GetTempPath()) "azuredeploy-$([guid]::NewGuid().ToString('n')).json"
try {
    az bicep build --file $source --outfile $built
    if ($LASTEXITCODE -ne 0) { throw "az bicep build failed for $source." }
    if (-not $Check) {
        # LF line endings on every platform, so a build on Windows and one on Linux give the same file.
        [IO.File]::WriteAllText($target, ([IO.File]::ReadAllText($built) -replace "`r`n", "`n"))
        Write-Host "Wrote $target ($((Get-Item $target).Length) bytes)."
        return
    }
    $normalize = {
        param($Path)
        $o = Get-Content -Raw $Path | ConvertFrom-Json -Depth 100 -AsHashtable
        if ($o.metadata) { $o.metadata.Remove('_generator') }
        $o | ConvertTo-Json -Depth 100 -Compress
    }
    if (-not (Test-Path $target)) { throw "$target is missing. Run ./billing-audit/Build-AzureDeploy.ps1 and commit it." }
    if ((& $normalize $built) -cne (& $normalize $target)) {
        throw "azuredeploy.json is out of date with azuredeploy.bicep or the files it loads. Run ./billing-audit/Build-AzureDeploy.ps1 and commit the result."
    }
    Write-Host 'azuredeploy.json matches a fresh build of azuredeploy.bicep.'
}
finally {
    Remove-Item $built -ErrorAction SilentlyContinue
}
