<#
.SYNOPSIS
    Exports Microsoft Foundry token metrics from Azure Monitor to a CSV file, one row per UTC day,
    Foundry resource, deployment, model and metric, before Azure Monitor's 93-day retention drops them.

.DESCRIPTION
    Read-only. For each Foundry resource (kinds AIServices and OpenAI), the script asks the Azure Monitor
    Metrics REST API for five token metrics as daily totals (interval P1D, aggregation Total), split by
    ModelDeploymentName and ModelName:

      InputTokens             Input Tokens
      OutputTokens            Output Tokens
      cacheReadInputTokens    Prompt tokens read from cache                   (Anthropic deployments)
      ephemeral5mInputTokens  Prompt tokens written to cache (5 minute TTL)   (Anthropic deployments)
      ephemeral1hInputTokens  Prompt tokens written to cache (1 hour TTL)     (Anthropic deployments)

    It covers the last -Days whole UTC days, ending with yesterday (UTC), the last complete day. Azure
    Monitor keeps platform metrics for 93 days counted back from now, so the oldest of those days is only
    partly kept; the export starts at the oldest whole UTC day instead, which gives 92 days for -Days 93.
    It reads at most 30 days per request; one request covering more is cut short without an error.

    A day on which a deployment recorded no tokens for a metric has no row. At the end, the script
    prints each deployment's totals, the deployments with no tokens in the window, and the days on
    which a resource recorded no tokens at all.

    Run it locally with PowerShell 7.5 or later and the Azure CLI ('az login'). The identity needs
    Reader, or Monitoring Reader, on the Foundry resources.

.PARAMETER SubscriptionId
    Subscriptions to read every Foundry resource from: one ID, or several separated by commas.

.PARAMETER FoundryResourceId
    Foundry resources to read, as resource IDs separated by commas. Can be combined with
    -SubscriptionId.

.PARAMETER Days
    Number of whole UTC days to export, ending yesterday. 1 to 93. Default 93, the most Azure Monitor keeps.

.PARAMETER OutFile
    CSV file to write. Default: foundry-token-metrics-<first day>-<last day>.csv in the current folder.

.EXAMPLE
    ./billing-audit/Export-FoundryTokenMetrics.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000

    Exports every whole UTC day Azure Monitor still has for every Foundry resource in the subscription.

.EXAMPLE
    ./billing-audit/Export-FoundryTokenMetrics.ps1 -Days 7 -FoundryResourceId /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-foundry/providers/Microsoft.CognitiveServices/accounts/my-foundry

    Exports the last 7 days for one Foundry resource.
#>

[CmdletBinding()]
param(
    [string] $SubscriptionId,
    [string] $FoundryResourceId,
    [ValidateRange(1, 93)][int] $Days = 93,
    [string] $OutFile
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$Metrics = [ordered]@{
    InputTokens            = 'Input Tokens'
    OutputTokens           = 'Output Tokens'
    cacheReadInputTokens   = 'Prompt tokens read from cache'
    ephemeral5mInputTokens = 'Prompt tokens written to cache (5 minute TTL)'
    ephemeral1hInputTokens = 'Prompt tokens written to cache (1 hour TTL)'
}
$AccountsApiVersion = '2024-10-01'
$MetricsApiVersion  = '2023-10-01'
$RetentionDays      = 93
$ChunkDays          = 30
$Top                = 500
$MaxRetries         = 8
$script:Tokens      = @{}

function Split-List([string[]] $Values) {
    @($Values | ForEach-Object { $_ -split '[,;\s]+' } | Where-Object { $_ } | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ })
}

