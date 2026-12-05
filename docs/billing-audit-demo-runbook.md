# Demo runbook: the Foundry billing audit

A timed, click-by-click script for showing a customer the whole
[Foundry billing audit](billing-audit.md): **15 steps in 45 minutes**, in two parts.

- **Part A, Azure OpenAI and other models (24 min), steps 1 to 9.** Do the tokens Foundry logged add
  up to the tokens billed, and what does a difference cost? In the workbook, then the same audit in
  Grafana.
- **Part B, Anthropic Claude (CCU) (21 min), steps 10 to 15.** Does the bill carry the contracted
  discount? A shorter version of the [Claude (CCU) demo runbook](claude-ccu-demo-runbook.md), which
  has the detail for each of its steps.

![Demo flow: 15 steps in 45 minutes. Part A, Azure OpenAI and other models, 24 minutes, steps 1 to 9; Part B, Anthropic Claude (CCU), 21 minutes, steps 10 to 15](images/foundry-billing-audit-demo-flow.png)

*The demo flow, with the surface each step uses: slides, the workbook or Grafana. Editable sources:
[draw.io](images/foundry-billing-audit-demo-flow.drawio),
[SVG](images/foundry-billing-audit-demo-flow.svg).*

Placeholders in `<angle brackets>` are yours. Never show a customer another customer's data, and
never show real contract terms in a recording without permission: for the contract step, use a
hypothetical discount such as 20%. To set the audit up, follow the
[implementation guide](billing-audit-implementation-guide.md).

**Keep three time controls apart.** They are separate on purpose, and nothing carries one into
another:

| Control | Where | For this demo |
|---|---|---|
| **Audit window** | The workbook's parameters at the top; in Grafana, the time range of **Foundry billing audit: Azure OpenAI and other models** | **Last 30 days**, the default. Whole UTC days; today and yesterday are always left out |
| **Requests in** | The workbook's **Requests** tab; in Grafana, the **Requests** row's own controls | **Last 24 hours**, the default |
| **Period** | The workbook's **Claude (CCU)** tab; in Grafana, the time range of **Claude (CCU) billing audit** | **Last 30 days**, the default |

The tolerances are separate too: **Tolerance (%)**, default 1, for the models billed in tokens, and
**Tolerance (points)**, default 2, for Claude.

## Before the demo (30 minutes, the day before)

