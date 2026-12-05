// The custom tables of the Foundry billing audit, in a workspace that already exists.
// main.bicep deploys this module into the workspace's resource group, which can be in any
// subscription.

@description('Name of the existing Log Analytics workspace.')
param workspaceName string

@description('Retention for FoundryBilledUsage_CL and FoundryGatewayRequests_CL, in days.')
@minValue(30)
@maxValue(730)
param tableRetentionInDays int

@description('Retention for FoundryTokenMetrics_CL, FoundryDeployments_CL, FoundryClaudeBilledUsage_CL and FoundryClaudeRates_CL, in days.')
@minValue(30)
@maxValue(730)
param historyRetentionInDays int

@description('Columns of FoundryBilledUsage_CL.')
param billedColumns array

@description('Columns of FoundryGatewayRequests_CL.')
param gatewayColumns array

@description('Columns of FoundryTokenMetrics_CL.')
param tokenMetricsColumns array

@description('Columns of FoundryDeployments_CL.')
param deploymentColumns array

@description('Columns of FoundryClaudeBilledUsage_CL.')
param claudeBilledColumns array

@description('Columns of FoundryClaudeRates_CL.')
param claudeRatesColumns array

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: workspaceName
}

resource billedTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryBilledUsage_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: tableRetentionInDays
    schema: {
      name: 'FoundryBilledUsage_CL'
      description: 'Billed quantity and cost per day, Foundry resource, deployment and meter, copied from Cost Management.'
      columns: billedColumns
    }
  }
}

resource gatewayTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryGatewayRequests_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: tableRetentionInDays
    schema: {
      name: 'FoundryGatewayRequests_CL'
      description: 'One record per request, written by your API gateway.'
      columns: gatewayColumns
    }
  }
}

resource tokenMetricsTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryTokenMetrics_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: historyRetentionInDays
    schema: {
      name: 'FoundryTokenMetrics_CL'
      description: 'Daily token totals per Foundry resource, deployment, model and metric, copied from Azure Monitor metrics.'
      columns: tokenMetricsColumns
    }
  }
}

resource deploymentsTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryDeployments_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: historyRetentionInDays
    schema: {
      name: 'FoundryDeployments_CL'
      description: 'Model deployments of each Foundry resource, as Azure Resource Manager reported them at each copy.'
      columns: deploymentColumns
    }
  }
}

resource claudeBilledTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryClaudeBilledUsage_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: historyRetentionInDays
    schema: {
      name: 'FoundryClaudeBilledUsage_CL'
      description: 'Claude billed quantity and cost per day, resource, deployment, model and usage type, copied from Cost Management.'
      columns: claudeBilledColumns
    }
  }
}

resource claudeRatesTable 'Microsoft.OperationalInsights/workspaces/tables@2023-09-01' = {
  parent: workspace
  name: 'FoundryClaudeRates_CL'
  properties: {
    plan: 'Analytics'
    retentionInDays: historyRetentionInDays
    schema: {
      name: 'FoundryClaudeRates_CL'
      description: 'Anthropic\'s Claude list rates, as the copy job read them from Anthropic\'s pricing page on each run.'
      columns: claudeRatesColumns
    }
  }
}

output workspaceLocation string = workspace.location