function Get-ArmToken([string] $Subscription) {
    # A subscription picks the Azure CLI account signed in to its tenant.
    $cached = $script:Tokens[$Subscription]
    if ($cached -and $cached.ExpiresUtc -gt [DateTime]::UtcNow.AddMinutes(5)) { return $cached.Token }
    $out = az account get-access-token --resource 'https://management.azure.com/' --subscription $Subscription --output json
    if ($LASTEXITCODE -ne 0) { throw "Could not get a token for subscription $Subscription. Run 'az login' for its tenant." }
    $t = ($out -join "`n") | ConvertFrom-Json
    $expires = if ($t.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on).UtcDateTime } else { [DateTime]::UtcNow.AddMinutes(30) }
    $script:Tokens[$Subscription] = @{ Token = $t.accessToken; ExpiresUtc = $expires }
    $t.accessToken
}

function Get-RetryDelaySeconds($Response) {
    $values = foreach ($h in $Response.Headers.GetEnumerator()) {
        if ($h.Key -match 'retry-after') { foreach ($v in $h.Value) { $v -as [int] } }
    }
    $max = ($values | Where-Object { $_ } | Measure-Object -Maximum).Maximum
    if ($max -gt 0) { [int]$max + 1 } else { 30 }
}

function Invoke-ArmGet {
    # One GET with retries on throttling (429) and server errors. Returns $null for 404 when -AllowNotFound.
    param([Parameter(Mandatory)][string] $Uri, [Parameter(Mandatory)][string] $Subscription, [switch] $AllowNotFound)
    if ($Uri -notmatch '^https://') { $Uri = "https://management.azure.com$Uri" }
    for ($attempt = 1; ; $attempt++) {
        $r = Invoke-WebRequest -Method Get -Uri $Uri -Headers @{ Authorization = "Bearer $(Get-ArmToken $Subscription)" } -SkipHttpErrorCheck
        if ($r.StatusCode -eq 200) { return ($r.Content | ConvertFrom-Json -Depth 50 -DateKind String) }
        if ($r.StatusCode -eq 404 -and $AllowNotFound) { return $null }
        if (($r.StatusCode -eq 429 -or $r.StatusCode -ge 500) -and $attempt -lt $MaxRetries) {
            $wait = Get-RetryDelaySeconds $r
            Write-Warning "HTTP $($r.StatusCode) from Azure Resource Manager; retrying in $wait s (attempt $attempt of $MaxRetries)."
            Start-Sleep -Seconds $wait
            continue
        }
        throw "GET $Uri failed with HTTP $($r.StatusCode): $($r.Content)"
    }
}

function Get-ArmList([string] $Uri, [string] $Subscription) {
    # Every item of a list, following nextLink pages.
    while ($Uri) {
        $page = Invoke-ArmGet -Uri $Uri -Subscription $Subscription
        $page.value
        $Uri = $page.nextLink
    }
}

function Get-SubscriptionFromId([string] $Id) {
    if ($Id -match '^/subscriptions/([^/]+)/') { $Matches[1] } else { throw "'$Id' isn't a resource ID." }
}

function Format-DayRanges([datetime[]] $Dates) {
    # 2026-09-01..2026-09-03, 2026-09-07
    $sorted = @($Dates | Sort-Object)
    $ranges = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $start = $sorted[$i]
        while ($i + 1 -lt $sorted.Count -and $sorted[$i + 1] -eq $sorted[$i].AddDays(1)) { $i++ }
        $ranges.Add($(if ($sorted[$i] -eq $start) { $start.ToString('yyyy-MM-dd') } else { '{0:yyyy-MM-dd}..{1:yyyy-MM-dd}' -f $start, $sorted[$i] }))
    }
    $ranges -join ', '
}

