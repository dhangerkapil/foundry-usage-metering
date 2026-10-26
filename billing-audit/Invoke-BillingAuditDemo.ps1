<#
.SYNOPSIS
    Live demo of the Foundry billing audit: gateway records, Foundry's logs and Cost Management.

.DESCRIPTION
    Runs the audit end to end in six steps, using the deployed workbook's own queries, so the
    terminal shows the same numbers as the workbook in Azure Monitor:

      1. Show the setup: audit workspace, data collection rule, logs workspaces, last copy of billed data.
      2. Copy billed usage from Cost Management into FoundryBilledUsage_CL (Copy-FoundryBilledUsage.ps1),
         for every subscription that holds a Foundry resource in the audit.
      3. Play the API gateway: call a model deployment, keep one record per call keyed on the
         apim-request-id response header, and send the records to FoundryGatewayRequests_CL.
      4. Wait until Foundry's logs and the gateway records have both arrived.
      5. Reconcile each gateway record with Foundry's logs (the workbook's Requests tab).
      6. Show the audit: Foundry's logs, priced, against Cost Management (the workbook's Audit summary).

    Each step prints what to say, then waits for Enter unless -NoPause is set.

    The calls are small: a fixed prompt of about 2,600 tokens (long enough for prompt caching, so
    later calls show cached tokens) and a short answer. 12 calls to gpt-4.1-mini cost well under
    one cent at list price. Today's calls appear in the Requests tab within minutes; they reach
    Cost Management, and so the Audit summary, the next day.

.PARAMETER SubscriptionId
    Subscription of the audit deployment (Deploy-FoundryBillingAudit.ps1).

.PARAMETER ResourceGroup
    Resource group of the audit deployment.

.PARAMETER FoundryResourceName
    Name of the Foundry resource to call. It's looked up in -FoundrySubscriptionId (default: the audit
    subscription), and only in -FoundryResourceGroup when that's set. The resource can be in any region.

.PARAMETER FoundrySubscriptionId
    Subscription of the Foundry resource, when it isn't the audit subscription. It must be in the same
    Microsoft Entra tenant.

.PARAMETER FoundryResourceGroup
    Resource group of the Foundry resource. Needed only when two resources in the subscription share the name.

.PARAMETER FoundryResourceId
    Full resource ID of the Foundry resource to call, instead of -FoundryResourceName.

.PARAMETER Deployment
    Chat deployment to call. Default gpt-4.1-mini.

.PARAMETER DataCollectionRuleName
    Data collection rule of the audit deployment. Default dcr-foundry-billing-audit.

.PARAMETER WorkbookDisplayName
    Display name of the audit workbook. Default 'Foundry billing audit'.

.PARAMETER Calls
    Number of model calls. Default 12.

.PARAMETER AuditDays
    Whole UTC days in the audit shown in step 6, ending the day before yesterday. Default 7.

.PARAMETER WaitMinutes
    How long step 4 waits for the logs and records. Default 15.

.PARAMETER RecordsFile
    JSON Lines file for the gateway records. Default: foundry-billing-audit-demo.jsonl in the temp folder.

.PARAMETER SkipCalls
    Make no model calls; reuse the records in -RecordsFile and show steps 4 to 6.

.PARAMETER SkipCopy
    Don't copy billed usage in step 2.

.PARAMETER NoPause
    Run every step without waiting for Enter.

.EXAMPLE
    ./billing-audit/Invoke-BillingAuditDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit -FoundryResourceName my-foundry

    Audit deployment and Foundry resource in the same subscription.

