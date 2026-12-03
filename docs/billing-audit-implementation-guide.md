# Implementation guide: Foundry billing audit

This guide takes you from nothing to a working billing audit, and then explains how to use it.
For why it's built this way, see the [design document](billing-audit.md).

When you finish, you'll have:

- **An audit workspace** with two tables, one for billed usage copied from Cost Management and
  one for your gateway's record of each request.
- **A data collection rule** that accepts rows for both tables.
- **The Foundry billing audit workbook** in Azure Monitor.
- **Two dashboards in Azure Monitor dashboards with Grafana**, if you want them: the audit of
  Azure OpenAI and other models billed in tokens, and the Claude (CCU) audit.
- **A daily copy** of billed usage, run by Azure Automation.
- **Your gateway's records**, sent after each call. This part is optional.

Plan for about an hour of work spread over a day. New role assignments take up to 30 minutes to
apply, and billing data arrives a day late.

- [Before you start](#before-you-start)
  - [What needs Foundry's diagnostic setting, and what doesn't](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)
- [Part 1: Deploy the audit resources](#part-1-deploy-the-audit-resources)
- [Part 2: Add the workbook or the dashboards by hand (only if needed)](#part-2-add-the-workbook-or-the-dashboards-by-hand-only-if-needed)
  - [Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana)
- [Part 3: Copy billed usage from Cost Management](#part-3-copy-billed-usage-from-cost-management)
- [Part 4: Send your gateway's records](#part-4-send-your-gateways-records)
- [Part 5: Use the workbook](#part-5-use-the-workbook)
  - [The same audit in Azure Monitor dashboards with Grafana](#the-same-audit-in-azure-monitor-dashboards-with-grafana)
- [Part 6: Audit a closed month](#part-6-audit-a-closed-month)
- [Script reference](#script-reference)
- [Troubleshooting](#troubleshooting)
- [Remove everything](#remove-everything)
- [Sources](#sources)

## Before you start

### 1. Get the tools

You need these on the computer that runs the scripts:

| Tool | Check | Notes |
|---|---|---|
| PowerShell 7 | `$PSVersionTable.PSVersion` | The scripts stop on Windows PowerShell 5.1. |
| Azure CLI | `az version` | Sign in with `az login --tenant <tenant-id>`. |
| Bicep CLI | `az bicep version` | Needed to deploy `main.bicep` in Part 1. Install it with `az bicep install` if it's missing. |
| This repository | | Clone it, or download it as a ZIP and extract it. Run the commands below from the repository folder. |

Each script has full help:

```powershell
Get-Help ./billing-audit/Copy-FoundryBilledUsage.ps1 -Full
```

### 2. Check the permissions

| Who | Role | Scope | For |
|---|---|---|---|
| The person who deploys | **Owner**, or **Contributor** plus **User Access Administrator** | The audit resource group | Creating the resources, and the role on the data collection rule |
| The person who deploys | **Reader** | The Foundry resources, in every subscription you audit | Finding the resources and the workspaces that receive their logs |
| The person who deploys | **Log Analytics Contributor**, or Contributor | An existing workspace in another resource group or subscription, if you use one | Adding the tables to it |
| The person who deploys, with `-GrafanaDashboard` | Permission to register resource providers, for example **Contributor** | The audit subscription, only if the `Microsoft.Dashboard` resource provider isn't registered there yet | The script registers it before it deploys the dashboards |
| The copy job (you, then the Automation identity) | **Cost Management Reader** | Each subscription with Foundry resources, or a management group above them | Reading billed usage |
| The copy job | **Monitoring Metrics Publisher** | The data collection rule | Writing rows |
| The copy job | **Monitoring Reader** | Each Foundry resource | Reading the token metrics and the deployments for the [Claude (CCU) tab](claude-ccu-audit.md). The deploy script's `-CopyIdentityObjectId` assigns it |
| Your gateway | **Monitoring Metrics Publisher** | The data collection rule | Writing gateway records |
| People who use the workbook | **Log Analytics Reader** | The audit workspace and every Foundry logs workspace | Running the queries. The Claude (CCU) tab reads only the audit workspace |
| People who use the workbook | **Workbook Reader**, or **Reader** | The workbook | Opening it |
| People who use the workbook | **Reader** | The Foundry resources | The resource lists in the workbook show only resources you can read ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)) |
| Anyone who saves a copy of the workbook | **Workbook Contributor** | The target resource group | Saving ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control)) |
| People who use the dashboard **Foundry billing audit: Azure OpenAI and other models** (optional) | **Reader** | The dashboard resource | Opening it ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |
| People who use that dashboard | [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) | The audit workspace and every Foundry logs workspace | Running its panels. They run as the viewer and read `AzureDiagnostics` across the logs workspaces, which needs read permission on each |
| People who use that dashboard | **Reader**, or other read access | The Foundry resources, or a scope above them | Its **Foundry resources** list queries Azure Resource Graph as the viewer, which returns only resources the viewer can read, without saying when the list is partial. Workspace access alone doesn't list them ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)) |
| People who use the dashboard **Claude (CCU) billing audit** (optional) | **Reader** on the dashboard, and [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or **Monitoring Reader**, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) on the audit workspace | The dashboard; the audit workspace | Opening it and running its panels, which run as the viewer and read only its tables in the audit workspace |
| Anyone who edits a dashboard | **Contributor** | The dashboard | Saving a change, for example to a variable ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |

### 3. Make sure Foundry's logs are flowing

The audit of Azure OpenAI and the other models billed in tokens compares Foundry's per-request
logs with the bill. Every Foundry resource it audits needs a diagnostic setting that sends **Azure
OpenAI Request Usage** and **Request and Response Logs** to a Log Analytics workspace. If you
haven't done this, follow
[Step 3 of the request-level metering guide](request-level-metering.md#step-3-turn-on-the-diagnostic-setting).
The Claude (CCU) audit doesn't need these logs: see
[What needs Foundry's diagnostic setting, and what doesn't](#what-needs-foundrys-diagnostic-setting-and-what-doesnt).

**Check it.** Run this query in that workspace, under **Logs**:

```kusto
AzureDiagnostics
| where TimeGenerated > ago(1d)
| where ResourceProvider == 'MICROSOFT.COGNITIVESERVICES'
| where Category in ('AzureOpenAIRequestUsage', 'RequestResponse')
| summarize Rows = count(), LastRow = max(TimeGenerated) by Resource, Category
| order by Resource asc
```

You should see a row for each Foundry resource that had traffic. The audit can only compare days
the logs cover, so turn the setting on before the period you want to audit.

### What needs Foundry's diagnostic setting, and what doesn't

Foundry produces two kinds of monitoring data, and they reach Azure Monitor differently:

- **Resource logs:** one row per request. Foundry generates them, but you must route them to a Log
  Analytics workspace with a diagnostic setting before you can keep or query them
  ([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs)).
  The audit reads two categories, both in the `AzureDiagnostics` table
  ([Learn](https://learn.microsoft.com/azure/foundry/openai/monitor-openai-reference#resource-logs)):
  - `AzureOpenAIRequestUsage` (**Azure OpenAI Request Usage**), for OpenAI models and model-router;
  - `RequestResponse` (**Request and Response Logs**), for the other models billed in tokens, such
    as Grok, DeepSeek, Llama, Mistral and Cohere
    ([why each](billing-audit.md#choose-the-log-source-per-model-and-drop-microsofts-internal-copies)).

  A setting that sends the category group **allLogs** or **audit** includes both. *Observed, not
  documented (2026-12-03): Learn's category tables don't list the groups, but the diagnostic
  settings categories API lists `Audit` and `allLogs` for both categories, on Foundry resources in
  two tenants. To check a resource:*

  ```powershell
  az rest --method get --url "https://management.azure.com<foundry-resource-id>/providers/Microsoft.Insights/diagnosticSettingsCategories?api-version=2021-05-01-preview" `
      --query "value[?properties.categoryType=='Logs'].{category: name, groups: join(', ', properties.categoryGroups)}" -o table
  ```
- **Platform metrics:** token totals per deployment. Azure Monitor collects them with no
  configuration ([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics)).

So only the features that read per-request logs need the diagnostic setting. Everything else reads
the audit workspace, which the daily copy and your gateway fill through the Logs Ingestion API, or
reads Azure Resource Graph.

**Where each input comes from:**

| Input | Source | Needs Foundry's diagnostic setting? |
|---|---|---|
| Tokens of each request | Foundry's resource logs, in the Foundry logs workspaces (`AzureDiagnostics`) | **Yes** |
| Billed usage and cost, including Claude's billed CCU | Cost Management, copied daily to `FoundryBilledUsage_CL` and `FoundryClaudeBilledUsage_CL` | No |
| Token totals per day, deployment and token type | Azure Monitor platform metrics, copied daily to `FoundryTokenMetrics_CL` | No |
| Deployments: model and deployment type | Azure Resource Manager, copied daily to `FoundryDeployments_CL` | No |
| Your gateway's record of each request | Your gateway, in `FoundryGatewayRequests_CL` ([Part 4](#part-4-send-your-gateways-records)) | No |
| The lists of subscriptions, workspaces and Foundry resources | Azure Resource Manager and Azure Resource Graph | No |

**The workbook:**

| Tab | Item | Needs the setting? | Without it |
|---|---|---|---|
| (top) | **Subscriptions**, **Audit workspace**, **Foundry logs workspaces**, **Foundry resources** | No | The lists still fill: none of them reads the logs |
| Audit summary | The tiles, **Logged against billed, per deployment and token type**, **The selected row, by UTC day** | **Yes** | The billed rows read *Billed, not logged*: there's nothing to compare them with |
| Daily | **Billed against Foundry logs, priced, per UTC day**, **Per day and deployment (all token types)**, **Requests behind the selected day and deployment (500 most expensive)** | **Yes** | Only the billed side shows |
| Requests | **Requests in the window, by result**, **One row per request (newest 2,000)**, **Every record for the apim-request-id above** | **Yes**, to compare | Your gateway's records still show, each as *Not in Foundry logs* (*Waiting for logs* for its first 15 minutes); a lookup finds only the gateway's record |
| Not comparable | **Not comparable with token logs** | Partly | Rows that come from the bill still show; rows that come from the logs don't |
| Claude (CCU) | Every item | No | Unchanged: it reads only the audit workspace |
| Data checks | **Sources per Foundry resource** | No: it reads the logs when they're there | It flags the gap: *Billed but no Foundry logs: check the diagnostic setting and the Foundry logs workspaces.* |
| Data checks | **Fields in Foundry's usage log (watch for new token fields)** | **Yes**, `AzureOpenAIRequestUsage` | Empty |
| Data checks | **Copies of billed data from Cost Management** | No | Unchanged |
| How to read this | Text | No | Unchanged |

**The dashboard Foundry billing audit: Azure OpenAI and other models:** the same as the workbook's
tabs, row by row:

| Row | Panel | Needs the setting? |
|---|---|---|
| (top) | **Foundry resources** (Azure Resource Graph, as the viewer), **Foundry logs workspaces** (the list set at deployment) | No |
| Audit summary | **Foundry resources in scope** | No |
| Audit summary | The tiles and their notes, **Logged against billed, per deployment and token type**, **The selected row, by UTC day** | **Yes** |
| Daily | Its three panels, as in the workbook | **Yes** |
| Requests | **Request window (UTC)** | No |
| Requests | **Requests in the window, by result**, **One row per request (newest 2,000)**, **Every record for the apim-request-id above** | **Yes**, to compare; gateway records show without it, as in the workbook |
| Not comparable | **Not comparable with token logs** | Partly, as in the workbook |
| Data checks | **Sources per Foundry resource** | No: it reads the logs when they're there, and flags a billed resource that has none |
| Data checks | **Copies of billed data from Cost Management** | No |
| Data checks | **Fields in Foundry's usage log (watch for new token fields)** | **Yes** |
| How to read this | Text | No |

**The dashboard Claude (CCU) billing audit:** no panel or variable needs the setting. It reads
only `FoundryClaudeBilledUsage_CL`, `FoundryTokenMetrics_CL` and `FoundryDeployments_CL` in the
audit workspace; even its **Foundry resources** list is a query on that copied data.

**Why the difference:**

- **The request-level audit needs each request.** It joins each request to your gateway's record
  on `apim-request-id` (Foundry logs it as `CorrelationId`), lists the requests behind a day, and
  separates cached input, which is billed at its own rate. Metrics can't do any of these: they're
  totals with no request ID, and on the OpenAI path cached tokens are folded into `InputTokens`
  while the cache metric stays `0`
  ([measured](../README.md#2-cache-tokens-move-in-opposite-directions-by-publisher)).
- **The Claude (CCU) audit needs only daily totals.** It compares per day, deployment, model and
  token type, which the metrics already split: `cacheReadInputTokens`, `ephemeral5mInputTokens`
  and `ephemeral1hInputTokens` carry Claude's cache reads and writes separately from `InputTokens`
  ([measured](../README.md#2-cache-tokens-move-in-opposite-directions-by-publisher)). The daily
  copy stores them in the audit workspace because Azure Monitor keeps platform metrics for 93 days
  ([Learn](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics#retention-of-metrics)).
  Per-request logs were rejected for Claude
  ([why](claude-ccu-audit.md#design-choices-and-what-we-rejected)).

**If you audit only Claude,** you can skip the diagnostic setting. The deploy script then warns
*No diagnostic setting sends AzureOpenAIRequestUsage to a workspace for: ...*, and if no workspace
receives Foundry's logs, it sets **Foundry logs workspaces** to the audit workspace. The request-level
tabs and dashboard then have no logs to compare with the bill.

**Cost:** collecting data in a Log Analytics workspace has a cost, which depends on how much the
diagnostic setting sends, so Learn recommends collecting only the categories you need
([Foundry Models](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#configure-diagnostic-settings),
[diagnostic settings](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs)).
The audit uses `AzureOpenAIRequestUsage` for OpenAI models and model-router, and `RequestResponse`
for the other models billed in tokens.

## Part 1: Deploy the audit resources

Use **Option A** unless you deploy everything through your own pipeline.

### Plan where things go

The audit works with Foundry resources in any subscription, resource group and region of one
Microsoft Entra tenant. Decide three things first:

| Decision | Options | How to choose |
|---|---|---|
| **Which Foundry resources** | Every subscription in the tenant, a list of subscriptions, some resource groups, some regions, or a list of resources | One audit can cover all of them. For data residency, deploy one audit per geography, for example one for Europe with `-FoundryLocation westeurope, swedencentral, francecentral`. |
| **Where the audit data lives** | A new workspace in the audit resource group, an existing workspace in that group, or an existing central workspace in any resource group or subscription | The audit tables hold billed usage and your gateway's records, including app and end-user names. Put them where that data is allowed to live. |
| **The region** | The audit workspace's region | The data collection rule must be in the same region as its workspace ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#data-collection-rule)). With an existing workspace, the script uses its region. With a new one, you choose it with `-Location`. Nothing defaults to a region. |

The Foundry resources and the workspaces that receive their logs can be in other regions. The
workbook reads them with cross-workspace queries, and Cost Management has no regions.

### Option A: the deploy script (recommended)

1. Sign in, and go to the repository folder:

   ```powershell
   az login --tenant <tenant-id>
   cd <path-to>/foundry-usage-metering
   ```

2. **Preview with `-WhatIf`.** It finds everything and shows what it would change, but changes
   nothing:

   ```powershell
   ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> `
       -ResourceGroup rg-foundry-billing-audit -Location <region> -FoundrySubscriptionId '*' -WhatIf
   ```

   - `-SubscriptionId` and `-ResourceGroup` are where the audit resources go.
   - `-Location` is the region for a new workspace, for example `westeurope`. Leave it out when
     the resource group exists (its region is used) or when you use an existing workspace.
   - `-FoundrySubscriptionId '*'` searches every subscription you can read in the tenant. Leave it
     out to search only the audit subscription, or list subscriptions separated by commas.

   It lists the Foundry resources with their region, resource group and subscription, then the
   logs workspaces it picked, for example:

   ```text
   Foundry resources to audit: 10, in 1 subscription(s) and 4 region(s):
     foundry-au-01         australiaeast   rg-ai-australia            <subscription-id>
     foundry-se-01         swedencentral   rg-ai-sweden               <subscription-id>
     ...
   Audit workspace: law-foundry-billing-audit, new, in westeurope.
   Foundry logs workspace: <workspace-name>, receives the logs of 10 resource(s).
   ```

   Narrow the search if the list has resources you don't audit:
   `-FoundryResourceGroup` (resource groups), `-FoundryLocation` (regions) or
   `-FoundryResourceId` (exact resources). Each takes several values separated by commas.

3. **Deploy.** Run the same command without `-WhatIf`. The script does five things:

   - **Foundry resources:** finds the resources of kind AIServices and OpenAI, as in the preview.
   - **Foundry logs workspaces:** reads each resource's diagnostic settings and picks the fewest
     workspaces that receive the usage log from all of them. With resources in several regions,
     that's often one workspace per region. It warns about resources that send their logs nowhere.
   - **Resource group:** creates it in `-Location` if it doesn't exist. An existing group, and its
     tags, are left alone.
   - **Deployment:** deploys [main.bicep](../billing-audit/main.bicep): the workspace
     `law-foundry-billing-audit` (unless you use an existing one), the tables
     `FoundryBilledUsage_CL` and `FoundryGatewayRequests_CL`, the data collection rule
     `dcr-foundry-billing-audit` in the workspace's region, and the workbook
     **Foundry billing audit** with its subscriptions, workspaces and Foundry resources filled in.
   - **Upload role:** gives your signed-in identity, user or service principal, Monitoring
     Metrics Publisher on the rule.

   With `-GrafanaDashboard`, it then deploys the two dashboards to Azure Monitor dashboards with
   Grafana ([how to use them](#the-same-audit-in-azure-monitor-dashboards-with-grafana)).

4. Read the output. It ends with a list like this:

   ```text
   SubscriptionId                  : <audit-subscription-id>
   ResourceGroup                   : rg-foundry-billing-audit
   Location                        : westeurope
   AuditWorkspaceResourceId        : /subscriptions/.../workspaces/law-foundry-billing-audit
   AuditWorkspaceId                : <workspace-guid>
   LogsWorkspaceResourceId         : {/subscriptions/.../workspaces/<logs-workspace-1>, /subscriptions/.../workspaces/<logs-workspace-2>}
   FoundryResources                : 10
   FoundrySubscriptions            : <subscription-id-1>,<subscription-id-2>
   DataCollectionRuleImmutableId   : dcr-<32 characters>
   LogsIngestionEndpoint           : https://dcr-foundry-billing-audit-xxxx-westeurope.logs.z1.ingest.monitor.azure.com
   WorkbookResourceId              : /subscriptions/.../workbooks/<guid>
   GrafanaAuditDashboardResourceId : /subscriptions/.../dashboards/foundry-billing-audit
   GrafanaDashboardResourceId      : /subscriptions/.../dashboards/claude-ccu-billing-audit
   ```

   Just above it are the exact copy command for Part 3, with every Foundry subscription, and a
   link to the workbook. With `-GrafanaDashboard`, there's also a link to each dashboard; without
   it, the two dashboard IDs are empty.

5. **Save `DataCollectionRuleImmutableId`, `LogsIngestionEndpoint` and `FoundrySubscriptions`.**
   The copy job and your gateway need them.

6. **Check `LogsWorkspaceResourceId`.** Together, these workspaces must receive the logs of
   every Foundry resource ([Before you start](#3-make-sure-foundrys-logs-are-flowing)).
   - If the script warned about resources with no logs, turn on their diagnostic setting and run
     it again.
   - To choose the workspaces yourself, run it again with
     `-LogsWorkspaceResourceId <workspace-resource-id-1>, <workspace-resource-id-2>`.

**Common variations:**

```powershell
# One audit for the European Foundry resources of two subscriptions, stored in West Europe
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit-eu `
    -Location westeurope -FoundrySubscriptionId '<subscription-id-1>,<subscription-id-2>' `
    -FoundryLocation westeurope, swedencentral, francecentral

# Add the tables to a central workspace in another resource group or subscription.
# The rule goes in that workspace's region; leave -Location out.
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -WorkspaceResourceId /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>

# Add the tables to a workspace that already exists in the audit resource group
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -UseExistingWorkspace -WorkspaceName <existing-workspace-name>

# Audit exactly these resources, choose the logs workspaces, and let your gateway and the Automation identity upload
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit `
    -FoundryResourceId <foundry-resource-id-1>, <foundry-resource-id-2> `
    -LogsWorkspaceResourceId <workspace-resource-id-1>, <workspace-resource-id-2> `
    -UploaderObjectId <gateway-object-id>, <automation-identity-object-id>

# A second audit next to the first one: give the rule and the workbook other names
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -FoundryLocation australiaeast -DataCollectionRuleName dcr-foundry-billing-audit-au -WorkbookDisplayName 'Foundry billing audit (Australia)'

# Deploy the tables and the rule, but no workbook
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> -SkipWorkbook

# Also give the Automation identity Monitoring Reader on each Foundry resource (for the Claude (CCU) tab),
# and add both dashboards to Azure Monitor dashboards with Grafana: foundry-billing-audit (Azure OpenAI and
# other models) and claude-ccu-billing-audit (Claude). With -WhatIf, it also prints the subscriptions and
# the filter that the first one's Foundry resources list would use.
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit `
    -CopyIdentityObjectId <automation-identity-object-id> -GrafanaDashboard

# A second audit in the same resource group: give the dashboards other names too (they must differ)
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -FoundryLocation australiaeast -DataCollectionRuleName dcr-foundry-billing-audit-au -WorkbookDisplayName 'Foundry billing audit (Australia)' `
    -GrafanaDashboard -GrafanaAuditDashboardName foundry-billing-audit-au -GrafanaDashboardName claude-ccu-billing-audit-au
```

**An existing workspace is never changed.** The script adds the tables and nothing else, and
it stops if `-Location` names another region than the workspace's.

**You can run the script again.** It updates the same resources and doesn't create duplicates.

> **A rerun replaces the workbook with the template in this repository.** If you change the
> workbook, save your version under another name with **Save As**.

### Option B: your own pipeline, with main.bicep

[main.bicep](../billing-audit/main.bicep) deploys the same resources. Without a value for
`workbookSerializedData`, it deploys no workbook; add the workbook in
[Part 2](#add-the-workbook), and the two dashboards with Grafana in
[Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana).

1. Create a parameters file, for example `billing-audit.parameters.json`:

   ```json
   {
     "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
     "contentVersion": "1.0.0.0",
     "parameters": {
       "location": { "value": "westeurope" },
       "workspaceName": { "value": "law-foundry-billing-audit" },
       "createWorkspace": { "value": true },
       "uploaders": { "value": [
         { "objectId": "<gateway-object-id>", "principalType": "ServicePrincipal" },
         { "objectId": "<your-object-id>", "principalType": "User" }
       ] },
       "tags": { "value": { "purpose": "foundry-billing-audit" } }
     }
   }
   ```

2. Preview the changes, then deploy:

   ```powershell
   az deployment group what-if --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/main.bicep --parameters '@billing-audit.parameters.json'
   az deployment group create --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/main.bicep --parameters '@billing-audit.parameters.json'
   ```

3. Read the deployment outputs:

   | Output | What it holds |
   |---|---|
   | `dataCollectionRuleImmutableId` | The rule's immutable ID |
   | `logsIngestionEndpoint` | The rule's ingestion endpoint |
   | `workspaceResourceId` | The audit workspace |
   | `workspaceLocation` | The audit workspace's region, which is also the rule's |

To use an existing workspace in another resource group or subscription, set
`existingWorkspaceResourceId` to its resource ID and `location` to its region. The template adds
the tables there through a nested deployment, so you need Log Analytics Contributor on it.

All parameters are listed under [main.bicep](#mainbicep) in the script reference.

## Part 2: Add the workbook or the dashboards by hand (only if needed)

Skip this part if the deploy script deployed what you need.

### Add the workbook

You need this if:

- you ran the deploy script with `-SkipWorkbook`,
- you deployed `main.bicep` without the workbook,
- you want a copy in another subscription or resource group.

1. In the Azure portal, open **Monitor** > **Workbooks**.
2. Select **New**. An empty workbook opens in edit mode.
3. Open the Advanced Editor:
   - Select **Advanced Editor** (`</>`) on the toolbar.
   - If the toolbar is narrow, the button is under **...** (**Show more options**).
4. Under **Template Type**, keep **Gallery Template**.
5. Open [foundry-billing-audit.workbook](../billing-audit/foundry-billing-audit.workbook) in a text
   editor. Copy all of it, and paste it over the JSON in the editor.
6. Select **Apply**. The workbook appears, with **Subscriptions** unset and the message *No
   resources are selected*.
7. Set the four resource parameters:
   - **Subscriptions:** select every subscription with Foundry resources or workspaces, or
     **All**.
   - **Audit workspace:** selects `law-foundry-billing-audit` by itself. If you used another
     name, select it.
   - **Foundry logs workspaces:** select every workspace from
     [Before you start](#3-make-sure-foundrys-logs-are-flowing), for example one per region. You
     can select several; a request logged in more than one is counted once. These are never
     selected for you.
   - **Foundry resources:** every Foundry resource is selected. Clear any you don't audit.
8. Wait for the tiles to load on **Audit summary**.
9. Save the workbook:
   1. Select **Save**. For a new workbook, the **Save as** pane opens.
   2. Enter a **Title**, for example `Foundry billing audit`.
   3. Choose the **Subscription**, **Resource group** and **Location**.
   4. Confirm ([Learn](https://learn.microsoft.com/entra/identity/monitoring-health/howto-use-workbooks#create-a-new-workbook)).
10. To open it later, go to **Monitor** > **Workbooks**. It's listed under
    **Recently modified workbooks**.

### Add the two dashboards with Grafana

`Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` deploys both dashboards for you. You need this
section if:

- you ran the deploy script without `-GrafanaDashboard`,
- you deployed `main.bicep` from your own pipeline ([Option B](#option-b-your-own-pipeline-with-mainbicep)),
- you want the dashboards in another resource group or subscription.

**The quickest way** is to run the deploy script again with the same parameters, plus
`-GrafanaDashboard`. It's safe to rerun: it brings what it deployed back to the repository's
versions and adds the two dashboards. That includes the workbook, so if you changed the deployed
workbook in the portal, save your version as a copy first.

**Otherwise, build the two dashboard files, then import or deploy them.** The dashboard JSON in
the repository has placeholders for the audit workspace, the Foundry logs workspaces, where the
Foundry resources list searches, and the links, so you can't import it as it is.
[Build-GrafanaDashboard.ps1](#build-grafanadashboardps1) fills them in the same way as the deploy
script. It reads nothing from Azure and changes nothing there.

1. **Find the values.** Let the deploy script find them: run it with the parameters you deploy
   with, plus `-WhatIf`. It changes nothing. As a deployment would, it finds the audit workspace
   and its region, the subscriptions that have Foundry resources, and the fewest workspaces that
   receive their logs, and returns them:

   ```powershell
   $plan = ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <subscription-id> `
       -ResourceGroup <rg> -FoundrySubscriptionId <foundry-subscription-id> -WhatIf
   $plan | Format-List AuditWorkspace, Location, LogsWorkspaceResourceId, FoundrySubscriptions
   ```

   Then find the tenant and the workbook. The second command lists the workbooks in the resource
   group; use the billing audit workbook's ID. Skip it if you have no workbook.

   ```powershell
   az account show --subscription <subscription-id> --query tenantId -o tsv
   az resource list --subscription <subscription-id> -g <rg> `
       --resource-type Microsoft.Insights/workbooks --query "[].id" -o tsv
   ```

   **To enter the values by hand instead:**
   - **Audit workspace:** `az monitor log-analytics workspace show --subscription <subscription-id> -g <rg> -n law-foundry-billing-audit --query id -o tsv`
   - **Region:** the audit workspace's region, which is where the deploy script puts the dashboards.
   - **Foundry logs workspaces:** for each Foundry resource, a workspace whose diagnostic setting
     sends `AzureOpenAIRequestUsage`, or the category group `allLogs` or `audit`, which include it
     ([details](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)). One per resource is
     enough. This lists each setting's workspace and logs:

     ```powershell
     az monitor diagnostic-settings list --subscription <subscription-id> --resource <foundry-resource-id> `
         --query "[].{workspace: workspaceId, logs: join(', ', logs[?enabled].[category || categoryGroup][])}" -o table
     ```

     Leave them out if you audit only Claude.
   - **Foundry subscriptions:** the subscriptions with the Foundry resources you audit.

2. **Build the files:**

   ```powershell
   ./billing-audit/Build-GrafanaDashboard.ps1 -SubscriptionId <subscription-id> -ResourceGroup <rg> `
       -TenantId <tenant-id> -WorkspaceResourceId $plan.AuditWorkspace -Location $plan.Location `
       -LogsWorkspaceResourceId $plan.LogsWorkspaceResourceId -FoundrySubscriptionId $plan.FoundrySubscriptions `
       -WorkbookResourceId <workbook-id>
   ```

   Narrow it as you narrowed the deploy script's search. Pass the same `-FoundryResourceGroup` or
   `-FoundryLocation` values, or, if you used `-FoundryResourceId`, pass
   `-FoundryResourceId $plan.FoundryResources`. They narrow the dashboard's **Foundry resources**
   list the same way. If you deployed with `-Tags`, pass the same tags. Leave out
   `-WorkbookResourceId` if you have no workbook; the link to it is then empty. With these values,
   the files are identical to what the deploy script deploys.

   It writes four files to `./grafana-dashboards`: `foundry-billing-audit.json` and
   `claude-ccu-billing-audit.json` to import, and a `.parameters.json` for each to deploy with
   Bicep. Each dashboard links to the other by its resource name, so create them with these names,
   or set others with `-GrafanaAuditDashboardName` and `-GrafanaDashboardName`.

3. **Import them in the Azure portal**
   ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#import-grafana-dashboards-using-json)):
   1. Open **Azure Monitor** > **Dashboards with Grafana**, then select **New** > **Import**.
   2. Under **Import dashboard from File**, upload `foundry-billing-audit.json`, then select the
      **Load** button below it.
   3. Under **Review Options**, set **Title** to `foundry-billing-audit`, replacing the suggested
      name, *Dashboard-* followed by the date. The title becomes the resource name, which the
      other dashboard's link uses.
   4. Choose the **Subscription** and **Resource Group** you built the files with. For **Region**,
      choose the audit workspace's region (`$plan.Location`), where the deploy script puts the
      dashboards. Then select **Import**. The dashboard opens.
   5. Repeat with `claude-ccu-billing-audit.json` and the title `claude-ccu-billing-audit`.

   **Or deploy them with Bicep,** for example from your pipeline:

   ```powershell
   az deployment group create --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/grafana-dashboard.bicep `
       --parameters '@grafana-dashboards/foundry-billing-audit.parameters.json'
   az deployment group create --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/grafana-dashboard.bicep `
       --parameters '@grafana-dashboards/claude-ccu-billing-audit.parameters.json'
   ```

   Bicep also sets the tags that the **Dashboards with Grafana** gallery shows, such as *Billing
   audit*. Imported dashboards don't get them.

4. **Check them.** Open each dashboard and select the link to the other one at the top: it opens
   that dashboard in a new browser tab. If it doesn't, check that both dashboards have the
   resource names and the resource group the files were built with.

**REJECTED: importing the repository's JSON as it is and setting the values in Grafana
afterwards,** because the values sit in a hidden constant, two variables and two links, which is
easy to get wrong by hand.

## Part 3: Copy billed usage from Cost Management

[Copy-FoundryBilledUsage.ps1](../billing-audit/Copy-FoundryBilledUsage.ps1) reads daily billed
cost and quantity for every Foundry resource in a subscription. It groups them by resource,
`deployment` tag, meter and unit, and writes them to `FoundryBilledUsage_CL`.

Cost Management has no regions. One query per subscription covers Foundry resources in every
region and resource group, so the copy takes subscriptions only. Use the `FoundrySubscriptions`
value from Part 1.

Run it once by hand to check it works. Then schedule it.

### First copy, from your computer

1. **Dry run.** This reads Cost Management and prints a summary, but writes nothing:

   ```powershell
   ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> -DryRun
   ```

   Example output, from our test subscription:

   ```text
   2026-10-25 21:06:25Z  Copying ActualCost for 2026-09-01 to 2026-10-24 (UTC), 1 subscription(s), as the Azure CLI identity.
   2026-10-25 21:06:32Z  Subscription <subscription-id>: 290 billed rows on 7 Foundry resource(s), 483.33 USD, run <guid>.
   2026-10-25 21:06:32Z  Dry run: wrote nothing. 344 rows would be sent.
   ```

   - **The window:** the first day of last month through yesterday. The open month can change
     until the invoice closes, so each run rereads it.
   - **Zero billed rows:** check the subscription ID, and that the Foundry resources had usage
     in the window.

2. **Real copy.** Use the values from Part 1:

   ```powershell
   ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> `
       -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>
   ```

   The last line is `Sent <n> rows to Custom-FoundryBilledUsage.`

3. **Check the rows.** Open the workbook, select **Data checks**, and look at
   **Copies of billed data from Cost Management**.
   - Your run is the top row, with the same **RunId**, **BilledRows** and **Cost**.
   - The first rows in a new table can take up to 15 minutes to appear. After that, a few
     minutes.

**Rows that aren't billed usage:** each run writes one row per day with the meter
`(copy coverage)`, so a day with no billed usage still counts as copied. The workbook leaves these
rows out of every total.

**Other ways to run it:**

```powershell
# One date range (UTC days, both included)
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> -From 2026-10-01 -To 2026-10-24 `
    -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>

# Several subscriptions in one run, separated by commas
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '<subscription-id-1>,<subscription-id-2>' `
    -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>

# Every enabled subscription you can see in the tenant. Subscriptions where you can't read cost
# are skipped with a warning, and the summary counts the ones with no Foundry usage.
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '*' -TenantId <tenant-id> `
    -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>

# Also save the rows to a file, for example to inspect them
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> -DryRun -OutFile billed.json
```

**Rules that keep the copies consistent:**

- **The newest copy of each day wins.** The workbook uses the latest run for each subscription
  and day, and ignores earlier runs.
- **Copy every resource.** Don't use `-FoundryResourceId` for the daily copy.
  - A copy limited to some resources becomes the newest copy of its days.
  - Every other resource then looks unbilled for those days, until the next full copy.
  - Use `-FoundryResourceId` only with `-DryRun` or `-OutFile`, to inspect data.
- **Keep one cost type.** Use the same `-CostType` every time.
  - `ActualCost` is the default and matches the invoice.
  - The workbook doesn't separate cost types, so the newest copy wins whichever type it is.

### Copy every day

**Schedule it for 06:00 UTC or later.** Cost Management usually has the previous day within 8 to
24 hours for Enterprise Agreement and Microsoft Customer Agreement subscriptions, and within 72
hours for pay-as-you-go
([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention)).
A late day is picked up by the next run.

**With Azure Automation (recommended).** The script runs as a runbook with the Automation
account's managed identity, so no credentials are stored, and it needs no modules. In the Azure
portal:

1. **Create the Automation account.** Select **Create a resource** > **Automation** > **Create**.
   - Any region works: the copy reads Cost Management, which has no regions, and writes to the
     rule's endpoint.
   - On the **Advanced** tab, keep the **System assigned** managed identity.
   - On the **Networking** tab, keep **Public access**. Private access doesn't support cloud
     jobs ([Learn](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal#networking)).
2. **Give the identity three roles.** They take up to 30 minutes to apply.
   - **Cost Management Reader** on each subscription you copy. In the Automation account, select
     **Identity** > **Azure role assignments** > **Add role assignment**. For many subscriptions,
     assign it once on a management group above them; its subscriptions inherit it
     ([Learn](https://learn.microsoft.com/azure/role-based-access-control/scope-overview#scope-levels)).
   - **Monitoring Metrics Publisher** on the data collection rule. The pane in step 2 doesn't
     offer a rule as the scope, so open the rule and select **Access control (IAM)** > **Add** >
     **Add role assignment** > **Monitoring Metrics Publisher**. Under **Members**, choose
     **Managed identity** > **Automation Account**, and select your account.
   - **Monitoring Reader** on each Foundry resource, for the token metrics and deployments that
     the Claude (CCU) tab compares. Rerunning the deploy script with
     `-CopyIdentityObjectId <the identity's object ID>` assigns it, and Monitoring Metrics
     Publisher, for every Foundry resource it audits.
3. **Create a PowerShell 7.6 runtime environment.**
   - If the account's **Overview** shows **Try Runtime Environment Experience**, select it.
   - Select **Process Automation** > **Runtime Environments** > **Create**. Name it
     `PowerShell-76` (a dot isn't allowed), with language **PowerShell** and runtime version
     **7.6**. Add no packages.
   - Use 7.6: support for PowerShell 7.4 ends on 2026-11-10
     ([Learn](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle)).
4. **Import the script.** Select **Process Automation** > **Runbooks** > **Create**. Under
   **Runbook**, select **Browse for file** and `Copy-FoundryBilledUsage.ps1`. Under
   **Runtime Environment**, select **PowerShell-76**. Then **Review + Create** > **Create**.
5. **Test it without writing anything.** In the editor, select **Test pane**. Enter
   **SubscriptionId**, set **DryRun** to `true`, and select **Start**.
   - The output must say *as the Automation managed identity*.
   - Leave **From** and **To** alone. The portal sends a date only if you change it, and the
     script's default window is the one you want.
6. **Publish and run it once.** Select **Publish** > **Yes**. On the runbook page, select
   **Start** and enter **SubscriptionId**, **DataCollectionRuleImmutableId** and
   **LogsIngestionEndpoint**. When the job completes, its **Output** ends with *Sent N rows*,
   and the workbook lists the run first under **Data checks** > **Copies of billed data**.
7. **Schedule it.** Select **Link to schedule** > **Add a schedule**: recurring every day,
   starting tomorrow at 06:00, time zone **Coordinated Universal Time**, no expiration. Under
   **Parameters and run settings**, enter the same three values.

**SubscriptionId** takes one ID, several separated by commas, or `*` for every subscription the
identity can see, so new subscriptions are picked up without changing the schedule. It's a plain
string on purpose: Azure Automation parses array parameters as JSON, so a plain ID typed into an
array parameter fails the job before the script starts, with no output.

**With any other scheduler.** Anything that runs PowerShell 7 with the Azure CLI signed in works.
The identity needs the roles from [Before you start](#2-check-the-permissions).

**What each run copies for the Claude (CCU) tab,** unless you pass `-SkipClaude` or
`-MetricsDays 0`:

- Claude's billed CCU per day, deployment, model and usage type, from every resource in the
  subscription, to `FoundryClaudeBilledUsage_CL`. The Query API groups by one tag at a time, so
  the script asks per deployment and checks that three independent totals agree per day,
  resource, meter and unit. If they don't, it writes no Claude rows for that subscription and the
  job fails, so a wrong copy never reaches the workbook. *Observed, not documented (2026-12-03):
  as a managed identity, one query shape returned twice the input tokens' CCU; this check catches
  it.*
- Azure Monitor's daily token totals per Foundry resource, deployment and model for the last
  `-MetricsDays` days (default 93, Azure Monitor's retention), to `FoundryTokenMetrics_CL`.
- Each deployment's model, version and type (SKU), to `FoundryDeployments_CL`, so a deleted
  deployment keeps its type.

All three keep `historyRetentionInDays` (default 400), so a closed quarter stays auditable after
Azure Monitor has dropped the metrics. The token metrics go back 92 whole days on every run, but
the bill follows `-From` and `-To` (by default from the first day of last month): for a first
copy that should cover a whole quarter, run it once with an earlier `-From`, and check coverage in
the Claude (CCU) tab's status tiles.

**When the script changes,** open the runbook, select **Edit** > **Edit in portal**, paste the
new script, test it with **DryRun**, and publish it. The schedule and its values stay.

## Part 4: Send your gateway's records

This part is optional. It's what lets you check each request, not just the daily totals.

**Without gateway records:**

- The workbook still audits Foundry's logs against the bill.
- On the **Requests** tab, every call shows as *Not in gateway*.

### 1. Give the gateway's identity the upload role

Use one of these two ways:

- **The deploy script:** run it again with `-UploaderObjectId <gateway-object-id>`.
- **The portal:**
  1. Open the data collection rule and select **Access control (IAM)** > **Add** >
     **Add role assignment**.
  2. Choose **Monitoring Metrics Publisher**, then **Next**.
  3. Select the gateway's identity, then **Review + assign**.

Allow up to 30 minutes before the first upload. Until then, uploads return HTTP 403
([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr)).

### 2. Record these fields for every call

Read the token counts from the response the gateway receives. Where each one is, per API, is in
[Where the tokens are](request-level-metering.md#where-the-tokens-are-per-api).

| Field | Type | Needed for | Where it comes from |
|---|---|---|---|
| `timestamp_utc` | datetime, ISO 8601 UTC | Every check | When the gateway received the response |
| `apim_request_id` | string | Matching the call to Foundry's logs | The `apim-request-id` response header |
| `foundry_resource_id` | string | Filtering by Foundry resource | The full resource ID of the Foundry resource called |
| `deployment` | string | The per-deployment view | The deployment name in the request |
| `input_tokens` | long | Token comparison | Input tokens, including cached and cache-write tokens |
| `cached_tokens` | long | Token comparison | Cached input tokens |
| `cache_write_tokens` | long | Token comparison | Cache-write input tokens, or 0 |
| `output_tokens` | long | Token comparison | Output tokens |
| `end_user` | string | Per-user cost | Your gateway's own authentication. Send a pseudonymous ID, not an email address. |
| `app` | string | Per-app cost | The calling application or team |
| `api` | string | Reference | For example `chat.completions` or `responses` |
| `stream` | boolean | Reference | Whether the response was streamed |
| `status` | int | Reference | The HTTP status from Foundry |
| `latency_ms` | long | Reference | Measured by the gateway |
| `served_model` | string | Reference | `model` in the response body |
| `service_tier` | string | Reference | `service_tier` in the response body |
| `reasoning_tokens` | long | Reference | Reasoning tokens, if the response reports them |
| `gateway` | string | Reference | The gateway instance that handled the call |

### 3. Send the records

Send a JSON array of records, as a POST, to this URL:

```text
<logs-ingestion-endpoint>/dataCollectionRules/<dcr-immutable-id>/streams/Custom-FoundryGatewayRequests?api-version=2023-01-01
```

- **Token:** a Microsoft Entra token for `https://monitor.azure.com`.
- **Success:** the API returns HTTP 204.
- **Batches:** send every few seconds, or every few hundred records, not one call per request.
- **Limits:** up to 1 MB per call, and 12,000 calls a minute per data collection rule
  ([Learn](https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits#logs-ingestion-api)).
  On HTTP 429, wait for the time in the `Retry-After` header.

This PowerShell example sends one record. It's the same call the demo script makes:

```powershell
$uri = '<logs-ingestion-endpoint>/dataCollectionRules/<dcr-immutable-id>/streams/Custom-FoundryGatewayRequests?api-version=2023-01-01'
$token = az account get-access-token --resource https://monitor.azure.com/ --query accessToken --output tsv
$records = @(
    [ordered]@{
        timestamp_utc = [DateTime]::UtcNow.ToString('o'); apim_request_id = '<apim-request-id>'
        foundry_resource_id = '<foundry-resource-id>'; deployment = 'gpt-4.1-mini'
        end_user = 'user-001'; app = 'claims-assistant'; api = 'chat.completions'; stream = $false
        status = 200; latency_ms = 812; served_model = 'gpt-4.1-mini-2025-04-14'; service_tier = 'default'
        input_tokens = 2640; cached_tokens = 0; cache_write_tokens = 0; output_tokens = 26; reasoning_tokens = 0
        gateway = 'gateway-01'
    }
)
$body = ConvertTo-Json -InputObject $records -Depth 5 -Compress
Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Bearer $token" } `
    -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body))
```

- **Use real values.** Take them from a real call. A made-up `apim_request_id` shows as
  *Not in Foundry logs*.
- **In your gateway's own code**, use the Azure Monitor Ingestion client library for your
  language ([samples](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-code)).
- **To see it end to end without writing code**, run the demo script
  ([Part 5](#run-the-live-demo)). It plays the gateway.

### 4. Check the records

1. Run this query in the audit workspace:

   ```kusto
   FoundryGatewayRequests_CL
   | where TimeGenerated > ago(1d)
   | summarize Records = count(), LastRecord = max(TimeGenerated) by gateway, app
   ```

2. In the workbook, select **Requests**. Your calls show as *Tokens match*, or as
   *Waiting for logs* during their first 15 minutes.

## Part 5: Use the workbook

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

The screenshots in this part are masked real captures from a non-production tenant, with the audit
window set to the last 30 days, and billing, token and request figures and identifiers blurred.
Their dates, statuses, model and deployment names are real, and so are the counts left readable.

### Open it and set the parameters

1. In the Azure portal, open **Monitor** > **Workbooks** > **Foundry billing audit**. Or use the
   link the deploy script printed.
2. Check the parameters at the top:

   | Parameter | What to choose | Default |
   |---|---|---|
   | **Subscriptions** | The subscriptions with the Foundry resources and the workspaces | Every subscription the deploy script found |
   | **Audit workspace** | The workspace with `FoundryBilledUsage_CL` and `FoundryGatewayRequests_CL` | The deployed one |
   | **Foundry logs workspaces** | Every workspace that receives Foundry's diagnostic logs, for example one per region. A request logged in several is counted once. | Found by the deploy script |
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
| *No billed data copied for this subscription. Run Copy-FoundryBilledUsage.ps1.* | No copy has run for the subscription | Run the copy ([Part 3](#part-3-copy-billed-usage-from-cost-management)) |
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
   *n of n*; *Completeness* says whether every row could be compared.
2. **Enter your contracted discount** in **Contracted discount**, as `model=percent` pairs, for
   example `claude-opus-5-5=20, claude-sonnet-5=15`, or `*=20` for every model not listed. Leave
   `none` to compare with list price.
3. **Read the headline:** effective discount, contracted discount, the difference in percentage
   points and the verdict. It's assessed only when at least 95% of billed CCU is compared.
4. **Select a row** of the main table to see it by UTC day, and use **Largest gaps against the
   contract** to find the days to raise with support.
5. **Keep the rates current.** Anthropic's list rates are in the **Claude list rates** parameter,
   read from [Claude pricing](https://platform.claude.com/docs/en/about-claude/pricing). Add a model
   there when you deploy a new one; until then its rows read *No rate*, never zero. The tab shows
   the rates read-only, in the collapsed group **Anthropic's list rates used**; the parameter itself
   is hidden while you read the workbook. To change it, select **Edit**, then save the workbook,
   which needs write access to it. A rerun of the deploy script replaces the workbook with the
   template in this repository ([Part 1](#option-a-the-deploy-script-recommended)).

### The same audit in Azure Monitor dashboards with Grafana

With `-GrafanaDashboard`, the deploy script also adds two dashboards to Azure Monitor dashboards
with Grafana. **Foundry billing audit: Azure OpenAI and other models** covers every tab above except
Claude (CCU), and **Claude (CCU) billing audit** covers Claude. No Azure Managed Grafana instance is
involved: the panels run their Log Analytics queries as the person viewing them. The request-level
dashboard's queries are the workbook's, with its parameters as dashboard variables; two small panels,
**Foundry resources in scope** and **Request window (UTC)**, have queries of their own.
[Read it in the workbook or in Grafana](billing-audit.md#read-it-in-the-workbook-or-in-grafana) maps
every tab and parameter to the dashboards, and lists where the two surfaces differ.

**Open it.** In the Azure portal, open **Azure Monitor** > **Dashboards with Grafana** >
**foundry-billing-audit** > **Open Dashboard with Grafana**, or use the link the deploy script
printed. The gallery tags it *Azure OpenAI*, *Tokens* and *Billing audit*.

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
  ([troubleshooting](#troubleshooting)).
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
[roles](#2-check-the-permissions).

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

## Part 6: Audit a closed month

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

## Script reference

### Deploy-FoundryBillingAudit.ps1

Finds the Foundry resources and their logs workspaces, then deploys the workspace (or the tables
in an existing one), the data collection rule, the upload role and the workbook, and, with
`-GrafanaDashboard`, the two dashboards with Grafana. Supports `-WhatIf`.

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | Yes | | Subscription for the audit resources: the rule, the workbook and a new workspace |
| `-ResourceGroup` | Yes | | Resource group for the audit resources. Created in `-Location` if it doesn't exist. |
| `-Location` | For a new resource group with a new workspace | The existing workspace's region, else the resource group's | Region for the audit resources. With an existing workspace it must be that workspace's region. Spaces and capitals are ignored (`Sweden Central` = `swedencentral`). |
| `-WorkspaceName` | | `law-foundry-billing-audit` | Workspace to create, or to use with `-UseExistingWorkspace`, in `-ResourceGroup` |
| `-UseExistingWorkspace` | | Off | Add the tables to the existing `-WorkspaceName` in the group, without changing its settings |
| `-WorkspaceResourceId` | | None | Add the tables to this existing workspace, in any resource group or subscription of the tenant |
| `-FoundrySubscriptionId` | | `-SubscriptionId` | Subscriptions to search for Foundry resources, separated by commas, or `*` for every enabled subscription you can read in the tenant. With `*`, subscriptions you can't list are skipped with a warning. |
| `-FoundryResourceGroup` | | Every resource group | Only Foundry resources in these resource groups |
| `-FoundryLocation` | | Every region | Only Foundry resources in these regions |
| `-FoundryResourceId` | | None | Exactly these Foundry resources, in any subscription of the tenant. Replaces the search. |
| `-LogsWorkspaceResourceId` | | Found from the diagnostic settings | Workspaces that receive Foundry's logs |
| `-DataCollectionRuleName` | | `dcr-foundry-billing-audit` | Name of the rule. Use another name for a second audit in the same resource group. |
| `-WorkbookDisplayName` | | `Foundry billing audit` | Name of the workbook. It also sets the workbook's resource name. |
| `-UploaderObjectId` | | None | More identities to get Monitoring Metrics Publisher on the rule, such as your gateway and the Automation identity. Your signed-in identity always gets it. |
| `-Tags` | | `@{ purpose = 'foundry-billing-audit' }` | Tags for a new resource group and new resources |
| `-SkipWorkbook` | | Off | Deploy the tables and the rule only |
| `-CopyIdentityObjectId` | | None | The daily copy's identity, for example the Automation account's managed identity. It gets Monitoring Metrics Publisher on the rule and Monitoring Reader on each Foundry resource. Needs Owner or User Access Administrator on the resources. |
| `-GrafanaDashboard` | | Off | Also deploy two dashboards to Azure Monitor dashboards with Grafana, each with [grafana-dashboard.bicep](../billing-audit/grafana-dashboard.bicep): the audit of Azure OpenAI and other models billed in tokens, and the Claude (CCU) audit. Each links to the other and to the workbook. Registers the `Microsoft.Dashboard` resource provider if needed. With `-WhatIf`, it prints the subscriptions and the filter that the first dashboard's **Foundry resources** list would use. |
| `-GrafanaAuditDashboardName` | | `foundry-billing-audit` | Name of the dashboard resource for Azure OpenAI and other models |
| `-GrafanaDashboardName` | | `claude-ccu-billing-audit` | Name of the Claude (CCU) dashboard resource. The script stops if both names are the same. |
| `-WhatIf` | | Off | Find everything and run `az deployment group what-if` (when the resource group exists), but change nothing |

### Copy-FoundryBilledUsage.ps1

Copies billed cost and quantity from Cost Management into `FoundryBilledUsage_CL`. It runs
locally with the Azure CLI identity, or in Azure Automation with the managed identity. It finds
the identity by itself.

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | Yes | | One subscription ID, several separated by commas, or `*` for every enabled subscription the identity can see |
| `-TenantId` | | The Azure CLI's current tenant | Local runs with `*`: the tenant to list subscriptions from. Not used in Azure Automation. |
| `-DataCollectionRuleImmutableId` | Unless `-DryRun` | | The rule's immutable ID, `dcr-...` |
| `-LogsIngestionEndpoint` | Unless `-DryRun` | | The rule's logs ingestion endpoint |
| `-From` | | The first day of last month (UTC) | First UTC day to copy |
| `-To` | | Yesterday (UTC) | Last UTC day to copy, included |
| `-FoundryResourceId` | | Every Foundry resource | Resource IDs separated by commas. Only for inspection; see [the rules](#first-copy-from-your-computer). |
| `-CostType` | | `ActualCost` | `ActualCost` or `AmortizedCost`. `AmortizedCost` spreads reservations over their term. |
| `-MetricsDays` | | 93 | UTC days of token metrics to copy, ending yesterday, from 0 to 93. Azure Monitor keeps 93 days counted from now, so 93 copies the 92 whole days it still has. 0 skips the Claude (CCU) copy. |
| `-SkipClaude` | | Off | Skip Claude's billed CCU, the token metrics and the deployments |
| `-DryRun` | | Off | Read and summarize, write nothing |
| `-OutFile` | | None | Also save the rows to this JSON file |

**How it behaves:**

- **Retries:** if Cost Management returns HTTP 429 or a 5xx error, it waits as long as the
  response asks and tries again, up to 8 attempts in all.
- **Batches:** it sends rows in batches of 500.
- **Run IDs:** each subscription in a run gets its own `RunId`.
- **With `*`:** subscriptions where the identity can't read cost (HTTP 401 or 403) are skipped and
  listed in a warning. With an explicit list, the same error stops the run.

### Export-FoundryTokenMetrics.ps1

Exports daily token metrics from Azure Monitor to a CSV file before the 93-day retention drops
them. It's read-only and separate from the audit: it needs no workspace or data collection rule.
It runs locally with PowerShell 7.5 or later and the Azure CLI identity, and Reader or Monitoring
Reader on the Foundry resources is enough. Why it exists: [Export the token metrics before they expire](../README.md#export-the-token-metrics-before-they-expire).

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | This or `-FoundryResourceId` | | Every Foundry resource (kinds `AIServices` and `OpenAI`) in these subscriptions, separated by commas |
| `-FoundryResourceId` | This or `-SubscriptionId` | | These Foundry resources, separated by commas. Can be combined with `-SubscriptionId`. |
| `-Days` | | `93` | Whole UTC days to export, ending yesterday, from 1 to 93 |
| `-OutFile` | | `foundry-token-metrics-<first day>-<last day>.csv` | The CSV file to write |

The CSV has one row per UTC day, resource, deployment, model and metric:

| Column | Content |
|---|---|
| `Day` | The UTC day, `yyyy-MM-dd` |
| `ResourceId`, `Resource` | The Foundry resource's ID and name |
| `Deployment`, `Model` | The `ModelDeploymentName` and `ModelName` dimensions |
| `DeploymentType` | The deployment's SKU from Azure Resource Manager, for example `GlobalStandard` or `DataZoneStandard`. Empty if the deployment no longer exists. |
| `Metric`, `MetricName` | The metric's REST API name and its name in the portal |
| `Tokens` | The day's total |

**How it behaves:**

- **Requests:** one per resource and 30 days, for all five metrics, split by deployment and model
  with `top=500`. It warns if a metric returns 500 series, the most one request returns.
- **Empty days:** a day with no tokens for a metric has no row. Azure Monitor returned those days
  as zeros in our tests.
- **The oldest day:** it starts at the oldest whole UTC day Azure Monitor still has, so 93 days
  gives 92.
- **Retries:** on HTTP 429 or a 5xx error it waits as long as `Retry-After` asks, up to 8
  attempts in all.
- **Failures:** a resource it can't read is skipped with a warning, and the script ends with exit
  code 1.

### Invoke-BillingAuditDemo.ps1

A six-step live demo:

1. Shows the setup.
2. Copies billed usage.
3. Calls a deployment as the gateway and sends the gateway records.
4. Waits for the logs.
5. Reconciles each request.
6. Shows the audit.

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | Yes | | Subscription of the audit deployment |
| `-ResourceGroup` | Yes | | Resource group of the audit deployment |
| `-FoundryResourceName` | This or `-FoundryResourceId` | | Foundry resource to call, in any region |
| `-FoundrySubscriptionId` | | `-SubscriptionId` | Subscription of `-FoundryResourceName`, when it's not the audit subscription |
| `-FoundryResourceGroup` | | Every resource group | Resource group of `-FoundryResourceName`, when two resources share the name |
| `-FoundryResourceId` | This or `-FoundryResourceName` | | Full resource ID of the Foundry resource to call |
| `-Deployment` | | `gpt-4.1-mini` | Chat deployment to call. Pick one that supports prompt caching. |
| `-DataCollectionRuleName` | | `dcr-foundry-billing-audit` | The audit's rule, if you renamed it |
| `-WorkbookDisplayName` | | `Foundry billing audit` | The audit's workbook, if you renamed it |
| `-Calls` | | 12 | Number of calls, 1 to 200 |
| `-AuditDays` | | 7 | UTC days shown in step 6, ending the day before yesterday |
| `-WaitMinutes` | | 15 | How long step 4 waits for the logs |
| `-RecordsFile` | | `foundry-billing-audit-demo.jsonl` in the temp folder | Where the gateway records are saved |
| `-SkipCalls` | | Off | Reuse the records in `-RecordsFile` instead of calling the model |
| `-SkipCopy` | | Off | Skip the copy in step 2 |
| `-NoPause` | | Off | Don't wait for Enter between steps |

**Cost and identity:**

- **Cost:** each call sends a fixed prompt of about 2,600 tokens, so later calls hit the prompt
  cache. Twelve calls to gpt-4.1-mini cost under one cent at list price.
- **Identity:** the signed-in identity needs:
  - Foundry User, or Cognitive Services OpenAI User, and Reader on the Foundry resource
  - Log Analytics Reader on the audit workspace and every Foundry logs workspace
  - Cost Management Reader on each subscription that step 2 copies: the called resource's and
    those of the workbook's Foundry resources
  - Monitoring Metrics Publisher on the rule
- **Logs workspaces:** the demo uses the workbook's **Foundry logs workspaces**, plus any
  workspace the called resource's diagnostic setting sends its usage log to.

### Build-GrafanaDashboard.ps1

Writes the two dashboards with Grafana with your values filled in, for
[adding them by hand](#add-the-two-dashboards-with-grafana): `<name>.json` to import in the Azure
portal, and `<name>.parameters.json` to deploy with [grafana-dashboard.bicep](#grafana-dashboardbicep).
It fills in the placeholders the same way as `Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard`:
with the values that script's `-WhatIf` returns, and the same `-Tags`, its files are identical to
what the deploy script deploys. It reads nothing from Azure and changes nothing there. It trims spaces and line breaks
around each value, and stops on a value that isn't a resource ID of the right type, on quotes,
backslashes or control characters, on a placeholder it doesn't know, and on output that isn't valid
JSON.

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | Yes | | Subscription the two dashboards go in |
| `-ResourceGroup` | Yes | | Resource group the two dashboards go in |
| `-TenantId` | Yes | | Directory (tenant) ID, for the links between the dashboards |
| `-WorkspaceResourceId` | Yes | | Resource ID of the audit workspace: `AuditWorkspace` from the deploy script's `-WhatIf` |
| `-LogsWorkspaceResourceId` | | The audit workspace, with a warning | Resource IDs of the workspaces that receive Foundry's logs, separated by commas: `LogsWorkspaceResourceId` from the deploy script's `-WhatIf` |
| `-FoundrySubscriptionId` | | `-SubscriptionId` | Subscriptions in which the request-level dashboard lists Foundry resources from Azure Resource Graph: `FoundrySubscriptions` from the deploy script's `-WhatIf`. List them: `*` works only in the deploy script. |
| `-FoundryResourceGroup` | | Every resource group | Only Foundry resources in these resource groups |
| `-FoundryLocation` | | Every region | Only Foundry resources in these regions |
| `-FoundryResourceId` | | None | Exactly these Foundry resources. Their subscriptions replace `-FoundrySubscriptionId`. Only if you deployed with `-FoundryResourceId`: then pass `FoundryResources` from the deploy script's `-WhatIf`. |
| `-WorkbookResourceId` | | None | Resource ID of the workbook, for each dashboard's link to it. Without it, that link is empty. |
| `-GrafanaAuditDashboardName` | | `foundry-billing-audit` | Resource name of the request-level dashboard |
| `-GrafanaDashboardName` | | `claude-ccu-billing-audit` | Resource name of the Claude (CCU) dashboard. The script stops if both names are the same. |
| `-Location` | | None, so the resource group's region | Region in the parameters files. The deploy script uses the audit workspace's region: `Location` from its `-WhatIf`. |
| `-Tags` | | `@{ purpose = 'foundry-billing-audit' }` | Azure tags in the parameters files. Pass the deploy script's `-Tags` to match it. |
| `-OutputFolder` | | `grafana-dashboards` | Folder for the four files, created if it doesn't exist |

**Output:** one object per dashboard, with `Dashboard`, `Title`, `File` and `ParametersFile`.

If your pipeline fills in the placeholders itself, this is what each one becomes:

| Placeholder | Becomes | From |
|---|---|---|
| `__AUDIT_WORKSPACE_ID__` | The audit workspace's resource ID | `-WorkspaceResourceId` |
| `__WORKBOOK_URL__` | `https://portal.azure.com/#resource<workbook-id>/workbook`, or empty | `-WorkbookResourceId` |
| `__CLAUDE_DASHBOARD_URL__` and `__AUDIT_DASHBOARD_URL__` | The other dashboard's page: `https://portal.azure.com/#@<tenant-id>/resource/subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.Dashboard/dashboards/<name>/monitorDashboard` | `-TenantId`, `-SubscriptionId`, `-ResourceGroup` and the other dashboard's name |
| `"__FOUNDRY_SUBSCRIPTIONS__"`, quotes included | `"<subscription-id>","<subscription-id>"`, in lowercase | `-FoundrySubscriptionId`, or the subscriptions of `-FoundryResourceId` |
| `__FOUNDRY_FILTER__` | Empty, or Resource Graph conditions that start with a space: ` and resourceGroup in~ ('<rg>')`, ` and location in~ ('<region>')`, or ` and id in~ ('<foundry-resource-id>', ...)` | `-FoundryResourceGroup`, `-FoundryLocation`, `-FoundryResourceId` |
| `__LOGS_WORKSPACES__` | `<workspace-name> : workspace('<workspace-id>').AzureDiagnostics` for each logs workspace, separated by commas | `-LogsWorkspaceResourceId` |

### main.bicep

| Parameter | Default | Description |
|---|---|---|
| `location` | The resource group's region | Region for the rule, the workbook and a new workspace. It must be the audit workspace's region. |
| `workspaceName` | `law-foundry-billing-audit` | Workspace for the tables |
| `createWorkspace` | `true` | `false` to use an existing workspace in the resource group |
| `existingWorkspaceResourceId` | Empty | An existing workspace in any resource group or subscription. Overrides `workspaceName` and `createWorkspace`. The tables go there through [audit-tables.bicep](../billing-audit/audit-tables.bicep). |
| `tableRetentionInDays` | 90 | Retention of `FoundryBilledUsage_CL` and `FoundryGatewayRequests_CL` |
| `historyRetentionInDays` | 400 | Retention of `FoundryTokenMetrics_CL`, `FoundryDeployments_CL` and `FoundryClaudeBilledUsage_CL`, which keep token metrics past Azure Monitor's 93 days |
| `dataCollectionRuleName` | `dcr-foundry-billing-audit` | Name of the data collection rule |
| `uploaders` | `[]` | Identities that get Monitoring Metrics Publisher on the rule: `{ objectId, principalType }`, where `principalType` is `User`, `ServicePrincipal` or `Group` |
| `workbookDisplayName` | `Foundry billing audit` | Workbook name. It also sets the workbook's resource name, so a redeploy updates the same workbook. |
| `workbookSerializedData` | Empty | The workbook template as a string. If empty, no workbook is deployed. |
| `tags` | `{}` | Tags for new resources |

**Outputs:**

- `workspaceResourceId`
- `workspaceLocation`
- `dataCollectionRuleId`
- `dataCollectionRuleImmutableId`
- `logsIngestionEndpoint`
- `workbookResourceId`

**A new workspace** is created on the pay-as-you-go tier with 30 days' retention. The audit
tables keep their own retention, `tableRetentionInDays` and `historyRetentionInDays`.

### grafana-dashboard.bicep

Deploys one dashboard to Azure Monitor dashboards with Grafana: a `Microsoft.Dashboard/dashboards`
resource with its `dashboardDefinitions/default` child (API version 2026-09-01).
`Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` runs it twice after `main.bicep`, once for each
dashboard, and fills in each dashboard's placeholders first: a Bicep `replace()` can't, because ARM
limits a string in a template expression to 131,072 characters. To run it yourself, build its
parameters files with [Build-GrafanaDashboard.ps1](#build-grafanadashboardps1), which fills them in
the same way.

| Dashboard JSON | Resource name | `dashboardTags` the scripts pass | Placeholders the scripts fill in |
|---|---|---|---|
| [grafana/foundry-billing-audit-dashboard.json](../billing-audit/grafana/foundry-billing-audit-dashboard.json) | `foundry-billing-audit`, or `-GrafanaAuditDashboardName` | `Azure OpenAI,Tokens,Billing audit` | `__AUDIT_WORKSPACE_ID__`, `__WORKBOOK_URL__`, `__CLAUDE_DASHBOARD_URL__`, `__FOUNDRY_SUBSCRIPTIONS__` and `__FOUNDRY_FILTER__` (where the Foundry resources list searches), and `__LOGS_WORKSPACES__` |
| [grafana/claude-ccu-dashboard.json](../billing-audit/grafana/claude-ccu-dashboard.json) | `claude-ccu-billing-audit`, or `-GrafanaDashboardName` | `Claude,CCU,Billing audit` | `__AUDIT_WORKSPACE_ID__`, `__WORKBOOK_URL__` and `__AUDIT_DASHBOARD_URL__` |

Each dashboard's link to the other one points at that dashboard's page in the Azure portal, in the
same resource group, so deploy them together. The repository's CI checks that both JSON files load
and keep their placeholders, runs Build-GrafanaDashboard.ps1 and fails if it leaves any placeholder,
and fails when a request-level query differs from the workbook's.

| Parameter | Default | Description |
|---|---|---|
| `location` | The resource group's region | Region of the dashboard. The script passes the audit workspace's region. |
| `name` | `claude-ccu-billing-audit` | Name of the dashboard resource. The script passes each dashboard's name. |
| `serializedData` | Required | The dashboard JSON, placeholders filled in |
| `dashboardTags` | `Claude,CCU,Billing audit` | Tags shown in **Dashboards with Grafana**, set as the Azure tag `GrafanaDashboardTags`. The script passes each dashboard's tags, as in the table above. |
| `tags` | `{}` | Other tags for the dashboard |

**Output:** `dashboardResourceId`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| The deploy script warns that no diagnostic setting sends `AzureOpenAIRequestUsage` for some resources | Turn on their diagnostic setting ([Before you start](#3-make-sure-foundrys-logs-are-flowing)) and run the script again, or choose with `-LogsWorkspaceResourceId`. |
| *No Foundry resources found.* | Check `-FoundrySubscriptionId`, `-FoundryResourceGroup` and `-FoundryLocation`. You need Reader on the resources. |
| *Resource group ... doesn't exist. Set -Location ...* | Add `-Location <region>`. No region is assumed. |
| *The workspace ... is in <region>, and the data collection rule must be in the same region.* | Leave `-Location` out, or set it to the workspace's region. |
| *RequestDisallowedByAzure ... The selected region is currently not accepting new customers* | The region doesn't accept new resources of that type for your subscription. Choose another region in the same geography. |
| The deploy script warns *Skipped subscription ...* | With `-FoundrySubscriptionId '*'`, you can see the subscription but can't list its resources. Ask for Reader, or ignore it. |
| The workbook shows 0 or nothing everywhere | If **Audit summary** says *No logged or billed tokens in this window*, the audit window holds no usage for the selected resources: choose a longer or earlier one. Otherwise open **Data checks** and follow the **Check** column, and check **Foundry logs workspaces**. |
| **Audit summary** shows *Billed, not logged* for every deployment of a Foundry resource | Foundry's logs aren't reaching the selected **Foundry logs workspaces**. **Data checks** > **Sources per Foundry resource** shows which resources: turn on their diagnostic setting, or select the workspaces it sends to ([what needs it](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)). The Claude (CCU) tab doesn't use these logs. |
| A parameter list is empty | You need Reader on the resources it lists, and the subscription selected in **Subscriptions**. |
| *This query could not run because some parameters are not set* | Set the parameter the message names, usually **Foundry logs workspaces**. |
| The copy fails with HTTP 403 from Cost Management | The identity needs Cost Management Reader on the subscription. Wait up to 30 minutes after assigning it. With `-SubscriptionId '*'`, such subscriptions are skipped with a warning instead. |
| The copy fails with *Logs Ingestion API returned 403* | The identity needs Monitoring Metrics Publisher on the data collection rule. Wait up to 30 minutes after assigning it. |
| The copy logs *Cost Management returned HTTP 429* | Throttling. The script waits and retries. No action needed. |
| *Run this script with PowerShell 7 or later.* | Run it with `pwsh`, not Windows PowerShell. |
| *Run this script with PowerShell 7.5 or later.* (Export-FoundryTokenMetrics.ps1) | Update PowerShell. The export needs 7.5 to read Azure Monitor's timestamps as UTC text. |
| *Could not get a token ... Run 'az login' for the subscription's tenant.* | Run `az login --tenant <tenant-id>`. With `-SubscriptionId '*'`, also pass `-TenantId <tenant-id>`. |
| Gateway uploads return HTTP 413 | The call is over 1 MB. Send smaller batches. |
| Every request shows *Not in gateway* | No gateway records yet, or `foundry_resource_id` doesn't match the selected Foundry resources. |
| *Tokens differ* on cached calls only | Set **Round cached tokens** to **Yes**. |
| Today's calls aren't in **Audit summary** | Expected. Billing arrives the next day, and the audit leaves out today and yesterday. Use the **Requests** tab. |
| A whole resource looks unbilled for some days | A copy limited by `-FoundryResourceId` became the newest copy of those days. Run a full copy for those days. |
| An Automation job fails in under a second with *An unhandled exception occurred.* and no output | The parameters can't be bound, for example an older copy of the script with array parameters. Import the current script, and check the parameter names on the job's **Input** tab. |
| **Start** or **Link to schedule** is greyed out after you publish | Reopen the runbook from the **Runbooks** list. |
| The copy fails with *Claude billing not copied for: ... Cost Management's totals didn't add up* | The per-deployment split of Claude's bill didn't match Cost Management's totals, so nothing was written for that subscription and the previous copy stays the latest. Run it again later; if it persists, run it locally with `-DryRun`, read the warnings, and report it. |
| The copy fails with *Token metrics not copied for: ...* | The copy identity needs Monitoring Reader on those Foundry resources: rerun the deploy script with `-CopyIdentityObjectId`. |
| The Claude (CCU) tab reads *No rate* for a model | Add the model to the **Claude list rates** parameter (and the dashboard's `rates` variable). |
| The Claude (CCU) tab reads *No deployment type* | The deployment was deleted before the first copy recorded its type. Enter `deployment=GlobalStandard` or `deployment=DataZoneStandard` in **Deployment types**. |
| The Claude (CCU) tab shows no token metrics | Check *Token metrics copied* in its status tiles, and that the copy ran after the Monitoring Reader roles applied (up to 30 minutes). |
| The dashboard with Grafana says *Failed to load dashboard* | The dashboard JSON is malformed, for example after a hand edit. Redeploy it from the repository with `-GrafanaDashboard`, or build and import it again ([Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana)); the repository's CI checks its structure. |
| An imported dashboard's link to the other dashboard doesn't open it | Each link uses the other dashboard's resource name and resource group. Import with **Title** set to the name the files were built with, or build them again with the right `-ResourceGroup`, `-GrafanaAuditDashboardName` and `-GrafanaDashboardName`, then import again. |
| Build-GrafanaDashboard.ps1 stops with *... takes full resource IDs* | Pass the resource ID, not the name. [Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana) shows how to find each value. |
| Dashboard panels show an access error or no data for one viewer | Its panels run as the viewer. For **Claude (CCU) billing audit**, give them [Log Analytics Reader](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or Monitoring Reader, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) on the audit workspace. For **Foundry billing audit: Azure OpenAI and other models**, also on every Foundry logs workspace ([roles](#2-check-the-permissions)). |
| **Foundry resources in scope** says *No Foundry resources listed in this scope* (request-level dashboard) | The dashboard's **Foundry resources** list is empty. Causes: an empty selection, or the deployment's `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` filter leaves nothing; no read access to the Foundry resources (Azure Resource Graph lists only what the viewer can read, so workspace access alone shows none); or Resource Graph throttling the viewer (HTTP 429). The cost audit's panels then have nothing to assess, while **Copies of billed data from Cost Management** and the apim-request-id lookup keep their own scope. Fix: select **All** in **Foundry resources**; give Reader, or other read access, on the Foundry resources or a scope above them; deploy again if the filter or subscriptions are wrong; if Resource Graph is busy, reload in a minute ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#throttling)). The workbook can't reach this state: its **Foundry resources** parameter is required, so it asks for a value instead. |
| The request-level dashboard's **Foundry resources** list misses some resources | Azure Resource Graph lists only the resources the viewer can read: give Reader, or other read access, on the missing Foundry resources or a scope above them. If the viewer can read them, the deployment's subscriptions or its `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` filter leave them out: deploy again with the right scope. |
| The dashboard's **Requests** row shows no requests | Read **Request window (UTC)**. A date that isn't valid, or a **Requests from (UTC)** that isn't before **Requests to (UTC)**, shows no requests and says why there: fix it, or clear both. Otherwise widen **Requests in**; the time range at the top doesn't apply to this row. |
| A redeployed dashboard still shows the old version | The Azure portal keeps the Grafana frame that's already open. Reload the portal page. |

## Remove everything

1. **If you used Azure Automation:**
   1. Under **Shared Resources** > **Schedules**, set the schedule's **Enabled** to **No**, then
      delete it. The portal deletes only disabled schedules.
   2. Delete the runbook.
   3. Remove the identity's role assignments: on the subscriptions or management group, on the
      rule, and Monitoring Reader on the Foundry resources. Do this before you delete the account: role assignments outlive a deleted
      identity and show as *Identity not found*
      ([Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations#maintenance)).
   4. Delete the Automation account, if you created it only for this.
2. **Remove the gateway's upload.** Stop it, and remove its role assignment on the rule.
3. **Delete the audit resources.** Delete the resource group if you created it only for the audit.
   Otherwise delete the workbook, both dashboards with Grafana (`foundry-billing-audit` and
   `claude-ccu-billing-audit`, or the names you gave them), if you deployed them, the data
   collection rule, the role assignments on the rule, and the workspace, or only the `_CL` tables
   if you used an existing workspace.

## Sources

- [Billing audit design](billing-audit.md) and [request-level metering guide](request-level-metering.md) in this repository
- [Logs Ingestion API overview](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview) and [service limits](https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits#logs-ingestion-api): 1 MB per call, 12,000 calls a minute per rule; the rule's region "must match the region of the Log Analytics workspace" (*Live*, page updated 2026-10-15)
- [Query across resources](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#considerations): up to 100 workspaces in one query, slower with many (*Live*, 2026-09-21)
- [Workbook dropdown parameters, multiple selection](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-dropdowns#multiple-selection): **Delimiter** and **Quote with** settings, which the logs-workspace parameter uses to build one union (*Live*, 2026-04-02)
- [Azure RBAC scope](https://learn.microsoft.com/azure/role-based-access-control/scope-overview#scope-levels): roles on a management group are inherited by its subscriptions (*Live*)
- [Create an Automation account in the portal](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal#networking): private access doesn't support cloud jobs (*Live*)
- [Manage runtime environments](https://learn.microsoft.com/azure/automation/manage-runtime-environment): Try Runtime Environment Experience, create a runtime environment, link a runbook (*Live*, updated 2026-06-29)
- [What's new in Azure Automation](https://learn.microsoft.com/azure/automation/whats-new): PowerShell 7.6 generally available, July 2026; [PowerShell support lifecycle](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle): 7.4 support ends 2026-11-10 (*Live*)
- [Runbook input parameters](https://learn.microsoft.com/azure/automation/runbook-input-parameters) and [Manage schedules](https://learn.microsoft.com/azure/automation/shared-resources/schedules): parameter values for schedules; disable a schedule before deleting it (*Live*)
- [Managed identity best practices](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations#maintenance): role assignments outlive a deleted identity (*Live*)
- [Logs Ingestion tutorial, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr): up to 30 minutes for a role to apply (*Live*)
- [Logs Ingestion sample code](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-code): client libraries, and up to 15 minutes for a new table (*Live*)
- [Understand Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention): 8 to 24 hours, 72 hours to close a period, credits and taxes excluded (*Live*)
- [Azure Workbooks access control](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control): Workbook Reader and Workbook Contributor (*Live*)
- [Create a new workbook](https://learn.microsoft.com/entra/identity/monitoring-health/howto-use-workbooks#create-a-new-workbook): Advanced Editor and Save As (*Live*)
- [Resource Graph permissions](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph): results only for resources you can read (*Live*)
- [Resource Graph throttling](https://learn.microsoft.com/azure/governance/resource-graph/overview#throttling): queries are throttled per user (checked 2026-12-03)
- [Query across resources, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required): read permission on each workspace queried, as Log Analytics Reader gives (checked 2026-12-03)
- [Visualize Azure Monitor data with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview): dashboards with Grafana at no cost, Azure Monitor Logs and Azure Resource Graph as data sources, current-user authentication only, and the features not supported (checked 2026-12-03)
- [Use Azure Monitor dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards): Reader to view a dashboard, Contributor to edit it, viewers need access to its data sources, Monitoring Reader named for Azure Monitor data, and dashboard tags from the Azure tag `GrafanaDashboardTags` (checked 2026-12-03)
- [Import Grafana dashboards using JSON](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#import-grafana-dashboards-using-json): **New** > **Import**, the JSON file, **Load**, then a name, subscription, resource group and region (checked 2026-12-03)
- [Monitor model deployments in Microsoft Foundry Models: logs](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs), [metrics](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics) and [diagnostic settings](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#configure-diagnostic-settings): resource logs must be routed with a diagnostic setting before you can keep or query them; Azure Monitor collects the metrics with no configuration; collecting data in a Log Analytics workspace has a cost (checked 2026-12-03)
- [Azure OpenAI monitoring data reference, resource logs](https://learn.microsoft.com/azure/foundry/openai/monitor-openai-reference#resource-logs): the categories `AzureOpenAIRequestUsage` (Azure OpenAI Request Usage) and `RequestResponse` (Request and Response Logs) (checked 2026-12-03)
- [Diagnostic settings, controlling costs](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs): costs depend on the destination and the volume collected; collect only the categories you need (checked 2026-12-03)
- [Manage access to Log Analytics workspaces](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac): Log Analytics Reader can view and search all monitoring data (checked 2026-12-03)
- [Retention of metrics](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics#retention-of-metrics): platform metrics "stored for **93 days**", and at most 30 days on one chart (*Live*, 2026-12-03)
- [Metrics - List](https://learn.microsoft.com/rest/api/monitor/metrics/list): `top` "Defaults to 10", `interval` `P1D`, "Limit 20 metrics" per request (*Live*, 2026-12-03)
- [Supported metrics for Microsoft.CognitiveServices/accounts](https://learn.microsoft.com/azure/azure-monitor/reference/supported-metrics/microsoft-cognitiveservices-accounts-metrics): each of the three cache metrics "Applies to Anthropic model deployments" and carries `ContextLength` (*Live*, 2026-12-03)
- *Live test*, 2026-10-25, in a test subscription in East US 2:
  - **Manual import:** gallery template pasted into the Advanced Editor, then **Apply**. With
    the subscription and the Foundry logs workspace selected, it gave the same tiles as the
    deployed workbook: $400.78 billed against $400.74 priced logs. We didn't save the copy.
  - **Custom window:** 10/18 12:00 PM to 10/24 12:00 PM gave *UTC days 2026-10-18 to 2026-10-23*.
  - **Pipeline deployment:** `what-if` of `main.bicep` with a parameters file, an existing
    workspace and no workbook. It succeeded and listed only the two tables, the rule and the role
    assignment.
  - **Check queries:** the logs, copy and gateway queries in this guide returned rows.
  - **Azure Automation:** the steps in [Copy every day](#copy-every-day), in the portal. The dry
    run read the billed rows as the managed identity, the first real job took 36 seconds, and the
    daily schedule stored only the three values entered. Before the parameters became strings, a
    plain ID in a `[string[]]` parameter failed every job in under a second with no output.
- *Live test*, 2026-10-26, in a test subscription with Foundry resources in four regions (East US 2,
  Sweden Central, Australia East, West US 3) and ten resource groups:
  - **Discovery:** `-FoundrySubscriptionId '*' -WhatIf` found all 10 resources and picked one
    logs workspace that receives all of them; it changed nothing.
  - **New workspace in another region:** `-Location 'Sweden Central' -FoundryLocation swedencentral`
    created the group, workspace, rule and workbook in Sweden Central.
  - **Central workspace:** `-WorkspaceResourceId` pointing at a North Europe workspace in another
    resource group put the tables there and the rule in North Europe, while the audit resource
    group was in Sweden Central. `-Location swedencentral` with that workspace stopped with the
    region error. West Europe refused a new workspace for that subscription (*not accepting new
    customers*).
  - **Copy:** `-SubscriptionId '*'` and an explicit ID both wrote 165 rows into the two new rules.
  - **Demo:** a resource in East US 2, called by resource ID, with the audit in North Europe:
    both calls *Tokens match*, through a union of two logs workspaces.
  - **Several logs workspaces:** all 13 workbook queries returned the same audit with one, two and
    three workspaces (two of them holding copies of the same logs), and the same tiles as before:
    $400.78 billed against $400.74 priced logs.
- *Live test*, 2026-12-03: the dashboard **Foundry billing audit: Azure OpenAI and other models**
  against the workbook, query by query, with the same literal parameters, in a non-production
  tenant. On the first run, 49 of 51 results matched cell by cell; the two that didn't were rolling
  request windows, changed by requests arriving between the two runs, and they matched when rerun on
  settled data. An independent reviewer's run of all 13 request-level queries in both test tenants
  found 0 differing rows. Details and limits are in
  [What we verified](billing-audit.md#what-we-verified).
- *Live test*, 2026-12-03, adding the two dashboards by hand in both test tenants:
  - **Build-GrafanaDashboard.ps1:** run as the guide shows, with the values from the deploy
    script's `-WhatIf`, both files matched the dashboards the deploy script had deployed, and parsed
    as strict JSON. With `-Location` from `-WhatIf` and the deployment's `-Tags`, the parameters
    files also gave the deployed dashboards' region and tags. Its Foundry resources filter matched
    the deploy script's `-WhatIf` for `-FoundryResourceGroup` with `-FoundryLocation`, and for
    `-FoundryResourceId`.
  - **Bicep:** both parameters files deployed with `grafana-dashboard.bicep`. The saved definitions
    matched the files, and the dashboards loaded with data.
  - **Portal import:** **New** > **Import** with each file, and **Title** set to its name, created
    resources with those names. Both dashboards opened with data, their links opened each other
    and the workbook, and **Export as JSON** gave back the same queries, variable values and links.
    The test dashboards were then deleted.
