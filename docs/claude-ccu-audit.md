# Claude (CCU) audit: is the negotiated discount on the bill?

> **Part of the [Foundry billing audit](billing-audit.md).** This is its Claude segment. Claude is
> billed in CCU, not tokens, so it has its own method, its own workbook tab, **Claude (CCU)**, and
> its own dashboard, **Claude (CCU) billing audit**. Azure OpenAI and the other models billed in
> tokens are audited against Foundry's per-request logs on the workbook's other tabs and in the
> dashboard **Foundry billing audit: Azure OpenAI and other models**.

Procurement negotiates a discount on Claude in Microsoft Foundry. Finance then receives an invoice
that shows Claude Consumption Units (CCU) and no discount line. This audit answers the question in
between: **for the tokens we used, did we pay the contracted price?** It runs every day, per UTC
day, model, token type and deployment type, in the billing audit's workbook and, optionally, in an
Azure Monitor dashboard with Grafana.

This page explains the method, the data flow and what each result means. To set it up, follow the
[implementation guide](billing-audit-implementation-guide.md). To present it, follow the
[Claude (CCU) demo runbook](claude-ccu-demo-runbook.md).

> **Status:** verified on 2026-12-03 in a test tenant with no Claude usage (the empty state) and in
> a non-production tenant with Claude deployments. Examples on this page are synthetic. Where a
> behaviour is observed rather than documented by Microsoft or Anthropic, it says so, with the date.

## Why the invoice can't answer it

