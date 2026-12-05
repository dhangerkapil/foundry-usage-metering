// The daily copy in an Automation account, new or existing: its own PowerShell 7.6 runtime environment, the
// Copy-FoundryBilledUsage runbook, a daily schedule and a one-time copy an hour after each deployment. azuredeploy.bicep
// deploys it in the account's resource group. It changes nothing else on the account: other runtime environments,
// runbooks and schedules stay as they are. One account runs one audit: the copy reads everything the account's identity
// can see, so a second audit in the same account would copy the first one's data, and the names below would clash.

@description('Name of the Automation account, in this resource group.')
param automationAccountName string

@description('Region of the Automation account.')
param location string

@description('Tags for the runtime environment and the runbook.')
param tags object = {}

@description('Where the Automation account downloads Copy-FoundryBilledUsage.ps1.')
param scriptUri string

@description('Parameters of every scheduled copy: SubscriptionId, DataCollectionRuleImmutableId and LogsIngestionEndpoint.')
param jobParameters object

@description('UTC hour of the daily copy.')
@minValue(0)
@maxValue(23)
param copyHourUtc int

@description('When the deployment started. The daily schedule starts the next day; the one-time copy runs an hour later.')
param deploymentTime string

@description('Resource ID of the audit\'s resource group. The runbook\'s description records it, so the Deploy to Azure form can tell which audit an account already runs: one account runs one audit.')
param auditResourceGroupId string

resource automation 'Microsoft.Automation/automationAccounts@2024-10-23' existing = {
  name: automationAccountName
}

// A runtime environment of the audit's own, so the account's other runtime environments, and the runbooks that use them,
// stay as they are. Bicep ships no type definitions for runtime environments yet, so it would warn BCP081.
#disable-next-line BCP081
resource runtime 'Microsoft.Automation/automationAccounts/runtimeEnvironments@2024-10-23' = {
  parent: automation
  name: 'PowerShell-76-billing-audit'
  location: location
  tags: tags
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
  tags: tags
  properties: {
    // The form reads 'Audit resource group: <id>' from here, so keep it last and without a trailing period.
    description: 'Copies billed usage, Claude\'s billed CCU, token metrics, deployments and Anthropic\'s list rates into the audit workspace. Audit resource group: ${toLower(auditResourceGroupId)}'
    runbookType: 'PowerShell'
    runtimeEnvironment: runtime.name
    publishContentLink: {
      uri: scriptUri
    }
    logProgress: false
    logVerbose: false
  }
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

// Azure Automation keeps one job schedule per runbook and schedule. Asked for another one, with a new ID, it returns the
// one it has, with the parameters it was created with, and reports success; and it never reuses the ID of a deleted job
// schedule, even in an account created again with the same name. So each deployment asks with an ID of its own: the
// first deployment, or the first one after the link was deleted, creates it, and later ones leave it as it is. Its
// parameters stay as first created, so what the copy reads follows the identity's roles.
resource dailyJob 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = {
  parent: automation
  #disable-next-line use-stable-resource-identifiers
  name: guid(automation.id, daily.name, runbook.name, deploymentTime)
  properties: {
    runbook: {
      name: runbook.name
    }
    schedule: {
      name: daily.name
    }
    parameters: jobParameters
  }
}

// One copy an hour after each deployment, once the new role assignments apply. Each deployment adds its own one-time
// schedule; Automation marks it expired after it runs.
var firstCopyUtc = dateTimeAdd(deploymentTime, 'PT1H')

resource firstCopy 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = {
  parent: automation
  #disable-next-line use-stable-resource-identifiers
  name: 'foundry-billing-audit-first-copy-${uniqueString(deploymentTime)}'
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
}

output runtimeEnvironmentName string = runtime.name
output firstCopyUtc string = firstCopyUtc
