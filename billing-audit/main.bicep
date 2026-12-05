// Billing audit for Microsoft Foundry.
//
// Deploys what the audit workbook reads besides Foundry's own diagnostic logs:
//   - a Log Analytics workspace, or the tables in an existing workspace in any resource group
//     or subscription
//   - FoundryBilledUsage_CL: Cost Management's billed quantity and cost per day, deployment and meter
//   - FoundryGatewayRequests_CL: your API gateway's own record of each request (optional)
//   - FoundryTokenMetrics_CL: Azure Monitor's daily token totals per deployment, model and metric
//   - FoundryDeployments_CL: each deployment's model, version and type (SKU) from Azure Resource Manager
//   - FoundryClaudeBilledUsage_CL: Claude's billed CCU per day, deployment, model and usage type
//   - FoundryClaudeRates_CL: Anthropic's Claude list rates, read from Anthropic's pricing page on each copy
//   - a data collection rule that accepts all six through the Logs Ingestion API
//   - Monitoring Metrics Publisher on that rule for the identities that upload rows
//   - the workbook, in Azure Monitor > Workbooks
//
// The two dashboards for Azure Monitor dashboards with Grafana are a separate template, grafana-dashboard.bicep,
// deployed after this one.
//
// Deploy it with the Deploy to Azure button (azuredeploy.bicep, which also sets up the daily copy and its roles) or with
// Deploy-FoundryBillingAudit.ps1; both fill in the workbook's default workspaces and Foundry resources. See
// docs/billing-audit-implementation-guide.md.

@description('Region for the data collection rule and the workbook, and for the workspace if this template creates it. The rule must be in the workspace\'s region, so with an existing workspace, use that workspace\'s region.')
param location string = resourceGroup().location

@description('Name of the workspace to create, or of an existing workspace in this resource group. Ignored when existingWorkspaceResourceId is set.')
param workspaceName string = 'law-foundry-billing-audit'

@description('Create the workspace in this resource group. Set to false to add the tables to an existing workspace in this resource group without changing its settings.')
param createWorkspace bool = true

@description('Resource ID of an existing workspace in any resource group or subscription. When set, the tables are added to it, its settings aren\'t changed, and no workspace is created.')
param existingWorkspaceResourceId string = ''

@description('Retention for FoundryBilledUsage_CL and FoundryGatewayRequests_CL, in days. An audit compares closed months, so keep at least 90.')
@minValue(30)
@maxValue(730)
param tableRetentionInDays int = 90

@description('Retention for FoundryTokenMetrics_CL, FoundryDeployments_CL, FoundryClaudeBilledUsage_CL and FoundryClaudeRates_CL, in days. Azure Monitor keeps token metrics for 93 days; these tables keep them, Claude\'s bill and the rates read, for longer.')
@minValue(30)
@maxValue(730)
param historyRetentionInDays int = 400

@description('Name of the data collection rule.')
param dataCollectionRuleName string = 'dcr-foundry-billing-audit'

@description('Identities that upload rows: the copy job, your gateway, and for a demo your own user. Each item: { objectId: string, principalType: \'User\' | \'ServicePrincipal\' | \'Group\' }.')
param uploaders array = []

@description('Display name of the workbook.')
param workbookDisplayName string = 'Foundry billing audit'

@description('Workbook content: the gallery template JSON, as a string. Leave empty to skip the workbook.')
param workbookSerializedData string = ''

@description('Tags for every resource.')
param tags object = {}

@description('More tags per resource type, as the portal\'s tags control gives them: { \'Microsoft.Insights/workbooks\': { ... } }. Added to tags.')
param tagsByResource object = {}

var workspaceTags = union(tags, tagsByResource[?'Microsoft.OperationalInsights/workspaces'] ?? {})
var ruleTags = union(tags, tagsByResource[?'Microsoft.Insights/dataCollectionRules'] ?? {})
var workbookTags = union(tags, tagsByResource[?'Microsoft.Insights/workbooks'] ?? {})

var monitoringMetricsPublisherRoleId = '3913510d-42f4-4e42-8a64-420c390055eb'