.EXAMPLE
    ./billing-audit/Invoke-BillingAuditDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry-billing-audit `
        -FoundryResourceId /subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-ai-swedencentral/providers/Microsoft.CognitiveServices/accounts/my-foundry-sweden

    Calls a Foundry resource in another subscription and region.

.NOTES
    Requires PowerShell 7 and the Azure CLI, signed in with 'az login'. The signed-in identity plays
    the gateway. It needs Foundry User (or Cognitive Services OpenAI User) and Reader on the Foundry
    resource, Log Analytics Reader on the audit workspace and every Foundry logs workspace, Cost
    Management Reader on each subscription that step 2 copies, and Monitoring Metrics Publisher on
    the data collection rule (Deploy-FoundryBillingAudit.ps1 grants the last one to the identity
    that deploys). The Foundry resource, the audit workspace and the logs workspaces can be in
    different subscriptions and regions of the same tenant.
#>

#Requires -Version 7.0
[CmdletBinding(DefaultParameterSetName = 'ByName')]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $ResourceGroup,
    [Parameter(Mandatory, ParameterSetName = 'ByName')][string] $FoundryResourceName,
    [Parameter(ParameterSetName = 'ByName')][string] $FoundrySubscriptionId,
    [Parameter(ParameterSetName = 'ByName')][string] $FoundryResourceGroup,
    [Parameter(Mandatory, ParameterSetName = 'ById')][string] $FoundryResourceId,
    [string] $Deployment = 'gpt-4.1-mini',
    [string] $DataCollectionRuleName = 'dcr-foundry-billing-audit',
    [string] $WorkbookDisplayName = 'Foundry billing audit',
    [ValidateRange(1, 200)][int] $Calls = 12,
    [ValidateRange(1, 60)][int] $AuditDays = 7,
    [ValidateRange(1, 120)][int] $WaitMinutes = 15,
    [string] $RecordsFile = (Join-Path ([IO.Path]::GetTempPath()) 'foundry-billing-audit-demo.jsonl'),
    [switch] $SkipCalls,
    [switch] $SkipCopy,
    [switch] $NoPause
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
$here           = $PSScriptRoot
$script:Tokens  = @{}
$Apps           = 'claims-assistant', 'travel-desk', 'support-bot'
$EndUsers       = 'user-001', 'user-002', 'user-003', 'user-004'
$GatewayName    = "demo-gateway ($([Environment]::MachineName.ToLowerInvariant()))"

# ------------------------------- HELPERS ------------------------------------

function Write-Step {
    param([int] $Number, [string] $Title, [string[]] $Say)
    Write-Host ''
    Write-Host ('=' * 100) -ForegroundColor DarkCyan
    Write-Host ("Step {0} of 6: {1}" -f $Number, $Title) -ForegroundColor Cyan
    Write-Host ('=' * 100) -ForegroundColor DarkCyan
    foreach ($line in $Say) { Write-Host "  $line" -ForegroundColor Gray }
    Write-Host ''
}

function Wait-Presenter { if (-not $NoPause) { [void](Read-Host "`n  Press Enter to continue") } }

function Show-Table {
    param([object[]] $Rows, [object[]] $Property)
    if (-not $Rows) { Write-Host '  (no rows)' -ForegroundColor DarkGray; return }
    $Rows | Format-Table -Property $Property -AutoSize | Out-String -Width 300 | ForEach-Object { Write-Host $_.TrimEnd() }
}

function Invoke-AzJson {
    param([Parameter(Mandatory)][string[]] $Arguments)
    $out = az @Arguments --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: az $($Arguments -join ' ')" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json -Depth 100 }
}

function Get-EntraToken {
    param([Parameter(Mandatory)][string] $Resource)
    $cached = $script:Tokens[$Resource]
    if ($cached -and $cached.ExpiresUtc -gt [DateTime]::UtcNow.AddMinutes(5)) { return $cached.Token }
    $t = Invoke-AzJson @('account', 'get-access-token', '--subscription', $SubscriptionId, '--resource', $Resource)
    $expires = if ($t.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on).UtcDateTime } else { [DateTime]::UtcNow.AddMinutes(30) }
    $script:Tokens[$Resource] = @{ Token = $t.accessToken; ExpiresUtc = $expires }
    $t.accessToken
}

