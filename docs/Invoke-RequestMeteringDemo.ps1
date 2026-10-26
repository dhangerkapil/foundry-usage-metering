#Requires -Version 7.0
<#
.SYNOPSIS
    Live demo: request-level metering for Microsoft Foundry behind your own API gateway.

.DESCRIPTION
    Runs the end-to-end test from request-level-metering.md (Steps 4 to 6) as a seven-step
    demo. The script plays the API gateway: it calls models with the identity signed in to the
    Azure CLI and keeps one record per call, keyed on the apim-request-id response header. It
    then shows that Foundry's diagnostic logs hold the same calls, with the same token counts,
    and no prompt text.

      1. Show the diagnostic settings on the Foundry resource.
      2. Call one model per publisher, plus a streamed call, a Responses API call and a call to
         a deployment that doesn't exist. Save one gateway record per call.
      3. Wait for the calls to reach the workspace.
      4. Show Foundry's record of each call (the guide's one-row-per-request query).
      5. Reconcile the gateway records with Foundry's logs.
      6. Search every table for the unique word sent in each prompt.
      7. Print the main query for the workspace's Logs page and copy it to the clipboard.

    Each step prints what to say, then waits for Enter unless -NoPause is set.

    The calls are small (a few dozen tokens each, more for reasoning models). The script creates
    no Azure resources and changes no settings.

    Logs take a few minutes to arrive. For a short meeting slot, run the script beforehand, then
    run it again in the meeting with -SkipCalls to show the logs for the calls already made.

.PARAMETER SubscriptionId
    Subscription that contains the Foundry resource.

.PARAMETER ResourceGroup
    Resource group of the Foundry resource.

.PARAMETER AccountName
    Name of the Foundry resource.

.PARAMETER WorkspaceId
    Workspace ID (a GUID) of the Log Analytics workspace that receives the Foundry logs. It's
    shown as "Workspace ID" on the workspace's Overview page. Not the resource ID.

.PARAMETER Deployment
    Deployment names to call. By default the script picks one chat deployment per model
    publisher (the first by name, excluding model-router) and the first Decision deployment.
    Anthropic deployments are called through the Anthropic Messages API, the rest through Chat
    Completions.

.PARAMETER WaitMinutes
    How long step 3 waits for the logs before moving on. Default 15.

.PARAMETER RecordsFile
    JSON Lines file for the gateway records. Default: foundry-metering-demo.jsonl in the temp
    folder. Overwritten on each run unless -SkipCalls is set.

.PARAMETER SkipCalls
    Make no model calls. Read the records from -RecordsFile and show their logs instead.

.PARAMETER NoPause
    Run every step without waiting for Enter.

.EXAMPLE
    ./docs/Invoke-RequestMeteringDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry -AccountName my-foundry -WorkspaceId 11111111-1111-1111-1111-111111111111

    Runs the full demo, pausing after each step.

