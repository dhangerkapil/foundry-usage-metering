# Demo runbook: the Claude (CCU) audit

> **Part B of the full demo.** This is the Claude module of the
> [Foundry billing audit demo runbook](billing-audit-demo-runbook.md), where a shorter version of
> its steps runs as Part B, steps 10 to 15. Use this runbook on its own for a Claude-only session,
> or for the detail behind those steps.

A timed, click-by-click script for showing a customer how the
[Claude (CCU) audit](claude-ccu-audit.md) answers *"are we getting our contracted Claude discount?"*.
It follows the demo flow below: **about 40 minutes, or 30 without the dashboard (steps 8 to 13)**.

![Demo flow: 14 steps, 38 minutes](images/claude-ccu-demo-flow.png)

Placeholders in `<angle brackets>` are yours: the audit resource group, the Foundry resource and
so on. Never show a customer another customer's data, and never show real contract terms in a
recording without permission: for the contract steps, use a hypothetical discount such as 20%.

## Before the demo (15 minutes, the day before)

1. **The data is fresh.** Open **Azure Monitor > Workbooks > Foundry billing audit > Claude
   (CCU)**. In the status tiles, *Token metrics copied* and *Claude's bill copied* should read
   *n of n* with a last copy in the last 24 hours. If not, start the copy: **Automation accounts >
   `<automation account>` > Runbooks > Copy-FoundryBilledUsage > Start**, and enter
   **SubscriptionId**, **DataCollectionRuleImmutableId** and **LogsIngestionEndpoint**: copy them
   from the daily schedule's **Parameters and run settings**, or from the last job's **Input** tab.
   It takes about 10 to 15 minutes. Or run it locally
   ([implementation guide](billing-audit-implementation-guide.md#copy-every-day)).
2. **Pick the period.** Use *Last 30 days*, or a closed month for an invoice discussion. Today and
   yesterday are always left out: cost appears 8 to 24 hours after usage
   ([Analyze costs](https://learn.microsoft.com/azure/foundry/how-to/analyze-costs-cost-management)).
3. **Find your talking points.** In the main table, note one row with a status other than
   *List price (no discount)* (an investigate or timing-shift row) and one row without a
   deployment type, if any.
4. **Open these tabs**, at 125% zoom:
   - the workbook's **Claude (CCU)** tab;
   - **Azure Monitor > Dashboards with Grafana > `claude-ccu-billing-audit` > Open Dashboard with
     Grafana** (for steps 8 to 13);
   - **Log Analytics workspaces > `<audit workspace>` > Logs**, with the three queries from step 3
     pasted into three query tabs;
   - the [audit page](claude-ccu-audit.md) or the deck, for the diagrams.
5. **Reset the parameters:** Contracted discount `none`, Tolerance `2`, Deployment types `none`,
   Rate history *Earlier days use the rates as read*, Rate source *Live*, no row selected.

## The demo

### 1. The question (2 min)

- **Show:** the deck's title slide, or the intro text at the top of the Claude (CCU) tab.
- **Say:** "Procurement negotiated a discount on Claude. Finance gets an invoice in Claude
  Consumption Units and no discount line. How do we know the discount is on the bill? That's what
  this audit checks, every day."

### 2. How Claude is billed (3 min)

- **Show:** the method diagram in [the audit page](claude-ccu-audit.md#the-method).
- **Say:** "Claude bills in CCU at a fixed cent each. Tokens are converted to CCU at Anthropic's list
  rates, and the discount is applied in that conversion, so you only see it as fewer CCU
  ([How tokens become CCU](https://learn.microsoft.com/azure/foundry/foundry-models/concepts/claude-models-billing#how-tokens-become-ccu)).
  So we rebuild what the same tokens cost at list, and compare."
- **Walk through the worked example (synthetic):** 2 million input tokens at $3.00 per million is
  600 CCU; 400,000 output tokens at $15.00 is 600 CCU; on US Data Zone Standard, Claude 4.6 and later
  cost 1.1 × list ([Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing)), so
  1,320 CCU expected. 1,056 billed is a 20.0% effective discount: as contracted at 20%.

### 3. Architecture: a daily, read-only copy (3 min)

- **Show:** the architecture diagram, then the Logs tab.
- **Say:** "Once a day an Automation runbook, running as a managed identity with read-only roles,
  copies four things into Log Analytics: Azure Monitor's token totals, each deployment's model and
  type, Claude's billed CCU from Cost Management, and Anthropic's list rates from its public pricing
  page. Azure Monitor keeps token metrics for 93 days; the audit keeps them 400 days, so a closed
  quarter stays auditable."
- **Run** (behind the scenes this is the raw input the audit reads). Replace the placeholders with
  the customer's own subscription, Foundry resource and UTC days: the workbook's parameters don't
  scope a separate Logs query, and the workspace may hold other subscriptions. Each copy writes
  every day again, so the first two queries take the latest copy of each day. The table also holds
  per-model plans billed per 1,000 tokens, so the first query keeps only CCU.

  ```kusto
  // Claude's billed CCU per day, model and usage type, from the latest copy of each day
  let firstDay = datetime(<first UTC day, for example 2026-11-01>);
  let lastDay = datetime(<last UTC day>);
  let lastCopy = FoundryClaudeBilledUsage_CL
      | where SubscriptionId =~ '<subscription-id>' and Meter == '(copy coverage)' and UsageDate between (firstDay .. lastDay)
      | summarize arg_max(TimeGenerated, RunId) by SubscriptionId, UsageDate;
  FoundryClaudeBilledUsage_CL
  | where SubscriptionId =~ '<subscription-id>' and Meter != '(copy coverage)' and UnitOfMeasure has 'ccu'
  | join kind=inner (lastCopy | project SubscriptionId, UsageDate, RunId) on SubscriptionId, UsageDate, RunId
  | summarize BilledCcu = round(sum(Quantity), 2) by UsageDate, Model, UsageType
  | order by UsageDate desc, Model asc
  ```

  ```kusto
  // Azure Monitor's Claude token totals per day, model and token metric, from the latest copy of each day
  let firstDay = datetime(<first UTC day>);
  let lastDay = datetime(<last UTC day>);
  let lastCopy = FoundryTokenMetrics_CL
      | where FoundryResourceId =~ '<foundry-resource-id>' and Metric == '(copy coverage)' and Day between (firstDay .. lastDay)
      | summarize arg_max(TimeGenerated, RunId) by FoundryResourceId, Day;
  FoundryTokenMetrics_CL
  | where FoundryResourceId =~ '<foundry-resource-id>' and Metric != '(copy coverage)' and Model startswith 'claude'
  | join kind=inner (lastCopy | project FoundryResourceId, Day, RunId) on FoundryResourceId, Day, RunId
  | summarize Tokens = sum(Tokens) by Day, Model, Metric
  | order by Day desc, Model asc
  ```

  ```kusto
  // Anthropic's list rates as the daily copy last read them, USD per million tokens
  FoundryClaudeRates_CL
  | where TimeGenerated > ago(7d)
  | summarize arg_max(TimeGenerated, *) by Model, Tier
  | project TimeGenerated, Model, Tier, InputPerM, CacheWrite5mPerM, CacheWrite1hPerM, CacheReadPerM, OutputPerM, DataZoneMultiplier, Status
  | order by Model asc, Tier asc
  ```

- **Point at:** `UsageType` (input-tokens, output-tokens, cache reads and writes) on the bill, and
  the matching token metrics (`InputTokens`, `OutputTokens`, `cacheReadInputTokens`,
  `ephemeral5mInputTokens`, `ephemeral1hInputTokens`). In the third tab, the `(rates check)` row
  with **Status** `OK`, and the customer's models with the time they were read.

### 4. Freshness and completeness (3 min)

- **Show:** the status tiles at the top of the Claude (CCU) tab.
- **Point at, left to right:** UTC days in the period; Foundry resources; *Token metrics copied* and
  *Claude's bill copied* (resource-days and subscription-days, with the last copy in UTC);
  *Anthropic list rates*, **Live**, with the time the daily copy last read Anthropic's pricing
  page; *Completeness*.
- **Say:** "Read these first. If a day wasn't copied, or a row can't be compared, the audit says so
  here, and it never counts a missing day as zero. The list rates come from Anthropic's pricing
  page, read every day, so nobody maintains a price list. If a price changes, the days around the
  change are shown but not compared, because they could be billed at either rate."
- **Behind the scenes:** the tile reads **Failed** if the last read of the page failed, and
  **Stale** after 2 days without a read; the audit then keeps the rates it read before
  ([details](claude-ccu-audit.md#anthropics-list-rates)).

### 5. Expected against billed (6 min)

- **Show:** the headline tiles, then the main table.
- **Point at:** *Billed Claude CCU (all)*, *Compared* (the share of it the audit could check; the
  headline needs 95%), *Expected CCU at list*, *Effective discount*, *Difference vs list* and the
  verdict. With no contract entered, the difference is against list price.
- **Then:** in the main table, select the row you noted (for example a cache-write row marked
  *Billed below list (investigate)*). The daily table below shows that row by UTC day.
- **Say:** "Here is the day it happened, with the tokens, the list rate, the multiplier, expected and
  billed CCU. When a gap is mostly offset by the opposite gap on the next day, the audit flags a
  possible timing shift: we have seen usage near midnight UTC land on the next day's bill, but the
  flag doesn't prove the cause, and it doesn't change what is compared. Anything else is
  something to raise with support, with exactly these rows."
- **Behind the scenes:** expected CCU = tokens × rate ÷ 10,000, × 1.1 for US Data Zone Standard on
  Claude 4.6 and later; effective discount = 1 − sum of billed ÷ sum of expected over the compared
  days.

### 6. Scenario: a 20% contracted discount (4 min)

- **Do:** set **Contracted discount** to `*=20` (every model).
- **Expected:** *Contracted discount* 20.0%; the last tile becomes *Difference (points)*: about
  −20 points if the bill is at list; the verdict *Investigate*; rows *Discount differs*. Rows billed
  at the contracted rate would read *Discount as contracted*.
- **Variation:** per-model entries such as `claude-opus-5-5=20, claude-sonnet-5=15` set each
  model's own discount, and the headline's contracted discount becomes their average weighted by
  expected CCU at list. Models not listed count as 0% unless you add `*=`.
- **Say:** "Enter your contract once and the audit checks every model, token type and day against
  it. The tolerance, 2 points here, absorbs rounding."
- **Reset:** Contracted discount back to `none`.

### 7. Edge cases (5 min)

Pick two or three:

- **Incomplete data:** set the Period to start before your first copy. *Claude's bill copied*
  reads less than *n of n* and *Completeness* reads *Incomplete*. The headline can still be
  assessed: it is based on the billed CCU that was copied. Say so: "completeness tells you whether
  every day is copied and every row compared; the headline tells you what the compared part shows."
- **No rate:** set **Rate history** to *No rate for earlier days*. Rows become *No rate*, the
  headline reads *Not assessed*, never a 100% discount. Set it back.
- **No deployment type:** a deleted deployment of a Claude 4.6-or-later model whose type was never
  recorded is compared at 1.0x and 1.1x (earlier models are 1.0x either way); enter
  `deployment=GlobalStandard` in **Deployment types** to fix it.
- **Older bills without a model:** for a period before CCU rows carried the model, *Days billed
  without a model* compares them per resource group, as totals.
- **Data checks:** the last table lists copies, coverage, rates and deployment types per source.

### 8. Open the dashboard (1 min)

- **Do:** switch to the **Dashboards with Grafana** tab: **Azure Monitor > Dashboards with Grafana >
  `claude-ccu-billing-audit` > Open Dashboard with Grafana**.
- **Say:** "The same audit, as an Azure Monitor dashboard with Grafana: no Grafana server to run, and
  it queries the same tables as you, with your own access."

![The dashboard: a real capture from a non-production tenant, billing values masked](images/claude-ccu-dashboard-overview.png)

*Captured before the links bar gained its link to the dashboard for Azure OpenAI and other models:
the live dashboard shows that link first, then the workbook link.*

### 9. Data readiness (1 min)

- **Point at:** the top strip: coverage of both copies, the last copy, *Anthropic list rates: Live*
  and *Rates read*, *Rates for earlier days: Assumed*, *Rows not compared*, *Days excluded* and
  *Completeness*.

### 10. Billing and discount, and the verdict (2 min)

- **Point at:** *Billed Claude CCU (all)*, *Compared*, *Not compared (CCU)*, *Expected CCU at list*,
  *Effective discount*, *Contracted discount entered*, *Difference vs list* and the verdict box.
- **Say:** "Same figures as the workbook: the dashboard runs the workbook's queries."

### 11. Status by UTC day (2 min)

- **Point at:** one line per model, token type and deployment type, one cell per day: blue at list
  or as contracted, amber investigate, violet a possible timing shift, slate not compared, faint no
  copied records that day. Hover a cell for its status.

### 12. Select a model row (1 min)

- **Do:** in **Expected at list vs billed CCU**, click the model name of the row you noted: it is a
  link, **Show this row by UTC day**. **Selected row** at the top fills in, and **By UTC day** shows
  that row. Clear **Selected row** to list every row again.

### 13. Same numbers as the workbook (1 min)

- **Say:** "Both views use the same KQL on the same UTC days, and were checked against each other
  to four decimals. The workbook adds the request-level tabs; the dashboard is the one-screen view
  to share: viewers need Reader on the dashboard and read access to the audit workspace, Monitoring
  Reader or Log Analytics Reader
  ([access](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards),
  [workspace roles](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access))."

### 14. Next steps (4 min)

- Enter the real contracted discount in both views, and agree the tolerance.
- Review once a month, after the invoice closes, for the closed month.
- The list rates keep themselves current: the daily copy reads
  [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing). Check the *Anthropic
  list rates* tile reads **Live** before each monthly review.
- Share the dashboard: Reader on the dashboard, and Log Analytics Reader (or Monitoring Reader) on
  the audit workspace.
- Raise any *investigate* day with support, with the rows from the daily table.

## If something goes wrong

| Symptom | Cause | Fix |
|---|---|---|
| Status tiles show *Incomplete* for recent days | The copy hasn't run since | Start the runbook, wait about 10 minutes, refresh |
| A model reads *No rate* | Anthropic's page doesn't list it, or it's new and not read yet | Wait for the next daily copy; if the page doesn't list it, add it to **Claude list rates** (and the dashboard's `rates` variable) |
| *Anthropic list rates* reads **Failed** or **Stale** | The last read of the pricing page failed, or the copy hasn't run for 2 days | Open **Data checks** for the reason; check the Automation job. The audit keeps the rates read before |
| *No deployment type* rows | The deployment was deleted before the first copy | Enter `deployment=GlobalStandard` or `deployment=DataZoneStandard` |
| Dashboard panels are empty and say *No compared days for this scope* | Time range or **Foundry resources** excludes the usage | Set *Last 30 days* and *All* |
| Dashboard panels show an access error | The viewer can't read the audit workspace | Give Log Analytics Reader (or Monitoring Reader) on the workspace |
| Dashboard says *Failed to load dashboard* | The definition JSON was edited and is malformed | Deploy the audit again with the **Deploy to Azure** button and the same values, or with `Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` |
| No live data available | A new environment, or no Claude usage | Show the empty state: *Nothing billed*, *Not assessed*, and the worked example |

![The empty state in an environment with no Claude usage](images/claude-ccu-dashboard-empty.png)

*Captured before the links bar gained its link to the dashboard for Azure OpenAI and other models.*

## After the demo

Nothing to clean up: the audit only reads. Reset **Contracted discount** to `none` and clear
**Selected row** if you changed them in a shared view; workbook parameters and dashboard variables
aren't saved unless you select **Save**.
