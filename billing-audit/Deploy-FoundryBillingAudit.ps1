<#
.SYNOPSIS
    Deploys the Foundry billing audit: five custom tables, a data collection rule, the workbook and,
    with -GrafanaDashboard, two dashboards with Grafana.

.DESCRIPTION
    Works with Foundry resources in any subscription, resource group and region of one tenant:

    1. Finds the Foundry resources (kinds AIServices and OpenAI) in -FoundrySubscriptionId,
       which defaults to -SubscriptionId. Narrow the search with -FoundryResourceGroup and
       -FoundryLocation, or list the resources with -FoundryResourceId.
    2. Reads their diagnostic settings, and picks the fewest workspaces that receive
       AzureOpenAIRequestUsage from all of them. Set -LogsWorkspaceResourceId to choose.
    3. Chooses the region. A data collection rule must be in its workspace's region, so with an
       existing workspace the script uses that workspace's region. A new workspace goes in
       -Location, or in the region of the existing resource group. No region is assumed.
    4. Deploys main.bicep into -ResourceGroup, which is created if it doesn't exist (an existing
       group and its tags are left alone): the workspace, or the tables in an existing workspace
       in any resource group or subscription; the tables FoundryBilledUsage_CL,
       FoundryGatewayRequests_CL, FoundryTokenMetrics_CL, FoundryDeployments_CL and
       FoundryClaudeBilledUsage_CL; the data collection rule; Monitoring Metrics Publisher on the
       rule for the uploaders; and the workbook, with its subscriptions, workspaces and Foundry
       resources filled in.
    5. Gives -CopyIdentityObjectId Monitoring Reader on each Foundry resource, for the token metrics.
    6. With -GrafanaDashboard, deploys two dashboards to Azure Monitor dashboards with Grafana:
       the request-level audit of Azure OpenAI and the other models billed in tokens (the
       workbook's request-level tabs), and the Claude (CCU) audit. Each links to the other and to
       the workbook. Registers the Microsoft.Dashboard resource provider in -SubscriptionId if
       needed.
    7. Prints the values the copy script and your gateway need.

    Run it with -WhatIf first to see what it finds and what it would change.

.PARAMETER SubscriptionId
    Subscription for the audit resources: the data collection rule, the workbook and a new
    workspace.

.PARAMETER ResourceGroup
    Resource group for the audit resources. Created in -Location if it doesn't exist.

.PARAMETER Location
    Region for the audit resources, for example westeurope. Required when the resource group
    doesn't exist and no existing workspace is used. Default: the existing workspace's region,
    else the resource group's region. With an existing workspace, it must be that workspace's
    region.

.PARAMETER WorkspaceName
    Name of the workspace to create in -ResourceGroup. Default law-foundry-billing-audit.

.PARAMETER UseExistingWorkspace
    Add the tables to the existing workspace -WorkspaceName in -ResourceGroup. Its settings
    aren't changed.

.PARAMETER WorkspaceResourceId
    Add the tables to this existing workspace, in any resource group or subscription of the
    tenant. Its settings aren't changed.

.PARAMETER FoundrySubscriptionId
    Subscriptions to search for Foundry resources, separated by commas. Default:
    -SubscriptionId. Use '*' for every subscription the signed-in identity can read.

.PARAMETER FoundryResourceGroup
    Only Foundry resources in these resource groups.

.PARAMETER FoundryLocation
    Only Foundry resources in these regions, for example westeurope, swedencentral.

.PARAMETER FoundryResourceId
    Audit exactly these Foundry resources, in any subscription of the tenant. Replaces the
    search.

.PARAMETER LogsWorkspaceResourceId
    Workspaces that receive Foundry's diagnostic logs. Default: found from the Foundry
    resources' diagnostic settings.

.PARAMETER DataCollectionRuleName
    Name of the data collection rule. Default dcr-foundry-billing-audit.

.PARAMETER WorkbookDisplayName
    Name of the workbook. Default 'Foundry billing audit'.

.PARAMETER UploaderObjectId
    Object IDs that get Monitoring Metrics Publisher on the data collection rule, for example
    your gateway's identity and the Automation account's identity. The signed-in identity is
    always added.

.PARAMETER CopyIdentityObjectId
    Object ID of the identity that runs the daily copy, for example the Automation account's
    system-assigned managed identity. It gets Monitoring Metrics Publisher on the data collection
    rule, and Monitoring Reader on each Foundry resource so it can read the token metrics and the
    deployments. Assigning roles needs Owner, or User Access Administrator, on the resources.

.PARAMETER Tags
    Tags for new resources.

.PARAMETER SkipWorkbook
    Deploy the tables and the rule only.

.PARAMETER GrafanaDashboard
    Also deploy grafana/foundry-billing-audit-dashboard.json and grafana/claude-ccu-dashboard.json
    as dashboards in Azure Monitor > Dashboards with Grafana, in -ResourceGroup. No Azure Managed
    Grafana instance is needed. Their panels run as the person viewing them, so viewers need read
    access to the audit workspace and, for the request-level dashboard, to the Foundry logs
    workspaces.

.PARAMETER GrafanaDashboardName
    Name of the Claude (CCU) dashboard resource. Default claude-ccu-billing-audit.

.PARAMETER GrafanaAuditDashboardName
    Name of the request-level dashboard resource (Azure OpenAI and other models). Default
    foundry-billing-audit.

.EXAMPLE
    ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit -Location westeurope -FoundrySubscriptionId '*' -WhatIf

    Lists every Foundry resource the signed-in identity can read in the tenant, the workspaces
    that receive their logs, and what the deployment would change. Changes nothing.

.EXAMPLE
    ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit-eu -Location westeurope `
        -FoundrySubscriptionId '11111111-1111-1111-1111-111111111111,22222222-2222-2222-2222-222222222222' `
        -FoundryLocation westeurope, swedencentral, francecentral

    One audit for the European Foundry resources of two subscriptions, stored in West Europe.

.EXAMPLE
    ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit `
        -WorkspaceResourceId /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>

    Adds the tables to a central workspace in another subscription. The rule goes in that
    workspace's region.
#>

#Requires -Version 7.0
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $ResourceGroup,
    [string] $Location,
    [string] $WorkspaceName = 'law-foundry-billing-audit',
    [switch] $UseExistingWorkspace,
    [string] $WorkspaceResourceId,
    [string[]] $FoundrySubscriptionId,
    [string[]] $FoundryResourceGroup,
    [string[]] $FoundryLocation,
    [string[]] $FoundryResourceId,
    [string[]] $LogsWorkspaceResourceId,
    [string] $DataCollectionRuleName = 'dcr-foundry-billing-audit',
    [string] $WorkbookDisplayName = 'Foundry billing audit',
    [string[]] $UploaderObjectId,
    [string[]] $CopyIdentityObjectId,
    [hashtable] $Tags = @{ purpose = 'foundry-billing-audit' },
    [switch] $SkipWorkbook,
    [switch] $GrafanaDashboard,
    [string] $GrafanaDashboardName = 'claude-ccu-billing-audit',
    [string] $GrafanaAuditDashboardName = 'foundry-billing-audit'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$here         = $PSScriptRoot
$templateFile = Join-Path $here 'main.bicep'
$workbookFile = Join-Path $here 'foundry-billing-audit.workbook'
$grafanaFile  = Join-Path $here 'grafana\claude-ccu-dashboard.json'
$auditGrafanaFile = Join-Path $here 'grafana\foundry-billing-audit-dashboard.json'

function Invoke-AzJson {
    param([Parameter(Mandatory)][string[]] $Arguments)
    $out = az @Arguments --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: az $($Arguments -join ' ')" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json -Depth 50 }
}

function Get-SignedInIdentity {
    # Object ID and type of the identity the Azure CLI uses for this subscription.
    $t = Invoke-AzJson @('account', 'get-access-token', '--subscription', $SubscriptionId, '--resource', 'https://management.azure.com/')
    $p = $t.accessToken.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $p = $p.PadRight($p.Length + (4 - $p.Length % 4) % 4, '=')
    $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) | ConvertFrom-Json
    [pscustomobject]@{
        ObjectId = $claims.oid
        Type     = if ($claims.idtyp -eq 'app') { 'ServicePrincipal' } else { 'User' }
        Name     = @($claims.upn, $claims.unique_name, $claims.email, $claims.appid) | Where-Object { $_ } | Select-Object -First 1
    }
}

function Invoke-Arm {
    # GET from Azure Resource Manager in the audit subscription's tenant, following nextLink pages.
    param([Parameter(Mandatory)][string] $Uri, [switch] $AllowNotFound)
    if (-not $script:ArmToken) {
        $script:ArmToken = (Invoke-AzJson @('account', 'get-access-token', '--subscription', $SubscriptionId, '--resource', 'https://management.azure.com/')).accessToken
    }
    $next = if ($Uri -like 'https://*') { $Uri } else { "https://management.azure.com$Uri" }
    while ($next) {
        $r = Invoke-WebRequest -Uri $next -Headers @{ Authorization = "Bearer $script:ArmToken" } -SkipHttpErrorCheck
        if ($r.StatusCode -eq 404 -and $AllowNotFound) { return }
        if ($r.StatusCode -ne 200) { throw "GET $next returned HTTP $($r.StatusCode): $($r.Content)" }
        $body = $r.Content | ConvertFrom-Json -Depth 50
        if ($null -eq $body.PSObject.Properties['value']) { return $body }
        $body.value
        $next = $body.nextLink
    }
}

function Split-List([string[]] $Values) {
    # Arrays and comma- or semicolon-separated strings. Region names can contain spaces.
    @($Values | ForEach-Object { $_ -split '[,;]' } | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
}

function ConvertTo-Region([string] $Name) { ($Name -replace '\s', '').ToLowerInvariant() }

function Get-LogsWorkspaces([object[]] $Accounts) {
    # The fewest workspaces that receive AzureOpenAIRequestUsage from all of these Foundry resources.
    $receives = @{}
    $noLogs = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $Accounts) {
        $sends = $false
        foreach ($s in @(Invoke-Arm "$($a.id)/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview")) {
            $ws = $s.properties.workspaceId
            if (-not $ws) { continue }
            if (-not @($s.properties.logs | Where-Object { $_.enabled -and ($_.category -eq 'AzureOpenAIRequestUsage' -or $_.categoryGroup -in 'allLogs', 'audit') })) { continue }
            $key = $ws.ToLowerInvariant()
            if (-not $receives.ContainsKey($key)) {
                $receives[$key] = [pscustomobject]@{ Id = $ws; Accounts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
            }
            [void]$receives[$key].Accounts.Add($a.id)
            $sends = $true
        }
        if (-not $sends) { $noLogs.Add($a.name) }
    }
    $uncovered = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($w in $receives.Values) { foreach ($x in $w.Accounts) { [void]$uncovered.Add($x) } }
    $chosen = [System.Collections.Generic.List[object]]::new()
    while ($uncovered.Count) {
        $best = $receives.Values | Sort-Object `
            @{ Expression = { @($_.Accounts | Where-Object { $uncovered.Contains($_) }).Count }; Descending = $true },
            @{ Expression = { $_.Accounts.Count }; Descending = $true }, @{ Expression = { $_.Id } } | Select-Object -First 1
        $chosen.Add($best)
        foreach ($x in $best.Accounts) { [void]$uncovered.Remove($x) }
    }
    [pscustomobject]@{
        Chosen = @($chosen)
        Others = @($receives.Values | Where-Object { $_ -notin $chosen })
        NoLogs = @($noLogs)
    }
}

