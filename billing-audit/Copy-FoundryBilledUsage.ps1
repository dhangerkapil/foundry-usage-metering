<#
.SYNOPSIS
    Copies billed usage for Microsoft Foundry resources from Cost Management into Log Analytics,
    so the Foundry billing audit workbook can compare it with Foundry's per-request logs. Also
    copies Claude's billed CCU, the daily token metrics and the deployment details that the
    workbook's Claude (CCU) tab compares.

.DESCRIPTION
    For each subscription, the script asks the Cost Management Query API for daily billed cost
    and quantity on every Foundry resource (Microsoft.CognitiveServices/accounts), grouped by
    resource, deployment tag, meter and unit. It then writes the rows to the
    FoundryBilledUsage_CL table through the Logs Ingestion API.

    Every run writes all days in the window again, with a new RunId. Cost Management can rerate
    the open month until the invoice closes, so the workbook uses the latest run for each
    subscription and day. Each run also writes one '(copy coverage)' row per subscription and
    day, so a day with no billed rows still counts as copied.

    For the Claude (CCU) tab, it also copies:
      - Claude's billed rows, from every resource in the subscription, not only Foundry
        resources, so rows on Azure Marketplace resources are kept too. Each row has the
        deployment, model and usage_type tags that Cost Management puts on CCU-billed Claude
        consumption. The Query API groups by one tag at a time, so the script asks once per
        deployment and once per model, and checks that the split adds up to Cost Management's
        totals; if it doesn't, that subscription's Claude rows aren't written and the job fails.
        Written to FoundryClaudeBilledUsage_CL. Skipped with -SkipClaude.
      - Azure Monitor's daily token totals per Foundry resource, deployment, model and metric
        (InputTokens, OutputTokens, cacheReadInputTokens, ephemeral5mInputTokens and
        ephemeral1hInputTokens), for the last -MetricsDays whole UTC days. Written to
        FoundryTokenMetrics_CL, with one '(copy coverage)' row per resource and day. Skipped
        with -MetricsDays 0.
      - Each deployment's model, version, type (SKU) and creation date from Azure Resource
        Manager. Written to FoundryDeployments_CL. Skipped with -MetricsDays 0.
      - Anthropic's Claude list rates, read once per run from Anthropic's pricing page
        (-RatesUrl) and checked: every price must read as USD per million tokens, and the page
        must have the sections and columns the script knows, found by their names. If anything
        doesn't, the run writes a Failed '(rates check)' row and no rates, so the audit keeps the
        last rates it read; the rest of the copy carries on. Written to FoundryClaudeRates_CL.
        Skipped with -SkipRates or -SkipClaude. The identity needs outbound HTTPS to the page.

    It runs in two places with no Azure PowerShell modules:
      - Locally, with the identity signed in to the Azure CLI ('az login').
      - As an Azure Automation runbook (PowerShell 7.6 runtime environment), with the
        Automation account's system-assigned managed identity.
        See "Copy every day" in docs/billing-audit-implementation-guide.md.

    The identity needs Cost Management Reader (or Reader) on each subscription, Monitoring
    Metrics Publisher on the data collection rule, and, for the token metrics, Monitoring
    Reader (or Reader) on the Foundry resources.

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
    resource in each subscription. Claude's billed rows are kept for these resources and for
    other resources in their resource groups.

.PARAMETER CostType
    ActualCost (default) or AmortizedCost. Use AmortizedCost to spread reservations over their
    term (provisioned throughput).

.PARAMETER MetricsDays
    Whole UTC days of token metrics to copy, ending yesterday (UTC). Default 93: every whole day
    Azure Monitor still keeps, so the first run backfills and every run refreshes. 0 copies no
    token metrics and no deployments.

.PARAMETER SkipClaude
    Don't copy Claude's billed rows or Anthropic's list rates. The token metrics and the
    deployments are still copied unless -MetricsDays is 0.

.PARAMETER SkipRates
    Don't read Anthropic's list rates. The audit then uses the rates it read before, and the
    workbook's built-in table for models it never read.

.PARAMETER RatesUrl
    Anthropic's pricing page, in Markdown. Default:
    https://platform.claude.com/docs/en/about-claude/pricing.md

.PARAMETER DryRun
    Read from Cost Management and Azure Monitor and print a summary, but write nothing.

