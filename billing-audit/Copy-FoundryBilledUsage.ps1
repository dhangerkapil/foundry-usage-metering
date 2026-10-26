<#
.SYNOPSIS
    Copies billed usage for Microsoft Foundry resources from Cost Management into Log Analytics,
    so the Foundry billing audit workbook can compare it with Foundry's per-request logs.

.DESCRIPTION
    For each subscription, the script asks the Cost Management Query API for daily billed cost
    and quantity on every Foundry resource (Microsoft.CognitiveServices/accounts), grouped by
    resource, deployment tag, meter and unit. It then writes the rows to the
    FoundryBilledUsage_CL table through the Logs Ingestion API.

    Every run writes all days in the window again, with a new RunId. Cost Management can rerate
    the open month until the invoice closes, so the workbook uses the latest run for each
    subscription and day. Each run also writes one '(copy coverage)' row per subscription and
    day, so a day with no billed rows still counts as copied.

    It runs in two places with no Azure PowerShell modules:
      - Locally, with the identity signed in to the Azure CLI ('az login').
      - As an Azure Automation runbook (PowerShell 7.6 runtime environment), with the
        Automation account's system-assigned managed identity.
        See "Copy every day" in docs/billing-audit-implementation-guide.md.

    The identity needs Cost Management Reader (or Reader) on each subscription, and
    Monitoring Metrics Publisher on the data collection rule.

    Cost Management has no regions: one query per subscription covers Foundry resources in
    every region and resource group, so the copy takes no region or resource group parameter.

.PARAMETER SubscriptionId
    Subscriptions to read: one ID, several separated by commas, or * for every enabled
    subscription the identity can see. With *, subscriptions where the identity can't read cost
    are skipped with a warning; in Azure Automation, assign the managed identity Cost Management
    Reader on a management group to cover every subscription under it.
    It is a string rather than an array on purpose: Azure Automation parses array parameters as
    JSON, so a plain ID typed into an array parameter makes the job fail before the script starts,
    with no output.

.PARAMETER TenantId
    Local runs with -SubscriptionId *: the Microsoft Entra tenant to list subscriptions from.
    Default: the Azure CLI's current tenant. Not used in Azure Automation, where the managed
    identity's tenant applies.

.PARAMETER DataCollectionRuleImmutableId
    Immutable ID of the data collection rule, for example dcr-0123... Deployment output
    'dataCollectionRuleImmutableId'.

.PARAMETER LogsIngestionEndpoint
    Logs ingestion endpoint of the data collection rule. Deployment output 'logsIngestionEndpoint'.

.PARAMETER From
    First UTC day to copy. Default: the first day of the previous month, so the open month and
    the month before it are reread on every run.

.PARAMETER To
    Last UTC day to copy, inclusive. Default: yesterday (UTC).

.PARAMETER FoundryResourceId
    Copy only these Foundry resources (resource IDs separated by commas). Default: every Foundry
    resource in each subscription.

.PARAMETER CostType
    ActualCost (default) or AmortizedCost. Use AmortizedCost to spread reservations over their
    term (provisioned throughput).

.PARAMETER DryRun
    Read from Cost Management and print a summary, but write nothing.