Claude in Foundry bills in **CCU at a fixed $0.01 each**. Tokens are converted to CCU at
Anthropic's list rates, and a negotiated discount (an Azure Marketplace private offer) is applied in
that conversion, so it shows up **only as fewer CCU**
([How tokens become CCU](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing#how-tokens-become-ccu),
[Claude in Microsoft Foundry pricing](https://platform.claude.com/docs/en/about-claude/pricing#claude-in-microsoft-foundry-pricing)).
Cost Management shows Claude charges at the prices you pay, private-offer pricing included, with
model and usage-type breakdowns on the Foundry resource
([Analyze Claude costs](https://learn.microsoft.com/azure/foundry/how-to/analyze-costs-cost-management#analyze-claude-costs),
[Claude cost visibility](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing#claude-cost-visibility)).

So the bill is correct by construction *if* the CCU count is right. The audit rebuilds the CCU count
the same tokens would cost at list and compares:

| | Where it comes from |
|---|---|
| **Tokens** per day, deployment and token type | Azure Monitor's Foundry token metrics (`InputTokens`, `OutputTokens`, `cacheReadInputTokens`, `ephemeral5mInputTokens`, `ephemeral1hInputTokens`) ([metrics reference](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-metrics)) |
| **Deployment type** (Global Standard or US Data Zone Standard) and model | Azure Resource Manager, read from each Foundry resource's deployments |
| **List rates** per million tokens | [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing), read every day by the copy, with a built-in table as the fallback ([how](#anthropics-list-rates)) |
| **Billed CCU** per day, deployment, model and usage type | Cost Management Query API ([Query - Usage](https://learn.microsoft.com/rest/api/cost-management/query/usage)), using the `deployment`, `model` and `usage_type` tags on CCU-billed Claude rows |
| **Contracted discount** and **tolerance** | You enter them in the workbook or the dashboard |

**No Foundry diagnostic setting is needed.** Nothing in this audit reads Foundry's per-request
logs. Azure Monitor collects the token metrics with no configuration
([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics)),
and the daily copy writes them, the deployments, the billed CCU and Anthropic's list rates to the
audit workspace. That's
by design: Claude's metrics split cache reads and writes, while the request log counts Claude's
Responses-API calls twice ([design choices](#design-choices-and-what-we-rejected)). The audit of
the models billed in tokens does need the setting
([what needs it](billing-audit-implementation-guide.md#what-needs-foundrys-diagnostic-setting-and-what-doesnt)).

## The method

![How the audit turns tokens into expected CCU and compares them with the bill](images/claude-ccu-method.png)

For each UTC day, model, token type and deployment:

1. **Expected CCU at list** = tokens × list rate per million ÷ 1,000,000 ÷ $0.01.
   - Cache writes cost 1.25 × the input rate (5-minute) or 2 × (1-hour); cache reads use the
     model's listed cache-read rate ([Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing)).
   - **US Data Zone Standard** deployments of Claude 4.6 and later cost 1.1 × list; earlier models
     always use standard pricing
     ([Data residency pricing](https://platform.claude.com/docs/en/about-claude/pricing#data-residency-pricing),
     checked 2026-12-03). The rates carry each model's multiplier; a model whose multiplier
     is left empty is checked at both 1.0x and 1.1x.
2. **Effective discount** = 1 − Σ billed CCU ÷ Σ expected CCU at list, over the days compared.
   Sums, never an average of daily discounts, so a busy day weighs more than a quiet one.
3. **Difference** = effective discount − contracted discount, in percentage points. With no
   contracted discount entered, it is the effective discount itself, compared with list price, and
   the dashboard labels it **Difference vs list**.
4. **Status**: within the **tolerance** (default 2 points) the row is *List price (no discount)* or
   *Discount as contracted*; outside it, *Discount differs*, *Billed above list (investigate)* or
   *Billed below list (investigate)*. A day whose gap of at least 0.01 CCU is offset at least 80% by
   the opposite gap on the adjacent day is flagged as a **possible timing shift**. Usage near
   midnight UTC landing on the next day's bill is one cause we have seen (observed, not documented),
   but the flag doesn't prove the cause, and up to 20% of the gap can remain: gaps of +10 and −8 CCU
   qualify and leave +2 CCU. The flag never nets gaps out: on compared days the period row sums both
   days, so the +2 CCU stays in the comparison; a day with only tokens or only a bill stays excluded
   even when flagged, and its billed CCU counts as not compared.

### Worked example (synthetic)

A Claude 4.6-or-later model on US Data Zone Standard, with illustrative rates of $3.00 (input) and
$15.00 (output) per million tokens:

| | Calculation | CCU |
|---|---|---:|
| Input | 2,000,000 tokens × $3.00 per 1M = $6.00 | 600 |
| Output | 400,000 tokens × $15.00 per 1M = $6.00 | 600 |
| Expected at list | (600 + 600) × 1.1 (US Data Zone Standard) | **1,320** |
| Billed | from Cost Management | **1,056** |
| Effective discount | 1 − 1,056 ÷ 1,320 | **20.0%** |

With a contracted discount of 20%, the difference is 0.0 points: **Discount as contracted**. Had
1,122 CCU been billed, the effective discount would be 15.0%, the difference −5.0 points, and the
status **Discount differs**: 66 CCU more than the contract implies.

## Which rows are compared

![Which rows are compared, and what each status means](images/claude-ccu-status-flow.png)

Three steps decide what counts, and they are separate:

1. **Daily eligibility.** A row-day (model, token type, deployment type, deployment and UTC day) is
   *eligible* when it has tokens, billed CCU and a list rate. When the deployment type is unknown,
   its expected CCU is computed at two bounds: Global Standard (1.0x) and the model's US Data Zone
   Standard multiplier (1.1x for Claude 4.6 and later). Earlier models are 1.0x at both, so a
   missing type doesn't change their result. Days without tokens, billed CCU or a rate are shown,
   labelled and left out, never counted as zero.
2. **Daily status.** Each eligible day also gets its own status, shown in the daily table and the
   status grid. With an unknown type, a day whose status differs between the two bounds reads *No
   deployment type*.
3. **Period status and the headline.** For each row, the eligible days are summed over the period,
   and the row's status is decided on those sums, at both bounds when the type is unknown. The row
   counts in the headline when that status is a compared one at both bounds. So a day that is
   ambiguous on its own can still count inside a consistently classified period row. Synthetic
   example: a Claude 4.6-or-later model with an unknown type, two days each expected at 100 to 110
   CCU, no contract, billed 100 and 200 CCU. Day one is at list at 1.0x but below list at 1.1x, so
   it reads *No deployment type*; over both days, 300 billed against 200 to 220 expected is *Billed
   above list* at either bound, so the period row is compared and includes both days.

| Status | Meaning | What to do |
|---|---|---|
| **No rate** | No list rate for that model, token type or day (strict rate history), or a deployment type other than Global Standard and US Data Zone Standard | A model new on Anthropic's page is read the next day. Otherwise add it to the built-in **Claude list rates**, or accept the assumption (below) |
| **Rate changed** | Anthropic's list rate for the model changed between two daily reads, so the day could be billed at either rate ([why](#anthropics-list-rates)) | Nothing: the daily view prices it at both rates, in **Rate basis**, and leaves it out |
| **No deployment type** | The deployment was deleted before the first copy recorded its type, and the status differs at 1.0x and 1.1x (Claude 4.6 and later; for the period row, on its sums) | Enter `deployment=GlobalStandard` or `deployment=DataZoneStandard` in **Deployment types** |
| **No billed CCU** / **Billed, no tokens** | One side is missing that day, often usage near midnight UTC | Check the adjacent day; persistent cases go to support |
| **Not comparable** | Usage that isn't tokens (for example web search), or a bill without a deployment tag | Review in *Not comparable with token metrics* |
| **Tokens match** / **Tokens differ** | Deployments on a per-model plan, billed per token, not CCU: compared on token quantity | Read the token difference, not a discount |
| Days billed without a model | Older bills on Azure Marketplace resources, with no model or deployment tag | Compared per resource group, as totals |

The **headline** (effective discount, difference and verdict) is assessed only when **at least 95%
of the billed CCU copied for the period** is in compared rows. Below that it reads *Not assessed*,
and **Compared** and **Not compared (CCU)** show how much was left out. This is separate from
**Completeness**, which reads *Complete* only when every day of both copies is in, every row is
compared and no day is excluded. A period with days not yet copied, or with a row that can't be
compared, can still be assessed on what was compared, while **Completeness** reads *Incomplete*.

## Anthropic's list rates

Anthropic publishes Claude's list rates on its pricing page, in USD per million tokens
([Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing)). The audit keeps them
current by itself, so no one has to watch the page:

- **The daily copy reads the page.** Each run reads it once and writes every model's rates to
  `FoundryClaudeRates_CL`: input, 5-minute and 1-hour cache writes, cache reads, output, and the
  Data Zone multiplier from the page's data residency rule
  ([Data residency pricing](https://platform.claude.com/docs/en/about-claude/pricing#data-residency-pricing)).
  It reads the page as Markdown, at its address with `.md` added
  (`https://platform.claude.com/docs/en/about-claude/pricing.md`). *Observed, not documented
  (2026-12-04): Anthropic serves its documentation pages as Markdown at that address.* A model new
  on the page is priced from the next copy, with no change to the audit.
- **It refuses to guess.** Every price must read as USD per million tokens, and the page must have
  the sections and columns the script knows, found by their names, not their positions. If
  anything doesn't, the run writes a *Failed* check with the reason and no rates, the rest of the
  copy carries on, and the audit keeps the rates it read before. A wrong rate would show as a false
  discount or overcharge, so a read it can't check shows as **Failed** instead.
- **Each day is priced at the rates read around it.** The page shows no effective dates, so the
  audit dates a change by its reads. The days from the last read that showed the old rate to the
  first read that showed the new one could be billed at either rate: they read **Rate changed**,
  and the daily view gives their expected CCU at both rates, low to high, in **Rate basis**, but
  they aren't compared. With a daily copy, that's two days per change, and only for that model.
- **The workbook's built-in table is the fallback.** The hidden **Claude list rates** parameter,
  and the dashboard's hidden `rates` variable, hold the rates read on 2026-12-03. They price the
  days before the copy's first read and any model the page doesn't list. **Rate source: Built-in
  table only** uses them for every day.
- **Days before a model's first rates** use those first rates, and **Rate basis** says *assumed for
  earlier days*, unless **Rate history** is *Earlier days: No rate*.

Where to see the rates and their reads:

| Where | What it shows |
|---|---|
| The **Anthropic list rates** readiness tile | **Live**, with the last read in UTC. **Failed**, with when the last read failed, and whether the rates read before or the built-in table are used. **Stale** after more than 2 days without a read: check that the daily copy runs. **Not read yet** until the first copy. **Built-in table** with **Rate source: Built-in table only**. Its note counts the days around a rate change that aren't compared. |
| **Anthropic's list rates used (select to expand)**; on the dashboard, **Anthropic list rates used (USD per million tokens)** | Every version of every model's rates: from when, last read, number of reads, source (Anthropic's pricing page or the built-in table), and CCU per million tokens. A prompt-length tier, such as prompts over 100,000 tokens, is shown but not used: the token metrics can't split prompts by length. |
| **Data checks for the Claude (CCU) tab**, source **Rates** | The last read of the page, the models with no rate, and the days around a rate change |
| **Rate basis** in the daily table | The rates that priced the day; for a **Rate changed** day, both |

**To check a read yourself,** run this in the audit workspace. The `(rates check)` row of each run
says **OK** or **Failed**, with the reason in `Note`; every row has the page's `Source` and
`PageSha256`:

```kusto
FoundryClaudeRates_CL
| where TimeGenerated > ago(7d)
| summarize arg_max(TimeGenerated, *) by Model, Tier
| project TimeGenerated, Model, Tier, InputPerM, CacheWrite5mPerM, CacheWrite1hPerM, CacheReadPerM, OutputPerM, DataZoneMultiplier, Status, Note
| order by Model asc, Tier asc
```

## Data flow

![Architecture and data flow](images/claude-ccu-architecture.png)

1. Once a day, an Azure Automation runbook,
   [`Copy-FoundryBilledUsage.ps1`](../billing-audit/Copy-FoundryBilledUsage.ps1), runs as the
   account's **system-assigned managed identity**. It is read-only towards Foundry and Cost
   Management.
2. It reads the token metrics from Azure Monitor, the deployments from Azure Resource Manager,
   Claude's billed CCU from the Cost Management Query API, and Anthropic's list rates from
   Anthropic's pricing page.
3. It writes them through one data collection rule with the Logs Ingestion API
   ([overview](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview)) to
   four tables in the audit workspace, `FoundryTokenMetrics_CL`, `FoundryDeployments_CL`,
   `FoundryClaudeBilledUsage_CL` and `FoundryClaudeRates_CL`, kept 400 days by default. Azure Monitor keeps platform metrics
   for 93 days ([retention of metrics](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics#retention-of-metrics)),
   so the copy is what makes a closed quarter auditable. A first copy reaches back only as far as
   Azure Monitor still keeps token metrics, the last 92 whole UTC days; `-From` and `-To` set the
   billed dates separately and can't bring back expired metrics. To audit a quarter after it
   closes, keep the daily copy running from before it starts.
4. The workbook's **Claude (CCU)** tab and the dashboard query those tables with the same KQL.

Every copy writes all days in its window again and marks each subscription-day with a coverage row,
so a rerated day is replaced and a day with no usage still counts as copied. Cost appears 8 to 24
hours after usage ([Analyze costs](https://learn.microsoft.com/azure/foundry/how-to/analyze-costs-cost-management)),
so both views leave out today and yesterday.

## The workbook tab

**Claude (CCU)** is one of the seven tabs of the **Foundry billing audit** workbook. Open **Azure
Monitor > Workbooks > Foundry billing audit** and select **Claude (CCU)**.

![The Claude (CCU) tab of the Foundry billing audit workbook: its parameters, the readiness tiles and the headline tiles](images/claude-ccu-workbook-overview.png)

*The Claude (CCU) tab: its controls, and the readiness and headline tiles. A masked
real capture from a non-production tenant: billing, token and CCU figures, identifiers and most
counts are blurred; dates and statuses are real, and so are the UTC day count and the rows not
compared in the Completeness note. The captures on this page were taken on 2026-12-03, before the
list rates were read daily: the tile now named **Anthropic list rates**, which reads **Live**,
shows there as *List rates read: Assumed*, and the **Rate source** control isn't shown yet.*

**1. Check the scope and the tab's own parameters.** The parameters at the top of the workbook set
the scope: **Subscriptions** for the lists, **Audit workspace** for the copied tables, and **Foundry
resources** for the resources to audit. The tab reads only the copied tables in the audit workspace,
so **Foundry logs workspaces** doesn't change it. Its own parameters are separate from the
request-level tabs' **Audit window** (default 30 days) and **Tolerance (%)**:

| Parameter | Default | What it takes |
|---|---|---|
| **Period** | Last 30 days | 7, 30, 60 or 90 days, or a custom range, in whole UTC days. Today and yesterday are always left out |
| **Contracted discount** | `none` | `model=percent` pairs separated by commas, for example `claude-opus-5-5=20, claude-sonnet-5=15`; `*=20` for every model not listed; `none` for no discount |
| **Tolerance (points)** | 2 | 0.5, 1, 2 or 5 percentage points |
| **Deployment types** | `none` | Only for deployments deleted before the first copy recorded their type: `deployment=GlobalStandard` or `deployment=DataZoneStandard`, separated by commas |
| **Rate history** | *Earlier days: use the rates as read* | Or *Earlier days: No rate* |
| **Rate source** | *Live: read daily from Anthropic* | Or *Built-in table only* ([how](#anthropics-list-rates)) |

**2. Read the six readiness tiles first:** **UTC days**, **Foundry resources**, **Token metrics
copied**, **Claude's bill copied**, **Anthropic list rates** and **Completeness**. The two copy
tiles give the last copy, in UTC, in their notes. **Anthropic list rates** reads **Live** when the
daily copy read the page in the last 2 days, and otherwise **Failed**, **Stale**, **Not read yet**
or **Built-in table** ([what each means](#anthropics-list-rates)). **Completeness** reads
*Complete* or *Incomplete*, and its note counts the rows not compared and the days excluded.

**3. Read the six headline tiles:** **Billed Claude CCU, all**, **Compared**, **Expected CCU at
list**, **Effective discount**, **Contracted discount** and **Difference vs list (points)**, which
becomes **Difference (points)** once a contracted discount is entered. The verdict is inside the
Difference tile: *Within tolerance*, *Investigate*, *Not assessed* or *Nothing billed*. The
**Compared** tile gives the share of billed CCU in compared rows, and its note counts the rows and
days not compared.

**4. Select a row.** The main table, **Expected at list against billed CCU, per model, token type
and deployment type**, has one row per model, token type and deployment type. Selecting a row
exports it as `ClaudeRow` and shows **The selected row, by UTC day** underneath. The two charts keep
the whole compared scope, whatever you select: **Expected CCU at list against billed CCU, per UTC
day** and **Billed minus expected at the contracted discount, per UTC day**. When no row is
compared in the period, a note replaces them. Statuses show as icons in the tables.

![A selected row of the Claude (CCU) tab: the main table, the selected row by UTC day, and the two charts](images/claude-ccu-workbook-selected-row.png)

*The selected row (claude-opus-5-5, Cache write (5 min), GlobalStandard) by UTC day, under the
main table and above the two charts. One day reads Billed below list (investigate) and the other
days are at list: a row's period status doesn't tell you every day's. A masked real capture from a
non-production tenant.*

**5. Enter the contract.** Set **Contracted discount**, for example `*=20` for 20% on every model.
The **Contracted discount** tile shows it, weighted by list value, and the last tile becomes
**Difference (points)**: effective minus contracted. If the bill is at list, that's about −20
points, the verdict reads *Investigate* and the rows read *Discount differs*; rows billed at the
contracted rate read *Discount as contracted*. To reset, set it back to `none`.

![The Claude (CCU) tab with Contracted discount set to *=20](images/claude-ccu-workbook-contract20.png)

*The same tab with **Contracted discount** set to `*=20`. A masked real capture from a
non-production tenant.*

**6. Explain the differences**, below the charts:

- **Largest gaps against the contract, per day (day-boundary shifts rank last)**: the days to raise
  with support.
- **Days billed without a model, per resource group**: older bills from Azure Marketplace
  resources, compared as totals.
- **Not comparable with token metrics**: usage that isn't tokens, bills without a deployment tag,
  and per-model plans billed per token.
- **Data checks for the Claude (CCU) tab**: copies, coverage, rates and deployment types per
  source.

**7. Check the list rates.** The collapsed group **Anthropic's list rates used (select to expand)**
lists every version of the rates the tab uses, with where and when each was read
([details](#anthropics-list-rates)). With **Rate source** *Live*, there's nothing to maintain. The
built-in table, the hidden **Claude list rates** parameter, only matters for days before the first
read and for models the page doesn't list. Changing it means a maintainer selects **Edit**, changes
it and saves the workbook, which needs write access. Deploying the audit again replaces the
workbook with the repository's template, built-in table included
([implementation guide](billing-audit-implementation-guide.md#copy-every-day)).

## The dashboard with Grafana

The same audit as an Azure Monitor dashboard with Grafana, for teams that prefer Grafana or want a
one-screen view.

![The Claude (CCU) dashboard in Azure Monitor dashboards with Grafana: a real capture from a non-production tenant, billing values masked](images/claude-ccu-dashboard-overview.png)

*A real capture from a non-production tenant, light theme, with billing values masked; the dates,
statuses and chart shapes are real. It was captured before the links bar gained its link to the
dashboard for Azure OpenAI and other models, so it shows only the workbook link. The worked
examples on this page are synthetic.*

- **What it is:** a `Microsoft.Dashboard/dashboards` resource in your resource group. Dashboards
  with Grafana are generally available and have no cost for the Grafana experience; the queries are
  charged as normal Log Analytics queries
  ([overview](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview),
  [GA announcement](https://techcommunity.microsoft.com/blog/azureobservabilityblog/announcing-general-availability-azure-monitor-dashboards-with-grafana/4468972)).
  No Azure Managed Grafana instance is involved.
- **Deploy:** the **Deploy to Azure** button deploys both billing audit dashboards unless you
  choose **Workbook only**, and `Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` deploys them too,
  each with [`grafana-dashboard.bicep`](../billing-audit/grafana-dashboard.bicep). This one is
  [`grafana/claude-ccu-dashboard.json`](../billing-audit/grafana/claude-ccu-dashboard.json), with its
  audit workspace, the workbook link and the link to the request-level dashboard filled in. To add
  it by hand or from your own pipeline, build it with `Build-GrafanaDashboard.ps1`, then import it
  in the portal or deploy it with Bicep
  ([steps](billing-audit-script-reference.md#import-the-dashboards-by-hand)).
  *Observed, not documented (2026-12-03): the Microsoft.Dashboard provider offers API version
  2026-09-01 for dashboards and dashboard definitions; the template uses it.*
- **Links:** a links bar at the top opens **Foundry billing audit: Azure OpenAI and other models**,
  the request-level dashboard for the models billed in tokens, and the **Foundry billing audit
  workbook**. Each opens in a new browser tab, through the Azure portal. Nothing is carried across:
  each view keeps its own time range and controls.
- **Who can see it:** panels run as the person viewing them, with no service identity
  ([Copy to Managed Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-copy-to-managed-grafana)).
  Viewers need **Reader** on the dashboard and
  [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac)
  (or **Monitoring Reader**, which the
  [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)
  name) on the audit workspace; editing needs **Contributor**
  ([Use dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards)).
  It reads only its tables in the audit workspace: its **Foundry resources** list comes from the
  copied tables, not Azure Resource Graph, and it doesn't query the Foundry logs workspaces.
- **Find it:** **Azure Monitor > Dashboards with Grafana**, tagged *Claude*, *CCU* and *Billing
  audit*. The gallery reads tags from the Azure tag `GrafanaDashboardTags`, which the template sets
  ([Use dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards)).

What's on it, top to bottom:

| Panel | What it shows |
|---|---|
| **Data readiness** | UTC days, Foundry resources, token metrics and bill copied, last copy, Anthropic list rates, rates for earlier days, rows not compared, days excluded, completeness |
| **Billed CCU and discount on compared usage** and **Verdict** | Billed Claude CCU (all), compared share, not compared (CCU), expected CCU at list, effective discount, contracted discount entered, difference |
| **Expected CCU at list vs billed CCU** | Daily bars (expected) and line (billed), compared rows only |
| **Billed minus expected at the contract (list if none)** | Daily gap: amber above zero (billed more), light blue below |
| **Status by UTC day** | One cell per UTC day and model / token type / deployment type, coloured by status; faint cells have no copied records that day |
| **Expected at list vs billed CCU** | The workbook's main table; select a model to show that row by UTC day |
| **By UTC day** | The selected row, or every row, with the timing-shift flags |
| Collapsed sections | Largest gaps; days billed without a model and rows not comparable; data checks and list rates |

Variables at the top match the workbook's parameters: **Foundry resources**, **Contracted
discount**, **Tolerance (points)**, **Deployment types**, **Rate history**, **Rate source** and
**Selected row**. The time range is the dashboard's, in UTC.

**Same numbers as the workbook.** The dashboard's 13 queries are the workbook tab's KQL with the
parameters replaced by Grafana variables. On 2026-12-03 every panel's results were compared with the
workbook's for the same resources, UTC days, rates and contract in the non-production tenant, at four
decimals, for the last 30 days and for a 92-day window with a deployment-type override: no
differences. On 2026-12-04, after the live rates were added, both views' queries, run as stored on
that tenant's data, gave the same numbers as before; with a synthetic rate change, they priced every
day at the rate that covered it and marked the days around the change **Rate changed**. The
repository's CI fails when the dashboard's copies of the workbook's queries differ. **Update both**
when you change a query. The built-in rates are in one hidden dashboard variable, `rates` (Edit >
Settings > Variables), and in the workbook's hidden **Claude list rates** parameter: keep them the
same.

Not supported in dashboards with Grafana, so not used here: alerts, reports, library panels,
snapshots and playlists
([overview](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview)).

## Workbook or dashboard

Both views compute the same numbers from the same copied tables, and both have the contract,
tolerance, deployment types, rate history, rate source, the exceptions and the data checks. They
differ in how you open, scope and navigate them:

| | Workbook: **Claude (CCU)** tab | Dashboard: **Claude (CCU) billing audit** |
|---|---|---|
| **Open it** | **Azure Monitor > Workbooks > Foundry billing audit > Claude (CCU)** | **Azure Monitor > Dashboards with Grafana > claude-ccu-billing-audit > Open Dashboard with Grafana**, or the links bar of the request-level dashboard |
| **Period** | The tab's **Period**, default 30 days, separate from the workbook's **Audit window** | The dashboard's time range, default **Last 30 days**, in UTC |
| **Foundry resources** | The workbook's **Foundry resources** list, from Azure Resource Graph: the resources the viewer can read | The resources with copied token metrics or deployments in the audit workspace |
| **Contract, tolerance, deployment types, rate history, rate source** | Parameters on the tab | Variables at the top, with the same names and entries |
| **List rates** | Read daily from Anthropic's page, every version listed in **Anthropic's list rates used**. The built-in fallback is the hidden **Claude list rates** parameter: **Edit**, change, save | Read from the same table, listed in **Anthropic list rates used (USD per million tokens)**. The built-in fallback is the hidden `rates` variable: **Edit > Settings > Variables**, change, save |
| **Readiness and headline** | Six readiness tiles and six headline tiles. The verdict is inside the Difference tile; the rows and days not compared are in the notes | **Data readiness** and **Billed CCU and discount on compared usage**, which has a **Not compared (CCU)** tile, and a separate **Verdict** |
| **Status by day** | Status icons in the tables | A coloured **Status by UTC day** grid, one cell per day and row, and coloured statuses in the tables |
| **Select a row** | Select it in the main table; **The selected row, by UTC day** appears below. Until then, a one-line hint | Select the model link, **Show this row by UTC day**: it fills **Selected row**, and **By UTC day** shows that row. Clear **Selected row** to list every row |
| **Charts** | Expected against billed, and billed minus expected at the contract, per UTC day, for the whole compared scope | The same two charts |
| **Export** | **Export to CSV** on a grid | **Inspect > Data** on a table |
| **Models billed in tokens** | The workbook's other tabs | The links bar: **Foundry billing audit: Azure OpenAI and other models** |
| **Viewers need** | **Workbook Reader** (or Reader) on the workbook, **Log Analytics Reader** on the audit workspace, and read access to the Foundry resources for the list | **Reader** on the dashboard and [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) on the audit workspace |

## Prerequisites and roles

| Who | Role | Scope | Why |
|---|---|---|---|
| Copy identity (the managed identity of the Automation account, new or existing) | Cost Management Reader | Each subscription with a selected Foundry resource, and the audit subscription | Read billed CCU |
| | Monitoring Reader | Each Foundry resource | Read token metrics and deployments |
| | Monitoring Metrics Publisher | The data collection rule | Write rows, the list rates included. Reading Anthropic's page needs no role, only outbound HTTPS to `platform.claude.com` |
| Workbook viewer | Workbook Reader (or Reader); Log Analytics Reader; Reader, or other read access | Workbook; audit workspace; the Foundry resources or a scope above them | Open the workbook and run the tab's queries. The workbook's **Foundry resources** list comes from Azure Resource Graph, which returns only resources the viewer can read ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)) |
| Dashboard viewer | Reader, and [Log Analytics Reader](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or Monitoring Reader, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) | Dashboard; audit workspace | Open the dashboard; panels run as the viewer and read only its tables in the audit workspace |
| Deployer | Owner; or Contributor plus Role Based Access Control Administrator | The subscription you deploy to, and each subscription with a Foundry resource you audit | Deploy, and give the copy identity its roles ([why at the subscription](billing-audit-implementation-guide.md#to-deploy)) |

The **Deploy to Azure** button gives the copy identity all three roles. With the deploy script,
`-CopyIdentityObjectId` gives it Monitoring Metrics Publisher and Monitoring Reader, and Cost
Management Reader is a separate step, by someone who can assign roles on the subscription or above
([steps](billing-audit-script-reference.md#schedule-the-copy-yourself)). Assigned once on a
management group, Cost Management Reader covers every subscription under it.

## Limits and data completeness

Documented:

- Cost appears **8 to 24 hours** after usage, so today and yesterday are left out
  ([Analyze costs](https://learn.microsoft.com/azure/foundry/how-to/analyze-costs-cost-management)).
- **Foundry's own cost estimates don't reflect private-offer discounts**
  ([Claude billing](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing));
  the audit uses billed CCU from Cost Management.
- Claude pricing shows **no effective dates** for its rates. The daily copy dates a change to
  within a day by its reads, and the days around it read **Rate changed**
  ([how](#anthropics-list-rates)). Days before a model's first rates use those rates by default:
  the workbook's **Rate basis** says *assumed for earlier days*, and the dashboard's **Data
  readiness** says *Assumed* under **Rates for earlier days**. **Rate history: Earlier days: No
  rate** makes those days *No rate* instead.
- **Long prompts:** Anthropic prices some models higher for prompts over a length, such as 100,000
  tokens. Azure Monitor's token metrics don't split tokens by prompt length, so the audit prices
  every token at the model's standard rate, and lists the long-prompt rates without using them.
  Heavy use of long prompts on such a model would read as billed above list.

Observed, not documented:

- *(2026-12-03)* In the tenants audited, CCU rows moved from Azure Marketplace resources to the
  Foundry resource on **1 November 2026**, with the `deployment`, `model` and `usage_type` tags.
  Earlier days are compared per resource group, as totals.
- *(2026-12-03)* Called as a **managed identity**, the Cost Management Query API returned **twice
  the input tokens' CCU** for one query shape: a single-value `usage_type` filter grouped by the
  `deployment` tag. The same query as a user was correct. The copy now asks per deployment, checks
  that three independent totals agree per day, resource, meter and unit, and writes nothing for a
  subscription whose totals differ; the job then fails, so a wrong copy never reaches the audit.
- *(2026-12-03)* On one day, one model's 5-minute cache writes were billed well below list while the
  rest of its usage billed at list; the audit flagged that day **Billed below list (investigate)**.
  A gap like this is what the audit is for: raise it with support, with the day and the rows.

What it doesn't do:

- It doesn't price per request; it works on daily totals. Per-request records are in the
  [billing audit](billing-audit.md).
- It doesn't read your invoice; it reads Cost Management, which carries the same charges.
- The workbook and dashboard read the copied tables. If the copy stops, **Data readiness** and the
  status tiles show it, and the days stay *incomplete* until the copy catches up.

## Design choices, and what we rejected

- **REJECTED: Foundry's estimated cost**, because it doesn't reflect private-offer discounts; the
  audit compares against billed CCU.
- **REJECTED: per-request logs as the token source for Claude**, because the request log counts
  Claude's Responses-API calls twice ([why](../README.md#-the-request-log-counts-claudes-responses-api-calls-twice));
  Azure Monitor's token metrics are exact per deployment and day.
- **REJECTED: an average of daily discounts**, because it lets a quiet day outweigh a busy one; the
  audit divides sums.
- **REJECTED: treating a missing rate, deployment type or bill as zero**, because a zero would show
  as a large discount or overcharge; days without a rate or bill are labelled and excluded, a row
  whose status differs at the 1.0x and 1.1x bounds is excluded (a consistent one counts), and the
  headline is assessed only when 95% of the copied billed CCU is compared.
- **REJECTED: Azure Managed Grafana**, because Azure Monitor dashboards with Grafana runs the same
  panels with no instance, no extra identity and no Grafana cost.
- **REJECTED: filling the dashboard's placeholders with a Bicep `replace()`**, because ARM limits a
  string in a template expression to 131,072 characters and the dashboard is longer; the deploy
  script fills them in, the Deploy to Azure template sets each field in the parsed JSON, and
  `Build-GrafanaDashboard.ps1` fills them when you add the dashboard by hand.
- **REJECTED: only a rates table you maintain by hand**, as the audit had until 2026-12-04, because
  after a missed price change every later day would look like a change in the discount. The daily
  read dates each change to within a day, and the built-in table stays as the fallback.
- **REJECTED: the Azure Retail Prices API as the rates source**, because it has no Claude rates:
  queries for products and meters named Claude or Anthropic returned nothing on 2026-12-05. Claude
  in Foundry is billed in CCU at $0.01, so the per-token list rates come only from Anthropic
  ([How tokens become CCU](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing#how-tokens-become-ccu)).
- **REJECTED: keeping the last rates silently when the page can't be read**, because then no one
  would know the rates had stopped updating; the run records a *Failed* check, and the tile reads
  **Failed**, or **Stale** after 2 days without a read.

## Sources

- [Claude consumption units (CCU) billing](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing): how tokens become CCU; cost visibility; estimates and private offers
- [Analyze costs with Cost Management](https://learn.microsoft.com/azure/foundry/how-to/analyze-costs-cost-management): Claude costs on the Foundry resource; 8 to 24 hours delay
- [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing): list rates, cache multipliers, US Data Zone 1.1x for Claude 4.6 and later (checked 2026-12-03); read daily by the copy as [Markdown](https://platform.claude.com/docs/en/about-claude/pricing.md) (read 2026-12-05)
- [Azure Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices): no Claude or Anthropic items (queried 2026-12-05)
- [Foundry token metrics](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-metrics)
- [Cost Management Query API](https://learn.microsoft.com/rest/api/cost-management/query/usage)
- [Logs Ingestion API](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview)
- [Azure Monitor dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview), [using them](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards), [GA announcement](https://techcommunity.microsoft.com/blog/azureobservabilityblog/announcing-general-availability-azure-monitor-dashboards-with-grafana/4468972)
- [Microsoft.Dashboard/dashboards/dashboardDefinitions template reference](https://learn.microsoft.com/azure/templates/microsoft.dashboard/dashboards/dashboarddefinitions)
