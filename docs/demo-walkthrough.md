# Demo: follow model and agent requests into Azure Monitor and the logs

A step-by-step demo that you can run in about 20 minutes. You send a few requests to a model and
to an agent, then find each one in Azure Monitor metrics, in Foundry's request logs and in the
agent's traces. Every step gives the portal path and the equivalent command, then shows what you
should see.

> The outputs on this page come from a run on 2026-10-25 (UTC) against a Foundry resource in
> East US 2. Resource, agent and policy names are replaced with placeholders. For the full setup
> and the reasoning behind each query, see [Request-level metering](request-level-metering.md).

## The short answer: are agent requests logged at the model level?

Yes. Foundry logs an agent's work as model calls on the agent's model deployment:

- **Request logs.** Each call to a prompt agent wrote a `create_response` row with the token
  counts on the agent's model deployment, plus a `Projects_Wildcard_Post` row without tokens for
  the call to the agent. Both carried the `apim-request-id` of your call to the agent.
- **Whose identity.** A prompt agent's model calls were logged under **whoever called the agent**
  (you, or your gateway), not under the agent's own identity. A hosted agent's model calls were
  logged under **the agent's own identity**.
- **No agent name in the logs.** Neither row names the agent. Per-agent numbers come from the
  project's Azure Monitor metrics (preview) and from the agent's traces in Application Insights.

Steps 5 and 6 show this, and [How agent requests are logged](#how-agent-requests-are-logged)
has the detail.

## What you'll show

| Step | You do | You see |
|---|---|---|
| 1 | Check the diagnostic setting | Which Log Analytics workspace receives the request logs |
| 2 | Call a model | The answer, the token counts and the `apim-request-id` header |
| 3 | Create an agent and call it | The agent's own identity, then the same three things per call |
| 4 | Open Azure Monitor metrics | Tokens per model deployment, then per agent |
| 5 | Query the request logs | The rows each call wrote, who made it, and the tokens |
| 6 | Open the agent's traces | The agent's name, the tokens, the user and the prompt |
| 7 | Clean up | |

## Before you start

### Values you need

| Value | Example | Where to find it |
|---|---|---|
| Subscription ID | `00000000-0000-0000-0000-000000000000` | Azure portal: **Subscriptions** |
| Foundry resource group and name | `rg-foundry`, `my-foundry` | Your Foundry resource's **Overview** page |
| Project name | `my-project` | The project you work in, in the Foundry portal |
| Model deployment | `gpt-4.1-mini` | A chat model deployed on the Foundry resource |

### Roles

- **Foundry User** on the Foundry resource, to call models and to create and call agents.
- **Reader** on the Foundry resource, to read diagnostic settings and metrics.
- **Log Analytics Reader** on the workspace that receives the Foundry logs, and on the
  Application Insights workspace for Step 6.

### Shell

The commands are PowerShell 7 with the Azure CLI, signed in with `az login`. Azure Cloud Shell in
PowerShell mode works the same way. Paste this block once, with your values; the later steps use
its variables and three small functions.

```powershell
# Your values
$SubscriptionId = "<subscription-id>"
$ResourceGroup  = "<foundry-resource-group>"
$FoundryName    = "<foundry-resource-name>"
$ProjectName    = "<project-name>"
$Deployment     = "<model-deployment-name>"   # a chat model, for example gpt-4.1-mini
$AgentName      = "demo-metering-agent"

$FoundryId       = az cognitiveservices account show --subscription $SubscriptionId --resource-group $ResourceGroup --name $FoundryName --query id --output tsv
$Subdomain       = az cognitiveservices account show --subscription $SubscriptionId --resource-group $ResourceGroup --name $FoundryName --query properties.customSubDomainName --output tsv
$Endpoint        = "https://$Subdomain.services.ai.azure.com"
$ProjectEndpoint = "$Endpoint/api/projects/$ProjectName"
$CallIds         = [System.Collections.Generic.List[string]]::new()
$StartTime       = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString("yyyy-MM-ddTHH:mm:ssZ")

function Get-Token([string] $Resource) {
    az account get-access-token --subscription $SubscriptionId --resource $Resource --query accessToken --output tsv
}

function Invoke-Kql([string] $WorkspaceId, [string] $Query) {
    $headers = @{ Authorization = "Bearer $(Get-Token 'https://api.loganalytics.io')" }
    $result  = Invoke-RestMethod -Method Post -Uri "https://api.loganalytics.io/v1/workspaces/$WorkspaceId/query" `
        -Headers $headers -ContentType "application/json" -Body (@{ query = $Query } | ConvertTo-Json)
    $columns = @($result.tables[0].columns.name)
    foreach ($row in $result.tables[0].rows) {
        $record = [ordered]@{}
        for ($i = 0; $i -lt $columns.Count; $i++) { $record[$columns[$i]] = $row[$i] }
        [pscustomobject]$record
    }
}

