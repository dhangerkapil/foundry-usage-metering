# Foundry billing audit: usage records against Cost Management

This is for a team that runs Microsoft Foundry, often behind its own API gateway, and wants to
audit the bill. It adds an Azure Monitor workbook, **Foundry billing audit**, two optional
dashboards in Azure Monitor dashboards with Grafana, and the scripts and Bicep to set them up.

Foundry bills models in two ways, so the audit has two methods:

| | Azure OpenAI and other models billed in tokens | Anthropic Claude, billed in Claude Consumption Units (CCU) |
|---|---|---|
| **The question** | Do the tokens Foundry logged, request by request, add up to the tokens Cost Management billed? | Does the bill carry your contracted discount? |
| **What it compares** | Foundry's per-request logs, and your gateway's record of each request if you send one, with Cost Management's billed tokens, per UTC day, deployment and token type | Azure Monitor's token metrics, priced at Anthropic's list rates, with Cost Management's billed CCU, per UTC day, model, token type and deployment type |
| **How a difference is priced** | At the billed rate: billed cost ÷ billed tokens, which already includes negotiated and commitment prices, before credits and taxes | As an effective discount, 1 − billed CCU ÷ expected CCU at list, against the contracted discount you enter |
| **Finest detail** | The requests behind a day. Cost Management has no per-request data, so a request's cost is an estimate at the billed rate | One UTC day. It doesn't price single requests |
| **Read it in** | The workbook's Audit summary, Daily, Requests, Not comparable and Data checks tabs, or the dashboard **Foundry billing audit: Azure OpenAI and other models** | The workbook's Claude (CCU) tab, or the dashboard **Claude (CCU) billing audit** |

The first method takes its rate from the bill, so it checks quantities, not whether a negotiated
price was applied. The second method is the one that checks a price: Claude's discount, against
Anthropic's list rates. This page covers the first method; the
[Claude (CCU) audit](claude-ccu-audit.md) covers the second.

For models billed in tokens, the audit compares three records:

1. **Your gateway's record of each request.**
2. **Foundry's own per-request logs.**
3. **The bill in Cost Management.**

For each mismatch it shows where the difference comes from.

There are two ways to read both methods. Both run the same queries, as the person viewing them:

- **The workbook**, with seven tabs: Audit summary, Daily, Requests, Not comparable, Claude (CCU),
  Data checks and How to read this.
- **Two dashboards in Azure Monitor dashboards with Grafana**, with no Azure Managed Grafana
  instance: **Foundry billing audit: Azure OpenAI and other models**, whose collapsible rows follow
  the workbook's tabs, and **Claude (CCU) billing audit**. A links bar at the top of each opens the
  other dashboard and the workbook.