var billedColumns = [
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the copy job read this row from Cost Management (UTC).' }
  { name: 'RunId', type: 'string', description: 'One ID per copy run. The workbook uses the latest run for each subscription and day.' }
  { name: 'UsageDate', type: 'dateTime', description: 'The billed day (UTC midnight).' }
  { name: 'SubscriptionId', type: 'string', description: 'Subscription of the Foundry resource.' }
  { name: 'FoundryResourceId', type: 'string', description: 'Resource ID of the Foundry resource, lowercase.' }
  { name: 'Deployment', type: 'string', description: 'Value of the deployment tag on the billed row. Empty for meters that are not tied to a deployment.' }
  { name: 'Meter', type: 'string', description: 'Cost Management meter name. Each token type has its own meter.' }
  { name: 'UnitOfMeasure', type: 'string', description: 'Meter unit, for example 1K or 1M tokens, or 1 Hour.' }
  { name: 'Quantity', type: 'real', description: 'Billed quantity in UnitOfMeasure.' }
  { name: 'Cost', type: 'real', description: 'Billed cost in the billing currency, after negotiated prices and commitment discounts, before credits and taxes.' }
  { name: 'Currency', type: 'string', description: 'Billing currency.' }
  { name: 'CostType', type: 'string', description: 'ActualCost or AmortizedCost.' }
]

// Field names match the gateway record in docs/request-level-metering.md (Step 5), so a gateway
// can send that record as-is. timestamp_utc becomes TimeGenerated.
var gatewayFields = [
  { name: 'apim_request_id', type: 'string', description: 'apim-request-id response header. Joins to CorrelationId in Foundry\'s logs.' }
  { name: 'end_user', type: 'string', description: 'End user from your gateway\'s own authentication.' }
  { name: 'app', type: 'string', description: 'Calling application or team, from your gateway.' }
  { name: 'foundry_resource_id', type: 'string', description: 'Resource ID of the Foundry resource the gateway called.' }
  { name: 'deployment', type: 'string', description: 'Deployment the request was forwarded to.' }
  { name: 'api', type: 'string', description: 'API called, for example chat.completions or responses.' }
  { name: 'stream', type: 'boolean', description: 'Whether the response was streamed.' }
  { name: 'status', type: 'int', description: 'HTTP status returned by Foundry.' }
  { name: 'latency_ms', type: 'long', description: 'Latency measured by the gateway.' }
  { name: 'served_model', type: 'string', description: 'Response body model.' }
  { name: 'service_tier', type: 'string', description: 'Response body service_tier: default, flex or priority.' }
  { name: 'input_tokens', type: 'long', description: 'Input tokens, including cached and cache-write tokens.' }
  { name: 'cached_tokens', type: 'long', description: 'Cached input tokens.' }
  { name: 'cache_write_tokens', type: 'long', description: 'Cache-write input tokens.' }
  { name: 'output_tokens', type: 'long', description: 'Output tokens.' }
  { name: 'reasoning_tokens', type: 'long', description: 'Reasoning tokens reported by the response.' }
  { name: 'gateway', type: 'string', description: 'Gateway instance or name that handled the request.' }
]

var gatewayTableColumns = concat([
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the gateway received the response (timestamp_utc).' }
], gatewayFields)

var tokenMetricsColumns = [
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the copy job read this row from Azure Monitor (UTC).' }
  { name: 'RunId', type: 'string', description: 'One ID per copy run. The workbook uses the latest run for each Foundry resource and day.' }
  { name: 'Day', type: 'dateTime', description: 'The UTC day of the total (midnight).' }
  { name: 'SubscriptionId', type: 'string', description: 'Subscription of the Foundry resource.' }
  { name: 'FoundryResourceId', type: 'string', description: 'Resource ID of the Foundry resource, lowercase.' }
  { name: 'Deployment', type: 'string', description: 'ModelDeploymentName dimension, lowercase. Empty on (copy coverage) rows.' }
  { name: 'Model', type: 'string', description: 'ModelName dimension.' }
  { name: 'Metric', type: 'string', description: 'Metric name in the REST API, for example InputTokens or cacheReadInputTokens. (copy coverage) marks a day that was copied.' }
  { name: 'Tokens', type: 'long', description: 'The day\'s total (aggregation Total).' }
]

var deploymentColumns = [
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the copy job read the deployment from Azure Resource Manager (UTC).' }
  { name: 'RunId', type: 'string', description: 'One ID per copy run.' }
  { name: 'SubscriptionId', type: 'string', description: 'Subscription of the Foundry resource.' }
  { name: 'FoundryResourceId', type: 'string', description: 'Resource ID of the Foundry resource, lowercase.' }
  { name: 'Deployment', type: 'string', description: 'Deployment name, lowercase.' }
  { name: 'Model', type: 'string', description: 'Model name, for example claude-opus-5-5.' }
  { name: 'ModelVersion', type: 'string', description: 'Model version.' }
  { name: 'ModelFormat', type: 'string', description: 'Model format (publisher), for example OpenAI or Anthropic.' }
  { name: 'Sku', type: 'string', description: 'Deployment type, for example GlobalStandard or DataZoneStandard.' }
  { name: 'Capacity', type: 'int', description: 'Deployment capacity.' }
  { name: 'CreatedAt', type: 'dateTime', description: 'When the deployment was created (systemData.createdAt).' }
]