.PARAMETER OutFile
    Also save the rows as JSON to this file.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -DataCollectionRuleImmutableId dcr-00000000000000000000000000000000 `
        -LogsIngestionEndpoint https://dcr-foundry-billing-audit-abcd.eastus2-1.ingest.monitor.azure.com

    Copies the previous month and this month up to yesterday, Claude's billed rows for the same
    days, and the last 93 days of token metrics.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 -DryRun -From 2026-10-01 -To 2026-10-24

    Shows what would be copied for October 1 to 24, without writing anything.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '*' -TenantId 00000000-0000-0000-0000-000000000000 -DryRun

    Shows what would be copied from every subscription you can read in the tenant.

.EXAMPLE
    ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 -SkipClaude -MetricsDays 0 `
        -DataCollectionRuleImmutableId dcr-00000000000000000000000000000000 `
        -LogsIngestionEndpoint https://dcr-foundry-billing-audit-abcd.eastus2-1.ingest.monitor.azure.com

    Copies billed usage only, as the script did before the Claude (CCU) tab.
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
    [ValidateRange(0, 93)][int] $MetricsDays = 93,
    [switch] $SkipClaude,
    [switch] $SkipRates,
    [ValidatePattern('^https://')][string] $RatesUrl = 'https://platform.claude.com/docs/en/about-claude/pricing.md',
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
$TokenMetrics    = 'InputTokens', 'OutputTokens', 'cacheReadInputTokens', 'ephemeral5mInputTokens', 'ephemeral1hInputTokens'
$AccountsApiVersion = '2024-10-01'
$MetricsApiVersion  = '2023-10-01'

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
        for ($attempt = 1; ; $attempt++) {
            try { $t = Invoke-RestMethod -Method Get -Uri "$($env:IDENTITY_ENDPOINT)?resource=$([uri]::EscapeDataString($Resource))" -Headers $headers; break }
            catch { if (-not (Test-TransientError $_) -or $attempt -ge 3) { throw }; Start-Sleep -Seconds (10 * $attempt) }
        }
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

function Test-TransientError($ErrorRecord) {
    # Network failures, which Invoke-WebRequest throws even with -SkipHttpErrorCheck: a connection reset or refused, a
    # name that didn't resolve, a timeout. An HTTP error status isn't one of them.
    $e = $ErrorRecord.Exception
    while ($e) {
        if ($e -is [Microsoft.PowerShell.Commands.HttpResponseException]) { return $false }
        if ($e -is [System.Net.Http.HttpRequestException] -or $e -is [System.IO.IOException] -or $e -is [System.Net.Sockets.SocketException] -or
            $e -is [System.Threading.Tasks.TaskCanceledException] -or $e -is [System.TimeoutException]) { return $true }
        $e = $e.InnerException
    }
    $false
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
            try { $r = Invoke-WebRequest -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $json -SkipHttpErrorCheck }
            catch {
                if (-not (Test-TransientError $_) -or $attempt -ge $MaxRetries) { throw }
                Write-Warning "Cost Management query failed: $($_.Exception.Message) Retrying in $(15 * $attempt) s (attempt $attempt of $MaxRetries)."
                Start-Sleep -Seconds (15 * $attempt)
                continue
            }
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
        for ($attempt = 1; ; $attempt++) {
            try { $page = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $(Get-AccessToken -Resource 'https://management.azure.com/')" }; break }
            catch { if (-not (Test-TransientError $_) -or $attempt -ge 3) { throw }; Start-Sleep -Seconds (15 * $attempt) }
        }
        $page.value | Where-Object { $_.state -eq 'Enabled' } | ForEach-Object { $_.subscriptionId }
        $uri = $page.nextLink
    }
}

function Send-RowBatches {
    # Logs Ingestion API, in batches well under the 1 MB request limit.
    param([object[]] $Rows, [string] $Stream)
    $endpoint = $LogsIngestionEndpoint.TrimEnd('/')
    $uri = "$endpoint/dataCollectionRules/$DataCollectionRuleImmutableId/streams/$($Stream)?api-version=2023-01-01"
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
            if ($r.StatusCode -in 400, 404 -and $Stream -ne $StreamName -and $r.Content -match '(?i)stream') {
                $skip = if ($Stream -eq 'Custom-FoundryClaudeRates') { '-SkipRates' } else { '-SkipClaude -MetricsDays 0' }
                throw "The data collection rule has no stream $Stream. Deploy this version of the audit again to add it, or run with $skip. $($r.Content)"
            }
            throw "Logs Ingestion API returned HTTP $($r.StatusCode) for $($Stream): $($r.Content)"
        }
    }
}

function Send-Rows {
    # Sends the rows of one stream. A network error can break a batch after the API accepted it, so a batch is never sent
    # twice under the same run: every row of the stream is sent again, under new run IDs and a later TimeGenerated. The
    # audit uses the newest copy of each day, and the new pass covers every day the broken one did, so once it's through,
    # nothing the broken pass wrote is used.
    param([object[]] $Rows, [string] $Stream = $StreamName)
    for ($pass = 1; ; $pass++) {
        try { Send-RowBatches -Rows $Rows -Stream $Stream; return }
        catch {
            if (-not (Test-TransientError $_) -or $pass -ge 3) { throw }
            Write-Warning "Sending to $Stream failed: $($_.Exception.Message) Sending its $($Rows.Count) rows again under new run IDs in $(30 * $pass) s."
            Start-Sleep -Seconds (30 * $pass)
            $runIds = @{}
            $resentAt = [DateTime]::UtcNow.ToString('o')
            $Rows = @(foreach ($row in $Rows) {
                $copy = $row.PSObject.Copy()
                if (-not $runIds.ContainsKey($copy.RunId)) { $runIds[$copy.RunId] = [guid]::NewGuid().ToString() }
                $copy.RunId = $runIds[$copy.RunId]
                $copy.TimeGenerated = $resentAt
                $copy
            })
        }
    }
}

function ConvertTo-UtcDateTime($Value) {
    # ConvertFrom-Json returns ISO dates as [datetime] before PowerShell 7.5's -DateKind; accept both.
    if ($Value -is [datetime]) { if ($Value.Kind -eq 'Unspecified') { return [DateTime]::SpecifyKind($Value, 'Utc') } return $Value.ToUniversalTime() }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
}

function Invoke-ArmRequest {
    # One Azure Resource Manager request, retried on throttling (429) and server errors.
    param([Parameter(Mandatory)][string] $Uri, [string] $Method = 'Get', [string] $Body, [string] $Subscription, [switch] $AllowNotFound)
    if ($Uri -notmatch '^https://') { $Uri = "https://management.azure.com$Uri" }
    for ($attempt = 1; ; $attempt++) {
        $request = @{ Method = $Method; Uri = $Uri; SkipHttpErrorCheck = $true
            Headers = @{ Authorization = "Bearer $(Get-AccessToken -Resource 'https://management.azure.com/' -Subscription $Subscription)" } }
        if ($Body) { $request.ContentType = 'application/json'; $request.Body = $Body }
        try { $r = Invoke-WebRequest @request }
        catch {
            if (-not (Test-TransientError $_) -or $attempt -ge $MaxRetries) { throw }
            Start-Sleep -Seconds ([Math]::Min(120, 15 * $attempt))
            continue
        }
        if ($r.StatusCode -eq 200) { return ($r.Content | ConvertFrom-Json -Depth 50) }
        if ($r.StatusCode -eq 404 -and $AllowNotFound) { return $null }
        if (($r.StatusCode -eq 429 -or $r.StatusCode -ge 500) -and $attempt -lt $MaxRetries) {
            Start-Sleep -Seconds ([Math]::Min(120, (Get-RetryDelaySeconds $r)))
            continue
        }
        throw "$Method $Uri returned HTTP $($r.StatusCode): $($r.Content)"
    }
}

function Get-ArmList([string] $Uri, [string] $Subscription) {
    # Every item of a list, following nextLink pages.
    while ($Uri) {
        $page = Invoke-ArmRequest -Uri $Uri -Subscription $Subscription
        $page.value
        $Uri = $page.nextLink
    }
}

function Get-FoundryAccounts {
    # Foundry resources (kinds AIServices and OpenAI) to read metrics from: -FoundryResourceId, or every
    # one the identity can read in the subscriptions. Azure Resource Graph returns only resources the
    # identity can read, so Monitoring Reader on each Foundry resource is enough.
    if ($ResourceFilter) {
        foreach ($id in $ResourceFilter) {
            $a = Invoke-ArmRequest -Uri "$($id.TrimEnd('/'))?api-version=$AccountsApiVersion" -Subscription $id.Split('/')[2] -AllowNotFound
            if ($a) { [pscustomobject]@{ id = $a.id.ToLowerInvariant(); name = $a.name; subscriptionId = $a.id.Split('/')[2].ToLowerInvariant() } }
            else { Write-Warning "Foundry resource not found, or no read access: $id" }
        }
        return
    }
    $query = "resources | where type =~ 'microsoft.cognitiveservices/accounts' and kind in~ ('AIServices', 'OpenAI') | project id = tolower(id), name, subscriptionId = tolower(subscriptionId) | order by id asc"
    for ($i = 0; $i -lt $SubscriptionList.Count; $i += 1000) {
        $subs = @($SubscriptionList[$i..([Math]::Min($i + 1000, $SubscriptionList.Count) - 1)])
        $skipToken = $null
        do {
            $options = @{ resultFormat = 'objectArray'; '$top' = 1000 }
            if ($skipToken) { $options['$skipToken'] = $skipToken }
            $body = @{ subscriptions = $subs; query = $query; options = $options } | ConvertTo-Json -Depth 5 -Compress
            $page = Invoke-ArmRequest -Method Post -Uri '/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01' -Body $body -Subscription $subs[0]
            $page.data
            $skipToken = $page.'$skipToken'
        } while ($skipToken)
    }
}

function Get-TokenMetricRows($Account, [datetime] $FirstDay, [datetime] $LastDay, [string] $CopiedAt, [string] $RunId) {
    # Daily token totals for one Foundry resource, split by deployment and model, in requests of at most
    # 30 days: a longer timespan is cut short without an error. Adds one '(copy coverage)' row per day.
    $runId = $RunId
    $sub = $Account.subscriptionId
    $filter = [uri]::EscapeDataString("ModelDeploymentName eq '*' and ModelName eq '*'")
    $days = [System.Collections.Generic.HashSet[string]]::new()
    for ($start = $FirstDay; $start -le $LastDay; $start = $start.AddDays(30)) {
        $end = $start.AddDays(30)
        if ($end -gt $LastDay.AddDays(1)) { $end = $LastDay.AddDays(1) }
        $timespan = '{0:yyyy-MM-ddTHH:mm:ssZ}/{1:yyyy-MM-ddTHH:mm:ssZ}' -f $start, $end
        $uri = "$($Account.id)/providers/Microsoft.Insights/metrics?api-version=$MetricsApiVersion&metricnamespace=Microsoft.CognitiveServices/accounts" +
            "&metricnames=$($TokenMetrics -join ',')&interval=P1D&aggregation=Total&top=500&`$filter=$filter&timespan="
        $result = Invoke-ArmRequest -Uri "$uri$timespan" -Subscription $sub
        if ([string]$result.timespan -ne $timespan) {
            # Azure Monitor moves a start older than its retention to the retention edge, and the daily buckets
            # move with it. Ask again from the next UTC midnight so each bucket is one UTC day.
            $returnedStart = ConvertTo-UtcDateTime (([string]$result.timespan -split '/')[0])
            $aligned = [DateTime]::SpecifyKind($returnedStart.Date.AddDays($(if ($returnedStart.TimeOfDay.Ticks) { 1 } else { 0 })), 'Utc')
            if ($aligned -ge $end) { continue }
            $timespan = '{0:yyyy-MM-ddTHH:mm:ssZ}/{1:yyyy-MM-ddTHH:mm:ssZ}' -f $aligned, $end
            $result = Invoke-ArmRequest -Uri "$uri$timespan" -Subscription $sub
            if ([string]$result.timespan -ne $timespan) { throw "Asked Azure Monitor for $timespan and got $($result.timespan); the days wouldn't be whole UTC days." }
        }
        $chunkStart = ConvertTo-UtcDateTime (([string]$result.timespan -split '/')[0])
        for ($d = $chunkStart; $d -lt $end; $d = $d.AddDays(1)) { [void]$days.Add($d.ToString('yyyy-MM-dd')) }
        foreach ($m in @($result.value)) {
            $metric = [string]$m.name.value
            if ($metric -notin $TokenMetrics) { continue }
            # An incomplete answer must not become the latest copy of these days: fail the resource instead.
            if ($m.errorCode -and $m.errorCode -ne 'Success') { throw "$($Account.name) $($metric) $($timespan): $($m.errorCode) $($m.errorMessage)" }
            if (@($m.timeseries).Count -ge 500) { throw "$($Account.name) $($metric) $($timespan): 500 deployment and model pairs, the most one request returns, so some may be missing." }
            foreach ($series in @($m.timeseries)) {
                $dims = @{}
                foreach ($mv in @($series.metadatavalues)) { $dims[([string]$mv.name.value).ToLowerInvariant()] = [string]$mv.value }
                foreach ($point in @($series.data)) {
                    if ($null -eq $point.total -or [double]$point.total -eq 0) { continue }
                    [pscustomobject][ordered]@{
                        TimeGenerated = $CopiedAt; RunId = $runId; Day = (ConvertTo-UtcDateTime $point.timeStamp).ToString('yyyy-MM-ddT00:00:00Z')
                        SubscriptionId = $sub; FoundryResourceId = $Account.id; Deployment = $dims['modeldeploymentname'].ToLowerInvariant()
                        Model = $dims['modelname']; Metric = $metric; Tokens = [long][Math]::Round([double]$point.total)
                    }
                }
            }
        }
    }
    foreach ($day in $days) {
        [pscustomobject][ordered]@{
            TimeGenerated = $CopiedAt; RunId = $runId; Day = "$($day)T00:00:00Z"; SubscriptionId = $sub; FoundryResourceId = $Account.id
            Deployment = ''; Model = ''; Metric = $CoverageMeter; Tokens = 0L
        }
    }
}