function Invoke-Arm {
    # GET from Azure Resource Manager, following nextLink. Returns the items of 'value', or the body.
    param([Parameter(Mandatory)][string] $Path, [switch] $AllowNotFound)
    $uri = "https://management.azure.com$Path"
    while ($uri) {
        $r = Invoke-WebRequest -Uri $uri -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://management.azure.com/')" } -SkipHttpErrorCheck
        if ($r.StatusCode -eq 404 -and $AllowNotFound) { return }
        if ($r.StatusCode -ne 200) { throw "Azure Resource Manager returned HTTP $($r.StatusCode) for $Path : $($r.Content)" }
        $body = $r.Content | ConvertFrom-Json -Depth 100
        if ($null -ne $body.PSObject.Properties['value']) { $body.value; $uri = $body.nextLink } else { $body; $uri = $null }
    }
}

function Invoke-Kql {
    # One query against the audit workspace, as the workbook runs it.
    param([Parameter(Mandatory)][string] $Query)
    $body = @{ query = $Query; timespan = 'P400D' } | ConvertTo-Json -Compress
    $r = Invoke-WebRequest -Method Post -Uri "https://api.loganalytics.io/v1/workspaces/$($script:AuditWorkspaceId)/query" `
        -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://api.loganalytics.io')" } -ContentType 'application/json' `
        -Body $body -TimeoutSec 600 -SkipHttpErrorCheck
    if ($r.StatusCode -ne 200) { throw "Log Analytics query failed (HTTP $($r.StatusCode)): $($r.Content)" }
    $t = ($r.Content | ConvertFrom-Json -Depth 50).tables[0]
    foreach ($row in $t.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $t.columns.Count; $i++) { $o[$t.columns[$i].name] = $row[$i] }
        [pscustomobject]$o
    }
}

function Get-WorkbookQuery {
    # A query from the deployed workbook, with its parameters filled in.
    param([Parameter(Mandatory)][string] $Name, [hashtable] $Values)
    $item = $script:WorkbookQueries[$Name]
    if (-not $item) { throw "The workbook has no query named '$Name'." }
    $q = $item
    foreach ($k in $Values.Keys) { $q = $q.Replace("{$k}", [string]$Values[$k]) }
    $q
}

function Send-GatewayRecords {
    # Logs Ingestion API: one batch, stream Custom-FoundryGatewayRequests.
    param([object[]] $Records)
    $uri = "$($script:IngestionEndpoint.TrimEnd('/'))/dataCollectionRules/$($script:DcrImmutableId)/streams/Custom-FoundryGatewayRequests?api-version=2023-01-01"
    $json = ConvertTo-Json -InputObject @($Records) -Depth 5 -Compress
    $r = Invoke-WebRequest -Method Post -Uri $uri -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://monitor.azure.com/')" } `
        -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -SkipHttpErrorCheck
    if ($r.StatusCode -notin 200, 204) {
        throw "Logs Ingestion API returned HTTP $($r.StatusCode): $($r.Content). The signed-in identity needs Monitoring Metrics Publisher on the data collection rule."
    }
}

function Get-LongPrompt {
    # About 2,600 tokens of fixed text, so the prompt can be cached.
    $rules = foreach ($i in 1..60) {
        "Rule $($i): An expense claim in category $($i % 7) must include the receipt, the business purpose, the project code and the approver; claims over $($i * 25) need a second approval from finance within ten working days."
    }
    "You are an assistant for a travel and expense desk. Answer in one short sentence. Policy:`n" + ($rules -join "`n")
}

# ------------------------------- SETUP --------------------------------------