var claudeBilledColumns = [
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the copy job read this row from Cost Management (UTC).' }
  { name: 'RunId', type: 'string', description: 'One ID per copy run. The workbook uses the latest run for each subscription and day.' }
  { name: 'UsageDate', type: 'dateTime', description: 'The billed day (UTC midnight).' }
  { name: 'SubscriptionId', type: 'string', description: 'Subscription of the billed row.' }
  { name: 'ResourceId', type: 'string', description: 'Resource of the billed row, lowercase: the Foundry resource, or a Marketplace SaaS resource. Empty on (copy coverage) rows.' }
  { name: 'Deployment', type: 'string', description: 'Value of the deployment tag, lowercase. Empty when the row has none.' }
  { name: 'Model', type: 'string', description: 'Value of the model tag. Empty when the row has none.' }
  { name: 'UsageType', type: 'string', description: 'Value of the usage_type tag, for example input-tokens or cache-read-tokens. Empty when the row has none.' }
  { name: 'Meter', type: 'string', description: 'Cost Management meter name.' }
  { name: 'UnitOfMeasure', type: 'string', description: 'Meter unit, for example per 1 ccu.' }
  { name: 'Quantity', type: 'real', description: 'Billed quantity in UnitOfMeasure.' }
  { name: 'Cost', type: 'real', description: 'Billed cost in the billing currency, before credits and taxes.' }
  { name: 'Currency', type: 'string', description: 'Billing currency.' }
  { name: 'CostType', type: 'string', description: 'ActualCost or AmortizedCost.' }
]

var claudeRatesColumns = [
  { name: 'TimeGenerated', type: 'dateTime', description: 'When the copy job read Anthropic\'s pricing page (UTC).' }
  { name: 'RunId', type: 'string', description: 'One ID per copy run.' }
  { name: 'Model', type: 'string', description: 'Model ID as Foundry names it, for example claude-opus-5-5. (rates check) marks the result of the run\'s read.' }
  { name: 'DisplayName', type: 'string', description: 'Model name as the page shows it.' }
  { name: 'Tier', type: 'string', description: 'Empty, or a prompt-length tier that the audit shows but doesn\'t price with, for example prompts over 100,000 tokens.' }
  { name: 'InputPerM', type: 'real', description: 'Input tokens, USD per million.' }
  { name: 'CacheWrite5mPerM', type: 'real', description: '5-minute cache writes, USD per million tokens.' }
  { name: 'CacheWrite1hPerM', type: 'real', description: '1-hour cache writes, USD per million tokens.' }
  { name: 'CacheReadPerM', type: 'real', description: 'Cache hits and refreshes, USD per million tokens.' }
  { name: 'OutputPerM', type: 'real', description: 'Output tokens, USD per million.' }
  { name: 'DataZoneMultiplier', type: 'real', description: 'Multiplier for Data Zone deployments, from the page\'s data residency rule. Empty when the model\'s version is unknown.' }
  { name: 'Source', type: 'string', description: 'The page that was read.' }
  { name: 'PageSha256', type: 'string', description: 'SHA-256 of the page as read.' }
  { name: 'Status', type: 'string', description: 'OK. On the (rates check) row: OK, or Failed when the page couldn\'t be read or checked, and then the run wrote no rates.' }
  { name: 'Note', type: 'string', description: 'Warnings, or why the read failed.' }
]

// Table schemas spell the type dateTime; data collection rule streams spell it datetime.
var billedStreamColumns = map(billedColumns, c => { name: c.name, type: toLower(c.type) })
var gatewayStreamColumns = concat([
  { name: 'timestamp_utc', type: 'datetime' }
], map(gatewayFields, f => { name: f.name, type: f.type }))
var tokenMetricsStreamColumns = map(tokenMetricsColumns, c => { name: c.name, type: toLower(c.type) })
var deploymentStreamColumns = map(deploymentColumns, c => { name: c.name, type: toLower(c.type) })
var claudeBilledStreamColumns = map(claudeBilledColumns, c => { name: c.name, type: toLower(c.type) })
var claudeRatesStreamColumns = map(claudeRatesColumns, c => { name: c.name, type: toLower(c.type) })

