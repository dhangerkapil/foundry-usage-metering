# Billing audit: Foundry's per-request logs against Cost Management

This is for a team that runs its own API gateway in front of Microsoft Foundry and wants to audit
the bill. They keep a record of every request, add the records up, and check the totals against
what Cost Management charged.

It adds an Azure Monitor workbook, **Foundry billing audit**, and the scripts and Bicep to set it
up. The workbook compares three records:

1. **Your gateway's record of each request.**
2. **Foundry's own per-request logs.**
3. **The bill in Cost Management.**

For each mismatch it shows where the difference comes from.

**Result in two live tests:** for the days tested, Foundry's per-request logs priced at the billed
rate came within 0.03% of Cost Management.

| Test | Billed (Cost Management) | Foundry logs, priced | Difference |
|---|---|---|---|
| Resource A, 6 days, every model deployed on it | $555.25 | $555.37 | +0.022% |
| Second tenant, 7 resources, 6 days | $400.78 | $400.74 | -0.008% |

The workbook also reproduces, to the cent, the two audits done by hand in
[Request-level metering](request-level-metering.md#optional-audit-the-totals-against-cost-management).
See [What we verified](#what-we-verified).

- [What "request level" can and can't mean here](#what-request-level-can-and-cant-mean-here)
- [How it works](#how-it-works)
- [Set it up](#set-it-up)
- [Design choices, and what we rejected](#design-choices-and-what-we-rejected)
- [What we verified](#what-we-verified)
- [Limits and risks](#limits-and-risks)
- [Data protection](#data-protection)
- [Running cost](#running-cost)
- [Sources](#sources)

## What "request level" can and can't mean here

**Cost Management has no per-request data.** The most detailed it gets is:

- one UTC day,
- one deployment (the `deployment` tag on the billed row),
- one meter, with each token type on its own meter: input, cached input, cache writes and
  output, and long-context and batch variants
  ([cost details fields](https://learn.microsoft.com/azure/cost-management-billing/automate/understand-usage-details-fields)).

So no single request can be matched to a line on the bill. What can be audited at request level
is **whether the requests add up to the bill**. The audit works in four steps:

1. Keep one record per request.
2. Add the records up to Cost Management's level of detail.
3. Compare token counts.
4. Price the difference.

When a day doesn't add up, you can list the requests behind it.

## How it works

```mermaid
flowchart LR
    users[Apps and users] --> gw[Your API gateway]
    gw -->|request| foundry[Microsoft Foundry]
    foundry -->|response, apim-request-id, usage| gw
    foundry -->|diagnostic setting| logs[("Foundry logs workspaces<br/>AzureDiagnostics")]
    gw -->|Logs Ingestion API| gwt[("FoundryGatewayRequests_CL")]
    cm[Cost Management<br/>Query API] -->|daily copy| bt[("FoundryBilledUsage_CL")]
    gwt --- audit[(Audit workspace)]
    bt --- audit
    logs --> wb[Workbook:<br/>Foundry billing audit]
    audit --> wb
```

The workbook compares three records:

| Record | Detail | Who writes it | Table |
|---|---|---|---|
| Your gateway's record | One per request | Your gateway, from the response it received | `FoundryGatewayRequests_CL` |
| Foundry's usage log | One per request | Foundry, through a diagnostic setting | `AzureDiagnostics`, categories `AzureOpenAIRequestUsage` and `RequestResponse` |
| The bill | Day × deployment × meter | Cost Management, copied daily by a script | `FoundryBilledUsage_CL` |

The three records connect in a chain:

- **Gateway to Foundry, per request.** They join on `apim-request-id`, a response header that
  Foundry also logs as `CorrelationId`.
- **Foundry to the bill, per day, deployment and token type.** The requests are added up to that
  level and compared with the billed rows.

The chain shows where a gap comes from:

| What you see | What it means |
|---|---|
| A request in Foundry's logs with no gateway record | The call reached Foundry without going through the gateway, or the gateway didn't record it. |
| A gateway record that isn't in Foundry's logs | A log row was never delivered. |
| A day where the logs and the bill differ | A billing difference. |

**Why the gateway record matters:** without it, you would only be checking Microsoft's logs
against Microsoft's bill. The gateway record is your own count, taken from each response as it
came back.

## Set it up

Follow the [implementation guide](billing-audit-implementation-guide.md). It deploys the audit
for Foundry resources in any subscription, resource group and region (Part 1), copies billed
usage every day (Part 3), sends your gateway's records (Part 4), explains each workbook tab
(Part 5) and audits a closed month (Part 6). It also lists every role, script parameter and
known problem.

## Design choices, and what we rejected

### Compare token counts first, then price them

Token counts should match whatever discounts you have. Prices then turn the token difference into
money. Comparing dollars directly mixes up the two causes: a negotiated price and a missing request
both show up as "dollars differ".

### Price at the billed rate, not list price

The rate is billed cost ÷ billed tokens, for each deployment and token type over the window. Cost
Management already applies negotiated prices and commitment discounts, but not credits or taxes
([Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data)).
So the rate needs no price table, and the difference column shows the real money at stake.

When one deployment is billed on more than one meter for the same token type, for example
Standard and Priority, the rate is a blend of them. The logs don't record the service tier, so
nothing finer is possible from the logs alone.

**Rejected: list prices from the Azure Retail Prices API.** They are wrong for anyone with a
negotiated agreement
([Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices)).

### Choose the log source per model, and drop Microsoft's internal copies

**OpenAI models and model-router: the usage log, `AzureOpenAIRequestUsage`.** It splits input
into uncached, cached and cache-write tokens, which are three meters at three prices.

**Other models (Grok, DeepSeek, Llama, Mistral, Cohere, Microsoft-Decision-1, and Batch jobs):
the request log, `RequestResponse`.** They appear only there. Rows are kept only if they have a
deployment and token counts.

**Microsoft's internal copies are dropped.** A Responses API call to Claude, Grok or DeepSeek also
writes a copy under a Microsoft-internal caller ID (`8bf6f34b-…`), which would otherwise double
the tokens.

**Duplicate records are removed.** Each request is kept once, by `CorrelationId`, because a
record can be ingested more than once.

**Rejected: the request log for every model.** It missed 0% to 1.6% of billed tokens and doesn't
split cached input
([guide](request-level-metering.md#what-adds-up-and-what-doesnt)).

### Copy billed data into the workspace once a day

A small script reads the Cost Management Query API and writes `FoundryBilledUsage_CL`. This has
four advantages:

- The whole audit is one query, joined on any columns you need.
- Viewers need only Log Analytics Reader; only the copy job needs Cost Management access.
- A log alert can flag a day out of tolerance.
- Every copy is kept with a `RunId`, so you can see how Cost Management restated a day. The
  workbook uses the latest copy of each subscription and day.

Each run also writes a `(copy coverage)` row for every day, so a day with nothing billed still
counts as copied.

**Rejected: the workbook calling Cost Management directly.** It needs no extra pieces, but:

- Workbooks follow paged results only for GET requests, and the cost query is a POST
  ([Workbooks data sources](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-data-sources)).
- Every viewer would need access to cost data.
- The API throttles; our own copy hit HTTP 429 and retried.
- Log alerts can't read it.

**Rejected: Cost Management exports into storage** for this setup. Exports are Microsoft's
recommendation for large volumes of cost data
([cost details best practices](https://learn.microsoft.com/azure/cost-management-billing/automate/usage-details-best-practices)).
For only the Foundry rows, they add a storage account and a load step that the script avoids. If
you already export cost data, for example to FinOps hubs, point the workbook at that instead.

### Audit by UTC day, deployment and token type

This is the most detailed level that both sources share. Cost Management dates usage in UTC, and
its `deployment` tag matches the log's `modelDeploymentName`. Model names don't join: meter names
are abbreviations, and one model can sit behind several deployments.

### Map meters to token types with rules, and show what doesn't map

Meter names differ between models (`Inp`, `inp`, `Input`; `Opt`, `Outp`, `Output`; `Cd Inp`,
`cached Inp`; `Cd Wr`). The workbook maps them by keyword:

- **Cache write:** `Cd Wr` or `cached Wr`.
- **Cached input:** `Cd Inp` or `cached Inp`.
- **Router fee:** `Model Routers`.
- **Input:** `Inp`, `inp` or `Input`.
- **Output:** `Outp`, `Opt` or `Output`.
- **Embeddings and Decision:** these bill a single input meter, so they map to input.

Anything the rules don't cover, and every meter billed per hour, per GB or per character, goes to
*Not comparable*, so nothing drops out without a trace. To support a new naming pattern, add a
rule to the `case()` in the shared query.

### Count cached tokens the way they are billed

On GPT-5.5 and earlier models, Azure counts cache hits after the first 1,024 tokens in 128-token
steps ([prompt caching](https://learn.microsoft.com/azure/foundry/openai/how-to/prompt-caching)).
Two sources report the rounded count, and one doesn't:

| Source | Count |
|---|---|
| Cost Management | Rounded to 128-token steps |
| The API response (your gateway's `cached_tokens`) | Rounded to 128-token steps |
| Foundry's usage log | Exact |

With **Round cached tokens** on (the default), the workbook rounds the usage log's cached count
down to a multiple of 128 for those models before comparing. The tokens it removes are counted as
uncached input, as the bill does.

With it off, every cached call in the Requests tab shows *Tokens differ*, and the summary's cached
and uncached rows drift by a few percent. Total input still matches either way.

### Mark "input split differs" separately

On the GPT-5.6 models, the bill moved 1% to 9% of input between uncached, cached and cache-write
tokens relative to the usage log, while the total input matched. That is a real difference, but
it isn't missing usage, and its cost effect was cents. A separate status keeps it from hiding a
real *Investigate* row.

### Keep the gateway record in the guide's format

The gateway table's columns are the guide's Step 5 record, so a gateway that already writes that
record can send it as-is. The data collection rule turns `timestamp_utc` into `TimeGenerated`.

### Two workbook details that matter

**Each query sets its own time.** The workbook gives every query a 400-day time range, and each
query filters to the audit window itself. The billed table's `TimeGenerated` is when it was
copied, not the billed day, so the workbook's time range must not filter it.

**A zero time range returns nothing.** A query time range of zero ("set in query") made the
portal send `timespan=PT0S`, which returned no rows. We saw this in the portal and fixed it.

## What we verified

All tests were run on 2026-10-25, in two tenants, against live data. Everything below is a
*live test* on our resources at list price, not documented behavior.

**The deployment:**

- `main.bicep` deployed in both tenants: a new workspace and a new resource group in one, and an
  existing resource group in the other.
- Both custom tables, the data collection rule, the role and the workbook were created, and the
  first upload through the Logs Ingestion API succeeded.

**The copy script:**

- It read 290 billed rows ($491.42) across 7 Foundry resources in one tenant, and 685 rows
  ($8,638.72) across 2 resources in the other.
- It retried an HTTP 429 from Cost Management and finished.
- The rows in the workspace matched the totals it printed.

**The workbook's queries against the manual audits in the guide:**

| Window and scope | Hand-run audit (guide) | Workbook |
|---|---|---|
| 2026-10-17 to 10-22, one resource, 5 OpenAI deployments, rounding off | $369.15 vs $369.49 | $369.15 vs $369.49 (-0.091%) |
| 2026-10-17 to 10-22, one resource, OpenAI models, rounding off | $500.22 vs $500.14 | $500.22 vs $500.14 (+0.017%) |
| Same first resource, rounding on | not in the guide | $369.38 vs $369.49 (-0.028%) |

**The full audit, 2026-10-18 to 10-23, every Foundry resource:**

| Tenant | Billed | Logs, priced | Difference | Rows within tolerance | Investigate |
|---|---|---|---|---|---|
| First | $555.25 | $555.37 | +0.022% | 27 of 36 | 0 |
| Second | $400.78 | $400.74 | -0.008% | 26 of 39 | 2 |

The rows not within tolerance had explained statuses: *Input split differs*, Claude *Billed
elsewhere*, Decision output *Not billed (expected)*, and a model billed without a deployment tag.

The two *Investigate* rows were output tokens on two GPT-5.6 deployments, billed 1.4% and 7.6%
below the usage log. The guide had already recorded the second as unexplained.

**Model coverage:** Batch, Microsoft-Decision-1, embeddings, Grok, DeepSeek, Llama, Mistral,
Cohere, model-router (including its router fee) and the GPT-4.1, 5.x and 6 families all matched
their bill within tolerance.

**Gateway reconciliation, 12 live calls to gpt-4.1-mini in each tenant:**

- All 24 gateway records matched Foundry's logs on input, cached, cache-write and output tokens.
- Before cached rounding was added to the Requests tab, 10 of 12 showed *Tokens differ*. The
  response reported 2,560 cached tokens where the usage log had 2,615 or 2,631.
- Foundry's logs arrived in 2 to 4 minutes. The first gateway records in a new table took about
  6 minutes.

**The workbook in the Azure portal:** every tab rendered with data, both drill-downs worked (a
summary row to its days, a day to its requests), and its numbers matched the API runs. Every one
of its 13 queries also ran without errors in both tenants through the Log Analytics API.

**Importing the workbook by hand:** we pasted the gallery template into the Advanced Editor of a
new workbook and selected the subscription and the logs workspace. It gave the same tiles as the
deployed workbook: $400.78 billed against $400.74 priced logs.

**The daily copy in Azure Automation, set up in the portal:**

- **Setup:** the runbook ran on a PowerShell 7.6 runtime environment with the account's managed
  identity.
- **Dry run:** the test pane's dry run read 290 billed rows ($483.33) on 7 resources.
- **First real job:** it took 36 seconds and sent 344 rows. They reached the table 4 seconds
  after the job ended, and the workbook listed the run as the newest copy.
- **Schedule:** a daily schedule at 06:00 UTC was linked with the three values we typed. No
  dates were stored, so each run uses the default window.
- **One problem found and fixed:** the script used to take `[string[]] $SubscriptionId`.
  Azure Automation parses array parameters as JSON, so a plain subscription ID made every job
  fail in under a second with no output. The parameters are now plain strings.
- **A restated day:** between the morning copy and the Automation copy, Cost Management halved
  its figures for 2026-10-24, from $16.18 to $8.09. The newer copy replaced the older one. The
  audit window already left that day out, because it was yesterday.

## Limits and risks

- **The per-request token fields aren't documented.** Microsoft Learn doesn't document them, and
  the usage log gained `cacheWriteTokens` and the long-context fields in mid-October 2026. Before
  that, cache writes were counted as ordinary input. The Data checks tab lists every field and
  flags new ones. Confirm the fields with Microsoft before you treat them as audit evidence. Your
  gateway's record, read from the API response, is the steadier source.
- **Audit closed months.** Cost Management can rerate the open month until the invoice is issued,
  and its costs exclude credits and taxes. Compare Cost Management with the invoice separately.
- **Some billing isn't per token, so it can't be audited from token logs.** Examples are
  provisioned throughput (billed per hour), hosted agent compute, Speech, and trial tokens. These
  appear under *Not comparable*.
- **Claude is audited on its own tab.** It's billed in Claude Consumption Units, on the Foundry
  resource with model and usage-type tags (earlier, on Azure Marketplace resources), and its logged
  input excludes cache reads and writes. The workbook's **Claude (CCU)** tab compares billed CCU
  with Azure Monitor's token metrics at Anthropic's list rates, per model, token type and UTC day,
  and against your contracted discount: see the [Claude (CCU) audit](claude-ccu-audit.md).
- **Service tier isn't logged.** Flex and Priority have their own meters, but the logs don't
  record the tier, so the summary blends their rates per deployment. Record `service_tier` in your
  gateway to split them.
- **Log retention limits how far back you can audit.** Keep every logs workspace's retention at
  least as long as your audit window plus a month. The audit tables default to 90 days. The
  governance workspaces in our test keep 30 days, which is too short for a monthly audit.
- **Several logs workspaces stamp different times.** When a resource sends its logs to more
  than one workspace, each workspace gives the usage-log row its own `TimeGenerated`. In our test
  (*Live test*, 2026-10-26, 3,485 requests over two days) no request had the same time in both;
  the median gap was 3 seconds and the largest 16 minutes. The request log's times matched. Each
  request is still counted once, but a request made within minutes of midnight UTC can fall on
  either day. Totals over several days aren't affected: with one, two and three workspaces, the
  audit returned the same results.
- **Cross-workspace queries have a ceiling.** One query can include up to 100 workspaces, and it
  slows down with many
  ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#considerations)).
  Above a handful of logs workspaces, consider one audit per geography.
- **Azure Automation was tested in one tenant.** The runbook, its managed identity and the daily
  schedule worked in one test subscription, set up in the portal. We haven't watched a month of
  scheduled runs.
- **Restated days change the totals.** Cost Management can restate a recent day, so the workbook
  uses the newest copy of each day and leaves out today and yesterday. A copy limited with
  `-FoundryResourceId` becomes the newest copy of its days and hides every other resource's
  billed rows for them. So the daily copy must cover every resource.

## Data protection

- **What the tables contain:** `FoundryBilledUsage_CL` holds cost data.
  `FoundryGatewayRequests_CL` holds end-user identifiers.
- **What the logs don't contain:** prompt or response text. The guide's
  [Step 7](request-level-metering.md#step-7-control-who-can-read-the-logs) shows how to restrict
  who can read the workspace.
- **Protect end-user identifiers:** send a pseudonymous ID in `end_user` rather than an email
  address, and treat the table as personal data.
- **Who needs which role:** see the implementation guide's
  [permissions](billing-audit-implementation-guide.md#2-check-the-permissions). Viewers need only
  Log Analytics Reader; only the copy job reads Cost Management.

## Running cost

- **Log Analytics ingestion:** in our test, a copy run wrote a few hundred rows, a few hundred
  kilobytes. Each gateway record is about 600 bytes, so a million requests is roughly 0.6 GB, at
  your workspace's ingestion rate ([Azure Monitor pricing](https://azure.microsoft.com/pricing/details/monitor/)).
- **Workbooks:** free. Queries in the Analytics tier have no per-query charge.
- **Azure Automation, if you use it:** the Basic tier includes 500 job minutes a month, then
  $0.002 a minute in East US 2. A daily run of under a minute uses about 30 minutes a month.

To remove the audit, follow
[Remove everything](billing-audit-implementation-guide.md#remove-everything) in the guide.

## Sources

- [Logs Ingestion API in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview): custom tables, data collection rules, stream names, Monitoring Metrics Publisher; the rule's region must match the workspace's (*Live*, updated 2026-10-15)
- [Azure Workbooks data sources](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-data-sources): ARM POST, paging only for GET (*Live*, 2026-04-02)
- [Workbooks and Resource Manager templates](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-automate): `sourceId` "Azure Monitor" puts a workbook in the Monitor gallery (*Live*, 2026-04-02)
- [Cost details best practices](https://learn.microsoft.com/azure/cost-management-billing/automate/usage-details-best-practices): exports recommended at scale (*Live*)
- [Understand Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data): negotiated prices included, credits and taxes excluded
- [Prompt caching](https://learn.microsoft.com/azure/foundry/openai/how-to/prompt-caching): 128-token increments on GPT-5.5 and earlier
- [Managed identity in Azure Automation](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation) and [runbook types](https://learn.microsoft.com/azure/automation/automation-runbook-types): `IDENTITY_ENDPOINT`, PowerShell 7.6 and 7.4 supported (*Live*)
- [What's new in Azure Automation](https://learn.microsoft.com/azure/automation/whats-new): PowerShell 7.6 generally available, July 2026; [PowerShell support lifecycle](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle): 7.4 support ends 2026-11-10 (*Live*)
- [Request-level metering](request-level-metering.md): the gateway record, the joins and the manual audit this automates
- *Live test*, 2026-10-25: two tenants, East US 2, deployments, copies, the audit, 24 gateway calls and the workbook in the portal, as described above
- *Live test*, 2026-10-25: one test subscription, East US 2, the Azure Automation runbook, schedule and manual workbook import, as described above
- *Live test*, 2026-10-26: one test subscription with Foundry resources in four regions: discovery across subscriptions, new workspaces in Sweden Central and North Europe, an existing workspace in another resource group, copies with `*`, the demo across three regions, and the workbook with one to three logs workspaces ([details](billing-audit-implementation-guide.md#sources))
- [Query across resources](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#considerations): up to 100 workspaces per query (*Live*, 2026-09-21)
