# Implementation guide: Foundry billing audit

This guide deploys the Foundry billing audit and schedules its daily copy. To read the audit once
it's deployed, see the [user guide](billing-audit-user-guide.md). For why it's built this way, see
the [design document](billing-audit.md).

**What you deploy:**

- **An audit workspace**, new or existing, with five tables:
  - `FoundryBilledUsage_CL`: billed usage, copied every day from Cost Management;
  - `FoundryClaudeBilledUsage_CL`: Claude's billed CCU per deployment, from Cost Management;
  - `FoundryTokenMetrics_CL`: Azure Monitor's daily token totals per deployment;
  - `FoundryDeployments_CL`: each deployment's model and type;
  - `FoundryGatewayRequests_CL`: your gateway's record of each request, if you send them.
- **A data collection rule** that accepts rows for the five tables.
- **The Foundry billing audit workbook** in Azure Monitor.
- **Two dashboards in Azure Monitor dashboards with Grafana**, if you want them: **Foundry billing
  audit: Azure OpenAI and other models** and **Claude (CCU) billing audit**.
- **A daily copy** in Azure Automation, which fills the first four tables.

One script, [Deploy-FoundryBillingAudit.ps1](../billing-audit/Deploy-FoundryBillingAudit.ps1),
deploys all of it except the Automation account, its runbook and its schedule, which you create in
the Azure portal. Plan for about an hour of work spread over a day: new role assignments take up
to 30 minutes to apply, and billing data arrives a day late.

## Deploy in five steps