function Get-DeploymentRows($Account, [string] $CopiedAt, [string] $RunId) {
    foreach ($d in @(Get-ArmList "$($Account.id)/deployments?api-version=$AccountsApiVersion" $Account.subscriptionId)) {
        [pscustomobject][ordered]@{
            TimeGenerated = $CopiedAt; RunId = $RunId; SubscriptionId = $Account.subscriptionId; FoundryResourceId = $Account.id
            Deployment = ([string]$d.name).ToLowerInvariant(); Model = [string]$d.properties.model.name; ModelVersion = [string]$d.properties.model.version
            ModelFormat = [string]$d.properties.model.format; Sku = [string]$d.sku.name; Capacity = [int]$d.sku.capacity
            CreatedAt = $(if ($d.systemData.createdAt) { (ConvertTo-UtcDateTime $d.systemData.createdAt).ToString('o') } else { $null })
        }
    }
}

function Get-ClaudeBilledRows([string] $Sub, [string] $CopiedAt) {
    # Claude's billed rows at subscription scope: Azure Marketplace usage whose meter names Claude, on any resource.
    # Cost Management tags CCU-billed Claude rows with deployment, model and usage_type, but the Query API groups
    # by one tag at a time, so: one query by usage_type, one by deployment, one per deployment by usage_type, one by
    # model, and one per model by deployment. The totals of the first three must agree, or nothing is copied.
    $runId = [guid]::NewGuid().ToString()
    $base = @(
        @{ dimensions = @{ name = 'PublisherType'; operator = 'In'; values = @('Marketplace') } }
        @{ dimensions = @{ name = 'ChargeType'; operator = 'In'; values = @('Usage') } }
    )
    function New-Body([object[]] $Grouping, [hashtable] $TagFilter) {
        $f = @($base)
        if ($TagFilter) { $f += @{ tags = $TagFilter } }
        @{
            type = $CostType; timeframe = 'Custom'
            timePeriod = @{ from = $fromDay.ToString('yyyy-MM-ddT00:00:00Z'); to = $toDay.ToString('yyyy-MM-ddT23:59:59Z') }
            dataset = @{
                granularity = 'Daily'
                aggregation = @{ cost = @{ name = 'Cost'; function = 'Sum' }; quantity = @{ name = 'UsageQuantity'; function = 'Sum' } }
                grouping = $Grouping; filter = @{ and = $f }
            }
        }
    }
    function Read-Rows($Result) {
        $col = @{}
        for ($i = 0; $i -lt $Result.Columns.Count; $i++) { $col[$Result.Columns[$i]] = $i }
        foreach ($r in $Result.Rows) {
            $o = @{}
            foreach ($k in $col.Keys) { $o[$k] = $r[$col[$k]] }
            $o.Day = [datetime]::ParseExact([string]$o.UsageDate, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture).ToString('yyyy-MM-ddT00:00:00Z')
            $o.ResourceId = ([string]$o.ResourceId).ToLowerInvariant()
            [pscustomobject]$o
        }
    }
    $isClaude = { param($row) [string]$row.Meter -match '(?i)claude' }
    # The whole subscription, even with -FoundryResourceId: a filtered copy must not become the latest copy of a day
    # and hide other resources. The workbook filters by the selected Foundry resources.
    $keep = { param($row) $true }

    $grouping = @(@{ type = 'Dimension'; name = 'ResourceId' }, @{ type = 'Dimension'; name = 'Meter' }, @{ type = 'Dimension'; name = 'UnitOfMeasure' })
    $byType = @(Read-Rows (Invoke-CostQuery -Subscription $Sub -Body (New-Body ($grouping + @{ type = 'TagKey'; name = 'usage_type' }))) |
        Where-Object { (& $isClaude $_) -and (& $keep $_) })
    $rows = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $currency = ''
    if ($byType) {
        $currency = [string]($byType | Where-Object { $_.Currency } | Select-Object -First 1).Currency
        # Rows without a usage_type tag (older bills, per-model plans) are kept as they are.
        foreach ($r in $byType | Where-Object { -not $_.TagValue }) {
            $rows.Add([pscustomobject][ordered]@{ Day = $r.Day; ResourceId = $r.ResourceId; Deployment = ''; Model = ''; UsageType = ''
                Meter = [string]$r.Meter; UnitOfMeasure = [string]$r.UnitOfMeasure; Quantity = [double]$r.UsageQuantity; Cost = [double]$r.Cost; Currency = [string]$r.Currency })
        }
        # Split each usage type by deployment: one query per deployment, grouped by usage_type. Observed 2026-12-03: called
        # as a managed identity, filtering on a single usage_type value and grouping by deployment returned twice the
        # input-tokens quantity, while this shape returned the same figures for a user and a managed identity.
        $byDeployment = @(Read-Rows (Invoke-CostQuery -Subscription $Sub -Body (New-Body ($grouping + @{ type = 'TagKey'; name = 'deployment' }))) |
            Where-Object { (& $isClaude $_) -and (& $keep $_) })
        $split = [System.Collections.Generic.List[object]]::new()
        foreach ($deployment in @($byDeployment | Where-Object { $_.TagValue } | ForEach-Object { [string]$_.TagValue } | Sort-Object -Unique -CaseSensitive)) {
            $filter = @{ name = 'deployment'; operator = 'In'; values = @($deployment) }
            foreach ($r in Read-Rows (Invoke-CostQuery -Subscription $Sub -Body (New-Body ($grouping + @{ type = 'TagKey'; name = 'usage_type' }) $filter)) |
                Where-Object { (& $isClaude $_) -and (& $keep $_) }) {
                $split.Add([pscustomobject]@{ Key = "$($r.Day)|$($r.ResourceId)|$($r.Meter)|$($r.UnitOfMeasure)"; Deployment = $deployment; UsageType = [string]$r.TagValue
                    Day = $r.Day; ResourceId = $r.ResourceId; Meter = [string]$r.Meter; UnitOfMeasure = [string]$r.UnitOfMeasure
                    Quantity = [double]$r.UsageQuantity; Cost = [double]$r.Cost; Currency = [string]$r.Currency })
            }
        }
        foreach ($s in $split | Where-Object UsageType) {
            $rows.Add([pscustomobject][ordered]@{ Day = $s.Day; ResourceId = $s.ResourceId; Deployment = $s.Deployment.ToLowerInvariant(); Model = ''; UsageType = $s.UsageType
                Meter = $s.Meter; UnitOfMeasure = $s.UnitOfMeasure; Quantity = $s.Quantity; Cost = $s.Cost; Currency = $s.Currency })
        }
        # The three queries must agree, per day, resource and meter (Cost Management reports CCU to 4 decimals):
        #  1. each deployment's usage types add up to that deployment's total;
        #  2. no usage type's split exceeds its total; what's left has no deployment tag and is kept as such;
        #  3. those leftovers, plus the rows without a usage_type, add up to the rows without a deployment tag.
        # Each check runs over the keys of both sides, so a split row with no matching total fails too.
        $tolerance = { param([double] $a, [double] $b) [Math]::Abs($a - $b) -le 0.01 + 1e-6 * [Math]::Max([Math]::Abs($a), [Math]::Abs($b)) }
        $keyOf = { param($r) "$($r.Day)|$($r.ResourceId)|$($r.Meter)|$($r.UnitOfMeasure)" }
        $deploymentTotal = @{}; foreach ($d in $byDeployment | Where-Object TagValue) { $k = "$(& $keyOf $d)|$([string]$d.TagValue)"; $deploymentTotal[$k] = [double]$deploymentTotal[$k] + [double]$d.UsageQuantity }
        $splitByDeployment = @{}; foreach ($s in $split) { $k = "$($s.Key)|$($s.Deployment)"; $splitByDeployment[$k] = [double]$splitByDeployment[$k] + $s.Quantity }
        foreach ($k in @($deploymentTotal.Keys + $splitByDeployment.Keys | Sort-Object -Unique -CaseSensitive)) {
            if (-not (& $tolerance ([double]$deploymentTotal[$k]) ([double]$splitByDeployment[$k]))) {
                $problems.Add("$($k.Substring(0, 10)) deployment $($k.Split('|')[-1]): total $([double]$deploymentTotal[$k]), by usage type $([double]$splitByDeployment[$k])")
            }
        }
        $typeTotal = @{}; foreach ($t in $byType | Where-Object TagValue) { $typeTotal["$(& $keyOf $t)|$([string]$t.TagValue)"] = $t }
        $splitByType = @{}; foreach ($s in $split | Where-Object UsageType) { $k = "$($s.Key)|$($s.UsageType)"; if (-not $splitByType[$k]) { $splitByType[$k] = @{ Quantity = 0.0; Cost = 0.0 } }; $splitByType[$k].Quantity += $s.Quantity; $splitByType[$k].Cost += $s.Cost }
        $leftover = @{}
        foreach ($k in @($typeTotal.Keys + $splitByType.Keys | Sort-Object -Unique -CaseSensitive)) {
            $t = $typeTotal[$k]
            $quantity = $(if ($t) { [double]$t.UsageQuantity } else { 0.0 }) - $(if ($splitByType[$k]) { $splitByType[$k].Quantity } else { 0.0 })
            if ($quantity -lt -0.01 -or -not $t) {
                if ([Math]::Abs($quantity) -gt 0.01) { $problems.Add("$($k.Substring(0, 10)) usage type $($k.Split('|')[-1]): total $(if ($t) { [double]$t.UsageQuantity } else { 'none' }), by deployment $($splitByType[$k].Quantity)") }
                continue
            }
            $baseKey = $k.Substring(0, $k.LastIndexOf('|'))
            $leftover[$baseKey] = [double]$leftover[$baseKey] + [Math]::Max($quantity, 0.0)
            if ($quantity -gt 0.0001) {
                $cost = [double]$t.Cost - $(if ($splitByType[$k]) { $splitByType[$k].Cost } else { 0.0 })
                $rows.Add([pscustomobject][ordered]@{ Day = $t.Day; ResourceId = $t.ResourceId; Deployment = ''; Model = ''; UsageType = [string]$t.TagValue
                    Meter = [string]$t.Meter; UnitOfMeasure = [string]$t.UnitOfMeasure; Quantity = $quantity; Cost = $cost; Currency = [string]$t.Currency })
            }
        }
        $noUsageType = @{}; foreach ($t in $byType | Where-Object { -not $_.TagValue }) { $k = & $keyOf $t; $noUsageType[$k] = [double]$noUsageType[$k] + [double]$t.UsageQuantity }
        $noDeployment = @{}; foreach ($d in $byDeployment | Where-Object { -not $_.TagValue }) { $k = & $keyOf $d; $noDeployment[$k] = [double]$noDeployment[$k] + [double]$d.UsageQuantity }
        foreach ($k in @(@($byType + $byDeployment | ForEach-Object { & $keyOf $_ }) + @($split | ForEach-Object { $_.Key }) | Sort-Object -Unique -CaseSensitive)) {
            if (-not (& $tolerance ([double]$leftover[$k] + [double]$noUsageType[$k]) ([double]$noDeployment[$k]))) {
                $problems.Add("$($k.Substring(0, 10)): without a deployment tag $([double]$noDeployment[$k]), from the usage-type split $([double]$leftover[$k] + [double]$noUsageType[$k])")
            }
        }
        # The model tag, per day, resource and deployment.
        $models = @(Read-Rows (Invoke-CostQuery -Subscription $Sub -Body (New-Body (@(@{ type = 'Dimension'; name = 'Meter' }, @{ type = 'TagKey'; name = 'model' })))) |
            Where-Object { (& $isClaude $_) -and $_.TagValue } | ForEach-Object { [string]$_.TagValue } | Sort-Object -Unique)
        $modelOf = @{}
        foreach ($model in $models) {
            $filter = @{ name = 'model'; operator = 'In'; values = @($model) }
            foreach ($r in Read-Rows (Invoke-CostQuery -Subscription $Sub -Body (New-Body (@(@{ type = 'Dimension'; name = 'ResourceId' }, @{ type = 'TagKey'; name = 'deployment' })) $filter))) {
                $modelOf["$($r.Day)|$($r.ResourceId)|$(([string]$r.TagValue).ToLowerInvariant())"] = $model
            }
        }
        foreach ($r in $rows) { if ($r.UsageType) { $r.Model = [string]$modelOf["$($r.Day)|$($r.ResourceId)|$($r.Deployment)"] } }
    }
    if ($problems.Count) {
        # Nothing is written for the subscription, not even its coverage rows, so the last consistent copy stays the latest.
        foreach ($p in $problems | Select-Object -First 10) { Write-Warning "Claude billing, subscription ${Sub}: $p" }
        throw "Cost Management returned Claude totals that don't add up for subscription $Sub ($($problems.Count) checks failed). Its Claude rows weren't copied; the previous copy stays the latest."
    }
    foreach ($r in $rows) {
        [pscustomobject][ordered]@{
            TimeGenerated = $CopiedAt; RunId = $runId; UsageDate = $r.Day; SubscriptionId = $Sub.ToLowerInvariant(); ResourceId = $r.ResourceId
            Deployment = $r.Deployment; Model = $r.Model; UsageType = $r.UsageType; Meter = $r.Meter; UnitOfMeasure = $r.UnitOfMeasure
            Quantity = $r.Quantity; Cost = $r.Cost; Currency = $r.Currency; CostType = $CostType
        }
    }
    for ($d = $fromDay; $d -le $toDay; $d = $d.AddDays(1)) {
        [pscustomobject][ordered]@{
            TimeGenerated = $CopiedAt; RunId = $runId; UsageDate = $d.ToString('yyyy-MM-ddT00:00:00Z'); SubscriptionId = $Sub.ToLowerInvariant(); ResourceId = ''
            Deployment = ''; Model = ''; UsageType = ''; Meter = $CoverageMeter; UnitOfMeasure = ''; Quantity = 0.0; Cost = 0.0; Currency = $currency; CostType = $CostType
        }
    }
}