.PARAMETER OutFile
    Also save the rows as JSON to this file.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -DataCollectionRuleImmutableId dcr-00000000000000000000000000000000 `
        -LogsIngestionEndpoint https://dcr-foundry-billing-audit-abcd.eastus2-1.ingest.monitor.azure.com

    Copies the previous month and this month up to yesterday.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 -DryRun -From 2026-10-01 -To 2026-10-24

    Shows what would be copied for October 1 to 24, without writing anything.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '*' -TenantId 00000000-0000-0000-0000-000000000000 -DryRun

    Shows what would be copied from every subscription you can read in the tenant.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [string] $TenantId,
    [string] $DataCollectionRuleImmutableId,
    [string] $LogsIngestionEndpoint,
    [datetime] $From = ([DateTime]::UtcNow.Date.AddDays(1 - [DateTime]::UtcNow.Day).AddMonths(-1)),
    [datetime] $To = ([DateTime]::UtcNow.Date.AddDays(-1)),
    [string] $FoundryResourceId,
    [ValidateSet('ActualCost', 'AmortizedCost')][string] $CostType = 'ActualCost',
    [switch] $DryRun,
    [string] $OutFile
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$StreamName      = 'Custom-FoundryBilledUsage'
$CostApiVersion  = '2024-08-01'
$BatchSize       = 500
$MaxRetries      = 8
$CoverageMeter   = '(copy coverage)'
$script:Tokens   = @{}
$InAutomation    = [bool]$env:IDENTITY_ENDPOINT

function Write-Log([string] $Message) {
    # Top level only: inside a function, Write-Output would become part of its return value.
    Write-Output ('{0:u}  {1}' -f [DateTime]::UtcNow, $Message)
}

function Split-List([string[]] $Values) {
    # Accept comma- or space-separated strings, and arrays (PowerShell joins them with spaces).
    @($Values | ForEach-Object { $_ -split '[,;\s]+' } | Where-Object { $_ } | ForEach-Object { $_.Trim().Trim('"', "'", '[', ']') } | Where-Object { $_ })
}

function Get-AccessToken {
    # Token for one audience: managed identity in Azure Automation, Azure CLI elsewhere.
    param([Parameter(Mandatory)][string] $Resource, [string] $Subscription)
    $key = "$Resource|$Subscription"
    $cached = $script:Tokens[$key]
    if ($cached -and $cached.ExpiresUtc -gt [DateTime]::UtcNow.AddMinutes(5)) { return $cached.Token }

    if ($InAutomation) {
        $headers = @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER; Metadata = 'True' }
        $t = Invoke-RestMethod -Method Get -Uri "$($env:IDENTITY_ENDPOINT)?resource=$([uri]::EscapeDataString($Resource))" -Headers $headers
        $token = $t.access_token
        # expires_on is Unix seconds on current endpoints; older ones return a date string.
        $expires = [DateTime]::UtcNow.AddMinutes(30)
        $seconds = 0L
        if ($t.expires_on -is [datetime]) { $expires = $t.expires_on.ToUniversalTime() }
        elseif ([long]::TryParse([string]$t.expires_on, [ref]$seconds)) { $expires = [DateTimeOffset]::FromUnixTimeSeconds($seconds).UtcDateTime }
        elseif ($t.expires_on) { try { $expires = [DateTimeOffset]::Parse([string]$t.expires_on, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { } }
    }
    else {
        $cliArgs = @('account', 'get-access-token', '--resource', $Resource, '--output', 'json')
        if ($Subscription) { $cliArgs += @('--subscription', $Subscription) }
        elseif ($TenantId) {
            # --tenant alone uses the CLI's default account; a subscription in the tenant picks the account signed in to it.
            if ($null -eq $script:TenantSubscription) {
                $script:TenantSubscription = "$(@(az account list --all --query "[?tenantId=='$TenantId'].id" --output tsv)[0])".Trim()
            }
            $cliArgs += $(if ($script:TenantSubscription) { @('--subscription', $script:TenantSubscription) } else { @('--tenant', $TenantId) })
        }
        $out = az @cliArgs
        if ($LASTEXITCODE -ne 0) { throw "Could not get a token for '$Resource'. Run 'az login' for the subscription's tenant." }
        $t = ($out -join "`n") | ConvertFrom-Json
        $token = $t.accessToken
        $expires = if ($t.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on).UtcDateTime } else { [DateTime]::UtcNow.AddMinutes(30) }
    }
    $script:Tokens[$key] = @{ Token = $token; ExpiresUtc = $expires }
    $token
}

function Get-RetryDelaySeconds($Response) {
    # Cost Management sends several *retry-after headers; wait for the longest.
    $values = foreach ($h in $Response.Headers.GetEnumerator()) {
        if ($h.Key -match 'retry-after') { foreach ($v in $h.Value) { $v -as [int] } }
    }
    $max = ($values | Where-Object { $_ } | Measure-Object -Maximum).Maximum
    if ($max -gt 0) { [int]$max + 2 } else { 60 }
}

function Invoke-CostQuery {
    # One Cost Management query, following nextLink pages and retrying when throttled.
    param([string] $Subscription, [hashtable] $Body)
    $uri = "https://management.azure.com/subscriptions/$Subscription/providers/Microsoft.CostManagement/query?api-version=$CostApiVersion"
    $json = $Body | ConvertTo-Json -Depth 20 -Compress
    $columns = $null
    $rows = [System.Collections.Generic.List[object]]::new()
    while ($uri) {
        $attempt = 0
        while ($true) {
            $attempt++
            $headers = @{ Authorization = "Bearer $(Get-AccessToken -Resource 'https://management.azure.com/' -Subscription $Subscription)" }
            $r = Invoke-WebRequest -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $json -SkipHttpErrorCheck
            if ($r.StatusCode -eq 200) { break }
            if (($r.StatusCode -eq 429 -or $r.StatusCode -ge 500) -and $attempt -lt $MaxRetries) {
                $wait = Get-RetryDelaySeconds $r
                Write-Warning "Cost Management returned HTTP $($r.StatusCode); retrying in $wait s (attempt $attempt of $MaxRetries)."
                Start-Sleep -Seconds $wait
                continue
            }
            throw "Cost Management query failed for subscription $Subscription with HTTP $($r.StatusCode): $($r.Content)"
        }
        $page = $r.Content | ConvertFrom-Json -Depth 50
        if (-not $columns) { $columns = @($page.properties.columns.name) }
        foreach ($row in $page.properties.rows) { $rows.Add($row) }
        $uri = $page.properties.nextLink
    }
    [pscustomobject]@{ Columns = $columns; Rows = $rows }
}