# The Foundry resource can be in any subscription of the tenant, any resource group and any region.
if ($PSCmdlet.ParameterSetName -eq 'ById') {
    $account = Invoke-Arm "$($FoundryResourceId.TrimEnd('/'))?api-version=2024-10-01" -AllowNotFound
    if (-not $account) { throw "Foundry resource $FoundryResourceId not found." }
}
else {
    $scope = '/subscriptions/' + $(if ($FoundrySubscriptionId) { $FoundrySubscriptionId } else { $SubscriptionId })
    if ($FoundryResourceGroup) { $scope += "/resourceGroups/$FoundryResourceGroup" }
    $found = @(Invoke-Arm "$scope/providers/Microsoft.CognitiveServices/accounts?api-version=2024-10-01" | Where-Object { $_.name -eq $FoundryResourceName })
    if ($found.Count -eq 0) { throw "Foundry resource '$FoundryResourceName' not found in $scope. Set -FoundrySubscriptionId, or use -FoundryResourceId." }
    if ($found.Count -gt 1) { throw "More than one Foundry resource named '$FoundryResourceName' in $scope. Add -FoundryResourceGroup, or use -FoundryResourceId." }
    $account = $found[0]
}
$FoundryResourceId   = $account.id.ToLowerInvariant()
$FoundryResourceName = $account.name
$openAiEndpoint = $account.properties.endpoints.'OpenAI Language Model Instance API'
if (-not $openAiEndpoint) { $openAiEndpoint = "https://$($account.properties.customSubDomainName).openai.azure.com/" }
$chatUrl = "$($openAiEndpoint.TrimEnd('/'))/openai/v1/chat/completions"

$dcr = Invoke-AzJson @('resource', 'show', '--subscription', $SubscriptionId, '--resource-group', $ResourceGroup, '--name', $DataCollectionRuleName,
    '--resource-type', 'Microsoft.Insights/dataCollectionRules')
$script:DcrImmutableId    = $dcr.properties.immutableId
$script:IngestionEndpoint = $dcr.properties.endpoints.logsIngestion
$auditWorkspaceResourceId = $dcr.properties.destinations.logAnalytics[0].workspaceResourceId
$wsParts = $auditWorkspaceResourceId.Split('/')
$script:AuditWorkspaceId = az monitor log-analytics workspace show --subscription $wsParts[2] --resource-group $wsParts[4] --workspace-name $wsParts[8] --query customerId --output tsv

