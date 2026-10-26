# Foundry AI Gateway compared with your own gateway

What Microsoft Foundry's AI Gateway records about each request, what changes when you turn on
diagnostic logging, and how that compares with the approach in
[Request-level metering](request-level-metering.md), where your own API gateway calls Foundry
and joins its records to Foundry's logs.

> The tests on this page ran on 2026-10-25 (UTC) in a sandbox subscription in East US 2; anything
> we didn't test is labelled with its Learn source. The resources are still deployed for demos; see
> [What's deployed](#whats-deployed). Times are UTC. No customer data was used.

## The short answer

- **What it is.** Foundry's AI Gateway is an Azure API Management (APIM) instance that Foundry
  creates and links to a Foundry resource
  ([Configure AI Gateway](https://learn.microsoft.com/azure/foundry/configuration/enable-ai-api-management-gateway-portal)).
  Each project gets its own key. Clients call the gateway with that key, and the gateway calls
  Foundry with its own managed identity. Its main feature is token limits per project and model
  deployment.
- **Without diagnostic logging, nothing is recorded per request.** You get counts: requests by
  response code at the gateway, and tokens per deployment at Foundry. None of them says which key
  or which user made a call.
- **With diagnostic logging,** the gateway logs one row per request with the project's key and
  the response code, and its LLM log adds the tokens of model calls. It logged no tokens for
  calls to agents; Foundry's logs have those, and the gateway can record the ID that joins the
  two. Foundry's own request logs show **every** call that went through the gateway under one
  identity: the gateway's.
- **The main difference is who a call is attributed to.** The AI Gateway knows which project's
  key made a call. Your own gateway knows which end user made it. As the portal sets it up, the
  AI Gateway accepts only project keys: an Entra token on its own was rejected. It never sees an
  end user unless the client sends one.
- **They combine.** The AI Gateway passes Foundry's `apim-request-id` back to the caller
  unchanged, so a gateway of your own in front of it can still join its records to Foundry's
  logs.

## Two products called AI Gateway

| | Foundry AI Gateway (tested here) | API Management AI Gateway tier (preview) |
|---|---|---|
| Where you set it up | Foundry portal, **Manage** > **AI Gateway** | Its own portal and the Azure resource `Microsoft.ApiManagement/aigateways` |
| What it runs on | An API Management v2 instance. **Create new** creates Basic v2 | A dedicated AI Gateway resource |
| Regions | API Management v2 regions | East US 2 and Sweden Central during the preview |
| Price | API Management pricing: Basic v2 lists at $150.01 a month | To be announced |

Sources: [Configure AI Gateway](https://learn.microsoft.com/azure/foundry/configuration/enable-ai-api-management-gateway-portal),
[AI Gateway tier overview](https://learn.microsoft.com/azure/api-management/ai-gateway-overview),
[API Management pricing](https://azure.microsoft.com/pricing/details/api-management/).

## What the Foundry AI Gateway sets up

We created the gateway from the Foundry portal: **Manage** > **AI Gateway** > **Add AI Gateway**,
selected the Foundry resource, kept **Create new** and named it `apim-gateway-demo`. The dialog didn't
ask for a region, and API Management reported **Succeeded** a few minutes later. We then read back
everything it had created:

| What | What we found |
|---|---|
| API Management instance | `apim-gateway-demo`, Basic v2, with a system-assigned managed identity, in East US 2: the Foundry resource's region |
| Access to Foundry | The managed identity was given **Cognitive Services User** on the Foundry resource |
| One API for the whole resource | Path `/foundry-gateway-demo`. Every method and every path (`/*`) is forwarded to the Foundry resource's endpoint, so model, agent and project APIs all work through it |
| How clients authenticate | An API Management subscription key in the `api-key` header. Nothing else: an Entra token with no key got `401 Access denied due to missing subscription key` |
| How the gateway authenticates to Foundry | Its managed identity, token audience `https://ai.azure.com/` |
| Per project | An API Management **product** and **subscription** (the project's key), and an Azure resource link from the project to the product. The portal shows the project as **Enabled** |
| Token limits | An `llm-token-limit` policy on the API, counted per project product and model deployment. The values live in each project's product policy |
| Logging | An Azure Monitor logger with LLM logging off, and no diagnostic setting. Nothing is logged until you add one |

The API policy that enforces the limits, shortened:

```xml
<set-backend-service id="apim-generated-policy" backend-id="foundry-gateway-demo" />
<choose>
  <when condition="@(context.Variables.ContainsKey(&quot;tokenlimit-&quot;+(string)context.Request.Foundry.Deployment) || ...)">
    <set-variable name="deploymentName" value="@((string)context.Request.Foundry.Deployment)" />
    <set-variable name="counterKey" value="@(&quot;product/&quot;+ context.Product?.Id + &quot;/deployment/&quot; + (string)context.Variables[&quot;deploymentName&quot;])" />
    ...
    <llm-token-limit counter-key="@((string)context.Variables[&quot;counterKey&quot;])" tokens-per-minute="..." estimate-prompt-tokens="false" />
```

Setting a limit of 200 tokens per minute for one project and deployment in the portal added this
to that project's product policy:

```xml
<set-variable name="tokenlimit-gpt-4.1-mini" value="200" />
```

## What you can see at each stage

We used one Foundry resource with two model deployments (`gpt-4.1-mini` and
`Llama-3.3-70B-Instruct`), two projects (`proj-team-a`, `proj-team-b`) and a prompt agent in each.
At every stage we made the same kinds of calls: direct to Foundry with an Entra token, and
through the gateway with each project's key, from two demo users.

### Stage 1: No gateway, no logging

The caller sees the answer, the token counts in the response body, and response headers that
include Foundry's `apim-request-id`. Azure has only metrics. Three calls to each model gave:

```text
Metric        Dimensions                                  Total
------        ----------                                  -----
InputTokens   modeldeploymentname=gpt-4.1-mini            49.00
InputTokens   modeldeploymentname=Llama-3.3-70B-Instruct 133.00
ModelRequests modeldeploymentname=gpt-4.1-mini             3.00
ModelRequests modeldeploymentname=Llama-3.3-70B-Instruct   3.00
OutputTokens  modeldeploymentname=gpt-4.1-mini            17.00
OutputTokens  modeldeploymentname=Llama-3.3-70B-Instruct  18.00
```

The totals match the six responses exactly, but nothing says who made each call.

The project metrics (preview) do split tokens by project and agent, but not reliably by team.
Every `gpt-4.1-mini` call to the resource's own endpoint was counted under `proj-team-a`, the
resource's default project, as `AgentName=N/A`. That included Team B's calls later on. The Llama
calls didn't appear in the project metrics at all.

### Stage 2: Gateway on, no logging

Calls through the gateway returned the same answers and token counts. The response headers were
the same as on a direct call: the gateway passed through Foundry's `apim-request-id`, `x-ms-region`
and `x-ratelimit-*` headers, added none of its own, and dropped only `Server`.

The gateway's own `Requests` metric can be split only by these dimensions, listed by
`az monitor metrics list-definitions`. There's none for the project, the key, the deployment or
tokens:

```text
Requests: Location, Hostname, LastErrorReason, BackendResponseCode, GatewayResponseCode, BackendResponseCodeCategory, GatewayResponseCodeCategory, ApiId
```

Foundry's metrics have no caller dimension either, so they can't separate gateway calls from
direct ones. At this stage the only per-request record is whatever the client keeps.

### Stage 3: Diagnostic logging on

We added three things, all sending to one Log Analytics workspace:

| Setting | Where | Writes to |
|---|---|---|
| Diagnostic setting with `RequestResponse` and `AzureOpenAIRequestUsage` | Foundry resource | `AzureDiagnostics` (the guide's approach) |
| Diagnostic setting with **Logs related to ApiManagement Gateway** and **Logs related to generative AI gateway**, resource-specific | API Management | `ApiManagementGatewayLogs`, `ApiManagementGatewayLlmLog` |
| **Log LLM messages** with prompts and completions; also log three of Foundry's response headers (`apim-request-id`, `x-ms-region`, `x-ms-served-model`) and two request headers (`x-demo-user`, `User-Agent`) | API Management's Azure Monitor diagnostic | The same two tables |

Learn documents these settings in
[Set up logging for language model APIs](https://learn.microsoft.com/azure/api-management/api-management-howto-llm-logs)
and [Monitor API Management](https://learn.microsoft.com/azure/api-management/monitor-api-management#modify-api-logging-settings).

**Foundry's request logs.** Every call that went through the gateway is logged under the
gateway's managed identity. That includes both projects' calls, from both demo users, and the
model calls made by both agents. Summed from 02:45 to 03:40:

```text
Caller                      Requests InputTokens OutputTokens
------                      -------- ----------- ------------
me (Entra user, direct)           16         540           83
AI Gateway managed identity      111        2759          978
```

No field in these rows names the project, the gateway key or the end user, and `CallerIPAddress`
was empty. From Foundry's side, the gateway is a single caller.

**The gateway's logs.** These took 26 minutes to start: the first logged request was at 03:21,
and we'd created the diagnostic setting at 02:55. That's within Learn's warning that a new
workspace "can take up to 2 hours to start receiving data"
([Monitor API Management](https://learn.microsoft.com/azure/api-management/monitor-api-management)).
The 119 gateway calls we made before 03:21 weren't logged. All 62 we made from then on were,
starting with two calls we made with an Entra token and no key.

Each request gets one row in `ApiManagementGatewayLogs`. A chat call gets three rows in
`ApiManagementGatewayLlmLog`, sharing its `CorrelationId`: the tokens, the prompt and the answer.
Joined into one row per request, a selection of the rows:

```text
Time     Project     DemoUser Path                                          ResponseCode LastErrorReason          Deployment             PromptTokens CompletionTokens
----     -------     -------- ----                                          ------------ ---------------          ----------             ------------ ----------------
03:21:47                      /openai/v1/chat/completions                            401 SubscriptionKeyNotFound  gpt-4.1-mini                      0                0
03:26:27 proj-team-b alice    /openai/v1/chat/completions                            200                          gpt-4.1-mini                     24                1
03:26:28 proj-team-a alice    /openai/v1/chat/completions                            200                          gpt-4.1-mini                     24                1
03:26:31 proj-team-b alice    /openai/v1/chat/completions                            200                          Llama-3.3-70B-Instruct           52                4
03:26:42 proj-team-a alice    /api/projects/proj-team-a/openai/v1/responses          200                                                            0                0
03:26:54 proj-team-a mallory  /api/projects/proj-team-b/openai/v1/responses          200                                                            0                0
03:27:10 proj-team-b carol    /openai/v1/chat/completions                            200                          gpt-4.1-mini                     20                2
03:27:11 proj-team-b carol    /openai/v1/chat/completions                            429 OpenAITokenLimitExceeded                                   0                0
```

Here's what the gateway records about each request:

- **The project.** `ProductId` and `ApimSubscriptionId` both name the project whose key was used,
  for example `foundry-gateway-demo-proj-team-b-ai-<suffix>`.
- **Tokens, deployment and model version** for chat calls. For all 44 chat calls the gateway
  logged, the tokens matched Foundry's own logs exactly, and they matched the response bodies.
- **Calls it rejected,** with the reason: `SubscriptionKeyNotFound` for a call without a key, and
  `OpenAITokenLimitExceeded` for a throttled one. Foundry never sees these calls.
- **No tokens for agent calls.** The LLM log stored only the agent's input text, with 0 tokens
  and no deployment. It didn't record the agent's name either.
- **No end user.** `UserId` is empty. The `DemoUser` column is a request header we chose to log
  (`x-demo-user`), so it's only what the client claimed.
- **Foundry's `apim-request-id`,** because we logged that backend response header. This links each
  gateway row to Foundry's own log row:

```kusto
let llm = ApiManagementGatewayLlmLog
    | summarize GatewayIn = max(PromptTokens), GatewayOut = max(CompletionTokens) by CorrelationId;
let foundry = AzureDiagnostics
    | where Category == "RequestResponse"
    | extend p = parse_json(properties_s)
    | where isnotnull(p.promptTokens)
    | project FoundryRequestId = tolower(CorrelationId), FoundryIn = tolong(p.promptTokens), FoundryOut = tolong(p.completionTokens);
ApiManagementGatewayLogs
| where ResponseCode == 200
| extend Project = extract(@"-(proj-[a-z-]+?)-ai-", 1, ProductId),
    FoundryRequestId = tolower(tostring(BackendResponseHeaders["apim-request-id"]))
| join kind=leftouter llm on CorrelationId
| join kind=leftouter foundry on FoundryRequestId
| summarize Requests = count(), GatewayInputTokens = sum(GatewayIn), GatewayOutputTokens = sum(GatewayOut),
    FoundryInputTokens = sum(FoundryIn), FoundryOutputTokens = sum(FoundryOut) by Project
| order by Project asc
```

The Foundry columns include the agent calls' tokens, which the gateway's LLM log missed. Every
successful call the gateway had logged by 03:47, including the demo commands below:

```text
Project     Requests GatewayInputTokens GatewayOutputTokens FoundryInputTokens FoundryOutputTokens
-------     -------- ------------------ ------------------- ------------------ -------------------
proj-team-a        9                221                 194                280                 204
proj-team-b       38                701                 581                730                 589
```

Logging that header takes one change to the gateway's Azure Monitor diagnostic. We made it with
the `diagnostics/azuremonitor` REST API: `backend.response.headers` set to `apim-request-id`. In
the portal, it's the API's **Settings** > **Diagnostic Logs** > **Azure Monitor**.

### Stage 4: Token limits per project

In the portal, open the gateway, then **Token management** > **Limits**. Each row is a project
and a model deployment. We set 200 tokens per minute for `proj-team-b` on `gpt-4.1-mini` and left
everything else unlimited. Then we sent quick bursts of calls of about 22 tokens each:

| Burst | Key | Calls | 200 | 429 |
|---|---|---|---|---|
| Chat, deployment in the URL (`/openai/deployments/gpt-4.1-mini/...`) | Team B | 15 | 9 | 6 |
| Chat, deployment in the body (`/openai/v1/chat/completions`) | Team B | 15 | 7 | 8 |
| Same, a later run | Team B | 15 | 11 | 4 |
| Team B until throttled, then Team A, then Team B again, about 83 tokens a call | B, A, B | 5, 3, 1 | 3, 3, 0 | 2, 0, 1 |
| Team B's agent on `gpt-4.1-mini` | Team B | 12 | 12 | 0 |

A throttled call got this from the gateway, with a `Retry-After` header:

```text
{ "statusCode": 429, "message": "Token limit is exceeded. Try again in 2 seconds." }
```

What this shows:

- **The limit is per project.** In the fourth burst, Team A's calls to the same deployment
  succeeded in the seconds between Team B's 429s.
- **It isn't a per-minute window.** API Management v2 tiers use a token bucket
  ([llm-token-limit](https://learn.microsoft.com/azure/api-management/llm-token-limit-policy)), so
  a burst can spend a full minute's tokens at once and then gets tokens back steadily. A bucket
  of 200 that refills at 200 a minute predicted 93 of our 95 Team B chat calls. That includes
  two bursts of 224 and 217 tokens, each sent in about 10 seconds, that were never limited.
- **Throttled calls exist only at the gateway.** They have no `apim-request-id`, because they
  never reached Foundry. Foundry's metrics and logs don't show them. The gateway's metrics do;
  from 02:45 to 03:40:

  ```text
  BackendResponseCode=200, GatewayResponseCode=200, LastErrorReason=None total=152
  BackendResponseCode=0, GatewayResponseCode=429, LastErrorReason=OpenAITokenLimitExceeded total=31
  BackendResponseCode=404, GatewayResponseCode=404, LastErrorReason=None total=3
  BackendResponseCode=0, GatewayResponseCode=401, LastErrorReason=SubscriptionKeyNotFound total=3
  BackendResponseCode=0, GatewayResponseCode=401, LastErrorReason=SubscriptionKeyInvalid total=1
  ```

- **Agent calls weren't limited.** Team B's agent spent 371 tokens on `gpt-4.1-mini` in about 15
  seconds with no 429. A call to an agent names the agent, not the deployment, and the policy
  only matches deployments. The portal says agent limits "can be set within the project"; we
  didn't test those.

### Stage 5: Agents and other projects through the gateway

A project's key called its own prompt agent through the gateway at
`/api/projects/<project>/openai/v1/responses`. In Foundry's logs, the agent's model call carried
the gateway's identity, because the gateway made the call to the agent. The walkthrough found the
same: a prompt agent's model call is logged under whoever called the agent
([How agent requests are logged](demo-walkthrough.md#how-agent-requests-are-logged)).

**A project's key isn't limited to its own project.** Team A's key invoked Team B's agent through
the gateway and got `200`. It could also call the resource-level `/openai/v1/models` API. The
gateway forwards every path with its own identity, which has access to the whole Foundry
resource. Each source then attributes that one call differently:

| Source | Attributed the call to |
|---|---|
| Gateway logs | Team A, whose key made the call |
| Foundry request logs | The gateway's identity, calling `proj-team-b`'s API |
| Project metrics (preview) | `proj-team-b`, agent `team-b-helper` |

If projects must not reach each other's agents, add your own policy or use separate Foundry
resources; Learn suggests separate resources for strict isolation
([Configure AI Gateway](https://learn.microsoft.com/azure/foundry/configuration/enable-ai-api-management-gateway-portal#use-ai-gateway-with-multiple-projects)).

## How the two approaches compare

"Your gateway" means the approach in [Request-level metering](request-level-metering.md): your
own gateway authenticates end users, calls Foundry, records `apim-request-id`, and joins that
record to Foundry's request logs.

| Level | Foundry AI Gateway | Your own gateway |
|---|---|---|
| **Request** | One gateway log row per request, including requests it rejects (401, 429). Foundry's `apim-request-id` only if you log that backend header | Your record per request, joined to Foundry's log row on `apim-request-id`. Requests your gateway rejects are only in your records |
| **End user** | **Not known.** Clients authenticate with a project key. A user ID only appears if the client sends one and you log it, and then it's whatever the client claims | **Known.** Your gateway authenticates each user |
| **Calling app or team** | The key. One key per project | Whatever your gateway authenticates |
| **Project** | **Yes**, for gateway traffic: the product and key in each row. It's the project whose key was used, not necessarily the project whose agent ran | Not in Foundry's request logs. Use the `project` cost tag and project metrics (preview), or record it yourself |
| **Agent** | The URL shows the project, not the agent. The agent's name is in the request body, and the LLM log kept only the input text | Project metrics (preview) per agent, and the agent's traces |
| **Model and deployment** | LLM log: `DeploymentName` and `ModelName`, for model calls | Foundry logs: `modelDeploymentName`, `modelName` |
| **Tokens per request** | LLM log: `PromptTokens`, `CompletionTokens`, once LLM logging is on. Agent calls logged 0: join to Foundry's logs for those | Foundry logs, plus the usage your gateway reads from each response |
| **Foundry resource** | Each resource links to one gateway, shared by all its projects | Foundry logs: `Resource` |
| **Azure subscription** | To reuse an existing API Management instance, it must be in the same tenant and subscription as the Foundry resource. The one the portal creates goes in the Foundry resource's resource group | Any. Send logs from many resources and subscriptions to one workspace |
| **Region** | The gateway log's `Region` is the gateway's. Foundry's region only if you log its `x-ms-region` response header | Foundry's region |
| **Throttled requests** | Logged at the gateway with the reason `OpenAITokenLimitExceeded`. Foundry never sees them | Your own throttling, in your own records. Foundry's own 429s are in its logs |
| **Limits** | Built in: tokens per minute and token quotas per project and deployment. Not applied to agent calls in our test | Whatever you build |
| **Prompts and responses** | Optional, in the LLM log. Messages over 32 KB are split across entries | Not in Foundry's request logs |
| **Cost** | API Management: Basic v2 lists at $150.01 a month, plus log ingestion | Your gateway, plus log ingestion |

### When to use which

- **Chargeback per team or project:** the AI Gateway gives you this without writing code, as
  long as each team calls with its own project's key and you turn on its logs. For agent calls,
  join to Foundry's logs to get the tokens.
- **Chargeback per end user:** you still need a gateway that authenticates users. Put it in front
  of the AI Gateway, record the user and `apim-request-id`, and join to Foundry's logs as in the
  guide. The AI Gateway's 429s won't be in Foundry's logs, so record those in your gateway too.
- **One source for both:** an untested idea. Have each client send a user ID to the AI Gateway
  and record it per request. Learn's example of the `llm-emit-token-metric` policy adds a
  `User ID` dimension from an `x-user-id` header
  ([AI gateway capabilities](https://learn.microsoft.com/azure/api-management/genai-gateway-capabilities#observability-and-governance)).
  A header is only what the client claims, so the user ID should come from a token the gateway
  validates, not a plain header.

## Surprises, and where the docs differ

- **The existing project was added to the gateway automatically.** Learn says existing projects
  must be added manually. `proj-team-a`, created before the gateway, showed **Enabled** straight
  away.
- **A project created after the gateway wasn't.** Learn says new projects have the gateway by
  default. `proj-team-b`, created with the Azure CLI after the gateway, showed **Disabled** until
  we selected **Add project to gateway**. Projects created in the portal may behave differently;
  we didn't test that.
- **The menu item was missing at first.** The **Manage** menu didn't list **AI Gateway** until we
  opened the page directly at `.../manage/gateway`; after that it appeared.
- **"Free for the first 100,000 API requests"** appears in the portal. The API Management
  pricing page doesn't mention it. Its Basic v2 entry lists $150.01 a month with 10 million
  requests included.
- **Logging started late, and nothing was backfilled.** The first logged Foundry request was 30
  minutes after we created the resource, and the first logged gateway request 26 minutes after we
  created the gateway's diagnostic setting. Calls made before then were never logged. For API
  Management, Learn warns that a new workspace can take up to 2 hours. Set everything up well
  before a demo.
- **Azure Policy added a diagnostic setting of its own.** In our sandbox, Azure Policy added one to
  the new Foundry resource about ten minutes after it was created, sending its logs to a
  governance workspace. Check for such settings before you assume a resource has no logging.

## Demo it

1. **Show the gateway.** In the Foundry portal, open project `proj-team-a`, then **Manage** >
   **AI Gateway** > `apim-gateway-demo`. **Projects** shows both projects as **Enabled**.
   **Token management** shows Team B's limit of 200 on `gpt-4.1-mini`.

2. **Get Team B's key.** Each project's key is an API Management subscription:

   ```powershell
   $SubscriptionId = "<subscription-id>"
   $ResourceGroup  = "<resource-group>"
   $Gateway        = "https://<apim-name>.azure-api.net/<foundry-resource-name>"
   $apimId = az apim show --subscription $SubscriptionId --resource-group $ResourceGroup --name <apim-name> --query id --output tsv
   $keys   = az rest --method get --url "https://management.azure.com$apimId/subscriptions?api-version=2024-05-01" | ConvertFrom-Json
   $name   = ($keys.value | Where-Object name -like "*-proj-team-b-*").name
   $key    = (az rest --method post --url "https://management.azure.com$apimId/subscriptions/$name/listSecrets?api-version=2024-05-01" | ConvertFrom-Json).primaryKey
   ```

3. **Call the model through the gateway until the limit trips:**

   ```powershell
   $body = @{ model = "gpt-4.1-mini"; messages = @(@{ role = "user"; content = "List five planets, with one short fact about each." }); max_tokens = 60 } | ConvertTo-Json -Depth 5
   foreach ($i in 1..6) {
       try {
           $r = Invoke-WebRequest -Method Post -Uri "$Gateway/openai/v1/chat/completions" -ContentType "application/json" -Body $body `
               -Headers @{ "api-key" = $key; "x-demo-user" = "alice" }
           "{0,2}: {1} apim-request-id={2} tokens={3}" -f $i, $r.StatusCode, $r.Headers["apim-request-id"][0], ($r.Content | ConvertFrom-Json).usage.total_tokens
       } catch {
           "{0,2}: {1} {2}" -f $i, $_.Exception.Response.StatusCode.value__, ($_.ErrorDetails.Message -replace "\s+", " ")
       }
   }
   ```

   ```text
    1: 200 apim-request-id=f752690d-0aaa-496f-b2ca-f66eddbc5247 tokens=78
    2: 200 apim-request-id=bdc14aec-be17-4ef3-bd05-eedbc9eed1af tokens=78
    3: 200 apim-request-id=9db4664c-e322-4ac4-b2de-9c03f8eef19e tokens=78
    4: 429  { "statusCode": 429, "message": "Token limit is exceeded. Try again in 20 seconds." }
    5: 429  { "statusCode": 429, "message": "Token limit is exceeded. Try again in 19 seconds." }
    6: 429  { "statusCode": 429, "message": "Token limit is exceeded. Try again in 19 seconds." }
   ```

   Run it again with `*-proj-team-a-*` in step 2: Team A has no limit, so all six succeed.

4. **Show the gateway's metrics.** In the Azure portal, open the API Management instance > **Monitoring** >
   **Metrics**, select **Requests**, and split by **Gateway Response Code**. The 429s appear here
   and nowhere in Foundry.

5. **Show one row per request.** Open the gateway's Log Analytics workspace > **Logs** and run:

   ```kusto
   let llm = ApiManagementGatewayLlmLog
       | summarize PromptTokens = max(PromptTokens), CompletionTokens = max(CompletionTokens),
           Deployment = take_anyif(DeploymentName, isnotempty(DeploymentName)) by CorrelationId;
   ApiManagementGatewayLogs
   | where TimeGenerated > ago(1h)
   | extend Project = extract(@"-(proj-[a-z-]+?)-ai-", 1, ProductId), DemoUser = tostring(RequestHeaders["x-demo-user"])
   | join kind=leftouter llm on CorrelationId
   | project TimeGenerated, Project, DemoUser, Url, ResponseCode, LastErrorReason, Deployment, PromptTokens, CompletionTokens
   | order by TimeGenerated desc
   ```

   Then run the join in [Stage 3](#stage-3-diagnostic-logging-on) for tokens per project. Logs
   arrive a few minutes after the calls.

## What's deployed

Everything was in one resource group in East US 2:

| Resource | What it is | What it costs while idle |
|---|---|---|
| `apim-gateway-demo` | The AI Gateway: API Management Basic v2 | $0.20548 an hour, about $150 a month (Azure Retail Prices API, East US 2) |
| `foundry-gateway-demo` | Foundry resource with `gpt-4.1-mini` and `Llama-3.3-70B-Instruct` (Global Standard), projects `proj-team-a` and `proj-team-b`, agents `team-a-helper` and `team-b-helper` | Nothing: Global Standard deployments are billed per token |
| `law-gateway-demo` | Log Analytics workspace, 30-day retention | Per GB ingested |
| `diag-foundry-to-law`, `diag-apim-to-law` | The diagnostic settings from Stage 3 | Included in log ingestion |
| `diag-apim-to-existing-law` | A second copy of the gateway's logs, sent to an older workspace to see if it received them sooner. It hadn't received any 12 minutes later | Included in log ingestion |

The Foundry resource also has a diagnostic setting that Azure Policy added; we didn't create it.

To remove it all when you're done, delete API Management first, since it's the only resource
billed by the hour:

```powershell
az apim delete --subscription <subscription-id> --resource-group <resource-group> --name apim-gateway-demo --yes
az cognitiveservices account delete --subscription <subscription-id> --resource-group <resource-group> --name foundry-gateway-demo
az cognitiveservices account purge --subscription <subscription-id> --resource-group <resource-group> --name foundry-gateway-demo --location eastus2
az monitor log-analytics workspace delete --subscription <subscription-id> --resource-group <resource-group> --workspace-name law-gateway-demo --force --yes
```

We haven't run these commands.

## What we tested

- **When and where:** 2026-10-25, 02:30 to 03:40 UTC, one subscription, East US 2. PowerShell 7.6
  and Azure CLI 2.91.0 on Windows. The gateway, the second project's gateway access and the token
  limit were set in the Foundry portal; everything else by command or REST.
- **Calls:** 181 recorded calls in 19 batches, plus 39 more while we checked access and the demo
  commands. They covered:
  - chat completions on both models, with the deployment in the URL and in the body
  - Responses API calls to two prompt agents, with `store` set to false
  - direct calls and calls through the gateway, for two projects and five demo users
- **Not tested:** streaming; token quotas (the `403` response); agent limits set inside a
  project; hosted agents; the AI Gateway tier; a gateway in front of more than one Foundry
  resource; projects created in the portal after the gateway.

## Sources

- *Live test*, 2026-10-25: the resources in [What's deployed](#whats-deployed).
- [Configure AI Gateway in your Foundry resources](https://learn.microsoft.com/azure/foundry/configuration/enable-ai-api-management-gateway-portal) (2026-08-03)
- [Enforce token limits for models](https://learn.microsoft.com/azure/foundry/control-plane/how-to-enforce-limits-models) (2026-07-15)
- [Set up logging for language model APIs](https://learn.microsoft.com/azure/api-management/api-management-howto-llm-logs)
- [Monitor API Management](https://learn.microsoft.com/azure/api-management/monitor-api-management): log settings and the delay for a new workspace
- [AI gateway capabilities in API Management](https://learn.microsoft.com/azure/api-management/genai-gateway-capabilities)
- [llm-token-limit policy](https://learn.microsoft.com/azure/api-management/llm-token-limit-policy)
- [ApiManagementGatewayLogs](https://learn.microsoft.com/azure/azure-monitor/reference/tables/apimanagementgatewaylogs) and [ApiManagementGatewayLlmLog](https://learn.microsoft.com/azure/azure-monitor/reference/tables/apimanagementgatewayllmlog) table references
- [AI Gateway tier (preview) overview](https://learn.microsoft.com/azure/api-management/ai-gateway-overview)
- [API Management pricing](https://azure.microsoft.com/pricing/details/api-management/)