function Get-EnabledSubscriptions {
    # Every enabled subscription the identity can see, in the identity's tenant (or -TenantId).
    $uri = 'https://management.azure.com/subscriptions?api-version=2022-12-01'
    while ($uri) {
        $page = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $(Get-AccessToken -Resource 'https://management.azure.com/')" }
        $page.value | Where-Object { $_.state -eq 'Enabled' } | ForEach-Object { $_.subscriptionId }
        $uri = $page.nextLink
    }
}

function Send-Rows {
    # Logs Ingestion API, in batches well under the 1 MB request limit.
    param([object[]] $Rows)
    $endpoint = $LogsIngestionEndpoint.TrimEnd('/')
    $uri = "$endpoint/dataCollectionRules/$DataCollectionRuleImmutableId/streams/$($StreamName)?api-version=2023-01-01"
    for ($i = 0; $i -lt $Rows.Count; $i += $BatchSize) {
        $batch = @($Rows[$i..([Math]::Min($i + $BatchSize, $Rows.Count) - 1)])
        $json = ConvertTo-Json -InputObject $batch -Depth 5 -Compress
        $attempt = 0
        while ($true) {
            $attempt++
            $headers = @{ Authorization = "Bearer $(Get-AccessToken -Resource 'https://monitor.azure.com/' -Subscription $SubscriptionList[0])" }
            $r = Invoke-WebRequest -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -SkipHttpErrorCheck
            if ($r.StatusCode -in 200, 204) { break }
            if (($r.StatusCode -eq 429 -or $r.StatusCode -ge 500) -and $attempt -lt $MaxRetries) {
                Start-Sleep -Seconds (Get-RetryDelaySeconds $r)
                continue
            }
            if ($r.StatusCode -eq 403) {
                throw "Logs Ingestion API returned 403. The identity needs Monitoring Metrics Publisher on the data collection rule; a new role assignment can take up to 30 minutes to apply. $($r.Content)"
            }
            throw "Logs Ingestion API returned HTTP $($r.StatusCode): $($r.Content)"
        }
    }
}

# ------------------------------------------------------------------ main

if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'Run this script with PowerShell 7 or later.' }
$AllSubscriptions = $SubscriptionId.Trim() -eq '*'
$SubscriptionList = @(if ($AllSubscriptions) { Get-EnabledSubscriptions } else { Split-List $SubscriptionId })
if (-not $SubscriptionList) { throw "No subscriptions to read. -SubscriptionId was '$SubscriptionId'." }
$ResourceFilter   = @(Split-List $FoundryResourceId | ForEach-Object { $_.ToLowerInvariant() })
$fromDay = $From.Date
$toDay   = $To.Date
if ($toDay -lt $fromDay) { throw "To ($($toDay.ToString('yyyy-MM-dd'))) is before From ($($fromDay.ToString('yyyy-MM-dd')))." }
if (-not $DryRun -and (-not $DataCollectionRuleImmutableId -or -not $LogsIngestionEndpoint)) {
    throw 'Set -DataCollectionRuleImmutableId and -LogsIngestionEndpoint, or use -DryRun.'
}

Write-Log ("Copying {0} for {1} to {2} (UTC), {3} subscription(s){4}, as {5}." -f $CostType, $fromDay.ToString('yyyy-MM-dd'),
    $toDay.ToString('yyyy-MM-dd'), $SubscriptionList.Count, $(if ($AllSubscriptions) { ' (every enabled subscription the identity can see)' } else { '' }),
    $(if ($InAutomation) { 'the Automation managed identity' } else { 'the Azure CLI identity' }))

$copiedAt = [DateTime]::UtcNow.ToString('o')
$allRows  = [System.Collections.Generic.List[object]]::new()
$skipped  = [System.Collections.Generic.List[string]]::new()
$noUsage  = 0