| Step | What you do | Where |
|---|---|---|
| [1. Check the tools and roles](#step-1-check-the-tools-and-roles) | Install PowerShell 7 and the Azure CLI, and check that you have the roles | Your computer |
| [2. Turn on Foundry's logs](#step-2-turn-on-foundrys-logs) | Add a diagnostic setting to each Foundry resource. Skip this step if you audit only Claude | Azure portal |
| [3. Deploy](#step-3-deploy) | Create an Automation account, run the deploy script (preview, then deploy), and give the account's identity Cost Management Reader | Azure portal, then your computer |
| [4. Copy every day](#step-4-copy-every-day) | Run the first copy, then import the copy script into Azure Automation and schedule it | Your computer, then Azure portal |
| [5. Check that it works](#step-5-check-that-it-works) | Open the workbook's **Data checks** tab and the dashboards | Azure portal |

**Owner** on every subscription involved covers every step: the audit subscription, and those that
hold the Foundry resources and their logs workspaces. With narrower roles, see
[Roles you need](#roles-you-need).

**Optional:** [send your gateway's records](#optional-send-your-gateways-records), to check each
request and not just the daily totals.

**Other ways to deploy:** [with your own pipeline](#your-own-pipeline-with-mainbicep), or
[add the workbook](#add-the-workbook) or [the two dashboards](#add-the-two-dashboards-with-grafana)
by hand.

**Reference:**
[What needs Foundry's diagnostic setting, and what doesn't](#what-needs-foundrys-diagnostic-setting-and-what-doesnt),
[Script reference](#script-reference), [Troubleshooting](#troubleshooting),
[Remove everything](#remove-everything), [Sources](#sources).

## Step 1: Check the tools and roles

### Tools

| Tool | Check | Notes |
|---|---|---|
| PowerShell 7 | `$PSVersionTable.PSVersion` | The scripts stop on Windows PowerShell 5.1. |
| Azure CLI | `az version` | Sign in with `az login --tenant <tenant-id>`, the tenant of the Foundry resources. The commands in this guide pass `--subscription`, so they also work when your default subscription is in another tenant. |
| Bicep CLI | `az bicep version` | The deploy script deploys Bicep templates. Install it with `az bicep install` if it's missing. |
| This repository | | Clone it, or download it as a ZIP and extract it. Run the commands from the repository folder. |

Each script has full help, for example `Get-Help ./billing-audit/Deploy-FoundryBillingAudit.ps1 -Full`.

### Roles you need

**Owner** on every subscription involved covers everything you do in Steps 2 to 4: the audit
subscription, and those that hold the Foundry resources, their logs workspaces, and an existing
workspace you add the tables to. Otherwise, you need the roles below. To give a role, you need
`Microsoft.Authorization/roleAssignments/write` at its scope, which **Owner**, **Role Based Access
Control Administrator** and **User Access Administrator** have
([Learn](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-steps#step-4-check-your-prerequisites)).
New role assignments take up to 30 minutes to apply.

**You, to deploy.** If the audit resource group doesn't exist yet, you need its first two roles on
the subscription instead, because creating a resource group needs rights on the subscription
([Learn](https://learn.microsoft.com/azure/role-based-access-control/permissions/management-and-governance#microsoftresources))
and the script creates the group and deploys into it in the same run. Or ask an administrator to
create the group and give you the two roles on it.

| Role | Scope | For |
|---|---|---|
| **Contributor** | The audit resource group, and the Automation account's resource group if that's another one | Creating the workspace, the rule, the workbook, the dashboards and the Automation account ([creating an Automation account](https://learn.microsoft.com/azure/automation/automation-create-standalone-account#permissions-required-to-create-an-automation-account)) |
| **Role Based Access Control Administrator**, or User Access Administrator | The audit resource group | Giving Monitoring Metrics Publisher on the rule to you, the copy identity and your gateway |
| **Reader** | The Foundry resources, or their subscriptions | Finding the Foundry resources and the workspaces that receive their logs |
| **Role Based Access Control Administrator**, or User Access Administrator | The Foundry resources, or their subscriptions | Giving the copy identity Monitoring Reader on them (`-CopyIdentityObjectId`) |
| **Role Based Access Control Administrator**, or User Access Administrator | Each subscription with Foundry resources, or a management group above them | Giving the copy identity Cost Management Reader |
| **Monitoring Contributor** | The Foundry resources and their logs workspaces, or a scope above both | Turning on the diagnostic setting in Step 2, if it isn't on yet ([Learn](https://learn.microsoft.com/azure/azure-monitor/fundamentals/roles-permissions-security#built-in-monitoring-roles), [destination](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac)) |
| **Log Analytics Contributor** | An existing workspace in another resource group or subscription | Adding the tables to it, only with `-WorkspaceResourceId` ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table#prerequisites)) |
| **Contributor** | The audit subscription | Registering the `Microsoft.Dashboard` resource provider, only with `-GrafanaDashboard` and only if it isn't registered yet ([Learn](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types#register-resource-provider)) |
| **Cost Management Reader**, or Reader | Each subscription with Foundry resources | Running the first copy from your computer in Step 4 ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes#azure-rbac-scopes)). The deploy script gives you Monitoring Metrics Publisher on the rule |

**The copy identity** (the Automation account's managed identity):

| Role | Scope | For | Given by |
|---|---|---|---|
| **Cost Management Reader** | Each subscription with Foundry resources, or a management group above them | Reading billed usage ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes#azure-rbac-scopes)) | You, with one command in [Step 3](#give-the-copy-identity-cost-management-reader) |
| **Monitoring Metrics Publisher** | The data collection rule | Writing rows ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr)) | The deploy script, with `-CopyIdentityObjectId` |
| **Monitoring Reader** | Each Foundry resource | Reading the token metrics and the deployments that the [Claude (CCU) audit](claude-ccu-audit.md) compares | The deploy script, with `-CopyIdentityObjectId` |

**Your gateway's identity**, if it sends records: **Monitoring Metrics Publisher** on the data
collection rule, given by the deploy script with `-UploaderObjectId`
([details](#optional-send-your-gateways-records)).

**People who read the audit:**

| To | Role | Scope |
|---|---|---|
| Open the workbook | **Workbook Reader**, or Reader | The workbook ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control)) |
| Run the workbook's queries | **Log Analytics Reader** | The audit workspace and every Foundry logs workspace ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required)). The Claude (CCU) tab reads only the audit workspace |
| See every Foundry resource in the workbook's lists and in the **Foundry resources** list of the request-level dashboard | **Reader**, or other read access | The Foundry resources, or a scope above them. Azure Resource Graph returns only the resources the viewer can read, without saying when a list is partial, and workspace access alone lists none ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)) |
| Open a dashboard with Grafana | **Reader** | The dashboard ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |
| Run the panels of **Foundry billing audit: Azure OpenAI and other models** | [**Log Analytics Reader**](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac), or Monitoring Reader, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name | The audit workspace and every Foundry logs workspace. Its panels run as the viewer |
| Run the panels of **Claude (CCU) billing audit** | **Log Analytics Reader**, or Monitoring Reader | The audit workspace |
| Save a copy of the workbook | **Workbook Contributor** | The target resource group ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control)) |
| Edit a dashboard, for example a variable | **Contributor** | The dashboard ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |

## Step 2: Turn on Foundry's logs

The audit of Azure OpenAI and the other models billed in tokens compares Foundry's per-request logs
with the bill. Each Foundry resource it audits needs a diagnostic setting that sends two log
categories to a Log Analytics workspace: **Azure OpenAI Request Usage** (`AzureOpenAIRequestUsage`)
and **Request and Response Logs** (`RequestResponse`). The Claude (CCU) audit doesn't use these
logs, so skip this step if you audit only Claude
([what needs the setting](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)).

For each Foundry resource, in the Azure portal:

1. Open the resource, then select **Monitoring** > **Diagnostic settings** > **+ Add diagnostic setting**.
2. Enter a name, for example `foundry-billing-audit`.
3. Under **Logs**, select **Azure OpenAI Request Usage** and **Request and Response Logs**. Leave
   **AllMetrics** clear: the audit reads the metrics from Azure Monitor directly.
4. Under **Destination details**, select **Send to Log Analytics workspace** and a workspace. All
   the resources can use one workspace, or one per region: the audit reads several.
5. Select **Save**.

For many resources, use the command in the
[request-level metering guide](request-level-metering.md#step-3-turn-on-the-diagnostic-setting), or
Azure Policy ([Learn](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings-policy)).
Collecting logs in a workspace has a cost that depends on their volume
([Learn](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs)).

**Check it** after some traffic. Run this query in the workspace, under **Logs**:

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

## Step 3: Deploy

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

### Create the Automation account

The daily copy runs in Azure Automation as the account's managed identity, so no credentials are
stored. Create the account first, so that the deploy script can give its identity the roles.

1. In the Azure portal, select **Create a resource** > **Automation** > **Create**.
   - Any resource group works, for example the audit resource group: create it on this page if it
     doesn't exist yet ([roles](#roles-you-need)). Any region works: the copy reads Cost Management, which has no regions, and
     writes to the rule's endpoint.
   - On the **Advanced** tab, keep the **System assigned** managed identity.
   - On the **Networking** tab, keep **Public access**. Private access doesn't support cloud
     jobs ([Learn](https://learn.microsoft.com/azure/automation/quickstarts/create-azure-automation-account-portal#networking)).
2. Open the account, select **Account Settings** > **Identity**, and copy the **Object (principal)
   ID** under **System assigned**
   ([Learn](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation#verify-role-assignment-to-a-system-managed-identity)).
   Or run:

   ```powershell
   az resource show --subscription <subscription-id> -g <resource-group> -n <automation-account-name> `
       --resource-type Microsoft.Automation/automationAccounts --query identity.principalId -o tsv
   ```

To schedule the copy with another tool instead, use that tool's identity wherever this guide says
the copy identity.

### Preview, then deploy

1. Sign in, and go to the repository folder:

   ```powershell
   az login --tenant <tenant-id>
   cd <path-to>/foundry-usage-metering
   ```

2. **Preview with `-WhatIf`.** It finds everything and shows what it would change, but changes
   nothing:

   ```powershell
   ./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> `
       -ResourceGroup rg-foundry-billing-audit -Location <region> -FoundrySubscriptionId '*' `
       -CopyIdentityObjectId <copy-identity-object-id> -GrafanaDashboard -WhatIf
   ```

   - `-SubscriptionId` and `-ResourceGroup` are where the audit resources go.
   - `-Location` is the region for a new workspace, for example `westeurope`. Leave it out when
     the resource group exists (its region is used) or when you use an existing workspace.
   - `-FoundrySubscriptionId '*'` searches every subscription you can read in the tenant. Leave it
     out to search only the audit subscription, or list subscriptions separated by commas.
   - `-CopyIdentityObjectId` is the Automation identity from the previous section.
   - `-GrafanaDashboard` adds the two dashboards. Leave it out if you don't want them.

   It lists the Foundry resources with their region, resource group and subscription, then the
   workspaces, for example:

   ```text
   Foundry resources to audit: 10, in 1 subscription(s) and 4 region(s):
     foundry-au-01         australiaeast   rg-ai-australia            <subscription-id>
     foundry-se-01         swedencentral   rg-ai-sweden               <subscription-id>
     ...
   Audit workspace: law-foundry-billing-audit, new, in westeurope.
   Foundry logs workspace: <workspace-name>, receives the logs of 10 resource(s).
   ```

   Narrow the search if the list has resources you don't audit: `-FoundryResourceGroup` (resource
   groups), `-FoundryLocation` (regions) or `-FoundryResourceId` (exact resources). Each takes
   several values separated by commas.

3. **Deploy.** Run the same command without `-WhatIf`. It:
   - creates the resource group in `-Location` if it doesn't exist. An existing group, and its
     tags, are left alone;
   - deploys [main.bicep](../billing-audit/main.bicep): the workspace `law-foundry-billing-audit`
     (unless you use an existing one), the five tables, the data collection rule
     `dcr-foundry-billing-audit` in the workspace's region, and the workbook
     **Foundry billing audit** with its subscriptions, workspaces and Foundry resources filled in;
   - gives Monitoring Metrics Publisher on the rule to you and to the copy identity, and
     Monitoring Reader on each Foundry resource to the copy identity;
   - with `-GrafanaDashboard`, deploys the two dashboards, each linked to the other and to the
     workbook.

4. **Read the output.** It ends with a list like this:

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

   Just above it are the exact copy command for Step 4, with every Foundry subscription, and a
   link to the workbook and to each dashboard. Without `-GrafanaDashboard`, the two dashboard IDs
   are empty.

   **Save `FoundrySubscriptions`, `DataCollectionRuleImmutableId` and `LogsIngestionEndpoint`.**
   The copy and your gateway need them.

5. **Check `LogsWorkspaceResourceId`.** Together, these workspaces must receive the logs of every
   Foundry resource.
   - If the script warned *No diagnostic setting sends AzureOpenAIRequestUsage to a workspace
     for: ...*, turn on those resources' diagnostic setting ([Step 2](#step-2-turn-on-foundrys-logs))
     and run the same command again. If you audit only Claude, ignore the warning.
   - To choose the workspaces yourself, run the same command again with
     `-LogsWorkspaceResourceId <workspace-resource-id-1>, <workspace-resource-id-2>` added.

**You can run the script again with the same parameters.** It updates the same resources and
doesn't create duplicates. Each run works everything out again from its parameters, so to change
one thing, repeat the whole command and add or change only that: a run with fewer parameters can
create another workspace and point the rule at it, create a second rule or workbook, or narrow the
workbook's lists. An existing workspace is never changed: the script adds the tables and nothing
else, and it stops if `-Location` names another region than the workspace's.

> **A rerun replaces the workbook with the template in this repository.** If you change the
> workbook, save your version under another name with **Save As**.

<details>
<summary><b>More ways to run the deploy script</b></summary>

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

# Audit exactly these resources, choose the logs workspaces, and let your gateway upload
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup rg-foundry-billing-audit `
    -FoundryResourceId <foundry-resource-id-1>, <foundry-resource-id-2> `
    -LogsWorkspaceResourceId <workspace-resource-id-1>, <workspace-resource-id-2> `
    -UploaderObjectId <gateway-object-id>

# A second audit next to the first one: give the rule, the workbook and the dashboards other names
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> `
    -FoundryLocation australiaeast -DataCollectionRuleName dcr-foundry-billing-audit-au -WorkbookDisplayName 'Foundry billing audit (Australia)' `
    -GrafanaDashboard -GrafanaAuditDashboardName foundry-billing-audit-au -GrafanaDashboardName claude-ccu-billing-audit-au

# Deploy the tables and the rule, but no workbook
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <audit-subscription-id> -ResourceGroup <rg> -SkipWorkbook
```

All parameters are in the [script reference](billing-audit-script-reference.md#deploy-foundrybillingauditps1).

</details>

### Give the copy identity Cost Management Reader

The copy reads billed usage from Cost Management, so its identity needs **Cost Management Reader**
on each subscription with Foundry resources. Run this with the `FoundrySubscriptions` value from
the output:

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
In the portal, it's **Identity** > **Azure role assignments** > **Add role assignment** in the
Automation account.

The copy identity now has its three roles. They take up to 30 minutes to apply.

## Step 4: Copy every day

[Copy-FoundryBilledUsage.ps1](../billing-audit/Copy-FoundryBilledUsage.ps1) reads the billed usage
of every Foundry resource in the subscriptions you give it, and writes it to the audit workspace.
Cost Management has no regions, so one query per subscription covers every region and resource
group. It also copies what the Claude (CCU) audit compares: see
[What each run copies](#what-each-run-copies).

### First copy, from your computer

This fills the workbook today, while the copy identity's roles apply. You need read access to cost
on the subscriptions; the deploy script gave you Monitoring Metrics Publisher on the rule.

1. **Dry run.** It reads Cost Management and Azure Monitor and prints a summary, but writes nothing:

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
   2026-12-04 10:15:40Z  Dry run: wrote nothing. <n> billed rows, <n> Claude billed rows, <n> token-metric rows and <n> deployment rows would be sent.
   ```

   - **The window:** the first day of last month through yesterday, in UTC. The open month can
     change until the invoice closes, so each run reads it again.
   - **The Claude line** shows only when the subscription has Claude billed usage.
   - **Zero billed rows:** check the subscription ID, and that the Foundry resources had usage in
     the window.

2. **Real copy.** Run the command the deploy script printed, or this one with your values:

   ```powershell
   ./billing-audit/Copy-FoundryBilledUsage.ps1 -SubscriptionId '<subscription-id-1>,<subscription-id-2>' `
       -DataCollectionRuleImmutableId <dcr-immutable-id> -LogsIngestionEndpoint <logs-ingestion-endpoint>
   ```

   It ends with a line per table, for example
   `Sent <n> rows to Custom-FoundryBilledUsage. They appear in FoundryBilledUsage_CL within a few minutes.`
   and `Sent <n> rows to Custom-FoundryDeployments (FoundryDeployments_CL).` The first rows in a
   new table can take up to 15 minutes to appear
   ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-code)).

### Copy every day

**Schedule it for 06:00 UTC or later.** Cost Management usually has the previous day within 8 to
24 hours for Enterprise Agreement and Microsoft Customer Agreement subscriptions, and within 72
hours for pay-as-you-go
([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention)).
A late day is picked up by the next run.

In the Automation account you created in Step 3:

1. **Create a PowerShell 7.6 runtime environment.**
   - If the account's **Overview** shows **Try Runtime Environment Experience**, select it.
   - Select **Process Automation** > **Runtime Environments** > **Create**. Name it
     `PowerShell-76` (a dot isn't allowed), with language **PowerShell** and runtime version
     **7.6**. Add no packages: the script needs no modules.
   - Use 7.6: support for PowerShell 7.4 ends on 2026-11-10
     ([Learn](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle)).
2. **Import the script.** Select **Process Automation** > **Runbooks** > **Create**. Under
   **Runbook**, select **Browse for file** and `Copy-FoundryBilledUsage.ps1`. Under
   **Runtime Environment**, select **PowerShell-76**. Then select **Review + Create** > **Create**.
3. **Test it without writing anything.** In the editor, select **Test pane**. Enter
   **SubscriptionId**, set **DryRun** to `true`, and select **Start**.
   - The output must say *as the Automation managed identity*.
   - An HTTP 403 means the roles haven't applied yet: wait, and try again.
   - Leave **From** and **To** alone. The portal sends a date only if you change it, and the
     script's default window is the one you want.
4. **Publish and run it once.** Select **Publish** > **Yes**. On the runbook page, select
   **Start** and enter **SubscriptionId**, **DataCollectionRuleImmutableId** and
   **LogsIngestionEndpoint**. When the job completes, its **Output** ends with the *Sent* lines.
5. **Schedule it.** Select **Link to schedule** > **Add a schedule**: recurring every day,
   starting tomorrow at 06:00, time zone **Coordinated Universal Time**, no expiration. Under
   **Parameters and run settings**, enter the same three values.

**SubscriptionId** takes one ID, several separated by commas, or `*` for every subscription the
identity can see, so new subscriptions are picked up without changing the schedule. It's a plain
string on purpose: Azure Automation parses array parameters as JSON, so a plain ID typed into an
array parameter fails the job before the script starts, with no output.

**With any other scheduler.** Anything that runs PowerShell 7 with the Azure CLI signed in works.
Its identity needs the copy identity's roles from [Roles you need](#roles-you-need).

**When the script changes,** open the runbook, select **Edit** > **Edit in portal**, paste the
new script, test it with **DryRun**, and publish it. The schedule and its values stay.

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

**Rows that aren't billed usage:** each run writes one row per day with the meter
`(copy coverage)`, so a day with no billed usage still counts as copied. The workbook leaves these
rows out of every total.

<details>
<summary><b>More ways to run the copy</b></summary>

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

All parameters are in the [script reference](billing-audit-script-reference.md#copy-foundrybilledusageps1).

</details>

### What each run copies

Each run also copies what the Claude (CCU) audit compares. `-SkipClaude` leaves out the first item
below, and `-MetricsDays 0` the other two; with both, a run copies only billed usage:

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

## Step 5: Check that it works

Open the workbook from the link the deploy script printed, or from **Monitor** > **Workbooks** >
**Foundry billing audit**. The audit window defaults to the last 30 days.

1. **Data checks** > **Copies of billed data from Cost Management:** one row per copy, newest
   first, with its **RunId**, **BilledRows** and **Cost**. Your first copy is there, and the
   Automation job's run above it once the job completes.
2. **Data checks** > **Sources per Foundry resource:** each Foundry resource with usage says
   **OK**. *Billed but no Foundry logs* means its diagnostic setting is missing, or sends to a
   workspace that isn't in **Foundry logs workspaces**: see [Step 2](#step-2-turn-on-foundrys-logs).
   If you audit only Claude, that message is expected.
3. **Audit summary:** the tiles fill in. If they say *Nothing to audit*, the window has no usage
   for the selected resources: choose a longer or earlier one.
4. **Claude (CCU),** if you have Claude deployments: check **Claude's bill copied** and **Token
   metrics copied** in its status tiles.
5. **The dashboards:** open each from the links the deploy script printed, or from
   **Azure Monitor** > **Dashboards with Grafana**. The link at the top of each opens the other.

Billing arrives a day late, so today's and yesterday's calls aren't in the audit yet. To read the
audit, follow the [user guide](billing-audit-user-guide.md).

## Optional: send your gateway's records

This is optional. It's what lets you check each request, not just the daily totals.

**Without gateway records:**

- The workbook still audits Foundry's logs against the bill.
- On the **Requests** tab, every call shows as *Not in gateway*.

### 1. Give the gateway's identity the upload role

Use one of these two ways:

- **The deploy script:** run the command from [Step 3](#preview-then-deploy) again, with
  `-UploaderObjectId <gateway-object-id>` added.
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
$token = az account get-access-token --subscription <subscription-id> --resource https://monitor.azure.com/ --query accessToken --output tsv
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
  ([user guide](billing-audit-user-guide.md#run-the-live-demo)). It plays the gateway.

### 4. Check the records

1. Run this query in the audit workspace:

   ```kusto
   FoundryGatewayRequests_CL
   | where TimeGenerated > ago(1d)
   | summarize Records = count(), LastRecord = max(TimeGenerated) by gateway, app
   ```

2. In the workbook, select **Requests**. Your calls show as *Tokens match*, or as
   *Waiting for logs* during their first 15 minutes.

## Other ways to deploy

Skip this section if the deploy script deployed what you need.

### Your own pipeline, with main.bicep

[main.bicep](../billing-audit/main.bicep) deploys the workspace or the tables, the data collection rule
and, with a value for `workbookSerializedData`, the workbook. It doesn't search for the Foundry
resources or their logs workspaces, and gives no roles except Monitoring Metrics Publisher on the rule
to `uploaders`. Add the workbook and the dashboards as described
[below](#add-the-workbook), and give the copy identity its other two roles yourself
([Roles you need](#roles-you-need)).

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
         { "objectId": "<copy-identity-object-id>", "principalType": "ServicePrincipal" },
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
   | `dataCollectionRuleId` | The rule's resource ID |
   | `dataCollectionRuleImmutableId` | The rule's immutable ID |
   | `logsIngestionEndpoint` | The rule's ingestion endpoint |
   | `workspaceResourceId` | The audit workspace |
   | `workspaceLocation` | The audit workspace's region, which is also the rule's |
   | `workbookResourceId` | The workbook, or empty if none was deployed |

To use an existing workspace in another resource group or subscription, set
`existingWorkspaceResourceId` to its resource ID and `location` to its region. The template adds
the tables there through a nested deployment, so you need Log Analytics Contributor on it.

All parameters are listed under [main.bicep](billing-audit-script-reference.md#mainbicep) in the script reference.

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
     [Step 2](#step-2-turn-on-foundrys-logs), for example one per region. You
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
- you deployed `main.bicep` from your own pipeline ([your own pipeline](#your-own-pipeline-with-mainbicep)),
- you want the dashboards in another resource group or subscription.

**The quickest way** is to run the deploy script again with the same parameters, plus
`-GrafanaDashboard`. It's safe to rerun: it brings what it deployed back to the repository's
versions and adds the two dashboards. That includes the workbook, so if you changed the deployed
workbook in the portal, save your version as a copy first.

**Otherwise, build the two dashboard files, then import or deploy them.** The dashboard JSON in
the repository has placeholders for the audit workspace, the Foundry logs workspaces, where the
Foundry resources list searches, and the links, so you can't import it as it is.
[Build-GrafanaDashboard.ps1](billing-audit-script-reference.md#build-grafanadashboardps1) fills them in the same way as the deploy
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

## What needs Foundry's diagnostic setting, and what doesn't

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
| Your gateway's record of each request | Your gateway, in `FoundryGatewayRequests_CL` ([optional](#optional-send-your-gateways-records)) | No |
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

## Script reference

The parameters and outputs of each script and template are in the
[script reference](billing-audit-script-reference.md):

- [Deploy-FoundryBillingAudit.ps1](billing-audit-script-reference.md#deploy-foundrybillingauditps1)
- [Copy-FoundryBilledUsage.ps1](billing-audit-script-reference.md#copy-foundrybilledusageps1)
- [Export-FoundryTokenMetrics.ps1](billing-audit-script-reference.md#export-foundrytokenmetricsps1)
- [Invoke-BillingAuditDemo.ps1](billing-audit-script-reference.md#invoke-billingauditdemops1)
- [Build-GrafanaDashboard.ps1](billing-audit-script-reference.md#build-grafanadashboardps1)
- [main.bicep](billing-audit-script-reference.md#mainbicep)
- [grafana-dashboard.bicep](billing-audit-script-reference.md#grafana-dashboardbicep)

## Troubleshooting

| Symptom | Fix |
|---|---|
| The deploy script warns that no diagnostic setting sends `AzureOpenAIRequestUsage` for some resources | Turn on their diagnostic setting ([Step 2](#step-2-turn-on-foundrys-logs)) and run the same command again, or add `-LogsWorkspaceResourceId` to it. |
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
| The copy fails with *Token metrics not copied for: ...* | The copy identity needs Monitoring Reader on those Foundry resources: run the deploy command from [Step 3](#preview-then-deploy) again, with the same parameters, including `-CopyIdentityObjectId`. |
| The Claude (CCU) tab reads *No rate* for a model | Add the model to the **Claude list rates** parameter (and the dashboard's `rates` variable). |
| The Claude (CCU) tab reads *No deployment type* | The deployment was deleted before the first copy recorded its type. Enter `deployment=GlobalStandard` or `deployment=DataZoneStandard` in **Deployment types**. |
| The Claude (CCU) tab shows no token metrics | Check *Token metrics copied* in its status tiles, and that the copy ran after the Monitoring Reader roles applied (up to 30 minutes). |
| The dashboard with Grafana says *Failed to load dashboard* | The dashboard JSON is malformed, for example after a hand edit. Redeploy it from the repository with `-GrafanaDashboard`, or build and import it again ([Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana)); the repository's CI checks its structure. |
| An imported dashboard's link to the other dashboard doesn't open it | Each link uses the other dashboard's resource name and resource group. Import with **Title** set to the name the files were built with, or build them again with the right `-ResourceGroup`, `-GrafanaAuditDashboardName` and `-GrafanaDashboardName`, then import again. |
| Build-GrafanaDashboard.ps1 stops with *... takes full resource IDs* | Pass the resource ID, not the name. [Add the two dashboards with Grafana](#add-the-two-dashboards-with-grafana) shows how to find each value. |
| Dashboard panels show an access error or no data for one viewer | Its panels run as the viewer. For **Claude (CCU) billing audit**, give them [Log Analytics Reader](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac) (or Monitoring Reader, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name) on the audit workspace. For **Foundry billing audit: Azure OpenAI and other models**, also on every Foundry logs workspace ([roles](#roles-you-need)). |
| **Foundry resources in scope** says *No Foundry resources listed in this scope* (request-level dashboard) | The dashboard's **Foundry resources** list is empty. Causes: an empty selection, or the deployment's `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` filter leaves nothing; no read access to the Foundry resources (Azure Resource Graph lists only what the viewer can read, so workspace access alone shows none); or Resource Graph throttling the viewer (HTTP 429). The cost audit's panels then have nothing to assess, while **Copies of billed data from Cost Management** and the apim-request-id lookup keep their own scope. Fix: select **All** in **Foundry resources**; give Reader, or other read access, on the Foundry resources or a scope above them; deploy again if the filter or subscriptions are wrong; if Resource Graph is busy, reload in a minute ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#throttling)). The workbook can't reach this state: its **Foundry resources** parameter is required, so it asks for a value instead. |
| The request-level dashboard's **Foundry resources** list misses some resources | Azure Resource Graph lists only the resources the viewer can read: give Reader, or other read access, on the missing Foundry resources or a scope above them. If the viewer can read them, the deployment's subscriptions or its `-FoundryResourceId`, `-FoundryResourceGroup` or `-FoundryLocation` filter leave them out: deploy again with the right scope. |
| The dashboard's **Requests** row shows no requests | Read **Request window (UTC)**. A date that isn't valid, or a **Requests from (UTC)** that isn't before **Requests to (UTC)**, shows no requests and says why there: fix it, or clear both. Otherwise widen **Requests in**; the time range at the top doesn't apply to this row. |
| A redeployed dashboard still shows the old version | The Azure portal keeps the Grafana frame that's already open. Reload the portal page. |

## Remove everything

1. **If you used Azure Automation:**
   1. Under **Shared Resources** > **Schedules**, set the schedule's **Enabled** to **No**, then
      delete it. The portal deletes only disabled schedules.
   2. Delete the runbook.
   3. Remove the copy identity's role assignments before you delete the account: role assignments
      outlive a deleted identity and show as *Identity not found*
      ([Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations#maintenance)).
      It has Cost Management Reader on the subscriptions or a management group, Monitoring Metrics
      Publisher on the rule, and Monitoring Reader on the Foundry resources. In each subscription,
      list them, then remove each one by its `id`:

      ```powershell
      az role assignment list --subscription <subscription-id> --all --fill-principal-name false `
          --query "[?principalId=='<copy-identity-object-id>'].{role: roleDefinitionName, scope: scope, id: id}" -o table
      az role assignment delete --subscription <subscription-id> --ids <id-1> <id-2>
      ```

   4. Delete the Automation account, if you created it only for this.
2. **Remove the gateway's upload.** Stop it, and remove its role assignment on the rule.
3. **Delete the audit resources.** Delete the resource group if you created it only for the audit.
   Otherwise delete the workbook, both dashboards with Grafana (`foundry-billing-audit` and
   `claude-ccu-billing-audit`, or the names you gave them), if you deployed them, the data
   collection rule, the role assignments on the rule, and the workspace, or only the `_CL` tables
   if you used an existing workspace.
4. **Delete the diagnostic settings** you added to the Foundry resources in Step 2, if you added
   them only for the audit
   ([Learn](https://learn.microsoft.com/cli/azure/monitor/diagnostic-settings#az-monitor-diagnostic-settings-delete)):

   ```powershell
   az monitor diagnostic-settings delete --subscription <subscription-id> --resource <foundry-resource-id> --name <setting-name>
   ```

## Sources

- [Billing audit design](billing-audit.md), [user guide](billing-audit-user-guide.md), [script reference](billing-audit-script-reference.md) and [request-level metering guide](request-level-metering.md) in this repository
- [Steps to assign an Azure role, prerequisites](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-steps#step-4-check-your-prerequisites): giving a role needs `Microsoft.Authorization/roleAssignments/write` at its scope, as Role Based Access Control Administrator has (checked 2026-12-04)
- [Azure permissions for Microsoft.Resources](https://learn.microsoft.com/azure/role-based-access-control/permissions/management-and-governance#microsoftresources): `Microsoft.Resources/subscriptions/resourceGroups/write` creates a resource group (checked 2026-12-04)
- [Create a standalone Automation account, permissions](https://learn.microsoft.com/azure/automation/automation-create-standalone-account#permissions-required-to-create-an-automation-account): creating one needs permissions equivalent to Owner for `Microsoft.Automation` resources (checked 2026-12-04)
- [Use a system-assigned managed identity for an Automation account](https://learn.microsoft.com/azure/automation/enable-managed-identity-for-automation#verify-role-assignment-to-a-system-managed-identity): **Account Settings** > **Identity** (checked 2026-12-04)
- [Built-in monitoring roles](https://learn.microsoft.com/azure/azure-monitor/fundamentals/roles-permissions-security#built-in-monitoring-roles): Monitoring Contributor can create or modify monitoring settings, and is a superset of Monitoring Reader (checked 2026-12-04)
- [Create diagnostic settings at scale with Azure Policy](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings-policy): the identity that creates them needs a role such as Monitoring Contributor or Log Analytics Contributor (checked 2026-12-04)
- [Add or delete tables and columns, prerequisites](https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table#prerequisites): managing a table needs `Microsoft.OperationalInsights/workspaces/*`, as Log Analytics Contributor gives (checked 2026-12-04)
- [Register a resource provider](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types#register-resource-provider): the `/register/action` permission "is included in the Contributor and Owner roles" (checked 2026-12-04)
- [Understand and work with scopes, Azure RBAC scopes](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes#azure-rbac-scopes): Owner, Contributor, Reader, Cost Management Reader and Cost Management Contributor can all read cost data; Cost Management Reader is view-only (checked 2026-12-04)
- [az monitor diagnostic-settings delete](https://learn.microsoft.com/cli/azure/monitor/diagnostic-settings#az-monitor-diagnostic-settings-delete) (checked 2026-12-04)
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
- [Manage access to Log Analytics workspaces](https://learn.microsoft.com/azure/azure-monitor/logs/manage-access#azure-rbac): Log Analytics Reader can view and search all monitoring data; using a workspace as a diagnostic setting's destination needs `workspaces/read` and `workspaces/sharedKeys/action` on it (checked 2026-12-03 and 2026-12-04)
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
- *Live test*, 2026-12-04, of this guide's five steps, in a new resource group of a test subscription with 11 Foundry resources in four regions:
  - **Step 3:** the `az resource show` command returned the new Automation account's principal ID. The deploy script's
    `-WhatIf`, with `-CopyIdentityObjectId` and `-GrafanaDashboard`, listed the five tables, the rule, two role assignments
    on it and the workbook. The deployment created them and both dashboards, and gave the copy identity Monitoring Metrics
    Publisher on the rule and Monitoring Reader on the 11 Foundry resources. The Cost Management Reader command failed while
    the Azure CLI's default subscription was in another tenant, until it got `--subscription`; with it, the identity had
    exactly its three roles.
  - **Step 4:** the dry run and the real copy from a computer printed the lines shown, and the real copy wrote to all four
    tables. A runbook on a PowerShell 7.6 runtime environment ran the dry run as the managed identity about five minutes
    after the roles were given, then the real copy in 35 seconds, with the same row counts.
  - **Step 5:** the workbook's own **Copies of billed data from Cost Management** query listed both copies, newest first,
    and **Sources per Foundry resource** said **OK** for every resource with usage. All four tables held both runs' rows
    within about 10 minutes.
  - **Remove everything:** the `az role assignment list` and `delete --ids` commands removed the identity's 13 role
    assignments, and `az monitor diagnostic-settings delete` removed a test setting and left the resource's others. The
    resource group was then deleted.
  - *Not repeated:* the portal screens for the Automation account, the runtime environment, the runbook import and the
    schedule, tested on 2026-10-25. This test created the account, the runtime environment and the runbook with the
    Azure Resource Manager REST API instead.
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