.EXAMPLE
    ./docs/Invoke-RequestMeteringDemo.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 `
        -ResourceGroup rg-foundry -AccountName my-foundry -WorkspaceId 11111111-1111-1111-1111-111111111111 -SkipCalls

    Shows the logs for the calls made by an earlier run, without calling any models.

.NOTES
    Requires PowerShell 7 and the Azure CLI, signed in with 'az login'. The signed-in identity
    plays the gateway, so the queries filter on its object ID. It needs Reader and Foundry User
    on the Foundry resource, and Log Analytics Reader on the workspace.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $SubscriptionId,
    [Parameter(Mandatory)][string] $ResourceGroup,
    [Parameter(Mandatory)][string] $AccountName,
    [Parameter(Mandatory)][guid] $WorkspaceId,
    [string[]] $Deployment,
    [ValidateRange(1, 120)][int] $WaitMinutes = 15,
    [string] $RecordsFile = (Join-Path ([IO.Path]::GetTempPath()) 'foundry-metering-demo.jsonl'),
    [switch] $SkipCalls,
    [switch] $NoPause
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$MissingDeployment = 'demo-deployment-that-does-not-exist'
$EndUsers          = 'user-a', 'user-b', 'user-c'
$script:Tokens     = @{}
$script:UserIndex  = 0

# ------------------------------- QUERIES ------------------------------------
# The queries from request-level-metering.md, Step 6. The script fills in
# __GATEWAY_ID__, __LOOKBACK__, __IDS__, __RECORDS__ and __MARKER__.

$MainQuery = @'
let gatewayObjectIds = dynamic(["__GATEWAY_ID__"]);
let lookback = 1d;
let usage = AzureDiagnostics
    | where TimeGenerated > ago(lookback)
    | where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "AzureOpenAIRequestUsage"
    | extend u = parse_json(properties_s)
    | summarize arg_max(TimeGenerated, u) by CorrelationId
    | project UsageRequestId = tolower(CorrelationId),
        CachedTokens = tolong(u.cachedTokens[0]),
        CacheWriteTokens = tolong(u.cacheWriteTokens[0]),
        TimeToFirstTokenMs = todouble(u.timeToFirstTokenMs);
AzureDiagnostics
| where TimeGenerated > ago(lookback)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| where tostring(p.callerObjectId) in~ (gatewayObjectIds)
| summarize arg_max(TimeGenerated, *) by CorrelationId
| project TimeGenerated, RequestId = tolower(CorrelationId), Deployment = tostring(p.modelDeploymentName),
    Model = tostring(p.modelName), Status = ResultSignature, DurationMs,
    InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens),
    Streaming = tostring(p.streamType) == "Streaming"
| join kind=leftouter usage on $left.RequestId == $right.UsageRequestId
| project-away UsageRequestId
| order by TimeGenerated desc
'@

$ReconcileQuery = @'
let gatewayObjectIds = dynamic(["__GATEWAY_ID__"]);
let gatewayRecords = datatable(apim_request_id: string, end_user: string, input_tokens: long, output_tokens: long)
[
__RECORDS__
];
let foundry = AzureDiagnostics
    | where TimeGenerated > ago(__LOOKBACK__)
    | where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
    | extend p = parse_json(properties_s)
    | where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
    | where tostring(p.callerObjectId) in~ (gatewayObjectIds)
    | summarize arg_max(TimeGenerated, *) by CorrelationId
    | project FoundryRequestId = tolower(CorrelationId), Deployment = tostring(p.modelDeploymentName),
        Status = ResultSignature, LoggedInput = tolong(p.promptTokens), LoggedOutput = tolong(p.completionTokens);
gatewayRecords
| extend RequestId = tolower(apim_request_id)
| join kind=leftouter foundry on $left.RequestId == $right.FoundryRequestId
| extend Result = case(isempty(FoundryRequestId), "Not in Foundry logs",
                       input_tokens == LoggedInput and output_tokens == LoggedOutput, "Tokens match",
                       "Tokens differ")
| project apim_request_id, end_user, Deployment, Status, input_tokens, LoggedInput, output_tokens, LoggedOutput, Result
'@

$ArrivalQuery = @'
let gatewayObjectIds = dynamic(["__GATEWAY_ID__"]);
AzureDiagnostics
| where TimeGenerated > ago(__LOOKBACK__)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| where CorrelationId in~ (__IDS__)
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| where tostring(p.callerObjectId) in~ (gatewayObjectIds)
| summarize Rows = count() by RequestId = tolower(CorrelationId)
'@

$SearchQuery = @'
search "__MARKER__"
| where TimeGenerated > ago(__LOOKBACK__)
| summarize Rows = count() by $table
'@

# ------------------------------- HELPERS ------------------------------------

function Write-Step {
    # Step banner plus the lines to say while it runs.
    param([int] $Number, [string] $Title, [string[]] $Say)
    Write-Host ''
    Write-Host ('=' * 100) -ForegroundColor DarkCyan
    Write-Host ("Step {0} of 7: {1}" -f $Number, $Title) -ForegroundColor Cyan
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
    $Rows | Format-Table -Property $Property -AutoSize | Out-String -Width 260 |
        ForEach-Object { Write-Host $_.TrimEnd() }
}

function Invoke-AzJson {
    # One Azure CLI command, parsed from JSON. Throws if az fails.
    param([Parameter(Mandatory)][string[]] $Arguments)
    $out = az @Arguments --output json
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI command failed: az $($Arguments -join ' ')" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json -Depth 50 }
}

function Get-EntraToken {
    # Entra access token for one audience from the Azure CLI's signed-in
    # identity, reused until five minutes before it expires.
    param([Parameter(Mandatory)][string] $Resource)
    $cached = $script:Tokens[$Resource]
    if ($cached -and $cached.ExpiresUtc -gt [DateTime]::UtcNow.AddMinutes(5)) { return $cached.Token }
    $t = Invoke-AzJson @('account', 'get-access-token', '--subscription', $SubscriptionId, '--resource', $Resource)
    if (-not $t.accessToken) { throw "Could not get a token for '$Resource'. Run 'az login'." }
    $expires = if ($t.expires_on) { [DateTimeOffset]::FromUnixTimeSeconds([long]$t.expires_on).UtcDateTime } else { [DateTime]::UtcNow.AddMinutes(30) }
    $script:Tokens[$Resource] = @{ Token = $t.accessToken; ExpiresUtc = $expires }
    $t.accessToken
}

function Get-TokenObjectId {
    # The token's 'oid' claim: the object ID Foundry logs as callerObjectId.
    # Works for users, service principals and managed identities.
    param([Parameter(Mandatory)][string] $Token)
    $payload = $Token.Split('.')[1].Replace('-', '+').Replace('_', '/')
    $payload = $payload.PadRight($payload.Length + (4 - $payload.Length % 4) % 4, '=')
    ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json).oid
}

function Invoke-Kql {
    # One query against the workspace, through the Log Analytics query API.
    param([Parameter(Mandatory)][string] $Query)
    $headers = @{ Authorization = "Bearer $(Get-EntraToken 'https://api.loganalytics.io')" }
    $body = @{ query = $Query } | ConvertTo-Json -Compress
    try {
        $r = Invoke-RestMethod -Method Post -Uri "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query" `
            -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 300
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

