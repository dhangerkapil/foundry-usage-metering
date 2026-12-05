# Implementation guide: Foundry billing audit

The **Deploy to Azure** button deploys the Foundry billing audit into your Azure subscription: the
audit tables, the daily copy with every role it needs, and the workbook, the dashboards with
Grafana, or both. Work through the steps in order. The button is in step 4, after the checks that
let it succeed the first time. To read the audit once it's deployed, see the
[user guide](billing-audit-user-guide.md); for why it's built this way, the
[design document](billing-audit.md).

| Step | What you do | How long |
|---|---|---|
| [1. Check the prerequisites](#1-check-the-prerequisites) | Your Foundry resources, network access, cost data, and Foundry's logs if you audit Azure OpenAI per request | 10 minutes |
| [2. Check your roles](#2-check-your-roles) | **Owner**, or **Contributor** plus **Role Based Access Control Administrator**, on each subscription the audit touches | 5 minutes |
| [3. Choose new or existing resources](#3-choose-new-or-existing-resources) | A resource group, an audit workspace and an Automation account: new or existing | 5 minutes |
| [4. Deploy](#4-deploy) | Select **Deploy to Azure**, fill in the form, and select **Create** | 10 minutes, then about 2 minutes to deploy |
| [5. Check that it works](#5-check-that-it-works) | Open the workbook or the dashboards after the first copy | The first copy starts an hour after the deployment |
| [6. Give people access](#6-give-people-access) | Roles for the people who read the audit and run it | 5 minutes |

The deployment does the rest: the tables, the daily copy in Azure Automation, every role the copy
needs, and the views. The audit of Claude, billed in Claude Consumption Units (CCU), works from
there. The per-request audit of Azure OpenAI and the other models billed in tokens also needs
[Foundry's logs turned on](#turn-on-foundrys-logs).

**Optional:** [send your gateway's records](#optional-send-your-gateways-records), to check each
request and not just the daily totals.

**Reference:** [Copy every day](#copy-every-day), [Turn on Foundry's logs](#turn-on-foundrys-logs),
[What needs Foundry's diagnostic setting, and what doesn't](#what-needs-foundrys-diagnostic-setting-and-what-doesnt),
[Other ways to deploy](#other-ways-to-deploy), [Troubleshooting](#troubleshooting),
[Remove everything](#remove-everything), [Sources](#sources).

## 1. Check the prerequisites

| You need | Why | How to check |
|---|---|---|
| **Foundry resources** to audit | The audit reads them. It creates none, and changes nothing on them but one read role for the copy | Kind **AIServices** (Foundry) or **OpenAI** (Azure OpenAI), in any subscription and region of the Microsoft Entra tenant you deploy from. The form lists every one you can read |
| **A subscription and a resource group** for the audit | The data collection rule, the workbook and the dashboards go there, and a new workspace and Automation account if you choose them | A new resource group is simplest. An existing one works too: the deployment adds to it and removes nothing |
| **A region** | For a new workspace, a new Automation account and the dashboards | The form offers only regions where Automation, dashboards with Grafana, Log Analytics workspaces and data collection rules are all available. The copy runs on an Automation runtime environment, which every public region has except Brazil Southeast ([Learn](https://learn.microsoft.com/azure/automation/manage-runtime-environment#prerequisites)) |
| **Network access for the copy** | The copy runs as an Azure Automation cloud job. It calls Azure Resource Manager and Cost Management (`management.azure.com`), the data collection rule's ingestion endpoint (`*.ingest.monitor.azure.com`) and Anthropic's pricing page (`platform.claude.com`). It doesn't call the Foundry resources' own endpoints, so Foundry resources behind private endpoints are fine | **An existing Automation account** needs public network access: with it off, an account runs jobs only on Hybrid Runbook Workers, not in the cloud ([Learn](https://learn.microsoft.com/azure/automation/how-to/private-link-security#hybrid-runbook-worker-scenario)). The form lists only accounts that have it. **An existing audit workspace** must accept rows through the rule's own ingestion endpoint: a workspace reached through private link needs a data collection endpoint instead ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#endpoint)), which this deployment doesn't create. For such a workspace, choose a new one |
| **Cost data you can read** | The copy reads billed usage from Cost Management | On an Enterprise Agreement, the enterprise administrator must let account owners view charges ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/assign-access-acm-data#enable-access-to-costs-in-the-azure-portal)) |
| **Azure Policy** that allows the deployment | A policy can deny what the deployment creates, or require tags | It creates an Automation account with public network access on and local authentication off, a data collection rule, a workbook, two dashboards and, if you choose, a workspace. If policy requires tags, fill in the form's **Tags** tab; if it denies one of these, ask for an exemption first |
| **Resource providers** | The first deployment in a subscription registers the providers it uses | Azure "automatically registers the resource providers defined in the template", with the `/register/action` permission, which "is included in the Contributor and Owner roles" ([Learn](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types#register-resource-provider)) |
| **Foundry's diagnostic logs**, only for the request-level audit | The audit of Azure OpenAI and the other models billed in tokens compares each logged request with the bill | A diagnostic setting on each Foundry resource that sends **Azure OpenAI Request Usage** and **Request and Response Logs** to a Log Analytics workspace, as in Microsoft's [Enable diagnostic logging for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging). Logs can take up to two hours to appear. Steps: [Turn on Foundry's logs](#turn-on-foundrys-logs). The Claude (CCU) audit doesn't need them |

## 2. Check your roles

### To deploy

| Where | Role you need | Why |
|---|---|---|
| The subscription you deploy to | **Owner**, or **Contributor** plus **Role Based Access Control Administrator** | The deployment creates resources there, deploys at the subscription, and gives the copy identity Cost Management Reader on the subscription and Monitoring Metrics Publisher on the data collection rule |
| Each other subscription with a Foundry resource you select | **Owner**, or **Contributor** plus **Role Based Access Control Administrator** | It gives the copy identity Cost Management Reader on the subscription and Monitoring Reader on each selected resource, each through a deployment there |
| The resource group of an existing workspace in another subscription | **Contributor** or **Log Analytics Contributor** | It adds the six tables through a deployment in that resource group |
| The resource group of an existing Automation account in another subscription | **Contributor** or **Automation Contributor** | It adds the runtime environment, the runbook and the schedules through a deployment in that resource group |

User Access Administrator works in place of Role Based Access Control Administrator. An existing
workspace or Automation account in the subscription you deploy to needs nothing more: your role on
the subscription covers it.

Why at the subscription, and not only the resource group:

| The deployment | Needs | Which roles have it |
|---|---|---|
| Creates the resource group, if you create a new one, and deploys into it | `Microsoft.Resources/subscriptions/resourceGroups/write` and `Microsoft.Resources/deployments/*` ([Learn](https://learn.microsoft.com/azure/azure-resource-manager/templates/deploy-to-azure-button#required-permissions)) | Owner, Contributor |
| Gives the copy identity **Cost Management Reader** on each subscription, through a deployment at that subscription | `Microsoft.Authorization/roleAssignments/write` at the subscription ([Learn](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-steps#step-4-check-your-prerequisites)), and `Microsoft.Resources/deployments/*` there | Owner; or Contributor plus Role Based Access Control Administrator |
| Gives the copy identity **Monitoring Reader** on each Foundry resource, through a deployment in the resource's group | The same two, on the Foundry resource and its resource group | Owner; or Contributor plus Role Based Access Control Administrator |
| Adds the tables to an existing workspace, or the runbook to an existing Automation account, through a deployment in its resource group | `Microsoft.Resources/deployments/*`, and write access to the workspace or the account | Owner, Contributor; **Log Analytics Contributor** has `Microsoft.OperationalInsights/*` ([Learn](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/monitor#log-analytics-contributor)), **Automation Contributor** `Microsoft.Automation/automationAccounts/*` ([Learn](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/management-and-governance#automation-contributor)), and both `Microsoft.Resources/deployments/*` |
| Registers resource providers, the first time | `/register/action` ([Learn](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types#register-resource-provider)) | Owner, Contributor |

**Before you start:**

- **Activate eligible roles.** If a role is eligible in Privileged Identity Management rather than
  active, it "requires a user to perform one or more actions to use the role"
  ([Learn](https://learn.microsoft.com/azure/role-based-access-control/pim-integration#pim-functionality)):
  activate it under **My roles** in Privileged Identity Management
  ([Learn](https://learn.microsoft.com/entra/id-governance/privileged-identity-management/pim-resource-roles-activate-your-roles#activate-a-role-in-the-microsoft-entra-admin-center))
  before you open the form.
- **Check conditions on Role Based Access Control Administrator.** An assignment of it can be
  constrained to assigning only some roles
  ([Learn](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-overview#ways-to-constrain-role-assignments)).
  Yours must allow **Monitoring Metrics Publisher**, **Cost Management Reader** and **Monitoring
  Reader**. The checks below can't see conditions.
- New role assignments take up to 30 minutes to apply
  ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr)),
  which is why the first copy waits an hour.

### How to check

Check each subscription in the table above, in one of three ways:

- **The form** checks the subscription you deploy to. Its **Basics** tab reads your effective
  permissions there and shows **Access check: Passed**, or what's missing. It checks only that
  subscription: the **Foundry resources** tab warns when you select resources in others.
- **The portal:** open the subscription, then **Access control (IAM)** > **View my access**. It
  "lists your access at this scope and inherited to this scope"
  ([Learn](https://learn.microsoft.com/azure/role-based-access-control/check-access#step-2-check-your-access)).
- **Cloud Shell (PowerShell),** for several subscriptions at once. This asks Azure Resource Manager
  for your effective permissions on each subscription, as the form does, and tests the actions the
  deployment needs:

  ```powershell
  $subscriptions = '<deploy-subscription-id>', '<other-foundry-subscription-id>'
  function Test-Action($permissions, [string] $action) {
      foreach ($p in $permissions) {
          $allowed = @($p.actions | Where-Object { $action -like $_ }).Count
          $denied = @($p.notActions | Where-Object { $action -like $_ }).Count
          if ($allowed -and -not $denied) { return $true }
      }
      $false
  }
  $create = 'Microsoft.Resources/subscriptions/resourceGroups/write', 'Microsoft.Automation/automationAccounts/write',
      'Microsoft.OperationalInsights/workspaces/write', 'Microsoft.Insights/dataCollectionRules/write',
      'Microsoft.Insights/workbooks/write', 'Microsoft.Dashboard/dashboards/write'
  foreach ($s in $subscriptions) {
      $permissions = (az rest --method get --url "https://management.azure.com/subscriptions/$s/providers/Microsoft.Authorization/permissions?api-version=2022-04-01" | ConvertFrom-Json).value
      [pscustomobject]@{
          Subscription    = $s
          Deploy          = Test-Action $permissions 'Microsoft.Resources/deployments/write'
          AssignRoles     = Test-Action $permissions 'Microsoft.Authorization/roleAssignments/write'
          CreateResources = -not ($create | Where-Object { -not (Test-Action $permissions $_) })
      }
  }
  ```

  Every subscription needs **Deploy** and **AssignRoles**; the one you deploy to also needs
  **CreateResources**.

Neither the form nor the script sees conditions on role assignments, or deny assignments: the
permissions API returns only actions and not-actions
([Learn](https://learn.microsoft.com/rest/api/authorization/permissions/list-for-resource-group?view=rest-authorization-2022-04-01#permission)).

### What the copy identity gets

The daily copy runs as the Automation account's system-assigned managed identity, in a new account
or the existing one you choose. The deployment gives it these roles, and nothing broader:

| Role | Scope | For |
|---|---|---|
| **Monitoring Metrics Publisher** | The data collection rule | Writing rows into the audit tables ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr)) |
| **Cost Management Reader** | Each subscription with a selected Foundry resource, and the subscription you deploy to | Reading billed usage. It's view-only ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes#azure-rbac-scopes)) |
| **Monitoring Reader** | Each selected Foundry resource | Reading its token metrics and deployments. Only on the resource, because on a subscription it would also let the identity query every workspace there |

The copy reads every subscription its identity can see (`-SubscriptionId *`), so the roles decide
what it copies: the bill of every Foundry resource in a subscription with Cost Management Reader,
and the token metrics and deployments of each resource with Monitoring Reader. Claude billed on a
Foundry resource you didn't select is copied too, but without its tokens it can't be compared, so
the job warns about it and the Claude (CCU) tab leaves it out unless you select it. The
subscription you deploy to gets Cost Management Reader too: the identity's role on the data
collection rule makes it visible, and the copy would otherwise warn every day that it can't read
its cost. With an existing Automation account, roles its identity already has on other
subscriptions widen what the copy reads in the same way.

**Your gateway's identity**, if it sends records: **Monitoring Metrics Publisher** on the data
collection rule. Enter its object ID on the form ([details](#optional-send-your-gateways-records)).

## 3. Choose new or existing resources

Most teams already have a Log Analytics workspace, and some an Automation account. The form lets you
use them, or create new ones:

| Resource | Choices on the form | What the deployment does |
|---|---|---|
| Resource group | New or existing | Deploys into it. A new one holds only the audit, which makes it easy to remove |
| Audit workspace | **Existing** (the default) or new | **Existing:** adds the six tables and changes none of the workspace's settings; the data collection rule and the workbook go in its region. **New:** `law-foundry-billing-audit`, in the resource group and region you choose |
| Automation account | **New** (the default) or existing | **New:** an account with a system-assigned managed identity, local authentication off, and only the audit's runbook. **Existing:** adds the runtime environment `PowerShell-76-billing-audit`, the runbook `Copy-FoundryBilledUsage` and two schedules, gives the account's identity the copy's three roles, and changes nothing else on the account |
| Foundry resources | Existing only | Gives the copy identity Monitoring Reader on each one, and changes nothing else |
| Workspaces with Foundry's logs | Existing only, optional | Only reads them |
| Data collection rule, workbook, dashboards | Always created, and updated by each later deployment | `dcr-foundry-billing-audit`, **Foundry billing audit**, and the two dashboards |

**Which workspace:** any workspace you can read, in any resource group, subscription or region of
the tenant, if it accepts rows through the rule's ingestion endpoint
([prerequisites](#1-check-the-prerequisites)). In our largest test, with 11 Foundry resources, each
copy wrote about 2,100 rows. A new workspace keeps the audit's data and retention apart from
everything else.

**Which Automation account:** a new one is the default, because the copy identity's roles then stay
with the audit. Every runbook in an account can use its system-assigned managed identity, so in a
shared account each runbook could also read your bills and your Foundry resources' metrics, and
write rows into the audit's tables, which would change what the audit reports. Choose an existing
account only if it runs runbooks you trust. It needs a system-assigned managed identity and public
network access, and can't be in Brazil Southeast; the form lists only accounts that qualify. We
rejected making an existing account the default: it saves one resource, but hands the audit's roles
to runbooks the audit doesn't control.

**One Automation account runs one audit.** The copy reads everything its identity can see, so two
audits in one account would each copy the other's bills and metrics into their own workspace; and
the second audit's daily copy would keep the first one's settings. So the form leaves out accounts
that already run the billing audit of another resource group: the audit's runbook records its
resource group in its description. For one audit per geography, give each its own account. The
command line doesn't check this.

**In another subscription:** an existing workspace or Automation account can be in any subscription
of the tenant, with the roles in [To deploy](#to-deploy). *Not tested:* our test tenants each have
one subscription, so we tested both in another resource group and region, not another subscription.

**Cost:** the audit's running cost is the data in the workspace
([Log Analytics pricing](https://azure.microsoft.com/pricing/details/monitor/)) and the daily
copy's job minutes ([Automation pricing](https://azure.microsoft.com/pricing/details/automation/)).
In our tests a copy took 1 to 11 minutes, longer when Cost Management throttled it. Dashboards with
Grafana have no cost of their own
([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview)).

## 4. Deploy

With the checks done, select **Deploy to Azure**:

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fdhangerkapil%2Ffoundry-usage-metering%2Fmain%2Fbilling-audit%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fdhangerkapil%2Ffoundry-usage-metering%2Fmain%2Fbilling-audit%2FcreateUiDefinition.json)

It opens a form in the Azure portal for [azuredeploy.json](../billing-audit/azuredeploy.json), built
from [azuredeploy.bicep](../billing-audit/azuredeploy.bicep), with
[createUiDefinition.json](../billing-audit/createUiDefinition.json) as its form
([how the button works](https://learn.microsoft.com/azure/azure-resource-manager/templates/deploy-to-azure-button)).

- **If you have more than one directory,** switch to the one with your Foundry resources first
  (**Settings** > **Directories + subscriptions**). The form lists resources only from the directory
  you're in.
- **The portal asks "Do you trust the authors code?"** Select **Yes, I trust the authors**. The
  form's code lists your Foundry resources, workspaces and Automation accounts from Azure Resource
  Graph, and reads your permissions, as you, in your browser. With **No**, the lists stay empty.

### Fill in the form

| Tab | Field | What to choose |
|---|---|---|
| Basics | **Subscription**, **Resource group** | Where the audit goes: **Create new**, for example `rg-foundry-billing-audit`, or an existing resource group. |
| Basics | **Region** | Region of a new workspace, a new Automation account and the dashboards. With an existing resource group, the portal uses the group's region. |
| Basics | **Access check** | Read it. **Passed** means your roles on this subscription let you create resources and assign roles; otherwise it says what's missing ([How to check](#how-to-check)). |
| Basics | **Views** | **Workbook and dashboards**, **Workbook only**, or **Dashboards with Grafana only**. Each deploys the same tables and daily copy. The workbook has the most detail; the dashboards suit a team that already uses Grafana. |
| Foundry resources | **Foundry resources to audit** | **Select all**, or the resources to audit. The list has every Foundry resource (kinds AIServices and OpenAI) you can read in this directory, with its resource group, region and subscription. If you select one in another subscription, a warning reminds you of the roles you need there. |
| Audit workspace | **Audit workspace** | **Use an existing workspace** (the default), then choose it under **Existing workspace**: the list shows each workspace's resource group, region and subscription. Or **Create a new workspace**, named `law-foundry-billing-audit` by default. When you deploy again, choose the workspace the audit already uses: **Deploying again** names it if you choose another ([why](#copy-every-day)). |
| Foundry logs | **Workspaces with Foundry's logs** | Optional. The workspaces that receive the Foundry resources' diagnostic logs: on each Foundry resource, **Monitoring** > **Diagnostic settings**. Only the request-level audit uses them ([what needs them](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)). Left empty, the workbook and dashboard start with the audit workspace, and you can choose them there later. |
| Daily copy | **Automation account** | **Create a new Automation account** (the default), or **Use an existing Automation account** and choose it under **Existing Automation account** ([which to choose](#3-choose-new-or-existing-resources)). When you deploy again, choose the account the audit already runs in: **Deploying again** names it if you choose another, and the list marks it *runs this audit*. |
| Daily copy | **Daily copy at** | The UTC hour of the daily copy. Keep 06:00 or later: Cost Management usually has the previous day within 8 to 24 hours ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention)). |
| Daily copy | **Other identities that upload rows** | Optional. Object IDs of service principals that write rows too, such as your API gateway's managed identity. |
| Tags | | Tags for each resource type, if your organization requires them. With an existing Automation account, its tags go on the runtime environment and the runbook, not on the account. |

Select **Review + create**, check the summary, and select **Create** once the portal has validated
the template. The deployment takes about two minutes.

### What it deploys

| Resource | Name | Where | For |
|---|---|---|---|
| Log Analytics workspace, if you chose a new one | `law-foundry-billing-audit` | The resource group and the form's region | The audit tables |
| Six tables in the audit workspace | `FoundryBilledUsage_CL`, `FoundryClaudeBilledUsage_CL`, `FoundryTokenMetrics_CL`, `FoundryDeployments_CL`, `FoundryClaudeRates_CL`, `FoundryGatewayRequests_CL` | The audit workspace | Billed usage, Claude's billed CCU, token metrics, deployments, Anthropic's list rates, and your gateway's records ([details](billing-audit-script-reference.md#the-audit-tables)) |
| Data collection rule | `dcr-foundry-billing-audit` | The resource group, in the workspace's region, as a rule must be ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#data-collection-rule)) | Accepts the rows, through the Logs Ingestion API |
| Automation account, if you chose a new one, with a system-assigned managed identity | `aa-foundry-billing-audit-` and a suffix: Automation account names are unique in a subscription | The resource group and the form's region | Runs the daily copy |
| Runtime environment and runbook | `PowerShell-76-billing-audit` (PowerShell 7.6, no modules) and `Copy-FoundryBilledUsage` | The Automation account, new or existing | [Copy-FoundryBilledUsage.ps1](../billing-audit/Copy-FoundryBilledUsage.ps1), downloaded from this repository, the same version as the template. The runtime environment has its own name so an existing account's environments, and the runbooks that use them, stay as they are |
| Two schedules | `foundry-billing-audit-daily`, and `foundry-billing-audit-first-copy-` and a suffix | The Automation account | Every day at the hour you chose, and once an hour after this deployment |
| Workbook, unless **Views** is dashboards only | **Foundry billing audit** | The resource group, in the workspace's region | Opens with your subscriptions, workspaces and Foundry resources selected |
| Two dashboards with Grafana, unless **Views** is workbook only | `foundry-billing-audit` and `claude-ccu-billing-audit` | The resource group and the form's region | **Foundry billing audit: Azure OpenAI and other models** and **Claude (CCU) billing audit**. Each links to the other and to the workbook |
| Role assignments | | | The [copy identity's roles](#what-the-copy-identity-gets) |

It doesn't turn on Foundry's diagnostic settings, change an existing workspace's or Automation
account's settings, or change the Foundry resources beyond the role assignments on them.

### From the command line

The same template deploys with the Azure CLI. Put the Foundry resource IDs, and any existing
workspace or Automation account, in a parameters file:

```powershell
az group create --subscription <subscription-id> --name rg-foundry-billing-audit --location eastus2
az deployment group create --subscription <subscription-id> --resource-group rg-foundry-billing-audit `
    --template-uri https://raw.githubusercontent.com/dhangerkapil/foundry-usage-metering/main/billing-audit/azuredeploy.json `
    --parameters '@audit.parameters.json'
```

```json
{
  "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "foundryResourceIds": { "value": [ "/subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.CognitiveServices/accounts/<name>" ] },
    "logsWorkspaceResourceIds": { "value": [ "/subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>" ] },
    "existingWorkspaceResourceId": { "value": "/subscriptions/<subscription-id>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<name>" },
    "existingAutomationAccountResourceId": { "value": "" },
    "views": { "value": "Both" }
  }
}
```

Leave `existingWorkspaceResourceId` or `existingAutomationAccountResourceId` empty, or out, to
create a new one. Use an existing Automation account for one audit only: the form checks this, the
command line doesn't ([why](#3-choose-new-or-existing-resources)). Every parameter is in the
[script reference](billing-audit-script-reference.md#azuredeploybicep). Deploy from
`--template-uri`, not a local file: the Automation account downloads the copy script from next to
the template, so a local file falls back to the version on `main`.

## 5. Check that it works

1. **The deployment's outputs.** On the deployment page, select **Outputs**: `workbookUrl`,
   `auditDashboardUrl`, `claudeDashboardUrl`, `automationAccountResourceId`, and `firstCopyUtc`,
   when the first copy runs.
2. **The first copy.** After `firstCopyUtc`, open the Automation account > **Process Automation**
   > **Jobs**. The job's status is **Completed**, and its **Output** ends with one line per table,
   for example `Sent 149 rows to Custom-FoundryBilledUsage.` and
   `Sent 27 rows to Custom-FoundryClaudeRates (FoundryClaudeRates_CL).`
3. **The rows.** The first rows in a new table took about 20 minutes to appear in our tests, so
   give them up to 30 minutes after the job.
4. **The workbook** (`workbookUrl`, or **Monitor** > **Workbooks** > **Foundry billing audit**):
   - **Data checks** > **Copies of billed data from Cost Management** lists the copy.
   - **Claude (CCU)**: the status tiles show **Token metrics copied** as *Complete* and
     **Anthropic list rates** as **Live**. In a new audit, **Claude's bill copied** reads
     *Incomplete* for a period that starts before the first day of last month: the first copy reads
     the bill from that day on. Choose a shorter period, or copy the earlier days once by starting
     the runbook with **From** set to the first day you need
     ([parameters](billing-audit-script-reference.md#copy-foundrybilledusageps1)).
   - **Audit summary** fills in if the Foundry logs are on. *Billed but no Foundry logs* in
     **Data checks** means they aren't, or go to a workspace that isn't selected: see
     [Turn on Foundry's logs](#turn-on-foundrys-logs).
5. **The dashboards:** open each from its output, or from **Azure Monitor** > **Dashboards with
   Grafana**. The link at the top of each opens the other.

**To copy now** rather than wait: open the Automation account > **Runbooks** >
**Copy-FoundryBilledUsage** > **Start**, with **SubscriptionId** `*` and the
`dataCollectionRuleImmutableId` and `logsIngestionEndpoint` outputs. This needs **Automation
Operator** on the account, or a role above it ([step 6](#to-run-and-maintain-it)). Role assignments
can take up to 30 minutes to apply, so a copy started right after the deployment can fail with
HTTP 403; start it again later.

Billing arrives a day late, so today's and yesterday's usage isn't in the audit yet. To read the
audit, follow the [user guide](billing-audit-user-guide.md).

## 6. Give people access

The deployment gives roles only to the copy identity. Give the people who use the audit their own,
preferably through groups rather than individual users
([Learn](https://learn.microsoft.com/azure/role-based-access-control/best-practices#assign-roles-to-groups-not-users)).

### To read the audit

| To | Role | Scope |
|---|---|---|
| Open the workbook | **Workbook Reader**, or Reader | The workbook ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control)) |
| Run the workbook's queries | **Log Analytics Reader** | The audit workspace and every Foundry logs workspace ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required)). The Claude (CCU) tab reads only the audit workspace |
| See every Foundry resource in the workbook's lists and in the request-level dashboard's **Foundry resources** list | **Reader**, or other read access | The Foundry resources, or a scope above them. Azure Resource Graph returns only the resources the viewer can read, without saying when a list is partial ([Learn](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph)) |
| Open a dashboard with Grafana | **Reader** | The dashboard ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |
| Run the panels of **Foundry billing audit: Azure OpenAI and other models** | **Log Analytics Reader**, or Monitoring Reader, which the [dashboards-with-Grafana sharing steps](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards) name | The audit workspace and every Foundry logs workspace. Its panels run as the viewer |
| Run the panels of **Claude (CCU) billing audit** | **Log Analytics Reader**, or Monitoring Reader | The audit workspace |

### To run and maintain it

| To | Role | Scope |
|---|---|---|
| Start the copy now, read its jobs and output, and change its schedules | **Automation Operator** | The Automation account. It can "view runbook name and properties and ... create and manage jobs for all runbooks in an Automation account" ([Learn](https://learn.microsoft.com/azure/automation/automation-role-based-access-control#roles-in-automation-accounts)), and its actions include job output and schedules ([Learn](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/management-and-governance#automation-operator)) |
| Change the runbook or its runtime environment by hand | **Automation Contributor** | The Automation account ([Learn](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/management-and-governance#automation-contributor)). The next deployment puts back the template's version |
| Save a copy of the workbook | **Workbook Contributor** | The target resource group ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control)) |
| Edit a dashboard, for example a variable | **Contributor** | The dashboard ([Learn](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards)) |
| Deploy again: update the audit, add Foundry resources, or change the hour | The roles in [To deploy](#to-deploy) | |
| Send your gateway's records | **Monitoring Metrics Publisher**, for the gateway's identity | The data collection rule ([details](#optional-send-your-gateways-records)) |

### How to give a role

- **In the portal:** open the resource or resource group, then **Access control (IAM)** > **Add** >
  **Add role assignment**. Choose the role, then **Next**, then the group, then **Review + assign**.
- **With the Azure CLI,** for example Log Analytics Reader on the audit workspace, from the
  deployment output `auditWorkspaceResourceId`:

  ```powershell
  az role assignment create --assignee-object-id <group-object-id> --assignee-principal-type Group `
      --role "Log Analytics Reader" --scope <audit-workspace-resource-id>
  ```

## Copy every day

Every day at the hour you chose, the runbook copies into the audit workspace:

- **Billed usage** of every Foundry resource, from Cost Management, for the first day of last month
  through yesterday (UTC): the open month can change until the invoice closes, so each run reads it
  again. Cost Management has no regions, so one query per subscription covers them all.
- **Claude's billed CCU** per day, deployment, model and usage type. The script checks that its
  per-deployment split adds up to Cost Management's totals, and writes nothing for a subscription
  where it doesn't.
- **Azure Monitor's daily token totals** per Foundry resource, deployment and model, for the last 93
  days, which is how long Azure Monitor keeps them
  ([Learn](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics#retention-of-metrics)).
  The tables keep them for 400 days.
- **Each deployment's model, version and type**, so a deleted deployment keeps its type.
- **Anthropic's list rates**, read from Anthropic's pricing page and checked. If the page can't be
  read or has changed shape, the run writes a *Failed* check and no rates, and the audit keeps the
  rates it read before ([how the rates are used](claude-ccu-audit.md#anthropics-list-rates)).

The workbook uses the newest copy of each day and ignores earlier ones, so a late day is picked up
by the next run. Each copy also writes one `(copy coverage)` row per day, so a day with no usage
still counts as copied.

**To change the hour,** deploy again with the new hour on the form's **Daily copy** tab. Each
deployment sets the daily schedule to its hour, starting the next day, and runs one copy an hour
after it, so no day is missed. A change you make to the schedule in the Automation account lasts
until the next deployment.

**To audit more Foundry resources or subscriptions, or to update the audit to a new version,** deploy
again into the same resource group, with the new selection. It brings the tables, the workbook, the
dashboards and the copy script to the template's version, adds the roles for new resources, and
runs one copy an hour later. A changed workbook or dashboard is overwritten, so save your own
version as a copy first. Unselecting a resource doesn't remove its roles: to stop copying its token
metrics and deployments, remove the copy identity's Monitoring Reader on it. Its bill is copied while
the identity has Cost Management Reader on its subscription.

**When you deploy again, choose the same audit workspace and Automation account** as the first time:
the form starts from its defaults every time. If you choose others, the form says, under
**Deploying again**, which ones this resource group's audit uses:

- **Another workspace in the same region** moves the audit there: the daily copy writes to it from
  then on, and the rows copied before stay in the first workspace.
- **A workspace in another region** makes the deployment fail with *InvalidResourceLocation*: the
  data collection rule and the workbook stay in the region of the first workspace. To audit in
  another region, deploy into a new resource group, then remove the old audit
  ([Remove everything](#remove-everything)).
- **Another Automation account** adds a second daily copy. The first account's copy keeps running,
  with its identity's roles, until you remove it from that account
  ([Remove everything](#remove-everything), steps 1 and 3).

**The copy script** is [Copy-FoundryBilledUsage.ps1](../billing-audit/Copy-FoundryBilledUsage.ps1);
to read what runs, open the runbook in the Automation account. It needs outbound HTTPS to Azure's
management and monitoring endpoints and to `platform.claude.com`. Its parameters are in the
[script reference](billing-audit-script-reference.md#copy-foundrybilledusageps1).

## Turn on Foundry's logs

The audit of Azure OpenAI and the other models billed in tokens compares Foundry's per-request logs
with the bill. Each Foundry resource it audits needs a diagnostic setting that sends two log
categories to a Log Analytics workspace: **Azure OpenAI Request Usage** (`AzureOpenAIRequestUsage`)
and **Request and Response Logs** (`RequestResponse`). The Claude (CCU) audit doesn't use these
logs, so skip this if you audit only Claude
([what needs the setting](#what-needs-foundrys-diagnostic-setting-and-what-doesnt)).

Microsoft's own steps are in
[Enable diagnostic logging for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#enable-diagnostic-log-collection).
They select four categories, "Audit Logs, Request and Response Logs, Azure OpenAI Request Usage, and
AllMetrics", and send them to a storage account and a workspace. The audit needs only the two above,
in a workspace: it doesn't read **Audit Logs**, and it reads the metrics from Azure Monitor directly,
so sending **AllMetrics** too only adds ingestion cost. The same page documents the fields of
`AzureOpenAIRequestUsage` that the audit reads
([Learn](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#azure-openai-request-usage-fields)).

For each Foundry resource, in the Azure portal:

1. Open the resource, then select **Monitoring** > **Diagnostic settings** > **+ Add diagnostic setting**.
2. Enter a name, for example `foundry-billing-audit`.
3. Under **Logs**, select **Azure OpenAI Request Usage** and **Request and Response Logs**. Leave
   **AllMetrics** clear.
4. Under **Destination details**, select **Send to Log Analytics workspace** and a workspace. All
   the resources can use one workspace, or one per region: the audit reads several.
5. Select **Save**.

You need **Monitoring Contributor** on the resources and the workspace for this
([Learn](https://learn.microsoft.com/azure/azure-monitor/fundamentals/roles-permissions-security#built-in-monitoring-roles)).
For many resources, use the command in the
[request-level metering guide](request-level-metering.md#step-3-turn-on-the-diagnostic-setting), or
Azure Policy ([Learn](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings-policy)).
Collecting logs in a workspace has a cost that depends on their volume
([Learn](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs)).

Then select those workspaces in the workbook's **Foundry logs workspaces**, or deploy again with
them selected on the form's **Foundry logs** tab. **Check it** after some traffic: "It can take up
to two hours before logging data is available to query and analyze"
([Learn](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#enable-diagnostic-log-collection)).
Run this query in the workspace, under **Logs**:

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

## What needs Foundry's diagnostic setting, and what doesn't

Foundry produces two kinds of monitoring data, and they reach Azure Monitor differently:

- **Resource logs:** one row per request. Foundry generates them, but you must route them to a Log
  Analytics workspace with a diagnostic setting before you can keep or query them
  ([Learn](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs)).
  The audit reads two categories, both in the `AzureDiagnostics` table
  ([Learn](https://learn.microsoft.com/azure/foundry/openai/monitor-openai-reference#resource-logs)):
  - `AzureOpenAIRequestUsage` (**Azure OpenAI Request Usage**), for OpenAI models and model-router.
    Learn documents its fields: each token count is "a JSON array of integers ... or null",
    `cacheWriteTokens` is the 30-minute cache write and `cacheWriteTokens12h` the 12-hour one, with
    separate long-context fields
    ([Learn](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#azure-openai-request-usage-fields));
  - `RequestResponse` (**Request and Response Logs**), for the other models billed in tokens, such
    as Grok, DeepSeek, Llama, Mistral and Cohere
    ([why each](billing-audit.md#choose-the-log-source-per-model-and-drop-microsofts-internal-copies)).
    Learn lists its `promptTokens`, `completionTokens`, `modelName` and `modelDeploymentName`
    ([Learn](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging#per-request-token-usage-in-diagnostic-logs)).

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
| Anthropic's list rates | Anthropic's pricing page, read daily to `FoundryClaudeRates_CL` | No |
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
only `FoundryClaudeBilledUsage_CL`, `FoundryTokenMetrics_CL`, `FoundryDeployments_CL` and
`FoundryClaudeRates_CL` in the audit workspace; even its **Foundry resources** list is a query on that copied data.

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

**If you audit only Claude,** you can skip the diagnostic setting, and leave the form's **Foundry
logs** empty: **Foundry logs workspaces** then starts as the audit workspace. The request-level
tabs and dashboard then have no logs to compare with the bill. (The deploy script warns
*No diagnostic setting sends AzureOpenAIRequestUsage to a workspace for: ...* in that case.)

**Cost:** collecting data in a Log Analytics workspace has a cost, which depends on how much the
diagnostic setting sends, so Learn recommends collecting only the categories you need
([Foundry Models](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#configure-diagnostic-settings),
[diagnostic settings](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs)).
The audit uses `AzureOpenAIRequestUsage` for OpenAI models and model-router, and `RequestResponse`
for the other models billed in tokens.

## Optional: send your gateway's records

This is optional. It's what lets you check each request, not just the daily totals.

**Without gateway records:**

- The workbook still audits Foundry's logs against the bill.
- On the **Requests** tab, every call shows as *Not in gateway*.

### 1. Give the gateway's identity the upload role

Use one of these two ways:

- **The form:** deploy again, with the gateway identity's object ID under **Daily copy** >
  **Other identities that upload rows**.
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

Skip this section if the button deployed what you need.

### The deploy script

[Deploy-FoundryBillingAudit.ps1](../billing-audit/Deploy-FoundryBillingAudit.ps1) deploys the same
tables, rule, workbook and dashboards from your computer, with PowerShell 7 and the Azure CLI. It
finds the Foundry resources by subscription, resource group or region, and the workspaces that
receive their logs from their diagnostic settings, which the form can't read. It doesn't create the
Automation account: you create it, give its identity Cost Management Reader, and schedule the copy
yourself ([steps](billing-audit-script-reference.md#schedule-the-copy-yourself)). Preview first
with `-WhatIf`; it changes nothing:

```powershell
./billing-audit/Deploy-FoundryBillingAudit.ps1 -SubscriptionId <subscription-id> -ResourceGroup rg-foundry-billing-audit `
    -Location eastus2 -FoundrySubscriptionId '*' -GrafanaDashboard -WhatIf
```

Every parameter is in the [script reference](billing-audit-script-reference.md#deploy-foundrybillingauditps1).
Use one way per audit: the button and the script each create their own copy schedule, so mixing
them in one resource group copies twice.

### Your own pipeline

Deploy [azuredeploy.bicep](../billing-audit/azuredeploy.bicep) for the whole audit, or
[main.bicep](../billing-audit/main.bicep) for the tables, the rule and the workbook only
([parameters](billing-audit-script-reference.md#mainbicep)). After changing either template, the
workbook or a dashboard, rebuild `azuredeploy.json` with
[Build-AzureDeploy.ps1](billing-audit-script-reference.md#build-azuredeployps1); the repository's
CI fails when it's out of date.

### Add the two dashboards with Grafana

- **Deployed with the button and Workbook only:** deploy again with **Workbook and dashboards**.
- **Deployed with the deploy script:** run it again with the same parameters and
  `-GrafanaDashboard`, or build the two files and import them by hand
  ([steps](billing-audit-script-reference.md#import-the-dashboards-by-hand)).

The dashboard JSON in the repository has placeholders for the workspaces, the Foundry resources and
the links, so it can't be imported as it is.

## Troubleshooting

| Symptom | Fix |
|---|---|
| The form's **Foundry resources** list is empty | Switch the portal to the directory that holds your Foundry resources, and check that you can read them. If you selected **No, I don't trust the authors**, open the button again and select **Yes**. |
| The form's **Existing Automation account** list is empty, or misses an account | It lists only accounts you can read that have a system-assigned managed identity and public network access, outside Brazil Southeast: the copy runs as that identity, in a cloud job ([prerequisites](#1-check-the-prerequisites)). It also leaves out accounts that already run the billing audit of another resource group: one account runs one audit ([why](#3-choose-new-or-existing-resources)). If that audit was removed but its runbook wasn't, delete the runbook and schedules from the account ([Remove everything](#remove-everything), step 3). Turn on the account's system-assigned identity under **Account Settings** > **Identity**, or create a new account. |
| **Access check** warns that none of your roles gives full write access, or that you can't assign roles | Get the roles in [To deploy](#to-deploy), or activate them in Privileged Identity Management, then open the form again. The check reads your roles' actions: with custom roles it can warn although the deployment would succeed, so [check them yourself](#how-to-check). |
| **Access check** stays on *Checking your roles* | The form couldn't read your permissions. [Check them](#how-to-check) in the portal or Cloud Shell; the deployment doesn't depend on the check. |
| An empty resource group is left after you leave the form | With **Create new** on the form, the portal creates the resource group when it validates the template at **Review + create**, even if you don't select **Create** (*observed 2026-12-05*). Delete the group if you don't deploy. |
| Deployment fails with *AuthorizationFailed*, for example on `Microsoft.Authorization/roleAssignments/write` | You're missing a role from [To deploy](#to-deploy) on that scope: a subscription, or the resource group of an existing workspace or Automation account. Get it, then deploy again with the same values: what was created is kept. |
| Deployment fails creating the runtime environment `PowerShell-76-billing-audit` in an existing Automation account | Runtime environments aren't available in Brazil Southeast ([Learn](https://learn.microsoft.com/azure/automation/manage-runtime-environment#prerequisites)): choose another account. Otherwise open the account's **Runtime Environments**; if the portal offers **Try Runtime environment experience**, select it ([Learn](https://learn.microsoft.com/azure/automation/manage-runtime-environment#runtime-environment-experience)), then deploy again. *Not tested: the accounts in our tests already had runtime environments.* |
| Deployment fails with *Account already exists in another resourcegroup in a subscription* | Automation account names are unique in a subscription. Keep the default name, which adds a suffix from the resource group, or choose another. |
| Deploying again fails with *InvalidResourceLocation* on `dcr-foundry-billing-audit` | You chose an audit workspace in another region than the audit's: a resource can't change region, and the rule and the workbook keep the region of the first workspace. Choose the audit's workspace, or another in its region; **Deploying again** on the form names it. To audit in another region, deploy into a new resource group. |
| Deployment fails with *RoleAssignmentExists* | The identity already has that role on that scope, given another way. Remove the other assignment, then deploy again. |
| The job's output warns *Skipped 1 subscription(s) where the identity can't read cost*, and **Data checks** says *No billed data copied for this subscription* | The copy identity can't read that subscription's cost yet: Cost Management Reader can take up to 30 minutes to apply, so wait for the next copy or start one. If it persists on an Enterprise Agreement subscription, ask your enterprise administrator whether account owners can view charges ([Learn](https://learn.microsoft.com/azure/cost-management-billing/costs/assign-access-acm-data#enable-access-to-costs-in-the-azure-portal)). |
| The job's output warns *Claude CCU is billed on N Foundry resource(s) the identity can't read* | Expected when you didn't select those resources: their bill is copied, but not their tokens, so they aren't compared. To audit them, deploy again with them selected. |
| The job fails with *Logs Ingestion API returned 403* | The copy identity's Monitoring Metrics Publisher on the rule can take up to 30 minutes to apply: start the job again later. |
| Every daily copy fails at the Logs Ingestion API, while the copy an hour after a deployment works | The daily schedule's link keeps the rule it was created with, and that rule was deleted: for example, the audit's resource group was deleted and created again, but its runbook stayed in an existing Automation account. Delete the schedule `foundry-billing-audit-daily` in the Automation account, then deploy again: the deployment creates the schedule and its link again, with the current rule. |
| Two daily copies run for one audit, in two Automation accounts | The audit was deployed again with another Automation account. Remove the copy from the account you no longer use: [Remove everything](#remove-everything), steps 1 and 3, for that account, with its identity's object ID. |
| The job warns *Cost Management returned HTTP 429* | Throttling. The script waits and retries, up to 8 attempts. No action needed. |
| The job fails with *An existing connection was forcibly closed by the remote host*, or another network error | The network failed three times in a row. Nothing is counted twice, but until a copy completes, the request-level tabs can show only part of the days it reached. Start the job again. |
| The job completed but the tables are empty | The first rows in a new table took about 20 minutes to appear in our tests. Wait, then query again. |
| **Anthropic list rates** reads **Not read yet** | The copy hasn't run since the deployment: wait for the first copy, or [copy now](#5-check-that-it-works). |
| **Anthropic list rates** reads **Failed** | The last read of Anthropic's pricing page failed; **Data checks** gives the reason. The audit keeps the rates read before. Check that the Automation account can reach `platform.claude.com`. If the page changed shape, the read fails on purpose rather than guess: report it. |
| Days read **Rate changed** | Expected: a list rate changed between two daily reads, so those days could be billed at either rate and aren't compared ([why](claude-ccu-audit.md#anthropics-list-rates)). |
| The workbook shows 0 or nothing everywhere | If **Audit summary** says *No logged or billed tokens in this window*, the window holds no usage for the selected resources: choose a longer or earlier one. Otherwise open **Data checks** and follow the **Check** column. |
| **Audit summary** shows *Billed, not logged* for every deployment of a Foundry resource | Foundry's logs aren't reaching the selected **Foundry logs workspaces**: [turn them on](#turn-on-foundrys-logs), or select the workspaces they go to. The Claude (CCU) tab doesn't use these logs. |
| The Claude (CCU) tab reads *No rate* for a model | Neither Anthropic's pricing page nor the built-in **Claude list rates** has the model. Add it to **Claude list rates** (and the dashboard's `rates` variable). |
| The Claude (CCU) tab reads *No deployment type* | The deployment was deleted before the first copy recorded its type. Enter `deployment=GlobalStandard` or `deployment=DataZoneStandard` in **Deployment types**. A new audit knows only the deployments that exist when it first copies. |
| Two audits of the same resources differ slightly in token counts | Azure Monitor can revise a past day's token totals slightly, and each audit uses its own newest copy. In our test, 18 of one model's 82 daily totals changed by up to 0.72% around midnight UTC ([details](billing-audit-script-reference.md#rules-for-the-copies)). They agree again once both have copied. |
| Dashboard panels show an access error or no data for one viewer | Its panels run as the viewer: see [To read the audit](#to-read-the-audit). |
| A dashboard with Grafana says *Failed to load dashboard* | The dashboard JSON is malformed, for example after a hand edit. Deploy again. |
| A redeployed dashboard still shows the old version | The Azure portal keeps the Grafana frame that's already open. Reload the portal page. |
| Today's calls aren't in **Audit summary** | Expected. Billing arrives the next day, and the audit leaves out today and yesterday. |

The deploy script's own messages are in its help:
`Get-Help ./billing-audit/Deploy-FoundryBillingAudit.ps1 -Full`.

## Remove everything

1. **Remove the copy identity's role assignments** first: they outlive a deleted identity and show
   as *Identity not found*
   ([Learn](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations#maintenance)).
   Its object ID is the deployment output `copyIdentityPrincipalId`. In each subscription it has
   roles in, list the audit's three roles, check the list, then remove them:

   ```powershell
   $principal = '<copy-identity-object-id>'
   $audit = "[?principalId=='$principal' && contains(['Monitoring Metrics Publisher', 'Cost Management Reader', 'Monitoring Reader'], roleDefinitionName)]"
   az role assignment list --subscription <subscription-id> --all --fill-principal-name false --query "$audit.{role: roleDefinitionName, scope: scope}" -o table
   az role assignment delete --subscription <subscription-id> --ids (az role assignment list --subscription <subscription-id> --all --fill-principal-name false --query "$audit.id" -o tsv)
   ```

   With an existing Automation account, its identity can hold other roles too, which these commands
   leave alone. If it held one of these three roles before the audit, on a scope the audit doesn't
   use, delete only the audit's: Monitoring Metrics Publisher on the rule, Cost Management Reader on
   the subscriptions and Monitoring Reader on the Foundry resources.
2. **Delete the resource group** you deployed to, if it holds only the audit. That removes the rule,
   the workbook, the dashboards, and a new workspace and Automation account.
3. **With an existing Automation account,** delete the audit's runbook, schedules and runtime
   environment from it. Deleting the runbook also removes its links to the schedules. Use the
   output `automationAccountResourceId`:

   ```powershell
   $aa = '<automation-account-resource-id>'
   az rest --method delete --url "https://management.azure.com$aa/runbooks/Copy-FoundryBilledUsage?api-version=2024-10-23"
   foreach ($s in (az rest --method get --url "https://management.azure.com$aa/schedules?api-version=2024-10-23" --query "value[?starts_with(name, 'foundry-billing-audit-')].name" -o tsv)) {
       az rest --method delete --url "https://management.azure.com$aa/schedules/$($s)?api-version=2024-10-23"
   }
   az rest --method delete --url "https://management.azure.com$aa/runtimeEnvironments/PowerShell-76-billing-audit?api-version=2024-10-23"
   ```

4. **With an existing workspace,** delete the six `Foundry*_CL` tables from it
   ([Learn](https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table#delete-a-table)):

   ```powershell
   foreach ($t in 'FoundryBilledUsage_CL', 'FoundryClaudeBilledUsage_CL', 'FoundryTokenMetrics_CL', 'FoundryDeployments_CL', 'FoundryClaudeRates_CL', 'FoundryGatewayRequests_CL') {
       az monitor log-analytics workspace table delete --subscription <subscription-id> -g <rg> --workspace-name <workspace> -n $t --yes
   }
   ```

5. **Stop your gateway's uploads,** if you set them up.
6. **Delete the diagnostic settings** you added to the Foundry resources, if you added them only for
   the audit
   ([Learn](https://learn.microsoft.com/cli/azure/monitor/diagnostic-settings#az-monitor-diagnostic-settings-delete)):

   ```powershell
   az monitor diagnostic-settings delete --subscription <subscription-id> --resource <foundry-resource-id> --name <setting-name>
   ```

## Sources

- [Billing audit design](billing-audit.md), [user guide](billing-audit-user-guide.md), [script reference](billing-audit-script-reference.md), [Claude (CCU) audit](claude-ccu-audit.md) and [request-level metering guide](request-level-metering.md) in this repository
- [Use a deployment button to deploy remote templates](https://learn.microsoft.com/azure/azure-resource-manager/templates/deploy-to-azure-button): the button image, the `#create/Microsoft.Template/uri/` link to a raw GitHub URL, and the permissions a deployment needs, `Microsoft.Resources/deployments/*` and write access on what it deploys (checked 2026-12-04)
- [Deploy a Trusted Launch VM, template](https://learn.microsoft.com/azure/virtual-machines/trusted-launch-portal#deploy-a-trusted-launch-vm): a Deploy to Azure link with `/createUIDefinitionUri/` for a custom form (checked 2026-12-04)
- [CreateUiDefinition functions](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/create-uidefinition-functions): the functions a form can use; `trim` isn't one, and the CI checks the form against the list (checked 2026-12-04)
- [ArmApiControl](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/microsoft-solutions-armapicontrol), [DropDown](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/microsoft-common-dropdown), [Section](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/microsoft-common-section), [InfoBox](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/microsoft-common-infobox) and [TagsByResource](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/microsoft-common-tagsbyresource): the form's controls; an InfoBox's icon is `None`, `Info`, `Warning` or `Error`, and an element in a section is read as `steps('step').section.element` (checked 2026-12-05)
- [Test your portal interface](https://learn.microsoft.com/azure/azure-resource-manager/managed-applications/test-createuidefinition#use-sandbox): the Create UI Definition Sandbox, where we tested the form's access check and lists (checked 2026-12-05)
- [Test cases for createUiDefinition.json](https://learn.microsoft.com/azure/azure-resource-manager/templates/createuidefinition-test-cases#include-control-outputs-in-template-parameters): the form's outputs must be template parameters, and parameters without a default must be outputs; the CI checks both (checked 2026-12-04)
- [Automation runbooks template reference](https://learn.microsoft.com/azure/templates/microsoft.automation/2024-10-23/automationaccounts/runbooks): `publishContentLink` and `runtimeEnvironment` (checked 2026-12-04)
- [Steps to assign an Azure role, prerequisites](https://learn.microsoft.com/azure/role-based-access-control/role-assignments-steps#step-4-check-your-prerequisites): giving a role needs `Microsoft.Authorization/roleAssignments/write` at its scope, as Role Based Access Control Administrator has (checked 2026-12-04)
- [Check access to a resource](https://learn.microsoft.com/azure/role-based-access-control/check-access#step-2-check-your-access): **View my access** "lists your access at this scope and inherited to this scope" (checked 2026-12-05)
- [Permissions, List For Resource Group](https://learn.microsoft.com/rest/api/authorization/permissions/list-for-resource-group?view=rest-authorization-2022-04-01#permission): each permission has `actions`, `notActions`, `dataActions` and `notDataActions`, and nothing for conditions. The reference lists the resource and resource-group scopes; the subscription scope that the form and the Cloud Shell check call isn't listed, and returned the same fields in both test tenants (checked 2026-12-05)
- [Privileged Identity Management integration](https://learn.microsoft.com/azure/role-based-access-control/pim-integration#pim-functionality) and [Activate Azure resource roles](https://learn.microsoft.com/entra/id-governance/privileged-identity-management/pim-resource-roles-activate-your-roles#activate-a-role-in-the-microsoft-entra-admin-center): an eligible role must be activated before use (checked 2026-12-05)
- [Delegate role assignment management with conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-overview#ways-to-constrain-role-assignments): Role Based Access Control Administrator can be constrained to assigning only some roles (checked 2026-12-05)
- [Azure RBAC best practices](https://learn.microsoft.com/azure/role-based-access-control/best-practices#assign-roles-to-groups-not-users): assign roles to groups, not users (checked 2026-12-05)
- Built-in roles: [Contributor, User Access Administrator and Role Based Access Control Administrator](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/privileged), [Automation Contributor and Automation Operator](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/management-and-governance), and [Log Analytics Contributor, Workbook Contributor and Workbook Reader](https://learn.microsoft.com/azure/role-based-access-control/built-in-roles/monitor): their actions, as this guide's role tables use them (checked 2026-12-05)
- [Roles in Automation accounts](https://learn.microsoft.com/azure/automation/automation-role-based-access-control#roles-in-automation-accounts): Automation Operator can view runbooks and create and manage jobs (checked 2026-12-05)
- [Azure Automation and Private Link](https://learn.microsoft.com/azure/automation/how-to/private-link-security#hybrid-runbook-worker-scenario): with public network access off, an account "only supports running jobs on the Hybrid Runbook Worker ... and does not support cloud jobs" (checked 2026-12-05)
- [Manage runtime environments](https://learn.microsoft.com/azure/automation/manage-runtime-environment#prerequisites): runtime environments are in "all public regions except Brazil Southeast and Gov clouds", and are created through ARM and REST (checked 2026-12-05)
- [Logs Ingestion API, endpoint](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#endpoint): "You only need a DCE when you're connecting to a Log Analytics workspace using private link" (*Live*, page dated 2026-11-03)
- [Enable diagnostic logging for Microsoft Foundry](https://learn.microsoft.com/azure/foundry/how-to/diagnostic-logging): its steps select Audit Logs, Request and Response Logs, Azure OpenAI Request Usage and AllMetrics; data can take "up to two hours"; the fields of `AzureOpenAIRequestUsage`, token counts as JSON arrays, `cacheWriteTokens` the 30-minute and `cacheWriteTokens12h` the 12-hour cache write; and `promptTokens` and `completionTokens` in `RequestResponse` (*Live*, page dated 2026-12-03)
- [Register a resource provider](https://learn.microsoft.com/azure/azure-resource-manager/management/resource-providers-and-types#register-resource-provider): the `/register/action` permission "is included in the Contributor and Owner roles" (checked 2026-12-04)
- [Understand and work with scopes, Azure RBAC scopes](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-work-scopes#azure-rbac-scopes): Owner, Contributor, Reader, Cost Management Reader and Cost Management Contributor can all read cost data; Cost Management Reader is view-only (checked 2026-12-04)
- [Assign access to Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/assign-access-acm-data#enable-access-to-costs-in-the-azure-portal): on an Enterprise Agreement, viewing costs needs the enterprise administrator's view-charges settings (*Live*)
- [Built-in monitoring roles](https://learn.microsoft.com/azure/azure-monitor/fundamentals/roles-permissions-security#built-in-monitoring-roles): Monitoring Contributor can create or modify monitoring settings, and is a superset of Monitoring Reader (checked 2026-12-04)
- [Create diagnostic settings at scale with Azure Policy](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings-policy) (checked 2026-12-04)
- [Add or delete tables and columns](https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table#delete-a-table): deleting a custom table (*Live*)
- [az monitor diagnostic-settings delete](https://learn.microsoft.com/cli/azure/monitor/diagnostic-settings#az-monitor-diagnostic-settings-delete) (checked 2026-12-04)
- [Logs Ingestion API overview](https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview) and [service limits](https://learn.microsoft.com/azure/azure-monitor/fundamentals/service-limits#logs-ingestion-api): 1 MB per call, 12,000 calls a minute per rule; the rule's region "must match the region of the Log Analytics workspace" (*Live*, page updated 2026-10-15)
- [Logs Ingestion tutorial, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal#assign-permissions-to-the-dcr): up to 30 minutes for a role to apply (*Live*)
- [Logs Ingestion sample code](https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-code): client libraries for gateways (*Live*)
- [Understand Cost Management data](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data#cost-and-usage-data-updates-and-retention): 8 to 24 hours, 72 hours to close a period, credits and taxes excluded (*Live*)
- [Retention of metrics](https://learn.microsoft.com/azure/azure-monitor/metrics/data-platform-metrics#retention-of-metrics): platform metrics are stored for 93 days (*Live*, 2026-12-03)
- [Managed identity best practices](https://learn.microsoft.com/entra/identity/managed-identities-azure-resources/managed-identity-best-practice-recommendations#maintenance): role assignments outlive a deleted identity (*Live*)
- [What's new in Azure Automation](https://learn.microsoft.com/azure/automation/whats-new): PowerShell 7.6 generally available, July 2026; [PowerShell support lifecycle](https://learn.microsoft.com/powershell/scripting/install/powershell-support-lifecycle): 7.4 support ends 2026-11-10 (*Live*)
- [Azure Workbooks access control](https://learn.microsoft.com/azure/azure-monitor/visualize/workbooks-overview#access-control): Workbook Reader and Workbook Contributor (*Live*)
- [Resource Graph permissions](https://learn.microsoft.com/azure/governance/resource-graph/overview#permissions-in-azure-resource-graph): results only for resources you can read (*Live*)
- [Query across resources, permissions](https://learn.microsoft.com/azure/azure-monitor/logs/cross-workspace-query#permissions-required): read permission on each workspace queried, as Log Analytics Reader gives (checked 2026-12-03)
- [Visualize Azure Monitor data with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-grafana-overview): dashboards with Grafana at no cost, current-user authentication only (checked 2026-12-03)
- [Use Azure Monitor dashboards with Grafana](https://learn.microsoft.com/azure/azure-monitor/visualize/visualize-use-grafana-dashboards#share-links-to-dashboards): Reader to view a dashboard, Contributor to edit it, viewers need access to its data sources (checked 2026-12-03)
- [Monitor model deployments in Microsoft Foundry Models: logs](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#logs), [metrics](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#metrics) and [diagnostic settings](https://learn.microsoft.com/azure/foundry/foundry-models/how-to/monitor-models#configure-diagnostic-settings): resource logs need a diagnostic setting; Azure Monitor collects the metrics with no configuration (checked 2026-12-03)
- [Azure OpenAI monitoring data reference, resource logs](https://learn.microsoft.com/azure/foundry/openai/monitor-openai-reference#resource-logs): the categories `AzureOpenAIRequestUsage` and `RequestResponse` (checked 2026-12-03)
- [Diagnostic settings, controlling costs](https://learn.microsoft.com/azure/azure-monitor/data-collection/diagnostic-settings#controlling-costs): costs depend on the volume collected (checked 2026-12-03)
- *Observed, not documented (2026-12-04), and built into the template:*
  - ARM's string functions, such as `replace()` and `concat()`, stop at 131,072 characters
    (*The template language expression literal limit exceeded*), while `string()` of a larger
    object works. So the template sets the workbook's and the dashboards' values field by field,
    and serializes them last.
  - An Automation account name must be unique in its subscription, not only its resource group
    (*Account already exists in another resourcegroup in a subscription*).
  - Deploying a runbook again with the same `publishContentLink` URI keeps the content it has;
    a changed URI downloads it again. A wrong `contentHash` was accepted. So each deployment adds
    its own query string to the URI, and the template sets no hash.
  - Azure Automation keeps one job schedule per runbook and schedule. A request for another, with a
    new ID and other parameters, returns the one it has, unchanged, and reports success. And it
    never reuses the ID of a deleted job schedule, even in an account deleted and created again
    with the same name (*A jobSchedule with same id already exists*). So the template asks for the
    daily copy's job schedule with a new ID on every deployment: the first deployment, or the first
    one after the link was deleted, creates it, and later ones leave it, and its parameters, as they
    are (`-SubscriptionId *` and the rule); the roles decide what's copied. *Rechecked 2026-12-05:*
    a schedule's start time does follow each deployment, both its hour and its date; an earlier
    note here said it didn't.
  - A form function the portal doesn't know left the form's first tab blank and the final
    validation spinning, with the error only in the browser's console.
- *Observed, not documented (2026-12-05), and built into the form:* an InfoBox's text follows its
  expression as the form changes, but its icon is set once, when the form loads; and a hidden
  InfoBox still takes space on the tab, while a hidden section doesn't. So each result of the access
  check, and each choice of workspace and Automation account, is a section of its own.
- *Live test*, 2026-12-05, of the form's access check and of existing resources, in both test
  tenants:
  - **Access check,** in the Create UI Definition Sandbox with fixed permissions: Owner,
    Contributor plus Role Based Access Control Administrator, and Contributor plus User Access
    Administrator passed; Contributor alone got *you can create resources ... but none of your roles
    lets you assign roles*; Reader, Role Based Access Control Administrator alone, and no roles got
    *none of your roles ... gives full write access*. With the real permissions of an Owner, it
    passed. The other-subscriptions warning showed only for a resource in another subscription,
    whatever the case of the ID. Neither list of existing resources preselected anything.
  - **Existing workspace and Automation account, through the portal:** in a non-production tenant,
    an existing resource group in East US 2, the three Foundry resources, and a workspace and an
    Automation account in another resource group in West US 2. The account already had its own
    `PowerShell-76` runtime environment, a runbook and a schedule. The form's list offered it, and
    not two accounts made to fail the filter, one without a managed identity and one with public
    network access off. The deployment took 56 seconds. The account's identity, tags, SKU and
    network settings, its eight runtime environments, its runbook and its schedule were unchanged;
    the deployment added `PowerShell-76-billing-audit`, the runbook, the two schedules and their
    links. The account's identity got exactly 5 roles; the tables went in the existing workspace,
    the rule and the workbook in its region, and no Automation account in the deployment's resource
    group. Deploying again with the same values took 68 seconds and changed nothing but adding a
    first-copy schedule.
  - **New workspace and Automation account, from the command line:** in a new resource group of a
    test subscription with 11 Foundry resources, 131 seconds; a new account with
    `PowerShell-76-billing-audit`, the runbook and both schedules, and exactly 13 roles.
  - **One audit per Automation account, in the portal:** after the runbook recorded its audit's
    resource group, the form offered that account, marked *runs this audit*, only when deploying
    to that resource group; it didn't offer the account of an audit deployed earlier with the
    deploy script. For a new resource group it offered no account, and a new workspace with a new
    Automation account reached **Review + create** with **Create** enabled.
  - **Upgrading:** an audit deployed with the template's previous version, from `main`, deployed
    again with this one in 101 seconds. Its runbook moved to `PowerShell-76-billing-audit`, with
    `PowerShell-76` left unused; the daily job schedule kept its parameters, and the copy identity
    kept exactly 13 roles. Repeated in the non-production tenant with the final template: one daily
    link, with the rule it was created with.
  - **Deploying again, in the portal:** for the resource group of an audit in an existing workspace
    and Automation account, **Deploying again** named both, with their resource groups, until they
    were chosen, and the account was marked *runs this audit*. For the resource group of an audit
    with a new workspace and account, it named the workspace until it was chosen, and stayed hidden
    for **Create a new workspace** and **Create a new Automation account**, which deploy the same
    ones again. With fixed data in the Create UI Definition Sandbox, both warnings gave the expected
    result in all 22 cases tried.
  - **Removing an audit and adding it again:** the first try failed: an audit added back to an
    existing Automation account, after its runbook and schedules were removed with the commands in
    [Remove everything](#remove-everything), stopped with *A jobSchedule with same id already
    exists*. Deleting a new audit's Automation account and deploying again failed the same way. The
    template then gave the daily link a new ID on every deployment. With it, the audit went back
    into the existing account; deploying again kept one daily link; a link created with a wrong
    rule kept it, as described in [Troubleshooting](#troubleshooting), until its schedule was
    deleted and the audit deployed again, which linked it to the right rule.
  - **Another workspace when deploying again:** with a workspace in another region, the deployment
    failed with *InvalidResourceLocation* on the rule (*already exists in location 'eastus2' ... cannot
    be created in location 'westus2'*); the rule kept its region and its workspace, and no tables
    were added to the other workspace.
  - **Cloud Shell check:** the script in [How to check](#how-to-check) returned **True** for all
    three columns on both test subscriptions, and, given fixed permissions, **AssignRoles** false
    for Contributor alone and **Deploy** false for Reader and for Role Based Access Control
    Administrator alone.
  - **Scheduled copies:** an hour after each deployment, the one-time copies ran in the cloud as the
    accounts' managed identities, on `PowerShell-76-billing-audit`, with `-SubscriptionId *` and
    their own rules. In the existing Automation account, the copy took 288 seconds and sent 164
    billed, 134 Claude billed, 1,102 token-metric, 29 deployment and 27 rate rows; in the new
    account, 53 seconds and 551, 34, 1,473, 32 and 27 rows. Every row the copies sent reached its
    table. In the existing workspace, the workbook's Claude (CCU) status then read **Token metrics
    copied: Complete** and **Anthropic list rates: Live**; **Claude's bill copied** read 33 of 89
    days for a 90-day period, as expected of a new audit, whose first copy reads the bill from the
    first day of last month. Starting the runbook with **From** `2026-09-06`, entered as text,
    copied the bill from that day, 1,054 billed and 90 Claude billed rows, in 50 seconds.
- *Live test*, 2026-12-04, of the Deploy to Azure template, in a new resource group of a test
  subscription with 11 Foundry resources in four regions, deployed from the template's GitHub URL
  with the Azure CLI:
  - **Deployment:** 100 seconds, with a new workspace and tags for each resource type. The copy
    identity got exactly 13 roles: Cost Management Reader on the subscription, Monitoring Metrics
    Publisher on the rule, and Monitoring Reader on each of the 11 resources.
  - **Content:** the runbook was the template's version of the copy script, on PowerShell 7.6. The
    workbook matched what the deploy script deploys, key for key. Both dashboards matched what
    Build-GrafanaDashboard.ps1 builds, apart from the title, ID and version that the service sets
    on every deployment, the deploy script's too.
  - **Copy:** started as the job schedule would, it ran 2 minutes as the managed identity and sent
    538 billed, 33 Claude billed, 1,469 token-metric, 32 deployment and 27 rate rows. The rule
    received all 2,099 and dropped none; they were in the tables about 20 minutes later. The
    workbook's Claude (CCU) tab then read **Anthropic list rates: Live**.
  - **Deploying again** with the same values took 100 seconds and changed nothing but adding a
    first-copy schedule: the daily schedule, its parameters and the roles stayed. On the next day
    (2026-12-05), deploying again from the final version took 129 seconds: the roles stayed at 13,
    the job parameters stayed, the daily schedule moved to start the following day at 06:00, and
    the runbook became that version's copy script.
  - **Scheduled copies** (2026-12-05): both one-time first copies, one per deployment, ran on
    schedule as the managed identity with `-SubscriptionId *` and the rule, in about a minute each,
    and wrote all five tables, 27 rate rows included.
- *Live test*, 2026-12-04, of the Deploy to Azure button and form, in the Azure portal of a
  non-production tenant with three Foundry resources and Claude usage:
  - **Form:** **Select all** listed the three Foundry resources (kinds AIServices) and not a
    Translator resource. An existing workspace in another resource group and region, and a logs
    workspace, were chosen from the lists. Validation passed and the deployment succeeded.
  - **Placement:** the rule and the workbook went in the existing workspace's region (West US 2),
    the Automation account and the dashboards in the form's region (East US 2), and the tables in
    the existing workspace. The copy identity got exactly 5 roles: Cost Management Reader on the
    subscription, Monitoring Metrics Publisher on the rule, and Monitoring Reader on each resource.
    The portal deployed from the template's URL, so the runbook was that commit's copy script, byte
    for byte.
  - **Copy:** as the managed identity, it sent 149 billed, 133 Claude billed, 1,102 token-metric,
    29 deployment and 27 rate rows, retrying through Cost Management's throttling.
  - **Against the audit deployed earlier in the same tenant with the deploy script** (2026-12-05):
    the two deployed workbooks' 24 queries were identical, and both read **Anthropic list rates:
    Live**. With both copied again 16 minutes apart, all 796 daily token totals matched. Before
    that, 18 of one model's 82 daily totals had differed, by up to 0.72%, because Azure Monitor
    revised them between the two audits' copies. The new audit had 10 Claude rows with *No
    deployment type* to the older audit's 4: deployments deleted before the new audit's first copy,
    whose types only the older audit had recorded.
- *Live test*, 2026-12-04, of updating two audits deployed earlier with the deploy script: run
  again with the same parameters, it added `FoundryClaudeRates_CL` and its stream, and updated the
  workbook and both dashboards. The new copy script, published to their Automation accounts, wrote
  27 rate rows in each. On 2026-12-05, both deployed workbooks' 24 queries were identical to the
  repository's, and both read **Anthropic list rates: Live**.
- *Live test*, 2026-10-25, in a test subscription in East US 2:
  - **Manual import:** gallery template pasted into the Advanced Editor, then **Apply**. With
    the subscription and the Foundry logs workspace selected, it gave the same tiles as the
    deployed workbook: $400.78 billed against $400.74 priced logs. We didn't save the copy.
  - **Custom window:** 10/18 12:00 PM to 10/24 12:00 PM gave *UTC days 2026-10-18 to 2026-10-23*.
  - **Pipeline deployment:** `what-if` of `main.bicep` with a parameters file, an existing
    workspace and no workbook. It succeeded and listed only the two tables, the rule and the role
    assignment.
  - **Check queries:** the logs, copy and gateway queries in this guide returned rows.
  - **Azure Automation:** the steps in [Schedule the copy yourself](billing-audit-script-reference.md#schedule-the-copy-yourself), in the portal. The dry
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
- *Live test*, 2026-12-04, of the deploy script and the manual Automation steps (this guide's steps before the Deploy to Azure button), in a new resource group of a test subscription with 11 Foundry resources in four regions:
  - **Deploy:** the `az resource show` command returned the new Automation account's principal ID. The deploy script's
    `-WhatIf`, with `-CopyIdentityObjectId` and `-GrafanaDashboard`, listed the five tables, the rule, two role assignments
    on it and the workbook. The deployment created them and both dashboards, and gave the copy identity Monitoring Metrics
    Publisher on the rule and Monitoring Reader on the 11 Foundry resources. The Cost Management Reader command failed while
    the Azure CLI's default subscription was in another tenant, until it got `--subscription`; with it, the identity had
    exactly its three roles.
  - **Copy:** the dry run and the real copy from a computer printed the lines shown, and the real copy wrote to all four
    tables. A runbook on a PowerShell 7.6 runtime environment ran the dry run as the managed identity about five minutes
    after the roles were given, then the real copy in 35 seconds, with the same row counts.
  - **Check:** the workbook's own **Copies of billed data from Cost Management** query listed both copies, newest first,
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
