<#
.SYNOPSIS
    Writes the two billing audit dashboards with your values filled in, ready to import into Azure
    Monitor dashboards with Grafana or to deploy with grafana-dashboard.bicep.

.DESCRIPTION
    Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard deploys both dashboards for you. Use this
    script instead when you add them by hand or from your own pipeline. It fills in the
    placeholders of grafana/foundry-billing-audit-dashboard.json and grafana/claude-ccu-dashboard.json
    the same way the deploy script does, and writes two files for each dashboard to -OutputFolder:

    - <name>.json: the dashboard, to import in the Azure portal under Azure Monitor > Dashboards
      with Grafana > New > Import.
    - <name>.parameters.json: the parameters for grafana-dashboard.bicep, to deploy with
      az deployment group create.

    It reads nothing from Azure and changes nothing there. With the values the deploy script finds,
    which its -WhatIf returns as AuditWorkspace, Location, LogsWorkspaceResourceId and
    FoundrySubscriptions, and the same -Tags, the files are identical to what it deploys. Each
    dashboard links to the other by its resource name, so create them with the names you pass here,
    in -SubscriptionId and -ResourceGroup.

.PARAMETER SubscriptionId
    Subscription the two dashboards go in.

.PARAMETER ResourceGroup
    Resource group the two dashboards go in.

.PARAMETER TenantId
    Directory (tenant) ID, for the links between the dashboards.
    az account show --subscription <subscription-id> --query tenantId -o tsv prints it.

.PARAMETER WorkspaceResourceId
    Resource ID of the audit workspace. The deploy script's -WhatIf returns it as AuditWorkspace.

.PARAMETER LogsWorkspaceResourceId
    Resource IDs of the workspaces that receive Foundry's AzureOpenAIRequestUsage logs. The deploy
    script's -WhatIf returns the fewest that cover every Foundry resource, as
    LogsWorkspaceResourceId. Default: the audit workspace, as the deploy script does when it finds
    none. The Claude (CCU) dashboard doesn't use them.

.PARAMETER FoundrySubscriptionId
    Subscriptions in which the request-level dashboard lists Foundry resources (kinds AIServices and
    OpenAI) from Azure Resource Graph. The deploy script's -WhatIf returns the subscriptions where
    it found them, as FoundrySubscriptions. Default: -SubscriptionId.

.PARAMETER FoundryResourceGroup
    Only list Foundry resources in these resource groups.

.PARAMETER FoundryLocation
    Only list Foundry resources in these regions, for example westeurope, swedencentral.

.PARAMETER FoundryResourceId
    List exactly these Foundry resources. Their subscriptions replace -FoundrySubscriptionId, and
    -FoundryResourceGroup and -FoundryLocation are ignored. Use it only if you deployed with
    -FoundryResourceId; the deploy script's -WhatIf returns the IDs as FoundryResources.

.PARAMETER WorkbookResourceId
    Resource ID of the billing audit workbook, for each dashboard's link to it. Without it, that
    link is empty.

.PARAMETER GrafanaAuditDashboardName
    Resource name of the request-level dashboard. Default foundry-billing-audit.

.PARAMETER GrafanaDashboardName
    Resource name of the Claude (CCU) dashboard. Default claude-ccu-billing-audit.

.PARAMETER Location
    Region in the parameters files. The deploy script uses the audit workspace's region, which its
    -WhatIf returns as Location. Default: none, so grafana-dashboard.bicep uses the resource group's
    region.

.PARAMETER Tags
    Azure tags in the parameters files. Pass the deploy script's -Tags to match it. Default
    purpose=foundry-billing-audit, as in the deploy script.

.PARAMETER OutputFolder
    Folder for the four files, created if it doesn't exist. Default: grafana-dashboards in the
    current folder.

