#Requires -Version 7.0
<#
.SYNOPSIS
    Live demo: what each model provider reports about usage, and what Azure Monitor and the
    request log make of it.

.DESCRIPTION
    Re-runs the checks behind README.md's provider findings against your own Foundry resource,
    one step at a time. Each step makes a few small calls or one query, prints what came back,
    and marks each README claim PASS or DIFFERS.

    Part 1, the response:
      1. Claude on the Chat Completions path.
      2. The Anthropic Messages API: anthropic-version header and max_tokens.
      3. Claude's usage block and response headers, next to an OpenAI call.
      4. Streaming: stream_options, and usage arriving twice.
      5. The three host names.
      6. Prompt caching: cache tokens and input_tokens.
      7. Claude through the Responses API.
      8. Mistral AI, DeepSeek and model-router, where the resource has them.
    Part 2, Azure Monitor:
      9. Tokens, requests and cache metrics for the Claude calls.
    Part 3, the request log (needs a diagnostic setting that sends RequestResponse logs):
     10. Wait for the calls to arrive.
     11. How many rows each Claude call writes.
     12. model-router rows.
     13. How KQL reads a model version.

    Each step waits for Enter unless -NoPause is set. A full run takes about 10 minutes, mostly
    waiting for Azure Monitor and the logs.

    The calls are small: about 25,000 Claude input tokens, most of them one cache write and one
    cache read, plus a few hundred tokens elsewhere. Responses API calls use store=false. The
    script creates no Azure resources and changes no settings.

.PARAMETER SubscriptionId
    Subscription that contains the Foundry resource.

.PARAMETER ResourceGroup
    Resource group of the Foundry resource.

.PARAMETER AccountName
    Name of the Foundry resource.

.PARAMETER WorkspaceId
    Workspace ID (a GUID) of the Log Analytics workspace that receives the resource's
    RequestResponse logs. Default: found from the resource's diagnostic settings.

.PARAMETER ClaudeDeployment
    Claude deployment to call. Default: the first Anthropic deployment, Haiku preferred.

.PARAMETER OpenAIDeployment
    OpenAI chat deployment used for comparison in step 3 and for step 13. Default: a small one,
    such as gpt-4.1-mini.

.PARAMETER MistralDeployment
    Mistral AI deployment for step 8. Default: the first one, if any.

.PARAMETER DeepSeekDeployment
    DeepSeek deployment for step 8. Default: the first one, if any.

.PARAMETER RouterDeployment
    model-router deployment for steps 8 and 12. Default: the first one, if any.

.PARAMETER WaitMinutes
    How long steps 9 and 10 wait for Azure Monitor and the logs. Default 15.

.PARAMETER RecordsFile
    JSON file for the calls and Part 1 results. Default: foundry-provider-demo.json in the temp
    folder. Overwritten on each run unless -SkipCalls is set.

.PARAMETER SkipCalls
    Make no calls. Read the calls from -RecordsFile and run Parts 2 and 3 for them.

.PARAMETER NoPause
    Run every step without waiting for Enter.

.EXAMPLE
    ./Invoke-ProviderMeteringDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry -AccountName my-foundry

    Runs the whole demo, pausing after each step.

.EXAMPLE
    ./Invoke-ProviderMeteringDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry -AccountName my-foundry -SkipCalls -NoPause

    Re-checks Azure Monitor and the request log for the calls made by the last run.

.NOTES
    Requires PowerShell 7 and the Azure CLI, signed in with 'az login'. The signed-in identity
    makes the calls. It needs Foundry User (or another data-plane role) and Reader on the
    Foundry resource, and Log Analytics Reader on the workspace.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $ResourceGroup,
    [Parameter(Mandatory)][string] $AccountName,
    [guid] $WorkspaceId,
    [string] $ClaudeDeployment,
    [string] $OpenAIDeployment,
    [string] $MistralDeployment,
    [string] $DeepSeekDeployment,
    [string] $RouterDeployment,
    [ValidateRange(1, 120)][int] $WaitMinutes = 15,
    [string] $RecordsFile = (Join-Path ([IO.Path]::GetTempPath()) 'foundry-provider-demo.json'),
    [switch] $SkipCalls,
    [switch] $NoPause
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$script:Tokens = @{}
$script:Calls  = [System.Collections.Generic.List[object]]::new()
$script:Checks = [System.Collections.Generic.List[object]]::new()

$Messages         = @(@{ role = 'user'; content = 'Reply with the single word OK.' })
$AnthropicVersion = @{ 'anthropic-version' = '2023-06-01' }
# Callers Foundry used for its own internal calls in two tenants (2026-10-24). Display labels only.
$KnownInternalCallers = @{ '8bf6f34b' = 'Microsoft-internal'; '77bf38ae' = 'Microsoft-internal (router)' }

$RowsQuery = @'
let ids = dynamic([__IDS__]);
let deployments = dynamic([__DEPLOYMENTS__]);
AzureDiagnostics
| where TimeGenerated between (datetime(__FROM__) .. datetime(__TO__))
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Resource =~ "__ACCOUNT__" and ResourceGroup =~ "__RG__"
| where Category in ("RequestResponse", "AzureOpenAIRequestUsage")
| extend p = parse_json(properties_s)
| where tostring(p.modelDeploymentName) in (deployments) or tolower(CorrelationId) in (ids)
| project TimeGenerated, Category, OperationName, Status = ResultSignature, CorrelationId = tolower(CorrelationId),
    Caller = tostring(p.callerObjectId), Deployment = tostring(p.modelDeploymentName), Model = tostring(p.modelName),
    Version = extract(@'"modelVersion"\s*:\s*"?([^",}]*)', 1, properties_s), ApiName = tostring(p.apiName),
    In = coalesce(tolong(p.promptTokens), tolong(p.promptTokens[0])),
    Out = coalesce(tolong(p.completionTokens), tolong(p.generatedTokens[0]))
| order by TimeGenerated asc
'@

$VersionQuery = @'
AzureDiagnostics
| where TimeGenerated between (datetime(__FROM__) .. datetime(__TO__))
| where Category == "RequestResponse" and tolower(CorrelationId) == "__ID__"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName))
| take 1
| project StoredText = extract(@'"modelVersion"\s*:\s*"?([^",}]*)', 1, properties_s),
    ViaParseJson = tostring(p.modelVersion), KqlType = gettype(p.modelVersion)
'@

# ------------------------------- HELPERS ------------------------------------

function Write-Part([string] $Title) {
    Write-Host ''
    Write-Host ('#' * 100) -ForegroundColor DarkGreen
    Write-Host "  $Title" -ForegroundColor Green
    Write-Host ('#' * 100) -ForegroundColor DarkGreen
}

function Write-Step {
    param([int] $Number, [string] $Title, [string[]] $Say)
    Write-Host ''
    Write-Host ('=' * 100) -ForegroundColor DarkCyan
    Write-Host ("Step {0} of 13: {1}" -f $Number, $Title) -ForegroundColor Cyan
    Write-Host ('=' * 100) -ForegroundColor DarkCyan
    foreach ($line in $Say) { Write-Host "  $line" -ForegroundColor Gray }
    Write-Host ''
}

function Wait-Presenter {
    if (-not $NoPause) { [void](Read-Host "`n  Press Enter to continue") }
}

function Show-Table {
    param([object[]] $Rows, [object[]] $Property)
    if (-not $Rows) { Write-Host '  (no rows)' -ForegroundColor DarkGray; return }
    $Rows | Format-Table -Property $Property -AutoSize -Wrap | Out-String -Width 220 |
        ForEach-Object { Write-Host $_.TrimEnd() }
}

