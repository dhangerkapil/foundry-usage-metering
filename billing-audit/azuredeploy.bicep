// One-click deployment of the Foundry billing audit: the template behind the Deploy to Azure button. Build-AzureDeploy.ps1
// compiles it to azuredeploy.json, and createUiDefinition.json is its form in the Azure portal.
//
// Deploys into the resource group you choose:
//   - main.bicep: the audit workspace, or the tables in an existing one; the six tables; the data collection rule; and,
//     unless Views is Grafana, the workbook with its subscriptions, workspaces and Foundry resources filled in
//   - an Automation account whose system-assigned managed identity runs Copy-FoundryBilledUsage.ps1, on a PowerShell 7.6
//     runtime environment, every day and once about an hour after each deployment
//   - unless Views is Workbook, the two dashboards for Azure Monitor dashboards with Grafana
// and gives the copy identity only what the copy needs:
//   - Monitoring Metrics Publisher on the data collection rule, to write the rows
//   - Cost Management Reader on each subscription with a selected Foundry resource, and on this subscription
//   - Monitoring Reader on each selected Foundry resource, for its token metrics and deployments
//
// See docs/billing-audit-implementation-guide.md.

@description('Region of the Automation account and the dashboards. The data collection rule and the workbook go in the audit workspace\'s region.')
param location string = resourceGroup().location

@description('How to read the audit: the Azure Monitor workbook, the two dashboards with Grafana, or both. Each option deploys the tables and the daily copy.')
@allowed([
  'Both'
  'Workbook'
  'Grafana'
])
param views string = 'Both'

@description('Resource IDs of the Foundry resources to audit (kinds AIServices and OpenAI), in any subscription of this tenant.')
@minLength(1)
param foundryResourceIds array

@description('Workspaces that receive the Foundry resources\' diagnostic logs (category AzureOpenAIRequestUsage), which the request-level audit reads. The Claude (CCU) audit doesn\'t need them. Empty: the audit workspace, until you choose them in the workbook or dashboard.')
param logsWorkspaceResourceIds array = []

@description('Name of the audit workspace to create in this resource group. Ignored when existingWorkspaceResourceId is set.')
param workspaceName string = 'law-foundry-billing-audit'

@description('Resource ID of an existing workspace for the audit tables, in any resource group or subscription. Its settings aren\'t changed.')
param existingWorkspaceResourceId string = ''

@description('UTC hour of the daily copy. Each deployment sets the daily schedule to this hour, starting the next day.')
@minValue(0)
@maxValue(23)
param copyHourUtc int = 6

@description('Object IDs of other service principals that upload rows, for example your API gateway\'s managed identity. Each gets Monitoring Metrics Publisher on the data collection rule.')
param otherUploaderObjectIds array = []

@description('Name of the Automation account that runs the daily copy. Automation account names are unique in a subscription, so the default adds a suffix from the resource group.')
param automationAccountName string = 'aa-foundry-billing-audit-${uniqueString(resourceGroup().id)}'

@description('Name of the data collection rule. Keep it when you deploy again: the daily copy\'s schedule keeps the rule it was created with.')
param dataCollectionRuleName string = 'dcr-foundry-billing-audit'

@description('Display name of the workbook.')
param workbookDisplayName string = 'Foundry billing audit'

@description('Name of the request-level dashboard (Azure OpenAI and other models billed in tokens).')
param auditDashboardName string = 'foundry-billing-audit'

@description('Name of the Claude (CCU) dashboard.')
param claudeDashboardName string = 'claude-ccu-billing-audit'

@description('Where the Automation account downloads Copy-FoundryBilledUsage.ps1. Empty: next to this template, so the same version.')
param runbookUri string = ''

@description('Tags for the new resources.')
param tags object = {}

@description('More tags per resource type, as the portal\'s tags control gives them. Added to tags.')
param tagsByResource object = {}

@description('Leave as is: when the deployment starts. The first copy runs an hour later.')
param deploymentTime string = utcNow('u')

var deployWorkbook = views != 'Grafana'
var deployGrafana = views != 'Workbook'
var costManagementReaderRoleId = '72fafb9e-0641-4937-9268-a91bfd8191a3'
var monitoringReaderRoleId = '43d0d8ad-25c7-4714-9337-8ba259a9fe05'