# ------------------------------------------------------------------ main

if ($GrafanaDashboard -and $GrafanaDashboardName -ieq $GrafanaAuditDashboardName) {
    throw "-GrafanaDashboardName and -GrafanaAuditDashboardName are both '$GrafanaDashboardName'. The two dashboards need different names; the request-level one defaults to foundry-billing-audit."
}

$me = Get-SignedInIdentity
Write-Host "Signed in as $($me.Name) ($($me.Type) $($me.ObjectId))."
$tenantId = (Invoke-AzJson @('account', 'show', '--subscription', $SubscriptionId)).tenantId

# 1. Foundry resources, in any subscription, resource group and region of the tenant.
if ($FoundryResourceId) {
    $accounts = @(foreach ($id in Split-List $FoundryResourceId) {
        $a = Invoke-Arm "$id`?api-version=2024-10-01" -AllowNotFound
        if (-not $a) { throw "Foundry resource not found, or no read access: $id" }
        $a
    })
}
else {
    $subs = @(Split-List $FoundrySubscriptionId)
    if (-not $subs) { $subs = @($SubscriptionId) }
    $allSubs = $subs -contains '*'
    if ($allSubs) {
        $subs = @(Invoke-Arm '/subscriptions?api-version=2022-12-01' |
            Where-Object { $_.state -eq 'Enabled' -and $_.tenantId -eq $tenantId } | ForEach-Object { $_.subscriptionId })
    }
    $rgFilter  = @(Split-List $FoundryResourceGroup)
    $locFilter = @(Split-List $FoundryLocation | ForEach-Object { ConvertTo-Region $_ })
    $accounts = @(foreach ($s in $subs) {
        try { $list = @(Invoke-Arm "/subscriptions/$s/providers/Microsoft.CognitiveServices/accounts?api-version=2024-10-01") }
        catch {
            # With *, the identity can see subscriptions it can't list resources in: skip them.
            if ($allSubs) { Write-Warning "Skipped subscription ${s}: $($_.Exception.Message)"; continue }
            throw
        }
        $list |
            Where-Object { $_.kind -in 'AIServices', 'OpenAI' } |
            Where-Object { -not $rgFilter -or ($_.id.Split('/')[4] -in $rgFilter) } |
            Where-Object { -not $locFilter -or ((ConvertTo-Region $_.location) -in $locFilter) }
    })
    Write-Host "Searched $($subs.Count) subscription(s)$(if ($rgFilter) { ", resource groups $($rgFilter -join ', ')" })$(if ($locFilter) { ", regions $($locFilter -join ', ')" })."
}
if (-not $accounts) { throw 'No Foundry resources found. Check -FoundrySubscriptionId, -FoundryResourceGroup, -FoundryLocation and -FoundryResourceId.' }
$foundryIds  = @($accounts | ForEach-Object { $_.id })
$foundrySubs = @($foundryIds | ForEach-Object { $_.Split('/')[2].ToLowerInvariant() } | Select-Object -Unique)
# The request-level dashboard lists Foundry resources from Azure Resource Graph when it opens, in these subscriptions and
# narrowed as this search was: exactly -FoundryResourceId, or only -FoundryResourceGroup and -FoundryLocation.
$quoteList = { param($Values) ($Values | ForEach-Object { "'$_'" }) -join ', ' }
$foundryFilter = if ($FoundryResourceId) { " and id in~ ($(& $quoteList $foundryIds))" }
else { (@(if ($rgFilter) { " and resourceGroup in~ ($(& $quoteList $rgFilter))" }) + @(if ($locFilter) { " and location in~ ($(& $quoteList $locFilter))" })) -join '' }
Write-Host "Foundry resources to audit: $($accounts.Count), in $($foundrySubs.Count) subscription(s) and $(@($accounts | ForEach-Object { ConvertTo-Region $_.location } | Select-Object -Unique).Count) region(s):"
$accounts | Sort-Object { $_.location }, { $_.name } | ForEach-Object {
    Write-Host ('  {0,-44} {1,-18} {2,-36} {3}' -f $_.name, (ConvertTo-Region $_.location), $_.id.Split('/')[4], $_.id.Split('/')[2])
}