.EXAMPLE
    $plan = ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit -FoundrySubscriptionId 11111111-1111-1111-1111-111111111111 -WhatIf
    ./billing-audit/Build-GrafanaDashboard.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit -TenantId 22222222-2222-2222-2222-222222222222 `
        -WorkspaceResourceId $plan.AuditWorkspace -Location $plan.Location `
        -LogsWorkspaceResourceId $plan.LogsWorkspaceResourceId -FoundrySubscriptionId $plan.FoundrySubscriptions `
        -WorkbookResourceId /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-foundry-billing-audit/providers/Microsoft.Insights/workbooks/<workbook-guid>

    The deploy script's -WhatIf finds the values and changes nothing; this script then writes
    foundry-billing-audit.json, claude-ccu-billing-audit.json and their .parameters.json files to
    ./grafana-dashboards.

.EXAMPLE
    ./billing-audit/Build-GrafanaDashboard.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit -TenantId 22222222-2222-2222-2222-222222222222 `
        -WorkspaceResourceId /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-foundry-billing-audit/providers/Microsoft.OperationalInsights/workspaces/law-foundry-billing-audit `
        -LogsWorkspaceResourceId /subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-monitoring/providers/Microsoft.OperationalInsights/workspaces/law-foundry-logs `
        -FoundrySubscriptionId 11111111-1111-1111-1111-111111111111 -FoundryLocation westeurope

    The same, with the values entered by hand, for the Foundry resources in West Europe and no
    workbook link.
#>

#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $ResourceGroup,
    [Parameter(Mandatory)][string] $TenantId,
    [Parameter(Mandatory)][string] $WorkspaceResourceId,
    [string[]] $LogsWorkspaceResourceId,
    [string[]] $FoundrySubscriptionId,
    [string[]] $FoundryResourceGroup,
    [string[]] $FoundryLocation,
    [string[]] $FoundryResourceId,
    [string] $WorkbookResourceId,
    [string] $GrafanaAuditDashboardName = 'foundry-billing-audit',
    [string] $GrafanaDashboardName = 'claude-ccu-billing-audit',
    [string] $Location,
    [hashtable] $Tags = @{ purpose = 'foundry-billing-audit' },
    [string] $OutputFolder = 'grafana-dashboards'
)

$ErrorActionPreference = 'Stop'
$auditFile  = [IO.Path]::Combine($PSScriptRoot, 'grafana', 'foundry-billing-audit-dashboard.json')
$claudeFile = [IO.Path]::Combine($PSScriptRoot, 'grafana', 'claude-ccu-dashboard.json')

# A value copied from another tool can end in a space or a line break, for example the CR that az ... -o tsv leaves in Git Bash.
$SubscriptionId = $SubscriptionId.Trim(); $ResourceGroup = $ResourceGroup.Trim(); $TenantId = $TenantId.Trim()
$WorkspaceResourceId = $WorkspaceResourceId.Trim(); $WorkbookResourceId = $WorkbookResourceId.Trim(); $Location = $Location.Trim()
$GrafanaAuditDashboardName = $GrafanaAuditDashboardName.Trim(); $GrafanaDashboardName = $GrafanaDashboardName.Trim()