$workbooks = @(Invoke-AzJson @('resource', 'list', '--subscription', $SubscriptionId, '--resource-group', $ResourceGroup, '--resource-type', 'Microsoft.Insights/workbooks'))
$workbookId = $null
foreach ($w in $workbooks) {
    # The workbook's content comes back only with canFetchContent=true.
    $full = Invoke-RestMethod -Uri "https://management.azure.com$($w.id)?api-version=2023-06-01&canFetchContent=true" `
        -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://management.azure.com/')" }
    if ($full.properties.displayName -eq $WorkbookDisplayName) { $workbookId = $w.id; $serialized = $full.properties.serializedData; break }
}
if (-not $workbookId) { throw "No workbook named '$WorkbookDisplayName' in $ResourceGroup. Run Deploy-FoundryBillingAudit.ps1." }
$wb = $serialized | ConvertFrom-Json -Depth 100
$script:WorkbookQueries = @{}
function Add-Queries($items) { foreach ($i in $items) { if ($i.type -eq 3) { $script:WorkbookQueries[$i.name] = $i.content.query }; if ($i.type -eq 12) { Add-Queries $i.content.items } } }
Add-Queries $wb.items
$wbParameters = @($wb.items | Where-Object { $_.type -eq 9 } | ForEach-Object { $_.content.parameters })
$logsParameter = $wbParameters | Where-Object { $_.name -eq 'LogsWorkspace' }
$defaultResources = @($wbParameters | Where-Object { $_.name -eq 'FoundryResources' } | ForEach-Object { $_.value } | Where-Object { $_ })
$allResources = ($defaultResources | ForEach-Object { "'$_'" }) -join ','
if (-not $allResources) { $allResources = "'$FoundryResourceId'" }

# Foundry logs workspaces: the workbook's defaults, plus wherever the called resource sends its usage log.
$logsWorkspaces = [Collections.Generic.List[string]]::new()
foreach ($w in @($logsParameter.value)) { if ($w -and $logsWorkspaces -notcontains $w) { $logsWorkspaces.Add($w) } }
try {
    $settings = @(Invoke-Arm "$FoundryResourceId/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview" -AllowNotFound)
    $sending = @($settings | Where-Object { $_.properties.workspaceId -and @($_.properties.logs | Where-Object {
                $_.enabled -and ($_.category -eq 'AzureOpenAIRequestUsage' -or $_.categoryGroup -in 'allLogs', 'audit') }).Count } |
        ForEach-Object { $_.properties.workspaceId })
    if (-not $sending) { Write-Warning "No diagnostic setting on $FoundryResourceName sends AzureOpenAIRequestUsage to a workspace, so step 4 won't find the calls." }
    foreach ($w in $sending) { if ($logsWorkspaces -notcontains $w) { $logsWorkspaces.Add($w) } }
}
catch { Write-Warning "Couldn't read the diagnostic settings of $FoundryResourceName (needs Reader): $($_.Exception.Message)" }
if ($logsWorkspaces.Count -eq 0) { throw 'No Foundry logs workspace: set the LogsWorkspace default in the workbook (Deploy-FoundryBillingAudit.ps1 does).' }
# The workbook's own expansion of a multi-select LogsWorkspace: one union over the workspaces.
$delimiter = if ($logsParameter.delimiter) { $logsParameter.delimiter } else { "').AzureDiagnostics | union workspace('" }
$logsWorkspace = $logsWorkspaces -join $delimiter
# Billed usage for the called resource and every resource in the workbook's defaults.
$copySubscriptions = @(@($FoundryResourceId) + $defaultResources | ForEach-Object { $_.Split('/')[2].ToLowerInvariant() } | Select-Object -Unique)
$tenantId = (Invoke-AzJson @('account', 'show', '--subscription', $SubscriptionId)).tenantId
$workbookUrl = "https://portal.azure.com/#@$tenantId/resource$workbookId/workbook"

# ------------------------------- STEP 1 -------------------------------------

Write-Step 1 'The setup' @(
    "Foundry's diagnostic setting sends one record per request to a Log Analytics workspace.",
    'Cost Management is copied once a day into FoundryBilledUsage_CL in the audit workspace.',
    'The API gateway sends its own record of each request to FoundryGatewayRequests_CL.',
    'The workbook joins the three: per request on apim-request-id, per day, deployment and meter with the bill.')
[pscustomobject]@{
    'Foundry resource'        = "$FoundryResourceName ($($account.location))"
    'Deployment called'       = $Deployment
    'Foundry logs workspaces' = ($logsWorkspaces | ForEach-Object { $_.Split('/')[-1] }) -join ', '
    'Audit workspace'         = "$($wsParts[8]) ($($dcr.location))"
    'Data collection rule'    = $DataCollectionRuleName
    'Workbook'                = "Azure Monitor > Workbooks > $WorkbookDisplayName"
} | Format-List | Out-String | ForEach-Object { Write-Host $_.TrimEnd() }
Write-Host '  Copies of billed data so far:' -ForegroundColor Gray
Show-Table @(Invoke-Kql (Get-WorkbookQuery 'query - copy runs' @{}) | Select-Object -First 5) @('CopiedAt', 'CostType', 'FromDay', 'ToDay', 'Days', 'BilledRows', 'Cost', 'Currency')
Wait-Presenter

# ------------------------------- STEP 2 -------------------------------------

Write-Step 2 'Copy billed usage from Cost Management' @(
    'Cost Management has no per-request data. Its finest grain is one UTC day, one deployment and one meter.',
    'Every token type has its own meter: input, cached input, cache writes, output.',
    'The copy runs daily and rereads the open month, because Cost Management can rerate it until the invoice closes.')
if ($SkipCopy) { Write-Host '  Skipped (-SkipCopy).' -ForegroundColor DarkGray }
else {
    Write-Host "  Subscriptions: $($copySubscriptions -join ', ')" -ForegroundColor DarkGray
    & (Join-Path $here 'Copy-FoundryBilledUsage.ps1') -SubscriptionId ($copySubscriptions -join ',') -DataCollectionRuleImmutableId $script:DcrImmutableId `
        -LogsIngestionEndpoint $script:IngestionEndpoint | ForEach-Object { Write-Host "  $_" }
}
Wait-Presenter

# ------------------------------- STEP 3 -------------------------------------