# 2. The audit workspace, and the region. A data collection rule must be in its workspace's region.
$rg = Invoke-Arm "/subscriptions/$SubscriptionId/resourcegroups/$ResourceGroup`?api-version=2021-04-01" -AllowNotFound
if (-not $WorkspaceResourceId) {
    $WorkspaceResourceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName"
    $existing = if ($rg) { Invoke-Arm "$WorkspaceResourceId`?api-version=2022-10-01" -AllowNotFound }
    if ($UseExistingWorkspace -and -not $existing) { throw "Workspace $WorkspaceName not found in resource group $ResourceGroup." }
}
else {
    $existing = Invoke-Arm "$WorkspaceResourceId`?api-version=2022-10-01" -AllowNotFound
    if (-not $existing) { throw "Workspace not found, or no read access: $WorkspaceResourceId" }
}
if ($existing) {
    $WorkspaceResourceId = $existing.id
    $workspaceRegion = ConvertTo-Region $existing.location
    if ($Location -and (ConvertTo-Region $Location) -ne $workspaceRegion) {
        throw "The workspace $($existing.name) is in $workspaceRegion, and the data collection rule must be in the same region. Leave -Location out, or set it to $workspaceRegion."
    }
    $Location = $workspaceRegion
    Write-Host "Audit workspace: $($existing.name), existing, in $workspaceRegion. Its settings aren't changed."
}
else {
    if (-not $Location) {
        if (-not $rg) { throw "Resource group $ResourceGroup doesn't exist. Set -Location to the region for the audit resources, for example westeurope." }
        $Location = $rg.location
    }
    $Location = ConvertTo-Region $Location
    Write-Host "Audit workspace: $WorkspaceName, new, in $Location."
}