function ConvertTo-UtcDate($Value) {
    # ConvertFrom-Json turns ISO 8601 strings into DateTime; accept either.
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
}

function Test-Capability($DeploymentObject, [string] $Name) {
    "$($DeploymentObject.properties.capabilities.$Name)" -eq 'true'
}

function Get-NextEndUser {
    # Synthetic end users. In production these come from your gateway's own sign-in.
    $user = $EndUsers[$script:UserIndex % $EndUsers.Count]
    $script:UserIndex++
    $user
}

function Read-Sse {
    # Server-sent events from a streamed response, as objects.
    param([string] $Text)
    foreach ($line in ($Text -split "`n")) {
        $l = $line.Trim()
        if ($l.StartsWith('data:')) {
            $d = $l.Substring(5).Trim()
            if ($d -and $d -ne '[DONE]') { try { $d | ConvertFrom-Json -Depth 30 } catch { } }
        }
    }
}

function Get-ResponseUsage {
    # Served model and token counts, read from where each API puts them
    # (the "Where the tokens are, per API" table in the guide).
    param([string] $Api, [bool] $Stream, $Body, [object[]] $Events)
    $u = [ordered]@{ Served = $null; In = $null; Cached = $null; Out = $null; Reasoning = $null }
    switch ($Api) {
        'chat.completions' {
            $src = if ($Stream) { @($Events | Where-Object { $_.usage }) | Select-Object -Last 1 } else { $Body }
            $u.Served = if ($Stream) { (@($Events | Where-Object { $_.model }) | Select-Object -First 1).model } else { $Body.model }
            if ($src.usage) {
                $u.In        = $src.usage.prompt_tokens
                $u.Out       = $src.usage.completion_tokens
                $u.Cached    = $src.usage.prompt_tokens_details.cached_tokens
                $u.Reasoning = $src.usage.completion_tokens_details.reasoning_tokens
            }
        }
        'responses' {
            $r = if ($Stream) { (@($Events | Where-Object { $_.type -eq 'response.completed' }) | Select-Object -Last 1).response } else { $Body }
            $u.Served = $r.model
            if ($r.usage) {
                $u.In        = $r.usage.input_tokens
                $u.Out       = $r.usage.output_tokens
                $u.Cached    = $r.usage.input_tokens_details.cached_tokens
                $u.Reasoning = $r.usage.output_tokens_details.reasoning_tokens
            }
        }
        'anthropic.messages' {
            if ($Stream) {
                $start = (@($Events | Where-Object { $_.type -eq 'message_start' }) | Select-Object -First 1).message
                $delta = @($Events | Where-Object { $_.type -eq 'message_delta' }) | Select-Object -Last 1
                $u.Served = $start.model
                $u.In     = $start.usage.input_tokens
                $u.Out    = $delta.usage.output_tokens
                $u.Cached = $start.usage.cache_read_input_tokens
            }
            else {
                $u.Served = $Body.model
                $u.In     = $Body.usage.input_tokens
                $u.Out    = $Body.usage.output_tokens
                $u.Cached = $Body.usage.cache_read_input_tokens
            }
        }
        'decision' {
            $u.Served = $Body.model
            $u.In     = $Body.usage.input_tokens
            $u.Out    = $Body.usage.output_tokens
        }
    }
    $u
}