1. **Sign in and check your access.** Sign in to the Azure portal, in the audit's tenant, with the
   account you'll present from. Every view runs as you
   ([who can see what](billing-audit.md#who-can-see-what)):
   - **Every view:** **Reader** on the workbook or dashboard (for the workbook, **Workbook Reader**
     also works), and a read role on the audit workspace: **Log Analytics Reader** for the workbook;
     for a dashboard,
     [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac)
     (or **Monitoring Reader**, which the
     [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
     name). That's all the **Claude (CCU) billing audit** dashboard needs.
   - **The workbook and Foundry billing audit: Azure OpenAI and other models** also need read
     access to the Foundry resources, for example **Reader** on them or on a scope above them. Their
     **Foundry resources** list comes from Azure Resource Graph, which shows only the resources you
     can read: with workspace access alone, the list is empty.
   - **The request-level views**, the workbook's request-level tabs and that dashboard, also need
     the same role on the Foundry logs workspaces: **Log Analytics Reader** for the workbook; for
     the dashboard,
     [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required)
     (or **Monitoring Reader**, which the
     [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
     name).
2. **Check the data is fresh.** Open **Azure Monitor > Workbooks > Foundry billing audit** and
   select **Data checks**. In **Sources per Foundry resource**, every resource you'll show reads
   **OK**, and the top row of **Copies of billed data from Cost Management** is less than a day
   old. If not, start the daily copy
   ([Copy every day](billing-audit-implementation-guide.md#copy-every-day)) and allow about 15
   minutes.
3. **Set the workbook up.** Check that **Audit window** reads **Last 30 days**, the default, and that
   the audit summary has rows: if it says *No logged or billed tokens in this window*, your traffic is
   older, so choose a longer or earlier window that covers it. Keep **Tolerance (%)** 1,
   **Ignore differences under** 0.01 and **Round cached tokens** Yes, the defaults. Check that the
   Foundry resources in scope are in subscriptions billed in one currency: the tiles add billed cost
   up under one currency label and nothing converts currencies, so if yours differ, select only the
   resources of one currency's subscriptions
   ([limits](billing-audit.md#limits-and-risks)). Leave the workbook on **Audit summary**.
4. **Note an apim-request-id.** On the **Requests** tab, copy one `apim-request-id` from **One row
   per request (newest 2,000)**, preferably one that reads *Tokens match*. You'll paste it in step 7.
5. **Find your talking points** in the 30-day audit: a row that reads *Investigate* or *Input split
   differs* on **Audit summary**, and a day and deployment with a visible difference on **Daily**.
6. **Open both dashboards**, each in its own browser tab: **Azure Monitor > Dashboards with Grafana
   > foundry-billing-audit > Open Dashboard with Grafana**, and the same for
   **claude-ccu-billing-audit**. Both open on **Last 30 days**; keep each on the same window as the
   workbook.
7. **Prepare Part B** with the Claude runbook's
   [Before the demo](claude-ccu-demo-runbook.md#before-the-demo-15-minutes-the-day-before): its
   copies, its period and your Claude talking points.
8. **Optional: gateway records.** Without them, every request reads *Not in gateway*, which is an
   honest state to show. To show *Tokens match* as well, play the gateway a few hours before with
   [Invoke-BillingAuditDemo.ps1](../billing-audit/Invoke-BillingAuditDemo.ps1). It makes 12 calls to
   one deployment and sends their gateway records; its identity needs the roles in
   [its reference](billing-audit-script-reference.md#invoke-billingauditdemops1).

   ```powershell
   ./billing-audit/Invoke-BillingAuditDemo.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <audit-resource-group> `
       -FoundryResourceName <foundry-resource-name> -SkipCopy -NoPause
   ```

9. **Have the slides ready:** the title, the [architecture](billing-audit.md#how-it-works) and the
   [Claude method](claude-ccu-audit.md#the-method). Set the browser zoom to 125%.
10. **Reset every control:** no row or day selected, **Requests from (UTC)**, **Requests to
    (UTC)** and **Look up apim-request-id** empty. For Claude: **Contracted discount** `none`,
    **Tolerance (points)** 2, **Deployment types** `none`, **Rate history** *Earlier days: use the
    rates as read*, **Rate source** *Live: read daily from Anthropic*, and no row selected.

## Part A: Azure OpenAI and other models (24 min)

### 1. The question (2 min, slides)

- **Do:** show the title slide.
- **Point at:** the two questions. Do the tokens we used add up to the tokens we were billed for?
  And, for Claude, does the bill carry our discount?
- **Say:** "Cost Management tells you what you were billed per day and deployment, but not which
  requests that was. This audit checks that the requests Foundry logged add up to the bill, and puts
  a price on any difference."
- **Behind the scenes:** Cost Management has no per-request data. Its finest grain is one UTC day,
  one deployment (the `deployment` tag) and one meter, with each token type on its own meter.

### 2. Architecture (3 min, slides)

- **Do:** show the [architecture diagram](billing-audit.md#how-it-works).
- **Point at:** the applications and the optional gateway, which writes its own record of each
  request from the response; Foundry's diagnostic settings, which send per-request logs to the
  Foundry logs workspaces, where they stay; the daily copy at 06:00 UTC, read-only to the sources,
  which copies the bill and, for the Claude part, Azure Monitor's token metrics and the deployment
  list; the audit workspace; and the views, which run as the viewer.
- **Say:** "Three records of the same usage: your gateway's, Foundry's own logs, and the bill. For
  the models billed in tokens, only the bill is copied, once a day, by a managed identity; for
  Claude, the same daily copy also brings in the token metrics and the deployment list. The views
  query everything else where it is, with your own access."
- **Behind the scenes:** `Copy-FoundryBilledUsage.ps1` reads the Cost Management Query API and
  writes `FoundryBilledUsage_CL` through a data collection rule. The newest copy of each day wins,
  because Cost Management can restate the open month. The same run writes `FoundryTokenMetrics_CL`,
  `FoundryDeployments_CL` and `FoundryClaudeBilledUsage_CL` for Part B. The views read
  `AzureDiagnostics` in the logs workspaces with cross-workspace queries.

### 3. Data checks first (2 min, workbook)

- **Do:** in the workbook, select **Data checks**.
- **Point at:** in **Sources per Foundry resource**, the **Check** column (**OK**), **Last log**,
  **Last copy** (the workbook shows times in your portal time zone; the dashboard with Grafana shows
  UTC) and **Gateway records**. In **Fields in Foundry's usage log (watch for new token fields)**, no
  field marked **NEW** (a zero-only field such as `cacheWriteTokens12h` reads **Known**). In
  **Copies of billed data from Cost Management**, the newest copy.
- **Say:** "Before we read a number, we check the sources. OK means the bill was copied for every day
  of the window and Foundry's logs are there; Days with logs and Last log show whether the logs
  reach every day. Anything that isn't OK gets fixed first."
- **Behind the scenes:** per resource, **Check** reads **OK** when the bill was copied for every day
  of the window and the resource has Foundry logs (requests in the usage log or the request log). It
  doesn't need a log on every day: **Days with logs** and **Last log** show that, beside **Days with
  billing** and **Days in window**. The field list reads every field of `AzureOpenAIRequestUsage`.
  The copy list shows the 50 newest copies in the last 60 days.

### 4. Audit summary, 30-day window (4 min, workbook)

- **Do:** select **Audit summary**. **Audit window** is **Last 30 days**; keep the other parameters
  at their defaults. In the grid, sort by **Diff cost**.
- **Point at:** the tiles **Billed (Cost Management)**, with the UTC days it covers, **Foundry
  logs, priced**, **Difference**, with its percentage of billed, **Within tolerance** and
  **Investigate**. Then, in **Logged against billed, per deployment and token type**: **Status**,
  **Diff %**, **Logged tokens** against **Billed tokens**, **Diff cost**, **Rate per 1M**, **Log
  source** and **Meters**.
- **Say:** "Token counts first, then money. Each difference is priced at the rate you were billed,
  so your negotiated prices are already in it. That also means this part checks the quantities, not
  the price itself."
- **Behind the scenes:** logged tokens are summed per UTC day, resource, deployment and token type,
  and joined to the newest copy of the bill. Diff % = 100 × (logged − billed tokens) ÷ billed
  tokens. Rate per 1M = billed cost ÷ billed tokens × 1,000,000. Diff cost = logs, priced − billed
  cost, in the billing currency.

![The Audit summary tab of the workbook, with the audit window set to the last 30 days](images/billing-audit-workbook-summary.png)

*The **Audit summary** tab, 30-day window. Masked real capture from a non-production tenant:
billing, token and request figures, identifiers and the tile counts are blurred; dates, statuses,
model and deployment names are real, and so are the UTC days and the rows with an explained status
in the tile notes.*

### 5. One row by UTC day (2 min, workbook)

- **Do:** select the row you noted, one that reads *Investigate* or *Input split differs*.
- **Point at:** **The selected row, by UTC day**: the **Status** and **Diff %** of each day, and
  **All input, diff %**.
- **Say:** "The same row, day by day. A row within tolerance over the month can still have a day
  that isn't. 'All input' tells a changed split of the input apart from tokens that are missing."
- **Behind the scenes:** the selection is the row's resource ID, deployment and token type. **All
  input, diff %** compares the day's uncached, cached and cache-write input together.

### 6. Daily: the requests behind a day (3 min, workbook)

- **Do:** select **Daily**. In **Per day and deployment (all token types)**, select the day and
  deployment you noted.
- **Point at:** the chart **Billed against Foundry logs, priced, per UTC day**, where the two lines
  sit together. In the grid, **Diff %** is on cost here. Then **Requests behind the selected day and
  deployment (500 most expensive)**: **Cost at billed rate**, and **Gateway**, **App** and **End
  user** where your gateway recorded the call.
- **Say:** "Cost Management stops at the day. From here we list the requests that made up that day.
  Their cost is an estimate at the billed rate, not a line on the invoice."
- **Behind the scenes:** the requests are Foundry's log rows for that UTC day and deployment. Each
  token type is priced at the deployment's billed rate over the window, and joined to your gateway's
  record on `apim-request-id`.

![The Daily tab of the workbook, with the audit window set to the last 30 days](images/billing-audit-workbook-daily.png)

*The **Daily** tab. Masked real capture from a non-production tenant.*

### 7. Requests and apim-request-id lookup (3 min, workbook)

- **Do:** select **Requests**. Keep **Requests in** at **Last 24 hours** and **Result** at **All**.
  Paste the `apim-request-id` you noted into **Look up apim-request-id**.
- **Point at:** the counts by result. In **One row per request (newest 2,000)**: the gateway's
  input, cached, cache-write and output tokens against Foundry's, **Logged cached, billed steps**
  against **Logged cached, exact**, **Est. cost** and **Caller object ID**. Then **Every record for
  the apim-request-id above**. Without gateway records in the window, every row reads *Not in
  gateway*: say so plainly.
- **Say:** "This is per request: your gateway's own record against Foundry's log of the same call.
  *Not in gateway* means we found no gateway record with that apim-request-id in this window. The
  call may have reached Foundry another way, through an agent, the portal playground or another
  app, or the gateway's record may be missing, late or incomplete. Either way, it's something to
  look into."
- **Behind the scenes:** a full outer join on `apim-request-id`. A gateway record with no log row is
  *Waiting for logs* for 15 minutes, then *Not in Foundry logs*. *Not in gateway* only says that no
  gateway record with that ID was found in the selected scope and window; it doesn't prove the
  route. **Caller object ID** is the identity Foundry recorded for the call, the one that called
  Foundry, not necessarily the end user. **Requests in** is this tab's own window; the audit window
  doesn't apply. The lookup searches the last 31 days in every selected logs workspace, whatever
  **Requests in** and **Foundry resources** are set to.

### 8. Not comparable (2 min, workbook)

- **Do:** select **Not comparable**.
- **Point at:** in **Not comparable with token logs**, the **Unit** and **Reason** columns: hours,
  seconds or characters; rows without a `deployment` tag; Claude, billed in CCU; Microsoft-Decision-1
  output, which isn't billed.
- **Say:** "Nothing drops out silently. Whatever the token logs can't explain is listed here, with
  the reason. Claude is here because it's billed in CCU; it's the second part of the demo."
- **Behind the scenes:** billed rows whose unit isn't tokens, rows without a deployment tag, token
  meters the mapping doesn't know, and token rows logged or billed on one side only.

### 9. The same audit in Grafana (3 min, Grafana)

- **Do:** switch to the tab with **Foundry billing audit: Azure OpenAI and other models**, at
  **Last 30 days**.
  1. In **Logged against billed, per deployment and token type**, select the **Token type** cell of
     the row you noted and choose **Show this row by UTC day**. **Selected row** fills in, and **The
     selected row, by UTC day** shows it.
  2. Expand **Daily**. In **Per day and deployment (all token types)**, select a **Day** cell and
     choose **List the requests behind this day**.
  3. Reset with the panel links **Clear the selected day** and **Clear the selected row**.
  4. Expand **Requests** and point at **Request window (UTC)**.
- **Point at:** the controls at the top, the same five tiles with their notes, the coloured
  statuses, and the links bar: **Claude (CCU) billing audit** and **Foundry billing audit
  workbook**, each of which opens in a new browser tab.
- **Say:** "The same audit, from the same queries, in Azure Monitor dashboards with Grafana: nothing
  to install, and it runs with your own access. We compared the two query by query; the only
  differences were requests arriving between the two runs, and they matched on settled data."
- **Behind the scenes:** the dashboard runs the workbook's 13 request-level queries unchanged, with
  the workbook's parameters as dashboard variables, and the repository's CI fails if a copy differs.
  Its two small queries of its own show the request window and count the Foundry resources in scope.
  Its rows load when you expand them, and its
  **Requests** row has its own window controls, because a Grafana dashboard has one time range and
  it's the audit window.

![The top of the dashboard Foundry billing audit: Azure OpenAI and other models: the controls, the links bar, the header, the five tiles with their notes and the start of the summary table](images/billing-audit-dashboard-overview.png)

*The top of the request-level dashboard, 30-day window. Masked real capture from a non-production
tenant.*

## Part B: Anthropic Claude (CCU) (21 min)

Each step is a shorter version of the [Claude (CCU) demo runbook](claude-ccu-demo-runbook.md); the
links give the full script.

### 10. How Claude is billed (3 min, slides)

- **Do and say:** the Claude runbook's
  [step 2](claude-ccu-demo-runbook.md#2-how-claude-is-billed-3-min): the method diagram, then the
  synthetic worked example. Tokens become CCU at Anthropic's list rates, and a negotiated discount
  shows only as fewer CCU.
- **Point out the change of method:** Part A priced differences at the billed rate. This part
  rebuilds the CCU at list price and checks the discount, per UTC day, model, token type and
  deployment type. Its tolerance is in percentage points.

### 11. Claude (CCU) tab: readiness, expected against billed (5 min, workbook)

- **Do:** in the workbook, select **Claude (CCU)**. Its **Period**, **Last 30 days**, is separate
  from the audit window.
- **Follow** the Claude runbook's
  [step 4](claude-ccu-demo-runbook.md#4-freshness-and-completeness-3-min) for about a minute (the
  readiness tiles), then
  [step 5](claude-ccu-demo-runbook.md#5-expected-against-billed-6-min) for about four (the headline
  tiles, and one row of the main table by UTC day).

### 12. A 20% contracted discount (3 min, workbook)

- **Do:** the Claude runbook's
  [step 6](claude-ccu-demo-runbook.md#6-scenario-a-20-contracted-discount-4-min): set **Contracted
  discount** to `*=20`, then point at **Contracted discount**, **Difference (points)**, the verdict
  and the row statuses. Skip the per-model variation.
- **Reset:** **Contracted discount** back to `none`.

### 13. Edge cases (3 min, workbook)

- **Do:** one or two cases from the Claude runbook's
  [step 7](claude-ccu-demo-runbook.md#7-edge-cases-5-min), for example incomplete data and *No
  rate*. Set each control back afterwards.

### 14. Claude (CCU) dashboard (4 min, Grafana)

- **Do:** in the request-level dashboard, select **Claude (CCU) billing audit** in the links bar. It
  opens in a new tab, on its own period: nothing is carried across. Or switch to the tab you opened
  before.
- **Follow** the Claude runbook's
  [steps 8 to 13](claude-ccu-demo-runbook.md#8-open-the-dashboard-1-min), about a minute each for:
  data readiness and the verdict; the status grid; selecting a model row and clearing **Selected
  row**; and the same numbers as the workbook.

### 15. Next steps (3 min, slides)

- The Claude runbook's [step 14](claude-ccu-demo-runbook.md#14-next-steps-4-min), and for the
  models billed in tokens:
  - Send your gateway's records, so that each request can be checked
    ([implementation guide](billing-audit-implementation-guide.md#optional-send-your-gateways-records)).
  - Audit each month after its invoice closes
    ([user guide](billing-audit-user-guide.md#audit-a-closed-month)).
  - Agree the tolerances: **Tolerance (%)** and **Ignore differences under** for the models billed
    in tokens, **Tolerance (points)** and the contracted discount for Claude.
  - Give each viewer the roles their views need
    ([who can see what](billing-audit.md#who-can-see-what)).
  - Raise any *Investigate* day with support, with its rows and the requests behind it.

## Questions you'll likely get

| Question | Answer |
|---|---|
| Is this per user? | Your gateway's records are. Foundry's logs only know the identity that called Foundry, which for calls through your gateway is the gateway's. Per-user cost is the gateway record priced at the billed rate, **Est. cost** on the Requests tab: an estimate. |
| Why not just use Cost Management? | It has no per-request data: its finest grain is a UTC day, a deployment and a meter. The audit shows that the requests add up to it, and lists the requests behind a difference. |
| Does this check our negotiated price? | For the models billed in tokens, no: the rate comes from the bill, so the audit checks quantities. For Claude, yes: it compares the billed CCU with Anthropic's list rates, read daily from Anthropic's pricing page, and your contracted discount. |
| How do we deploy it? | With the **Deploy to Azure** button in the [implementation guide](billing-audit-implementation-guide.md): one form, about two minutes to deploy. It creates the tables, the daily copy in Azure Automation, every role the copy needs, and the workbook, the dashboards or both, and it can use your existing Log Analytics workspace and Automation account. The person deploying needs **Owner** (or Contributor plus Role Based Access Control Administrator) on the audit's subscription and on each subscription with Foundry resources; the form checks the first ([roles](billing-audit-implementation-guide.md#2-check-your-roles)). |
| Who keeps the Claude list rates current? | Nobody has to: the daily copy reads Anthropic's pricing page and checks it. If the page can't be read, the tile says **Failed** and the audit keeps the rates read before ([details](claude-ccu-audit.md#anthropics-list-rates)). |
| Are these log fields documented? | Yes. Microsoft Learn documents the usage log's fields ([Enable diagnostic logging for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#azure-openai-request-usage-fields)). They changed in mid-October 2026, when cache writes and the long-context fields appeared, so **Data checks** flags any new field. Your gateway's record, read from the API response, is the steadier source. |
| What about provisioned throughput? | It's billed per hour, not per token, so it's listed under **Not comparable**. |
| Workbook or Grafana? | The same audit and the same numbers. The workbook keeps everything in one place; the dashboards suit teams that prefer Grafana. Both run as the viewer, and dashboards with Grafana have no cost of their own ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview)). |
| Do we need Foundry's diagnostic setting? | For the models billed in tokens, yes: the audit compares Foundry's per-request logs (**Azure OpenAI Request Usage** and **Request and Response Logs**) with the bill, and those logs reach a workspace only through a diagnostic setting ([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs)). For Claude, no: it uses Foundry's token metrics, which Azure Monitor collects with no setting, and the daily copy keeps them. Item by item: [what needs it](billing-audit-implementation-guide.md#what-needs-foundrys-diagnostic-setting-and-what-doesnt). |
| Can we add the dashboards ourselves? | Yes. The **Deploy to Azure** button deploys them, unless you choose **Workbook only**. By hand, `Build-GrafanaDashboard.ps1` fills in your workspaces and links; then import each file under **Azure Monitor** > **Dashboards with Grafana** > **New** > **Import**, with its name as the **Title**, or deploy it with Bicep from your pipeline ([steps](billing-audit-script-reference.md#import-the-dashboards-by-hand)). |
| We have Foundry in many regions and subscriptions. | One audit can cover them: the Deploy to Azure form lists every Foundry resource you can read in the directory, and the queries read several logs workspaces at once. For data residency, deploy one audit per geography, each with its own Automation account. Cost totals only mean something in one billing currency: the audit adds billed cost up under one currency label and doesn't convert currencies, so audit together only subscriptions billed in the same currency ([limits](billing-audit.md#limits-and-risks)). |
| What does it cost to run? | A few hundred billed rows a day, and about 600 bytes per gateway record in Log Analytics, so a million requests is roughly 0.6 GB. The workbook and the dashboards cost nothing extra. |

## If something goes wrong

| Symptom | Fix |
|---|---|
| The workbook or the dashboard shows 0 or nothing in the audit | If the tiles say *Nothing to audit* and the audit summary says *No logged or billed tokens in this window*, the window holds no usage for the selected resources, even with resources in scope: choose a longer or earlier time range (in the dashboard, the time picker at the top right, not **Requests in**). In the dashboard, also look at **Foundry resources in scope**. *No Foundry resources listed in this scope* means the selection or the deployment's filters leave none, you can't read any Foundry resource, or Azure Resource Graph is throttling you (reload). The cost audit isn't assessed for an empty scope; **Copies of billed data** and the apim-request-id lookup have their own scope and still show results. Otherwise open **Data checks** and follow the **Check** column. If **Last copy** is empty, run the copy; if **Usage-log requests** is 0, check **Foundry logs workspaces**. |
| Today's calls aren't in the audit summary | Expected: billing arrives a day late, and the audit leaves out today and yesterday. Show them on **Requests**. |
| Every request reads *Not in gateway* | No gateway record matched in the window: usually there are no gateway records yet, or their `foundry_resource_id` doesn't match the selected Foundry resources. Say so plainly; it doesn't show that the calls bypassed the gateway. To show matches another time, see [Before the demo](#before-the-demo-30-minutes-the-day-before), item 8. |
| *Tokens differ* on cached calls only | Set **Round cached tokens** to **Yes**. |
| The lookup finds nothing | The ID has a typo, is more than 31 days old, or was logged in a workspace that isn't selected. |
| The dashboard's **Foundry resources** list is empty | Your account can't read the Foundry resources (Azure Resource Graph lists only what you can read, so workspace access alone shows none), the deployment's filters leave them out, or Resource Graph is throttling you: reload. |
| The dashboard's **Requests** row is empty | Read **Request window (UTC)**. A date that isn't valid, or a from date that isn't before the to date, shows no requests; clear **Requests from (UTC)** and **Requests to (UTC)**. |
| A redeployed dashboard still shows the old version | Reload the portal page: the portal keeps the Grafana frame that's already open. |
| Dashboard panels show an access error | The panels run as you: check your roles ([Before the demo](#before-the-demo-30-minutes-the-day-before), item 1). |
| The Claude dashboard opened on another period | Expected: the links carry nothing across. Set its time range. |
| Something goes wrong in Part B | See the Claude runbook's [table](claude-ccu-demo-runbook.md#if-something-goes-wrong). |

## After the demo

Nothing to clean up: the views only read. If you changed controls in a shared view, reset them:
**Selected row**, **Selected day**, **Requests from (UTC)**, **Requests to (UTC)** and **Look up
apim-request-id**, and for Claude, **Contracted discount** `none` and no selected row. Workbook
parameters and dashboard variables aren't saved unless you select **Save**. If you ran the demo
script, its gateway records stay in `FoundryGatewayRequests_CL` until the table's retention removes
them, 90 days by default.