# 3. The workspaces that receive Foundry's logs.
if ($LogsWorkspaceResourceId) {
    $logsWorkspaces = @(Split-List $LogsWorkspaceResourceId)
}
else {
    $found = Get-LogsWorkspaces $accounts
    $logsWorkspaces = @($found.Chosen | ForEach-Object { $_.Id })
    foreach ($w in $found.Chosen) { Write-Host "Foundry logs workspace: $($w.Id.Split('/')[-1]), receives the logs of $($w.Accounts.Count) resource(s)." }
    if ($found.Others) { Write-Host "Not needed, the same logs also reach: $(($found.Others | ForEach-Object { $_.Id.Split('/')[-1] }) -join ', ')." }
    if ($found.NoLogs) {
        Write-Warning ("No diagnostic setting sends AzureOpenAIRequestUsage to a workspace for: {0}. The audit can't compare their logs with the bill until one does (docs/request-level-metering.md, Step 3)." -f ($found.NoLogs -join ', '))
    }
    if (-not $logsWorkspaces) {
        $logsWorkspaces = @($WorkspaceResourceId)
        Write-Warning 'Found no workspace that receives the Foundry logs; the workbook uses the audit workspace until you choose one.'
    }
}

$uploaders = @(@{ objectId = $me.ObjectId; principalType = $me.Type })
$copyIdentities = @(Split-List $CopyIdentityObjectId)
foreach ($id in @(@(Split-List $UploaderObjectId) + $copyIdentities | Where-Object { $_ -ne $me.ObjectId } | Select-Object -Unique)) {
    $uploaders += @{ objectId = $id; principalType = 'ServicePrincipal' }
}
# An identity that already has Monitoring Metrics Publisher on the rule, for example from the portal, keeps that
# assignment: the template assigning it again under another name would fail with RoleAssignmentExists.
$dcrId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Insights/dataCollectionRules/$DataCollectionRuleName"
if ($rg -and (Invoke-Arm "$dcrId`?api-version=2023-03-11" -AllowNotFound)) {
    $publishers = @(Invoke-Arm "$dcrId/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=atScope()" |
        Where-Object { $_.properties.scope -eq $dcrId -and $_.properties.roleDefinitionId -like '*/3913510d-42f4-4e42-8a64-420c390055eb' } |
        ForEach-Object { $_.properties.principalId })
    $already = @($uploaders | Where-Object { $_.objectId -in $publishers })
    if ($already) {
        Write-Host "Already Monitoring Metrics Publisher on the rule, kept as is: $(($already | ForEach-Object { $_.objectId }) -join ', ')."
        $uploaders = @($uploaders | Where-Object { $_.objectId -notin $publishers })
    }
}

