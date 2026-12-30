targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location
@description('Short unique prefix used in resource names.')
param namePrefix string
@description('Container image for the fetcher, ideally pinned to a commit SHA.')
param fetcherImage string
@description('Grafana image. Must contain the dashboard and provisioning files.')
param grafanaImage string
@description('Resource group containing the existing Azure Container Registry.')
param acrResourceGroupName string = resourceGroup().name
@description('UTC hour at which the scheduled fetch window begins, inclusive.')
@minValue(0)
@maxValue(23)
param scheduleStartHour int = 6
@description('UTC hour at which the scheduled fetch window ends, inclusive.')
@minValue(0)
@maxValue(23)
param scheduleEndHour int = 21

@secure()
param garminEmail string
@secure()
param garminBase64Password string
@secure()
param influxPassword string
@secure()
param grafanaAdminPassword string

var suffix = uniqueString(subscription().id, resourceGroup().id, namePrefix)
var storageName = take(toLower(replace('${namePrefix}${suffix}', '-', '')), 24)
var envName = '${namePrefix}-aca'
var appName = '${namePrefix}-grafana'
var influxName = '${namePrefix}-influx'
var jobName = '${namePrefix}-fetch'
var schedule = '0 ${scheduleStartHour}-${scheduleEndHour} * * *'

resource workspace 'Microsoft.OperationalInsights/workspaces@2022-10-01' = {
  name: '${namePrefix}-logs'
  location: location
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true
  }
}

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: 'butlerpaul1'
  scope: resourceGroup(acrResourceGroupName)
}

resource shares 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = [for share in [ 'influx-data', 'grafana-data', 'garmin-tokens' ]: {
  parent: fileService
  name: share
  properties: { enabledProtocols: 'SMB' }
}]
resource fileService 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = {
  parent: storage
  name: 'default'
}
var storageKey = storage.listKeys().keys[0].value

resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: envName
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: workspace.properties.customerId
        sharedKey: workspace.listKeys().primarySharedKey
      }
    }
  }
}

resource envFiles 'Microsoft.App/managedEnvironments/storages@2024-03-01' = [for share in [ 'influx-data', 'grafana-data', 'garmin-tokens' ]: {
  parent: env
  name: share
  properties: {
    azureFile: {
      accountName: storage.name
      accountKey: storageKey
      accessMode: 'ReadWrite'
      shareName: share
    }
  }
}]

resource influx 'Microsoft.App/containerApps@2024-03-01' = {
  name: influxName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    managedEnvironmentId: env.id
    configuration: {
      ingress: { external: false, targetPort: 8086, transport: 'http' }
      secrets: [ { name: 'influx-password', value: influxPassword } ]
    }
    template: {
      minReplicas: 0
      maxReplicas: 1
      scale: { rules: [ { name: 'http', http: { metadata: { concurrentRequests: '10' } } } ] }
      containers: [ {
        name: 'influxdb'
        image: 'influxdb:1.11'
        resources: { cpu: json('0.5'), memory: '1Gi' }
        env: [
          { name: 'INFLUXDB_DB', value: 'GarminStats' }
          { name: 'INFLUXDB_USER', value: 'influxdb_user' }
          { name: 'INFLUXDB_USER_PASSWORD', secretRef: 'influx-password' }
        ]
        volumeMounts: [ { volumeName: 'influx-data', mountPath: '/var/lib/influxdb' } ]
      } ]
      volumes: [ { name: 'influx-data', storageType: 'AzureFile', storageName: 'influx-data' } ]
    }
  }
}

resource grafana 'Microsoft.App/containerApps@2024-03-01' = {
  name: appName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    managedEnvironmentId: env.id
    configuration: {
      registries: [ { server: 'butlerpaul1.azurecr.io', identity: 'system' } ]
      ingress: {
        external: true
        targetPort: 3000
        transport: 'http'
        allowInsecure: false
      }
      secrets: [
        { name: 'grafana-password', value: grafanaAdminPassword }
        { name: 'influx-password', value: influxPassword }
      ]
    }
    template: {
      minReplicas: 0
      maxReplicas: 1
      containers: [ {
        name: 'grafana'
        image: grafanaImage
        resources: { cpu: json('0.5'), memory: '1Gi' }
        env: [
          { name: 'GF_SECURITY_ADMIN_USER', value: 'admin' }
          { name: 'GF_SECURITY_ADMIN_PASSWORD', secretRef: 'grafana-password' }
          { name: 'INFLUXDB_PASSWORD', secretRef: 'influx-password' }
          { name: 'INFLUXDB_URL', value: 'http://${influxName}' }
          { name: 'GF_PLUGINS_PREINSTALL', value: 'marcusolsson-hourly-heatmap-panel' }
        ]
        volumeMounts: [ { volumeName: 'grafana-data', mountPath: '/var/lib/grafana' } ]
      } ]
      volumes: [ { name: 'grafana-data', storageType: 'AzureFile', storageName: 'grafana-data' } ]
    }
  }
}

resource fetchJob 'Microsoft.App/jobs@2024-03-01' = {
  name: jobName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    environmentId: env.id
    configuration: {
      registries: [ { server: 'butlerpaul1.azurecr.io', identity: 'system' } ]
      triggerType: 'Schedule'
      replicaTimeout: 3600
      replicaRetryLimit: 1
      scheduleTriggerConfig: {
        cronExpression: schedule
        parallelism: 1
        replicaCompletionCount: 1
      }
      secrets: [
        { name: 'garmin-email', value: garminEmail }
        { name: 'garmin-password', value: garminBase64Password }
        { name: 'influx-password', value: influxPassword }
      ]
    }
    template: {
      containers: [ {
        name: 'fetcher'
        image: fetcherImage
        command: [ 'uv', 'run', 'garmin_grafana/garmin_fetch.py' ]
        resources: { cpu: json('0.5'), memory: '1Gi' }
        env: [
          { name: 'RUN_ONCE', value: 'true' }
          { name: 'INFLUXDB_HOST', value: influxName }
          { name: 'INFLUXDB_PORT', value: '8086' }
          { name: 'INFLUXDB_USERNAME', value: 'influxdb_user' }
          { name: 'INFLUXDB_PASSWORD', secretRef: 'influx-password' }
          { name: 'INFLUXDB_DATABASE', value: 'GarminStats' }
          { name: 'GARMINCONNECT_EMAIL', secretRef: 'garmin-email' }
          { name: 'GARMINCONNECT_BASE64_PASSWORD', secretRef: 'garmin-password' }
        ]
        volumeMounts: [ { volumeName: 'garmin-tokens', mountPath: '/home/appuser/.garminconnect' } ]
      } ]
      volumes: [ { name: 'garmin-tokens', storageType: 'AzureFile', storageName: 'garmin-tokens' } ]
    }
  }
}

module acrPull './modules/acr-pull.bicep' = {
  name: 'acr-pull-role-assignments'
  scope: resourceGroup(acrResourceGroupName)
  params: {
    registryName: acr.name
    grafanaPrincipalId: grafana.identity.principalId
    fetcherPrincipalId: fetchJob.identity.principalId
  }
}

output grafanaUrl string = grafana.properties.configuration.ingress.fqdn
output scheduledCronUtc string = schedule
