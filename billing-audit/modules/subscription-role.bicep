// Gives an identity a role on a subscription. azuredeploy.bicep uses it for Cost Management Reader on each subscription
// whose billed usage the daily copy reads.
targetScope = 'subscription'

@description('Object ID of the identity, a service principal.')
param principalId string

@description('Role definition ID (the GUID).')
param roleDefinitionId string

resource assignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  // Lowercased so a resource ID typed in another case gives the same name on the next deployment.
  name: guid(toLower(subscription().id), principalId, roleDefinitionId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionId)
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