function Add-Check {
    # One README claim and what this run saw. $Pass $null means the step couldn't run.
    param([int] $Step, [string] $Claim, [string] $Observed, [AllowNull()][object] $Pass)
    $result = if ($null -eq $Pass) { 'SKIPPED' } elseif ($Pass) { 'PASS' } else { 'DIFFERS' }
    $color = @{ PASS = 'Green'; DIFFERS = 'Yellow'; SKIPPED = 'DarkGray' }[$result]
    Write-Host ("  [{0}] {1}" -f $result, $Claim) -ForegroundColor $color
    if ($Observed) { Write-Host "            $Observed" -ForegroundColor DarkGray }
    $script:Checks.Add([pscustomobject]@{ Step = $Step; Result = $result; Claim = $Claim; Observed = $Observed })
}

function Invoke-AzJson {
    param([Parameter(Mandatory)][string[]] $Arguments)
    $out = az @Arguments --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: az $($Arguments -join ' ')" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json -Depth 50 }
}

function Get-EntraToken {
    # Pass --subscription so the token comes from that subscription's tenant, whatever the CLI default is.
    param([Parameter(Mandatory)][string] $Resource, [string] $Subscription = $SubscriptionId)
    $key = "$Subscription|$Resource"
    $cached = $script:Tokens[$key]
    if ($cached -and $cached.ExpiresUtc -gt [DateTime]::UtcNow.AddMinutes(5)) { return $cached.Token }
    $t = Invoke-AzJson @('account', 'get-access-token', '--subscription', $Subscription, '--resource', $Resource)
    if (-not $t.accessToken) { throw "Could not get a token for '$Resource'. Run 'az login'." }
    $expires = if ($t.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on).UtcDateTime } else { [DateTime]::UtcNow.AddMinutes(30) }
    $script:Tokens[$key] = @{ Token = $t.accessToken; ExpiresUtc = $expires }
    $t.accessToken
}

function Get-TokenObjectId {
    # The token's 'oid' claim: the object ID Foundry logs as callerObjectId.
    param([Parameter(Mandatory)][string] $Token)
    $payload = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight($payload.Length + (4 - $payload.Length % 4) % 4, '=')
    ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json).oid
}

function Invoke-Kql {
    # -Raw returns the response text, so PowerShell doesn't turn timestamps into dates.
    param([Parameter(Mandatory)][string] $Query, [switch] $Raw)
    $headers = @{ Authorization = "Bearer $(Get-EntraToken 'https://api.loganalytics.io' $script:WorkspaceSubscription)" }
    $body = @{ query = $Query } | ConvertTo-Json -Compress
    $uri = "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query"
    try {
        if ($Raw) { return (Invoke-WebRequest -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 300).Content }
        $r = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 300
    }
    catch {
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        throw "Log Analytics query failed: $detail"
    }
    $t = $r.tables[0]
    foreach ($row in $t.rows) {
        $o = [ordered]@{}
        for ($i = 0; $i -lt $t.columns.Count; $i++) { $o[$t.columns[$i].name] = $row[$i] }
        [pscustomobject]$o
    }
}

function Get-MetricRows {
    # One Azure Monitor metrics request over a 1-minute grain, summed per time series.
    param([string] $Names, [string] $Filter, [datetime] $From, [datetime] $To)
    $span = '{0}/{1}' -f (Format-Utc $From), (Format-Utc $To)
    $uri = "https://management.azure.com$($script:Account.id)/providers/microsoft.insights/metrics?api-version=2024-02-01" +
        "&metricnames=$Names&timespan=$span&interval=PT1M&aggregation=Total&top=100&`$filter=$([uri]::EscapeDataString($Filter))"
    $r = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://management.azure.com')" }
    foreach ($m in $r.value) {
        foreach ($ts in $m.timeseries) {
            $dims = @{}
            foreach ($d in $ts.metadatavalues) { $dims[$d.name.value.ToLowerInvariant()] = $d.value }
            $sum = 0.0
            foreach ($pt in $ts.data) { if ($null -ne $pt.total) { $sum += [double]$pt.total } }
            [pscustomobject]@{ Metric = $m.name.value; Dims = $dims; Total = [long]$sum }
        }
    }
}

function Get-MetricTotal($Rows, [string] $Metric) {
    [long](($Rows | Where-Object Metric -eq $Metric | Measure-Object -Property Total -Sum).Sum)
}