function Read-ClaudePricingPage([string] $Url) {
    # Anthropic's pricing page as Markdown. Throttling, server errors and network errors are tried again twice.
    $problem = ''
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Seconds (15 * ($attempt - 1)) }
        try { $r = Invoke-WebRequest -Uri $Url -Headers @{ Accept = 'text/markdown, text/plain' } -TimeoutSec 60 -MaximumRedirection 3 -SkipHttpErrorCheck }
        catch { $problem = $_.Exception.Message; continue }
        if ($r.StatusCode -eq 200) {
            $content = [string]$r.Content
            if ($content.Length -lt 1000 -or $content.Length -gt 2000000) { throw "$Url returned $($content.Length) characters, which isn't the pricing page." }
            return $content
        }
        $problem = "HTTP $($r.StatusCode)"
        if ($r.StatusCode -ne 429 -and $r.StatusCode -lt 500) { break }
    }
    throw "Couldn't read $($Url): $problem."
}

function ConvertFrom-ClaudePricingPage([string] $Markdown) {
    # Anthropic's list rates from its pricing page in Markdown. Sections and columns are found by their names, never by
    # position, and anything unexpected throws: a changed page gives no rates rather than wrong ones.
    $lines = @($Markdown -split "`r?`n")
    $section = {
        param([string] $Heading)
        $start = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i].Trim() -eq $Heading) { if ($start -ge 0) { throw "The section '$Heading' appears twice." }; $start = $i }
        }
        if ($start -lt 0) { throw "The section '$Heading' wasn't found." }
        $level = $Heading.IndexOf(' ')
        $end = $start + 1
        while ($end -lt $lines.Count -and -not ($lines[$end] -match '^(#{1,6}) ' -and $Matches[1].Length -le $level)) { $end++ }
        if ($end -le $start + 1) { return , @() }
        , @($lines[($start + 1)..($end - 1)])
    }
    $table = {
        param([string[]] $Lines, [string] $Name)
        $h = -1
        for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '^\|\s*Model\s*\|') { $h = $i; break } }
        if ($h -lt 0) { throw "The $Name table wasn't found." }
        $cells = { param([string] $Line) , @($Line.Trim().Trim('|') -split '\|' | ForEach-Object { $_.Trim() }) }
        $headers = & $cells $Lines[$h]
        if ($h + 1 -ge $Lines.Count -or $Lines[$h + 1] -notmatch '^\|[\s:|-]+$') { throw "The $Name table has no header separator." }
        $rows = [System.Collections.Generic.List[object]]::new()
        for ($i = $h + 2; $i -lt $Lines.Count -and $Lines[$i].Trim().StartsWith('|'); $i++) {
            $c = & $cells $Lines[$i]
            if ($c.Count -ne $headers.Count) { throw "A row of the $Name table has $($c.Count) cells, not $($headers.Count): $($Lines[$i])" }
            $rows.Add($c)
        }
        if (-not $rows.Count) { throw "The $Name table has no rows." }
        [pscustomobject]@{ Headers = $headers; Rows = $rows }
    }
    $price = {
        param([string] $Cell, [string] $What)
        $m = [regex]::Matches(($Cell -replace '<sup>.*?</sup>', ''), '\$\s*([0-9]+(?:\.[0-9]+)?)\s*(?:USD\s*)?/\s*MTok')
        if ($m.Count -ne 1) { throw "Can't read one price in USD per million tokens from '$Cell' ($What)." }
        $v = [double]::Parse($m[0].Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
        if ($v -le 0 -or $v -ge 10000) { throw "The price $v in '$Cell' ($What) is out of range." }
        $v
    }
    $modelId = {
        # 'Claude Opus 5.5' becomes claude-opus-5-5, as Foundry names the model. Footnotes and notes in brackets are dropped.
        param([string] $Name)
        $clean = $Name -replace '<sup>.*?</sup>', '' -replace '\(\s*\[[^\]]*\]\([^)]*\)\s*\)', '' -replace '\([^)]*\)', ''
        $id = $clean.Trim().ToLowerInvariant() -replace '\s+', '-' -replace '\.', '-'
        if ($id -cmatch '^claude-[a-z]+(-[0-9]+){1,2}$') { $id } else { $null }
    }
    $warnings = [System.Collections.Generic.List[string]]::new()
    $rows = [System.Collections.Generic.List[object]]::new()

    # 1. Model pricing.
    $t = & $table (& $section '## Model pricing') 'model pricing'
    # Each rate's column by its header as the page names it today; if that header changes, by a looser pattern that
    # must then match exactly one column. Any other column is reported, and its prices aren't used.
    $exact = [ordered]@{ Input = '^base input'; Write5m = '^5m cache write'; Write1h = '^1h cache write'; Read = '^cache hits'; Output = '^output' }
    $loose = [ordered]@{ Input = '^(?!.*cache).*input'; Write5m = '5m'; Write1h = '1h'; Read = 'hit'; Output = 'output' }
    $col = @{}
    foreach ($k in $exact.Keys) {
        $found = @(for ($i = 1; $i -lt $t.Headers.Count; $i++) { if ($t.Headers[$i].ToLowerInvariant() -match $exact[$k]) { $i } })
        if (-not $found) { $found = @(for ($i = 1; $i -lt $t.Headers.Count; $i++) { if ($t.Headers[$i].ToLowerInvariant() -match $loose[$k]) { $i } }) }
        if ($found.Count -ne 1) { throw "The model pricing table has $(if ($found) { 'several columns' } else { 'no column' }) for $($k): $($t.Headers -join ' | ')" }
        $col[$k] = $found[0]
    }
    if (@($col.Values | Sort-Object -Unique).Count -ne $col.Count) { throw "One column of the model pricing table matches two rates: $($t.Headers -join ' | ')" }
    for ($i = 1; $i -lt $t.Headers.Count; $i++) {
        if ($i -notin $col.Values) { $warnings.Add("The model pricing table has a column the audit doesn't use: $($t.Headers[$i])") }
    }
    foreach ($r in $t.Rows) {
        $tier = if ($r[0] -match '\(for prompts over ([0-9,]+) tokens\)') { "prompts over $($Matches[1]) tokens" } else { '' }
        $id = & $modelId $r[0]
        if (-not $id) { $warnings.Add("Skipped a model the script can't name: $($r[0])"); continue }
        $display = (($r[0] -replace '<sup>.*?</sup>', '' -replace '\(\s*\[[^\]]*\]\([^)]*\)\s*\)', '') -replace '\s+', ' ').Trim()
        $rows.Add([pscustomobject][ordered]@{
            Model = $id; DisplayName = $display; Tier = $tier
            InputPerM = & $price $r[$col.Input] "$id, input"; CacheWrite5mPerM = & $price $r[$col.Write5m] "$id, 5m cache writes"
            CacheWrite1hPerM = & $price $r[$col.Write1h] "$id, 1h cache writes"; CacheReadPerM = & $price $r[$col.Read] "$id, cache hits"
            OutputPerM = & $price $r[$col.Output] "$id, output"; DataZoneMultiplier = $null
        })
    }

    # 2. Fast mode: its own input and output rates; the caching multipliers apply on top, as for the base model. Columns
    # are found as in the model pricing table: by the header the page uses today, else by a looser pattern, and each
    # must match exactly one column.
    $f = & $table (& $section '### Fast mode pricing') 'fast mode pricing'
    $fc = @{}
    foreach ($k in 'Input', 'Output') {
        $found = @(for ($i = 1; $i -lt $f.Headers.Count; $i++) { if ($f.Headers[$i].Trim().ToLowerInvariant() -eq $k.ToLowerInvariant()) { $i } })
        if (-not $found) { $found = @(for ($i = 1; $i -lt $f.Headers.Count; $i++) { if ($f.Headers[$i].ToLowerInvariant() -match $k.ToLowerInvariant()) { $i } }) }
        if ($found.Count -ne 1) { throw "The fast mode pricing table has $(if ($found) { 'several columns' } else { 'no column' }) for $($k): $($f.Headers -join ' | ')" }
        $fc[$k] = $found[0]
    }
    if ($fc.Input -eq $fc.Output) { throw "One column of the fast mode pricing table matches both rates: $($f.Headers -join ' | ')" }
    for ($i = 1; $i -lt $f.Headers.Count; $i++) {
        if ($i -notin $fc.Values) { $warnings.Add("The fast mode table has a column the audit doesn't use: $($f.Headers[$i])") }
    }
    foreach ($r in $f.Rows) {
        $tier = if ($r[0] -match '\(for prompts over ([0-9,]+) tokens\)') { "prompts over $($Matches[1]) tokens" } else { '' }
        $baseId = & $modelId $r[0]
        $base = @($rows | Where-Object { $_.Model -eq $baseId -and -not $_.Tier })[0]
        if (-not $base) { throw "Fast mode lists '$($r[0])', which has no row in the model pricing table." }
        $in = & $price $r[$fc.Input] "$baseId fast mode, input"
        $rows.Add([pscustomobject][ordered]@{
            Model = "$baseId-fast"; DisplayName = "$($base.DisplayName) (fast mode)"; Tier = $tier
            InputPerM = $in; CacheWrite5mPerM = [math]::Round($in * $base.CacheWrite5mPerM / $base.InputPerM, 6)
            CacheWrite1hPerM = [math]::Round($in * $base.CacheWrite1hPerM / $base.InputPerM, 6); CacheReadPerM = [math]::Round($in * $base.CacheReadPerM / $base.InputPerM, 6)
            OutputPerM = & $price $r[$fc.Output] "$baseId fast mode, output"; DataZoneMultiplier = $null
        })
    }

    # 3. Data Zone: one sentence gives the first model version it applies to and the multiplier.
    $dz = [regex]::Matches(((& $section '### Data residency pricing') -join ' '), 'For Claude (\d+(?:\.\d+)?) and later models[^.]*?incurs an? ([0-9]+(?:\.[0-9]+)?)x multiplier')
    if ($dz.Count -ne 1) { throw "The data residency rule was found $($dz.Count) times, not once." }
    $from = [version]$(if ($dz[0].Groups[1].Value.Contains('.')) { $dz[0].Groups[1].Value } else { "$($dz[0].Groups[1].Value).0" })
    $mult = [double]::Parse($dz[0].Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
    if ($mult -lt 1 -or $mult -gt 2) { throw "The data residency multiplier $mult is out of range." }
    foreach ($x in $rows) {
        $m = [regex]::Match(($x.Model -replace '-fast$', ''), '^claude-[a-z]+-(\d+)(?:-(\d+))?$')
        $x.DataZoneMultiplier = if (-not $m.Success) { $null }
            elseif ([version]('{0}.{1}' -f $m.Groups[1].Value, $(if ($m.Groups[2].Success) { $m.Groups[2].Value } else { '0' })) -ge $from) { $mult } else { 1.0 }
    }

    # 4. What Foundry bills against: the CCU price and the Data Zone deployment type. The audit assumes both; a change warns.
    $foundry = (& $section '## Claude in Microsoft Foundry pricing') -join ' '
    $ccu = [regex]::Match($foundry, '\*\*CCU price\*\*\s*\|\s*\$\s*([0-9.]+) USD per CCU')
    if (-not $ccu.Success) { $warnings.Add("The CCU price wasn't found in the Foundry section; the audit assumes `$0.01 per CCU.") }
    elseif ([double]::Parse($ccu.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) -ne 0.01) { $warnings.Add("The page gives `$$($ccu.Groups[1].Value) per CCU; the audit assumes `$0.01.") }
    $geo = [regex]::Match($foundry, 'Data Zone Standard deployment type[^.]*\.[^.]*?applies the same ([0-9]+(?:\.[0-9]+)?)x pricing multiplier')
    if (-not $geo.Success) { $warnings.Add("The Foundry section doesn't say which multiplier Data Zone Standard deployments get; the audit uses the data residency rule (x$mult).") }
    elseif ([double]::Parse($geo.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) -ne $mult) { $warnings.Add("The Foundry section gives Data Zone Standard x$($geo.Groups[1].Value), the data residency rule x$mult; the audit uses x$mult.") }

    # 5. Checks.
    $priced = @($rows | Where-Object { -not $_.Tier })
    if ($priced.Count -lt 5) { throw "Only $($priced.Count) models were read; the page isn't the pricing page the script knows." }
    $twice = @($rows | Group-Object { "$($_.Model)|$($_.Tier)" } | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($twice) { throw "Models listed twice: $($twice -join ', ')" }
    foreach ($x in $rows) {
        $name = "$($x.Model)$(if ($x.Tier) { " ($($x.Tier))" })"
        if ([math]::Abs($x.CacheWrite5mPerM - 1.25 * $x.InputPerM) -gt 1e-6 * $x.InputPerM -or [math]::Abs($x.CacheWrite1hPerM - 2.0 * $x.InputPerM) -gt 1e-6 * $x.InputPerM) {
            $warnings.Add("${name}: cache writes aren't 1.25x and 2x the input rate.")
        }
        if ($x.CacheReadPerM -ge $x.InputPerM) { $warnings.Add("${name}: cache hits cost as much as input, or more.") }
    }
    [pscustomobject]@{ Rows = $rows.ToArray(); Warnings = $warnings.ToArray(); DataZone = "Claude $from and later x$mult" }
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
$claudeRows = [System.Collections.Generic.List[object]]::new()
$claudeFailed = [System.Collections.Generic.List[string]]::new()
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

    # Claude's billed rows, on any resource in the subscription, also where no Foundry resource has billed usage:
    # older bills put Claude on Azure Marketplace resources.
    if (-not $SkipClaude) {
        try { $subClaude = @(Get-ClaudeBilledRows -Sub $sub -CopiedAt $copiedAt) }
        catch { Write-Warning $_.Exception.Message; $claudeFailed.Add($sub); $subClaude = @() }
        $usage = @($subClaude | Where-Object { $_.Meter -ne $CoverageMeter })
        if ($usage) {
            $ccu = ($usage | Where-Object { $_.UnitOfMeasure -match '(?i)ccu' } | Measure-Object -Property Quantity -Sum).Sum
            Write-Log ("Subscription {0}: {1} Claude billed rows, {2} with a usage type, {3:N4} CCU, on {4} resource(s)." -f $sub, $usage.Count,
                @($usage | Where-Object UsageType).Count, [double]$ccu, @($usage.ResourceId | Sort-Object -Unique).Count)
        }
        foreach ($row in $subClaude) { $claudeRows.Add($row) }
    }
}

if ($AllSubscriptions) {
    Write-Log ("Read {0} of {1} subscriptions; {2} had no Foundry usage in the window." -f ($SubscriptionList.Count - $skipped.Count), $SubscriptionList.Count, $noUsage)
    if ($skipped.Count) { Write-Warning ("Skipped {0} subscription(s) where the identity can't read cost (needs Cost Management Reader): {1}" -f $skipped.Count, ($skipped -join ', ')) }
}

if ($OutFile) {
    ConvertTo-Json -InputObject @($allRows) -Depth 5 | Set-Content -Path $OutFile -Encoding utf8
    Write-Log "Saved $($allRows.Count) rows to $OutFile."
}

# Token metrics and deployments of every Foundry resource the identity can read.
$metricRows = [System.Collections.Generic.List[object]]::new()
$deploymentRows = [System.Collections.Generic.List[object]]::new()
$metricsFailed = [System.Collections.Generic.List[string]]::new()
if ($MetricsDays -gt 0) {
    $lastDay  = [DateTime]::SpecifyKind([DateTime]::UtcNow.Date.AddDays(-1), 'Utc')
    $firstDay = $lastDay.AddDays(1 - $MetricsDays)
    # Azure Monitor keeps 93 days counted from now, so the oldest of 93 days is only partly kept.
    $firstWholeDay = [DateTime]::SpecifyKind([DateTime]::UtcNow.AddDays(-93).Date.AddDays(1), 'Utc')
    if ($firstDay -lt $firstWholeDay) { $firstDay = $firstWholeDay }
    $accounts = @(Get-FoundryAccounts)
    if (-not $accounts) { Write-Warning 'No Foundry resources found for the token metrics. The identity needs Monitoring Reader (or Reader) on the Foundry resources.' }
    foreach ($a in $accounts) {
        try {
            $runId = [guid]::NewGuid().ToString()
            $resourceRows = @(Get-TokenMetricRows -Account $a -FirstDay $firstDay -LastDay $lastDay -CopiedAt $copiedAt -RunId $runId)
            $deployments = @(Get-DeploymentRows -Account $a -CopiedAt $copiedAt -RunId $runId)
        }
        catch {
            Write-Warning "$($a.name): token metrics not copied. $($_.Exception.Message)"
            $metricsFailed.Add($a.name)
            continue
        }
        foreach ($r in $resourceRows) { $metricRows.Add($r) }
        foreach ($r in $deployments) { $deploymentRows.Add($r) }
    }
    $tokenRows = @($metricRows | Where-Object { $_.Metric -ne $CoverageMeter })
    Write-Log ("Token metrics: {0} rows for {1:yyyy-MM-dd} to {2:yyyy-MM-dd} (UTC) from {3} Foundry resource(s), {4} with tokens; {5} deployments." -f
        $tokenRows.Count, $firstDay, $lastDay, ($accounts.Count - $metricsFailed.Count), @($tokenRows.FoundryResourceId | Sort-Object -Unique).Count, $deploymentRows.Count)
    # Claude billed on a Foundry resource the identity can't read would have no tokens to compare. With -SubscriptionId *,
    # the identity's roles choose the resources, so that's a resource left out on purpose: warn. Otherwise fail.
    if (-not $ResourceFilter) {
        $visible = @($accounts | ForEach-Object { $_.id })
        $unread = @($claudeRows | Where-Object { $_.UsageType -and $_.ResourceId -match '/providers/microsoft\.cognitiveservices/accounts/' -and $_.ResourceId -notin $visible } |
            ForEach-Object { $_.ResourceId } | Sort-Object -Unique)
        if ($unread -and $AllSubscriptions) {
            Write-Warning ("Claude CCU is billed on {0} Foundry resource(s) the identity can't read: {1}. Their token metrics aren't copied, so the Claude (CCU) tab can't compare them. To audit them, deploy again with them selected, or give the identity Monitoring Reader on them." -f
                $unread.Count, (($unread | ForEach-Object { $_.Split('/')[-1] }) -join ', '))
        }
        else { foreach ($id in $unread) { $metricsFailed.Add("$($id.Split('/')[-1]) (Claude CCU billed, but the identity can't read the resource)") } }
    }
}

# Anthropic's list rates: read once per run and written as a whole set, or not at all. A failed read never stops the copy:
# the '(rates check)' row records it, and the audit keeps the last rates it read.
$rateRows = [System.Collections.Generic.List[object]]::new()
if (-not $SkipClaude -and -not $SkipRates) {
    $check = [ordered]@{
        TimeGenerated = $copiedAt; RunId = [guid]::NewGuid().ToString(); Model = '(rates check)'; DisplayName = ''; Tier = ''; InputPerM = $null
        CacheWrite5mPerM = $null; CacheWrite1hPerM = $null; CacheReadPerM = $null; OutputPerM = $null; DataZoneMultiplier = $null
        Source = $RatesUrl; PageSha256 = ''; Status = 'OK'; Note = ''
    }
    try {
        $page = Read-ClaudePricingPage -Url $RatesUrl
        $check.PageSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($page))).ToLowerInvariant()
        $parsed = ConvertFrom-ClaudePricingPage -Markdown $page
        foreach ($r in $parsed.Rows) {
            $row = [ordered]@{}; foreach ($k in $check.Keys) { $row[$k] = $check[$k] }
            foreach ($k in 'Model', 'DisplayName', 'Tier', 'InputPerM', 'CacheWrite5mPerM', 'CacheWrite1hPerM', 'CacheReadPerM', 'OutputPerM', 'DataZoneMultiplier') { $row[$k] = $r.$k }
            $rateRows.Add([pscustomobject]$row)
        }
        $check.Note = ("{0} rates read; Data Zone: {1}{2}" -f $parsed.Rows.Count, $parsed.DataZone, $(if ($parsed.Warnings) { '. Warnings: ' + ($parsed.Warnings -join ' ') } else { '' }))
        if ($check.Note.Length -gt 4000) { $check.Note = $check.Note.Substring(0, 4000) }
        Write-Log ("Anthropic's list rates: {0} rows read from {1}; Data Zone: {2}." -f $parsed.Rows.Count, $RatesUrl, $parsed.DataZone)
        foreach ($w in $parsed.Warnings) { Write-Warning "Anthropic's list rates: $w" }
    }
    catch {
        $rateRows.Clear()
        $check.Status = 'Failed'
        $check.Note = "$($_.Exception.Message)"; if ($check.Note.Length -gt 4000) { $check.Note = $check.Note.Substring(0, 4000) }
        Write-Warning "Anthropic's list rates weren't read: $($check.Note) The audit keeps using the last rates it read."
    }
    $rateRows.Add([pscustomobject]$check)
}