$serialized = ''
if (-not $SkipWorkbook) {
    # Set the defaults on the workbook's parameters; the template in the repo has none.
    $workbookSubs = @(@($SubscriptionId) + $foundrySubs + @($logsWorkspaces | ForEach-Object { $_.Split('/')[2] }) + @($WorkspaceResourceId.Split('/')[2]) |
        ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique | ForEach-Object { "/subscriptions/$_" })
    $wb = Get-Content -Path $workbookFile -Raw | ConvertFrom-Json -Depth 100
    $defaults = @{
        Subscriptions    = @($workbookSubs)
        AuditWorkspace   = $WorkspaceResourceId
        LogsWorkspace    = @($logsWorkspaces)
        FoundryResources = @($foundryIds)
    }
    $set = 0
    foreach ($item in $wb.items | Where-Object { $_.type -eq 9 }) {
        foreach ($p in $item.content.parameters) {
            if ($defaults.ContainsKey($p.name)) {
                $p | Add-Member -NotePropertyName value -NotePropertyValue $defaults[$p.name] -Force
                $set++
            }
        }
    }
    if ($set -ne $defaults.Count) { throw "Expected $($defaults.Count) workbook parameters to set, found $set. Is $workbookFile the right file?" }
    $serialized = $wb | ConvertTo-Json -Depth 100 -Compress
}