var foundrySubscriptions = union(map(foundryResourceIds, id => toLower(split(id, '/')[2])), [])
// The copy reads every subscription its identity can see (-SubscriptionId *), so this one gets Cost Management Reader too:
// the identity's role on the data collection rule makes it visible.
var costSubscriptions = union(foundrySubscriptions, [toLower(subscription().subscriptionId)])
var workspaceId = empty(existingWorkspaceResourceId)
  ? resourceId('Microsoft.OperationalInsights/workspaces', workspaceName)
  : existingWorkspaceResourceId
// A data collection rule must be in its workspace's region; a new workspace goes in location.
var dataLocation = empty(existingWorkspaceResourceId)
  ? location
  : reference(existingWorkspaceResourceId, '2023-09-01', 'Full').location
var logsWorkspaces = empty(logsWorkspaceResourceIds) ? [workspaceId] : logsWorkspaceResourceIds
var automationTags = union(tags, tagsByResource[?'Microsoft.Automation/automationAccounts'] ?? {})
var dashboardTags = union(tags, tagsByResource[?'Microsoft.Dashboard/dashboards'] ?? {})

// Automation downloads a runbook again only when its link changes, so each deployment gives the link its own query string.
var templateUri = deployment().properties.?templateLink.?uri ?? ''
var scriptSource = !empty(runbookUri)
  ? runbookUri
  : (!empty(templateUri)
      ? uri(templateUri, 'Copy-FoundryBilledUsage.ps1')
      : 'https://raw.githubusercontent.com/dhangerkapil/foundry-usage-metering/main/billing-audit/Copy-FoundryBilledUsage.ps1')
var scriptUri = '${scriptSource}${contains(scriptSource, '?') ? '&' : '?'}deployment=${uniqueString(deploymentTime)}'

// The workbook from the repo, with the defaults Deploy-FoundryBillingAudit.ps1 also sets. ARM's string functions stop at
// 131,072 characters, so the workbook and the dashboards are filled in as objects, field by field, and serialized last.
var workbookTemplate = loadJsonContent('foundry-billing-audit.workbook')
var workbookDefaults = {
  Subscriptions: map(
    union(
      [toLower(subscription().subscriptionId)],
      foundrySubscriptions,
      map(logsWorkspaces, w => toLower(split(w, '/')[2])),
      [toLower(split(workspaceId, '/')[2])]
    ),
    s => '/subscriptions/${s}'
  )
  AuditWorkspace: workspaceId
  LogsWorkspace: logsWorkspaces
  FoundryResources: foundryResourceIds
}
var workbookItems = map(
  workbookTemplate.items,
  item =>
    item.type == 9
      ? shallowMerge([
          item
          {
            content: shallowMerge([
              item.content
              {
                parameters: map(
                  item.content.parameters,
                  p => contains(workbookDefaults, p.name) ? shallowMerge([p, { value: workbookDefaults[p.name] }]) : p
                )
              }
            ])
          }
        ])
      : item
)
var workbookData = string(shallowMerge([workbookTemplate, { items: workbookItems }]))

