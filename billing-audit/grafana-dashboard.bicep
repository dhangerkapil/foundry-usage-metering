// One billing audit dashboard for Azure Monitor dashboards with Grafana. Deploy-FoundryBillingAudit.ps1 deploys it
// twice: grafana/foundry-billing-audit-dashboard.json (Azure OpenAI and other models billed in tokens) and
// grafana/claude-ccu-dashboard.json (Claude, billed in CCU).
//
// No Azure Managed Grafana instance is involved: the dashboard's panels query the audit workspace (and, for the
// request-level dashboard, the Foundry logs workspaces) through the built-in Azure Monitor data source, as the
// person viewing the dashboard.
//
// Deploy it with Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard, after main.bicep, or with a parameters file that
// Build-GrafanaDashboard.ps1 writes. Both scripts fill in the workspaces, the Foundry resources and the links in the
// dashboard JSON. A template function can't do it here: ARM limits a string in a template expression to 131,072
// characters, and the dashboards are longer.

@description('Region of the dashboard. The script uses the audit workspace\'s region.')
param location string = resourceGroup().location

@description('Name of the dashboard resource.')
param name string = 'claude-ccu-billing-audit'

@description('Dashboard JSON with its placeholders filled in.')
param serializedData string

@description('Tags shown for the dashboard in Dashboards with Grafana, separated by commas. Azure Monitor reads them from the Azure tag GrafanaDashboardTags, not from the dashboard JSON.')
param dashboardTags string = 'Claude,CCU,Billing audit'

@description('Tags for the dashboard resource.')
param tags object = {}

// Bicep ships no type definitions for this GA API version yet, so it would warn BCP081.
#disable-next-line BCP081
resource dashboard 'Microsoft.Dashboard/dashboards@2026-09-01' = {
  name: name
  location: location
  tags: union(tags, { GrafanaDashboardTags: dashboardTags })
  properties: {}
}

#disable-next-line BCP081
resource definition 'Microsoft.Dashboard/dashboards/dashboardDefinitions@2026-09-01' = {
  parent: dashboard
  name: 'default'
  properties: {
    serializedData: serializedData
  }
}

output dashboardResourceId string = dashboard.id