function Show-Metric([string] $ResourceId, [string[]] $Metric, [string] $Filter) {
    $endTime = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    $json = az monitor metrics list --subscription $SubscriptionId --resource $ResourceId --metrics @Metric --start-time $StartTime `
        --end-time $endTime --interval PT1M --aggregation Total --filter $Filter --top 100 --output json | ConvertFrom-Json
    foreach ($m in $json.value) {
        foreach ($series in $m.timeseries) {
            $total = ($series.data | Measure-Object -Property total -Sum).Sum
            if ($total) {
                [pscustomobject]@{
                    Metric     = $m.name.value
                    Dimensions = ($series.metadatavalues | ForEach-Object { "$($_.name.value)=$($_.value)" }) -join ", "
                    Total      = $total
                }
            }
        }
    }
}
```

`Invoke-Kql` calls the Log Analytics query API directly, so the queries work the same in Windows
PowerShell sessions, where passing KQL through the Azure CLI's command line can break on its
parentheses and quotes.

## Step 1: Check that the diagnostic setting is on

Foundry writes a row per request only when a diagnostic setting on the Foundry resource sends its
logs to a Log Analytics workspace. You need **Request and Response Logs** (`RequestResponse`) and
**Azure OpenAI Request Usage** (`AzureOpenAIRequestUsage`). The `allLogs` and `audit` category
groups include both.

**Portal**

1. In the Azure portal, open your Foundry resource.
2. Select **Monitoring** > **Diagnostic settings**.
3. Check that a setting sends **Request and Response Logs** and **Azure OpenAI Request Usage**, or
   a category group that includes them, to a Log Analytics workspace. Note the workspace.

**Command**

```powershell
az monitor diagnostic-settings list --subscription $SubscriptionId --resource $FoundryId --output json |
    ConvertFrom-Json |
    Select-Object name,
        @{ n = "logs"; e = { ($_.logs | Where-Object enabled | ForEach-Object { if ($_.category) { $_.category } else { "group: $($_.categoryGroup)" } }) -join ", " } },
        @{ n = "workspace"; e = { $_.workspaceId } } |
    Format-List
```

**What you should see**

```text
name      : <policy-setting-1>
logs      : group: allLogs
workspace :

name      : <policy-setting-2>
logs      : group: allLogs
workspace : /subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<workspace>
```

On this resource, Azure Policy had created both settings. The second sends every category to a
workspace; the first sends them somewhere other than a workspace. Copy the workspace's resource
ID, then get the workspace ID that the queries need:

```powershell
$WorkspaceResourceId = "<workspace resource ID from the output>"
$parts       = $WorkspaceResourceId -split "/"
$WorkspaceId = az monitor log-analytics workspace show --subscription $parts[2] --resource-group $parts[4] --workspace-name $parts[8] --query customerId --output tsv
$WorkspaceId
```

If no setting sends these logs, turn one on with
[Step 3 of the guide](request-level-metering.md#step-3-turn-on-the-diagnostic-setting). A new
setting can take a while to start delivering
([Step 4](request-level-metering.md#step-4-confirm-logs-are-arriving)).

Projects have diagnostic settings of their own, with `Audit` and `Trace` categories. They don't
log model or agent calls: on our test resource, a project setting that sent every category
produced one row (a delete) in 14 days, and nothing for the calls in this demo
([project log categories](https://learn.microsoft.com/azure/azure-monitor/reference/supported-logs/microsoft-cognitiveservices-accounts-projects-logs)).
Agent calls are logged by the Foundry resource's setting.

## Step 2: Call a model

**Portal**

In the Foundry portal, select your model deployment to open its playground, type a prompt and
send it ([test a deployment in the playground](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/deploy-foundry-models#test-the-deployment-in-the-playground)).
The playground doesn't show the `apim-request-id`, so you'd find the call in Step 5 by its time.
We tested the command below, not the playground.

**Command**

```powershell
$body = @{
    model                 = $Deployment
    messages              = @(@{ role = "user"; content = "What is the capital of France? Answer in one short sentence." })
    max_completion_tokens = 50
} | ConvertTo-Json -Depth 5
$response = Invoke-WebRequest -Method Post -Uri "$Endpoint/openai/v1/chat/completions" -ContentType "application/json" -Body $body `
    -Headers @{ Authorization = "Bearer $(Get-Token 'https://cognitiveservices.azure.com')" }
$json = $response.Content | ConvertFrom-Json
$CallIds.Add($response.Headers["apim-request-id"][0])
[pscustomobject]@{
    apim_request_id = $response.Headers["apim-request-id"][0]
    model           = $json.model
    input_tokens    = $json.usage.prompt_tokens
    output_tokens   = $json.usage.completion_tokens
    answer          = $json.choices[0].message.content
} | Format-List
```

**What you should see**

```text
apim_request_id : e3d0baa9-263a-457d-b6a1-c5c3c02052f0
model           : gpt-4.1-mini-2025-04-14
input_tokens    : 20
output_tokens   : 7
answer          : The capital of France is Paris.
```

`apim-request-id` is the ID Foundry gives this request. Your gateway should record it: Step 5
finds the same value in the logs as `CorrelationId`.

## Step 3: Create an agent and call it

A prompt agent is a saved model choice, instructions and tools. When you call it, Foundry Agent
Service calls the model for you. Each new agent gets its own Microsoft Entra agent identity
([agent identity](https://learn.microsoft.com/azure/foundry/agents/concepts/agent-identity)).

**Portal**

1. In the Foundry portal, select **Build** in the upper-right menu.
2. In the left pane, select **Agents**, and then select **Create agent**. Newer Learn pages call
   this button **Build an agent**
   ([voice agent quickstart](https://learn.microsoft.com/azure/foundry/agents/quickstarts/prompt-voice-agent#create-the-agent)).
3. Enter a name, select your model deployment, and select **Create**.
4. Select the agent in the **Agents** list to open its playground, and send a few messages.

These steps are from the portal tab of the
[Foundry quickstart](https://learn.microsoft.com/azure/foundry/quickstarts/get-started-code) and
from [Create an agent](https://learn.microsoft.com/azure/foundry/agents/how-to/tools/azure-ai-speech#create-an-agent).

**Command**

Create the agent
([REST reference](https://learn.microsoft.com/azure/foundry/agents/concepts/runtime-components)):

```powershell
$agentToken = Get-Token "https://ai.azure.com"
$agentBody = @{
    name       = $AgentName
    definition = @{ kind = "prompt"; model = $Deployment; instructions = "Answer in one short sentence." }
} | ConvertTo-Json -Depth 5
$agent = Invoke-RestMethod -Method Post -Uri "$ProjectEndpoint/agents?api-version=v1" -ContentType "application/json" -Body $agentBody `
    -Headers @{ Authorization = "Bearer $agentToken" }
$AgentObjectId = $agent.versions.latest.instance_identity.principal_id
[pscustomobject]@{
    agent          = $agent.name
    version        = $agent.versions.latest.version
    model          = $agent.versions.latest.definition.model
    agent_identity = $AgentObjectId
} | Format-List
```

Then call it three times:

```powershell
foreach ($question in "What is the capital of France?", "Name one planet in the solar system.", "What colour is the sky on a clear day?") {
    $body = @{
        input           = $question
        agent_reference = @{ name = $AgentName; type = "agent_reference" }
        store           = $false
    } | ConvertTo-Json -Depth 5
    $response = Invoke-WebRequest -Method Post -Uri "$ProjectEndpoint/openai/v1/responses" -ContentType "application/json" -Body $body `
        -Headers @{ Authorization = "Bearer $agentToken" }
    $json = $response.Content | ConvertFrom-Json
    $CallIds.Add($response.Headers["apim-request-id"][0])
    [pscustomobject]@{
        apim_request_id = $response.Headers["apim-request-id"][0]
        model           = $json.model
        input_tokens    = $json.usage.input_tokens
        output_tokens   = $json.usage.output_tokens
        answer          = ($json.output | Where-Object type -eq "message").content.text
    }
}
```

`store = $false` asks Foundry not to keep the conversation. The traces in Step 6 are recorded
anyway.

**What you should see**

```text
agent          : demo-metering-agent
version        : 1
model          : gpt-4.1-mini
agent_identity : <agent-object-id>

apim_request_id : 42fee303-a8c0-4ac1-8379-0fade7e7b2ad
model           : gpt-4.1-mini
input_tokens    : 24
output_tokens   : 8
answer          : The capital of France is Paris.
```

The other two calls returned 25 and 27 input tokens, and 10 output tokens each. The agent's
instructions count as input, so each call used a few more input tokens than the same question
sent straight to the model.

## Step 4: See the requests in Azure Monitor metrics

Metrics appear about a minute after each call. In our run, the counts were complete after two
minutes.

### Per model deployment

**Portal**

1. In the Azure portal, search for and select **Monitor**, then select **Metrics**.
2. In **Select scope**, select your Foundry resource.
3. Select the **Input Tokens** metric, then **Add splitting** by **ModelDeploymentName**. Add
   **Model Requests** split by **OperationName** to see the kind of call.
4. Set the time range to the last 30 minutes.

These steps are from [Monitor model deployments](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics-explorer).

**Command**

```powershell
Show-Metric $FoundryId InputTokens, OutputTokens "ModelDeploymentName eq '$Deployment'" | Format-Table -AutoSize
Show-Metric $FoundryId ModelRequests "ModelDeploymentName eq '$Deployment' and OperationName eq '*'" | Format-Table -AutoSize
```

**What you should see**

```text
Metric       Dimensions                       Total
------       ----------                       -----
InputTokens  modeldeploymentname=gpt-4.1-mini 96.00
OutputTokens modeldeploymentname=gpt-4.1-mini 35.00

Metric        Dimensions                                                             Total
------        ----------                                                             -----
ModelRequests modeldeploymentname=gpt-4.1-mini, operationname=create_response         3.00
ModelRequests modeldeploymentname=gpt-4.1-mini, operationname=chatcompletions_create  1.00
```

- **96 input tokens** = 20 from Step 2 + 24 + 25 + 27 from the agent. The agent's calls are
  counted on the model deployment it uses.
- **`create_response`** is the agent's three calls; **`chatcompletions_create`** is Step 2. At
  this level an agent's calls look the same as your own Responses API calls to that deployment.

### Per agent (preview)

The project publishes agent metrics of its own, split by `AgentName` and `AgentVersion`
([project metrics](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-projects-metrics)).

**Portal**

In the Foundry portal, select **Build**, select the agent, then select the **Monitor** tab. The
dashboard reads from the Application Insights resource connected to the project, so connect one
first (Step 6)
([Agent Monitoring Dashboard](https://learn.microsoft.com/azure/foundry/observability/how-to/how-to-monitor-agents-dashboard)).

**Command**

```powershell
Show-Metric "$FoundryId/projects/$ProjectName" AgentModelUncachedInputTokens, AgentModelOutputTokens "AgentName eq '*'" | Format-Table -AutoSize
```

**What you should see**

```text
Metric                        Dimensions                    Total
------                        ----------                    -----
AgentModelUncachedInputTokens AgentName=demo-metering-agent 76.00
AgentModelUncachedInputTokens AgentName=N/A                 20.00
AgentModelOutputTokens        AgentName=demo-metering-agent 28.00
AgentModelOutputTokens        AgentName=N/A                  7.00
```

- **The agent's row** has its 76 input and 28 output tokens. This is the only Azure Monitor view
  with the agent's name.
- **`N/A`** is Step 2's call. It went to the Foundry resource's endpoint, not to an agent, and
  still appeared in this project's metrics. Our project was the resource's default project; we
  didn't test another project.
- The metrics are in preview, and `AgentModelEstimatedCost` is an estimate, not a billed charge.

## Step 5: See the requests in the logs

Request-log rows arrived 2 to 4 minutes after the calls in our runs; the guide saw up to 7.

**Portal**

1. In the Azure portal, open **Log Analytics workspaces** and select the workspace from Step 1.
2. Under **General**, select **Logs**
   ([view logs in Log Analytics](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging)).
3. Paste this query, replace the resource name, and select **Run**.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Resource =~ "<foundry-resource-name>"
| where Category in ("RequestResponse", "AzureOpenAIRequestUsage")
| extend p = parse_json(properties_s)
| project TimeGenerated, Category, OperationName, Status = ResultSignature, RequestId = tolower(CorrelationId),
    Caller = tostring(p.callerObjectId), ProjectApiCaller = tostring(p.objectId), Deployment = tostring(p.modelDeploymentName),
    InputTokens = coalesce(tolong(p.promptTokens), tolong(p.promptTokens[0])),
    OutputTokens = coalesce(tolong(p.completionTokens), tolong(p.generatedTokens[0]))
| order by TimeGenerated asc
```

**Command**

This runs the same query for the four calls you made, and labels each caller as you or the agent:

```powershell
# Your object ID in the Foundry resource's tenant: the oid claim of your access token
$claims     = (Get-Token "https://management.azure.com").Split(".")[1].Replace("-", "+").Replace("_", "/")
$claims    += "=" * ((4 - $claims.Length % 4) % 4)
$MyObjectId = ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($claims)) | ConvertFrom-Json).oid
$ids = ($CallIds | ForEach-Object { "'$($_.ToLower())'" }) -join ", "
$query = @"
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == 'MICROSOFT.COGNITIVESERVICES' and Category in ('RequestResponse', 'AzureOpenAIRequestUsage')
| where tolower(CorrelationId) in ($ids)
| extend p = parse_json(properties_s)
| project TimeGenerated, Category, OperationName, Status = ResultSignature, RequestId = tolower(CorrelationId),
    Caller = tostring(p.callerObjectId), ProjectApiCaller = tostring(p.objectId), Deployment = tostring(p.modelDeploymentName),
    InputTokens = coalesce(tolong(p.promptTokens), tolong(p.promptTokens[0])),
    OutputTokens = coalesce(tolong(p.completionTokens), tolong(p.generatedTokens[0]))
| order by TimeGenerated asc
"@
Invoke-Kql $WorkspaceId $query |
    Select-Object @{ n = "Time"; e = { ([datetime]$_.TimeGenerated).ToUniversalTime().ToString("HH:mm:ss") } }, Category, OperationName, Status,
        @{ n = "Who"; e = { $id = if ($_.Caller) { $_.Caller } else { $_.ProjectApiCaller }
                            if ($id -eq $MyObjectId) { "you" } elseif ($id -eq $AgentObjectId) { "agent" } else { $id } } },
        Deployment, InputTokens, OutputTokens, @{ n = "RequestId"; e = { $_.RequestId.Substring(0, 8) } } |
    Format-Table -AutoSize
```

The token's `oid` claim is the object ID of the user or service principal that signed in, in the
resource's tenant. That's the ID the logs record. A user has a different object ID in each tenant,
so `az ad signed-in-user show`, which reads the Azure CLI's default tenant, can return the wrong
one ([access token claims](https://learn.microsoft.com/entra/identity-platform/access-token-claims-reference#payload-claims)).

**What you should see**

```text
Time     Category                OperationName          Status Who Deployment   InputTokens OutputTokens RequestId
----     --------                -------------          ------ --- ----------   ----------- ------------ ---------
01:03:06 RequestResponse         chatcompletions_create 200    you gpt-4.1-mini          20            7 e3d0baa9
01:03:18 RequestResponse         create_response        200    you gpt-4.1-mini          24            8 42fee303
01:03:18 RequestResponse         Projects_Wildcard_Post 200    you                                       42fee303
01:03:20 RequestResponse         create_response        200    you gpt-4.1-mini          25           10 43423614
01:03:21 RequestResponse         Projects_Wildcard_Post 200    you                                       43423614
01:03:23 RequestResponse         create_response        200    you gpt-4.1-mini          27           10 047534e2
01:03:24 RequestResponse         Projects_Wildcard_Post 200    you                                       047534e2
01:04:37 AzureOpenAIRequestUsage completion                        gpt-4.1-mini          20            7 e3d0baa9
01:04:40 AzureOpenAIRequestUsage responses                         gpt-4.1-mini          27           10 047534e2
01:04:57 AzureOpenAIRequestUsage responses                         gpt-4.1-mini          24            8 42fee303
01:05:07 AzureOpenAIRequestUsage responses                         gpt-4.1-mini          25           10 43423614
```

How to read it:

| Row | What it is |
|---|---|
| `chatcompletions_create`, you, 20 / 7 | Step 2's call to the model. |
| `Projects_Wildcard_Post`, you, no tokens | Your call to the agent, on the project API. The caller is in `objectId` (the `ProjectApiCaller` column), not `callerObjectId`. |
| `create_response`, you, tokens | The model call the agent made for that request, on the agent's model deployment. Same `RequestId` as your call to the agent. Logged under **your** identity, not the agent's. |
| `AzureOpenAIRequestUsage` | The same model calls in the usage log, which adds cached and cache-write tokens for OpenAI models. |

Nothing in these rows names the agent. If you know a call went through an agent, its
`apim-request-id` ties the rows together; otherwise it looks like a Responses API call from you.

### Which agents call models under their own identity

A hosted agent runs your own code, which calls models with the agent's identity
([hosted agents](https://learn.microsoft.com/azure/foundry/agents/concepts/hosted-agents)). This
lists the project's agents whose identities appear as callers in the last 30 days:

```powershell
$agentIds = @{}
$url = "$ProjectEndpoint/agents?api-version=v1&limit=100"
do {
    $page = Invoke-RestMethod -Uri $url -Headers @{ Authorization = "Bearer $(Get-Token 'https://ai.azure.com')" }
    foreach ($a in $page.data) {
        $id = $a.versions.latest.instance_identity.principal_id
        if ($id) { $agentIds[$id] = "$($a.name) ($($a.versions.latest.definition.kind))" }
    }
    $url = "$ProjectEndpoint/agents?api-version=v1&limit=100&after=$($page.last_id)"
} while ($page.has_more)
$idList = ($agentIds.Keys | ForEach-Object { "'$_'" }) -join ", "
$query = @"
AzureDiagnostics
| where TimeGenerated > ago(30d)
| where ResourceProvider == 'MICROSOFT.COGNITIVESERVICES' and Category == 'RequestResponse'
| extend p = parse_json(properties_s)
| where isnotnull(p.promptTokens) and tostring(p.callerObjectId) in ($idList)
| summarize Requests = count(), InputTokens = sum(tolong(p.promptTokens)), OutputTokens = sum(tolong(p.completionTokens))
    by Caller = tostring(p.callerObjectId), Deployment = tostring(p.modelDeploymentName)
| order by InputTokens desc
"@
Invoke-Kql $WorkspaceId $query |
    Select-Object @{ n = "Agent"; e = { $agentIds[$_.Caller] } }, Deployment, Requests, InputTokens, OutputTokens |
    Format-Table -AutoSize
```

The agents list returns 20 agents per page by default, so the loop asks for 100 at a time and
follows `has_more`. Agents without an identity of their own are skipped: older agents share the
project's identity
([shared project identities](https://learn.microsoft.com/azure/foundry/agents/concepts/agent-identity#shared-project-identities-and-agent-applications)).

On our test project the first rows were:

```text
Agent                     Deployment      Requests InputTokens OutputTokens
-----                     ----------      -------- ----------- ------------
<hosted-agent-1> (hosted) claude-opus-5       1356    11692149       301268
<hosted-agent-1> (hosted) claude-sonnet-5     1176     7240977       353023
<hosted-agent-2> (hosted) claude-opus-5        614     5035079       121793
<hosted-agent-2> (hosted) claude-sonnet-5      435     2550611       127769
<hosted-agent-3> (hosted) <decision-model>    5009     2211524        19853
```

The project had 107 agents: 16 hosted, 86 prompt and 5 workflows. 67 had an identity of their
own: all 16 hosted agents and 51 of the prompt agents. Over 30 days, 8 of the hosted agents
appeared as model callers, in 18 rows. None of the 51 prompt agents did: their model calls are
logged under whoever called them, as in the table above.

## Step 6: See the agent's traces

Application Insights holds the only per-request record that names the agent. Tracing is off until
someone connects an Application Insights resource to the project; after that, Foundry records
traces for prompt agents, hosted agents and workflows without code changes
([tracing and data handling](https://learn.microsoft.com/azure/foundry/observability/concepts/trace-data),
[set up tracing](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-agent-setup)).

**Portal**

1. To connect Application Insights: open your project in the Foundry portal, select **Agents** in
   the left navigation, select **Traces** at the top, and then select **Connect**.
2. To see the traces: in the project, go to the **Traces** tab in your agents. Search by response
   ID, then select a trace to step through its spans.

**Command**

Find the workspace behind the project's Application Insights connection, then query it:

```powershell
$connections   = Invoke-RestMethod -Uri "$ProjectEndpoint/connections?api-version=v1" -Headers @{ Authorization = "Bearer $(Get-Token 'https://ai.azure.com')" }
$appInsightsId = ($connections.value | Where-Object type -eq "AppInsights" | Select-Object -First 1).target
$ai = $appInsightsId -split "/"
$tracesWorkspaceResourceId = az resource show --subscription $ai[2] --resource-group $ai[4] --name $ai[8] --resource-type Microsoft.Insights/components --query properties.WorkspaceResourceId --output tsv
$parts = $tracesWorkspaceResourceId -split "/"
$TracesWorkspaceId = az monitor log-analytics workspace show --subscription $parts[2] --resource-group $parts[4] --workspace-name $parts[8] --query customerId --output tsv

$traceQuery = @"
AppDependencies
| where TimeGenerated > ago(1h)
| where tostring(Properties['gen_ai.agent.name']) == '$AgentName'
| project TimeGenerated, Name, ResponseId = tostring(Properties['gen_ai.response.id']),
    InputTokens = tostring(Properties['gen_ai.usage.input_tokens']), OutputTokens = tostring(Properties['gen_ai.usage.output_tokens']),
    UserId = tostring(Properties['user.id']),
    Question = extract('"role": "user".*?"content": "([^"]*)"', 1, tostring(Properties['gen_ai.input.messages']))
| order by TimeGenerated asc
"@
Invoke-Kql $TracesWorkspaceId $traceQuery |
    Select-Object @{ n = "Time"; e = { ([datetime]$_.TimeGenerated).ToUniversalTime().ToString("HH:mm:ss") } }, Name,
        @{ n = "ResponseId"; e = { $_.ResponseId.Substring(0, 16) + "..." } }, InputTokens, OutputTokens,
        @{ n = "User"; e = { if ($_.UserId -eq $MyObjectId) { "you" } else { $_.UserId } } }, Question |
    Format-Table -AutoSize
```

**What you should see**

```text
Time     Name                               ResponseId          InputTokens OutputTokens User Question
----     ----                               ----------          ----------- ------------ ---- --------
01:03:16 invoke_agent demo-metering-agent:1 resp_0540ca06102...                          you  What is the capital of France?
01:03:16 chat gpt-4.1-mini-2025-04-14       resp_0540ca06102... 24          8            you  What is the capital of France?
01:03:19 invoke_agent demo-metering-agent:1 resp_0195c10c9b1...                          you  Name one planet in the solar system.
01:03:19 chat gpt-4.1-mini-2025-04-14       resp_0195c10c9b1... 25          10           you  Name one planet in the solar system.
01:03:22 invoke_agent demo-metering-agent:1 resp_05b3cc39f96...                          you  What colour is the sky on a clear day?
01:03:22 chat gpt-4.1-mini-2025-04-14       resp_05b3cc39f96... 27          10           you  What colour is the sky on a clear day?
```

- **Two spans per call**: `invoke_agent` (the agent, with its name and version) and `chat` (the
  model call, with the tokens). Both carry the response ID.
- **`user.id`** is the object ID of whoever called the agent.
- **The prompt and the answer are in the trace**, in `gen_ai.input.messages` and
  `gen_ai.output.messages`, and in the `AppGenAIContent` table. Anyone with Log Analytics Reader
  on that workspace can read them. To restrict that, see
  [restrict access to sensitive content](https://learn.microsoft.com/azure/foundry/observability/how-to/traces-sensitive-content)
  and [Step 7 of the guide](request-level-metering.md#step-7-control-who-can-read-the-logs).

## How agent requests are logged

| Where | Model called directly | Prompt agent | Hosted agent |
|---|---|---|---|
| Request log rows (`RequestResponse`) | One row with tokens (`chatcompletions_create`, `create_response`) | A `create_response` row with tokens on the agent's model deployment, plus a `Projects_Wildcard_Post` row without tokens | `create_response` rows with tokens on each deployment its code calls |
| Caller in the request log | You | **Whoever called the agent** | **The agent's own identity** |
| Joins to your call's `apim-request-id` | Yes | Yes, both rows | Not tested |
| Agent name in the request log | Not applicable | No | No, only its identity |
| Azure Monitor, Foundry resource | Per deployment | Per deployment, as `create_response` | Per deployment |
| Azure Monitor, project (preview) | `AgentName` `N/A`, in the default project | Per `AgentName` and `AgentVersion` | Not checked |
| Application Insights traces | Only if your own code traces | `invoke_agent` and `chat` spans, with name, tokens, user and content | Hosted agents emit traces too ([hosted agents](https://learn.microsoft.com/azure/foundry/agents/concepts/hosted-agents)) |

Practical consequences:

- **Gateway metering covers prompt agents.** If your gateway calls the agent, the agent's model
  call is logged under your gateway's identity, with your call's `apim-request-id`. The
  reconciliation queries in [Step 6 of the guide](request-level-metering.md#step-6-test-it-end-to-end)
  match it like any other call.
- **Hosted agents need their identity in your filters.** Their model calls carry the agent's
  object ID, so a query that keeps only your gateway's identity drops them.
- **Per agent, use the project metrics or the traces.** The request logs only tell you which
  deployment and which caller.

## Step 7: Clean up

Delete the agent. Deleting it also removed its agent identity in our test.

```powershell
Invoke-RestMethod -Method Delete -Uri "$ProjectEndpoint/agents/$($AgentName)?api-version=v1" -Headers @{ Authorization = "Bearer $(Get-Token 'https://ai.azure.com')" }
```

```text
object  : agent.deleted
name    : demo-metering-agent
deleted : True
```

If you created a diagnostic setting or workspace only for this demo, remove them as described in
[Remove the test setup](request-level-metering.md#remove-the-test-setup).

## What we tested

- **Run:** 2026-10-25, a Foundry resource in East US 2, its default project, a `gpt-4.1-mini`
  deployment, and a new prompt agent, with PowerShell 7.6.7 on Windows and Azure CLI 2.91.0.
  Every command on this page ran as written with the values filled in, from the setup block to
  the clean-up.
- **Another tenant:** after the run, three commands were changed so they also work when the
  Foundry resource isn't in the Azure CLI's default tenant: the metrics command, the object-ID
  lookup and the Application Insights lookup. We re-ran all three on the same resource, with the
  same output, and the first two in a second tenant.
- **Logs and metrics:** the resource's diagnostic setting sent `allLogs` to a Log Analytics
  workspace; the project had Application Insights connected.
- **Earlier run, same day:** the same four calls with a second agent gave the same rows, metrics
  and spans.
- **Hosted agents:** from 30 days of the same resource's logs, not from new calls.
- **Not tested:** the portal clicks, which come from Microsoft Learn; Azure Cloud Shell; calls
  from the playgrounds; agents with tools; a project that isn't the resource's default.