Write-Step 3 'Play the API gateway' @(
    "The gateway calls Foundry with its own identity. Foundry never sees the end user or the app.",
    'It keeps one record per call: apim-request-id (a response header), app, end user, and the token counts from the response.',
    'It sends the records to the audit workspace through the Logs Ingestion API.')
$records = @()
if ($SkipCalls) {
    if (-not (Test-Path $RecordsFile)) { throw "No records file at $RecordsFile. Run without -SkipCalls first." }
    $records = @(Get-Content $RecordsFile | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
    Write-Host "  Reusing $($records.Count) records from $RecordsFile." -ForegroundColor DarkGray
}
else {
    $system = Get-LongPrompt
    $questions = 'Can I claim a taxi to the airport?', 'Who approves a hotel upgrade?', 'Is a team dinner allowed?', 'How fast must I submit receipts?'
    for ($i = 0; $i -lt $Calls; $i++) {
        $body = @{
            model = $Deployment; max_completion_tokens = 40
            messages = @(@{ role = 'system'; content = $system }, @{ role = 'user'; content = $questions[$i % $questions.Count] })
        } | ConvertTo-Json -Depth 10 -Compress
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-WebRequest -Method Post -Uri $chatUrl -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://cognitiveservices.azure.com')" } `
            -ContentType 'application/json' -Body $body -SkipHttpErrorCheck
        $sw.Stop()
        $requestId = "$($r.Headers['apim-request-id'])"
        $u = if ($r.StatusCode -eq 200) { ($r.Content | ConvertFrom-Json -Depth 30) } else { $null }
        $record = [ordered]@{
            timestamp_utc      = [DateTime]::UtcNow.ToString('o')
            apim_request_id    = $requestId
            end_user           = $EndUsers[$i % $EndUsers.Count]
            app                = $Apps[$i % $Apps.Count]
            foundry_resource_id = $FoundryResourceId
            deployment         = $Deployment
            api                = 'chat.completions'
            stream             = $false
            status             = [int]$r.StatusCode
            latency_ms         = [long]$sw.ElapsedMilliseconds
            served_model       = "$($u.model)"
            service_tier       = "$($u.service_tier)"
            input_tokens       = [long]$u.usage.prompt_tokens
            cached_tokens      = [long]$u.usage.prompt_tokens_details.cached_tokens
            cache_write_tokens = [long]$u.usage.prompt_tokens_details.cache_write_tokens
            output_tokens      = [long]$u.usage.completion_tokens
            reasoning_tokens   = [long]$u.usage.completion_tokens_details.reasoning_tokens
            gateway            = $GatewayName
        }
        $records += [pscustomobject]$record
        Write-Host ("  {0,2}. HTTP {1}  {2}  {3,-16} {4,-8}  in {5,5} (cached {6,5})  out {7,3}" -f ($i + 1), $r.StatusCode, $requestId, $record.app, $record.end_user,
            $record.input_tokens, $record.cached_tokens, $record.output_tokens)
    }
    $records | ForEach-Object { $_ | ConvertTo-Json -Compress } | Set-Content -Path $RecordsFile -Encoding utf8
    Send-GatewayRecords $records
    Write-Host "`n  Sent $($records.Count) gateway records to FoundryGatewayRequests_CL. Saved a copy to $RecordsFile." -ForegroundColor Green
}
$ids = @($records | ForEach-Object { $_.apim_request_id.ToLowerInvariant() } | Where-Object { $_ })
Wait-Presenter

# ------------------------------- STEP 4 -------------------------------------

Write-Step 4 'Wait for the logs' @(
    "Foundry's diagnostic logs usually arrive within a few minutes; the first records in a new custom table can take longer.")
$idList = ($ids | ForEach-Object { "'$_'" }) -join ','
$arrival = @"
let ids = dynamic([$idList]);
let foundry = workspace('$logsWorkspace').AzureDiagnostics
    | where TimeGenerated > ago(1d) and CorrelationId in~ (ids) and Category == 'AzureOpenAIRequestUsage'
    | summarize Foundry = dcount(tolower(CorrelationId));
let gateway = union isfuzzy=true (FoundryGatewayRequests_CL | where TimeGenerated > ago(1d) and apim_request_id in~ (ids)), (datatable(apim_request_id: string)[])
    | summarize Gateway = dcount(tolower(apim_request_id));
foundry | extend Gateway = toscalar(gateway)
"@
$deadline = [DateTime]::UtcNow.AddMinutes($WaitMinutes)
do {
    $a = Invoke-Kql $arrival | Select-Object -First 1
    Write-Host ("  {0:HH:mm:ss}  in Foundry's usage log: {1} of {3}   gateway records: {2} of {3}" -f [DateTime]::Now, $a.Foundry, $a.Gateway, $ids.Count)
    if ($a.Foundry -ge $ids.Count -and $a.Gateway -ge $ids.Count) { break }
    Start-Sleep -Seconds 30
} while ([DateTime]::UtcNow -lt $deadline)
Wait-Presenter

# ------------------------------- STEP 5 -------------------------------------

Write-Step 5 'Reconcile each request (Requests tab)' @(
    'Each gateway record is joined to Foundry''s logs on apim-request-id.',
    'Tokens match: the gateway and Foundry counted the same tokens. Not in gateway: a call reached Foundry some other way.')
$resourceList = "'$FoundryResourceId'"
$first = ($records | ForEach-Object { [datetime]$_.timestamp_utc } | Measure-Object -Minimum).Minimum
$values = @{
    'RequestWindow:start' = "datetime($($first.ToUniversalTime().AddMinutes(-5).ToString('o')))"; 'RequestWindow:end' = 'now()'
    RequestResult = 'All'; CacheRounding = 'yes'; LogsWorkspace = $logsWorkspace; FoundryResources = $resourceList
}
$rows = @(Invoke-Kql (Get-WorkbookQuery 'query - requests' $values))
$mine = @($rows | Where-Object { $_.RequestId -in $ids })
Show-Table $mine @('Result', 'RequestId', 'App', 'EndUser', 'GwInput', 'Input', 'GwCached', 'CachedBilled', 'Cached', 'GwOutput', 'Output', 'EstCost')
Write-Host '  GwCached and CachedBilled count cache hits in 128-token steps, as the response and the bill do; Cached is the exact count in the usage log.' -ForegroundColor DarkGray
$others = @($rows | Where-Object { $_.RequestId -notin $ids })
Write-Host ("`n  Gateway records: {0}. Tokens match: {1}. Other calls to {2} in the same window that didn't come through this gateway: {3}." -f
    $mine.Count, @($mine | Where-Object Result -eq 'Tokens match').Count, $FoundryResourceName, $others.Count) -ForegroundColor Green
Wait-Presenter

# ------------------------------- STEP 6 -------------------------------------

Write-Step 6 'The audit (Audit summary tab)' @(
    "Foundry's per-request logs, added up per UTC day, deployment and token type, against Cost Management.",
    'Token counts are compared first; both are then priced at the billed rate, so discounts are already included.',
    "Today's calls reach Cost Management tomorrow, so the audit covers whole days that are already billed.")
$auditValues = @{
    'AuditWindow:start' = "ago($($AuditDays)d)"; 'AuditWindow:end' = 'now()'
    Tolerance = '1'; MinDollars = '0.01'; CacheRounding = 'yes'; LogsWorkspace = $logsWorkspace; FoundryResources = $allResources
}
Show-Table @(Invoke-Kql (Get-WorkbookQuery 'query - tiles' $auditValues)) @('Metric', 'Value', 'Note')
Show-Table @(Invoke-Kql (Get-WorkbookQuery 'query - summary' $auditValues)) @('Resource', 'Deployment', 'TokenType', 'Status', 'DiffPct', 'LoggedTokens', 'BilledTokens', 'LoggedCost', 'BilledCost')
Write-Host "`n  Open the workbook: $workbookUrl" -ForegroundColor Cyan
Write-Host '  The workbook shows the same numbers with its default settings (last 7 days, 1% tolerance, cached rounding on).' -ForegroundColor DarkGray
