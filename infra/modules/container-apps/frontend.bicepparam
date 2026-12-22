using './frontend.bicep'

param environmentName = readEnvironmentVariable('AZURE_ENV_NAME')
param location = readEnvironmentVariable('AZURE_LOCATION')
param deploymentId = readEnvironmentVariable('DEPLOYMENT_ID', '')
param expectedAppName = readEnvironmentVariable('FRONTEND_APP_NAME', '')
var publishedImage = readEnvironmentVariable('SERVICE_FRONTEND_IMAGE_NAME')
param imageName = !empty(publishedImage) ? publishedImage : fail('SERVICE_FRONTEND_IMAGE_NAME must contain the published image.')
param frontendBasicAuthSecret = readEnvironmentVariable('FRONTEND_BASIC_AUTH_SECRET', '')
param diagnosticsEnabled = bool(readEnvironmentVariable('DIAGNOSTICS_ENABLED', 'false'))
param diagnosticsBasicAuthSecret = readEnvironmentVariable('DIAGNOSTICS_BASIC_AUTH_SECRET', '')
param containerMinReplicas = int(readEnvironmentVariable('CONTAINER_MIN_REPLICAS', '0'))
param containerMaxReplicas = int(readEnvironmentVariable('CONTAINER_MAX_REPLICAS', '2'))