foreach ($sub in $SubscriptionList) {
    $filter = @{ dimensions = @{ name = 'ResourceType'; operator = 'In'; values = @('microsoft.cognitiveservices/accounts') } }
    if ($ResourceFilter) {
        $filter = @{ and = @($filter, @{ dimensions = @{ name = 'ResourceId'; operator = 'In'; values = @($ResourceFilter) } }) }
    }
    $body = @{
        type       = $CostType
        timeframe  = 'Custom'
        timePeriod = @{ from = $fromDay.ToString('yyyy-MM-ddT00:00:00Z'); to = $toDay.ToString('yyyy-MM-ddT23:59:59Z') }
        dataset    = @{
            granularity = 'Daily'
            aggregation = @{
                cost     = @{ name = 'Cost'; function = 'Sum' }
                quantity = @{ name = 'UsageQuantity'; function = 'Sum' }
            }
            grouping    = @(
                @{ type = 'Dimension'; name = 'ResourceId' }
                @{ type = 'TagKey'; name = 'deployment' }
                @{ type = 'Dimension'; name = 'Meter' }
                @{ type = 'Dimension'; name = 'UnitOfMeasure' }
            )
            filter      = $filter
        }
    }

    try { $result = Invoke-CostQuery -Subscription $sub -Body $body }
    catch {
        # With *, the identity can see subscriptions where it can't read cost: skip them.
        if ($AllSubscriptions -and $_.Exception.Message -match 'HTTP (401|403)') { $skipped.Add($sub); continue }
        throw
    }
    $col = @{}
    for ($i = 0; $i -lt $result.Columns.Count; $i++) { $col[$result.Columns[$i]] = $i }
    foreach ($needed in 'Cost', 'UsageQuantity', 'UsageDate', 'ResourceId', 'TagValue', 'Meter', 'UnitOfMeasure', 'Currency') {
        if (-not $col.ContainsKey($needed)) { throw "Cost Management returned no '$needed' column (columns: $($result.Columns -join ', '))." }
    }

    $runId = [guid]::NewGuid().ToString()
    $subRows = foreach ($r in $result.Rows) {
        $usageDate = [datetime]::ParseExact([string]$r[$col.UsageDate], 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
        [pscustomobject][ordered]@{
            TimeGenerated     = $copiedAt
            RunId             = $runId
            UsageDate         = $usageDate.ToString('yyyy-MM-ddT00:00:00Z')
            SubscriptionId    = $sub.ToLowerInvariant()
            FoundryResourceId = ([string]$r[$col.ResourceId]).ToLowerInvariant()
            Deployment        = ([string]$r[$col.TagValue]).ToLowerInvariant()
            Meter             = [string]$r[$col.Meter]
            UnitOfMeasure     = [string]$r[$col.UnitOfMeasure]
            Quantity          = [double]$r[$col.UsageQuantity]
            Cost              = [double]$r[$col.Cost]
            Currency          = [string]$r[$col.Currency]
            CostType          = $CostType
        }
    }
    $subRows = @($subRows)

    # One coverage row per day, so the workbook knows the day was copied even with no billed rows.
    $currency = if ($subRows) { $subRows[0].Currency } else { '' }
    for ($d = $fromDay; $d -le $toDay; $d = $d.AddDays(1)) {
        $subRows += [pscustomobject][ordered]@{
            TimeGenerated = $copiedAt; RunId = $runId; UsageDate = $d.ToString('yyyy-MM-ddT00:00:00Z')
            SubscriptionId = $sub.ToLowerInvariant(); FoundryResourceId = ''; Deployment = ''
            Meter = $CoverageMeter; UnitOfMeasure = ''; Quantity = 0.0; Cost = 0.0; Currency = $currency; CostType = $CostType
        }
    }

    $billed = @($subRows | Where-Object { $_.Meter -ne $CoverageMeter })
    $resources = @($billed | Select-Object -ExpandProperty FoundryResourceId -Unique).Count
    $total = ($billed | Measure-Object -Property Cost -Sum).Sum
    if ($AllSubscriptions -and $billed.Count -eq 0) { $noUsage++ }
    else {
        Write-Log ("Subscription {0}: {1} billed rows on {2} Foundry resource(s), {3:N2} {4}, run {5}." -f $sub, $billed.Count, $resources, [double]$total, $currency, $runId)
    }
    foreach ($row in $subRows) { $allRows.Add($row) }
}

if ($AllSubscriptions) {
    Write-Log ("Read {0} of {1} subscriptions; {2} had no Foundry usage in the window." -f ($SubscriptionList.Count - $skipped.Count), $SubscriptionList.Count, $noUsage)
    if ($skipped.Count) { Write-Warning ("Skipped {0} subscription(s) where the identity can't read cost (needs Cost Management Reader): {1}" -f $skipped.Count, ($skipped -join ', ')) }
}

if ($OutFile) {
    ConvertTo-Json -InputObject @($allRows) -Depth 5 | Set-Content -Path $OutFile -Encoding utf8
    Write-Log "Saved $($allRows.Count) rows to $OutFile."
}

if ($DryRun) {
    Write-Log "Dry run: wrote nothing. $($allRows.Count) rows would be sent."
    return
}

Send-Rows -Rows @($allRows)
Write-Log "Sent $($allRows.Count) rows to $StreamName. They appear in FoundryBilledUsage_CL within a few minutes."
