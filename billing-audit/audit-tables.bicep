// The two custom tables of the Foundry billing audit, in a workspace that already exists.
// main.bicep deploys this module into the workspace's resource group, which can be in any
// subscription.

@description('Name of the existing Log Analytics workspace.')
param workspaceName string

@description('Retention for both tables, in days.')
@minValue(30)
@maxValue(730)
param tableRetentionInDays int

@description('Columns of FoundryBilledUsage_CL.')
param billedColumns array

@description('Columns of FoundryGatewayRequests_CL.')
param gatewayColumns array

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

output workspaceLocation string = workspace.location
