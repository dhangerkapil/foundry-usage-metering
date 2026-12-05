# User guide: Foundry billing audit

This guide explains how to read the Foundry billing audit once it's deployed: the workbook, the two
dashboards in Azure Monitor dashboards with Grafana, the live demo and the monthly review. To deploy
the audit, follow the [implementation guide](billing-audit-implementation-guide.md). For why it's
built this way, see the [design document](billing-audit.md).

To read the audit, you need read access to the workbook or the dashboards, to the audit workspace
and the Foundry logs workspaces, and to the Foundry resources: see
[Roles you need](billing-audit-implementation-guide.md#to-read-the-audit), under **To read the
audit**.

- [Use the workbook](#use-the-workbook)
  - [Open it and set the parameters](#open-it-and-set-the-parameters)
  - [Step 1: Check the data on Data checks](#step-1-check-the-data-on-data-checks)
  - [Step 2: Read the Audit summary](#step-2-read-the-audit-summary)
  - [Step 3: Find the day on the Daily tab](#step-3-find-the-day-on-the-daily-tab)
  - [Step 4: Check single requests on the Requests tab](#step-4-check-single-requests-on-the-requests-tab)
  - [Step 5: Review Not comparable](#step-5-review-not-comparable)
  - [Step 6: Check Claude's discount on the Claude (CCU) tab](#step-6-check-claudes-discount-on-the-claude-ccu-tab)
  - [The same audit in Azure Monitor dashboards with Grafana](#the-same-audit-in-azure-monitor-dashboards-with-grafana)
  - [Run the live demo](#run-the-live-demo)
- [Audit a closed month](#audit-a-closed-month)
- [Sources](#sources)

## Use the workbook

The workbook has seven tabs:

| Tab | What it answers |
|---|---|
| **Audit summary** | Do the logs add up to the bill? One row per deployment and token type. |
| **Daily** | Which day differs, and which requests are behind it? |
| **Requests** | Does each gateway record match Foundry's logs? |
| **Not comparable** | What's billed that token logs can't explain, and what's logged but billed elsewhere? |
| **Claude (CCU)** | Does Claude's bill carry the contracted discount? Billed CCU against the same tokens at Anthropic's list rates ([how it works](claude-ccu-audit.md)). |
| **Data checks** | Is every source present, and has the usage log gained new fields? |
| **How to read this** | The statuses and data sources, inside the workbook. |

Work through them in the order of the steps below: check the data first, then the totals, then
the days and the requests. If you deployed the dashboards with Grafana, the same tabs, except
Claude (CCU), are the rows of the request-level dashboard, and Claude (CCU) is a dashboard of its own:
see [The same audit in Azure Monitor dashboards with Grafana](#the-same-audit-in-azure-monitor-dashboards-with-grafana).

The screenshots in this guide are masked real captures from a non-production tenant, with the audit
window set to the last 30 days, and billing, token and request figures and identifiers blurred.
Their dates, statuses, model and deployment names are real, and so are the counts left readable.

### Open it and set the parameters

1. In the Azure portal, open **Monitor** > **Workbooks** > **Foundry billing audit**. Or use the
   deployment's `workbookUrl` output, or the link the deploy script printed.
2. Check the parameters at the top:

   | Parameter | What to choose | Default |
   |---|---|---|
   | **Subscriptions** | The subscriptions with the Foundry resources and the workspaces | Set at deployment: the subscriptions of the audit, the Foundry resources and the workspaces |
   | **Audit workspace** | The workspace with `FoundryBilledUsage_CL` and `FoundryGatewayRequests_CL` | The deployed one |
   | **Foundry logs workspaces** | Every workspace that receives Foundry's diagnostic logs, for example one per region. A request logged in several is counted once. | Set at deployment: chosen on the form, or found by the deploy script |
   | **Foundry resources** | The Foundry resources to audit | All of them |
   | **Audit window** | Whole UTC days to audit. Today and yesterday are always left out. | **Last 30 days** |
   | **Tolerance (%)** | The token difference that counts as a match | **1** |
   | **Ignore differences under** | A cost difference below this, in the billing currency, counts as a match | **0.01** |
   | **Round cached tokens** | **Yes** compares cached tokens in 128-token steps, the way they're billed | **Yes** |

   The tiles on **Audit summary** show the UTC days being audited.

Every grid has a filter box and **Export to CSV**.

### Step 1: Check the data on Data checks

Open **Data checks** before you read anything else. The **Sources per Foundry resource** grid has
one row per resource, and the **Check** column must say **OK**.

| Check says | What it means | What to do |
|---|---|---|
| **OK** | Billed data is copied for every day of the window, and the resource has Foundry logs. It doesn't need a log on every day, and request-log requests can be management or list calls without tokens | Compare **Days with logs** with **Days in window**, and read **Last log**, for gaps in the logs |
| *No billed data copied for this subscription. Run Copy-FoundryBilledUsage.ps1.* | No copy has run for the subscription, or the copy identity can't read its cost | Wait for the daily copy, or [copy now](billing-audit-implementation-guide.md#5-check-that-it-works). For a subscription added later, deploy again with its Foundry resources selected, so the copy identity gets its role ([Copy every day](billing-audit-implementation-guide.md#copy-every-day)) |
| *Billed data copied for N of M days. Run the copy for the missing days.* | Some days in the window were never copied | Run the copy with `-From` and `-To` covering the missing days |
| *Billed but no Foundry logs: check the diagnostic setting and the Foundry logs workspaces.* | Usage was billed, but none of the selected logs workspaces has its logs | Check the diagnostic setting, and add its workspace to **Foundry logs workspaces** |
| *No logs and no billed cost in the window.* | The resource wasn't used | Clear it from **Foundry resources**, or ignore it |

The other columns show:

- **Gateway records:** how many gateway records each resource has.
- **Last log** and **Last copy:** when each source last arrived. The workbook shows them in your Azure portal time zone; the dashboard with Grafana shows them in UTC as **Last log (UTC)** and **Last copy (UTC)**.

The tab has two more grids:

- **Fields in Foundry's usage log:** lists every field in the usage log, with **NEW** and
  **Check** rows first. Any field marked **NEW** is unknown to the workbook. It may be billed on its
  own meter, so check it before you trust the totals.
- **Copies of billed data from Cost Management:** the 50 newest copies in the last 60 days, newest
  first, for every subscription copied into the audit workspace, whatever the audit window.

![The Data checks tab of the workbook: Sources per Foundry resource, Fields in Foundry's usage log, and Copies of billed data from Cost Management](images/billing-audit-workbook-data-checks.png)

*The **Data checks** tab. Masked real capture from a non-production tenant.*

### Step 2: Read the Audit summary

The tiles:

| Tile | Meaning |
|---|---|
| **Billed (Cost Management)** | Billed cost in the window, and the UTC days covered |
| **Foundry logs, priced** | Logged tokens times the billed rate |
| **Difference** | Priced logs minus billed cost, and as a percentage of billed |
| **Within tolerance** | Rows that match, out of all rows |
| **Investigate** | Rows to look into. The note counts rows with an explained status. |

With no logged or billed tokens in the window for the selected resources, the tiles say *Nothing to
audit* and *n/a* instead of zeros, the note under **Billed** still names the UTC days, and the
summary asks for a longer or earlier window. Foundry resources in scope don't mean the window has
usage.

The grid, **Logged against billed, per deployment and token type**, has one row per Foundry
resource, deployment and token type. The token types are **Input** (uncached input),
**Cached input**, **Cache write**, **Output** and **Router fee**.

| Column | Meaning |
|---|---|
| **Logged tokens** and **Billed tokens** | Tokens in Foundry's logs, and on the bill |
| **Diff %** | 100 × (logged − billed tokens) ÷ billed tokens |
| **Rate per 1M** | The billed rate: billed cost ÷ billed tokens × 1,000,000, in the billing currency. Your discounts are already in it. |
| **Logs, priced**, **Billed cost**, **Diff cost** | Both sides priced at the billed rate, and the difference: logs, priced − billed cost |
| **Log source** | Which log was counted: the usage log for OpenAI models and model-router, the request log for other models |
| **Meters** | The Cost Management meters behind the row |

![The Audit summary tab of the workbook: the five tiles and the grid Logged against billed, per deployment and token type](images/billing-audit-workbook-summary.png)

*The **Audit summary** tab. Masked real capture from a non-production tenant.*

What to do for each status:

| Status | What to do |
|---|---|
| **Within tolerance** | Nothing |
| **Input split differs** | The deployment's total input matches. Only the split between cached and uncached differs. Usually no action; check the cached-token setting. |
| **Investigate** | Select the row, find the day that differs, then the requests behind it (Steps 3 and 4). |
| **Logged, not billed** | Often a model billed without a `deployment` tag. Look for it on **Not comparable**. |
| **Billed, not logged** | Check that the diagnostic setting was on for the whole window. |
| **Not billed (expected)** | Microsoft-Decision-1 output tokens, which aren't billed. No action. |
| **Billed in CCU (Claude tab)** | Claude, billed in Claude Consumption Units, not tokens. Audit it on the **Claude (CCU)** tab (Step 6). |

**Select a row** to show it day by day underneath, in **The selected row, by UTC day**. Its
**All input, diff %** compares the day's total input (uncached, cached and cache write), which tells
a changed input split apart from missing tokens.

![The workbook's Audit summary tab with a row selected, and that row by UTC day underneath](images/billing-audit-workbook-selected-row.png)

*A selected Cached input row, by UTC day. The row is within tolerance over the period, while some
of its days read **Investigate**: a row within tolerance over the period doesn't mean every day is.
Masked real capture from a non-production tenant.*

### Step 3: Find the day on the Daily tab

- **The chart** shows billed cost and priced logs per UTC day. The two lines should sit on top of
  each other.
- **The grid**, **Per day and deployment (all token types)**, has one row per day, Foundry
  resource and deployment. Its **Diff %** is on cost: 100 × (logs, priced − billed cost) ÷ billed
  cost.
- **Select a row** to list the requests behind it: the 500 most expensive, each priced at the
  billed rate. When a request came through your gateway, its app and end user are shown. Cost
  Management bills per day and deployment, not per request, so **Cost at billed rate** is an
  estimate.

![The Daily tab of the workbook: the chart Billed against Foundry logs, priced, per UTC day, and the grid Per day and deployment (all token types)](images/billing-audit-workbook-daily.png)

*The **Daily** tab. Masked real capture from a non-production tenant.*

### Step 4: Check single requests on the Requests tab

1. Set the tab's own parameters:
   - **Requests in:** a short window, for example the last 24 hours.
   - **Result:** a filter on the result. Keep **All** to start.
2. Read the tiles. They count each result.
3. Read the grid, **One row per request**. It compares the gateway's numbers (**Gateway input**,
   **Gateway cached**, **Gateway cache write** and **Gateway output**) with Foundry's.

| Result | Meaning | What to do |
|---|---|---|
| **Tokens match** | The gateway and Foundry's logs agree | Nothing |
| **Tokens differ** | They disagree on at least one token count | Compare the gateway and logged columns. Check that **Round cached tokens** is **Yes**. |
| **Waiting for logs** | Gateway record less than 15 minutes old, with no log row yet | Wait. Logs usually arrive in 2 to 4 minutes. |
| **Not in Foundry logs** | Gateway record older than 15 minutes, with no log row | Check the `foundry_resource_id`, and the diagnostic setting. |
| **Not in gateway** | Foundry logged a call the gateway didn't record | The call went around the gateway: an agent, the portal playground or another app. **Caller object ID** shows who made it. |

To see everything about one call, paste its `apim-request-id` into **Look up apim-request-id**. The
grid underneath shows every record with that ID: your gateway's, Foundry's request log and
Foundry's usage log. It searches the last 31 days in every selected Foundry logs workspace, whatever
**Requests in** and **Foundry resources** are set to.

**Est. cost** is the request priced at the billed rate of its deployment over the last 31 days. It's
an estimate, and it stays blank until the deployment has been billed.

![The Requests tab of the workbook: its own Requests in and Result parameters, the counts by result, and One row per request (newest 2,000)](images/billing-audit-workbook-requests.png)

*The **Requests** tab, with its own request window. Masked real capture from a non-production
tenant.*

### Step 5: Review Not comparable

This tab lists billing that token logs can't explain, and logged tokens with no billed
counterpart. They're not errors in the comparison, but audit them separately:

- **Billed per hour, not per token:** provisioned throughput, hosted agent compute.
- **Other services:** Speech, trial tokens.
- **No deployment tag:** billed rows with no `deployment` tag, so they can't be matched to a
  deployment.
- **Token meters without a rule:** a meter name the mapping doesn't know yet
  ([how to add one](billing-audit.md#map-meters-to-token-types-with-rules-and-show-what-doesnt-map)).
- **Logged, not billed** and **Billed, not logged:** token rows with only one side.
- **Billed in CCU:** Claude, compared on the **Claude (CCU)** tab.
- **Not billed (expected):** Microsoft-Decision-1 output.

The **Unit** and **Reason** columns explain each row. No token rate is calculated for other units.

![The Not comparable tab of the workbook: Not comparable with token logs, with its Unit and Reason columns](images/billing-audit-workbook-not-comparable.png)

*The **Not comparable** tab. Masked real capture from a non-production tenant.*

### Step 6: Check Claude's discount on the Claude (CCU) tab

Claude bills in Claude Consumption Units (CCU), and a negotiated discount shows only as fewer CCU.
This tab rebuilds what the same tokens cost at Anthropic's list rates and compares. The
[Claude (CCU) audit](claude-ccu-audit.md) explains the method and every status.

1. **Read the status tiles first.** *Token metrics copied* and *Claude's bill copied* should read
   *n of n*; *Anthropic list rates* should read **Live**; *Completeness* says whether every row
   could be compared.
2. **Enter your contracted discount** in **Contracted discount**, as `model=percent` pairs, for
   example `claude-opus-5-5=20, claude-sonnet-5=15`, or `*=20` for every model not listed. Leave
   `none` to compare with list price.
3. **Read the headline:** effective discount, contracted discount, the difference in percentage
   points and the verdict. It's assessed only when at least 95% of billed CCU is compared.
4. **Select a row** of the main table to see it by UTC day, and use **Largest gaps against the
   contract** to find the days to raise with support.
5. **The rates keep themselves current.** The daily copy reads Anthropic's list rates from
   [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing) every day, and a model
   new on the page is priced from the next copy. The collapsed group **Anthropic's list rates used**
   lists every version, with when it was read. If the tile reads **Failed** or **Stale**, the audit
   keeps the rates it read before; **Data checks** gives the reason. Days around a price change
   read **Rate changed** and aren't compared, because they could be billed at either rate
   ([details](claude-ccu-audit.md#anthropics-list-rates)). A model the page doesn't list reads
   *No rate*, never zero, until you add it to the hidden built-in **Claude list rates**: select
   **Edit**, change it, and save the workbook, which needs write access. Deploying again replaces
   the workbook with the repository's template, so keep a note of what you added.

### The same audit in Azure Monitor dashboards with Grafana

The **Deploy to Azure** button adds two dashboards to Azure Monitor dashboards with Grafana, unless
you chose **Workbook only**; the deploy script adds them with `-GrafanaDashboard`.
**Foundry billing audit: Azure OpenAI and other models** covers every tab above except
Claude (CCU), and **Claude (CCU) billing audit** covers Claude. No Azure Managed Grafana instance is
involved: the panels run their Log Analytics queries as the person viewing them. The request-level
dashboard's queries are the workbook's, with its parameters as dashboard variables; two small panels,
**Foundry resources in scope** and **Request window (UTC)**, have queries of their own.
[Read it in the workbook or in Grafana](billing-audit.md#read-it-in-the-workbook-or-in-grafana) maps
every tab and parameter to the dashboards, and lists where the two surfaces differ.

**Open it.** In the Azure portal, open **Azure Monitor** > **Dashboards with Grafana** >
**foundry-billing-audit** > **Open Dashboard with Grafana**, or use the deployment's
`auditDashboardUrl` output. The gallery tags it *Azure OpenAI*, *Tokens* and *Billing audit*.

![The top of the dashboard Foundry billing audit: Azure OpenAI and other models: the controls, the links bar, the header, the five headline tiles with their notes and the start of the summary table](images/billing-audit-dashboard-overview.png)

*The top of the request-level dashboard, 30-day window. Masked real capture from a non-production
tenant: billing, token and request figures, identifiers and the tile counts are blurred; dates,
statuses, model and deployment names are real, and so are the Foundry resources in scope and the
rows with an explained status.*

**Find your way around.**

- **The links bar** at the top acts as the tab strip: **Claude (CCU) billing audit** and **Foundry
  billing audit workbook**. Each opens in a new browser tab, through the Azure portal. Each view
  keeps its own time range and controls; nothing you set here is carried across.
- **Collapsible rows** follow the workbook's tabs: **Audit summary** (open when the dashboard
  opens), **Daily**, **Requests**, **Not comparable**, **Data checks** and **How to read this**,
  which holds the workbook's help. Expanding a row loads it.
- **Foundry resources in scope**, beside the Audit summary intro, counts the Foundry resources
  selected from Azure Resource Graph: *N Foundry resources in scope*. Check it first. With none
  listed, it shows, in amber: *No Foundry resources listed in this scope, so the cost audit isn't
  assessed. Check the selection, the deployment's filters and your read access, or reload if Azure
  Resource Graph is busy.* **Copies of billed data from Cost Management** and the apim-request-id
  lookup don't depend on the selection and keep their own scope
  ([troubleshooting](billing-audit-implementation-guide.md#troubleshooting)).
- **The time range is the audit window:** whole UTC days, **Last 30 days** by default, and today
  and yesterday are always left out. For a monthly review, choose the month's dates. If the audit
  summary says *No logged or billed tokens in this window*, the window holds no usage for the
  selected resources: choose a longer or earlier range. Resources in scope don't mean the window
  has usage.

**Set the controls** at the top. They mean the same as the workbook's
[parameters](#open-it-and-set-the-parameters):

| Control | Default | What it does |
|---|---|---|
| **Foundry resources** | **All** | The Foundry resources (kind AIServices or OpenAI) you can read, listed from Azure Resource Graph when the dashboard opens, in the subscriptions the deployment searched. A deployment with `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` narrows it the same way. **Foundry resources in scope** counts the ones selected |
| **Foundry logs workspaces** | **All** | The workspaces the deployment found. To change the list, redeploy, or edit the variable and save the dashboard |
| **Tolerance (%)** | **1** | 0.5, 1, 2 or 5 |
| **Ignore differences under** | **0.01** | 0.01, 0.10 or 1.00, in the billing currency |
| **Round cached tokens** | **Yes** | Yes: 128-token steps on GPT-5.5 and earlier, as billed. No: the raw usage log |
| **Selected row**, **Selected day** | Empty | Set by the drill-downs below |
| **Requests in**, **Requests from (UTC)**, **Requests to (UTC)**, **Result**, **Look up apim-request-id** | Last 24 hours, empty, empty, All, empty | The Requests row's own controls, below |

**Follow a row down to its requests:**

1. **Read the tiles** on **Audit summary**: **Billed (Cost Management)**, **Foundry logs, priced**,
   **Difference**, **Within tolerance** and **Investigate**. Each note is underneath: the UTC days
   from and to, *logged tokens x effective rate*, the difference as a percentage of billed, *deployment
   and token-type rows*, and how many more rows have an explained status.
2. **Select a row.** In **Logged against billed, per deployment and token type**, select a row's
   **Resource**, **Deployment** or **Token type** cell and choose **Show this row by UTC day**.
   **Selected row** at the top fills in, and **The selected row, by UTC day** shows the row day by
   day. With nothing selected, that table says *No row selected: ...*.

   ![The selected row, by UTC day, in the request-level dashboard, for a gpt-6-astra Cached input row](images/billing-audit-dashboard-selected-row.png)

   *The selected row, by UTC day, for the gpt-6-astra Cached input row (its meter is in the
   **Meters** column): two of its days read **Investigate** and two **Within tolerance**. In the
   overview above, the same row reads **Within tolerance** over the period: a row within tolerance
   over the period doesn't mean every day is. Masked real capture from a non-production tenant.*

3. **Find the day.** Expand **Daily**. **Billed against Foundry logs, priced, per UTC day** shows
   the priced logs as bars and billed cost as a line. In **Per day and deployment (all token
   types)**, select a **Day**, **Resource** or **Deployment** cell and choose **List the requests
   behind this day**. **Selected day** fills in, and **Requests behind the selected day and
   deployment (500 most expensive)** lists them, each with its estimated cost at the billed rate.

   ![The Daily row of the request-level dashboard: the per-day table, and the requests behind 2026-11-23 for gpt-6-astra](images/billing-audit-dashboard-daily.png)

   *The **Daily** row's two tables: **Per day and deployment (all token types)**, and the requests
   behind 2026-11-23 for gpt-6-astra. Masked real capture from a non-production tenant.*

4. **Look at one request.** Select its **apim-request-id** and choose **Look up this
   apim-request-id (Requests row)**. **Look up apim-request-id** at the top fills in; the records
   are in **Every record for the apim-request-id above**, in the **Requests** row.

**Reset.** Empty **Selected row** or **Selected day** at the top, or use the panel link **Clear the
selected row** or **Clear the selected day**. Empty **Look up apim-request-id** to clear the lookup.

**The Requests row has its own window,** not the time range:

- **Requests in** sets the hours before **Requests to (UTC)**, or before now when that is empty:
  the last hour, 4, 12, 24 or 48 hours, or 7 days. The default is 24 hours.
- **Requests from (UTC)** and **Requests to (UTC)**, for example `2026-11-30 14:00`, set an earlier
  window. Clear both to go back.
- **Request window (UTC)** shows the window in use. An invalid date, or a from date that isn't
  before the to date, shows no requests and says why there.
- **Requests in the window, by result** counts every result, whatever **Result** is set to:
  *Tokens match*, *Tokens differ*, *Not in Foundry logs* (in your gateway's records only, after 15
  minutes), *Waiting for logs* (the same, within 15 minutes) and *Not in gateway* (in Foundry's logs
  only).
- **One row per request (newest 2,000)** is filtered by **Result**. It shows the gateway's input,
  cached, cache-write and output tokens against Foundry's, the cached tokens both in billed steps and
  exact, **Est. cost**, the resource, model, caller object ID and HTTP status.
- **Every record for the apim-request-id above** lists your gateway's record and every Foundry log
  row with that ID in the last 31 days, in every selected logs workspace. The **Foundry resources**
  selection doesn't apply, and an empty ID lists nothing.

![The Requests row of the request-level dashboard: Request window (UTC), Requests in the window, by result, and One row per request (newest 2,000)](images/billing-audit-dashboard-requests.png)

*The **Requests** row. Masked real capture from a non-production tenant.*

**The other rows** hold the same tables as the workbook's tabs. Statuses are coloured rather than
shown as icons ([the colours](billing-audit.md#where-the-two-surfaces-differ)); there is no red or
green.

- **Not comparable** holds **Not comparable with token logs**: billed items that aren't tokens
  (seconds, hours, characters and other units), billed rows without a deployment tag, and logged-only
  or billed-only token rows, each with its **Unit** and **Reason**. Claude rows, when they appear
  here, point to the Claude (CCU) dashboard (link at the top), where Claude is compared.

  ![The Not comparable row of the request-level dashboard: Not comparable with token logs, with its Meter, Unit and Reason columns](images/billing-audit-dashboard-not-comparable.png)

  *The **Not comparable** row. Masked real capture from a non-production tenant: resource names,
  quantities, costs and day counts are blurred; deployments, meters, reasons and most units are
  real.*

- **Data checks** holds **Sources per Foundry resource** (the **Check** column, requests in the
  usage and request logs, days with logs and with billing, **Last log (UTC)**, **Last copy (UTC)**
  and gateway records), **Fields in Foundry's usage log (watch for new token fields)**, with *NEW*
  and *Check* rows first, and **Copies of billed data from Cost Management**. Unlike the workbook,
  which shows times in the portal's time zone, the dashboard shows them in UTC.

  ![The Data checks row of the request-level dashboard: Sources per Foundry resource, Fields in Foundry's usage log, and Copies of billed data from Cost Management](images/billing-audit-dashboard-data-checks.png)

  *The **Data checks** row. Masked real capture from a non-production tenant: resource names,
  subscription and run IDs, counts and costs are blurred; checks, field names, statuses, dates and
  times are real.*

**Who can use it.** **Reader** on the dashboard;
[**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required)
(or **Monitoring Reader**, which the
[dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
name) on the audit workspace and on the Foundry logs workspaces; and **Reader**, or other read
access, on the Foundry resources or a scope above them, so that the **Foundry resources** list shows
them. Workspace access alone leaves that list empty, because Azure Resource Graph returns only
resources the viewer can read
([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)),
and **Foundry resources in scope** then says *No Foundry resources listed in this scope*. See the
[roles](billing-audit-implementation-guide.md#to-read-the-audit).

**The Claude (CCU) dashboard.** Open it from the links bar, or from **Azure Monitor** >
**Dashboards with Grafana** > **claude-ccu-billing-audit** > **Open Dashboard with Grafana**. It
runs the Claude (CCU) tab's queries with the same parameters as Grafana variables, over its own
time range (**Last 30 days** by default). Its rates are in the hidden `rates` variable (**Edit** >
**Settings** > **Variables**). Its viewers need only **Reader** on it and
[**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac)
(or **Monitoring Reader**, which the
[dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
name) on the audit workspace: it reads only its tables there. See
[the dashboard with Grafana](claude-ccu-audit.md#the-dashboard-with-grafana).

### Run the live demo

[Invoke-BillingAuditDemo.ps1](../billing-audit/Invoke-BillingAuditDemo.ps1) plays the gateway
against one deployment and walks through the audit in six steps. It uses the workbook's own
queries, so the terminal shows the same numbers as the portal.

```powershell
./billing-audit/Invoke-BillingAuditDemo.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <audit-resource-group> `
    -FoundryResourceName <foundry-resource-name>

# A Foundry resource in another subscription, resource group or region
./billing-audit/Invoke-BillingAuditDemo.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <audit-resource-group> `
    -FoundryResourceId <foundry-resource-id>
```

## Audit a closed month

Cost Management keeps changing the open month until the invoice is issued. Azure finalizes a
billing period up to 72 hours after it ends
([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention)).
So audit a month after it closes.

1. **Wait three days after the billing period ends.** For a calendar month, that's the fourth
   or fifth of the next month.
   - The daily copy rereads last month, so by then it has read the final figures.
   - Check **Data checks** > **Copies of billed data**: the newest copy must cover the whole
     month.
2. **Set Audit window to Custom.**
   - **Start Time:** the first day of the month, 12:00 PM.
   - **End Time:** the first day of the next month, 12:00 PM.
   - The workbook uses whole UTC days. Noon local time lands on the right UTC day anywhere from
     UTC−11 to UTC+12.
3. **Check the days.** The **Billed (Cost Management)** tile must say
   *UTC days <first day> to <last day>* of the month.
   - Our test: 10/18 12:00 PM to 10/24 12:00 PM, entered in US Eastern time, gave
     *UTC days 2026-10-18 to 2026-10-23*.
4. **Check Data checks.** Every resource must say **OK**.
5. **Work through the rows that need attention.** On **Audit summary**, sort by **Diff cost**.
   Follow every **Investigate** row through **Daily** to the requests.
6. **Export the grids** you want to keep with **Export to CSV**.
7. **Compare with the invoice separately.** Cost Management leaves out credits and taxes
   ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data)).

**Keep enough history.** The audit tables keep 90 days. Every Foundry logs workspace needs at
least the month plus a few days.

## Sources

- [Implementation guide](billing-audit-implementation-guide.md), [billing audit design](billing-audit.md) and [Claude (CCU) audit](claude-ccu-audit.md) in this repository
- [Understand Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention): a billing period is finalized up to 72 hours after it ends; credits and taxes are left out (*Live*)
- [Resource Graph permissions](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph): results only for resources you can read (*Live*)
- [Query across resources, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required): read permission on each workspace queried, as Log Analytics Reader gives (checked 2026-12-03)
- [Use Azure Monitor dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards): Reader to view a dashboard, Contributor to edit it, viewers need access to its data sources (checked 2026-12-03)
- [Manage access to Log Analytics workspaces](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac): Log Analytics Reader can view and search all monitoring data (checked 2026-12-03)
- [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing), Anthropic: the list rates the daily copy reads, and the built-in **Claude list rates** (read 2026-12-03)