function Format-Utc([datetime] $Value) {
    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-UtcDate($Value) {
    # ConvertFrom-Json turns ISO 8601 timestamps into DateTime; accept either.
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
}

function Get-FloorMinute([datetime] $Value) { $Value.AddTicks(-($Value.Ticks % [TimeSpan]::TicksPerMinute)) }

function Get-Sum([object[]] $Items, [string] $Property) {
    $s = [long]0
    foreach ($i in $Items) { if ($null -ne $i.$Property -and "$($i.$Property)" -ne '') { $s += [long]$i.$Property } }
    $s
}

function Get-CallerLabel([string] $Caller) {
    if (-not $Caller) { return '(none)' }
    if ($Caller -eq $script:Me) { return 'you' }
    $known = $KnownInternalCallers[$Caller.Substring(0, [Math]::Min(8, $Caller.Length))]
    if ($known) { "$known $($Caller.Substring(0, 8))" } else { "other $($Caller.Substring(0, [Math]::Min(8, $Caller.Length)))" }
}

function Read-Sse([string] $Text) {
    foreach ($line in ($Text -split "`n")) {
        $l = $line.Trim()
        if ($l.StartsWith('data:')) {
            $d = $l.Substring(5).Trim()
            if ($d -and $d -ne '[DONE]') { try { $d | ConvertFrom-Json -Depth 30 } catch { } }
        }
    }
}

function Select-Deployment {
    param([string] $Name, [scriptblock] $Filter, [string[]] $Prefer)
    if ($Name) {
        if (-not ($script:Deployments | Where-Object name -eq $Name)) { throw "Deployment '$Name' doesn't exist on $AccountName." }
        return $Name
    }
    $candidates = @($script:Deployments | Where-Object $Filter | Where-Object { $_.properties.provisioningState -eq 'Succeeded' } | Sort-Object name)
    foreach ($p in $Prefer) {
        $hit = $candidates | Where-Object { $_.properties.model.name -match $p } | Select-Object -First 1
        if ($hit) { return $hit.name }
    }
    ($candidates | Select-Object -First 1).name
}

function Invoke-Call {
    # One POST with the signed-in identity's token. Returns what a gateway would keep.
    param(
        [Parameter(Mandatory)][int] $Step,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][ValidateSet('messages', 'responses', 'chat')][string] $Api,
        [Parameter(Mandatory)][string] $Deployment,
        [Parameter(Mandatory)][string] $Url,
        [Parameter(Mandatory)][hashtable] $Body,
        [hashtable] $Headers = @{},
        [switch] $Stream
    )
    $h = @{ Authorization = "Bearer $(Get-EntraToken 'https://cognitiveservices.azure.com')" }
    foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $utc = [DateTime]::UtcNow
        $status = 0; $text = ''; $hdr = @{}
        try {
            $resp = Invoke-WebRequest -Method Post -Uri $Url -Headers $h -ContentType 'application/json' -SkipHttpErrorCheck -TimeoutSec 180 `
                -Body ([Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 20 -Compress)))
            $status = [int]$resp.StatusCode
            $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
            # HTTP/2 sends header names in lower case; compare case-insensitively.
            foreach ($k in $resp.Headers.Keys) { $hdr[$k.ToLowerInvariant()] = @($resp.Headers[$k])[0] }
        }
        catch { $text = $_.Exception.Message }
        if ($status -ne 429 -or $attempt -eq 2) { break }
        $wait = if ($hdr['retry-after'] -as [int]) { [Math]::Min(60, [Math]::Max(1, [int]$hdr['retry-after'])) } else { 10 }
        Write-Host "  HTTP 429 on '$Name' (rate limit). Retrying once in $wait s." -ForegroundColor DarkYellow
        Start-Sleep -Seconds $wait
    }

    $json = $null; $events = @()
    if ($Stream -and $status -eq 200) { $events = @(Read-Sse $text) }
    else { try { $json = $text | ConvertFrom-Json -Depth 30 } catch { } }

    $rec = [pscustomobject][ordered]@{
        Step = $Step; Name = $Name; Api = $Api; Deployment = $Deployment; Host = ([uri]$Url).Host; Stream = $Stream.IsPresent
        Utc = $utc.ToString('o'); Status = $status; ApimRequestId = $hdr['apim-request-id']
        In = $null; Out = $null; StartOut = $null; CacheRead = $null; CacheWrite = $null; HasTotalTokens = $null
        ServiceTier = $null; Served = $null; Error = $null
        Headers = $hdr; Json = $json; Events = $events
    }
    if ($status -eq 200) {
        switch ($Api) {
            'messages' {
                if ($Stream) {
                    $start = (@($events | Where-Object type -eq 'message_start') | Select-Object -First 1).message
                    $delta = @($events | Where-Object type -eq 'message_delta') | Select-Object -Last 1
                    $rec.In = $delta.usage.input_tokens ?? $start.usage.input_tokens
                    $rec.StartOut = $start.usage.output_tokens
                    $rec.Out = $delta.usage.output_tokens
                    $rec.CacheRead = $start.usage.cache_read_input_tokens
                    $rec.CacheWrite = $start.usage.cache_creation_input_tokens
                    $rec.Served = $start.model
                }
                else {
                    $rec.In = $json.usage.input_tokens; $rec.Out = $json.usage.output_tokens
                    $rec.CacheRead = $json.usage.cache_read_input_tokens; $rec.CacheWrite = $json.usage.cache_creation_input_tokens
                    $rec.HasTotalTokens = $json.usage.PSObject.Properties.Name -contains 'total_tokens'
                    $rec.Served = $json.model
                }
            }
            'responses' { $rec.In = $json.usage.input_tokens; $rec.Out = $json.usage.output_tokens; $rec.Served = $json.model }
            'chat' {
                $u = if ($Stream) { (@($events | Where-Object { $_.usage }) | Select-Object -Last 1).usage } else { $json.usage }
                $rec.Served = if ($Stream) { (@($events | Where-Object { $_.model }) | Select-Object -First 1).model } else { $json.model }
                $rec.In = $u.prompt_tokens; $rec.Out = $u.completion_tokens; $rec.CacheRead = $u.prompt_tokens_details.cached_tokens
                $rec.HasTotalTokens = $null -ne $u.total_tokens
            }
        }
        # Searched in the raw text so an absent field shows as absent, wherever a provider puts it.
        $tier = [regex]::Match($text, '"service_tier"\s*:\s*"?([^",}\s]+)')
        if ($tier.Success -and $tier.Groups[1].Value -ne 'null') { $rec.ServiceTier = $tier.Groups[1].Value }
    }
    else {
        $code = $json.error.code ?? $json.error.type
        $msg = if ($json.error.message) { "${code}: $($json.error.message)" } else { $text }
        $msg = $msg -replace '\s+', ' '
        $rec.Error = $msg.Substring(0, [Math]::Min(110, $msg.Length))
    }
    $script:Calls.Add($rec)
    $rec
}

function Show-Calls {
    param([object[]] $Calls, [string[]] $Extra = @())
    $cols = @(@{ n = 'Call'; e = { $_.Name } }, 'Status', @{ n = 'apim-request-id'; e = { $_.ApimRequestId } }, 'In', 'Out') +
        $Extra + @(@{ n = 'Error'; e = { $_.Error } })
    Show-Table @($Calls | Where-Object { $_ }) $cols
}

# ------------------------------- SETUP --------------------------------------

if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw "The Azure CLI (az) isn't installed or isn't on PATH." }

$script:Account = Invoke-AzJson @('cognitiveservices', 'account', 'show', '--subscription', $SubscriptionId,
    '--resource-group', $ResourceGroup, '--name', $AccountName)
$subdomain = $script:Account.properties.customSubDomainName
if (-not $subdomain) { throw "$AccountName has no custom subdomain, so it can't accept Entra ID tokens." }
$Base = "https://$subdomain.services.ai.azure.com"

if ($SkipCalls) {
    if (-not (Test-Path -LiteralPath $RecordsFile)) { throw "No records file at $RecordsFile. Run once without -SkipCalls first." }
    $saved = Get-Content -LiteralPath $RecordsFile -Raw | ConvertFrom-Json -Depth 20
    if ($saved.Account -ne $AccountName) { throw "$RecordsFile holds calls to $($saved.Account), not $AccountName." }
    foreach ($c in $saved.Calls) { $script:Calls.Add($c) }
    foreach ($c in $saved.Checks) { $script:Checks.Add($c) }
    $script:Me = $saved.Caller
    $Claude = $saved.Deployments.Claude; $OpenAI = $saved.Deployments.OpenAI; $Mistral = $saved.Deployments.Mistral
    $DeepSeek = $saved.Deployments.DeepSeek; $Router = $saved.Deployments.Router
}
else {
    $script:Deployments = @(Invoke-AzJson @('cognitiveservices', 'account', 'deployment', 'list', '--subscription', $SubscriptionId,
        '--resource-group', $ResourceGroup, '--name', $AccountName))
    $isChat = { "$($_.properties.capabilities.chatCompletion)" -eq 'true' }
    $Claude = Select-Deployment $ClaudeDeployment { "$($_.properties.model.format)" -eq 'Anthropic' } 'haiku', 'sonnet'
    if (-not $Claude) { throw "No Anthropic (Claude) deployment on $AccountName. Deploy one, or pass -ClaudeDeployment." }
    $OpenAI = Select-Deployment $OpenAIDeployment { "$($_.properties.model.format)" -eq 'OpenAI' -and (& $isChat) -and $_.properties.model.name -ne 'model-router' } `
        '^gpt-4\.1-mini$', '^gpt-4\.1-nano$', '^gpt-4o-mini$', 'mini', 'nano'
    $Mistral = Select-Deployment $MistralDeployment { "$($_.properties.model.format)" -eq 'Mistral AI' -and (& $isChat) }
    $DeepSeek = Select-Deployment $DeepSeekDeployment { "$($_.properties.model.format)" -eq 'DeepSeek' -and (& $isChat) }
    $Router = Select-Deployment $RouterDeployment { $_.properties.model.name -eq 'model-router' }
    $script:Me = Get-TokenObjectId (Get-EntraToken 'https://cognitiveservices.azure.com')
}

# The workspace that receives RequestResponse logs, from the resource's diagnostic settings.
$script:WorkspaceSubscription = $SubscriptionId
$script:HasLogs = $true
if (-not $WorkspaceId) {
    try {
        $raw = Invoke-AzJson @('monitor', 'diagnostic-settings', 'list', '--subscription', $SubscriptionId, '--resource', $script:Account.id)
        # Older Azure CLI versions wrap the list in "value".
        $settings = @($raw | ForEach-Object { if ($_.PSObject.Properties['value'] -and -not $_.PSObject.Properties['logs']) { $_.value } else { $_ } })
        $sending = @($settings | Where-Object {
                $_.workspaceId -and @($_.logs | Where-Object { $_.enabled -and ($_.category -eq 'RequestResponse' -or $_.categoryGroup -in 'allLogs', 'audit') }).Count })
        if (-not $sending) { throw 'No diagnostic setting sends RequestResponse logs to a Log Analytics workspace.' }
        $wsId = $sending[0].workspaceId
        $script:WorkspaceSubscription = ($wsId -split '/')[2]
        $ws = Invoke-RestMethod -Uri "https://management.azure.com$($wsId)?api-version=2022-10-01" `
            -Headers @{ Authorization = "Bearer $(Get-EntraToken 'https://management.azure.com' $script:WorkspaceSubscription)" }
        $WorkspaceId = [guid]$ws.properties.customerId
        $workspaceName = "$(($wsId -split '/')[-1]) (setting '$($sending[0].name)')"
    }
    catch {
        $script:HasLogs = $false
        Write-Warning "Part 3 will be skipped: $($_.Exception.Message) Pass -WorkspaceId, or see Step 3 of docs/request-level-metering.md."
    }
}
else { $workspaceName = '(from -WorkspaceId)' }

Write-Host ''
Write-Host 'How each provider reports usage, and what Azure Monitor and the request log make of it' -ForegroundColor Green
Write-Host "  Foundry resource : $AccountName ($($script:Account.location))"
Write-Host "  Endpoint         : $Base"
Write-Host "  Claude           : $Claude"
Write-Host "  OpenAI           : $(if ($OpenAI) { $OpenAI } else { '(none: step 3 comparison and step 13 skipped)' })"
Write-Host "  Mistral AI       : $(if ($Mistral) { $Mistral } else { '(none: skipped in step 8)' })"
Write-Host "  DeepSeek         : $(if ($DeepSeek) { $DeepSeek } else { '(none: skipped in step 8)' })"
Write-Host "  model-router     : $(if ($Router) { $Router } else { '(none: steps 8 and 12 skip it)' })"
Write-Host "  Workspace        : $(if ($script:HasLogs) { "$WorkspaceId $workspaceName" } else { '(none: Part 3 skipped)' })"
Write-Host "  Your identity    : $script:Me (Foundry logs it as callerObjectId)"
if (-not $SkipCalls) {
    Write-Host '  Cost             : about 25,000 Claude input tokens (mostly one cache write and one cache read),' -ForegroundColor DarkGray
    Write-Host '                     plus a few hundred tokens on the other deployments.' -ForegroundColor DarkGray
}
Wait-Presenter

# ------------------------------- PART 1: THE RESPONSE -----------------------

if ($SkipCalls) {
    Write-Part "Part 1: the response (from $RecordsFile; no new calls)"
    Show-Table @($script:Calls) @('Step', @{ n = 'Call'; e = { $_.Name } }, 'Deployment', 'Status', @{ n = 'apim-request-id'; e = { $_.ApimRequestId } },
        'In', 'Out', 'CacheRead', 'CacheWrite', 'Error')
    Show-Table @($script:Checks) @('Step', 'Result', 'Claim')
    Wait-Presenter
}
else {
    Write-Part 'Part 1: what the response tells you'

    Write-Step 1 'Claude is not served on the Chat Completions path' @(
        'A gateway that sends every model to /openai/v1/chat/completions fails on Claude.',
        'README: the call fails outright with 404 api_not_supported, so it under-reports nothing.')
    $r = Invoke-Call -Step 1 -Name 'claude on chat path' -Api chat -Deployment $Claude -Url "$Base/openai/v1/chat/completions" `
        -Body @{ model = $Claude; messages = $Messages; max_completion_tokens = 16 }
    Show-Calls $r
    Add-Check 1 'Claude on /openai/v1/chat/completions fails with 404 api_not_supported' "HTTP $($r.Status) $($r.Error)" `
        ($r.Status -eq 404 -and "$($r.Error)" -match 'api_not_supported')
    Wait-Presenter

    Write-Step 2 'The Anthropic Messages API has its own rules' @(
        'Claude is called on /anthropic/v1/messages. It needs an anthropic-version header, and it takes',
        'max_tokens, not the max_completion_tokens that OpenAI reasoning models require.')
    $r1 = Invoke-Call -Step 2 -Name 'no anthropic-version' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages }
    $r2 = Invoke-Call -Step 2 -Name 'max_completion_tokens' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" `
        -Body @{ model = $Claude; max_completion_tokens = 16; messages = $Messages } -Headers $AnthropicVersion
    Show-Calls $r1, $r2
    Add-Check 2 'Without anthropic-version, the call fails with HTTP 400' "HTTP $($r1.Status) $($r1.Error)" `
        ($r1.Status -eq 400 -and "$($r1.Error)" -match 'anthropic-version')
    Add-Check 2 'max_completion_tokens alone fails with HTTP 400: max_tokens is required' "HTTP $($r2.Status) $($r2.Error)" `
        ($r2.Status -eq 400 -and "$($r2.Error)" -match 'max_tokens')
    Wait-Presenter

    Write-Step 3 "Claude's usage block and headers, next to an OpenAI call" @(
        'Claude reports input_tokens and output_tokens, with cache reads and writes in their own fields,',
        'and no total_tokens. Both calls send an x-ms-client-request-id header; watch which one echoes it.',
        'Every response carries apim-request-id, the join key to the request log.')
    $claudeClientId = [guid]::NewGuid().ToString()
    $m = Invoke-Call -Step 3 -Name 'claude messages' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages } -Headers ($AnthropicVersion + @{ 'x-ms-client-request-id' = $claudeClientId })
    $o = $null
    if ($OpenAI) {
        $openAIClientId = [guid]::NewGuid().ToString()
        $o = Invoke-Call -Step 3 -Name 'openai chat' -Api chat -Deployment $OpenAI -Url "$Base/openai/v1/chat/completions" `
            -Body @{ model = $OpenAI; messages = $Messages; max_completion_tokens = 16 } -Headers @{ 'x-ms-client-request-id' = $openAIClientId }
    }
    Show-Calls $m, $o
    Write-Host "  Claude usage : $($m.Json.usage | ConvertTo-Json -Compress -Depth 5)"
    if ($o) { Write-Host "  OpenAI usage : $($o.Json.usage | ConvertTo-Json -Compress -Depth 5)" }
    $echoClaude = $m.Headers['x-ms-client-request-id'] -eq $claudeClientId
    $echoOpenAI = if ($o) { $o.Headers['x-ms-client-request-id'] -eq $openAIClientId } else { $null }
    Show-Table @(
        [pscustomobject]@{ Call = 'claude messages'; 'apim-request-id' = [bool]$m.ApimRequestId; 'x-ms-client-request-id echoed' = $echoClaude
            'request-id' = [bool]$m.Headers['request-id']; 'x-request-id' = [bool]$m.Headers['x-request-id'] }
        if ($o) {
            [pscustomobject]@{ Call = 'openai chat'; 'apim-request-id' = [bool]$o.ApimRequestId; 'x-ms-client-request-id echoed' = $echoOpenAI
                'request-id' = [bool]$o.Headers['request-id']; 'x-request-id' = [bool]$o.Headers['x-request-id'] }
        }) @('Call', 'apim-request-id', 'x-ms-client-request-id echoed', 'request-id', 'x-request-id')
    Add-Check 3 "Claude's usage block has no total_tokens" "usage fields: $(@($m.Json.usage.PSObject.Properties.Name) -join ', ')" `
        ($m.Status -eq 200 -and -not $m.HasTotalTokens)
    Add-Check 3 'Every response carries apim-request-id' "Claude: $([bool]$m.ApimRequestId)$(if ($o) { "; OpenAI: $([bool]$o.ApimRequestId)" })" `
        ([bool]$m.ApimRequestId -and (-not $o -or [bool]$o.ApimRequestId))
    Add-Check 3 'x-ms-client-request-id is echoed on the OpenAI path, not on the Anthropic path' "Anthropic echoed: $echoClaude; OpenAI echoed: $echoOpenAI" `
        $(if ($o) { (-not $echoClaude) -and $echoOpenAI } else { $null })
    Wait-Presenter

    Write-Step 4 'Streaming: no stream_options, and usage arrives twice' @(
        'OpenAI streams usage only when asked with stream_options.include_usage. Claude rejects that option',
        'and always streams usage: a partial count in message_start, the final one in message_delta.')
    $s1 = Invoke-Call -Step 4 -Name 'stream + stream_options' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" -Stream `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages; stream = $true; stream_options = @{ include_usage = $true } } -Headers $AnthropicVersion
    $s2 = Invoke-Call -Step 4 -Name 'stream' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" -Stream `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages; stream = $true } -Headers $AnthropicVersion
    Show-Calls $s1, $s2
    if ($s2.Status -eq 200) {
        Write-Host "  message_start usage : input $($s2.In), output $($s2.StartOut)"
        Write-Host "  message_delta usage : output $($s2.Out)"
    }
    Add-Check 4 'stream_options fails with HTTP 400 on Claude' "HTTP $($s1.Status) $($s1.Error)" `
        ($s1.Status -eq 400 -and "$($s1.Error)" -match 'stream_options')
    Add-Check 4 'Streamed usage arrives twice, and only the last count is final' "message_start output $($s2.StartOut), message_delta output $($s2.Out)" `
        ($s2.Status -eq 200 -and $null -ne $s2.StartOut -and $null -ne $s2.Out -and $s2.Out -ge $s2.StartOut)
    Wait-Presenter

    Write-Step 5 'All three host names serve the Anthropic path' @(
        "The same Messages call on the resource's other two host names. README: all three hosts route both",
        '/openai/v1/... and /anthropic/v1/...; use .services.ai.azure.com as the canonical one.')
    $h1 = Invoke-Call -Step 5 -Name "$subdomain.openai.azure.com" -Api messages -Deployment $Claude -Url "https://$subdomain.openai.azure.com/anthropic/v1/messages" `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages } -Headers $AnthropicVersion
    $h2 = Invoke-Call -Step 5 -Name "$subdomain.cognitiveservices.azure.com" -Api messages -Deployment $Claude -Url "https://$subdomain.cognitiveservices.azure.com/anthropic/v1/messages" `
        -Body @{ model = $Claude; max_tokens = 16; messages = $Messages } -Headers $AnthropicVersion
    Show-Calls $h1, $h2
    Add-Check 5 'The .openai.azure.com and .cognitiveservices.azure.com hosts serve /anthropic/v1/messages' "HTTP $($h1.Status), HTTP $($h2.Status)" `
        ($h1.Status -eq 200 -and $h2.Status -eq 200)
    Wait-Presenter

    Write-Step 6 'Prompt caching: cache tokens sit outside input_tokens' @(
        'The same ~9,000-token system prompt, marked for caching, is sent twice: the first call writes it to',
        "the cache and the second reads it. On the OpenAI path the input count includes cached tokens; on",
        "Claude it doesn't, so a bill built from input_tokens alone misses the cache.")
    $nonce = [guid]::NewGuid().ToString('N')
    $system = "Demo run $nonce.`n" + ((1..450 | ForEach-Object { "Reference line ${_}: amber cobalt meadow harbor lantern quartz violet willow." }) -join "`n")
    $cacheBody = @{ model = $Claude; max_tokens = 16; messages = $Messages; system = @(@{ type = 'text'; text = $system; cache_control = @{ type = 'ephemeral' } }) }
    $c1 = Invoke-Call -Step 6 -Name 'cache write' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" -Body $cacheBody -Headers $AnthropicVersion
    $c2 = Invoke-Call -Step 6 -Name 'cache read' -Api messages -Deployment $Claude -Url "$Base/anthropic/v1/messages" -Body $cacheBody -Headers $AnthropicVersion
    Show-Calls $c1, $c2 -Extra 'CacheWrite', 'CacheRead'
    Add-Check 6 'A cache write and a cache read both leave input_tokens small and unchanged' `
        "input_tokens $($c1.In) then $($c2.In); cache write $($c1.CacheWrite), then cache read $($c2.CacheRead)" `
        ($c1.Status -eq 200 -and $c2.Status -eq 200 -and $c1.CacheWrite -ge 1000 -and $c2.CacheRead -ge 1000 -and $c1.In -eq $c2.In -and $c1.In -lt 100)
    Wait-Presenter

    Write-Step 7 'Claude through the Responses API' @(
        'Three calls of different sizes, about 1,000 to 1,500 input tokens each, to /openai/v1/responses with',
        "store=false so nothing is kept. Note each call's input tokens: steps 9 and 11 look for them in Azure",
        'Monitor and the request log.')
    $resp = foreach ($i in 1..3) {
        $prompt = ((1..(40 + 10 * $i) | ForEach-Object { "Note ${_}: the quick brown fox jumps over the lazy dog near the river bank." }) -join "`n") +
            "`n`nReply with the single word OK."
        Invoke-Call -Step 7 -Name "responses $i" -Api responses -Deployment $Claude -Url "$Base/openai/v1/responses" `
            -Body @{ model = $Claude; input = $prompt; max_output_tokens = 2048; store = $false }
    }
    Show-Calls $resp
    $okCount = @($resp | Where-Object Status -eq 200).Count
    Add-Check 7 'The Responses API serves Claude' "$okCount of 3 calls returned 200" ($okCount -eq 3)
    Wait-Presenter

    Write-Step 8 'Other publishers on the same resource' @(
        'Mistral AI rejects the max_completion_tokens parameter the OpenAI path otherwise accepts. DeepSeek',
        "doesn't return service_tier. model-router answers with the model it picked; step 12 looks for its rows.")
    if ($Mistral) {
        $x1 = Invoke-Call -Step 8 -Name 'mistral max_completion_tokens' -Api chat -Deployment $Mistral -Url "$Base/openai/v1/chat/completions" `
            -Body @{ model = $Mistral; messages = $Messages; max_completion_tokens = 16 }
        $x2 = Invoke-Call -Step 8 -Name 'mistral max_tokens' -Api chat -Deployment $Mistral -Url "$Base/openai/v1/chat/completions" `
            -Body @{ model = $Mistral; messages = $Messages; max_tokens = 16 }
        Show-Calls $x1, $x2
        Add-Check 8 'Mistral rejects max_completion_tokens with HTTP 422 extra_forbidden' "HTTP $($x1.Status) $($x1.Error)" `
            ($x1.Status -eq 422 -and "$($x1.Error)" -match 'extra_forbidden')
        Add-Check 8 'Mistral accepts max_tokens' "HTTP $($x2.Status) $($x2.Error)" ($x2.Status -eq 200)
        Write-Host '            Get-FoundryUsageTelemetry.ps1 retries that 422 once with max_tokens.' -ForegroundColor DarkGray
    }
    else { Add-Check 8 'Mistral rejects max_completion_tokens with HTTP 422 extra_forbidden' 'No Mistral AI deployment on this resource.' $null }
    if ($DeepSeek) {
        $d1 = Invoke-Call -Step 8 -Name 'deepseek' -Api chat -Deployment $DeepSeek -Url "$Base/openai/v1/chat/completions" `
            -Body @{ model = $DeepSeek; messages = $Messages; max_completion_tokens = 16 }
        $d2 = Invoke-Call -Step 8 -Name 'deepseek stream' -Api chat -Deployment $DeepSeek -Url "$Base/openai/v1/chat/completions" -Stream `
            -Body @{ model = $DeepSeek; messages = $Messages; max_completion_tokens = 16; stream = $true; stream_options = @{ include_usage = $true } }
        Show-Calls $d1, $d2 -Extra 'ServiceTier'
        Add-Check 8 "DeepSeek's response carries no service_tier" "non-streamed: $($d1.ServiceTier ?? 'absent'); streamed: $($d2.ServiceTier ?? 'absent')" `
            ($d1.Status -eq 200 -and $d2.Status -eq 200 -and -not $d1.ServiceTier -and -not $d2.ServiceTier)
    }
    else { Add-Check 8 "DeepSeek's response carries no service_tier" 'No DeepSeek deployment on this resource.' $null }
    if ($Router) {
        $rt = Invoke-Call -Step 8 -Name 'model-router' -Api chat -Deployment $Router -Url "$Base/openai/v1/chat/completions" `
            -Body @{ model = $Router; messages = $Messages; max_completion_tokens = 64 }
        Show-Calls $rt -Extra 'Served'
        if ($rt.Status -eq 200) { Write-Host "  model-router picked $($rt.Served). Step 12 looks for this call in the request log." }
    }
    Wait-Presenter

    $save = [ordered]@{
        SavedUtc    = [DateTime]::UtcNow.ToString('o')
        Account     = $AccountName
        Caller      = $script:Me
        Deployments = [ordered]@{ Claude = $Claude; OpenAI = $OpenAI; Mistral = $Mistral; DeepSeek = $DeepSeek; Router = $Router }
        Calls       = @($script:Calls | Select-Object -Property * -ExcludeProperty Headers, Json, Events)
        Checks      = @($script:Checks)
    }
    $save | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $RecordsFile -Encoding utf8
    Write-Host "  $($script:Calls.Count) calls saved to $RecordsFile" -ForegroundColor DarkGray
}

# Expected figures for the Claude calls, from the responses.
$calls      = @($script:Calls)
$claudeAll  = @($calls | Where-Object Deployment -eq $Claude)
$msgOk      = @($claudeAll | Where-Object { $_.Api -eq 'messages' -and $_.Status -eq 200 })
$respOk     = @($claudeAll | Where-Object { $_.Api -eq 'responses' -and $_.Status -eq 200 })
$msgIn      = Get-Sum $msgOk 'In';  $msgOut  = Get-Sum $msgOk 'Out'
$respIn     = Get-Sum $respOk 'In'; $respOut = Get-Sum $respOk 'Out'
$cacheWrite = Get-Sum $msgOk 'CacheWrite'; $cacheRead = Get-Sum $msgOk 'CacheRead'
$claudeTimes = @($claudeAll | ForEach-Object { ConvertTo-UtcDate $_.Utc } | Sort-Object)
$allTimes    = @($calls | ForEach-Object { ConvertTo-UtcDate $_.Utc } | Sort-Object)
if (-not $claudeTimes) { throw 'No Claude calls to check.' }

# ------------------------------- PART 2: AZURE MONITOR ----------------------

Write-Part 'Part 2: what Azure Monitor counts'

Write-Step 9 'Azure Monitor tokens, requests and cache metrics for the Claude calls' @(
    'Azure Monitor publishes token metrics about a minute after a call. Three possibilities for the',
    'Responses API calls: Monitor misses their tokens, counts each call once, or counts each one twice.',
    'Compare the measured InputTokens with each.')
$from = (Get-FloorMinute $claudeTimes[0]).AddMinutes(-2)
$to   = (Get-FloorMinute $claudeTimes[-1]).AddMinutes(4)
$ready = $claudeTimes[-1].AddMinutes(2)
if ([DateTime]::UtcNow -lt $ready) {
    Write-Host ("  {0:HH:mm:ss} UTC  waiting until {1:HH:mm:ss} for Monitor to publish the last call" -f [DateTime]::UtcNow, $ready)
    Start-Sleep -Seconds ([Math]::Ceiling(($ready - [DateTime]::UtcNow).TotalSeconds))
}
$deadline = [DateTime]::UtcNow.AddMinutes($WaitMinutes)
$filter = "ModelDeploymentName eq '$Claude'"
$previous = $null; $same = 0
while ($true) {
    $end = if ($to -gt [DateTime]::UtcNow) { [DateTime]::UtcNow } else { $to }
    $totals = @(Get-MetricRows 'InputTokens,OutputTokens,ModelRequests' $filter $from $end)
    $mIn = Get-MetricTotal $totals 'InputTokens'; $mOut = Get-MetricTotal $totals 'OutputTokens'; $mReq = Get-MetricTotal $totals 'ModelRequests'
    Write-Host ("  {0:HH:mm:ss} UTC  InputTokens {1:N0}  OutputTokens {2:N0}  ModelRequests {3}" -f [DateTime]::UtcNow, $mIn, $mOut, $mReq)
    $signature = "$mIn|$mOut|$mReq"
    if ($signature -eq $previous -and $mReq -gt 0) { $same++ } else { $same = 0 }
    $previous = $signature
    if ($same -ge 2 -or [DateTime]::UtcNow -ge $deadline) { break }
    Start-Sleep -Seconds 20
}
$end = if ($to -gt [DateTime]::UtcNow) { [DateTime]::UtcNow } else { $to }
Write-Host ("`n  Window {0:HH:mm} to {1:HH:mm} UTC, deployment {2}" -f $from, $end, $Claude) -ForegroundColor DarkGray

$hypotheses = [ordered]@{
    'misses the Responses-API tokens'          = $msgIn
    'counts each call once'                    = $msgIn + $respIn
    'counts each Responses-API call twice'     = $msgIn + 2 * $respIn
}
Show-Table @(
    foreach ($h in $hypotheses.GetEnumerator()) { [pscustomobject]@{ 'If Azure Monitor...' = $h.Key; InputTokens = $h.Value } }
    [pscustomobject]@{ 'If Azure Monitor...' = 'MEASURED'; InputTokens = $mIn }
) @('If Azure Monitor...', 'InputTokens')
Write-Host "  From the responses: Messages calls $($msgOk.Count) ($msgIn input), Responses API calls $($respOk.Count) ($respIn input)." -ForegroundColor DarkGray
$closest = ($hypotheses.GetEnumerator() | Sort-Object { [Math]::Abs($_.Value - $mIn) } | Select-Object -First 1).Key
Add-Check 9 "Azure Monitor counts each Claude Responses-API call's tokens once" "InputTokens $mIn is closest to: $closest" `
    $(if ($respIn) { $closest -eq 'counts each call once' } else { $null })
Add-Check 9 "Monitor's OutputTokens match the output in the responses" "Monitor $mOut, responses $($msgOut + $respOut)" `
    ([Math]::Abs($mOut - ($msgOut + $respOut)) -le [Math]::Max(5, 0.01 * ($msgOut + $respOut)))
if ($mIn -gt $hypotheses['counts each Responses-API call twice'] * 1.1) {
    Write-Warning 'Monitor shows more than these calls explain. Other traffic on this deployment in the window? Step 11 lists other callers.'
}

$requests = @(Get-MetricRows 'ModelRequests' "$filter and OperationName eq '*' and StatusCode eq '*'" $from $end)
Write-Host ''
Show-Table @($requests | Sort-Object { $_.Dims['operationname'] }, { $_.Dims['statuscode'] } |
        Select-Object @{ n = 'OperationName'; e = { $_.Dims['operationname'] } }, @{ n = 'StatusCode'; e = { $_.Dims['statuscode'] } }, @{ n = 'ModelRequests'; e = { $_.Total } }) `
    @('OperationName', 'StatusCode', 'ModelRequests')
$createCount = [long](($requests | Where-Object { $_.Dims['operationname'] -match '^create[-_]response$' -and $_.Dims['statuscode'] -eq '200' } | Measure-Object Total -Sum).Sum)
$messagesCount = [long](($requests | Where-Object { $_.Dims['operationname'] -match 'anthropic/v1/messages$' -and $_.Dims['statuscode'] -eq '200' } | Measure-Object Total -Sum).Sum)
Add-Check 9 'ModelRequests counts each Claude Responses-API call twice' `
    "create-response $createCount; Messages path $messagesCount = your $($msgOk.Count) Messages calls + $($messagesCount - $msgOk.Count) more" `
    ($createCount -eq $respOk.Count -and $messagesCount -eq $msgOk.Count + $respOk.Count)

$cache = @(Get-MetricRows 'cacheReadInputTokens,ephemeral5mInputTokens,ephemeral1hInputTokens' $filter $from $end)
$mWrite = (Get-MetricTotal $cache 'ephemeral5mInputTokens') + (Get-MetricTotal $cache 'ephemeral1hInputTokens')
$mRead = Get-MetricTotal $cache 'cacheReadInputTokens'
Show-Table @(
    [pscustomobject]@{ Metric = 'ephemeral5mInputTokens + ephemeral1hInputTokens (cache writes)'; Monitor = $mWrite; Responses = $cacheWrite }
    [pscustomobject]@{ Metric = 'cacheReadInputTokens (cache reads)'; Monitor = $mRead; Responses = $cacheRead }
) @('Metric', 'Monitor', 'Responses')
Add-Check 9 'Monitor books Claude cache writes and reads to their own metrics, outside InputTokens' `
    "writes $mWrite (responses $cacheWrite), reads $mRead (responses $cacheRead)" `
    $(if ($cacheWrite -or $cacheRead) { $mWrite -eq $cacheWrite -and $mRead -eq $cacheRead } else { $null })
Wait-Presenter

# ------------------------------- PART 3: THE REQUEST LOG --------------------

Write-Part 'Part 3: what the request log records'

$myIds = @($calls | Where-Object ApimRequestId | ForEach-Object { $_.ApimRequestId.ToLowerInvariant() })
$expectedIds = @($calls | Where-Object { $_.Status -eq 200 -and $_.ApimRequestId -and $_.Deployment -ne $Router } |
    ForEach-Object { $_.ApimRequestId.ToLowerInvariant() })
$deployList = @($Claude, $OpenAI, $Mistral, $DeepSeek, $Router | Where-Object { $_ })
$logFrom = (Get-FloorMinute $allTimes[0]).AddMinutes(-2)
$logTo = (Get-FloorMinute $allTimes[-1]).AddMinutes(30)
$rowsQ = $RowsQuery.Replace('__IDS__', (($myIds | ForEach-Object { "`"$_`"" }) -join ', '))
$rowsQ = $rowsQ.Replace('__DEPLOYMENTS__', (($deployList | ForEach-Object { "`"$_`"" }) -join ', '))
$rowsQ = $rowsQ.Replace('__FROM__', (Format-Utc $logFrom)).Replace('__TO__', (Format-Utc $logTo))
$rowsQ = $rowsQ.Replace('__ACCOUNT__', $AccountName).Replace('__RG__', $ResourceGroup)

function Find-Copies {
    # Token rows on the Claude deployment under another caller, matched to a Responses API call by
    # output tokens, input within 2% and time within two minutes.
    param([object[]] $Rows)
    $foreign = @($Rows | Where-Object {
            $_.Category -eq 'RequestResponse' -and $_.Deployment -eq $Claude -and $null -ne $_.In -and
            $_.Caller -and $_.Caller -ne $script:Me -and $_.CorrelationId -notin $myIds })
    foreach ($f in $foreign) {
        $t = ConvertTo-UtcDate $f.TimeGenerated
        $match = $respOk | Where-Object {
            [long]$_.Out -eq [long]$f.Out -and [Math]::Abs([long]$f.In - [long]$_.In) -le [Math]::Max(20, 0.02 * [long]$_.In) -and
            [Math]::Abs(($t - (ConvertTo-UtcDate $_.Utc)).TotalSeconds) -le 120 } |
            Sort-Object { [Math]::Abs(($t - (ConvertTo-UtcDate $_.Utc)).TotalSeconds) } | Select-Object -First 1
        [pscustomobject]@{ Row = $f; CopyOf = $match }
    }
}

if (-not $script:HasLogs) {
    foreach ($n in 10..13) { Add-Check $n 'Request-log checks' 'No workspace receives RequestResponse logs from this resource.' $null }
}
else {
    Write-Step 10 'Wait for the request log' @(
        "Foundry's diagnostic setting delivers RequestResponse rows a few minutes after each call. Waiting",
        "for every call that returned 200, and for one copy row per Claude Responses API call.")
    $deadline = [DateTime]::UtcNow.AddMinutes($WaitMinutes)
    $routerSent = [bool]($calls | Where-Object { $_.Deployment -eq $Router -and $_.Status -eq 200 })
    $rows = @()
    while ($true) {
        $rows = @(Invoke-Kql $rowsQ)
        $present = @($expectedIds | Where-Object { $_ -in @($rows.CorrelationId) })
        $copies = @(Find-Copies $rows | Where-Object CopyOf)
        $routerRow = (-not $routerSent) -or [bool]($rows | Where-Object { $_.Category -eq 'RequestResponse' -and $_.Deployment -eq $Router -and $_.In -gt 0 })
        Write-Host ("  {0:HH:mm:ss} UTC  {1} of {2} calls in the log, {3} of {4} copy rows{5}" -f [DateTime]::UtcNow, $present.Count, $expectedIds.Count,
            $copies.Count, $respOk.Count, $(if ($routerSent) { ", model-router row: $(if ($routerRow) { 'yes' } else { 'not yet' })" }))
        if (($present.Count -ge $expectedIds.Count -and $copies.Count -ge $respOk.Count -and $routerRow) -or [DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Seconds 30
    }
    if ($present.Count -lt $expectedIds.Count) {
        Write-Warning "Not every call has arrived after $WaitMinutes minutes. Run again later with -SkipCalls."
    }
    Wait-Presenter

    Write-Step 11 'How many request-log rows each Claude call writes' @(
        'A Messages call writes one row with tokens (plus an envelope row without them). A Responses API',
        'call writes its own row and a copy under a Microsoft-internal caller with its own CorrelationId,',
        'so summing every row counts those calls twice. Keeping only your callerObjectId fixes that.')
    $allCopies = @(Find-Copies $rows)
    $copies = @($allCopies | Where-Object CopyOf)
    $otherTraffic = @($allCopies | Where-Object { -not $_.CopyOf })
    $perCall = foreach ($c in $claudeAll) {
        $id = "$($c.ApimRequestId)".ToLowerInvariant()
        $mine = @($rows | Where-Object { $_.Category -eq 'RequestResponse' -and $_.CorrelationId -eq $id })
        $tokenRow = $mine | Where-Object { $_.Deployment -and $null -ne $_.In } | Select-Object -First 1
        $copy = $copies | Where-Object { $_.CopyOf.ApimRequestId -eq $c.ApimRequestId } | Select-Object -First 1
        [pscustomobject]@{
            Call       = $c.Name
            Status     = $c.Status
            Response   = if ($c.Status -eq 200) { "$($c.In) / $($c.Out)" } else { '' }
            Rows       = $mine.Count
            'Your row' = if ($tokenRow) { "$($tokenRow.In) / $($tokenRow.Out)" } else { '' }
            Operation  = $tokenRow.OperationName
            Version    = $tokenRow.Version
            'Copy row' = if ($copy) { "$($copy.Row.In) / $($copy.Row.Out), $(Get-CallerLabel $copy.Row.Caller), CorrelationId $($copy.Row.CorrelationId.Substring(0, 8))" } else { '' }
        }
    }
    Show-Table @($perCall) @('Call', 'Status', 'Response', 'Rows', 'Your row', 'Operation', 'Version', 'Copy row')
    Write-Host '  Response, Your row and Copy row show input / output tokens. Rows counts every row with your apim-request-id.' -ForegroundColor DarkGray

    $claudeTokenRows = @($rows | Where-Object { $_.Category -eq 'RequestResponse' -and $_.Deployment -eq $Claude -and $null -ne $_.In })
    $logMine = Get-Sum @($claudeTokenRows | Where-Object Caller -eq $script:Me) 'In'
    $logAll = Get-Sum $claudeTokenRows 'In'
    $inline = $msgIn + $respIn
    Show-Table @(
        [pscustomobject]@{ Source = 'The responses (what your gateway saw)'; InputTokens = $inline }
        [pscustomobject]@{ Source = 'Request log, your callerObjectId only'; InputTokens = $logMine }
        [pscustomobject]@{ Source = 'Request log, every row'; InputTokens = $logAll }
        [pscustomobject]@{ Source = 'Azure Monitor InputTokens (step 9)'; InputTokens = $mIn }
    ) @('Source', 'InputTokens')
    Add-Check 11 'Each Claude Responses-API call writes a second token row under another caller' `
        "$($copies.Count) copy rows for $($respOk.Count) calls; callers: $(@($copies | ForEach-Object { Get-CallerLabel $_.Row.Caller } | Sort-Object -Unique) -join ', ')" `
        $(if ($respOk) { $copies.Count -eq $respOk.Count } else { $null })
    Add-Check 11 'Keeping only your callerObjectId reproduces the input tokens in the responses' "your rows $logMine, responses $inline" ($logMine -eq $inline)
    $over = if ($inline) { [Math]::Round(100.0 * ($logAll - $inline) / $inline, 1) } else { 0 }
    Add-Check 11 'Summing every request-log row overcounts the Responses API traffic' "every row $logAll vs responses $inline (+$over%)" ($logAll -gt $inline)
    $msgVersions = @($claudeTokenRows | Where-Object { $_.CorrelationId -in @($msgOk | ForEach-Object { $_.ApimRequestId.ToLowerInvariant() }) } | ForEach-Object { $_.Version } | Sort-Object -Unique)
    Add-Check 11 "Claude's Anthropic Messages rows carry modelVersion '1'" "versions on those rows: $($msgVersions -join ', ')" `
        $(if ($msgVersions) { $msgVersions.Count -eq 1 -and $msgVersions[0] -eq '1' } else { $null })
    $respOps = @($claudeTokenRows | Where-Object { $_.CorrelationId -in @($respOk | ForEach-Object { $_.ApimRequestId.ToLowerInvariant() }) } | ForEach-Object { $_.OperationName } | Sort-Object -Unique)
    Write-Host "  The Responses API rows' OperationName is: $($respOps -join ', '). On 2026-10-06 it was create_response." -ForegroundColor DarkGray
    if ($otherTraffic) {
        Write-Warning "$($otherTraffic.Count) token rows on $Claude came from other callers in the window: $(@($otherTraffic | ForEach-Object { Get-CallerLabel $_.Row.Caller } | Sort-Object -Unique) -join ', '). They inflate the 'every row' and Monitor figures."
    }
    Wait-Presenter

    Write-Step 12 'model-router rows' @(
        "A routed call is logged under the router's deployment name and the served model's name, with a",
        "Microsoft-internal callerObjectId and a CorrelationId that isn't the response's apim-request-id.",
        'So it cannot be joined to your gateway record; meter it from the response.')
    $routerCall = $calls | Where-Object { $_.Deployment -eq $Router -and $_.Status -eq 200 } | Select-Object -Last 1
    if ($routerCall) {
        $rtTime = ConvertTo-UtcDate $routerCall.Utc
        $routerRows = @($rows | Where-Object {
                $_.Deployment -eq $Router -and [Math]::Abs(((ConvertTo-UtcDate $_.TimeGenerated) - $rtTime).TotalSeconds) -le 150 })
        Show-Table @($routerRows | Select-Object @{ n = 'Time'; e = { (ConvertTo-UtcDate $_.TimeGenerated).ToString('HH:mm:ss') } }, Category, OperationName,
                @{ n = 'Caller'; e = { Get-CallerLabel $_.Caller } }, Model, @{ n = 'CorrelationId'; e = { $_.CorrelationId } },
                @{ n = '= apim-request-id'; e = { $_.CorrelationId -eq $routerCall.ApimRequestId.ToLowerInvariant() } }, In, Out) `
            @('Time', 'Category', 'OperationName', 'Caller', 'Model', 'CorrelationId', '= apim-request-id', 'In', 'Out')
        Write-Host "  The response's apim-request-id: $($routerCall.ApimRequestId). Served model in the response: $($routerCall.Served)" -ForegroundColor DarkGray
        $rrTokenRows = @($routerRows | Where-Object { $_.Category -eq 'RequestResponse' -and $null -ne $_.In -and $_.In -gt 0 })
        $joined = @($routerRows | Where-Object { $_.CorrelationId -eq $routerCall.ApimRequestId.ToLowerInvariant() })
        Add-Check 12 "A model-router call can't be joined on apim-request-id" "$($joined.Count) rows carry it; token rows: $($rrTokenRows.Count), caller $(@($rrTokenRows | ForEach-Object { Get-CallerLabel $_.Caller } | Sort-Object -Unique) -join ', ')" `
            $(if ($rrTokenRows) { $joined.Count -eq 0 } else { $null })
        Add-Check 12 'A routed chat completion writes one RequestResponse row' "$(@($routerRows | Where-Object Category -eq 'RequestResponse').Count) RequestResponse rows" `
            $(if ($rrTokenRows) { @($routerRows | Where-Object Category -eq 'RequestResponse').Count -eq 1 } else { $null })
    }
    else { Add-Check 12 "A model-router call can't be joined on apim-request-id" 'No model-router call in this run.' $null }
    Wait-Presenter

    Write-Step 13 'How KQL reads a model version' @(
        'In the logs, parse_json(properties_s) types a version like "2025-04-14" as a datetime, so tostring()',
        'returns a timestamp that no longer matches the catalog. PowerShell then converts full timestamps,',
        'but not bare dates. Shown on the OpenAI call from step 3.')
    $openAICall = $calls | Where-Object { $_.Deployment -eq $OpenAI -and $_.Status -eq 200 } | Select-Object -First 1
    if ($openAICall) {
        $vq = $VersionQuery.Replace('__ID__', $openAICall.ApimRequestId.ToLowerInvariant())
        $vq = $vq.Replace('__FROM__', (Format-Utc $logFrom)).Replace('__TO__', (Format-Utc $logTo))
        $rawText = Invoke-Kql $vq -Raw
        $rowText = [regex]::Match($rawText, '"rows":\[\[.*?\]\]').Value
        Write-Host "  Columns : StoredText, ViaParseJson, KqlType"
        Write-Host "  Raw row : $rowText"
        $cells = [regex]::Matches($rowText, '"([^"]*)"') | ForEach-Object { $_.Groups[1].Value }
        $cells = @($cells | Select-Object -Skip 1)
        $bare = '{"v":"2025-04-14"}' | ConvertFrom-Json
        $full = '{"v":"2025-04-14T00:00:00.0000000Z"}' | ConvertFrom-Json
        Write-Host ("  PowerShell {0} ConvertFrom-Json: ""2025-04-14"" -> [{1}]; ""2025-04-14T00:00:00.0000000Z"" -> [{2}]" -f
            $PSVersionTable.PSVersion, $bare.v.GetType().Name, $full.v.GetType().Name)
        if ($cells.Count -ge 3 -and $cells[0] -match '^\d{4}-\d{2}-\d{2}$') {
            Add-Check 13 'KQL parse_json reads a date-like model version as a datetime' "stored '$($cells[0])', via parse_json '$($cells[1])', type $($cells[2])" `
                ($cells[2] -eq 'datetime' -and $cells[1] -ne $cells[0])
        }
        else { Add-Check 13 'KQL parse_json reads a date-like model version as a datetime' "No date-like version on the $OpenAI row ($rowText)." $null }
        Add-Check 13 'PowerShell keeps a bare date as a string and converts a full timestamp' "$($bare.v.GetType().Name), $($full.v.GetType().Name)" `
            ($bare.v -is [string] -and $full.v -is [datetime])
    }
    else { Add-Check 13 'KQL parse_json reads a date-like model version as a datetime' 'No OpenAI call in this run.' $null }
    Wait-Presenter
}

# ------------------------------- SUMMARY ------------------------------------

Write-Part 'Summary'
Show-Table @($script:Checks) @('Step', 'Result', 'Claim')
$byResult = @($script:Checks | Group-Object Result | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
Write-Host "  $byResult" -ForegroundColor Green
$differs = @($script:Checks | Where-Object Result -eq 'DIFFERS')
foreach ($d in $differs) { Write-Host "  DIFFERS, step $($d.Step): $($d.Claim). Observed: $($d.Observed)" -ForegroundColor Yellow }
Write-Host ''
Write-Host "  Claude tokens in the responses: input $($msgIn + $respIn), cache writes $cacheWrite, cache reads $cacheRead, output $($msgOut + $respOut)." -ForegroundColor DarkGray
Write-Host "  Calls are in $RecordsFile. Run again with -SkipCalls to re-check Monitor and the log without new calls." -ForegroundColor DarkGray
Write-Host ''
