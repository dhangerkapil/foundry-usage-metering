// Gives an identity a role on one Foundry resource. azuredeploy.bicep uses it for Monitoring Reader, so the daily copy can
// read the resource's token metrics and deployments, and nothing else in the resource group or subscription.
param accountName string

@description('Object ID of the identity, a service principal.')
param principalId string

@description('Role definition ID (the GUID).')
param roleDefinitionId string

resource account 'Microsoft.CognitiveServices/accounts@2024-10-01' existing = {
  name: accountName
}

resource assignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: account
  name: guid(toLower(account.id), principalId, roleDefinitionId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionId)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