function Get-ResourceTokenRows($Account, [hashtable] $Deployments, [datetime] $FirstDay, [datetime] $LastDay) {
    # Daily token totals for one Foundry resource, read in chunks of at most $ChunkDays days.
    $sub = Get-SubscriptionFromId $Account.id
    $filter = [uri]::EscapeDataString("ModelDeploymentName eq '*' and ModelName eq '*'")
    for ($start = $FirstDay; $start -le $LastDay; $start = $start.AddDays($ChunkDays)) {
        $end = $start.AddDays($ChunkDays)
        if ($end -gt $LastDay.AddDays(1)) { $end = $LastDay.AddDays(1) }
        $timespan = '{0:yyyy-MM-ddTHH:mm:ssZ}/{1:yyyy-MM-ddTHH:mm:ssZ}' -f $start, $end
        $uri = "$($Account.id)/providers/Microsoft.Insights/metrics?api-version=$MetricsApiVersion&metricnamespace=Microsoft.CognitiveServices/accounts" +
            "&metricnames=$($Metrics.Keys -join ',')&interval=P1D&aggregation=Total&top=$Top&`$filter=$filter&timespan="
        $result = Invoke-ArmGet -Uri "$uri$timespan" -Subscription $sub
        if ($result.timespan -ne $timespan) {
            # Azure Monitor moves a start older than its retention to the retention edge, and the daily
            # buckets move with it. Ask again from the next UTC midnight so each bucket is one UTC day.
            $returnedStart = ([DateTimeOffset]::Parse(($result.timespan -split '/')[0], [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime
            $aligned = [DateTime]::SpecifyKind($returnedStart.Date.AddDays($(if ($returnedStart.TimeOfDay.Ticks) { 1 } else { 0 })), 'Utc')
            Write-Warning ("{0}: Azure Monitor no longer has all of {1:yyyy-MM-dd} to {2:yyyy-MM-dd}; reading from {3:yyyy-MM-dd}." -f $Account.name, $start, $aligned.AddDays(-1), $aligned)
            if ($aligned -ge $end) { continue }
            $timespan = '{0:yyyy-MM-ddTHH:mm:ssZ}/{1:yyyy-MM-ddTHH:mm:ssZ}' -f $aligned, $end
            $result = Invoke-ArmGet -Uri "$uri$timespan" -Subscription $sub
            if ($result.timespan -ne $timespan) { throw "Asked Azure Monitor for $timespan and got $($result.timespan); the days wouldn't be whole UTC days." }
        }

        foreach ($m in @($result.value)) {
            $metric = @($Metrics.Keys | Where-Object { $_ -eq $m.name.value })[0]
            if (-not $metric) { continue }
            # Keep what came back, but don't let an incomplete answer pass as a complete export.
            if ($m.errorCode -and $m.errorCode -ne 'Success') { Write-Warning "$($Account.name) $($metric): $($m.errorCode) $($m.errorMessage)"; $script:Incomplete.Add("$($Account.name) $metric $($timespan): $($m.errorCode)"); continue }
            if (@($m.timeseries).Count -ge $Top) { Write-Warning "$($Account.name) $($metric): $Top deployment and model pairs returned, the most one request allows. Some may be missing."; $script:Incomplete.Add("$($Account.name) $metric $($timespan): $Top series, the most one request returns") }
            foreach ($series in @($m.timeseries)) {
                $dims = @{}
                foreach ($mv in @($series.metadatavalues)) { $dims[$mv.name.value.ToLowerInvariant()] = $mv.value }
                $deployment = [string]$dims['modeldeploymentname']
                $d = $Deployments[$deployment.ToLowerInvariant()]
                foreach ($point in @($series.data)) {
                    if ($null -eq $point.total -or [double]$point.total -eq 0) { continue }
                    [pscustomobject][ordered]@{
                        Day            = ([DateTimeOffset]::Parse($point.timeStamp, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime.ToString('yyyy-MM-dd')
                        ResourceId     = $Account.id
                        Resource       = $Account.name
                        Deployment     = $deployment
                        Model          = [string]$dims['modelname']
                        DeploymentType = $(if ($d) { [string]$d.sku.name } else { '' })
                        Metric         = $metric
                        MetricName     = $Metrics[$metric]
                        Tokens         = [long][Math]::Round([double]$point.total)
                    }
                }
            }
        }
    }
}

# ------------------------------------------------------------------ main

if ($PSVersionTable.PSVersion -lt [version]'7.5') { throw 'Run this script with PowerShell 7.5 or later.' }
$subscriptions = @(Split-List $SubscriptionId)
$resourceIds   = @(Split-List $FoundryResourceId)
if (-not $subscriptions -and -not $resourceIds) { throw 'Set -SubscriptionId, -FoundryResourceId or both.' }

$lastDay  = [DateTime]::SpecifyKind([DateTime]::UtcNow.Date.AddDays(-1), 'Utc')
$firstDay = $lastDay.AddDays(1 - $Days)
# Azure Monitor keeps 93 days, counted from now, so the oldest of 93 days is always partly gone.
$retentionEdge = [DateTime]::UtcNow.AddDays(-$RetentionDays)
$firstWholeDay = [DateTime]::SpecifyKind($retentionEdge.Date.AddDays(1), 'Utc')
if ($firstDay -lt $firstWholeDay) {
    Write-Host ('Azure Monitor keeps {0} days, so {1:yyyy-MM-dd} is the oldest whole UTC day it still has. Starting there.' -f $RetentionDays, $firstWholeDay)
    $firstDay = $firstWholeDay
}
$dayCount = [int]($lastDay - $firstDay).TotalDays + 1
if (-not $OutFile) { $OutFile = Join-Path (Get-Location) ('foundry-token-metrics-{0:yyyyMMdd}-{1:yyyyMMdd}.csv' -f $firstDay, $lastDay) }
Write-Host ('Exporting {0} UTC days, {1:yyyy-MM-dd} to {2:yyyy-MM-dd}, of {3}.' -f $dayCount, $firstDay, $lastDay, ($Metrics.Keys -join ', '))

# Foundry resources: every AIServices and OpenAI account in the subscriptions, plus the listed resources.
$accounts = [ordered]@{}
foreach ($sub in $subscriptions) {
    foreach ($a in @(Get-ArmList "/subscriptions/$sub/providers/Microsoft.CognitiveServices/accounts?api-version=$AccountsApiVersion" $sub)) {
        if ($a.kind -in 'AIServices', 'OpenAI') { $accounts[$a.id.ToLowerInvariant()] = $a }
    }
}
foreach ($id in $resourceIds) {
    $a = Invoke-ArmGet -Uri "$($id.TrimEnd('/'))?api-version=$AccountsApiVersion" -Subscription (Get-SubscriptionFromId $id) -AllowNotFound
    if (-not $a) { Write-Warning "Not found, skipped: $id"; continue }
    if ($a.kind -notin 'AIServices', 'OpenAI') { Write-Warning "Not a Foundry resource (kind $($a.kind)), skipped: $id"; continue }
    $accounts[$a.id.ToLowerInvariant()] = $a
}
if (-not $accounts.Count) { throw 'No Foundry resources (kinds AIServices and OpenAI) found.' }
Write-Host "Found $($accounts.Count) Foundry resource(s)."

$rows = [System.Collections.Generic.List[object]]::new()
$summary = [System.Collections.Generic.List[object]]::new()
$noTokenDays = [ordered]@{}
$failed = [System.Collections.Generic.List[string]]::new()
$script:Incomplete = [System.Collections.Generic.List[string]]::new()

foreach ($a in $accounts.Values) {
    $deployments = @{}
    try {
        foreach ($d in @(Get-ArmList "$($a.id)/deployments?api-version=$AccountsApiVersion" (Get-SubscriptionFromId $a.id))) { $deployments[$d.name.ToLowerInvariant()] = $d }
        $resourceRows = @(Get-ResourceTokenRows -Account $a -Deployments $deployments -FirstDay $firstDay -LastDay $lastDay)
    }
    catch {
        Write-Warning "$($a.name): skipped. $($_.Exception.Message)"
        $failed.Add($a.name)
        continue
    }
    foreach ($r in $resourceRows) { $rows.Add($r) }

    # Per deployment: totals, days with tokens, and whether it still exists.
    $byDeployment = $resourceRows | Group-Object { $_.Deployment.ToLowerInvariant() }
    $seen = @{}
    foreach ($g in $byDeployment) {
        $seen[$g.Name] = $true
        $first = $g.Group[0]
        $tot = @{}
        foreach ($metric in $Metrics.Keys) { $tot[$metric] = [long](($g.Group | Where-Object Metric -eq $metric | Measure-Object -Property Tokens -Sum).Sum) }
        $summary.Add([pscustomobject][ordered]@{
            Resource = $a.name; Deployment = $first.Deployment; Model = (@($g.Group.Model | Sort-Object -Unique) -join ' | ')
            Type = $(if ($deployments[$g.Name]) { $first.DeploymentType } else { '(deleted)' })
            Days = @($g.Group.Day | Sort-Object -Unique).Count
            Input = $tot.InputTokens; Output = $tot.OutputTokens; CacheRead = $tot.cacheReadInputTokens
            CacheWrite5m = $tot.ephemeral5mInputTokens; CacheWrite1h = $tot.ephemeral1hInputTokens
        })
    }
    foreach ($name in $deployments.Keys) {
        if ($seen[$name]) { continue }
        $d = $deployments[$name]
        $summary.Add([pscustomobject][ordered]@{
            Resource = $a.name; Deployment = $d.name; Model = [string]$d.properties.model.name; Type = [string]$d.sku.name
            Days = 0; Input = 0L; Output = 0L; CacheRead = 0L; CacheWrite5m = 0L; CacheWrite1h = 0L
        })
    }

    $daysWithTokens = @{}
    foreach ($r in $resourceRows) { $daysWithTokens[$r.Day] = $true }
    $missing = for ($day = $firstDay; $day -le $lastDay; $day = $day.AddDays(1)) { if (-not $daysWithTokens[$day.ToString('yyyy-MM-dd')]) { $day } }
    $noTokenDays[$a.name] = @($missing)
    Write-Host ('{0}: {1} rows, {2} deployment(s) with tokens.' -f $a.name, $resourceRows.Count, $seen.Count)
}

$rows | Sort-Object Day, Resource, Deployment, Model, Metric | Export-Csv -Path $OutFile -Encoding utf8
Write-Host "`nWrote $($rows.Count) rows to $OutFile."

Write-Host "`nTokens per deployment, $($firstDay.ToString('yyyy-MM-dd')) to $($lastDay.ToString('yyyy-MM-dd')) (UTC):"
$summary | Sort-Object Resource, @{ e = { $_.Days -eq 0 } }, Deployment |
    Format-Table Resource, Deployment, Model, Type, Days,
        @{ n = 'Input'; e = { '{0:N0}' -f $_.Input }; a = 'right' }, @{ n = 'Output'; e = { '{0:N0}' -f $_.Output }; a = 'right' },
        @{ n = 'Cache read'; e = { '{0:N0}' -f $_.CacheRead }; a = 'right' }, @{ n = 'Cache write 5m'; e = { '{0:N0}' -f $_.CacheWrite5m }; a = 'right' },
        @{ n = 'Cache write 1h'; e = { '{0:N0}' -f $_.CacheWrite1h }; a = 'right' } -AutoSize | Out-String -Width 250 | Write-Host

$idle = @($summary | Where-Object Days -eq 0)
if ($idle) { Write-Host ("Deployments with no tokens in the window: {0}." -f (($idle | ForEach-Object { "$($_.Resource)/$($_.Deployment)" }) -join ', ')) }
foreach ($name in $noTokenDays.Keys) {
    $missing = $noTokenDays[$name]
    if ($missing.Count -eq $dayCount) { Write-Host "${name}: no tokens on any day." }
    elseif ($missing.Count) { Write-Host ("{0}: no tokens on {1} day(s): {2}." -f $name, $missing.Count, (Format-DayRanges $missing)) }
}
if ($script:Incomplete.Count) {
    Write-Warning ("Incomplete: {0}. The CSV has the rest; export these again, or with fewer days." -f ($script:Incomplete -join '; '))
}
if ($failed.Count) {
    Write-Warning ("Not exported: {0}. Check that you have Reader or Monitoring Reader on them." -f ($failed -join ', '))
}
if ($failed.Count -or $script:Incomplete.Count) { exit 1 }