function Invoke-ModelCall {
    # One call the way a gateway makes it: forward the request with the
    # gateway's Entra ID token, then keep a record keyed on apim-request-id.
    param(
        [Parameter(Mandatory)][string] $Provider,
        [Parameter(Mandatory)][string] $Api,
        [Parameter(Mandatory)][string] $DeploymentName,
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][hashtable] $Body,
        [Parameter(Mandatory)][string] $EndUser,
        [switch] $Stream,
        [hashtable] $ExtraHeaders = @{}
    )
    $headers = @{ Authorization = "Bearer $(Get-EntraToken 'https://cognitiveservices.azure.com')" }
    foreach ($k in $ExtraHeaders.Keys) { $headers[$k] = $ExtraHeaders[$k] }
    $json = $Body | ConvertTo-Json -Depth 20 -Compress
    $started = [DateTime]::UtcNow
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $status = 0; $text = ''; $hdr = @{}; $err = $null
    try {
        $resp = Invoke-WebRequest -Method Post -Uri "$script:BaseUrl$Path" -Headers $headers -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes($json)) -SkipHttpErrorCheck -TimeoutSec 180
        $status = [int]$resp.StatusCode
        $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
        # Header names are case-insensitive; HTTP/2 sends them in lower case.
        foreach ($k in $resp.Headers.Keys) { $hdr[$k.ToLowerInvariant()] = @($resp.Headers[$k])[0] }
    }
    catch { $err = $_.Exception.Message }
    $sw.Stop()

    $responseBody = $null; $events = @()
    if ($Stream -and $status -eq 200) { $events = @(Read-Sse $text) }
    else { try { $responseBody = $text | ConvertFrom-Json -Depth 30 } catch { } }
    $u = if ($status -eq 200) { Get-ResponseUsage -Api $Api -Stream $Stream.IsPresent -Body $responseBody -Events $events } else { @{} }
    if ($status -ge 400) {
        $code = $responseBody.error.code ?? $responseBody.error.type
        $err = if ($responseBody.error.message) { "${code}: $($responseBody.error.message)" } else { $text }
        $err = $err.Substring(0, [Math]::Min(160, $err.Length))
    }

    [pscustomobject][ordered]@{
        timestamp_utc     = $started.ToString('o')
        apim_request_id   = $hdr['apim-request-id']
        end_user          = $EndUser
        provider          = $Provider
        deployment        = $DeploymentName
        api               = $Api
        stream            = $Stream.IsPresent
        status            = $status
        latency_ms        = $sw.ElapsedMilliseconds
        served_model      = $u.Served
        input_tokens      = $u.In
        cached_tokens     = $u.Cached
        output_tokens     = $u.Out
        reasoning_tokens  = $u.Reasoning
        error             = $err
        # Demo-only fields: what step 3 waits for, who called, and the prompt marker.
        expected_in_logs  = ($status -in 200, 400, 429) -and $DeploymentName -ne 'model-router'
        gateway_object_id = $script:GatewayObjectId
        demo_marker       = $script:Marker
    }
}

function Format-KqlLong($Value) {
    if ($null -eq $Value) { 'long(null)' } else { [string][long]$Value }
}

# ------------------------------- SETUP --------------------------------------

if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw "The Azure CLI (az) isn't installed or isn't on PATH." }

$account = Invoke-AzJson @('cognitiveservices', 'account', 'show', '--subscription', $SubscriptionId,
    '--resource-group', $ResourceGroup, '--name', $AccountName)
if (-not $account.properties.customSubDomainName) { throw "$AccountName has no custom subdomain, so it can't accept Entra ID tokens." }
$script:BaseUrl = "https://$($account.properties.customSubDomainName).services.ai.azure.com"
$script:GatewayObjectId = Get-TokenObjectId (Get-EntraToken 'https://cognitiveservices.azure.com')

Write-Host ''
Write-Host 'Request-level metering for Microsoft Foundry: live demo' -ForegroundColor Green
Write-Host "  Foundry resource : $AccountName ($($account.location))"
Write-Host "  Endpoint         : $script:BaseUrl"
Write-Host "  Workspace ID     : $WorkspaceId"
Write-Host "  Gateway identity : $script:GatewayObjectId (the identity signed in to the Azure CLI plays the gateway)"
Write-Host "  Records file     : $RecordsFile"
Wait-Presenter

# ------------------------------- 1. DIAGNOSTIC SETTING ----------------------

