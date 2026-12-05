# Script reference: Foundry billing audit

The parameters and outputs of the billing audit's scripts and templates. To deploy the audit, use
the **Deploy to Azure** button in the [implementation guide](billing-audit-implementation-guide.md);
to read it, the [user guide](billing-audit-user-guide.md). Each script also has full help, for
example `Get-Help ./billing-audit/Deploy-FoundryBillingAudit.ps1 -Full`.

- [azuredeploy.bicep](#azuredeploybicep): the template behind the Deploy to Azure button
- [Build-AzureDeploy.ps1](#build-azuredeployps1)
- [Deploy-FoundryBillingAudit.ps1](#deploy-foundrybillingauditps1), and
  [schedule the copy yourself](#schedule-the-copy-yourself)
- [Copy-FoundryBilledUsage.ps1](#copy-foundrybilledusageps1)
- [Export-FoundryTokenMetrics.ps1](#export-foundrytokenmetricsps1)
- [Invoke-BillingAuditDemo.ps1](#invoke-billingauditdemops1)
- [Build-GrafanaDashboard.ps1](#build-grafanadashboardps1), and
  [import the dashboards by hand](#import-the-dashboards-by-hand)
- [main.bicep](#mainbicep), and [the audit tables](#the-audit-tables)
- [grafana-dashboard.bicep](#grafana-dashboardbicep)

## azuredeploy.bicep

The template behind the **Deploy to Azure** button. [Build-AzureDeploy.ps1](#build-azuredeployps1)
compiles it to [azuredeploy.json](../billing-audit/azuredeploy.json), and
[createUiDefinition.json](../billing-audit/createUiDefinition.json) is its form in the Azure portal.
It deploys to a resource group:

- **[main.bicep](#mainbicep):** the audit workspace, or the tables in an existing one; the six
  [tables](#the-audit-tables); the data collection rule; and, unless `views` is `Grafana`, the
  workbook, with its subscriptions, workspaces and Foundry resources filled in.
- **An Automation account** with a system-assigned managed identity and local authentication
  turned off, or the existing account in `existingAutomationAccountResourceId`, in any resource
  group or subscription of the tenant. Either way,
  [modules/automation-copy.bicep](../billing-audit/modules/automation-copy.bicep), a deployment in
  the account's resource group, adds a `PowerShell-76-billing-audit` runtime environment
  (PowerShell 7.6, no packages), the `Copy-FoundryBilledUsage` runbook, and two schedules with the
  same parameters: every day at `copyHourUtc`, and once an hour after each deployment. The runtime
  environment has its own name, so an existing account's environments, and the runbooks that use
  them, stay as they are; nothing else on an existing account changes.
- **Unless `views` is `Workbook`, the two dashboards,** with
  [grafana-dashboard.bicep](#grafana-dashboardbicep), their placeholders filled in.
- **The copy identity's roles:** Monitoring Metrics Publisher on the rule; Cost Management Reader
  on each subscription with a selected Foundry resource and on the deployment's subscription,
  through [modules/subscription-role.bicep](../billing-audit/modules/subscription-role.bicep), a
  deployment at each subscription; and Monitoring Reader on each Foundry resource, through
  [modules/foundry-role.bicep](../billing-audit/modules/foundry-role.bicep), a deployment in each
  resource's group. Who can deploy it: [Check your roles](billing-audit-implementation-guide.md#2-check-your-roles).

| Parameter | On the form | Default | Description |
|---|---|---|---|
| `location` | Basics > **Region** | The resource group's region | Region of a new Automation account, a new workspace and the dashboards. The rule and the workbook go in the audit workspace's region. |
| `views` | Basics > **Views** | `Both` | `Both`, `Workbook` or `Grafana`. Each deploys the tables and the daily copy. |
| `foundryResourceIds` | **Foundry resources** | Required | Resource IDs of the Foundry resources to audit (kinds `AIServices` and `OpenAI`), in any subscription of the tenant. At least one. |
| `logsWorkspaceResourceIds` | **Foundry logs** | `[]` | Workspaces that receive the Foundry resources' diagnostic logs, which only the request-level audit reads. Empty: the audit workspace, until you choose others in the workbook or deploy again. |
| `workspaceName` | **Audit workspace** | `law-foundry-billing-audit` | Workspace to create in the resource group. Ignored with `existingWorkspaceResourceId`. |
| `existingWorkspaceResourceId` | **Audit workspace** | Empty | An existing workspace in any resource group or subscription, for the tables. Its settings aren't changed. The rule and the workbook go in its region. The form chooses an existing workspace by default. |
| `existingAutomationAccountResourceId` | **Daily copy** | Empty | An existing Automation account in any resource group or subscription, to run the daily copy instead of a new one. It needs a system-assigned managed identity, which gets the copy's roles, and public network access, which cloud jobs need. Use an account for one audit only: the copy reads everything the identity can see. The runbook's description ends with `Audit resource group: <id>`, and the form leaves out accounts whose runbook names another resource group. Empty: a new account. |
| `copyHourUtc` | **Daily copy** | `6` | UTC hour of the daily copy, 0 to 23. Each deployment sets the daily schedule to this hour, starting the next day. |
| `otherUploaderObjectIds` | **Daily copy** | `[]` | Object IDs of service principals that also upload rows, such as your gateway's managed identity. Each gets Monitoring Metrics Publisher on the rule. |
| `automationAccountName` | | `aa-foundry-billing-audit-` and a suffix from the resource group's ID | Name of a new Automation account. Automation account names are unique in a subscription, not only a resource group. Ignored with `existingAutomationAccountResourceId`. |
| `dataCollectionRuleName` | | `dcr-foundry-billing-audit` | Keep it when you deploy again: the daily copy keeps the rule it was created with. |
| `workbookDisplayName` | | `Foundry billing audit` | Name of the workbook |
| `auditDashboardName` | | `foundry-billing-audit` | Name of the request-level dashboard |
| `claudeDashboardName` | | `claude-ccu-billing-audit` | Name of the Claude (CCU) dashboard |
| `runbookUri` | | Empty | Where the Automation account downloads the copy script. Empty: next to the template, so the template's own version; from a local template file, the version on `main`. Each deployment adds its own query string, because Automation downloads a runbook again only when its link changes. |
| `tags` | | `{}` | Tags for every new resource |
| `tagsByResource` | **Tags** | `{}` | More tags per resource type, as the form's tags control gives them. Added to `tags`. |
| `deploymentTime` | | `utcNow('u')` | Leave as is: the first copy runs an hour after it. |

**Outputs:** `workbookUrl` and `auditDashboardUrl`, `claudeDashboardUrl` (empty for a view not
deployed); `auditWorkspaceResourceId`; `automationAccountResourceId`; `copyIdentityPrincipalId`,
the copy identity's object ID; `firstCopyUtc`; and `dataCollectionRuleImmutableId` and
`logsIngestionEndpoint`, for your gateway.

**Deploying again** into the same resource group updates everything to the template's version:
the tables, the rule, the workbook, the dashboards and the runbook. It adds roles for newly
selected Foundry resources, sets the daily schedule to `copyHourUtc` from the next day, and runs
one more first copy an hour later. Azure Automation keeps one job schedule per runbook and
schedule: asked for another one, it returns the one it has, with the parameters it was created
with, and reports success; and it never reuses the ID of a deleted job schedule
([observed](billing-audit-implementation-guide.md#sources)). So each deployment asks for the daily
job schedule with a new ID: the first deployment, or the first after the link was deleted, creates
it, and later ones leave it as it is. Its parameters never change: `-SubscriptionId *`, the rule's
immutable ID and its endpoint. What the copy reads follows the identity's roles. An audit deployed
with an earlier version of this template ran its runbook on a runtime environment named
`PowerShell-76`: deploying again moves the runbook to `PowerShell-76-billing-audit` and leaves
`PowerShell-76` unused in the account, where you can delete it.

**The form** has these tabs: **Basics** (with an access check and **Views**), **Foundry
resources**, **Audit workspace**, **Foundry logs**, **Daily copy** and **Tags**. Its lists of Foundry
resources, workspaces and Automation accounts come from Azure Resource Graph, as the signed-in user;
the Automation account list leaves out accounts without a system-assigned managed identity, with
public network access off, or in Brazil Southeast. The access check reads the signed-in user's
permissions on the Basics subscription from
`/subscriptions/<id>/providers/Microsoft.Authorization/permissions`, and passes when one
permission entry has `*` and one allows role assignments without excluding them; it can't see
conditions or deny assignments
([how to check by hand](billing-audit-implementation-guide.md#how-to-check)). When the resource
group already holds an audit, **Deploying again** names the workspace its rule writes to and the
Automation account whose runbook records it, if the form's choices differ. The repository's CI
fails if a form output isn't a template parameter, a required parameter isn't a form output, or the
form uses a function its language doesn't have
([Learn](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/create-uidefinition-functions)).

## Build-AzureDeploy.ps1

Builds [azuredeploy.json](../billing-audit/azuredeploy.json) from
[azuredeploy.bicep](../billing-audit/azuredeploy.bicep). The JSON holds the workbook and both
dashboards, so build it again after changing any of them, `azuredeploy.bicep`, `main.bicep`,
`audit-tables.bicep`, `grafana-dashboard.bicep` or `modules/`. The repository's CI fails when the
committed file differs from a fresh build.

It needs PowerShell 7 and the Azure CLI's Bicep, at the version the CI pins:
`az bicep install --version v0.49.2`. It writes the file with LF line endings, so builds on
Windows and Linux are identical.

| Parameter | Description |
|---|---|
| `-Check` | Write nothing: build to a temporary file, compare it with the committed `azuredeploy.json`, and fail if they differ. Ignores `metadata._generator`, which holds the Bicep version and a hash. The CI runs this. |

```powershell
./billing-audit/Build-AzureDeploy.ps1
./billing-audit/Build-AzureDeploy.ps1 -Check
```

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

**What it returns:** an object with `SubscriptionId`, `ResourceGroup`, `Location`,
`AuditWorkspaceResourceId`, `AuditWorkspaceId`, `LogsWorkspaceResourceId`, `FoundryResources`,
`FoundrySubscriptions`, `DataCollectionRuleImmutableId`, `LogsIngestionEndpoint`,
`WorkbookResourceId`, `GrafanaAuditDashboardResourceId` and `GrafanaDashboardResourceId`. Just
above it, it prints the copy command with every Foundry subscription, and a link to the workbook
and each dashboard. With `-WhatIf`, it returns its plan instead, including `AuditWorkspace`,
`Location`, `FoundryResources`, `FoundrySubscriptions` and `LogsWorkspaceResourceId`: the values
[Build-GrafanaDashboard.ps1](#build-grafanadashboardps1) takes.

**Run it again with the same parameters** to update what it deployed: it doesn't create
duplicates. Each run works everything out again from its parameters, so to change one thing,
repeat the whole command with that one change. A run with fewer parameters can create another
workspace and point the rule at it, create a second rule or workbook, or narrow the workbook's
lists. An existing workspace is never changed: the script adds the tables and nothing else, and
stops if `-Location` names another region than the workspace's. A rerun replaces the workbook, so
save your own version under another name with **Save As** first.

<details>
<summary><b>More ways to run it</b></summary>

```powershell
# One audit for the European Foundry resources of two subscriptions, stored in West Europe
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit-eu `
    -Location westeurope -FoundrySubscriptionId '<subscription-id-1>,<subscription-id-2>' `
    -FoundryLocation westeurope, swedencentral, francecentral

# Add the tables to a central workspace in another resource group or subscription.
# The rule goes in that workspace's region; leave -Location out.
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -WorkspaceResourceId /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>

# Audit exactly these resources, choose the logs workspaces, and let your gateway upload
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit `
    -FoundryResourceId <foundry-resource-id-1>, <foundry-resource-id-2> `
    -LogsWorkspaceResourceId <workspace-resource-id-1>, <workspace-resource-id-2> `
    -UploaderObjectId <gateway-object-id>

# A second audit next to the first one: give the rule, the workbook and the dashboards other names
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -FoundryLocation australiaeast -DataCollectionRuleName dcr-foundry-billing-audit-au -WorkbookDisplayName 'Foundry billing audit (Australia)' `
    -GrafanaDashboard -GrafanaAuditDashboardName foundry-billing-audit-au -GrafanaDashboardName claude-ccu-billing-audit-au
```

</details>

### Schedule the copy yourself

The **Deploy to Azure** button sets up the daily copy for you. With the deploy script, you set it up
in Azure Automation, where it runs as the account's managed identity, so no credentials are
stored.

1. **Create the Automation account** before you run the deploy script, so the script can give its
   identity roles. In the Azure portal, select **Create a resource** > **Automation** > **Create**.
   - Any resource group and region work: the copy reads Cost Management, which has no regions, and
     writes to the rule's endpoint.
   - On the **Advanced** tab, keep the **System assigned** managed identity.
   - On the **Networking** tab, keep **Public access**. Private access doesn't support cloud
     jobs ([Learn](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal#networking)).
2. **Copy the identity's object ID:** **Account Settings** > **Identity** > **Object (principal)
   ID** under **System assigned**
   ([Learn](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation#verify-role-assignment-to-a-system-managed-identity)),
   or:

   ```powershell
   az resource show --subscription <subscription-id> -g <resource-group> -n <automation-account-name> `
       --resource-type Microsoft.Automation/automationAccounts --query identity.principalId -o tsv
   ```

3. **Run the deploy script with `-CopyIdentityObjectId <object-id>`.** It gives the identity
   Monitoring Metrics Publisher on the rule and Monitoring Reader on each Foundry resource. Save
   `FoundrySubscriptions`, `DataCollectionRuleImmutableId` and `LogsIngestionEndpoint` from its
   output.
4. **Give the identity Cost Management Reader** on each subscription in `FoundrySubscriptions`,
   and on the audit subscription:

   ```powershell
   $copyIdentity = '<copy-identity-object-id>'
   foreach ($sub in '<subscription-id-1>,<subscription-id-2>'.Split(',')) {
       az role assignment create --subscription $sub --assignee-object-id $copyIdentity --assignee-principal-type ServicePrincipal `
           --role 'Cost Management Reader' --scope "/subscriptions/$sub" --output none
   }
   ```

   For many subscriptions, assign it once on a management group above them instead: its
   subscriptions inherit it
   ([Learn](https://learn.microsoft.com/azure/role-based-access-control/scope-overview#scope-levels)).
   Roles take up to 30 minutes to apply.
5. **Create a PowerShell 7.6 runtime environment.** If the account's **Overview** shows **Try
   Runtime Environment Experience**, select it. Then select **Process Automation** > **Runtime
   Environments** > **Create**: name `PowerShell-76` (a dot isn't allowed), language
   **PowerShell**, runtime version **7.6**, and no packages: the script needs no modules. Use 7.6:
   support for PowerShell 7.4 ends on 2026-11-10
   ([Learn](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle)).
6. **Import the script.** Select **Process Automation** > **Runbooks** > **Create**. Under
   **Runbook**, select **Browse for file** and
   [Copy-FoundryBilledUsage.ps1](../billing-audit/Copy-FoundryBilledUsage.ps1). Under **Runtime
   Environment**, select **PowerShell-76**. Then select **Review + Create** > **Create**.
7. **Test it without writing anything.** In the editor, select **Test pane**. Enter
   **SubscriptionId**, set **DryRun** to `true`, and select **Start**.
   - The output must say *as the Automation managed identity*.
   - An HTTP 403 means the roles haven't applied yet: wait, and try again.
   - Leave **From** and **To** alone. The portal sends a date only if you change it, and the
     script's default window is the one you want.
8. **Publish and run it once.** Select **Publish** > **Yes**. On the runbook page, select
   **Start** and enter **SubscriptionId**, **DataCollectionRuleImmutableId** and
   **LogsIngestionEndpoint**. When the job completes, its **Output** ends with one *Sent* line per
   table.
9. **Schedule it.** Select **Link to schedule** > **Add a schedule**: recurring every day,
   starting tomorrow at 06:00, time zone **Coordinated Universal Time**, no expiration. Under
   **Parameters and run settings**, enter the same three values.

**SubscriptionId** takes one ID, several separated by commas, or `*` for every subscription the
identity can see, so new subscriptions are picked up without changing the schedule.

**With any other scheduler,** anything that runs PowerShell 7 with the Azure CLI signed in works.
Its identity needs the copy identity's roles
([what they are](billing-audit-implementation-guide.md#what-the-copy-identity-gets)).

**When the script changes,** open the runbook, select **Edit** > **Edit in portal**, paste the new
script, test it with **DryRun**, and publish it. The schedule and its values stay.

Use one way per audit: the button and these steps each create their own schedule, so mixing them
in one resource group copies twice.

## Copy-FoundryBilledUsage.ps1

The daily copy. It writes five of the six [audit tables](#the-audit-tables), all but your
gateway's:

| What it copies | From | To | Skipped with |
|---|---|---|---|
| Billed cost and quantity of every Foundry resource, per day, deployment and meter | Cost Management | `FoundryBilledUsage_CL` | |
| Claude's billed CCU per day, deployment, model and usage type | Cost Management | `FoundryClaudeBilledUsage_CL` | `-SkipClaude` |
| Daily token totals per Foundry resource, deployment, model and metric, for the last `-MetricsDays` days | Azure Monitor | `FoundryTokenMetrics_CL` | `-MetricsDays 0` |
| Each deployment's model, version and type (SKU) | Azure Resource Manager | `FoundryDeployments_CL` | `-MetricsDays 0` |
| Anthropic's Claude list rates | Anthropic's pricing page | `FoundryClaudeRates_CL` | `-SkipRates` or `-SkipClaude` |

It runs locally with the Azure CLI identity, or in Azure Automation with the managed identity, and
finds the identity by itself. It needs no Azure PowerShell modules.

| Parameter | Required | Default | Description |
|---|---|---|---|
| `-SubscriptionId` | Yes | | One subscription ID, several separated by commas, or `*` for every enabled subscription the identity can see |
| `-TenantId` | | The Azure CLI's current tenant | Local runs with `*`: the tenant to list subscriptions from. Not used in Azure Automation. |
| `-DataCollectionRuleImmutableId` | Unless `-DryRun` | | The rule's immutable ID, `dcr-...` |
| `-LogsIngestionEndpoint` | Unless `-DryRun` | | The rule's logs ingestion endpoint |
| `-From` | | The first day of last month (UTC) | First UTC day to copy |
| `-To` | | Yesterday (UTC) | Last UTC day to copy, included |
| `-FoundryResourceId` | | Every Foundry resource | Resource IDs separated by commas. Only for inspection; see [the rules](#rules-for-the-copies). |
| `-CostType` | | `ActualCost` | `ActualCost` or `AmortizedCost`. `AmortizedCost` spreads reservations over their term. |
| `-MetricsDays` | | 93 | UTC days of token metrics to copy, ending yesterday, from 0 to 93. Azure Monitor keeps 93 days counted from now, so 93 copies the 92 whole days it still has. 0 copies no token metrics and no deployments. |
| `-SkipClaude` | | Off | Don't copy Claude's billed CCU or Anthropic's list rates. The token metrics and the deployments are still copied unless `-MetricsDays` is 0; with both, the run copies nothing for the Claude (CCU) audit. |
| `-SkipRates` | | Off | Don't read Anthropic's list rates. The audit keeps the rates it read before, and uses the workbook's built-in **Claude list rates** for models it never read. |
| `-RatesUrl` | | `https://platform.claude.com/docs/en/about-claude/pricing.md` | Anthropic's pricing page, in Markdown. Must start with `https://`. |
| `-DryRun` | | Off | Read and summarize, write nothing. Also prints the list rates it read. |
| `-OutFile` | | None | Also save the rows to this JSON file |

**How it behaves:**

- **Retries:** on HTTP 429 or a 5xx error, it waits as long as the response asks and tries again,
  up to 8 attempts in all. A network error, such as a connection reset, is tried again too. While
  sending rows, it sends all of that table's rows again, under new run IDs and a later
  `TimeGenerated`: the broken batch may have arrived, and the audit uses the newest copy of each
  day, so nothing is counted twice. After three broken passes the job fails: run it again. Until a
  copy completes, the request-level tabs can show only part of a day that a broken pass reached;
  the Claude (CCU) tab uses only copies whose `(copy coverage)` rows arrived. *Observed
  (2026-12-05): a scheduled copy failed on a connection reset, before the script sent rows again.*
- **Batches:** it sends rows in batches of 500.
- **Run IDs:** each subscription in a run gets its own `RunId`.
- **With `*`:** subscriptions where the identity can't read cost (HTTP 401 or 403) are skipped and
  listed in a warning. With an explicit list, the same error stops the run.
- **Claude's bill is checked before it's written.** The Query API groups by one tag at a time, so
  the script asks per deployment and per model, and checks that three independent totals agree per
  day, resource, meter and unit. If they don't, it writes no Claude rows for that subscription and
  the job fails, so a wrong copy never reaches the audit. *Observed, not documented (2026-12-03):
  as a managed identity, one query shape returned twice the input tokens' CCU; this check catches
  it.*
- **Anthropic's list rates are read once per run, and checked.** Every price must read as USD per
  million tokens, and the page must have the sections and columns the script knows, found by their
  names. If anything doesn't, the run writes one *Failed* `(rates check)` row with the reason and
  no rates, and the rest of the copy carries on: the audit keeps the rates it read before. Every
  rate row records the page's URL and SHA-256. The identity needs outbound HTTPS to
  `platform.claude.com`. How the audit uses the rates:
  [Anthropic's list rates](claude-ccu-audit.md#anthropics-list-rates).
- **The token metrics go back 92 whole days on every run,** which is all Azure Monitor keeps, but
  the bill follows `-From` and `-To`. For a first copy that should cover a whole quarter, run it
  once with an earlier `-From`.
- **A failure that doesn't stop the run:** a Foundry resource whose metrics can't be read, or a
  subscription whose Claude bill doesn't add up, fails the job at the end, after the other rows
  are written.

### Run it from your computer

This fills the audit at once, for example while the copy identity's roles apply. You need read
access to cost on the subscriptions, and Monitoring Metrics Publisher on the rule.

1. **Dry run.** It reads Cost Management, Azure Monitor and Anthropic's page, prints a summary,
   and writes nothing:

   ```powershell
   ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '<subscription-id-1>,<subscription-id-2>' -DryRun
   ```

   It prints lines like these:

   ```text
   2026-12-04 10:15:02Z  Copying ActualCost for 2026-11-01 to 2026-12-03 (UTC), 2 subscription(s), as the Azure CLI identity.
   2026-12-04 10:15:09Z  Subscription <subscription-id-1>: <n> billed rows on <n> Foundry resource(s), <cost> USD, run <guid>.
   2026-12-04 10:15:12Z  Subscription <subscription-id-1>: <n> Claude billed rows, <n> with a usage type, <ccu> CCU, on <n> resource(s).
   ...
   2026-12-04 10:15:40Z  Token metrics: <n> rows for 2026-09-03 to 2026-12-03 (UTC) from <n> Foundry resource(s), <n> with tokens; <n> deployments.
   2026-12-04 10:15:41Z  Anthropic's list rates: <n> rows read from https://platform.claude.com/docs/en/about-claude/pricing.md; Data Zone: <rule>.
   2026-12-04 10:15:41Z  Dry run: wrote nothing. <n> billed rows, <n> Claude billed rows, <n> token-metric rows, <n> deployment rows and <n> rate rows would be sent.
   ```

   - **The Claude line** shows only when the subscription has Claude billed usage.
   - **Zero billed rows:** check the subscription ID, and that the Foundry resources had usage in
     the window.

2. **Real copy.** Run the command the deploy script printed, or this one with your values, from
   the deployment's outputs:

   ```powershell
   ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '<subscription-id-1>,<subscription-id-2>' `
       -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>
   ```

   It ends with a line per table, for example
   `Sent <n> rows to Custom-FoundryBilledUsage. They appear in FoundryBilledUsage_CL within a few minutes.`
   and `Sent <n> rows to Custom-FoundryClaudeRates (FoundryClaudeRates_CL).` The first rows in a
   new table took about 20 minutes to appear in our tests.

```powershell
# One date range (UTC days, both included)
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> -From 2026-10-01 -To 2026-10-24 `
    -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>

# Every enabled subscription you can see in the tenant. Subscriptions where you can't read cost
# are skipped with a warning, and the summary counts the ones with no Foundry usage.
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '*' -TenantId <tenant-id> `
    -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>

# Also save the rows to a file, for example to inspect them
./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId <subscription-id> -DryRun -OutFile billed.json
```

### Rules for the copies

- **The newest copy of each day wins.** The audit uses the latest run for each subscription and
  day, and for each Foundry resource and day, and ignores earlier runs. So a late or revised day
  is picked up by the next run.
- **Copy every resource.** Don't use `-FoundryResourceId` for the daily copy: a copy limited to
  some resources becomes the newest copy of its days, and every other resource then looks unbilled
  for those days until the next full copy. Use it only with `-DryRun` or `-OutFile`.
- **Keep one cost type.** Use the same `-CostType` every time. `ActualCost` is the default and
  matches the invoice; the audit doesn't separate cost types, so the newest copy wins whichever
  type it is.
- **Rows that aren't usage:** each run writes one `(copy coverage)` row per day, so a day with no
  usage still counts as copied, and one `(rates check)` row with the result of the rates read.
  The audit leaves them out of every total.
- **Azure Monitor can revise a past day's token totals slightly.** *Observed (2026-12-05), on one
  Claude model:* between copies at 23:58 and 00:17 UTC, 18 of its 82 daily totals changed, by
  0.72% at most and under 0.12% for the rest. Each had held one value in every earlier copy, over
  up to two days, and the one we read again kept its new value with three different query windows.
  Two audits that last copied on either side of such a change differ by that much until both copy
  again.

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
[importing them by hand](#import-the-dashboards-by-hand): `<name>.json` to import in the Azure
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

### Import the dashboards by hand

The **Deploy to Azure** button and `Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` deploy both
dashboards for you. Import them by hand when you deployed `main.bicep` from your own pipeline, or
want the dashboards in another resource group or subscription. The dashboard JSON in the
repository has placeholders, so it can't be imported as it is: build the two files first.

1. **Find the values.** Let the deploy script find them: run it with the parameters you deploy
   with, plus `-WhatIf`. It changes nothing:

   ```powershell
   $plan = ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <subscription-id> `
       -ResourceGroup <rg> -FoundrySubscriptionId <foundry-subscription-id> -WhatIf
   $plan | Format-List AuditWorkspace, Location, LogsWorkspaceResourceId, FoundrySubscriptions
   ```

   Then find the tenant and the workbook's ID. Skip the workbook if you have none.

   ```powershell
   az account show --subscription <subscription-id> --query tenantId -o tsv
   az resource list --subscription <subscription-id> -g <rg> `
       --resource-type Microsoft.Insights/workbooks --query "[].id" -o tsv
   ```

   **To find the Foundry logs workspaces by hand,** list each Foundry resource's diagnostic
   settings; you need, for each resource, one workspace whose setting sends
   `AzureOpenAIRequestUsage`, or the category group `allLogs` or `audit`. Leave them out if you
   audit only Claude.

   ```powershell
   az monitor diagnostic-settings list --subscription <subscription-id> --resource <foundry-resource-id> `
       --query "[].{workspace: workspaceId, logs: join(', ', logs[?enabled].[category || categoryGroup][])}" -o table
   ```

2. **Build the files:**

   ```powershell
   ./billing-audit/Build-GrafanaDashboard.ps1 -SubscriptionId <subscription-id> -ResourceGroup <rg> `
       -TenantId <tenant-id> -WorkspaceResourceId $plan.AuditWorkspace -Location $plan.Location `
       -LogsWorkspaceResourceId $plan.LogsWorkspaceResourceId -FoundrySubscriptionId $plan.FoundrySubscriptions `
       -WorkbookResourceId <workbook-id>
   ```

   Narrow it as you narrowed the deploy script: the same `-FoundryResourceGroup` or
   `-FoundryLocation`, or `-FoundryResourceId $plan.FoundryResources`. Pass the same `-Tags`. It
   writes four files to `./grafana-dashboards`: `foundry-billing-audit.json` and
   `claude-ccu-billing-audit.json` to import, and a `.parameters.json` for each to deploy with
   Bicep. Each dashboard links to the other by its resource name, so keep these names, or set
   others with `-GrafanaAuditDashboardName` and `-GrafanaDashboardName`.

3. **Import them in the Azure portal**
   ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#import-grafana-dashboards-using-json)):
   1. Open **Azure Monitor** > **Dashboards with Grafana**, then select **New** > **Import**.
   2. Under **Import dashboard from File**, upload `foundry-billing-audit.json`, then select
      **Load**.
   3. Under **Review Options**, set **Title** to `foundry-billing-audit`, replacing the suggested
      *Dashboard-* and the date. The title becomes the resource name, which the other dashboard's
      link uses.
   4. Choose the **Subscription** and **Resource Group** you built the files with, and for
      **Region** the audit workspace's region (`$plan.Location`). Select **Import**.
   5. Repeat with `claude-ccu-billing-audit.json` and the title `claude-ccu-billing-audit`.

   **Or deploy them with Bicep,** for example from your pipeline. Bicep also sets the tags that the
   **Dashboards with Grafana** gallery shows, such as *Billing audit*; imported dashboards don't
   get them.

   ```powershell
   az deployment group create --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/grafana-dashboard.bicep `
       --parameters '@grafana-dashboards/foundry-billing-audit.parameters.json'
   az deployment group create --subscription <subscription-id> --resource-group <rg> `
       --template-file billing-audit/grafana-dashboard.bicep `
       --parameters '@grafana-dashboards/claude-ccu-billing-audit.parameters.json'
   ```

4. **Check them.** Open each dashboard and select the link to the other at the top: it opens that
   dashboard in a new browser tab. If it doesn't, check that both have the resource names and the
   resource group the files were built with.

**REJECTED: importing the repository's JSON as it is and setting the values in Grafana afterwards,**
because the values sit in a hidden constant, two variables and two links, which is easy to get
wrong by hand.

## main.bicep

| Parameter | Default | Description |
|---|---|---|
| `location` | The resource group's region | Region for the rule, the workbook and a new workspace. It must be the audit workspace's region. |
| `workspaceName` | `law-foundry-billing-audit` | Workspace for the tables |
| `createWorkspace` | `true` | `false` to use an existing workspace in the resource group |
| `existingWorkspaceResourceId` | Empty | An existing workspace in any resource group or subscription. Overrides `workspaceName` and `createWorkspace`. The tables go there through [audit-tables.bicep](../billing-audit/audit-tables.bicep). |
| `tableRetentionInDays` | 90 | Retention of `FoundryBilledUsage_CL` and `FoundryGatewayRequests_CL` |
| `historyRetentionInDays` | 400 | Retention of `FoundryTokenMetrics_CL`, `FoundryDeployments_CL`, `FoundryClaudeBilledUsage_CL` and `FoundryClaudeRates_CL`, which keep token metrics past Azure Monitor's 93 days, and Claude's bill and list rates as long |
| `dataCollectionRuleName` | `dcr-foundry-billing-audit` | Name of the data collection rule |
| `uploaders` | `[]` | Identities that get Monitoring Metrics Publisher on the rule: `{ objectId, principalType }`, where `principalType` is `User`, `ServicePrincipal` or `Group` |
| `workbookDisplayName` | `Foundry billing audit` | Workbook name. It also sets the workbook's resource name, so a redeploy updates the same workbook. |
| `workbookSerializedData` | Empty | The workbook template as a string. If empty, no workbook is deployed. |
| `tags` | `{}` | Tags for new resources |
| `tagsByResource` | `{}` | More tags per resource type, as the portal's tags control gives them, for example `{ 'Microsoft.Insights/workbooks': { team: 'finops' } }`. Added to `tags`. |

**Outputs:**

- `workspaceResourceId`
- `workspaceLocation`
- `dataCollectionRuleId`
- `dataCollectionRuleImmutableId`
- `logsIngestionEndpoint`
- `workbookResourceId`

**A new workspace** is created on the pay-as-you-go tier with 30 days' retention. The audit
tables keep their own retention, `tableRetentionInDays` and `historyRetentionInDays`.

### The audit tables

All six are in the audit workspace, and the rule accepts rows for all of them through the Logs
Ingestion API.

| Table | Written by | Holds | Retention |
|---|---|---|---|
| `FoundryBilledUsage_CL` | The daily copy | Cost Management's billed cost and quantity per day, Foundry resource, deployment tag, meter and unit, and one `(copy coverage)` row per subscription and day | `tableRetentionInDays` |
| `FoundryClaudeBilledUsage_CL` | The daily copy | Claude's billed CCU per day, resource, deployment, model and usage type | `historyRetentionInDays` |
| `FoundryTokenMetrics_CL` | The daily copy | Azure Monitor's daily token totals per Foundry resource, deployment, model and metric, and one `(copy coverage)` row per resource and day | `historyRetentionInDays` |
| `FoundryDeployments_CL` | The daily copy | Each deployment's model, version, format, type (SKU), capacity and creation date, so a deleted deployment keeps its type | `historyRetentionInDays` |
| `FoundryClaudeRates_CL` | The daily copy | Anthropic's list rates per model and prompt-length tier, in USD per million tokens: input, 5-minute and 1-hour cache writes, cache reads and output, and the Data Zone multiplier. Each row records the page's URL and SHA-256; one `(rates check)` row per run says **OK** or **Failed**, with the reason | `historyRetentionInDays` |
| `FoundryGatewayRequests_CL` | Your gateway, if it sends records | Your gateway's record of each request ([fields](billing-audit-implementation-guide.md#2-record-these-fields-for-every-call)) | `tableRetentionInDays` |

Every row the daily copy writes has its run's `RunId`, and `TimeGenerated`, when it was copied.
Each column's description is in [main.bicep](../billing-audit/main.bicep).

## grafana-dashboard.bicep

Deploys one dashboard to Azure Monitor dashboards with Grafana: a `Microsoft.Dashboard/dashboards`
resource with its `dashboardDefinitions/default` child (API version 2026-09-01). Both
[azuredeploy.bicep](#azuredeploybicep) and `Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard` run it
twice, once for each dashboard, with each dashboard's placeholders filled in first. A Bicep
`replace()` on the whole dashboard can't, because ARM's string functions stop at 131,072
characters: the deploy script fills them in PowerShell, and `azuredeploy.bicep` sets each field
that holds one in the parsed JSON. To run it yourself, build its parameters files with
[Build-GrafanaDashboard.ps1](#build-grafanadashboardps1), which fills them in the same way.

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