// The dashboards from the repo, with the placeholders Build-GrafanaDashboard.ps1 fills in.
var portalResource = 'https://portal.azure.com/#@${tenant().tenantId}/resource'
var auditDashboardUrl = '${portalResource}${resourceId('Microsoft.Dashboard/dashboards', auditDashboardName)}/monitorDashboard'
var claudeDashboardUrl = '${portalResource}${resourceId('Microsoft.Dashboard/dashboards', claudeDashboardName)}/monitorDashboard'
var workbookUrl = deployWorkbook ? 'https://portal.azure.com/#resource${audit.outputs.workbookResourceId}/workbook' : ''
var links = {
  __WORKBOOK_URL__: workbookUrl
  __AUDIT_DASHBOARD_URL__: auditDashboardUrl
  __CLAUDE_DASHBOARD_URL__: claudeDashboardUrl
}
var foundryFilter = ' and id in~ (${join(map(foundryResourceIds, id => '\'${id}\''), ', ')})'
var logsOptions = join(map(logsWorkspaces, w => '${last(split(w, '/'))} : workspace(\'${w}\').AzureDiagnostics'), ',')
var claudeTemplate = loadJsonContent('grafana/claude-ccu-dashboard.json')
var auditTemplate = loadJsonContent('grafana/foundry-billing-audit-dashboard.json')
var claudeDashboard = shallowMerge([
  claudeTemplate
  {
    links: map(claudeTemplate.links, l => contains(links, l.?url ?? '') ? shallowMerge([l, { url: links[l.url] }]) : l)
    templating: shallowMerge([
      claudeTemplate.templating
      {
        list: map(claudeTemplate.templating.list, v => v.name == 'workspace' ? shallowMerge([v, { query: workspaceId }]) : v)
      }
    ])
  }
])
var auditDashboard = shallowMerge([
  auditTemplate
  {
    links: map(auditTemplate.links, l => contains(links, l.?url ?? '') ? shallowMerge([l, { url: links[l.url] }]) : l)
    templating: shallowMerge([
      auditTemplate.templating
      {
        list: map(
          auditTemplate.templating.list,
          v =>
            v.name == 'workspace'
              ? shallowMerge([v, { query: workspaceId }])
              : v.name == 'foundry'
                  ? shallowMerge([
                      v
                      {
                        query: shallowMerge([
                          any(v.query)
                          {
                            subscriptions: foundrySubscriptions
                            azureResourceGraph: shallowMerge([
                              any(v.query).azureResourceGraph
                              { query: replace(any(v.query).azureResourceGraph.query, '__FOUNDRY_FILTER__', foundryFilter) }
                            ])
                          }
                        ])
                        definition: replace(v.definition, '__FOUNDRY_FILTER__', foundryFilter)
                      }
                    ])
                  : v.name == 'logs' ? shallowMerge([v, { query: logsOptions }]) : v
        )
      }
    ])
  }
])

resource automation 'Microsoft.Automation/automationAccounts@2024-10-23' = {
  name: automationAccountName
  location: location
  tags: automationTags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    sku: {
      name: 'Basic'
    }
    publicNetworkAccess: true
    disableLocalAuth: true
  }
}

module audit 'main.bicep' = {
  name: 'foundry-billing-audit-${uniqueString(resourceGroup().id)}'
  params: {
    location: dataLocation
    workspaceName: workspaceName
    createWorkspace: empty(existingWorkspaceResourceId)
    existingWorkspaceResourceId: existingWorkspaceResourceId
    dataCollectionRuleName: dataCollectionRuleName
    uploaders: concat(
      [{ objectId: automation.identity.principalId, principalType: 'ServicePrincipal' }],
      map(otherUploaderObjectIds, id => { objectId: id, principalType: 'ServicePrincipal' })
    )
    workbookDisplayName: workbookDisplayName
    workbookSerializedData: deployWorkbook ? workbookData : ''
    tags: tags
    tagsByResource: tagsByResource
  }
}

module costReader 'modules/subscription-role.bicep' = [
  for sub in costSubscriptions: {
    // A subscription-level deployment keeps its region, and a name can't be reused in another one, so the name follows
    // the resource group's region: deleting the group and creating it again elsewhere then still deploys.
    name: 'foundry-billing-audit-cost-reader-${uniqueString(sub, resourceGroup().id, resourceGroup().location)}'
    scope: subscription(sub)
    params: {
      principalId: automation.identity.principalId
      roleDefinitionId: costManagementReaderRoleId
    }
  }
]

module monitoringReader 'modules/foundry-role.bicep' = [
  for id in foundryResourceIds: {
    name: 'foundry-billing-audit-reader-${uniqueString(toLower(id), resourceGroup().id)}'
    scope: resourceGroup(split(id, '/')[2], split(id, '/')[4])
    params: {
      accountName: last(split(id, '/'))
      principalId: automation.identity.principalId
      roleDefinitionId: monitoringReaderRoleId
    }
  }
]

// Bicep ships no type definitions for runtime environments yet, so it would warn BCP081.
#disable-next-line BCP081
resource runtime 'Microsoft.Automation/automationAccounts/runtimeEnvironments@2024-10-23' = {
  parent: automation
  name: 'PowerShell-76'
  location: location
  tags: automationTags
  properties: {
    runtime: {
      language: 'PowerShell'
      version: '7.6'
    }
    defaultPackages: {}
  }
}