function Split-List([string[]] $Values) {
    # Arrays and comma- or semicolon-separated strings, as in the deploy script.
    @($Values | ForEach-Object { $_ -split '[,;]' } | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
}

function ConvertTo-Region([string] $Name) { ($Name -replace '\s', '').ToLowerInvariant() }

function Assert-Value([string] $Value, [string] $Pattern, [string] $Message) {
    # The values go into JSON strings and Kusto queries, so quotes, backslashes and control characters are never valid.
    if ($Value -notmatch $Pattern -or $Value -match '[''"\\\p{Cc}]') { throw "$Message Got '$Value'." }
}

function Assert-ResourceId([string] $Id, [string] $Type, [string] $Parameter) {
    Assert-Value $Id ('^/subscriptions/[0-9a-f-]{36}/resourceGroups/[^/]+/providers/' + [regex]::Escape($Type) + '/[^/]+\z') `
        "-$Parameter takes full resource IDs: /subscriptions/<id>/resourceGroups/<group>/providers/$Type/<name>."
}

$guid = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
Assert-Value $SubscriptionId $guid '-SubscriptionId takes a subscription ID.'
Assert-Value $TenantId $guid '-TenantId takes a directory (tenant) ID.'
foreach ($n in $ResourceGroup, $GrafanaAuditDashboardName, $GrafanaDashboardName) { Assert-Value $n '^[^/]+\z' 'Resource group and dashboard names have no slashes, quotes or line breaks.' }
if ($GrafanaAuditDashboardName -ieq $GrafanaDashboardName) {
    throw "-GrafanaDashboardName and -GrafanaAuditDashboardName are both '$GrafanaDashboardName'. The two dashboards need different names."
}
if ($Location) { Assert-Value (ConvertTo-Region $Location) '^[a-z0-9]+\z' '-Location takes a region name, for example westeurope.' }
Assert-ResourceId $WorkspaceResourceId 'Microsoft.OperationalInsights/workspaces' 'WorkspaceResourceId'
if ($WorkbookResourceId) { Assert-ResourceId $WorkbookResourceId 'Microsoft.Insights/workbooks' 'WorkbookResourceId' }

$logsWorkspaces = @(Split-List $LogsWorkspaceResourceId)
foreach ($id in $logsWorkspaces) { Assert-ResourceId $id 'Microsoft.OperationalInsights/workspaces' 'LogsWorkspaceResourceId' }
if (-not $logsWorkspaces) {
    $logsWorkspaces = @($WorkspaceResourceId)
    Write-Warning 'No -LogsWorkspaceResourceId, so the request-level dashboard reads the Foundry logs from the audit workspace. Set it to the workspaces your Foundry diagnostic settings send AzureOpenAIRequestUsage to.'
}

# Where the request-level dashboard's Foundry resources list searches Azure Resource Graph, narrowed as the deploy script
# narrows it: exactly -FoundryResourceId, or only -FoundryResourceGroup and -FoundryLocation.
$quoteList = { param($Values) ($Values | ForEach-Object { "'$_'" }) -join ', ' }
if ($FoundryResourceId) {
    $foundryIds = @(Split-List $FoundryResourceId)
    foreach ($id in $foundryIds) { Assert-ResourceId $id 'Microsoft.CognitiveServices/accounts' 'FoundryResourceId' }
    $foundrySubs = @($foundryIds | ForEach-Object { $_.Split('/')[2].ToLowerInvariant() } | Select-Object -Unique)
    $foundryFilter = " and id in~ ($(& $quoteList $foundryIds))"
}
else {
    $foundrySubs = @(Split-List $FoundrySubscriptionId | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique)
    if (-not $foundrySubs) { $foundrySubs = @($SubscriptionId.ToLowerInvariant()) }
    foreach ($s in $foundrySubs) { Assert-Value $s $guid '-FoundrySubscriptionId takes subscription IDs; list them, as * only works in the deploy script.' }
    $rgFilter = @(Split-List $FoundryResourceGroup)
    foreach ($g in $rgFilter) { Assert-Value $g '^[^/]+\z' '-FoundryResourceGroup takes resource group names.' }
    $locFilter = @(Split-List $FoundryLocation | ForEach-Object { ConvertTo-Region $_ })
    foreach ($l in $locFilter) { Assert-Value $l '^[a-z0-9]+\z' '-FoundryLocation takes region names, for example westeurope.' }
    $foundryFilter = (@(if ($rgFilter) { " and resourceGroup in~ ($(& $quoteList $rgFilter))" }) + @(if ($locFilter) { " and location in~ ($(& $quoteList $locFilter))" })) -join ''
}

$audit = (Get-Content -Path $auditFile -Raw).Replace("`r`n", "`n")
foreach ($placeholder in '__AUDIT_WORKSPACE_ID__', '__WORKBOOK_URL__', '__CLAUDE_DASHBOARD_URL__', '__FOUNDRY_SUBSCRIPTIONS__', '__FOUNDRY_FILTER__', '__LOGS_WORKSPACES__') {
    if (-not $audit.Contains($placeholder)) { throw "$auditFile has no $placeholder placeholder. Is it the dashboard from the repo?" }
}
$claude = (Get-Content -Path $claudeFile -Raw).Replace("`r`n", "`n")
foreach ($placeholder in '__AUDIT_WORKSPACE_ID__', '__WORKBOOK_URL__', '__AUDIT_DASHBOARD_URL__') {
    if (-not $claude.Contains($placeholder)) { throw "$claudeFile has no $placeholder placeholder. Is it the dashboard from the repo?" }
}

# The same values the deploy script fills in.
$workbookUrl = if ($WorkbookResourceId) { "https://portal.azure.com/#resource$WorkbookResourceId/workbook" } else { '' }
$dashboardUrl = { param($Name) "https://portal.azure.com/#@$TenantId/resource/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Dashboard/dashboards/$Name/monitorDashboard" }
$subscriptionList = ($foundrySubs | ForEach-Object { "`"$_`"" }) -join ','
$logsOptions = ($logsWorkspaces | ForEach-Object { "$($_.Split('/')[-1]) : workspace('$_').AzureDiagnostics" }) -join ','
$dashboards = @(
    [ordered]@{ Name = $GrafanaAuditDashboardName; Tags = 'Azure OpenAI,Tokens,Billing audit'
        Definition = $audit.Replace('__AUDIT_WORKSPACE_ID__', $WorkspaceResourceId).Replace('__WORKBOOK_URL__', $workbookUrl).
            Replace('__CLAUDE_DASHBOARD_URL__', (& $dashboardUrl $GrafanaDashboardName)).Replace('"__FOUNDRY_SUBSCRIPTIONS__"', $subscriptionList).Replace('__FOUNDRY_FILTER__', $foundryFilter).Replace('__LOGS_WORKSPACES__', $logsOptions) },
    [ordered]@{ Name = $GrafanaDashboardName; Tags = 'Claude,CCU,Billing audit'
        Definition = $claude.Replace('__AUDIT_WORKSPACE_ID__', $WorkspaceResourceId).Replace('__WORKBOOK_URL__', $workbookUrl).
            Replace('__AUDIT_DASHBOARD_URL__', (& $dashboardUrl $GrafanaAuditDashboardName)) })

$null = New-Item -ItemType Directory -Path $OutputFolder -Force
$folder = (Resolve-Path -Path $OutputFolder).Path
$utf8 = [Text.UTF8Encoding]::new($false)
foreach ($d in $dashboards) {
    $left = @([regex]::Matches($d.Definition, '__[A-Z][A-Z_]+__') | ForEach-Object Value | Select-Object -Unique)
    if ($left) { throw "Dashboard $($d.Name) still has placeholder(s) $($left -join ', '). Update this script along with Deploy-FoundryBillingAudit.ps1." }
    # Grafana parses the dashboard strictly; ConvertFrom-Json would also accept what it rejects, such as a raw line break in a string.
    try { $doc = [System.Text.Json.JsonDocument]::Parse($d.Definition) }
    catch { throw "Dashboard $($d.Name) isn't valid JSON with these values: $($_.Exception.InnerException.Message ?? $_.Exception.Message)" }
    try { $title = $doc.RootElement.GetProperty('title').GetString() } finally { $doc.Dispose() }
    $file = Join-Path $folder "$($d.Name).json"
    [IO.File]::WriteAllText($file, $d.Definition, $utf8)

    $parameters = [ordered]@{}
    if ($Location) { $parameters.location = @{ value = ConvertTo-Region $Location } }
    $parameters.name           = @{ value = $d.Name }
    $parameters.serializedData = @{ value = $d.Definition }
    $parameters.dashboardTags  = @{ value = $d.Tags }
    $parameters.tags           = @{ value = $Tags }
    $parametersFile = Join-Path $folder "$($d.Name).parameters.json"
    [ordered]@{
        '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters     = $parameters
    } | ConvertTo-Json -Depth 20 | Set-Content -Path $parametersFile -Encoding utf8

    [pscustomobject]@{ Dashboard = $d.Name; Title = $title; File = $file; ParametersFile = $parametersFile }
}
Write-Host "Import each .json in the Azure portal (Azure Monitor > Dashboards with Grafana > New > Import), or deploy each .parameters.json with billing-audit/grafana-dashboard.bicep, in resource group $ResourceGroup."
