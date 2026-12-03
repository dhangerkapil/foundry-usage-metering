// Claude (CCU) billing audit dashboard for Azure Monitor dashboards with Grafana.
//
// No Azure Managed Grafana instance is involved: the dashboard's panels query the audit workspace
// through the built-in Azure Monitor data source, as the person viewing the dashboard.
//
// Deploy it with Deploy-FoundryBillingAudit.ps1 -GrafanaDashboard, after main.bicep. The script
// fills in the audit workspace and the workbook link in grafana/claude-ccu-dashboard.json. A
// template function can't do it here: ARM limits a string in a template expression to 131,072
// characters, and the dashboard is longer.

@description('Region of the dashboard. The script uses the audit workspace\'s region.')
param location string = resourceGroup().location

@description('Name of the dashboard resource.')
param name string = 'claude-ccu-billing-audit'

@description('Dashboard JSON with the audit workspace and the workbook link filled in.')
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