resource runbook 'Microsoft.Automation/automationAccounts/runbooks@2024-10-23' = {
  parent: automation
  name: 'Copy-FoundryBilledUsage'
  location: location
  tags: automationTags
  properties: {
    description: 'Copies billed usage, Claude\'s billed CCU, token metrics, deployments and Anthropic\'s list rates into the audit workspace.'
    runbookType: 'PowerShell'
    runtimeEnvironment: runtime.name
    publishContentLink: {
      uri: scriptUri
    }
    logProgress: false
    logVerbose: false
  }
}

// Automation keeps a job schedule's parameters as first created, even when a deployment sends others, so these
// parameters stay the same from one deployment to the next: what the copy reads follows the identity's roles. A
// schedule's start time does follow each deployment.
var jobParameters = {
  SubscriptionId: '*'
  DataCollectionRuleImmutableId: audit.outputs.dataCollectionRuleImmutableId
  LogsIngestionEndpoint: audit.outputs.logsIngestionEndpoint
}

resource daily 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = {
  parent: automation
  name: 'foundry-billing-audit-daily'
  properties: {
    description: 'Runs Copy-FoundryBilledUsage every day.'
    frequency: 'Day'
    interval: 1
    startTime: dateTimeAdd('${substring(deploymentTime, 0, 10)}T00:00:00Z', 'P1DT${copyHourUtc}H')
    timeZone: 'UTC'
  }
}

resource dailyJob 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = {
  parent: automation
  name: guid(automation.id, daily.name, runbook.name)
  properties: {
    runbook: {
      name: runbook.name
    }
    schedule: {
      name: daily.name
    }
    parameters: jobParameters
  }
  dependsOn: [
    costReader
    monitoringReader
  ]
}

// One copy an hour after each deployment, once the new role assignments apply. Each deployment adds its own one-time
// schedule; Automation marks it expired after it runs.
var firstCopyName = 'foundry-billing-audit-first-copy-${uniqueString(deploymentTime)}'
var firstCopyUtc = dateTimeAdd(deploymentTime, 'PT1H')

resource firstCopy 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = {
  parent: automation
  #disable-next-line use-stable-resource-identifiers
  name: firstCopyName
  properties: {
    description: 'Runs Copy-FoundryBilledUsage once, an hour after a deployment.'
    frequency: 'OneTime'
    startTime: firstCopyUtc
    timeZone: 'UTC'
  }
}

resource firstCopyJob 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = {
  parent: automation
  name: guid(automation.id, firstCopy.name, runbook.name)
  properties: {
    runbook: {
      name: runbook.name
    }
    schedule: {
      name: firstCopy.name
    }
    parameters: jobParameters
  }
  dependsOn: [
    costReader
    monitoringReader
  ]
}

module auditDashboardDeployment 'grafana-dashboard.bicep' = if (deployGrafana) {
  name: 'foundry-billing-audit-dashboard-${uniqueString(resourceGroup().id, auditDashboardName)}'
  params: {
    location: location
    name: auditDashboardName
    serializedData: string(auditDashboard)
    dashboardTags: 'Azure OpenAI,Tokens,Billing audit'
    tags: dashboardTags
  }
}

module claudeDashboardDeployment 'grafana-dashboard.bicep' = if (deployGrafana) {
  name: 'foundry-billing-audit-dashboard-${uniqueString(resourceGroup().id, claudeDashboardName)}'
  params: {
    location: location
    name: claudeDashboardName
    serializedData: string(claudeDashboard)
    dashboardTags: 'Claude,CCU,Billing audit'
    tags: dashboardTags
  }
}

output workbookUrl string = deployWorkbook ? 'https://portal.azure.com/#@${tenant().tenantId}/resource${audit.outputs.workbookResourceId}/workbook' : ''
output auditDashboardUrl string = deployGrafana ? auditDashboardUrl : ''
output claudeDashboardUrl string = deployGrafana ? claudeDashboardUrl : ''
output auditWorkspaceResourceId string = audit.outputs.workspaceResourceId
output automationAccountResourceId string = automation.id
output copyIdentityPrincipalId string = automation.identity.principalId
output firstCopyUtc string = firstCopyUtc
output dataCollectionRuleImmutableId string = audit.outputs.dataCollectionRuleImmutableId
output logsIngestionEndpoint string = audit.outputs.logsIngestionEndpoint