resource newWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (createWorkspace && empty(existingWorkspaceResourceId)) {
  name: workspaceName
  location: location
  tags: workspaceTags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
  }
}

var workspaceId = empty(existingWorkspaceResourceId) ? resourceId('Microsoft.OperationalInsights/workspaces', workspaceName) : existingWorkspaceResourceId

// The tables are deployed where the workspace is, which can be another resource group or subscription.
module tables 'audit-tables.bicep' = {
  name: 'foundry-billing-audit-tables-${uniqueString(resourceGroup().id, dataCollectionRuleName)}'
  scope: resourceGroup(split(workspaceId, '/')[2], split(workspaceId, '/')[4])
  params: {
    workspaceName: last(split(workspaceId, '/'))
    tableRetentionInDays: tableRetentionInDays
    historyRetentionInDays: historyRetentionInDays
    billedColumns: billedColumns
    gatewayColumns: gatewayTableColumns
    tokenMetricsColumns: tokenMetricsColumns
    deploymentColumns: deploymentColumns
    claudeBilledColumns: claudeBilledColumns
    claudeRatesColumns: claudeRatesColumns
  }
  dependsOn: [
    newWorkspace
  ]
}

resource dataCollectionRule 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: dataCollectionRuleName
  location: location
  tags: ruleTags
  kind: 'Direct'
  properties: {
    description: 'Accepts billed usage, gateway records, token metrics, deployments, Claude billing and Claude list rates for the Foundry billing audit.'
    streamDeclarations: {
      'Custom-FoundryBilledUsage': {
        columns: billedStreamColumns
      }
      'Custom-FoundryGatewayRequests': {
        columns: gatewayStreamColumns
      }
      'Custom-FoundryTokenMetrics': {
        columns: tokenMetricsStreamColumns
      }
      'Custom-FoundryDeployments': {
        columns: deploymentStreamColumns
      }
      'Custom-FoundryClaudeBilledUsage': {
        columns: claudeBilledStreamColumns
      }
      'Custom-FoundryClaudeRates': {
        columns: claudeRatesStreamColumns
      }
    }
    destinations: {
      logAnalytics: [
        {
          name: 'auditWorkspace'
          workspaceResourceId: workspaceId
        }
      ]
    }
    dataFlows: [
      {
        streams: [ 'Custom-FoundryBilledUsage' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source'
        outputStream: 'Custom-FoundryBilledUsage_CL'
      }
      {
        streams: [ 'Custom-FoundryGatewayRequests' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source | extend TimeGenerated = timestamp_utc | project-away timestamp_utc'
        outputStream: 'Custom-FoundryGatewayRequests_CL'
      }
      {
        streams: [ 'Custom-FoundryTokenMetrics' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source'
        outputStream: 'Custom-FoundryTokenMetrics_CL'
      }
      {
        streams: [ 'Custom-FoundryDeployments' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source'
        outputStream: 'Custom-FoundryDeployments_CL'
      }
      {
        streams: [ 'Custom-FoundryClaudeBilledUsage' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source'
        outputStream: 'Custom-FoundryClaudeBilledUsage_CL'
      }
      {
        streams: [ 'Custom-FoundryClaudeRates' ]
        destinations: [ 'auditWorkspace' ]
        transformKql: 'source'
        outputStream: 'Custom-FoundryClaudeRates_CL'
      }
    ]
  }
  dependsOn: [
    tables
  ]
}

resource uploaderRoles 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for uploader in uploaders: {
  scope: dataCollectionRule
  name: guid(dataCollectionRule.id, uploader.objectId, monitoringMetricsPublisherRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', monitoringMetricsPublisherRoleId)
    principalId: uploader.objectId
    principalType: uploader.principalType
  }
}]

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = if (!empty(workbookSerializedData)) {
  name: guid(resourceGroup().id, 'foundry-billing-audit', workbookDisplayName)
  location: location
  tags: workbookTags
  kind: 'shared'
  properties: {
    displayName: workbookDisplayName
    category: 'workbook'
    sourceId: 'Azure Monitor'
    serializedData: workbookSerializedData
    version: '1.0'
  }
}

output workspaceResourceId string = workspaceId
output workspaceLocation string = tables.outputs.workspaceLocation
output dataCollectionRuleId string = dataCollectionRule.id
output dataCollectionRuleImmutableId string = dataCollectionRule.properties.immutableId
output logsIngestionEndpoint string = dataCollectionRule.properties.endpoints.logsIngestion
output workbookResourceId string = empty(workbookSerializedData) ? '' : workbook.id