Write-Step 1 'The diagnostic setting' @(
    'Foundry writes request logs only when a diagnostic setting on the resource sends them to a',
    'Log Analytics workspace. Metering needs two categories: RequestResponse, one row per call for',
    'every provider, and AzureOpenAIRequestUsage, which adds cached tokens for OpenAI models.'
)
try {
    $raw = Invoke-AzJson @('monitor', 'diagnostic-settings', 'list', '--subscription', $SubscriptionId, '--resource', $account.id)
    # Older Azure CLI versions wrap the list in "value".
    $settings = @($raw | ForEach-Object { if ($_.PSObject.Properties['value'] -and -not $_.PSObject.Properties['logs']) { $_.value } else { $_ } })
    $settingRows = foreach ($s in $settings) {
        $logs = @($s.logs | Where-Object { $_.enabled } | ForEach-Object { if ($_.category) { $_.category } else { "group:$($_.categoryGroup)" } })
        $customerId = $null
        if ($s.workspaceId -match '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.OperationalInsights/workspaces/([^/]+)$') {
            # Pass --subscription, not --ids: --ids uses the Azure CLI's default tenant.
            $customerId = az monitor log-analytics workspace show --subscription $Matches[1] --resource-group $Matches[2] `
                --workspace-name $Matches[3] --query customerId --output tsv 2>$null
        }
        [pscustomobject]@{
            Setting          = $s.name
            Logs             = $logs -join ', '
            Workspace        = if ($s.workspaceId) { ($s.workspaceId -split '/')[-1] } else { '(none)' }
            WorkspaceId      = $customerId
            SendsRequestLogs = [bool]($logs | Where-Object { $_ -in 'RequestResponse', 'group:allLogs', 'group:audit' })
        }
    }
    Show-Table $settingRows @('Setting', 'Logs', 'Workspace', 'WorkspaceId', 'SendsRequestLogs')
    $match = @($settingRows | Where-Object { $_.SendsRequestLogs -and $_.WorkspaceId -eq "$WorkspaceId" })
    if ($match) { Write-Host "  '$($match[0].Setting)' sends RequestResponse to workspace $WorkspaceId." -ForegroundColor Green }
    else { Write-Warning "No diagnostic setting sends RequestResponse to workspace $WorkspaceId, so steps 3 to 6 will find nothing. See Step 3 of the guide." }
}
catch {
    Write-Warning "Couldn't read the diagnostic settings (this needs Reader on the Foundry resource). Continuing. $($_.Exception.Message)"
}
Wait-Presenter

# ------------------------------- 2. GATEWAY CALLS ---------------------------

Write-Step 2 'Call the models the way your gateway does' @(
    'This script plays your gateway. It calls each model with one Entra ID identity, and for every',
    'call keeps one record: the end user, the deployment, the tokens from the response, and the',
    'apim-request-id response header. The end user exists only in this record. Foundry sees the',
    "gateway's identity, never the end user."
)

if ($SkipCalls) {
    if (-not (Test-Path -LiteralPath $RecordsFile)) { throw "No records file at $RecordsFile. Run once without -SkipCalls first." }
    $records = @(Get-Content -LiteralPath $RecordsFile | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
    if (-not $records) { throw "$RecordsFile is empty. Run once without -SkipCalls first." }
    if ($records[0].gateway_object_id) { $script:GatewayObjectId = $records[0].gateway_object_id }
    $script:Marker = $records[0].demo_marker
    Write-Host "  No new calls (-SkipCalls). Using $($records.Count) records from $RecordsFile," -ForegroundColor DarkGray
    Write-Host "  made $((ConvertTo-UtcDate $records[0].timestamp_utc).ToString('yyyy-MM-dd HH:mm')) UTC by $($script:GatewayObjectId)." -ForegroundColor DarkGray
}
else {
    $all = @(Invoke-AzJson @('cognitiveservices', 'account', 'deployment', 'list', '--subscription', $SubscriptionId,
            '--resource-group', $ResourceGroup, '--name', $AccountName) | Where-Object { $_.properties.provisioningState -eq 'Succeeded' })
    if ($Deployment) {
        $unknown = @($Deployment | Where-Object { $_ -notin $all.name })
        if ($unknown) { throw "Not found, or not ready, on ${AccountName}: $($unknown -join ', ')" }
        $all = @($all | Where-Object { $_.name -in $Deployment })
        $skipped = @($all | Where-Object { -not (Test-Capability $_ 'chatCompletion') -and -not (Test-Capability $_ 'decision') })
        if ($skipped) { Write-Warning "Skipping, not a chat or Decision deployment: $($skipped.name -join ', ')" }
    }
    $chat = @($all | Where-Object { (Test-Capability $_ 'chatCompletion') -and ($Deployment -or $_.properties.model.name -ne 'model-router') } | Sort-Object name)
    if (-not $Deployment) {
        # One chat deployment per publisher: the first by name.
        $chat = @($chat | Group-Object { $_.properties.model.format } | ForEach-Object { $_.Group[0] })
    }
    $decision    = $all | Where-Object { Test-Capability $_ 'decision' } | Sort-Object name | Select-Object -First 1
    $openAiFirst = @($chat | Where-Object { $_.properties.model.format -ne 'Anthropic' -and $_.properties.model.name -ne 'model-router' } |
            Sort-Object { $_.properties.model.format -ne 'OpenAI' }, name)
    $streamDeployment    = $openAiFirst | Select-Object -First 1
    $responsesDeployment = $openAiFirst | Where-Object { Test-Capability $_ 'responses' } | Select-Object -First 1
    if (-not $chat -and -not $decision) { throw "No chat or Decision deployments to call on $AccountName." }

    $script:Marker = 'DEMO' + [guid]::NewGuid().ToString('N').Substring(0, 10).ToUpperInvariant()
    $prompt   = "Reply with exactly: ok. Demo marker $script:Marker"
    $chatPath = '/openai/v1/chat/completions'
    $records  = [Collections.Generic.List[object]]::new()
    Write-Host "  Every prompt contains the word $script:Marker (step 6 searches the logs for it)." -ForegroundColor DarkGray
    Write-Host ''

    foreach ($d in $chat) {
        $publisher = $d.properties.model.format
        Write-Host "  Calling $($d.name) ($publisher)..." -ForegroundColor DarkGray
        if ($publisher -eq 'Anthropic') {
            # Claude isn't served on Chat Completions; use the Messages API. Foundry
            # rejects an email address in metadata.user_id, so send a hash.
            $user = Get-NextEndUser
            $sha = [Security.Cryptography.SHA256]::Create()
            $userHash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($user)) | ForEach-Object { $_.ToString('x2') })
            $sha.Dispose()
            $body = @{ model = $d.name; max_tokens = 16; messages = @(@{ role = 'user'; content = $prompt }); metadata = @{ user_id = $userHash } }
            $records.Add((Invoke-ModelCall -Provider $publisher -Api 'anthropic.messages' -DeploymentName $d.name -Path '/anthropic/v1/messages' `
                        -Body $body -EndUser $user -ExtraHeaders @{ 'anthropic-version' = '2023-06-01' }))
        }
        else {
            $body = @{ model = $d.name; messages = @(@{ role = 'user'; content = $prompt }) }
            $records.Add((Invoke-ModelCall -Provider $publisher -Api 'chat.completions' -DeploymentName $d.name -Path $chatPath `
                        -Body $body -EndUser (Get-NextEndUser)))
        }
    }
    if ($streamDeployment) {
        Write-Host "  Calling $($streamDeployment.name), streamed..." -ForegroundColor DarkGray
        # Without include_usage, a streamed response carries no token counts.
        $body = @{ model = $streamDeployment.name; messages = @(@{ role = 'user'; content = $prompt }); stream = $true; stream_options = @{ include_usage = $true } }
        $records.Add((Invoke-ModelCall -Provider $streamDeployment.properties.model.format -Api 'chat.completions' -DeploymentName $streamDeployment.name `
                    -Path $chatPath -Body $body -EndUser (Get-NextEndUser) -Stream))
    }
    if ($responsesDeployment) {
        Write-Host "  Calling $($responsesDeployment.name) through the Responses API..." -ForegroundColor DarkGray
        # store = false: Foundry doesn't keep the response for later retrieval.
        $body = @{ model = $responsesDeployment.name; input = $prompt; store = $false }
        $records.Add((Invoke-ModelCall -Provider $responsesDeployment.properties.model.format -Api 'responses' -DeploymentName $responsesDeployment.name `
                    -Path '/openai/v1/responses' -Body $body -EndUser (Get-NextEndUser)))
    }
    if ($decision) {
        Write-Host "  Calling $($decision.name) through the Decision API..." -ForegroundColor DarkGray
        $body = @{
            model     = $decision.name
            state     = "A customer reports that every API call returns HTTP 500. Demo marker $script:Marker"
            questions = @{ team = @{ type = 'choice'; instructions = 'Which team should handle this ticket?'
                    criteria = @{ billing = 'Charges, invoices and refunds'; engineering = 'Bugs, errors and outages'; support = 'How-to and account questions' } } }
        }
        $records.Add((Invoke-ModelCall -Provider $decision.properties.model.format -Api 'decision' -DeploymentName $decision.name `
                    -Path '/providers/microsoft/v1/systemone' -Body $body -EndUser (Get-NextEndUser)))
    }
    Write-Host "  Calling a deployment that doesn't exist..." -ForegroundColor DarkGray
    $records.Add((Invoke-ModelCall -Provider 'n/a' -Api 'chat.completions' -DeploymentName $MissingDeployment -Path $chatPath `
                -Body @{ model = $MissingDeployment; messages = @(@{ role = 'user'; content = $prompt }) } -EndUser (Get-NextEndUser)))

    $records | ForEach-Object { $_ | ConvertTo-Json -Compress } | Set-Content -LiteralPath $RecordsFile -Encoding utf8
    $records = @($records)
}

Write-Host ''
Show-Table $records @('provider', 'api', 'deployment', 'stream', 'status', 'latency_ms', 'apim_request_id',
    'input_tokens', 'cached_tokens', 'output_tokens', 'reasoning_tokens', 'end_user')
foreach ($r in @($records | Where-Object { $_.status -ne 200 })) {
    Write-Host ("  {0} on {1}: {2}" -f $r.status, $r.deployment, $r.error) -ForegroundColor DarkYellow
}
$withId = @($records | Where-Object { $_.apim_request_id })
Write-Host ''
Write-Host "  $($withId.Count) of $($records.Count) responses returned apim-request-id, including the errors." -ForegroundColor Green
Write-Host "  Records $(if ($SkipCalls) { 'read from' } else { 'saved to' }) $RecordsFile" -ForegroundColor DarkGray
if (-not $withId) { throw 'No response returned apim-request-id, so there is nothing to look up in the logs.' }
Wait-Presenter

# ------------------------------- 3. WAIT FOR THE LOGS -----------------------

Write-Step 3 "Wait for Foundry's logs" @(
    'Foundry delivers diagnostic logs to the workspace a few minutes after each call. Calls that',
    'Foundry rejects before a model runs, such as a deployment that does not exist (404) or a bad',
    "token (401), are never logged. That's why the gateway's own record is the ledger."
)
$firstCall = @($records | ForEach-Object { ConvertTo-UtcDate $_.timestamp_utc } | Sort-Object)[0]
$lookback  = '{0}h' -f ([int][Math]::Ceiling(([DateTime]::UtcNow - $firstCall).TotalHours) + 1)
$idList    = ($withId | ForEach-Object { "'$($_.apim_request_id.ToLowerInvariant())'" }) -join ', '
$expected  = @($withId | Where-Object { $_.expected_in_logs })
$deadline  = [DateTime]::UtcNow.AddMinutes($WaitMinutes)
$arrivalQ  = $ArrivalQuery.Replace('__GATEWAY_ID__', $script:GatewayObjectId).Replace('__LOOKBACK__', $lookback).Replace('__IDS__', $idList)
while ($true) {
    $loggedIds = @(Invoke-Kql $arrivalQ | ForEach-Object { $_.RequestId })
    $arrived = @($expected | Where-Object { $_.apim_request_id.ToLowerInvariant() -in $loggedIds })
    Write-Host ("  {0:HH:mm:ss} UTC  {1} of {2} calls in the logs" -f [DateTime]::UtcNow, $arrived.Count, $expected.Count)
    if ($arrived.Count -ge $expected.Count -or [DateTime]::UtcNow -ge $deadline) { break }
    Start-Sleep -Seconds 30
}
if ($arrived.Count -lt $expected.Count) {
    Write-Warning ("{0} calls haven't arrived after {1} minutes. A new diagnostic setting can take up to 90 minutes to start delivering; run again later with -SkipCalls." -f ($expected.Count - $arrived.Count), $WaitMinutes)
}
$surprise = @($withId | Where-Object { -not $_.expected_in_logs -and $_.apim_request_id.ToLowerInvariant() -in $loggedIds })
foreach ($r in $surprise) { Write-Host "  Note: the $($r.status) call to $($r.deployment) was logged too." -ForegroundColor DarkYellow }
Wait-Presenter

# ------------------------------- 4. FOUNDRY'S RECORD ------------------------

Write-Step 4 "Foundry's record of each call" @(
    'The main query from Step 6 of the guide, filtered to the calls we just made: one row per',
    'request, joined to the usage log for cached tokens. callerObjectId in the logs is the',
    "gateway's identity, so the query keeps only calls that came through the gateway."
)
$mainQ = $MainQuery.Replace('__GATEWAY_ID__', $script:GatewayObjectId).Replace('let lookback = 1d;', "let lookback = $lookback;") +
    "`n| where RequestId in~ ($idList)"
$foundryRows = @(Invoke-Kql $mainQ | Sort-Object TimeGenerated)
Show-Table $foundryRows @('TimeGenerated', 'RequestId', 'Deployment', 'Model', 'Status', 'DurationMs',
    'InputTokens', 'OutputTokens', 'Streaming', 'CachedTokens', 'TimeToFirstTokenMs')
Write-Host "  InputTokens includes cached tokens. CachedTokens and TimeToFirstTokenMs exist only for OpenAI models." -ForegroundColor DarkGray
Wait-Presenter

# ------------------------------- 5. RECONCILE -------------------------------

Write-Step 5 'Reconcile the gateway records with Foundry' @(
    "Each gateway record is joined to Foundry's logs on apim-request-id = CorrelationId, and the",
    'token counts are compared. This is the reconciliation query from Step 6 of the guide.'
)
$recordRows = ($withId | ForEach-Object {
        '    "{0}", "{1}", {2}, {3}' -f $_.apim_request_id, $_.end_user, (Format-KqlLong $_.input_tokens), (Format-KqlLong $_.output_tokens)
    }) -join ",`n"
$reconcileQ = $ReconcileQuery.Replace('__GATEWAY_ID__', $script:GatewayObjectId).Replace('__LOOKBACK__', $lookback).Replace('__RECORDS__', $recordRows)
$reconciled = @(Invoke-Kql $reconcileQ)
foreach ($row in $reconciled) {
    if (-not $row.Deployment) {
        # Not in the logs: show what the gateway knows about the call instead.
        $rec = $withId | Where-Object { $_.apim_request_id -eq $row.apim_request_id } | Select-Object -First 1
        $row.Deployment = "$($rec.deployment) (gateway)"
        $row.Status = "$($rec.status) (gateway)"
    }
}
Show-Table $reconciled @('apim_request_id', 'end_user', 'Deployment', 'Status', 'input_tokens', 'LoggedInput',
    'output_tokens', 'LoggedOutput', 'Result')
$byResult = $reconciled | Group-Object Result | ForEach-Object { "$($_.Name): $($_.Count)" }
Write-Host "  $($byResult -join '; ')" -ForegroundColor Green
foreach ($row in @($reconciled | Where-Object { $_.Result -eq 'Not in Foundry logs' })) {
    $rec = $withId | Where-Object { $_.apim_request_id -eq $row.apim_request_id } | Select-Object -First 1
    $why = if ($rec.status -in 401, 404) { "expected: Foundry doesn't log $($rec.status) calls" }
    elseif ($rec.deployment -eq 'model-router') { 'expected: model-router calls are logged under a different ID' }
    else { 'not arrived yet, or not delivered to this workspace' }
    Write-Host "  $($row.apim_request_id) ($($rec.deployment)): $why" -ForegroundColor DarkGray
}
Wait-Presenter

# ------------------------------- 6. NO PROMPT TEXT --------------------------

Write-Step 6 'Check that no prompt text was logged' @(
    "Every prompt contained the word $script:Marker. Searching every table in the workspace for it.",
    "Foundry's diagnostic logs hold metadata and token counts, never prompts or responses."
)
$hits = @(Invoke-Kql ($SearchQuery.Replace('__MARKER__', $script:Marker).Replace('__LOOKBACK__', $lookback)))
if (-not $hits) { Write-Host "  0 rows in any table contain $script:Marker." -ForegroundColor Green }
else {
    Show-Table $hits @('$table', 'Rows')
    Write-Warning "The marker was found in the workspace. Check which resource wrote those rows."
}
Wait-Presenter

# ------------------------------- 7. THE PORTAL QUERY ------------------------

Write-Step 7 'Take the query to the portal' @(
    'Open the workspace in the Azure portal, select Logs, switch to KQL mode if asked, paste this',
    'query and select Run. It is the same query as step 4, for every call in the last day.'
)
$portalQuery = $MainQuery.Replace('__GATEWAY_ID__', $script:GatewayObjectId)
Write-Host $portalQuery
try {
    Set-Clipboard -Value $portalQuery
    Write-Host "`n  Copied to the clipboard." -ForegroundColor Green
}
catch { Write-Host "`n  (Couldn't copy to the clipboard; copy the query above.)" -ForegroundColor DarkGray }

# ------------------------------- SUMMARY ------------------------------------

$matched = @($reconciled | Where-Object { $_.Result -eq 'Tokens match' }).Count
$loggedCount = @($reconciled | Where-Object { $_.Result -ne 'Not in Foundry logs' }).Count
$promptRows = [long](($hits | Measure-Object -Property Rows -Sum).Sum)
Write-Host ''
Write-Host 'Summary' -ForegroundColor Cyan
Write-Host "  Calls made                  : $($records.Count)"
Write-Host "  Returned apim-request-id    : $($withId.Count) of $($records.Count)"
Write-Host "  Logged by Foundry           : $($arrived.Count) of $($expected.Count) expected (calls Foundry rejects before a model runs aren't logged)"
Write-Host "  Token counts match the logs : $matched of $loggedCount logged calls"
Write-Host "  Rows containing prompt text : $promptRows"
Write-Host ''