if ($DryRun) {
    Write-Log ("Dry run: wrote nothing. {0} billed rows, {1} Claude billed rows, {2} token-metric rows, {3} deployment rows and {4} rate rows would be sent." -f
        $allRows.Count, $claudeRows.Count, $metricRows.Count, $deploymentRows.Count, $rateRows.Count)
    foreach ($r in $rateRows | Where-Object { $_.Model -ne '(rates check)' }) {
        Write-Log ("  {0,-26} {1,-28} in {2,8} | 5m {3,8} | 1h {4,8} | hits {5,8} | out {6,8} | Data Zone x{7}" -f $r.Model, $r.Tier, $r.InputPerM, $r.CacheWrite5mPerM,
            $r.CacheWrite1hPerM, $r.CacheReadPerM, $r.OutputPerM, $(if ($null -eq $r.DataZoneMultiplier) { '?' } else { $r.DataZoneMultiplier }))
    }
    if ($metricsFailed.Count) { throw "Token metrics not read for: $($metricsFailed -join ', '). Check that the identity has Monitoring Reader on them." }
    if ($claudeFailed.Count) { throw "Claude billing not read for: $($claudeFailed -join ', '). Cost Management's totals didn't add up; see the warnings, and run the copy again later." }
    return
}

Send-Rows -Rows @($allRows)
Write-Log "Sent $($allRows.Count) rows to $StreamName. They appear in FoundryBilledUsage_CL within a few minutes."
if ($claudeRows.Count) {
    Send-Rows -Rows @($claudeRows) -Stream 'Custom-FoundryClaudeBilledUsage'
    Write-Log "Sent $($claudeRows.Count) rows to Custom-FoundryClaudeBilledUsage (FoundryClaudeBilledUsage_CL)."
}
if ($metricRows.Count) {
    Send-Rows -Rows @($metricRows) -Stream 'Custom-FoundryTokenMetrics'
    Write-Log "Sent $($metricRows.Count) rows to Custom-FoundryTokenMetrics (FoundryTokenMetrics_CL)."
}
if ($deploymentRows.Count) {
    Send-Rows -Rows @($deploymentRows) -Stream 'Custom-FoundryDeployments'
    Write-Log "Sent $($deploymentRows.Count) rows to Custom-FoundryDeployments (FoundryDeployments_CL)."
}
if ($rateRows.Count) {
    try {
        Send-Rows -Rows @($rateRows) -Stream 'Custom-FoundryClaudeRates'
        Write-Log "Sent $($rateRows.Count) rows to Custom-FoundryClaudeRates (FoundryClaudeRates_CL)."
    }
    catch { Write-Warning "Anthropic's list rates weren't written: $($_.Exception.Message)" }
}
if ($metricsFailed.Count) { throw "Token metrics not copied for: $($metricsFailed -join ', '). Check that the identity has Monitoring Reader on them." }
if ($claudeFailed.Count) { throw "Claude billing not copied for: $($claudeFailed -join ', '). Cost Management's totals didn't add up; see the warnings, and run the copy again later. The previous copy stays the latest." }
