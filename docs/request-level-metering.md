# Request-level metering for Microsoft Foundry behind your own API gateway

This guide sets up per-request usage tracking for Microsoft Foundry when your applications reach
Foundry through **your own API gateway** (not Azure API Management). It assumes no prior
knowledge of Azure Monitor: every step has portal clicks and a tested command.

When you finish, you can answer three questions for any model call:

- **Who** made it (from your gateway's records).
- **What it used**: deployment, status, latency, input, output and cached tokens (from Foundry and your gateway).
- **Whether the two sources agree** (a reconciliation query joins them on one request ID).

> Tested end to end on 2026-10-23 against a Foundry resource in East US 2, with models from
> OpenAI, Anthropic, xAI, DeepSeek, Meta, Mistral AI, Cohere and Microsoft, and again on
> 2026-10-24 in a second tenant. See
> [What we tested](#what-we-tested). Azure changes; re-run [Step 6](#step-6-test-it-end-to-end)
> in your own environment before relying on it.

## The short answer

Your gateway is the **meter of record**. Foundry's own logs are an **independent check** on it,
matched per call on the `apim-request-id` header that Foundry returns. Your apps don't change,
you don't need API Management, and the only change on the Foundry side is one diagnostic
setting.

| # | Who | What | Where |
|---|---|---|---|
| 1 | Azure admin | Check the existing diagnostic settings, and that the gateway's identity can call Foundry. Azure Policy may already send logs somewhere. | [Step 1](#step-1-check-whats-already-configured) |
| 2 | Azure admin | Create a Log Analytics workspace used only for these logs. | [Step 2](#step-2-create-a-dedicated-log-analytics-workspace) |
| 3 | Azure admin | Add one diagnostic setting per Foundry resource with exactly two categories: **Request and Response Logs** and **Azure OpenAI Request Usage**. | [Step 3](#step-3-turn-on-the-diagnostic-setting) |
| 4 | Gateway team | For every call, record `apim-request-id`, the end user, deployment, status, latency, the model that answered, the service tier and the token counts from the response. | [Step 5](#step-5-change-your-gateway) |
| 5 | Metering team | Run the per-request and reconciliation queries daily, and look into any call marked **Tokens differ**. | [Step 6](#step-6-test-it-end-to-end) |
| 6 | Finance or metering team | Optionally, compare totals with Cost Management: once by hand, or every day with the [billing audit](billing-audit.md). | [Audit](#optional-audit-the-totals-against-cost-management) |
| 7 | Security | Give **Log Analytics Reader** on the workspace to the metering team only. | [Step 7](#step-7-control-who-can-read-the-logs) |

What to tell stakeholders:

- **Bill from the gateway records, not the logs.** The logs miss some calls:
  - calls rejected before a model runs (401 bad token, 404 unknown deployment);
  - `model-router` calls, which are logged under a different ID;
  - an occasional call that never arrives.

  A new diagnostic setting can also take up to two hours to start delivering (Step 4).
- **Where a call is logged, its tokens matched the gateway's count exactly**, for all eight
  providers we tested.
- **The logs never show the end user or the prompt.** Every row carries the gateway's identity,
  so per-user attribution comes from the gateway. Prompt text, if you keep it, lives only in your
  gateway's store ([Logging prompts and responses](#logging-prompts-and-responses)).
- **The totals match the bill, with one exception.** In a 28-day audit, OpenAI tokens from the
  logs, priced at list price, matched Cost Management within 0.02% from the day the logs began
  recording cache writes (2026-10-17). Azure Monitor's token totals matched within 0.6%
  throughout. Claude is billed separately through Azure Marketplace, and one Claude deployment
  billed 14% more than its tokens explain.
- **Discounts change prices, not token counts.** Our test subscription pays list price. With
  negotiated prices, Batch, Flex or a Claude private offer, compare token counts first, then
  price them at your own rates. Provisioned throughput, with or without a reservation, bills per
  hour instead of per token
  ([How discounts change the numbers](#how-discounts-change-the-numbers)).
- **Cost:** about $2.20 to $4.40 per million requests for Log Analytics at the East US 2 list
  price, before commitment tiers or negotiated discounts ([Cost](#cost)).

Rejected alternatives:

- **Rejected: Foundry's logs as the billing ledger**, because they miss the calls listed above.
- **Rejected: passing the end user to Foundry** in `user`, `metadata.user_id` or
  `x-ms-client-request-id`, because none of them reached any log table.
- **Rejected: calling Foundry with each end user's own sign-in** so the logs show the user,
  because every user would need a role on the Foundry resource. That suits only your own
  employees, and we didn't test it.
- **Rejected: the `allLogs` category group or `AllMetrics`**, because they add cost and nothing
  useful for metering.
- **Rejected: moving to Azure API Management or Foundry's AI Gateway**, because Foundry returns
  `apim-request-id` without them.
- **Rejected: Foundry as the store for prompts** (Responses API storage or stored completions),
  because stored responses can only be fetched one at a time by ID, and stored completions are
  documented as retired.

## How it works

![Request-level metering flow: app, your API gateway, Microsoft Foundry, diagnostic setting, Log Analytics workspace, join on apim-request-id](images/request-level-metering-flow.png)

1. An app or user calls **your gateway**. Only the gateway knows who the end user is.
2. The gateway calls Foundry with **one Microsoft Entra ID identity** (for example a managed identity).
3. Foundry answers. **Every response carries an `apim-request-id` header**, including errors
   (400, 401, 404, 429), and the response body carries the token counts.
4. The gateway writes **one record per call** to your own store: end user, deployment, status,
   latency, `apim-request-id` and tokens. This is the only place the end user's identity exists.
5. A **diagnostic setting** on the Foundry resource sends two log categories to a **Log Analytics
   workspace**, into the table `AzureDiagnostics`. They hold metadata and token counts, never
   prompt or response text.
6. You **join** the two on `apim-request-id` = `CorrelationId`.
7. You decide **who can read** the workspace.

The diagram source is [images/request-level-metering-flow.drawio](images/request-level-metering-flow.drawio).

### Who holds what

| Information | Foundry diagnostic logs | Your gateway record |
|---|---|---|
| End user's identity | **No.** Only the gateway's identity (`callerObjectId`) | **Yes** |
| Prompt and response text | **Never** | Optional (your choice) |
| Input and output tokens | Yes, every provider we tested | Yes, from the response body |
| Cached input tokens | OpenAI models only | Yes, where the provider reports them |
| Reasoning tokens | No separate field. OpenAI models count them inside output tokens; xAI's aren't in the logs at all | Yes, from the response body |
| Service tier (Standard, Flex or Priority), which sets the price | **No.** Only Azure Monitor metrics split tokens by tier | Yes, from `service_tier` in the response |
| Calls rejected before a model ran (bad token 401, unknown deployment 404) | **Not logged** | Yes |
| `model-router` calls | Logged under a **different** ID; can't be joined | Yes |
| Delay before you can query it | 1.5 to 5.5 minutes per call once logs are flowing; a new setting can take much longer to start (Step 4) | Immediate |

The gateway record is your source of truth. Foundry's logs are an independent check on it.

## Before you start

### Roles

| Who | Needs | Scope |
|---|---|---|
| Person doing the setup | **Owner** or **Contributor** (we tested with Owner). Microsoft documents **Monitoring Contributor** for creating diagnostic settings and **Log Analytics Contributor** for creating a workspace. | Foundry resource, and the resource group for the workspace |
| Your gateway's identity | **Foundry User** (we tested with this role) | Foundry resource |
| People who read the logs | **Log Analytics Reader** | The Log Analytics workspace |
| People who run the cost audit (optional) | **Cost Management Reader** | Subscription or resource group |

We tested the gateway and reader roles on their own. A service principal holding only **Foundry
User** on the Foundry resource called every model, and with **Log Analytics Reader** on the
workspace it ran every query on this page. The demo script also uses **Reader** on the Foundry
resource, to list deployments and diagnostic settings. We didn't test the setup roles at least
privilege.

### Tools

- The [Azure portal](https://portal.azure.com).
- For the commands: **Azure Cloud Shell** in **Bash** mode (portal top bar, then the `>_` icon),
  which has the Azure CLI already signed in. Every command passes `--subscription`, so it doesn't
  matter which subscription, or which tenant, the shell defaults to. We tested with Azure CLI 2.91.0.
- If you run the commands in Git Bash on Windows instead, run `export MSYS_NO_PATHCONV=1` first,
  or Git Bash rewrites the `/subscriptions/...` paths.

### Values you need

Collect these before Step 1, then paste them into the first command block.

| Value | Where to find it in the portal |
|---|---|
| Subscription ID | Search **Subscriptions**, then copy the ID |
| Foundry resource group and name | Open your Foundry resource; both are on its **Overview** page |
| Region | Foundry resource **Overview**, **Location** (for example `eastus2`) |
| Gateway identity object ID | Managed identity: the gateway's Azure resource, then **Identity**, then **Object (principal) ID**. Service principal: **Microsoft Entra ID**, then **Enterprise applications**, then your app's **Object ID** (not the object ID shown under **App registrations**). Step 5 shows how to confirm it from the logs. |

```bash
SUBSCRIPTION_ID="<subscription-id>"
FOUNDRY_RG="<foundry-resource-group>"
FOUNDRY_NAME="<foundry-resource-name>"
LOCATION="<region>"
LOG_RG="<resource-group-for-the-workspace>"
LOG_WORKSPACE="<workspace-name>"
SETTING_NAME="foundry-request-metering"
GATEWAY_OBJECT_ID="<gateway-identity-object-id>"
```

## Step 1: Check what's already configured

Check two things first: that your gateway's identity can call Foundry, and whether your
organization already sends Foundry logs somewhere, often through Azure Policy.

**Portal**

1. Open your Foundry resource.
2. Select **Access control (IAM)**, then **Role assignments**. Confirm your gateway's identity has
   **Foundry User**, directly or inherited from the resource group or subscription.
3. In the left menu, under **Monitoring**, select **Diagnostic settings**.
4. Note every setting listed, and select **Edit setting** on each to see which log categories it
   sends and to which workspace.

**Command**

```bash
FOUNDRY_ID=$(az cognitiveservices account show --subscription "$SUBSCRIPTION_ID" \
  --resource-group "$FOUNDRY_RG" --name "$FOUNDRY_NAME" --query id --output tsv)
echo "$FOUNDRY_ID"

az role assignment list --subscription "$SUBSCRIPTION_ID" --scope "$FOUNDRY_ID" --include-inherited \
  --query "[?principalId=='$GATEWAY_OBJECT_ID'].{role:roleDefinitionName, scope:scope}" --output table

az monitor diagnostic-settings categories list --subscription "$SUBSCRIPTION_ID" --resource "$FOUNDRY_ID" \
  --query "value[].{category:name, categoryType:categoryType}" --output table

az monitor diagnostic-settings list --subscription "$SUBSCRIPTION_ID" --resource "$FOUNDRY_ID" \
  --query "[].{name:name, workspace:workspaceId, storage:storageAccountId}" --output table
```

If **Foundry User** isn't in the role list, someone with **Owner** or **User Access
Administrator** grants it. A new role assignment can take several minutes to apply. A managed
identity is a `ServicePrincipal` here.

```bash
az role assignment create --subscription "$SUBSCRIPTION_ID" --assignee-object-id "$GATEWAY_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal --role "Foundry User" --scope "$FOUNDRY_ID" \
  --query "roleDefinitionId" --output tsv
```

Both commands use the object ID directly. Don't switch to `--assignee`: it looks the ID up in the
tenant the Azure CLI is signed in to by default, not the subscription's tenant, and fails with
`Cannot find user or service principal` when they differ.

Rules that decide what you do next:

- A resource can have **at most five** diagnostic settings.
- Two settings **can't send the same category to the same workspace**. If an existing setting
  already sends `RequestResponse` to the workspace you want to use, adding a second one fails with
  `Conflict ... Data sinks can't be reused in different settings on the same category for the same
  resource`. Either use that existing setting and workspace, or send your new setting to a
  different workspace (Step 2).

## Step 2: Create a dedicated Log Analytics workspace

A workspace used only for Foundry logs keeps access control simple (Step 7) and keeps these logs
apart from other teams' data.

**Portal**

1. In the portal search box, type **Log Analytics** and select **Log Analytics workspaces**.
2. Select **Create**.
3. Choose the **Subscription**, then select or create a **Resource group**.
4. Enter a **Name** and choose the **Region** of your Foundry resource.
5. Select **Review + Create**, then **Create**.

**Command**

```bash
if [ "$(az group exists --subscription "$SUBSCRIPTION_ID" --name "$LOG_RG")" = "false" ]; then
  az group create --subscription "$SUBSCRIPTION_ID" --name "$LOG_RG" --location "$LOCATION" \
    --query "properties.provisioningState" --output tsv
fi

az monitor log-analytics workspace create --subscription "$SUBSCRIPTION_ID" \
  --resource-group "$LOG_RG" --workspace-name "$LOG_WORKSPACE" --location "$LOCATION" \
  --retention-time 30 --query "provisioningState" --output tsv

WORKSPACE_ID=$(az monitor log-analytics workspace show --subscription "$SUBSCRIPTION_ID" \
  --resource-group "$LOG_RG" --workspace-name "$LOG_WORKSPACE" --query id --output tsv)
echo "$WORKSPACE_ID"
```

The commands print `Succeeded` (twice if the resource group is new), then the workspace's
resource ID. Set `--retention-time` to the number of days your policy requires.

The `if` matters. Run on a resource group that already exists, `az group create` removed all of
the group's tags in our test. Running `workspace create` again on an existing workspace left its
ID, tags and settings unchanged.

## Step 3: Turn on the diagnostic setting

Enable **exactly two** log categories:

| Category (CLI name) | Portal checkbox | Enable? | Why |
|---|---|---|---|
| `RequestResponse` | **Request and Response Logs** | **Yes** | One row per API call for every provider: status, duration, deployment, caller identity, input and output tokens. |
| `AzureOpenAIRequestUsage` | **Azure OpenAI Request Usage** | **Yes** | OpenAI models only: cached input tokens, cache-write tokens and time to first token. |
| `Audit` | **Audit Logs** | Optional | Administrative operations. Not needed for metering. |
| `Trace` | **Trace Logs** | No | Used only by Custom question answering. |
| `ManagedNetworkEvent` | (managed network events) | No | Not needed for metering. |
| `AllMetrics` | **AllMetrics** | No | Metrics are already in Azure Monitor without a setting; exporting them adds cost. |

Don't select the **allLogs** category group: it adds `Trace` and `ManagedNetworkEvent`. The
**audit** category group contained exactly `Audit`, `RequestResponse` and
`AzureOpenAIRequestUsage` when we checked, so it's an acceptable shortcut if you also want
`Audit`. Microsoft can change a group's members, and your collection changes with it.

**Portal**

1. Open your Foundry resource, then **Monitoring**, then **Diagnostic settings**.
2. Select **+ Add diagnostic setting**.
3. **Diagnostic setting name**: for example `foundry-request-metering`.
4. Under **Logs**, select **Request and Response Logs** and **Azure OpenAI Request Usage**.
   Leave everything else clear, including **AllMetrics**.
5. Under **Destination details**, select **Send to Log Analytics workspace**, then choose the
   subscription and the workspace from Step 2.
6. Select **Save**.

Foundry logs always land in the shared `AzureDiagnostics` table; there's no resource-specific
table to choose.

**Command**

```bash
az monitor diagnostic-settings create --subscription "$SUBSCRIPTION_ID" \
  --name "$SETTING_NAME" \
  --resource "$FOUNDRY_ID" \
  --workspace "$WORKSPACE_ID" \
  --logs '[{"category":"RequestResponse","enabled":true},{"category":"AzureOpenAIRequestUsage","enabled":true}]' \
  --query "name" --output tsv

az monitor diagnostic-settings show --subscription "$SUBSCRIPTION_ID" --resource "$FOUNDRY_ID" \
  --name "$SETTING_NAME" --query "{workspace:workspaceId, logs:logs[?enabled].category}" --output json
```

The second command lists `RequestResponse` and `AzureOpenAIRequestUsage`.

## Step 4: Confirm logs are arriving

Microsoft documents that data starts flowing within 90 minutes of creating a diagnostic setting
(the Foundry page says up to two hours). We saw both ends of that range:

- **First test:** rows arrived about 5 minutes after the setting was created, and each call
  then appeared 1.5 to 5.5 minutes after it was made.
- **Second test:** the first row took 9 minutes, and 18 minutes later only 1 of 38 calls had
  arrived. An older setting on the same resource had already delivered all of them.

So wait at least an hour after creating the setting before you judge whether calls are missing.
Make a few calls through your gateway, then:

1. Open the workspace from Step 2 and select **Logs**.
2. Close the **Queries** window if it opens. If you see a mode selector, choose **KQL mode**.
3. Paste the query, then select **Run**.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| summarize Rows = count(), Latest = max(TimeGenerated) by Resource, Category
```

You see one row per category with a recent `Latest` time. If you see nothing after 90 minutes,
check that your calls really reached this Foundry resource, then delete and re-create the setting.

### Look inside the tables

Run these in the same **Logs** window to see what Foundry writes before you rely on it.

**Which tables have data.** All Foundry logs go to `AzureDiagnostics`. Other tables appear only if
something else sends data to the workspace.

```kusto
search *
| where TimeGenerated > ago(1d)
| summarize Rows = count() by $table
| order by Rows desc
```

**What kinds of calls are logged.** Rows with a `Deployment` are model calls. Rows without one
are the second row of a two-row call, or calls that don't run a model, such as listing models.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| extend p = parse_json(properties_s)
| summarize Rows = count() by Category, OperationName, Deployment = tostring(p.modelDeploymentName)
| order by Rows desc
```

**Which fields each category has.** The details are JSON in the `properties_s` column.
`RequestResponse` has `promptTokens`, `completionTokens`, `callerObjectId` and
`modelDeploymentName`. `AzureOpenAIRequestUsage` has `promptTokens`, `cachedTokens`,
`cacheWriteTokens`, `generatedTokens` and `timeToFirstTokenMs`; its token fields are
one-element arrays, which is why the queries read them with `[0]`.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| extend p = parse_json(properties_s)
| mv-expand Field = bag_keys(p) to typeof(string)
| summarize Rows = count() by Category, Field
| order by Category asc, Field asc
```

**The latest calls, readable.**

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1h)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| extend p = parse_json(properties_s)
| project TimeGenerated, Category, CorrelationId, OperationName, Status = ResultSignature, DurationMs,
    Deployment = tostring(p.modelDeploymentName), Model = tostring(p.modelName),
    InputTokens = coalesce(tolong(p.promptTokens), tolong(p.promptTokens[0])),
    OutputTokens = coalesce(tolong(p.completionTokens), tolong(p.generatedTokens[0])),
    CallerObjectId = tostring(p.callerObjectId)
| order by TimeGenerated desc
| take 50
```

**How far behind the logs are.** Seconds from the call to the row becoming queryable.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| extend DelaySeconds = datetime_diff('second', ingestion_time(), TimeGenerated)
| summarize Rows = count(), P50 = percentile(DelaySeconds, 50), P95 = percentile(DelaySeconds, 95),
    Max = max(DelaySeconds) by Category
```

**Rows and size by category.** Use this for the cost estimate.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| extend p = parse_json(properties_s)
| summarize Rows = count(), MB = round(sum(_BilledSize) / 1e6, 3)
    by Category, ModelCall = isnotempty(tostring(p.modelDeploymentName))
```

**No prompt text.** Send a prompt through your gateway that contains a unique word, for example
`DEMO7Q2X9K`. Ten minutes later, search every table for it. Expect no results.

```kusto
search "<unique-word>"
| where TimeGenerated > ago(1d)
| summarize Rows = count() by $table
```

## Step 5: Change your gateway

### Record these fields for every call

For tested code that reads the header and the input, cached, output and reasoning tokens for
each API, see the `Invoke-ModelCall` and `Get-ResponseUsage` functions in
[Invoke-RequestMeteringDemo.ps1](Invoke-RequestMeteringDemo.ps1).

| Field | Where it comes from |
|---|---|
| `apim_request_id` | Response header `apim-request-id`. Present on every response we saw, including errors. **This is the join key.** |
| `end_user` | Your gateway's own authentication. Foundry never sees it. |
| `deployment`, `api`, `stream` | The request your gateway forwarded. |
| `status`, `latency_ms`, `timestamp_utc` | Measured by your gateway. |
| `served_model` | Response body `model`. Matters for `model-router`, which picks a model per call. Some responses carry the deployment name instead (the Responses API, DeepSeek and Llama in our second test). |
| `service_tier` | Response body `service_tier` (Chat Completions and Responses API): `default` for Standard, `flex` or `priority`. Each tier bills at a different rate, and Foundry's logs don't record it. In our second test, OpenAI models always returned it; grok-4.3 returned `auto` on the Responses API and nothing on non-streamed Chat Completions; DeepSeek, Llama, Mistral, Cohere and Phi returned nothing. |
| Token fields | Response body; see the next table. |
| Prompt or response text, or a hash of it | Optional. Foundry's logs never contain it, so your gateway is the only place it can exist. |

Example record:

```json
{
  "timestamp_utc": "2026-10-23T23:01:09.123Z",
  "apim_request_id": "00000000-0000-0000-0000-000000000000",
  "end_user": "user-a",
  "deployment": "gpt-4.1",
  "api": "chat.completions",
  "stream": false,
  "status": 200,
  "latency_ms": 2597,
  "served_model": "gpt-4.1-2025-04-14",
  "service_tier": "default",
  "input_tokens": 25,
  "cached_tokens": 0,
  "cache_write_tokens": 0,
  "output_tokens": 14,
  "reasoning_tokens": 0
}
```

### Which calls return `apim-request-id`

Every response in our tests carried `apim-request-id`, for every API and provider, streamed or
not, including errors.

| How the gateway calls the model | Providers we tested | `apim-request-id` returned | Matches `CorrelationId` in the logs |
|---|---|---|---|
| Chat Completions `/openai/v1/chat/completions` | OpenAI, xAI (Grok), DeepSeek, Meta, Mistral AI, Cohere, Microsoft (Phi) | Yes, streamed and not | Yes |
| Chat Completions through `model-router` | OpenAI | Yes | **No.** Logged under a different ID |
| Responses `/openai/v1/responses` | OpenAI, xAI (Grok), Anthropic (Claude) | Yes, streamed and not (Claude tested non-streamed only) | Yes |
| Anthropic Messages `/anthropic/v1/messages` | Anthropic (Claude) | Yes, streamed and not | Yes (two rows per call) |
| Embeddings `/openai/v1/embeddings` | OpenAI | Yes | Yes |
| Decision `/providers/microsoft/v1/systemone` | Microsoft-Decision-1 | Yes | Yes |
| List models `GET /openai/v1/models` | Not a model call | Yes | Yes |
| Errors 400 (bad parameter) and 429 (throttled) | Chat Completions: OpenAI (400), Microsoft Phi (429) | Yes | Yes, with 0 tokens |
| Errors 401 (bad token) and 404 (unknown deployment) | Chat Completions: OpenAI | Yes | **No.** These calls aren't logged |

- **Documented or only observed.** Microsoft's REST reference lists `apim-request-id` as a
  response header ("a request ID used for troubleshooting purposes"), on success and on errors,
  for [Chat Completions](https://learn.microsoft.com/rest/api/microsoft-foundry/azureopenai/chat?view=rest-microsoft-foundry-v1)
  and the [Responses API](https://learn.microsoft.com/rest/api/microsoft-foundry/azureopenai/responses?view=rest-microsoft-foundry-v1).
  For the Anthropic Messages and Decision APIs we saw it in testing but found no documentation,
  so watch the match rate in the reconciliation query (Step 6).
- **It comes from Foundry, not from API Management.** Despite the name, Foundry returns it to
  any caller. Our test resource had no API Management in front of it.
- **`CorrelationId` is the same ID on the log side.** Every log row for a call carries it: one or
  two `RequestResponse` rows, plus an `AzureOpenAIRequestUsage` row for OpenAI models
  ([resource log schema](https://learn.microsoft.com/azure/azure-monitor/platform/resource-logs-schema)).
- **Streaming.** It's an HTTP header, so the gateway has it before the first chunk arrives.
- **Read the header name case-insensitively.** HTTP/2 sends header names in lower case.
- **Other request IDs don't join.** `x-request-id` was missing on some responses, Anthropic
  responses also carry their own `request-id`, and `x-ms-client-request-id` wasn't echoed back on
  Anthropic Messages or Decision calls. None of them appeared in any log table.
- **The OpenAI SDK reports a different ID.** The OpenAI Python library's `_request_id` is
  `x-request-id`. Read `apim-request-id` from the raw response headers instead
  (`with_raw_response` in that library)
  ([OpenAI Python library](https://github.com/openai/openai-python)).

### Where the tokens are, per API

| API and path | Providers we tested | Input | Output | Cached / other | Streaming |
|---|---|---|---|---|---|
| Chat Completions `/openai/v1/chat/completions` | OpenAI, xAI, DeepSeek, Meta, Mistral AI, Cohere, Microsoft (Phi), `model-router` | `usage.prompt_tokens` | `usage.completion_tokens` | `usage.prompt_tokens_details.cached_tokens` and `cache_write_tokens`, `usage.completion_tokens_details.reasoning_tokens` | Send `"stream_options": {"include_usage": true}`; usage is in the last chunk. All eight accepted it. |
| Responses `/openai/v1/responses` | OpenAI, xAI, Anthropic | `usage.input_tokens` | `usage.output_tokens` | `usage.input_tokens_details.cached_tokens` and `cache_write_tokens`, `usage.output_tokens_details.reasoning_tokens` | Usage is in the `response.completed` event. |
| Anthropic Messages `/anthropic/v1/messages` (header `anthropic-version: 2023-06-01`) | Anthropic | `usage.input_tokens` | `usage.output_tokens` | `usage.cache_read_input_tokens`, `usage.cache_creation_input_tokens` | Input in `message_start`, output in the last `message_delta`. |
| Embeddings `/openai/v1/embeddings` | OpenAI | `usage.prompt_tokens` | None; record `0` (Foundry logs `0`) | (none) | Not applicable |
| Decision `/providers/microsoft/v1/systemone` | Microsoft-Decision-1 | `usage.input_tokens` | `usage.output_tokens` | (none) | Not applicable |

Things we found while testing the gateway calls:

- **Claude isn't served on the Chat Completions path.** It returned 404 `api_not_supported`. Use
  the Anthropic Messages path or the Responses API. On the Responses API, claude-haiku-4-5
  rejected `max_output_tokens` of 1024 or less with its reasoning enabled.
- **Microsoft-Decision-1 isn't a chat model.** It has its own API path (table above).
- **Don't put an email address in Anthropic's `metadata.user_id`.** Foundry rejected it with
  HTTP 400 ("appears to contain an email address"); send a hash or a UUID instead. The OpenAI
  `user` field and Anthropic `metadata.user_id` weren't written to Foundry's logs either way.
- **xAI reasoning tokens** are reported separately in the response
  (`completion_tokens_details.reasoning_tokens`) and aren't in Foundry's `completionTokens`.
  Keep them in your gateway record.
- **Record cache writes.** Models with prompt-cache write pricing (gpt-6-astra and the gpt-5.6
  family in our test) report `cache_write_tokens` next to `cached_tokens`. Both are already
  inside the input total, but they bill at different rates, so the audit below needs them
  separately. The usage log carried the same numbers: 5,292 cache-write tokens on a first call,
  then 5,292 cached tokens on a repeat.

### Find your gateway's identity in the logs

Every row Foundry logs for your gateway's calls carries your gateway identity's object ID in
`callerObjectId`. You need it for the queries in Step 6. To confirm it, make one call through the
gateway, then run this with the `apim-request-id` from that call's response:

```kusto
let requestId = "<apim-request-id>";
AzureDiagnostics
| where TimeGenerated > ago(7d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES"
| where CorrelationId =~ requestId
| extend p = parse_json(properties_s)
| project TimeGenerated, Category, OperationName, Status = ResultSignature, DurationMs,
    Deployment = tostring(p.modelDeploymentName), Model = tostring(p.modelName),
    InputTokens = coalesce(tolong(p.promptTokens), tolong(p.promptTokens[0])),
    OutputTokens = coalesce(tolong(p.completionTokens), tolong(p.generatedTokens[0])),
    CachedTokens = tolong(p.cachedTokens[0]),
    CallerObjectId = tostring(p.callerObjectId)
```

Some calls return two `RequestResponse` rows (Anthropic Messages, Embeddings, Decision-1). One
carries the token counts and `CallerObjectId`; the other has no token fields. That's expected.

## Step 6: Test it end to end

Each query below uses `<gateway-identity-object-id>`; replace it with the value from Step 5. If
your gateway uses more than one identity, list them all, for example
`dynamic(["<id-1>", "<id-2>"])`.

### One row per request

This is the main query. It handles four behaviours we saw in testing:

- Some calls write two rows; only the row with a deployment and token fields is kept.
- One record was ingested several times; `arg_max` keeps one copy per request.
- `model-router` and some Responses API calls also write rows under a **Microsoft-internal**
  identity with a different `CorrelationId`; filtering on your gateway's identity removes them.
- Cached tokens exist only in the OpenAI usage log, so it's joined in where available.

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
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
```

`InputTokens` includes cached tokens. Failed calls that reached a model (for example 400 and 429)
appear with 0 tokens.

### Daily usage per deployment

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
AzureDiagnostics
| where TimeGenerated > ago(30d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| where tostring(p.callerObjectId) in~ (gatewayObjectIds)
| summarize arg_max(TimeGenerated, *) by CorrelationId
| summarize Requests = count(), Failed = countif(ResultSignature !startswith "2"),
    InputTokens = sum(tolong(p.promptTokens)), OutputTokens = sum(tolong(p.completionTokens))
    by Day = bin(TimeGenerated, 1d), Deployment = tostring(p.modelDeploymentName)
| order by Day desc, InputTokens desc
```

### Reconcile your gateway records with Foundry

Paste a few of your gateway records into the `datatable` (or replace it with your own table if
you load gateway records into Log Analytics). Each record shows **Tokens match**,
**Tokens differ** or **Not in Foundry logs**.

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
let gatewayRecords = datatable(apim_request_id: string, end_user: string, input_tokens: long, output_tokens: long)
[
    "<apim-request-id-1>", "user-a", 25, 14,
    "<apim-request-id-2>", "user-b", 26, 4
];
let foundry = AzureDiagnostics
    | where TimeGenerated > ago(1d)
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
```

Expect **Not in Foundry logs** for:

- Calls Foundry rejected before a model ran (401 bad token, 404 unknown deployment).
- `model-router` calls, which are logged under a different ID.
- Calls made in the last few minutes, which haven't arrived yet.
- Occasionally a call that was simply not delivered to this workspace. In our test, one call was
  missing from one workspace but present in another workspace fed by a separate setting. Treat
  the logs as a check, not a complete ledger.

### Optional: find calls that didn't come through your gateway

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| extend CallerObjectId = tostring(p.callerObjectId)
| where CallerObjectId !in~ (gatewayObjectIds)
| summarize Requests = count(), Deployments = make_set(tostring(p.modelDeploymentName)) by CallerObjectId
```

`model-router` and Responses API calls to xAI and Anthropic models also produce rows under
Microsoft-internal identities. In our test those object IDs didn't exist in our own directory, so
they can't be looked up with `az ad sp show`. Any ID that does resolve to an identity in your own
directory, and isn't your gateway, is a caller that bypassed it. In our second tenant, the same
two internal IDs appeared, and the query also found a Foundry agent's identity and an AI Search
service's managed identity calling models directly. `az ad sp show` looks only in the tenant the
Azure CLI is signed in to by default: it reported our own gateway identity as `does not exist`
when that was a different tenant. Sign in to the resource's tenant before you conclude that an ID
doesn't resolve.

### Cached input tokens per deployment (OpenAI models)

The usage log's `promptTokens` includes cached tokens (it matched the request log on all 182
cached calls we checked), so `CachedPercent` is the share of input served from the cache. The
usage log has no caller field, so this covers every caller of the resource, not only your gateway.

```kusto
AzureDiagnostics
| where TimeGenerated > ago(7d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "AzureOpenAIRequestUsage"
| extend u = parse_json(properties_s)
| summarize arg_max(TimeGenerated, u) by CorrelationId
| extend Deployment = tostring(u.modelDeploymentName), InputTokens = tolong(u.promptTokens[0]),
    CachedTokens = tolong(u.cachedTokens[0]), CacheWriteTokens = tolong(u.cacheWriteTokens[0]),
    OutputTokens = tolong(u.generatedTokens[0])
| summarize Requests = count(), InputTokens = sum(InputTokens), CachedTokens = sum(CachedTokens),
    CacheWriteTokens = sum(CacheWriteTokens), OutputTokens = sum(OutputTokens) by Deployment
| extend CachedPercent = round(100.0 * CachedTokens / InputTokens, 1)
| order by InputTokens desc
```

### Find a request when you don't have its ID

If a gateway record is missing its `apim-request-id`, for example because the gateway failed
before writing it, narrow the search by time, deployment and identity. Replace `ago(1h)` and
`now()` with the window around the call, for example `datetime(2026-10-23T23:00:00Z)`.

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
let deployment = "<deployment-name>";
let fromUtc = ago(1h);
let toUtc = now();
AzureDiagnostics
| where TimeGenerated between (fromUtc .. toUtc)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where tostring(p.modelDeploymentName) == deployment and tostring(p.callerObjectId) in~ (gatewayObjectIds)
| project TimeGenerated, RequestId = CorrelationId, Status = ResultSignature, DurationMs,
    InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens),
    Streaming = tostring(p.streamType)
| order by TimeGenerated asc
```

### Run the whole test with one script

[Invoke-RequestMeteringDemo.ps1](Invoke-RequestMeteringDemo.ps1) runs Steps 4 to 6 for you, and
doubles as a live demo:

1. It shows the diagnostic settings on the Foundry resource.
2. It calls one model per provider as the signed-in identity, recording each call the way your
   gateway should, plus a streamed call, a Responses API call and a deliberate 404.
3. It waits for the logs, then shows Foundry's record of each call.
4. It reconciles the two and checks that no prompt text reached any table.

It makes a handful of small model calls and creates no Azure resources. It needs PowerShell 7 and
the Azure CLI, signed in as an identity with **Foundry User** on the Foundry resource and
**Log Analytics Reader** on the workspace.

```powershell
./docs/Invoke-RequestMeteringDemo.ps1 -SubscriptionId <subscription-id> -ResourceGroup <foundry-resource-group> `
    -AccountName <foundry-resource-name> -WorkspaceId <workspace-id>
```

`<workspace-id>` is the GUID shown as **Workspace ID** on the workspace's **Overview** page, not
its resource ID. Add `-NoPause` to run without stopping between steps. To show the logs without
waiting in a meeting, run the script once beforehand, then run it again with `-SkipCalls` to
reuse the saved records.

## Aggregate usage by user, model, project, resource, region and subscription

The finest grain is **one request**. Every other level is a sum of requests, but no single source
carries every level, and the sources differ in delay and retention. Pick the source per level
from this table, then use the queries below.

| Level | Foundry request logs (`AzureDiagnostics`) | Azure Monitor metrics | Cost Management | Your gateway record |
|---|---|---|---|---|
| Request | Yes: `CorrelationId` | No | No | Yes: `apim_request_id` |
| End user | **No** | No | No | **Yes** |
| Calling identity (gateway, app, agent) | `callerObjectId` | No | No | Your gateway's own identity |
| Agent and agent version | Only as the agent's identity in `callerObjectId` | Project metrics: `AgentName`, `AgentVersion` (preview) | No | If you record it |
| Deployment, model, model version | `modelDeploymentName`, `modelName`, `modelVersion` | `ModelDeploymentName`, `ModelName`, `ModelVersion` | `deployment` tag; the meter names the model | Yes |
| Project | **No** | Project metrics, agent traffic only (preview) | `project` tag (preview) | If you record it |
| Foundry resource | `Resource`, `_ResourceId` | Per resource | `ResourceId` | From the endpoint it called |
| Resource group, subscription | `ResourceGroup`, `SubscriptionId` | Per resource, or batches of up to 50 resources | Resource group, subscription, management group and billing scopes | No |
| Region | `location_s`, in two spellings | `Region` | `ResourceLocation` | No |
| Time grain and delay | Per request, minutes late | 1 minute to 1 day, kept 93 days | Daily, hours late | Per request, immediate |

Three things that change how you read the table:

- **Region means the Foundry resource's region** in all three Azure sources. In our test, the
  metrics' `Region` was `eastus2` for every deployment on an East US 2 resource, including Global
  Standard and Data Zone Standard deployments. Global deployments can process a request in any
  Azure region, and Data Zone deployments anywhere in their zone
  ([data processing location](https://learn.microsoft.com/azure/foundry/responsible-ai/openai/data-privacy)),
  and no log or metric records where a request ran. The billed meter name shows the deployment
  type (`Gl`, `DZ`).
- **The request logs don't record the project.** We found no field naming it, and calls to project
  APIs log the caller in `objectId` with an empty `callerObjectId`. Use the `project` cost tag for
  money and the project metrics for agent tokens.
- **Metrics can't be summed across resources in one call.** A subscription-scope metrics query
  for Foundry resources returned `Resource type: microsoft.cognitiveservices/accounts not enabled
  for Cross Resource metrics`. Use the batch API in [Per subscription](#per-subscription-and-across-subscriptions).
  Platform metrics are kept for 93 days
  ([Azure Monitor metrics](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics)).

### Every caller, at any level

The Step 6 queries count only your gateway's calls. For chargeback by model, resource, region or
subscription, count **every caller**. Run this in a workspace that receives the logs of every
Foundry resource you report on (one diagnostic setting per resource, as in Step 3).

```kusto
let lookback = 7d;
AzureDiagnostics
| where TimeGenerated > ago(lookback)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| where tostring(p.callerObjectId) != "8bf6f34b-8e7b-4d12-9713-b91d96e10fd3"
| extend InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens)
| summarize arg_max(InputTokens, *) by CorrelationId
| summarize Requests = count(), InputTokens = sum(InputTokens), OutputTokens = sum(OutputTokens)
    by Day = startofday(TimeGenerated), SubscriptionId, ResourceGroup, Resource,
       Region = tolower(replace_string(location_s, " ", "")),
       Deployment = tostring(p.modelDeploymentName), Model = tostring(p.modelName)
| order by InputTokens desc
```

To change the level, edit the `by` clause: keep only `Model` for usage per model across every
resource, keep only `SubscriptionId` for per-subscription totals, or add
`Caller = tostring(p.callerObjectId)` for usage per identity.

- **The excluded ID is a Microsoft-internal copy.** Responses API calls to partner models (Grok,
  Claude, DeepSeek) also write a row under `8bf6f34b-8e7b-4d12-9713-b91d96e10fd3` with its own
  `CorrelationId`. It appeared under the same ID in both tenants we tested. Keep `model-router`'s
  internal ID (`77bf38ae-…`): those rows are its only token rows.
- **`arg_max(InputTokens, *)`** keeps one row per request, the one with the token counts.
- **`location_s`** came as both `eastus2` and `East US 2`; the `Region` expression joins them.
- **How close it came, second tenant:**
  - It matched Azure Monitor exactly on 9 deployments.
  - Two busy agent deployments were 1.1% and 3.6% below Monitor's input tokens, because some of
    their calls had no token row (see [What adds up](#what-adds-up-and-what-doesnt)).
  - On Grok Responses API calls, the request's own row counted 16 input tokens, while the
    internal copy and Azure Monitor counted 20.

### Add region and tags from Azure Resource Graph

To aggregate by an Azure tag such as a cost center, or by the region Azure Resource Manager
records, join Azure Resource Graph from the same query. Replace `<tag-name>` with your tag.

```kusto
let resources = arg("").Resources
    | where type =~ "microsoft.cognitiveservices/accounts"
    | project ResourceKey = tolower(id), ResourceRegion = location, TagValue = tostring(tags["<tag-name>"]);
AzureDiagnostics
| where TimeGenerated > ago(7d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| where tostring(p.callerObjectId) != "8bf6f34b-8e7b-4d12-9713-b91d96e10fd3"
| extend InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens), ResourceKey = tolower(_ResourceId)
| summarize arg_max(InputTokens, *) by CorrelationId
| lookup kind=leftouter resources on ResourceKey
| summarize Requests = count(), InputTokens = sum(InputTokens), OutputTokens = sum(OutputTokens)
    by ResourceRegion, TagValue, Resource
| order by InputTokens desc
```

`arg()` is in preview. It returns at most the first 1,000 resources, and you need read access to
them ([cross-service queries](https://learn.microsoft.com/azure/azure-monitor/logs/azure-monitor-data-explorer-proxy)).

### Per end user

Foundry never sees the end user, so usage per user comes from joining your gateway records to
Foundry's logs on `apim-request-id`. Paste records into the `datatable`, or replace it with your
own table if you load gateway records into Log Analytics.

```kusto
let gatewayObjectIds = dynamic(["<gateway-identity-object-id>"]);
let gatewayRecords = datatable(apim_request_id: string, end_user: string)
[
    "<apim-request-id-1>", "user-a",
    "<apim-request-id-2>", "user-b"
];
let foundry = AzureDiagnostics
    | where TimeGenerated > ago(1d)
    | where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
    | extend p = parse_json(properties_s)
    | where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
    | where tostring(p.callerObjectId) in~ (gatewayObjectIds)
    | summarize arg_max(TimeGenerated, *) by CorrelationId
    | project RequestId = tolower(CorrelationId), Deployment = tostring(p.modelDeploymentName),
        InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens);
gatewayRecords
| extend RequestId = tolower(apim_request_id)
| join kind=inner foundry on RequestId
| summarize Requests = count(), InputTokens = sum(InputTokens), OutputTokens = sum(OutputTokens),
    Deployments = make_set(Deployment) by end_user
| order by InputTokens desc
```

Calls that Foundry didn't log (Step 6) drop out of the join, so the gateway's own token counts
remain the meter of record per user.

### Per calling identity and per agent

```kusto
AzureDiagnostics
| where TimeGenerated > ago(7d)
| where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
| extend p = parse_json(properties_s)
| where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
| extend InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens)
| summarize arg_max(InputTokens, *) by CorrelationId
| summarize Requests = count(), InputTokens = sum(InputTokens), OutputTokens = sum(OutputTokens),
    Deployments = make_set(tostring(p.modelDeploymentName)) by Resource, CallerObjectId = tostring(p.callerObjectId)
| order by InputTokens desc
```

Foundry agents call models under their own Microsoft Entra agent identity. On one resource in our
second tenant, the three callers were two agent identities and an AI Search service's managed
identity. In Microsoft Entra ID, each agent identity's display name included its project and
agent name. Look an ID up with Microsoft Graph
(`GET https://graph.microsoft.com/v1.0/directoryObjects/<object-id>`) while signed in to the
resource's tenant. The two Microsoft-internal IDs from
[Every caller, at any level](#every-caller-at-any-level) appear in this list too.

### Per project

None of the three sources is complete on its own:

| Source | What it covers | What it misses |
|---|---|---|
| Cost Management `project` tag (preview) | Money, per project, for every call it tags | Models sold through Azure Marketplace, such as Claude; non-model meters |
| Project metrics (preview) | Agent tokens and an estimated cost, per project, agent, agent version and deployment | Calls that don't run through a project's agents |
| Your gateway | Any project the gateway knows about | Calls that bypass the gateway |

Microsoft documents that every project's usage is tagged `project` automatically, for Models
sold by Azure only ([Plan and manage costs](https://learn.microsoft.com/azure/foundry/concepts/manage-costs)).
The project metrics are a preview, and `AgentModelEstimatedCost` is "an estimate and is not an
invoice or billed charge"
([project metrics reference](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-projects-metrics)).

```bash
FROM="<first-utc-day>"
TO="<last-utc-day>"
PROJECT_NAME="<project-name>"

az rest --method post \
  --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/providers/Microsoft.CostManagement/query?api-version=2024-08-01" \
  --body '{"type":"ActualCost","timeframe":"Custom","timePeriod":{"from":"'"$FROM"'T00:00:00Z","to":"'"$TO"'T23:59:59Z"},
    "dataset":{"granularity":"None",
      "aggregation":{"cost":{"name":"Cost","function":"Sum"}},
      "grouping":[{"type":"TagKey","name":"project"},{"type":"Dimension","name":"ServiceName"}],
      "filter":{"dimensions":{"name":"ResourceId","operator":"In","values":["'"$FOUNDRY_ID"'"]}}}}' \
  --query "properties.rows" --output tsv

az rest --method get \
  --url "https://management.azure.com${FOUNDRY_ID}/projects/${PROJECT_NAME}/providers/microsoft.insights/metrics?api-version=2024-02-01&metricnames=AgentModelUncachedInputTokens,AgentModelCacheReadTokens,AgentModelCacheWriteTokens,AgentModelOutputTokens,AgentModelEstimatedCost&timespan=${FROM}T00:00:00Z/$(date -u -d "$TO + 1 day" +%Y-%m-%d)T00:00:00Z&interval=P1D&aggregation=Total&top=100&\$filter=AgentName%20eq%20'*'%20and%20ModelDeploymentName%20eq%20'*'" \
  --query "value[].{metric: name.value, series: timeseries[].{dimensions: metadatavalues[].join('=', [name.value, value]), total: sum(data[].total)}}" --output json
```

The first command prints cost, the `project` tag and the service per row; untagged rows show
`None`. The second prints the project's agent tokens and estimated cost per agent and deployment.
`top=100` matters: the metrics API returns only 10 series per metric by default.

What we saw on one resource with three projects, over the same 6 days:

- **Cost Management.** The `project` tag split all $369.48 of model cost across the three
  projects. $22.52 of hosted-agent compute and Speech meters had no project tag.
- **Project metrics.** The three projects' estimated cost summed to $349.52, 94.6% of the
  tagged cost (94.5% and 102% on the two larger projects). Some tokens had `AgentName` `N/A`.
- **Not settled.** We couldn't tell which project the bill assigns to calls made to the
  resource's own endpoint rather than a project endpoint. Check this for your gateway's traffic
  before relying on the split.

### Per subscription and across subscriptions

- **Logs.** The [every-caller query](#every-caller-at-any-level) already groups by
  `SubscriptionId`, as long as every resource sends its logs to the same workspace. If they go to
  several workspaces, `union` them and remove duplicates: when two workspaces received the same
  resource's logs, the plain `union` counted every request twice (434 rows for 217 requests).

  ```kusto
  union workspace("<workspace-id-1>").AzureDiagnostics, workspace("<workspace-id-2>").AzureDiagnostics
  | where TimeGenerated > ago(1d)
  | where ResourceProvider == "MICROSOFT.COGNITIVESERVICES" and Category == "RequestResponse"
  | extend p = parse_json(properties_s)
  | where isnotempty(tostring(p.modelDeploymentName)) and isnotnull(p.promptTokens)
  | where tostring(p.callerObjectId) != "8bf6f34b-8e7b-4d12-9713-b91d96e10fd3"
  | extend InputTokens = tolong(p.promptTokens), OutputTokens = tolong(p.completionTokens)
  | summarize arg_max(InputTokens, *) by CorrelationId
  | summarize Requests = count(), InputTokens = sum(InputTokens), OutputTokens = sum(OutputTokens)
      by SubscriptionId, Resource
  | order by InputTokens desc
  ```

- **Metrics.** The batch API returns metrics for up to 50 resources per call. This command and the
  cost command below use `FROM` and `TO` from [Per project](#per-project). The resources must
  share a subscription, region and resource type, and you need **Monitoring Reader** on the
  subscription ([metrics batch API](https://learn.microsoft.com/azure/azure-monitor/metrics/migrate-to-batch-api)).
  `az rest` gets this token for the tenant the Azure CLI is signed in to by default; for a
  subscription in another tenant it failed with `InvalidAuthenticationTokenTenant`, so run
  `az login --tenant <tenant-id>` first.

  ```bash
  IDS=$(az cognitiveservices account list --subscription "$SUBSCRIPTION_ID" \
    --query "[?location=='$LOCATION'].id" --output json)

  az rest --method post \
    --url "https://${LOCATION}.metrics.monitor.azure.com/subscriptions/${SUBSCRIPTION_ID}/metrics:getBatch?metricnamespace=microsoft.cognitiveservices/accounts&metricnames=InputTokens,OutputTokens&starttime=${FROM}T00:00:00Z&endtime=$(date -u -d "$TO + 1 day" +%Y-%m-%d)T00:00:00Z&interval=P1D&aggregation=Total&top=100&filter=ModelDeploymentName%20eq%20'*'&api-version=2024-02-01" \
    --resource "https://metrics.monitor.azure.com" \
    --body "{\"resourceids\": $IDS}" \
    --query "values[].{resource: resourceid, metrics: value[].{metric: name.value, deployments: timeseries[].{deployment: metadatavalues[0].value, total: sum(data[].total)}}}" --output json
  ```

- **Cost.** This prints cost per region, resource group and Foundry resource for the whole
  subscription:

  ```bash
  az rest --method post \
    --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/providers/Microsoft.CostManagement/query?api-version=2024-08-01" \
    --body '{"type":"ActualCost","timeframe":"Custom","timePeriod":{"from":"'"$FROM"'T00:00:00Z","to":"'"$TO"'T23:59:59Z"},
      "dataset":{"granularity":"None",
        "aggregation":{"cost":{"name":"Cost","function":"Sum"}},
        "grouping":[{"type":"Dimension","name":"ResourceLocation"},{"type":"Dimension","name":"ResourceGroupName"},{"type":"Dimension","name":"ResourceId"}],
        "filter":{"dimensions":{"name":"ResourceType","operator":"In","values":["microsoft.cognitiveservices/accounts"]}}}}' \
    --query "properties.rows" --output tsv
  ```

  Each row is cost, region, resource group and resource ID. Some meters on a Foundry resource
  report the region `global`; in our test, a Bing grounding charge did.

  For several subscriptions, send the same body to a management group
  (`/providers/Microsoft.Management/managementGroups/<id>`) or billing scope instead of
  `/subscriptions/...`. Management groups aren't supported for Microsoft Customer Agreement
  billing ([Cost Management scopes](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes)).
  We tested the subscription scope only.

## Optional: Audit the totals against Cost Management

This checks that the usage you meter adds up to what Azure bills. It compares **token
quantities** per deployment, per meter and per UTC day, then prices them. Comparing quantities
first separates "different usage" from "different price".

**To run it every day,** deploy the [billing audit](billing-audit.md), an Azure Monitor workbook
that makes these comparisons and checks your gateway's records too. This section has the findings
it's built on, and the commands for a one-off check by hand.

**In short:** for models billed by Microsoft, logged usage priced at list price came within
0.02% of the bill once every token type was logged, and Azure Monitor's token totals within
0.6%. Claude is billed separately in Claude Consumption Units: claude-opus-5 matched within
0.3%, but claude-opus-5-5 billed 14% more than its tokens explain. Our subscription pays list
price. With discounts, the token comparison doesn't change; only the prices do
([How discounts change the numbers](#how-discounts-change-the-numbers)). A second resource, in
another tenant, matched its bill within 0.1%.

We ran it on 28 full days (2026-09-25 to 2026-10-22) of a non-production Foundry resource:
5.0 billion billed input tokens across 26 Microsoft-billed deployments, plus 5 Claude
deployments.

| What we compared | Result |
|---|---|
| Cost Management cost vs. billed quantity x list price | Identical: $8,414.53 both ways. This subscription pays list price, so any gap is usage, not price. With discounts, billed cost is lower, and cost divided by quantity is your effective rate. |
| Usage log (OpenAI models) priced at list vs. billed, from 2026-10-17 | **$500.22 vs. $500.14 (+0.02%).** Every deployment within 0.02%. |
| Same, whole window | $8,017.73 vs. $8,414.53 (-4.72%). Cache writes logged as ordinary input before 2026-10-17 explain -$394.05. Differences in the cached/uncached split explain +$10.37. Unexplained: -$13.13 (0.16%). |
| Request log vs. billed tokens, non-OpenAI models | Microsoft-Decision-1: 100.00% of billed input. grok-4.3: 100% (465 tokens). DeepSeek-V4.1-Flash: 584 of 596 billed input tokens. |
| Azure Monitor token metrics vs. billed tokens | 99.97% to 100.56% of billed input and output on every Microsoft-billed deployment with more than 1,000 tokens. |
| Claude: Azure Monitor tokens x Anthropic rates vs. billed CCU | claude-opus-5 within 0.3%. claude-sonnet-5 billed 4% more, all on one day. claude-sonnet-4-6 (an older per-token plan) matched its billed tokens. claude-opus-5-5 billed 14% more than its tokens explain (see below). |

**Second resource, 2026-10-24.** We ran the same commands on another Foundry resource, in
another tenant, for 6 days (2026-10-17 to 2026-10-22): 5 OpenAI deployments and $369.49 of
billed tokens, also at list price.

- Usage log priced at the effective rate: **$369.15 vs. $369.49 (99.91%)**. Every deployment
  was within 1.5%, and each day's total tokens per deployment within 1%.
- Azure Monitor: 100.0% to 100.6% of billed input. Output was 100.0% to 101.4% of billed, except
  on one deployment.
- That deployment (gpt-5.6-luna, Data Zone Standard) billed 5% less output than both the usage
  log and Azure Monitor recorded, about $0.06. All of its logged calls returned 200. We found no
  explanation.

### What adds up and what doesn't

- **Use the usage log (`AzureOpenAIRequestUsage`) for OpenAI models**, not the request log. It
  splits input into uncached, cached and cache-write tokens, the three meters Azure bills at
  different rates. The request log's `promptTokens` has only the total.
- **The usage log had no `cacheWriteTokens` field before 2026-10-17.** Its `promptTokens`
  still counted cache writes, as ordinary input. They bill at a higher rate: gpt-6-astra had
  158 million cache-write tokens before that date, at a list price of $12.50 instead of $10 per
  million, so priced logs came out 4.7% under its bill. For dates before the field appears,
  take cache writes from Cost Management.
- **For some models, billed cached tokens differ from the usage log.** On gpt-5.4, gpt-5.4-mini,
  gpt-5.1, gpt-5-mini and gpt-4.1-mini, every day's billed cached quantity was a multiple of 128
  tokens, and 1% to 14% lower than the usage log's cached count. Total input still matched; only
  the split differed, which moved cost by under 3% on those deployments. This fits the
  documented rule that on GPT-5.5 and earlier models, cache hits after the first 1,024 tokens
  count in 128-token increments
  ([Prompt caching](https://learn.microsoft.com/azure/foundry/openai/how-to/prompt-caching)); the
  usage log reports the unrounded count. On the second resource, gpt-5.5 showed the same
  pattern. Rounding each request's cached tokens down to a multiple of 128 reproduced one day's
  bill exactly. The rule doesn't apply to GPT-5.6 models, yet on the two gpt-5.6-luna
  deployments the bill still counted 1.2% and 4.3% of input as uncached that the usage log
  counted as cached or cache writes. Total input matched within 0.4%, and the priced totals
  differed by +0.2% and -1.4%.
- **The largest unexplained gap was gpt-4.1-mini.** Its usage log showed 1.3% more input and
  2.2% more output than billed, about $0.04.
- **The request log missed some calls.** 0% to 1.6% of billed tokens, depending on the
  deployment, had no token-bearing `RequestResponse` row, though the usage log and the bill had
  them. On 2026-10-21, 46 of 470 gpt-6-astra requests had no `RequestResponse` row at all. Your
  gateway records cover this; Foundry's request log alone doesn't.
- **Decision API bills input tokens only.** Microsoft-Decision-1 output tokens appear in the
  logs but aren't billed.
- **`model-router` bills the routed model's tokens plus a router fee on all input.** Both are
  tagged with the router's deployment name. Chat Completions calls through it are logged under a
  Microsoft-internal caller ID with the routed model's name. Azure Monitor matched its billed
  tokens.
- **Don't filter by caller in an audit.** An audit covers everything billed to the resource. A
  caller ID that didn't resolve in our tenant still had its 89,238 Decision tokens billed.
  Caller filters belong in the gateway queries (Step 6), not here.
- **Not every billed row has a deployment tag.** On the second resource, `Hosted vCPU Usage`,
  `Hosted Memory Usage`, Speech meters and a $0 `Trial Tokens` meter (45.7 million tokens) had
  no `deployment` tag and matched no log row. Compare those meters on their own, not against the
  token logs.
- **Some Claude rows are internal copies.** A Responses API call to Claude, Grok or DeepSeek
  also writes a row under a Microsoft-internal caller ID with almost the same tokens. Counting
  every caller doubled Claude Opus 5 input in the request log. Azure Monitor metrics count each
  call once.

### Claude is billed differently

> **Update (2026-12-03):** Cost Management now associates CCU-billed Claude consumption with the
> Foundry resource, with model and usage-type breakdowns
> ([Claude cost visibility](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing#claude-cost-visibility)).
> *Observed, not documented:* in the tenants we audited, this applied from 1 November 2026. The
> billing audit's **Claude (CCU)** tab audits it per model, token type and UTC day: see the
> [Claude (CCU) audit](claude-ccu-audit.md). The rest of this section describes the earlier
> Marketplace billing, which still applies to older days.

Claude isn't billed on the Foundry resource. It's billed on Azure Marketplace resources in the
same resource group, in Claude Consumption Units (CCU). A call's tokens are priced at
Anthropic's per-model rates, discounts are applied, and the dollar amount is converted at
1 CCU = $0.01 ([CCU billing](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing),
[Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing)). That means:

- **Audit Claude per resource group, not per deployment.** The Marketplace resource name
  doesn't identify the deployment: our claude-opus-5 usage was billed on a resource named
  `claude-opus-5-5-...`. Match each resource to a deployment by its daily pattern.
- **Use Azure Monitor for Claude tokens, not the diagnostic logs.** The logs' `promptTokens` for
  Claude is uncached input only. Cache reads and cache writes, 99% of Claude's input volume in
  our test, are only in the Monitor metrics `cacheReadInputTokens`, `ephemeral5mInputTokens` and
  `ephemeral1hInputTokens`.
- **Expect gaps you can't explain from tokens.** claude-opus-5-5 billed 301,066 CCU against
  263,595 expected from its tokens. The extra 14% fell on a few days and didn't follow output or
  cache volume. Fast mode, web search or another feature billed outside token counts would
  cause this, but no metric or log shows which. Ask Microsoft support with the dates and
  resource name if the amount matters.
- **Private offers lower the CCU, not the CCU price.** A negotiated Anthropic discount is applied
  when tokens are converted to CCU, so each call meters fewer CCU; 1 CCU stays $0.01. Price
  tokens at your contracted per-model rates before comparing. The estimated cost in the Foundry
  portal doesn't include private-offer discounts.
- **Our Claude plan was a free test plan.** Cost Management showed the CCU quantities at $0, so
  we audited CCU quantities, not dollars.
- **US Data Zone deployments of Claude 4.6 and later cost 1.1x** Anthropic's global rates; earlier
  models always use standard pricing
  ([Data residency pricing](https://platform.claude.com/docs/en/about-claude/pricing#data-residency-pricing)).

### How discounts change the numbers

Discounts change the price of a token, not the number of tokens. Billed quantities should match
your logs whatever discounts you have, so compare quantities first and price them second. Our test
subscription paid list price: on every meter, billed cost equaled billed quantity x list price.

| What changes the price | What you see in Cost Management | What to do in the audit |
|---|---|---|
| **Negotiated prices** (Enterprise Agreement, Microsoft Customer Agreement) and commitment discounts | Costs already use your prices ([Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data)). The Retail Prices API returns list prices, without discounts. | Price logged tokens at your effective rate per meter: billed cost divided by billed quantity. Discounted unit rates are rounded to your currency's precision, so expect small differences. |
| **Cached input** | Its own, cheaper meter per model | Already handled: the audit query splits out cached tokens. |
| **Batch** deployments | Their own meters, 50% below Global Standard ([batch](https://learn.microsoft.com/azure/foundry/openai/how-to/batch)) | Audit batch deployments on their batch meters. We didn't test whether batch jobs appear in the diagnostic logs. |
| **Flex** and **Priority** processing | Their own meters. Flex is 50% below Standard ([Flex processing](https://learn.microsoft.com/azure/foundry/openai/how-to/flex-processing)). Priority has its own rate: twice Standard on gpt-5.4 (list). | Neither log records the tier. Record `service_tier` from each response in your gateway (Step 5), or split Azure Monitor's `ProcessedPromptTokens` and `GeneratedTokens` metrics by `ServiceTierResponse`. |
| **Long context** | Its own meters at higher rates: on gpt-6-astra, input $20 instead of $10 and output $75 instead of $50 per million (list) | The usage log has `longContextPromptTokens`, `longContextCachedTokens`, `longContextCacheWriteTokens` and `longContextGeneratedTokens`. They were 0 in our window, so check how they relate to the totals against the long-context meters. |
| **Data Zone** deployments | Their own meters on the OpenAI models we checked, 10% above Global (list) | Nothing extra: billed rows carry the deployment tag, so each deployment is priced on the meters it was billed on. |
| **Provisioned throughput**, with or without a reservation | Billed per PTU per hour, not per token. A reservation discounts the hourly meter ([provisioned throughput billing](https://learn.microsoft.com/azure/foundry/openai/concepts/provisioned-throughput-billing)). With `ActualCost`, a reservation appears when it's billed and the usage it covers shows $0; `AmortizedCost` spreads it over the term ([amortized costs](https://learn.microsoft.com/azure/cost-management-billing/reservations/view-amortized-costs)). | Tokens can't be priced. Audit PTU hours instead, and change `"ActualCost"` to `"AmortizedCost"` in command 2 below to see the reservation's daily cost. |
| **Claude private offers** | Fewer CCU per token; 1 CCU stays $0.01 | Price tokens at your contracted per-model rates (previous section). |

Also:

- **Credits and taxes aren't in Cost Management's costs**, including prepaid credits
  ([Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data)).
  Compare your usage with Cost Management, then Cost Management with your invoice. Azure
  Prepayment can pay for models sold by Azure, but not for Marketplace charges such as Claude
  ([Plan and manage costs](https://learn.microsoft.com/azure/foundry/concepts/manage-costs)).
- **The open month is an estimate.** Until the invoice is issued, costs can be rerated, and
  tiered prices are estimated at the highest tier. Run the final audit on a closed month.
- **Currency.** The Retail Prices API quotes USD; prices in other currencies are for reference
  only. With a Microsoft Customer Agreement, cost details also include `costInUsd` and the
  exchange rate used
  ([cost details fields](https://learn.microsoft.com/azure/cost-management-billing/automate/understand-usage-details-fields)).
  Claude CCU is denominated in USD.
- **Log Analytics, the cost of this setup, has its own discounts.** See [Cost](#cost).

### How to run the audit

Use whole UTC days, and wait at least a day after the last day before comparing: Cost
Management data arrives hours late. You need **Cost Management Reader** on the subscription or
resource group, plus **Log Analytics Reader** on the workspace.

1. **Logged usage per day and deployment (OpenAI models).** Run in the workspace's **Logs**. It
   works in a shared workspace because it filters on the Foundry resource ID.

   ```kusto
   let foundryId = "<foundry-resource-id>";
   let fromDay = datetime(<first-utc-day>);
   let toDay = datetime(<last-utc-day>);
   AzureDiagnostics
   | where TimeGenerated >= fromDay and TimeGenerated < toDay + 1d
   | where _ResourceId =~ foundryId and Category == "AzureOpenAIRequestUsage"
   | extend u = parse_json(properties_s)
   | summarize arg_max(TimeGenerated, u) by CorrelationId
   | extend InputTokens = tolong(u.promptTokens[0]), CachedTokens = coalesce(tolong(u.cachedTokens[0]), 0),
       CacheWriteTokens = coalesce(tolong(u.cacheWriteTokens[0]), 0), OutputTokens = tolong(u.generatedTokens[0])
   | summarize Requests = count(), UncachedInput = sum(InputTokens - CachedTokens - CacheWriteTokens),
       CachedInput = sum(CachedTokens), CacheWrites = sum(CacheWriteTokens), Output = sum(OutputTokens)
       by Day = format_datetime(TimeGenerated, "yyyyMMdd"), Deployment = tolower(tostring(u.modelDeploymentName))
   | order by Day asc, Deployment asc
   ```

   Replace `<foundry-resource-id>` with `$FOUNDRY_ID` from Step 1, and the days with dates such as
   `2026-10-21`. For other models (Claude, Grok, DeepSeek, Microsoft-Decision-1), use the Azure
   Monitor totals from command 3.

2. **Billed quantity and cost per day, deployment and meter.** Run in Cloud Shell after the
   Step 1 commands. The first command covers the Foundry resource; the second covers Claude's
   Marketplace resources in its resource group. If `nextLink` isn't `null`, the result has more
   pages; use [Cost Management exports](https://learn.microsoft.com/azure/cost-management-billing/costs/tutorial-export-acm-data)
   for long ranges.

   ```bash
   FROM="<first-utc-day>"
   TO="<last-utc-day>"

   az rest --method post \
     --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/providers/Microsoft.CostManagement/query?api-version=2024-08-01" \
     --body '{"type":"ActualCost","timeframe":"Custom","timePeriod":{"from":"'"$FROM"'T00:00:00Z","to":"'"$TO"'T23:59:59Z"},
       "dataset":{"granularity":"Daily",
         "aggregation":{"cost":{"name":"Cost","function":"Sum"},"quantity":{"name":"UsageQuantity","function":"Sum"}},
         "grouping":[{"type":"TagKey","name":"deployment"},{"type":"Dimension","name":"Meter"},{"type":"Dimension","name":"UnitOfMeasure"}],
         "filter":{"dimensions":{"name":"ResourceId","operator":"In","values":["'"$FOUNDRY_ID"'"]}}}}' \
     --query "{columns: properties.columns[].name, rows: properties.rows, nextLink: properties.nextLink}" --output json > billed-foundry.json

   az rest --method post \
     --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/providers/Microsoft.CostManagement/query?api-version=2024-08-01" \
     --body '{"type":"ActualCost","timeframe":"Custom","timePeriod":{"from":"'"$FROM"'T00:00:00Z","to":"'"$TO"'T23:59:59Z"},
       "dataset":{"granularity":"Daily",
         "aggregation":{"cost":{"name":"Cost","function":"Sum"},"quantity":{"name":"UsageQuantity","function":"Sum"}},
         "grouping":[{"type":"Dimension","name":"ResourceId"},{"type":"Dimension","name":"Meter"},{"type":"Dimension","name":"UnitOfMeasure"}],
         "filter":{"and":[{"dimensions":{"name":"MeterCategory","operator":"In","values":["SaaS"]}},
                          {"dimensions":{"name":"ResourceGroupName","operator":"In","values":["'"$FOUNDRY_RG"'"]}}]}}}' \
     --query "{columns: properties.columns[].name, rows: properties.rows, nextLink: properties.nextLink}" --output json > billed-claude.json
   ```

   Each row is cost, quantity, day, then the grouping columns. Quantities are in the meter's unit
   (`1K` or `1M` tokens); multiply before comparing with token counts. Each token type has its
   own meter: for example, `6-astra ShortCo Inp`, `Cd Inp` and `Cd Wr` are uncached input, cached
   input and cache writes. Claude rows show CCU per Marketplace resource. The `Cost` column
   already reflects your negotiated prices and commitment discounts, but not credits or taxes.
   Cost Management throttles this API: if a command returns `Too Many Requests`, wait a minute
   and run it again.

3. **Token totals from Azure Monitor, including Claude's cache tokens.**

   ```bash
   az rest --method get \
     --url "https://management.azure.com${FOUNDRY_ID}/providers/microsoft.insights/metrics?api-version=2024-02-01&metricnames=InputTokens,OutputTokens,cacheReadInputTokens,ephemeral5mInputTokens,ephemeral1hInputTokens&timespan=${FROM}T00:00:00Z/$(date -u -d "$TO + 1 day" +%Y-%m-%d)T00:00:00Z&interval=P1D&aggregation=Total&top=500&\$filter=ModelDeploymentName%20eq%20'*'" \
     --query "value[].{metric: name.value, deployments: timeseries[].{deployment: metadatavalues[0].value, total: sum(data[].total)}}" --output json > monitor-tokens.json
   ```

4. **Compare.**
   - Match the deployment in step 1 to the `deployment` tag in `billed-foundry.json`, and
     each token column to its meter.
   - Expect each to agree within about 1% per deployment.
   - Price the logged tokens at your effective rate for each meter: billed cost divided by
     billed quantity. It already includes your discounts. The
     [Azure Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices)
     gives list prices, which match only if you pay list price; the ratio of the two is your
     discount on that meter.
   - For Claude, price the Monitor tokens at Anthropic's rates, less any private-offer discount,
     and compare with the billed CCU x $0.01.

## Step 7: Control who can read the logs

### What's sensitive here

`AzureDiagnostics` rows for Foundry contain object IDs of callers, partially masked IP addresses
(for example `20.97.9.**`), deployment names and token counts. They contain **no prompt or
response text**: in our test, a marker string sent in every prompt appeared in zero rows of any
table.

### Recommended: a dedicated workspace with narrow access

1. Keep Foundry diagnostics in the dedicated workspace from Step 2.
2. Grant **Log Analytics Reader** on that workspace only to the people who meter usage
   (workspace, then **Access control (IAM)**, then **Add role assignment**).

Note that people with **Owner**, **Contributor** or **Reader** on the subscription or resource
group can still read the workspace's data by default.

### Optional: protected tables (preview)

If you need to block people who hold broad Azure roles too, use
[protected tables](https://learn.microsoft.com/azure/azure-monitor/logs/protected-tables-configure).
The feature is in **preview**. Three things we found when testing it on 2026-10-23 differ from
the Microsoft Learn page:

1. **Use API version `2026-03-01` to set the protection level.** With the page's `2025-02-01`,
   the call returned `Succeeded` but the table stayed unprotected.
2. **Protecting the table alone didn't block an Owner.** The Owner kept reading every row until
   the workspace's data authorization mode was turned on.
3. **Data authorization mode takes `true`, not `"DataActionsOnly"`.** The page's string value
   was rejected with HTTP 400 on both API versions; the boolean, which the `2026-03-01` REST
   reference documents, worked.

After both settings, the Owner's queries returned zero rows. After we granted **Privileged
Monitoring Data Reader** on the workspace, every query path returned the rows again within
about 7 minutes; results flickered between empty and full while the assignment propagated.
Removing the assignment also took several minutes to take effect, so don't treat a removal as
immediate. A second test, on 2026-10-24 in another tenant, behaved the same way. Blocking took
effect within a minute, and access returned 3 minutes after the grant. Blocked queries succeed
with **zero rows and no error**, so an empty result can mean "no access" rather than "no calls".

```bash
TABLE_URL="https://management.azure.com${WORKSPACE_ID}/tables/AzureDiagnostics?api-version=2026-03-01"
az rest --method patch --url "$TABLE_URL" \
  --body '{"properties": {"protectionLevel": "Protected"}}' \
  --query "properties.protectionLevel" --output tsv

WORKSPACE_URL="https://management.azure.com${WORKSPACE_ID}?api-version=2026-03-01"
az rest --method patch --url "$WORKSPACE_URL" \
  --body '{"properties": {"features": {"dataAuthorizationMode": true}}}' \
  --query "properties.features.dataAuthorizationMode" --output tsv

az role assignment create --subscription "$SUBSCRIPTION_ID" --assignee-object-id "<reader-object-id>" \
  --assignee-principal-type User --role "Privileged Monitoring Data Reader" --scope "$WORKSPACE_ID" \
  --query "roleDefinitionId" --output tsv
```

Use `--assignee-principal-type Group` to grant access to a group.

The commands print `Protected`, `true` and the role definition ID. To check the settings at any
time, run these read-only commands:

```bash
az rest --method get --url "https://management.azure.com${WORKSPACE_ID}/tables/AzureDiagnostics?api-version=2026-03-01" \
  --query "{table:name, protectionLevel:properties.protectionLevel, plan:properties.plan, retentionDays:properties.retentionInDays}" --output json

az rest --method get --url "https://management.azure.com${WORKSPACE_ID}?api-version=2026-03-01" \
  --query "properties.features.dataAuthorizationMode" --output tsv

az role assignment list --subscription "$SUBSCRIPTION_ID" --scope "$WORKSPACE_ID" --include-inherited \
  --role "Privileged Monitoring Data Reader" --query "[].{who:principalName, objectId:principalId, principalType:principalType, scope:scope}" --output table
```

`protectionLevel` is `General` (not protected) or `Protected`. The second command prints `true`
when data authorization mode is on, and `false` or nothing when it's off. The third lists who can read
protected tables. Its `who` column is blank when the Azure CLI is signed in to a different tenant
by default, so go by `objectId`. `az monitor log-analytics workspace table show` doesn't return the protection
level, which is why these use `az rest`.

Before you use protected tables, weigh:

- **It's a preview.**
- **It covers the whole table.** In a shared workspace, protecting `AzureDiagnostics` hides every
  resource's diagnostics, not just Foundry's. That's another reason for a dedicated workspace.
- **Data authorization mode applies to the whole workspace.** Everyone who read it through Owner,
  Contributor or Reader loses access to every table until they get a data role: **Privileged
  Monitoring Data Reader** for protected tables, **Log Analytics Data Reader** for the rest.
  That includes the metering team: in our second test, an identity with only **Log Analytics
  Reader** on the workspace also got zero rows, so give the metering team **Privileged
  Monitoring Data Reader** too.
- **Owners can still grant themselves access.** It isn't a hard barrier against administrators,
  but the role assignment is recorded in the Activity Log.

To turn protection off again, remove the role assignments you added, then run:

```bash
az rest --method patch --url "https://management.azure.com${WORKSPACE_ID}?api-version=2026-03-01" \
  --body '{"properties": {"features": {"dataAuthorizationMode": false}}}' \
  --query "properties.features.dataAuthorizationMode" --output tsv

az rest --method patch --url "https://management.azure.com${WORKSPACE_ID}/tables/AzureDiagnostics?api-version=2026-03-01" \
  --body '{"properties": {"protectionLevel": "General"}}' \
  --query "properties.protectionLevel" --output tsv
```

The commands print `false` and `General`. In our test, the Owner and the Log Analytics Reader
could read the rows again as soon as the commands finished.

**Should you raise protected tables with the customer?** Yes, as an optional control, together
with the points above. It's the documented answer to "deny by default, even for admins". Lead
with the dedicated workspace, which answers most concerns without a preview feature. Prompt and
response text never reaches `AzureDiagnostics`, so apply protection wherever that text does live:
your gateway's store, or the Application Insights `AppGenAIContent` table if you use Foundry
tracing with content recording. Microsoft's own guidance protects that table.

## Logging prompts and responses

Foundry's diagnostic logs never hold prompt or response text: only the caller, deployment,
status and token counts. In our test, a unique word sent in every prompt appeared in zero rows
of any table in the workspace (the last query in Step 4). If you need the text, these are the
options:

| Option | Keeps prompt and response? | Which models | Main catch |
|---|---|---|---|
| **Your own gateway (recommended)** | Yes, full bodies | All, including the Anthropic Messages and Decision APIs | You build and secure the store |
| Responses API storage | Yes, 30 days by default | OpenAI; in our test also Grok, DeepSeek and Claude | Fetched one at a time by response ID; no list or search |
| Tracing with content recording | Yes, in Application Insights | Any SDK with an OpenTelemetry instrumentor | Off by default; Microsoft recommends it for development and debugging |
| Stored completions | Yes | Azure OpenAI, Chat Completions only | Documented as retired on 2026-10-15 |
| Diagnostic settings (this guide) | **No** | All | Metadata and token counts only |

- **Your own gateway.**
  - It already sees every request and response body.
  - Store the prompt (or a hash of it), the response, the end user and `apim-request-id`.
  - Join to Foundry's logs on `CorrelationId` for status and tokens.
  - For comparison, API Management's built-in LLM logging writes prompts and completions to the
    `ApiManagementGatewayLlmLog` table
    ([LLM logging](https://learn.microsoft.com/azure/api-management/api-management-howto-llm-logs)).
    You'd only get that by adopting API Management.
- **Responses API storage.**
  - Responses are kept for 30 days and can be retrieved or deleted by ID
    ([Responses API](https://learn.microsoft.com/azure/foundry/openai/how-to/responses)).
  - In our test, storage was on unless the request sent `"store": false`.
  - Storing, retrieving and deleting worked on gpt-4.1, grok-4.3, DeepSeek-V4.1-Flash and
    claude-haiku-4-5. Grok and DeepSeek support is documented
    ([endpoints](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/endpoints));
    Claude support isn't, and it needed `max_output_tokens` above 1024.
  - Listing stored responses returned HTTP 400 with Entra ID authentication, so your gateway still
    has to record each response ID.
  - The Anthropic Messages API stores nothing: fetching a message by ID returned 404
    `api_not_supported`.
- **Tracing with content recording.**
  - Content capture is off by default
    ([client-side tracing](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-agent-client-side)).
  - Microsoft's guidance is to use it for development and debugging and to turn it off in
    production
    ([tracing](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-agent-framework)).
  - Since 2026-09-30 the text lands in the Application Insights `AppGenAIContent` table, which
    can be made a protected table (preview)
    ([sensitive content](https://learn.microsoft.com/azure/foundry/observability/how-to/traces-sensitive-content)).
  - We didn't test this option.
- **Stored completions.**
  - Documented as retired on 2026-10-15, in favor of the Responses API and Agent Traces
    ([retirement](https://learn.microsoft.com/azure/foundry-classic/openai/how-to/stored-completions-retirement)).
  - The [general availability overview](https://learn.microsoft.com/azure/foundry/concepts/general-availability)
    still listed it as preview.
  - In our test on 2026-10-23, `"store": true` still saved a copy. Don't build on it.
- **Calls already made.**
  - If nothing captured the text at the time, Azure can't return it.
  - The exception is stored Responses API calls within 30 days whose response ID you have.
  - Microsoft's abuse monitoring may keep flagged prompts for human review, but customers can't
    read them
    ([data privacy](https://learn.microsoft.com/azure/foundry/responsible-ai/openai/data-privacy),
    [abuse monitoring](https://learn.microsoft.com/azure/foundry/openai/concepts/abuse-monitoring)).

## What we tested

On 2026-10-23, in East US 2, in two runs of 33 calls each. The calls came from a script that
behaved like a gateway: one Entra ID identity and one record per call keyed on
`apim-request-id`. Logs went to new workspaces through the Step 3 setting. The command and query
blocks on this page were extracted from the page itself and run verbatim, with only the
placeholders filled in.

| Provider | Model | APIs | Streaming | Tokens in logs = gateway |
|---|---|---|---|---|
| OpenAI | gpt-4.1 | Chat Completions, Responses | Both | Yes |
| OpenAI | text-embedding-3-small | Embeddings | No | Yes |
| OpenAI | model-router (served gpt-5.6-luna) | Chat Completions | Both | Can't join; logged under a different ID |
| Anthropic | claude-haiku-4-5 | Messages, Responses | Both (Messages) | Yes |
| xAI | grok-4.3 | Chat Completions, Responses | Both | Yes. In run 1, one call arrived only in a second workspace fed by another setting |
| DeepSeek | DeepSeek-V4.1-Flash | Chat Completions | Both | Yes |
| Meta | Llama-4-Maverick-17B-128E-Instruct-FP8 | Chat Completions | Both | Yes |
| Mistral AI | Mistral-Large-3 | Chat Completions | Both | Yes |
| Cohere | cohere-command-a | Chat Completions | Both | Yes |
| Microsoft | Phi-4-mini-instruct | Chat Completions | Both | Yes |
| Microsoft | Microsoft-Decision-1 | Decision | No | Yes |

Also tested:

- **Errors:**
  - 400 (bad parameter) and 429 (throttled) were logged with their status and 0 tokens.
  - 401 (bad token) and 404 (unknown deployment) weren't logged.
  - All of them returned an `apim-request-id`.
- **Nothing identifying the end user reached the logs:** the marker string sent in every prompt,
  the OpenAI `user` value, the hashed Anthropic user ID and `x-ms-client-request-id` all appeared
  in zero rows.
- **Diagnostic settings:** the duplicate-setting `Conflict` error in Step 1.
- **Protected tables:** the steps in Step 7.
- **Second pass, 2026-10-24:**
  - All 15 queries on this page, including those in **Look inside the tables**, ran without
    errors against a workspace holding a day of Foundry logs.
  - The Step 1 checks and the Step 7 read-only checks ran as written.
  - [Invoke-RequestMeteringDemo.ps1](Invoke-RequestMeteringDemo.ps1) ran end to end, with and
    without `-SkipCalls`. Its 8 calls covered claude-haiku-4-5 (Messages), DeepSeek-V4.1-Flash,
    gpt-4.1 (plain, streamed and Responses), grok-4.3, Microsoft-Decision-1 and one 404.
  - Every response returned `apim-request-id`. All 7 calls that reached a model were logged with
    matching tokens, 2 to 4.5 minutes after the call. The 404 wasn't logged, and the prompt marker
    was in zero rows.

- **Audit against Cost Management, 2026-10-24:** 28 days of the same resource's logs (a
  workspace with 30-day retention) against Cost Management, the Retail Prices API and Azure
  Monitor, with the results in [Optional: Audit the totals against Cost Management](#optional-audit-the-totals-against-cost-management).
  The audit query and the three commands ran as written. The subscription pays list price, and
  its Claude plan was a free test plan, so the Claude audit compared CCU quantities, not dollars.
- **Prompt and response storage, 2026-10-23:**
  - Responses API storage on gpt-4.1, grok-4.3, DeepSeek-V4.1-Flash and claude-haiku-4-5:
    store, retrieve and delete worked; listing returned HTTP 400.
  - Stored completions, and fetching a message from the Anthropic Messages API.
  - All with synthetic prompts. Everything stored was deleted and confirmed gone.
- **Second tenant, 2026-10-24:** the whole guide again, in a different tenant and subscription
  (East US 2), with the Azure CLI's default subscription left in the first tenant.
  - **Setup:** Steps 1 to 3 ran as written, after the fixes below. The diagnostic setting went on
    9 existing Foundry resources, each of which already had one created by Azure Policy. Logs
    arrived from all 9.
  - **Gateway identity:** an app's service principal with only the roles in [Roles](#roles).
    `callerObjectId` was its object ID under **Enterprise applications**, not the app
    registration's.
  - **41 calls:** Chat Completions (streamed and not) on OpenAI, xAI, DeepSeek, Meta, Mistral AI,
    Cohere, Microsoft (Phi) and `model-router`; the Responses API on OpenAI and xAI; Embeddings;
    Decision; cache writes on gpt-5.6-terra; errors 400, 401, 404 and 429; and listing models on
    each resource.
  - **Results:** every response returned `apim-request-id`. All 28 calls that reached a model
    under the gateway's identity were logged with matching tokens, 1 to 7 minutes after the call,
    the 400 and 429 errors with 0 tokens. The 401 and 404 calls weren't logged, and `model-router`
    was logged under the same Microsoft-internal ID as in the first tenant. Cache writes matched:
    5,718 tokens written, then 5,718 cached, in the response and the usage log alike. The prompt
    marker, the OpenAI `user` value and `x-ms-client-request-id` were in zero rows.
  - **One row missing:** a list-models call to a resource with three diagnostic settings reached
    the two older settings' workspaces within 2 minutes, but not ours, checked an hour later.
    Every model call arrived.
  - **Queries and script:** all 16 queries ran as written, as an Owner and as the service
    principal. The demo script ran as the service principal and as a user, and again with
    `-SkipCalls`; each run found 10 of 10 calls with matching tokens.
  - **Step 7:** enable, grant, read-only checks and the undo block ran as written on the test
    workspace. **Log Analytics Reader** lost access too.
  - **Audit:** the commands ran as written on 6 days of an existing resource's logs, with the
    results in [the audit section](#optional-audit-the-totals-against-cost-management). Cost
    Management returned `Too Many Requests` on the first two attempts.
  - **Fixed on this page as a result:** Step 1's role commands, which used `--assignee` and failed
    with `Cannot find user or service principal` when the CLI's default tenant differed; Step 2's
    `az group create`, which removed an existing group's tags; two table columns named `type`,
    which the CLI's table output drops; and the demo script's workspace lookup, which used `--ids`
    and so the default tenant.
  - **Skipped:** Claude. Deploying it accepts Anthropic's terms for the organization, so we
    didn't in this tenant.
  - **Aggregation section:** its 5 queries and 3 commands ran as written, with the placeholders
    filled in:
    - The per-user query reproduced the gateway's per-user totals for 10 calls.
    - The Resource Graph join returned region and tags for every resource.
    - The cost and project-metrics commands matched the figures quoted there.
    - The batch metrics command failed while the CLI's default tenant was another one, and worked
      in the CLI's own tenant.
    - Management group and billing scopes weren't tested.

Not tested:

- Least-privilege roles for the person doing the setup.
- Prices other than list-price Standard: negotiated discounts, Batch, Flex, Priority,
  provisioned throughput, reservations, long context and Claude private offers. The guidance in
  [How discounts change the numbers](#how-discounts-change-the-numbers) comes from Microsoft Learn
  and the published meters. The `AmortizedCost` variant of command 2 is documented in the Query
  API reference, but Cost Management was throttling our queries when we tried it.
- A managed identity as the gateway identity (we used a signed-in user and an app's service
  principal).
- Volumes above a few dozen calls.
- The portal clicks. They come from Microsoft Learn; the equivalent commands were tested.

## Cost

Measured row sizes were about 0.65 to 0.87 KB, so a request costs roughly 0.8 KB (one row) to
1.6 KB (OpenAI: a request row plus a usage row). That's about **0.8 to 1.6 GB per million
requests**. At the East US 2 list price of $2.76 per GB ingested (after the first 5 GB each
month, Analytics plan), that's about **$2.20 to $4.40 per million requests**, before retention
charges and discounts. Commitment tiers, from 100 GB a day, cost up to 30% less than
pay-as-you-go, and Enterprise Agreement discounts apply to both
([Azure Monitor Logs cost](https://learn.microsoft.com/azure/azure-monitor/logs/cost-logs)). Your
own rate is the workspace's billed cost divided by the GB it ingested.

`RequestResponse` also logs calls that aren't inference, such as listing models or reading
project settings from the Foundry portal. On one busy test resource these were most of the rows,
so measure your own volume after a day with the **Rows and size by category** query in Step 4.
Check the
[Azure Monitor pricing page](https://azure.microsoft.com/pricing/details/monitor/) for your
region and agreement.

## Remove the test setup

If you set this up only to try it, delete the diagnostic setting first, then the workspace:

```bash
az monitor diagnostic-settings delete --subscription "$SUBSCRIPTION_ID" \
  --resource "$FOUNDRY_ID" --name "$SETTING_NAME"

az monitor log-analytics workspace delete --subscription "$SUBSCRIPTION_ID" \
  --resource-group "$LOG_RG" --workspace-name "$LOG_WORKSPACE" --force true --yes
```

`--force true` deletes the workspace permanently instead of keeping it recoverable for 14 days.

## Sources

- [Enable diagnostic logging for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging): checkbox names; Trace is for Custom question answering only; data can take up to two hours.
- [Monitor model deployments in Microsoft Foundry Models](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models): log categories and portal steps.
- [Supported log categories: Microsoft.CognitiveServices/accounts](https://learn.microsoft.com/azure/azure-monitor/reference/supported-logs/microsoft-cognitiveservices-accounts-logs): every category goes to `AzureDiagnostics`.
- [Diagnostic settings in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/platform/diagnostic-settings): five settings per resource, category groups, the 90-minute expectation, cost controls.
- [Roles, permissions, and security in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/fundamentals/roles-permissions-security): Monitoring Contributor creates diagnostic settings.
- [Create a Log Analytics workspace](https://learn.microsoft.com/azure/azure-monitor/logs/quick-create-workspace): portal steps and permissions.
- [Role-based access control for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/concepts/rbac-foundry): Foundry User for calling deployments with Entra ID.
- [Plan and manage costs for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/concepts/manage-costs): deployment tags in Cost Management, Marketplace models billed under the resource group, reconcile over whole days.
- [Claude Consumption Units (CCU) billing in Microsoft Foundry](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing) and [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing): CCU conversion, per-model rates, 1 CCU = $0.01, 1.1x for US Data Zone on Claude 4.6 and later.
- [Azure Retail Prices REST API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices): list prices per meter, without discounts.
- [Plan and manage costs for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/concepts/manage-costs): the automatic `project` cost tag (preview), Models sold by Azure only.
- [Supported metrics: Microsoft.CognitiveServices/accounts/projects](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-projects-metrics): project agent metrics (preview); `AgentModelEstimatedCost` isn't a billed charge.
- [Metrics in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics) and [the metrics batch API](https://learn.microsoft.com/azure/azure-monitor/metrics/migrate-to-batch-api): 93-day retention; up to 50 resources per batch call in one subscription, region and resource type.
- [Cross-service queries with Azure Resource Graph](https://learn.microsoft.com/azure/azure-monitor/logs/azure-monitor-data-explorer-proxy): `arg()` is in preview and returns at most 1,000 records.
- [Cost Management scopes](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes): subscription, management group and billing scopes.
- [Data processing location for Global and Data Zone deployments](https://learn.microsoft.com/azure/foundry/responsible-ai/openai/data-privacy).
- [Understand Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data): costs use negotiated prices and commitment discounts; credits and taxes aren't included; open-month costs are estimates; rounding.
- [Understand cost details fields](https://learn.microsoft.com/azure/cost-management-billing/automate/understand-usage-details-fields): list (`PayGPrice`), negotiated (`UnitPrice`) and effective (`EffectivePrice`) prices; `costInUsd`.
- [View amortized benefit costs](https://learn.microsoft.com/azure/cost-management-billing/reservations/view-amortized-costs) and [Cost Management Query API](https://learn.microsoft.com/rest/api/cost-management/query/usage?view=rest-cost-management-2024-08-01): actual and amortized cost.
- [Provisioned throughput billing](https://learn.microsoft.com/azure/foundry/openai/concepts/provisioned-throughput-billing), [Global batch](https://learn.microsoft.com/azure/foundry/openai/how-to/batch) and [Flex processing](https://learn.microsoft.com/azure/foundry/openai/how-to/flex-processing): hourly PTU billing and reservations, the batch discount, Flex and Priority tiers, and `service_tier` in responses.
- [Azure Monitor Logs cost calculations](https://learn.microsoft.com/azure/azure-monitor/logs/cost-logs): commitment tiers and Enterprise Agreement discounts.
- [Microsoft Foundry REST reference: Chat](https://learn.microsoft.com/rest/api/microsoft-foundry/azureopenai/chat?view=rest-microsoft-foundry-v1) and [Responses](https://learn.microsoft.com/rest/api/microsoft-foundry/azureopenai/responses?view=rest-microsoft-foundry-v1): `apim-request-id` response header on success and error responses.
- [Deploy and use Microsoft-Decision-1](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/use-foundry-models-microsoft-decision): the decision API path.
- [Configure protected tables in Azure Monitor Logs (preview)](https://learn.microsoft.com/azure/azure-monitor/logs/protected-tables-configure) and [Manage table-level access](https://learn.microsoft.com/azure/azure-monitor/logs/manage-table-access): protection, Privileged Monitoring Data Reader, granular RBAC.
- [Workspaces - Update REST API, 2026-03-01](https://learn.microsoft.com/rest/api/loganalytics/workspaces/update?view=rest-loganalytics-2026-03-01): `dataAuthorizationMode` is a boolean.
- [Restrict access to sensitive content in Microsoft Foundry traces (preview)](https://learn.microsoft.com/azure/foundry/observability/how-to/traces-sensitive-content): protecting `AppGenAIContent`.
- [Azure resource logs: top-level common schema](https://learn.microsoft.com/azure/azure-monitor/platform/resource-logs-schema): `correlationId`.
- [OpenAI Python library](https://github.com/openai/openai-python): `_request_id` reads `x-request-id`; `with_raw_response` exposes headers.
- [Use the Azure OpenAI Responses API](https://learn.microsoft.com/azure/foundry/openai/how-to/responses) and [Endpoints for Microsoft Foundry Models](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/endpoints): response storage and which models support it.
- [Add client-side tracing to Foundry agents](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-agent-client-side) and [Configure tracing for AI agent frameworks](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-agent-framework): content recording off by default, not for production.
- [Migrate from stored completions to Responses API and Agent Traces](https://learn.microsoft.com/azure/foundry-classic/openai/how-to/stored-completions-retirement) and [Microsoft Foundry general availability overview](https://learn.microsoft.com/azure/foundry/concepts/general-availability): stored completions retirement.
- [Set up logging for language model APIs in API Management](https://learn.microsoft.com/azure/api-management/api-management-howto-llm-logs): `ApiManagementGatewayLlmLog`.
- [Data, privacy, and security for Foundry Models sold by Azure](https://learn.microsoft.com/azure/foundry/responsible-ai/openai/data-privacy) and [Abuse monitoring](https://learn.microsoft.com/azure/foundry/openai/concepts/abuse-monitoring): flagged prompts aren't available to customers.
- [Azure Retail Prices API](https://prices.azure.com/api/retail/prices): Log Analytics ingestion list price, queried 2026-10-23.
