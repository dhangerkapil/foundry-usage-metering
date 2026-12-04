# Script reference: Foundry billing audit

The parameters and outputs of the billing audit's scripts and templates. To deploy the audit, follow
the [implementation guide](billing-audit-implementation-guide.md); to read it, the
[user guide](billing-audit-user-guide.md). Each script also has full help, for example
`Get-Help ./billing-audit/Deploy-FoundryBillingAudit.ps1 -Full`.

- [Deploy-FoundryBillingAudit.ps1](#deploy-foundrybillingauditps1)
- [Copy-FoundryBilledUsage.ps1](#copy-foundrybilledusageps1)
- [Export-FoundryTokenMetrics.ps1](#export-foundrytokenmetricsps1)
- [Invoke-BillingAuditDemo.ps1](#invoke-billingauditdemops1)
- [Build-GrafanaDashboard.ps1](#build-grafanadashboardps1)
- [main.bicep](#mainbicep)
- [grafana-dashboard.bicep](#grafana-dashboardbicep)

## Deploy-FoundryBillingAudit.ps1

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

## Copy-FoundryBilledUsage.ps1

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
| `-FoundryResourceId` | | Every Foundry resource | Resource IDs separated by commas. Only for inspection; see [the rules](billing-audit-implementation-guide.md#copy-every-day). |
| `-CostType` | | `ActualCost` | `ActualCost` or `AmortizedCost`. `AmortizedCost` spreads reservations over their term. |
| `-MetricsDays` | | 93 | UTC days of token metrics to copy, ending yesterday, from 0 to 93. Azure Monitor keeps 93 days counted from now, so 93 copies the 92 whole days it still has. 0 copies no token metrics and no deployments. |
| `-SkipClaude` | | Off | Don't copy Claude's billed CCU. The token metrics and the deployments are still copied unless `-MetricsDays` is 0; with both, the run copies nothing for the Claude (CCU) audit. |
| `-DryRun` | | Off | Read and summarize, write nothing |
| `-OutFile` | | None | Also save the rows to this JSON file |

**How it behaves:**

- **Retries:** if Cost Management returns HTTP 429 or a 5xx error, it waits as long as the
  response asks and tries again, up to 8 attempts in all.
- **Batches:** it sends rows in batches of 500.
- **Run IDs:** each subscription in a run gets its own `RunId`.
- **With `*`:** subscriptions where the identity can't read cost (HTTP 401 or 403) are skipped and
  listed in a warning. With an explicit list, the same error stops the run.

## Export-FoundryTokenMetrics.ps1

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

## Invoke-BillingAuditDemo.ps1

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

## Build-GrafanaDashboard.ps1

Writes the two dashboards with Grafana with your values filled in, for
[adding them by hand](billing-audit-implementation-guide.md#add-the-two-dashboards-with-grafana): `<name>.json` to import in the Azure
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

## main.bicep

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

## grafana-dashboard.bicep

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