# The dashboard JSON from the repo; its placeholders are filled in after the main deployment.
$grafana = ''; $auditGrafana = ''
if ($GrafanaDashboard) {
    $grafana = (Get-Content -Path $grafanaFile -Raw).Replace("`r`n", "`n")
    foreach ($placeholder in '__AUDIT_WORKSPACE_ID__', '__WORKBOOK_URL__', '__AUDIT_DASHBOARD_URL__') {
        if (-not $grafana.Contains($placeholder)) { throw "$grafanaFile has no $placeholder placeholder. Is it the dashboard from the repo?" }
    }
    $auditGrafana = (Get-Content -Path $auditGrafanaFile -Raw).Replace("`r`n", "`n")
    foreach ($placeholder in '__AUDIT_WORKSPACE_ID__', '__WORKBOOK_URL__', '__CLAUDE_DASHBOARD_URL__', '__FOUNDRY_SUBSCRIPTIONS__', '__FOUNDRY_FILTER__', '__LOGS_WORKSPACES__') {
        if (-not $auditGrafana.Contains($placeholder)) { throw "$auditGrafanaFile has no $placeholder placeholder. Is it the dashboard from the repo?" }
    }
    $provider = Invoke-AzJson @('provider', 'show', '--subscription', $SubscriptionId, '--namespace', 'Microsoft.Dashboard')
    if ($provider.registrationState -ne 'Registered' -and $PSCmdlet.ShouldProcess("Microsoft.Dashboard in subscription $SubscriptionId", 'Register the resource provider')) {
        Write-Host 'Registering the Microsoft.Dashboard resource provider (a few minutes) ...'
        az provider register --subscription $SubscriptionId --namespace Microsoft.Dashboard --wait --output none
        if ($LASTEXITCODE -ne 0) { throw 'Registering Microsoft.Dashboard failed. It needs permission to register resource providers, for example Contributor on the subscription.' }
    }
}

$paramFile = Join-Path ([IO.Path]::GetTempPath()) "foundry-billing-audit-params-$([guid]::NewGuid().ToString('n')).json"
@{
    '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters     = @{
        location                    = @{ value = $Location }
        workspaceName               = @{ value = $WorkspaceName }
        createWorkspace             = @{ value = -not $existing }
        existingWorkspaceResourceId = @{ value = $(if ($existing) { $WorkspaceResourceId } else { '' }) }
        dataCollectionRuleName      = @{ value = $DataCollectionRuleName }
        uploaders                   = @{ value = $uploaders }
        workbookDisplayName         = @{ value = $WorkbookDisplayName }
        workbookSerializedData      = @{ value = $serialized }
        tags                        = @{ value = $Tags }
    }
} | ConvertTo-Json -Depth 20 | Set-Content -Path $paramFile -Encoding utf8 -WhatIf:$false