[Read it in the workbook or in Grafana](#read-it-in-the-workbook-or-in-grafana) shows where each
tab is in the dashboards, and which roles each view needs.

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
  - [What needs Foundry's diagnostic setting](#what-needs-foundrys-diagnostic-setting)
- [Set it up](#set-it-up)
- [Read it in the workbook or in Grafana](#read-it-in-the-workbook-or-in-grafana)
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

![How the audit checks Azure OpenAI and other models billed in tokens: request records are summed per UTC day, Foundry resource, deployment and token type, compared with the billed rows, priced at the billed rate, given a status, and followed down to the requests behind a day](images/foundry-billing-audit-method.png)

*The method for models billed in tokens, from the request records to a status for each row and the
drill-down to the requests. Editable sources: [draw.io](images/foundry-billing-audit-method.drawio),
[SVG](images/foundry-billing-audit-method.svg). Claude's method is in the
[Claude (CCU) audit](claude-ccu-audit.md#the-method).*

## How it works

![Architecture and data flow of the Foundry billing audit: applications call Microsoft Foundry, optionally through an API gateway that writes its own record of each request; Foundry's diagnostic settings send logs to one or more Foundry logs workspaces; a daily copy writes billed usage, Claude's token metrics, deployments and billed CCU, and Anthropic's list rates read from its pricing page, to the audit workspace; the workbook and two dashboards with Grafana read them as the viewer; the Deploy to Azure button deploys it all](images/foundry-billing-audit-architecture.png)

*Both methods in one picture: what is written as requests happen, what the daily copy reads and
writes, the views, and the access each view needs. Editable sources:
[draw.io](images/foundry-billing-audit-architecture.drawio),
[SVG](images/foundry-billing-audit-architecture.svg). The roles are explained per view under
[Who can see what](#who-can-see-what).*

For models billed in tokens, the workbook and the request-level dashboard compare three records:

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

### What needs Foundry's diagnostic setting

Foundry's per-request logs reach a workspace only through a diagnostic setting
([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs)).
Azure Monitor collects Foundry's token metrics with no configuration
([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics)).
So only the views that read the logs need the setting:

| View | Needs the diagnostic setting? | Why |
|---|---|---|
| Workbook tabs **Audit summary**, **Daily** and **Requests**, and the same rows of the dashboard **Foundry billing audit: Azure OpenAI and other models** | **Yes** | They compare each request's logged tokens, from `AzureDiagnostics`, with the bill and with your gateway's records |
| Workbook tab **Not comparable**, and the dashboard's row | Partly | Rows that come from the bill show without the logs; rows that come from the logs need them |
| Workbook tab **Claude (CCU)** and the dashboard **Claude (CCU) billing audit** | No | They read token metrics, deployments and billed CCU, which the daily copy writes to the audit workspace |
| Workbook tab **Data checks**, and the dashboard's row | Partly | **Fields in Foundry's usage log** needs the logs. **Sources per Foundry resource** reads them too, but works without them and flags a resource that's billed but has no logs. **Copies of billed data from Cost Management** doesn't read them |

The full tables, item by item, with what you see without the setting, are in the
[implementation guide](billing-audit-implementation-guide.md#what-needs-foundrys-diagnostic-setting-and-what-doesnt).

## Set it up

Follow the [implementation guide](billing-audit-implementation-guide.md). In six steps, it checks
the prerequisites and your roles, lets you use your existing workspace and Automation account or
create new ones, deploys the audit for Foundry resources in any subscription, resource group and
region with the **Deploy to Azure** button, checks that it works, and gives people access. It also
covers turning on Foundry's logs, every known problem, how to send your gateway's records, and how
to add the workbook or the two dashboards by hand, for example from your own pipeline. The
[user guide](billing-audit-user-guide.md) explains each workbook tab and the two dashboards with
Grafana, and how to audit a closed month. Every script parameter is in the
[script reference](billing-audit-script-reference.md).

To present the whole audit to a customer, follow the
[billing audit demo runbook](billing-audit-demo-runbook.md): 15 steps in 45 minutes, models billed
in tokens first, then Claude.

## Read it in the workbook or in Grafana

The workbook and the two dashboards show the same audit, from the same queries. The workbook keeps
everything in one place, with Claude as one of its tabs. The dashboards suit teams that prefer
Grafana, and split the audit in two: **Foundry billing audit: Azure OpenAI and other models**
(resource name `foundry-billing-audit`) and **Claude (CCU) billing audit**
(`claude-ccu-billing-audit`). Open them from **Azure Monitor > Workbooks** and **Azure Monitor >
Dashboards with Grafana**; the user guide shows
[how to use the dashboards](billing-audit-user-guide.md#the-same-audit-in-azure-monitor-dashboards-with-grafana).

![The top of the dashboard Foundry billing audit: Azure OpenAI and other models in Azure Monitor dashboards with Grafana: the controls, the links bar, the header, the five headline tiles with their notes and the start of the summary table](images/billing-audit-dashboard-overview.png)

*The top of the request-level dashboard, 30-day window: the controls, the links bar, the header,
the five headline tiles with their notes, and the start of the summary table. A masked real capture
from a non-production tenant: billing, token and request figures, identifiers and the tile counts
are blurred; dates, statuses, model and deployment names are real, and so are the Foundry resources
in scope and the rows with an explained status.*

![The Audit summary tab of the Foundry billing audit workbook, 30-day window](images/billing-audit-workbook-summary.png)

*The same audit in the workbook's **Audit summary** tab, 30-day window. A real capture from a
non-production tenant, masked the same way.*

### Where each tab is

The request-level dashboard has one collapsible row per workbook tab, except Claude (CCU), which is
the other dashboard. **Audit summary** is open when the dashboard opens; expanding another row loads
it. A links bar at the top of each dashboard acts as the tab strip between the two dashboards and the
workbook.

| Workbook tab | In Grafana | What's there, top to bottom |
|---|---|---|
| **Audit summary** | Row **Audit summary** of *Foundry billing audit: Azure OpenAI and other models* | **Foundry resources in scope** (dashboard only), beside the intro; the tiles **Billed (Cost Management)**, **Foundry logs, priced**, **Difference**, **Within tolerance** and **Investigate**, each with its note; **Logged against billed, per deployment and token type**; **The selected row, by UTC day** |
| **Daily** | Row **Daily** | **Billed against Foundry logs, priced, per UTC day**; **Per day and deployment (all token types)**; **Requests behind the selected day and deployment (500 most expensive)** |
| **Requests** | Row **Requests** | **Request window (UTC)** (dashboard only); **Requests in the window, by result**; **One row per request (newest 2,000)**; **Every record for the apim-request-id above** |
| **Not comparable** | Row **Not comparable** | **Not comparable with token logs** |
| **Claude (CCU)** | The dashboard **Claude (CCU) billing audit**, from the links bar | Its panels are listed in the [Claude (CCU) audit](claude-ccu-audit.md#the-dashboard-with-grafana) |
| **Data checks** | Row **Data checks** | **Sources per Foundry resource**; **Fields in Foundry's usage log (watch for new token fields)**; **Copies of billed data from Cost Management** |
| **How to read this** | Row **How to read this** | The workbook's help: sources, statuses and limits. Its Claude part points to the Claude dashboard |

### The controls

The workbook's parameters are controls at the top of the request-level dashboard, with the same
defaults. The Claude (CCU) tab's own parameters are in the
[Claude (CCU) audit](claude-ccu-audit.md#workbook-or-dashboard).

| Workbook parameter | Dashboard control | Default and choices |
|---|---|---|
| **Subscriptions** | None: the subscriptions the deployment searched | The subscriptions set at deployment |
| **Audit workspace** | None: set when deployed | The deployed audit workspace |
| **Foundry logs workspaces** | **Foundry logs workspaces** | The workspaces set at deployment: chosen on the form, or found by the deploy script. The dashboard's default is **All** of them; to change its list, redeploy or edit the variable |
| **Foundry resources** | **Foundry resources** | **All**. Both list Foundry resources of kind AIServices or OpenAI from Azure Resource Graph, as the viewer. The dashboard's **Foundry resources in scope** panel counts the ones selected |
| **Audit window** | The dashboard's time range | **Last 30 days**. Whole UTC days; today and yesterday are always left out |
| **Tolerance (%)** | **Tolerance (%)** | 0.5, **1**, 2 or 5 |
| **Ignore differences under** | **Ignore differences under** | **0.01**, 0.10 or 1.00, in the billing currency |
| **Round cached tokens** | **Round cached tokens** | **Yes**: 128-token steps on GPT-5.5 and earlier, as billed. **No**: the raw usage log |
| Selecting a summary row | **Selected row** | Empty. Set by the drill-down: resource ID\|deployment\|token type |
| Selecting a Daily row | **Selected day** | Empty. Set by the drill-down: resource ID\|deployment\|UTC day |
| **Requests in** (Requests tab) | **Requests in**, **Requests from (UTC)**, **Requests to (UTC)** | **Last 24 hours**; also the last hour, 4, 12 or 48 hours, or 7 days. The workbook also offers a custom range; the dashboard uses Requests from and Requests to instead |
| **Result** (Requests tab) | **Result** | **All** |
| **Look up apim-request-id** (Requests tab) | **Look up apim-request-id** | Empty |

The same two rules hold on both surfaces:

- **Diff % differs by place.** In the summary and the selected row, Diff % (tokens) = 100 ×
  (logged − billed tokens) ÷ billed tokens. On the Daily row, Diff % (cost) = 100 × (logs, priced −
  billed cost) ÷ billed cost. The workbook labels both columns **Diff %**.
- **Costs are in the billing currency.** Diff cost = logs, priced − billed cost. Rate per 1M =
  billed cost ÷ billed tokens × 1,000,000. Logs, priced = logged tokens × the billed rate per token.

### Where the two surfaces differ

- **Panels the workbook hides are always shown in the dashboard, with a message.** Until you select
  something, the workbook shows a one-line hint, and the table appears after you select. The
  dashboard keeps **The selected row, by UTC day**, the requests behind a day and the record lookup
  on screen, and they say what to do: for example *No row selected: select a resource, deployment or
  token type in the table above.*
- **Selecting works differently.** In the workbook, select a row. In the dashboard, select a cell's
  link: a **Resource**, **Deployment** or **Token type** cell offers **Show this row by UTC day**,
  and a **Day**, **Resource** or **Deployment** cell on the Daily row offers **List the requests
  behind this day**. The link fills **Selected row** or **Selected day** at the top. To reset, empty
  that control, or use the panel link **Clear the selected row** or **Clear the selected day**. The
  dashboard also turns each apim-request-id in a day's requests into **Look up this apim-request-id
  (Requests row)**; in the workbook, paste the ID into **Look up apim-request-id** on the Requests
  tab.
- **The request window has its own controls.** A Grafana dashboard has one time range, and it is the
  audit window. So **Requests in** counts back from **Requests to (UTC)**, or from now when that is
  empty, and **Requests from (UTC)** and **Requests to (UTC)** (for example `2026-11-30 14:00`) set
  an earlier window; clear both to go back. **Request window (UTC)** shows the window in use. An
  invalid date, or a from date that isn't before the to date, shows no requests and says why there.
  This panel and **Foundry resources in scope** are the dashboard's only queries that aren't
  workbook queries.
- **The dashboard says how many Foundry resources it reads.** **Foundry resources in scope**, beside
  the Audit summary intro, counts the Foundry resources selected from Azure Resource Graph: *N
  Foundry resources in scope*. With none listed, it shows, in amber: *No Foundry resources listed in
  this scope, so the cost audit isn't assessed. Check the selection, the deployment's filters and
  your read access, or reload if Azure Resource Graph is busy.* An empty selection, the deployment's
  `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` filter, no read access to the
  Foundry resources, or Resource Graph throttling the viewer (HTTP 429) can each leave the list
  empty. **Copies of billed data from Cost Management** and the apim-request-id lookup don't depend
  on the selection and keep their own scope. The workbook doesn't get that far: its **Foundry
  resources** parameter is required, so it asks for a value instead.
- **The links open a new browser tab, and carry nothing across.** The links bar opens the other
  dashboard or the workbook through the Azure portal. Each view keeps its own time range, controls
  and selection: the Claude dashboard opens on its own 30-day period, not the audit window. The
  workbook has no links to the dashboards.
- **Two lists in the dashboard depend on the deployment.** Its **Foundry resources** list is an
  Azure Resource Graph query that runs as the viewer when the dashboard opens, in the subscriptions
  the deployment searched, narrowed the same way when it was deployed with `-FoundryResourceId`,
  `-FoundryResourceGroup` or `-FoundryLocation`. A resource added later in those subscriptions
  appears by itself, unless the deployment named exact resources with `-FoundryResourceId`; one in
  another subscription needs a redeploy. Its **Foundry logs workspaces** are the ones the deployment
  found; to change them, redeploy, or edit the variable and save the dashboard. The workbook's
  pickers list what's in the subscriptions you select.
- **Status colours.** The dashboard colours each status: blue for *Within tolerance* and *Tokens
  match*; deep amber for *Investigate*; light amber for *Input split differs*, *Logged, not billed*,
  *Billed, not logged*, *Tokens differ* and *Not in Foundry logs*; slate for *Not billed (expected)*,
  *No cost*, *Waiting for logs* and *Not in gateway*; lilac for *Billed in CCU (Claude dashboard)*,
  which the workbook calls *Billed in CCU (Claude tab)*. No red or green. The workbook shows a status
  icon.
- **Claude rows point to the Claude dashboard.** The queries return the workbook's values, and the
  dashboard maps three of them for display. The status *Billed in CCU (Claude tab)* shows as *Billed
  in CCU (Claude dashboard)*. On **Not comparable with token logs**, both Claude reasons name the
  Claude dashboard: Claude's logged tokens show *Claude: billed in Claude Consumption Units (CCU),
  not tokens. Compare it in the Claude (CCU) billing audit dashboard (link at the top).*, and billed
  CCU rows show *Claude Consumption Units (CCU), not tokens: compare them with the token metrics in
  the Claude (CCU) billing audit dashboard (link at the top).*
- **Exporting.** The workbook's grids have **Export to CSV**. In the dashboard, a table's **Inspect >
  Data** downloads its rows.

### Who can see what

Every view runs its queries as the person viewing it. Dashboards with Grafana authenticate to their
data sources as the current user only
([Grafana in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview)),
and a dashboard's viewers need **Reader** on it and access to the data its panels query
([share a dashboard](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)).
So each viewer needs read access to what that view reads, and not every view needs every
permission:

1. **Every view:** **Reader** on the workbook or dashboard (for the workbook, **Workbook Reader**
   also works), and a read role on the audit workspace: for the workbook,
   [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac);
   for a dashboard, [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac)
   (or **Monitoring Reader**, which the
   [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
   name). That's all the **Claude (CCU) billing audit** dashboard needs: it reads only its tables in
   the audit workspace.
2. **The workbook and the dashboard Foundry billing audit: Azure OpenAI and other models** also need
   read access to the Foundry resources, for example **Reader** on them or on a scope above them.
   Their **Foundry resources** list queries `Microsoft.CognitiveServices/accounts` through Azure
   Resource Graph as the viewer. Resource Graph returns only resources the viewer can read, and
   across several subscriptions it returns what it can without saying the result is partial
   ([Resource Graph permissions](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)).
   Workspace access alone doesn't list them, and a resource the viewer can't read is left out of the
   audit for that viewer; with none listed, the dashboard's **Foundry resources in scope** says *No
   Foundry resources listed in this scope*. In the workbook, this list is a global parameter that
   every tab filters by, Claude (CCU) included.
3. **The request-level views**, the workbook's request-level tabs and that dashboard, also need the
   same role on the Foundry logs workspaces: for the workbook,
   [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required);
   for the dashboard, [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required)
   (or **Monitoring Reader**, which the
   [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
   name). They query `AzureDiagnostics` there across workspaces, which needs read permission on each
   workspace.

| View | To open it | Audit workspace | Foundry resources | Foundry logs workspaces |
|---|---|---|---|---|
| Workbook: Audit summary, Daily, Requests, Not comparable, Data checks | **Workbook Reader**, or **Reader**, on the workbook | **Log Analytics Reader** | Read access, for the **Foundry resources** list | **Log Analytics Reader** |
| Workbook: Claude (CCU) | The same workbook | **Log Analytics Reader** | Read access: the tab filters by the workbook's **Foundry resources** list | Not read |
| Dashboard **Foundry billing audit: Azure OpenAI and other models** | **Reader** on the dashboard resource | [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) | Read access, for its **Foundry resources** list | [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) |
| Dashboard **Claude (CCU) billing audit** | **Reader** on the dashboard resource | [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) | Not read: its list comes from the copied tables in the audit workspace | Not read |

No viewer needs Cost Management access; only the copy job reads it. Changing a view is separate from
reading it: saving the workbook needs Workbook Contributor, and editing a dashboard needs
Contributor on it
([share a dashboard](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)).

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

**REJECTED: Azure Monitor token metrics instead of the logs, which would need no diagnostic
setting,** because metrics are totals with no request ID: they can't be joined to your gateway's
records or list the requests behind a day, and on the OpenAI path they fold cached input into
`InputTokens` while the cache metric stays `0`
([measured](../README.md#2-cache-tokens-move-in-opposite-directions-by-publisher)). The
[Claude (CCU) audit](claude-ccu-audit.md) does use the metrics: it needs only daily totals, and
Claude's metrics split cache reads and writes.

### Copy billed data into the workspace once a day

A small script reads the Cost Management Query API and writes `FoundryBilledUsage_CL`. This has
four advantages:

- The whole audit is one query, joined on any columns you need.
- Viewers need no access to Cost Management; only the copy job reads it. What each view needs is
  under [Who can see what](#who-can-see-what).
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

**The dashboards keep the same rule.** Every Log Analytics query in both dashboards uses Grafana's
**Query** time-range setting, so the dashboard's time range doesn't filter the tables; the queries
read it only through `$__timeFrom()` and `$__timeTo()`
([Grafana's Azure Monitor query editor](https://grafana.com/docs/grafana/latest/datasources/azure-monitor/query-editor/)).
Keep that setting if you edit a panel.

### Show it in Grafana as two dashboards joined by links

The request-level audit and the Claude audit are two dashboards in Azure Monitor dashboards with
Grafana, and a links bar at the top of each opens the other one and the workbook. The request-level
dashboard runs the 13 queries of the workbook's request-level tabs, with the workbook's parameters
replaced by dashboard variables. The Foundry resources list goes in as `dynamic([...])`, so an
empty list leaves the cost audit with nothing to assess instead of a query error in every panel that
filters by it. The repository's CI step *Grafana dashboard matches the workbook* fails when a
dashboard copy differs from the workbook query. Two small panels have queries of their own:
**Request window (UTC)**, and **Foundry resources in scope**, which is there because an empty
resource scope could otherwise pass for a clean audit. The tiles' notes reuse the tiles' result
through Grafana's Dashboard data source, with no second query.

**REJECTED: one combined dashboard**, because the general audit window and the Claude period are
separate controls that can differ, and they would share one time picker; about 30 heavy queries
would load at once; and the Claude panels would have to change.

**REJECTED: Grafana tabs (dashboard schema v2)**, because we found nothing that documents them for
Azure Monitor dashboards with Grafana, and the deployment uses the classic dashboard JSON that is
proven there.

**REJECTED: a fixed list of Foundry resources in the dashboard**, because resources added later
would be silently left out. The list is an Azure Resource Graph query that runs as the viewer when
the dashboard opens.

### Deploy with one form, onto new or existing resources

The **Deploy to Azure** form deploys everything, including the copy identity's roles. It uses an
existing Log Analytics workspace by default, since most teams have one, and creates a new
Automation account by default. Its **Basics** tab reads the deployer's permissions on the
subscription and says whether they can create resources and assign roles, before anything is
deployed. In an existing Automation account, the deployment adds a runtime environment of its own,
`PowerShell-76-billing-audit`, the runbook and two schedules, and changes nothing else.

**REJECTED: an existing Automation account as the default.** It saves one resource, but every
runbook in an account can use the account's system-assigned managed identity, so it would hand the
copy's access to runbooks the audit doesn't control: reading bills and metrics, and writing rows
into the audit's tables, which would change what the audit reports.

**One Automation account runs one audit.** The copy reads everything its identity can see, so a
second audit in the same account would copy the first one's bills and metrics into its own
workspace, and the reverse; and Automation would keep the first audit's settings for the shared
daily copy. The runbook's description records its audit's resource group, and the form leaves out
accounts that already run another audit.

**REJECTED: per-audit names for the runbook and schedules, so several audits could share one
account.** Each would get its own daily copy, but the account's one identity would hold every
audit's roles, so each copy would still read the other audits' data into its own workspace.

**REJECTED: a fixed ID for the daily copy's job schedule.** It made deploying again update the same
link, but Azure Automation never reuses a deleted job schedule's ID, even in an account created
again with the same name, so an audit removed and deployed again, or deployed into a resource group
deleted and created again, failed. Automation keeps one job schedule per runbook and schedule
anyway, so each deployment asks with a new ID, and gets the existing link when there is one.

When the resource group already holds an audit, the form names the workspace, with its region, and
the Automation account that audit uses, under **Deploying again**, if you choose others: it starts
from its defaults every time; a workspace in another region fails, because the rule can't change
region; and another account would leave the first one's daily copy running.

**REJECTED: a runtime environment named like the common `PowerShell-76`.** In an existing account,
deploying one of the same name would replace that environment, and its packages, under the
runbooks that use it.

**REJECTED: blocking Create when the access check fails.** The check reads only the actions of the
deployer's roles: it can't see conditions or deny assignments, and it can warn about a custom role
that would work. So it warns, and the deployment itself is the final check.

## What we verified

The tests below were run on 2026-10-25, in two tenants, against live data at list price; the last
part, the dashboards with Grafana, was checked on 2026-12-03. Everything below is a *live test* on
our resources, not documented behavior.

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

**The dashboards with Grafana, 2026-12-03:**

- **The request-level dashboard against the workbook.** In the non-production tenant, the workbook's
  request-level queries and their copies in **Foundry billing audit: Azure OpenAI and other models**
  were run with identical literal parameters, and the results compared cell by cell. The first run
  compared 51 query results:
  - a 7-day window (then the default), all 13 queries;
  - a 30-day window, 3 November to 3 December 2026, all 13 queries: 22 summary rows, 32 daily
    rows, 27 not-comparable rows and 16 usage-log fields;
  - the drill-downs with real row, day and request keys, including an *Input split differs* row
    and a *Billed in CCU* row;
  - changed controls: **Round cached tokens** No, **Tolerance (%)** 5 and **Ignore differences
    under** 1.00;
  - custom request windows, and two logs workspaces.
- **49 of the 51 matched.** The two that didn't were rolling request windows, **Requests in** up to
  now. Requests arriving, and log rows landing, between the workbook run and the dashboard run
  changed the newest 2,000 rows: in one of them, 1,999 of the 2,000 rows were identical, and the
  later run had one newer request.
- **The request comparisons were rerun on settled data.** Freezing `now()` doesn't stop rows being
  ingested, so they were run again with a frozen reference time two hours back, and with closed past
  windows set by **Requests from (UTC)** and **Requests to (UTC)**. All of those matched: for
  example 1,988 of 1,988, 2,000 of 2,000 and 1,265 of 1,265 rows, and the apim-request-id lookup 2
  of 2.
- **An independent reviewer** compared all 13 request-level queries, workbook against dashboard,
  with their own runner, in both test tenants. They used the audit window 15 to 22 November 2026,
  requests from 19 to 20 November, **Tolerance (%)** 1, **Ignore differences under** 0.01,
  **Round cached tokens** Yes, and real selected row, day and apim-request-id keys. Comparing rows
  as multisets over every workbook column, at four decimals, they found 0 differing rows. Their run
  used those controls only; the changed controls above were compared in the first run.
- **Not shown by this data:** a positive gateway reconciliation, because the test tenants had no
  gateway records in the windows compared, and a cost difference caused by cached-token rounding.
- **The deployments:** at the time of these checks, both dashboards and the workbook deployed in
  both tenants matched the repository, after the deploy script's substitutions.
- **Changed since:** later the same day, the dashboard's copies started passing the Foundry
  resources list as `dynamic([...])`, which filters the same resources when some are listed and
  leaves the cost audit with nothing to assess, rather than query errors, when none are; and the
  dashboard gained the **Foundry resources in scope** panel. The CI step *Grafana dashboard matches
  the workbook* checks the copies as they are now.

## Limits and risks

- **The per-request token fields changed recently.** Microsoft Learn now documents the fields of
  `AzureOpenAIRequestUsage`
  ([Learn](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#azure-openai-request-usage-fields)),
  including `cacheWriteTokens` and the long-context fields that the usage log gained in mid-October
  2026. Before that, cache writes were counted as ordinary input. Fields can still be added, so the
  Data checks tab lists every field and flags new ones. Your gateway's record, read from the API
  response, is the steadier source.
- **Audit closed months.** Cost Management can rerate the open month until the invoice is issued,
  and its costs exclude credits and taxes. Compare Cost Management with the invoice separately.
- **Some billing isn't per token, so it can't be audited from token logs.** Examples are
  provisioned throughput (billed per hour), hosted agent compute, Speech, and trial tokens. These
  appear under *Not comparable*.
- **Claude is audited on its own tab and dashboard.** It's billed in Claude Consumption Units, on
  the Foundry resource with model and usage-type tags (earlier, on Azure Marketplace resources), and
  its logged input excludes cache reads and writes. The workbook's **Claude (CCU)** tab, and the
  **Claude (CCU) billing audit** dashboard, compare billed CCU with Azure Monitor's token metrics at
  Anthropic's list rates, per model, token type and UTC day, and against your contracted discount:
  see the [Claude (CCU) audit](claude-ccu-audit.md).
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
  Above a handful of logs workspaces, consider one audit per geography, each with its own
  Automation account.
- **Azure Automation was tested in two tenants.** The Deploy to Azure template's runbook, managed
  identity and first-copy schedules ran in a test subscription and in a non-production tenant, and
  the portal steps for a hand-made schedule in one test subscription. We haven't watched a month of
  scheduled daily runs.
- **Existing resources were tested in one subscription.** An existing workspace and Automation
  account in another resource group and region worked through the portal form; in another
  subscription they're untested, because each test tenant has one subscription. Automation accounts
  created before runtime environments existed are untested too.
- **Restated days change the totals.** Cost Management can restate a recent day, so the workbook
  uses the newest copy of each day and leaves out today and yesterday. Azure Monitor can also
  revise a past day's token totals slightly
  ([observed](billing-audit-script-reference.md#rules-for-the-copies)); the newest copy wins there
  too. A copy limited with `-FoundryResourceId` becomes the newest copy of its days and hides every
  other resource's billed rows for them. So the daily copy must cover every resource.
- **One currency label.** The tiles add up billed cost for every selected Foundry resource and show
  one currency, taken from the billed rows. Nothing converts currencies. If your subscriptions are
  billed in different currencies, audit them separately, for example by selecting only the Foundry
  resources of one currency's subscriptions.
- **Dashboards with Grafana have limits of their own:**
  - They don't support alerts, reports, library panels, snapshots, playlists or app plugins
    ([Grafana in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview#limitations)).
    A log alert on the audit workspace can still flag a day out of tolerance; the dashboards can't.
  - A dashboard can't be shared without sharing access to its data: the panels authenticate as the
    current user only. Azure Managed Grafana is the documented option when you need that
    ([solution comparison](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview#solution-comparison)).
  - The request-level dashboard's logs workspaces, and the subscriptions its Foundry resources list
    searches, are set when it's deployed. Redeploy when they change.
  - Its Foundry resources list is an Azure Resource Graph query, and Resource Graph throttles
    queries per user
    ([throttling](https://learn.microsoft.com/azure/governance/resource-graph/overview#throttling)).
    A throttled or empty list leaves the cost audit with nothing to assess; **Foundry resources in
    scope** says so. If Resource Graph is throttling, reload the dashboard in a minute.
  - Each query exists twice, in the workbook and in a dashboard. The CI steps *Grafana dashboard
    matches the workbook* and *Claude (CCU) dashboard matches the workbook* fail when a dashboard's
    copy differs from the workbook's, so change both together.
  - *Observed, not documented (2026-12-03):* after a redeploy, a portal tab that already had the
    dashboard open kept showing the old version, because the portal keeps the open Grafana frame.
    Reloading the portal page showed the new one.

## Data protection

- **What the tables contain:** `FoundryBilledUsage_CL` holds cost data.
  `FoundryGatewayRequests_CL` holds end-user identifiers.
- **What the logs don't contain:** prompt or response text. The guide's
  [Step 7](request-level-metering.md#step-7-control-who-can-read-the-logs) shows how to restrict
  who can read the workspace.
- **Protect end-user identifiers:** send a pseudonymous ID in `end_user` rather than an email
  address, and treat the table as personal data.
- **Who needs which role:** see [Who can see what](#who-can-see-what) for each view, and the
  implementation guide's [roles](billing-audit-implementation-guide.md#6-give-people-access)
  for everyone else. No viewer needs Cost Management access; only the copy job reads it.

## Running cost

- **Log Analytics ingestion:** in our test, a copy run wrote a few hundred rows, a few hundred
  kilobytes. Each gateway record is about 600 bytes, so a million requests is roughly 0.6 GB, at
  your workspace's ingestion rate ([Azure Monitor pricing](https://azure.microsoft.com/pricing/details/monitor/)).
- **Workbooks:** free. Queries in the Analytics tier have no per-query charge.
- **Azure Monitor dashboards with Grafana:** no cost, and no Grafana instance to run
  ([Grafana in Azure Monitor](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview)).
  Their panels run Log Analytics queries, like the workbook's.
- **Azure Automation:** the Basic tier includes 500 job minutes a month, then $0.002 a minute in
  East US 2. In our tests a daily copy took 1 to 11 minutes, longer when Cost Management throttled
  it, so about 30 to 330 minutes a month.

To remove the audit, follow
[Remove everything](billing-audit-implementation-guide.md#remove-everything) in the guide.

## Sources

- [Monitor model deployments in Microsoft Foundry Models: logs](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs) and [metrics](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics): resource logs must be routed with a diagnostic setting before you can keep or query them; Azure Monitor collects the metrics with no configuration (checked 2026-12-03)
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
- [Query across resources, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required): read permission on each workspace queried, as Log Analytics Reader gives (checked 2026-12-03)
- [Visualize Azure Monitor data with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview): dashboards with Grafana at no cost, Azure Monitor Logs and Azure Resource Graph as data sources, data sources authenticated as the current user only, and the features not supported (checked 2026-12-03)
- [Use Azure Monitor dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards): Reader to view a dashboard, Contributor to edit it, viewers need access to its data sources, and Monitoring Reader named for Azure Monitor data (checked 2026-12-03)
- [Manage access to Log Analytics workspaces](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac): Log Analytics Reader can view and search all monitoring data (checked 2026-12-03)
- [Resource Graph permissions](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph): results only for resources the caller can read, and partial results across subscriptions without any indication (checked 2026-12-03)
- [Resource Graph throttling](https://learn.microsoft.com/azure/governance/resource-graph/overview#throttling): queries are throttled per user (checked 2026-12-03)
- [Azure Monitor query editor in Grafana](https://grafana.com/docs/grafana/latest/datasources/azure-monitor/query-editor/): a Logs query's time-range setting, **Query** or **Dashboard** (checked 2026-12-03)
- *Live test*, 2026-12-03: the request-level dashboard against the workbook in a non-production tenant (49 of 51 results matched on the first run; the two rolling request windows matched when rerun on settled data), and an independent reviewer's comparison of all 13 queries in both test tenants, as described in [What we verified](#what-we-verified)