$deploymentArgs = @('--subscription', $SubscriptionId, '--resource-group', $ResourceGroup, '--template-file', $templateFile, '--parameters', "@$paramFile")
try {
    if (-not $rg) {
        if ($PSCmdlet.ShouldProcess("$ResourceGroup in $Location", 'Create resource group')) {
            $tagArgs = @($Tags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
            $null = Invoke-AzJson (@('group', 'create', '--subscription', $SubscriptionId, '--name', $ResourceGroup, '--location', $Location, '--tags') + $tagArgs)
            Write-Host "Created resource group $ResourceGroup in $Location."
        }
    }
    else {
        Write-Host "Using existing resource group $ResourceGroup ($($rg.location)); its tags aren't changed."
    }
    if (-not $PSCmdlet.ShouldProcess($ResourceGroup, "Deploy the billing audit to $Location")) {
        if ($rg) {
            Write-Host 'What-if of the deployment (nothing is changed):' -ForegroundColor Cyan
            $whatIf = az deployment group what-if @deploymentArgs --result-format ResourceIdOnly --no-pretty-print --output json
            if ($LASTEXITCODE -ne 0) { throw 'az deployment group what-if failed.' }
            (($whatIf -join "`n") | ConvertFrom-Json -Depth 50).changes | Where-Object { $_.changeType -ne 'Ignore' } |
                ForEach-Object { Write-Host ('  {0,-8} {1}' -f $_.changeType, $_.resourceId) }
        }
        if ($GrafanaDashboard) {
            Write-Host "Then grafana-dashboard.bicep would deploy Microsoft.Dashboard/dashboards/$GrafanaAuditDashboardName and Microsoft.Dashboard/dashboards/$GrafanaDashboardName in $ResourceGroup, with the workspaces, Foundry resources and links filled in." -ForegroundColor Cyan
            Write-Host "$GrafanaAuditDashboardName would list the Foundry resources (kinds AIServices and OpenAI) in subscription(s) $($foundrySubs -join ', ')$(if ($foundryFilter) { ", only where$($foundryFilter.Substring(4))" })." -ForegroundColor Cyan
        }
        return [pscustomobject]@{
            SubscriptionId          = $SubscriptionId
            ResourceGroup           = $ResourceGroup
            Location                = $Location
            AuditWorkspace          = $WorkspaceResourceId
            NewWorkspace            = -not $existing
            FoundryResources        = $foundryIds
            FoundrySubscriptions    = $foundrySubs
            LogsWorkspaceResourceId = $logsWorkspaces
            MonitoringReaderFor     = $copyIdentities
            GrafanaDashboard        = $(if ($GrafanaDashboard) { "$GrafanaAuditDashboardName, $GrafanaDashboardName" } else { '' })
            DashboardFoundryFilter  = $(if ($GrafanaDashboard) { $foundryFilter } else { '' })
        }
    }
    Write-Host "Deploying to $ResourceGroup in $Location ..."
    $deployment = Invoke-AzJson (@('deployment', 'group', 'create', '--name', "foundry-billing-audit-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))") + $deploymentArgs)
}
finally {
    Remove-Item -Path $paramFile -ErrorAction SilentlyContinue -WhatIf:$false
}

# Monitoring Reader on each Foundry resource for the copy identity: the token metrics and the deployments.
# The assignment name is derived from scope, identity and role, so running the script again changes nothing.
$monitoringReaderRoleId = '43d0d8ad-25c7-4714-9337-8ba259a9fe05'
foreach ($principal in $copyIdentities) {
    foreach ($scope in $foundryIds) {
        $name = [guid]::new([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("$($scope.ToLowerInvariant())|$principal|$monitoringReaderRoleId"))).ToString()
        $body = @{ properties = @{
            roleDefinitionId = "/subscriptions/$($scope.Split('/')[2])/providers/Microsoft.Authorization/roleDefinitions/$monitoringReaderRoleId"
            principalId = $principal; principalType = 'ServicePrincipal' } } | ConvertTo-Json -Depth 5 -Compress
        $r = Invoke-WebRequest -Method Put -Uri "https://management.azure.com$scope/providers/Microsoft.Authorization/roleAssignments/$($name)?api-version=2022-04-01" `
            -Headers @{ Authorization = "Bearer $script:ArmToken" } -ContentType 'application/json' -Body $body -SkipHttpErrorCheck
        if ($r.StatusCode -in 200, 201) { continue }
        if ($r.StatusCode -eq 409 -and $r.Content -match 'RoleAssignmentExists') { continue }
        throw "Couldn't give $principal Monitoring Reader on $($scope.Split('/')[-1]) (HTTP $($r.StatusCode)): $($r.Content)"
    }
    Write-Host "Monitoring Reader for $principal on $($foundryIds.Count) Foundry resource(s)."
}

$o = $deployment.properties.outputs

# The two dashboards, each in its own deployment of grafana-dashboard.bicep: ARM template functions can't edit a string this long.
$grafanaId = ''; $auditGrafanaId = ''
if ($GrafanaDashboard) {
    $workbookUrl = if ($o.workbookResourceId.value) { "https://portal.azure.com/#resource$($o.workbookResourceId.value)/workbook" } else { '' }
    $dashboardUrl = { param($Name) "https://portal.azure.com/#@$tenantId/resource/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Dashboard/dashboards/$Name/monitorDashboard" }
    # The Foundry resources list reads Azure Resource Graph in the subscriptions searched here, as the workbook does; the logs
    # workspaces are a custom variable ("text : value" separated by commas), the workbook's default.
    $subscriptionList = ($foundrySubs | ForEach-Object { "`"$_`"" }) -join ','
    $logsOptions = ($logsWorkspaces | ForEach-Object { "$($_.Split('/')[-1]) : workspace('$_').AzureDiagnostics" }) -join ','
    $dashboards = @(
        [ordered]@{ Name = $GrafanaAuditDashboardName; Tags = 'Azure OpenAI,Tokens,Billing audit'
            Definition = $auditGrafana.Replace('__AUDIT_WORKSPACE_ID__', $o.workspaceResourceId.value).Replace('__WORKBOOK_URL__', $workbookUrl).
                Replace('__CLAUDE_DASHBOARD_URL__', (& $dashboardUrl $GrafanaDashboardName)).Replace('"__FOUNDRY_SUBSCRIPTIONS__"', $subscriptionList).Replace('__FOUNDRY_FILTER__', $foundryFilter).Replace('__LOGS_WORKSPACES__', $logsOptions) },
        [ordered]@{ Name = $GrafanaDashboardName; Tags = 'Claude,CCU,Billing audit'
            Definition = $grafana.Replace('__AUDIT_WORKSPACE_ID__', $o.workspaceResourceId.value).Replace('__WORKBOOK_URL__', $workbookUrl).
                Replace('__AUDIT_DASHBOARD_URL__', (& $dashboardUrl $GrafanaAuditDashboardName)) })
    foreach ($d in $dashboards) {
        $grafanaParams = Join-Path ([IO.Path]::GetTempPath()) "foundry-billing-audit-grafana-$([guid]::NewGuid().ToString('n')).json"
        @{
            '$schema'      = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
            contentVersion = '1.0.0.0'
            parameters     = @{
                location       = @{ value = $Location }
                name           = @{ value = $d.Name }
                serializedData = @{ value = $d.Definition }
                dashboardTags  = @{ value = $d.Tags }
                tags           = @{ value = $Tags }
            }
        } | ConvertTo-Json -Depth 20 | Set-Content -Path $grafanaParams -Encoding utf8 -WhatIf:$false
        try {
            Write-Host "Deploying the dashboard $($d.Name) to Azure Monitor dashboards with Grafana ..."
            $g = Invoke-AzJson @('deployment', 'group', 'create', '--name', "$($d.Name)-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))",
                '--subscription', $SubscriptionId, '--resource-group', $ResourceGroup, '--template-file', (Join-Path $here 'grafana-dashboard.bicep'), '--parameters', "@$grafanaParams")
            if ($d.Name -eq $GrafanaDashboardName) { $grafanaId = $g.properties.outputs.dashboardResourceId.value }
            else { $auditGrafanaId = $g.properties.outputs.dashboardResourceId.value }
        }
        finally {
            Remove-Item -Path $grafanaParams -ErrorAction SilentlyContinue -WhatIf:$false
        }
    }
}

$result = [pscustomobject]@{
    SubscriptionId                  = $SubscriptionId
    ResourceGroup                   = $ResourceGroup
    Location                        = $Location
    AuditWorkspaceResourceId        = $o.workspaceResourceId.value
    AuditWorkspaceId                = (Invoke-Arm "$($o.workspaceResourceId.value)?api-version=2022-10-01").properties.customerId
    LogsWorkspaceResourceId         = $logsWorkspaces
    FoundryResources                = $foundryIds.Count
    FoundrySubscriptions            = $foundrySubs -join ','
    DataCollectionRuleImmutableId   = $o.dataCollectionRuleImmutableId.value
    LogsIngestionEndpoint           = $o.logsIngestionEndpoint.value
    WorkbookResourceId              = $o.workbookResourceId.value
    GrafanaAuditDashboardResourceId = $auditGrafanaId
    GrafanaDashboardResourceId      = $grafanaId
}

Write-Host 'Next: copy billed usage for every subscription with Foundry resources (role assignments can take up to 30 minutes to apply):' -ForegroundColor Cyan
Write-Host ("  ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '{0}' -DataCollectionRuleImmutableId {1} -LogsIngestionEndpoint {2}" -f
    $result.FoundrySubscriptions, $result.DataCollectionRuleImmutableId, $result.LogsIngestionEndpoint)
if ($result.WorkbookResourceId) {
    Write-Host "Workbook: https://portal.azure.com/#@$tenantId/resource$($result.WorkbookResourceId)/workbook" -ForegroundColor Cyan
}
foreach ($id in @($result.GrafanaAuditDashboardResourceId, $result.GrafanaDashboardResourceId) | Where-Object { $_ }) {
    Write-Host "Dashboard with Grafana: https://portal.azure.com/#@$tenantId/resource$id/monitorDashboard" -ForegroundColor Cyan
}
$result
