using './backend.bicep'

param environmentName = readEnvironmentVariable('AZURE_ENV_NAME')
param location = readEnvironmentVariable('AZURE_LOCATION')
param deploymentId = readEnvironmentVariable('DEPLOYMENT_ID', '')
param expectedAppName = readEnvironmentVariable('BACKEND_APP_NAME', '')
// azd Publish saves this BEFORE invoking the service deployment module.
// Required here: unlike initial provisioning, a service deploy must not use a placeholder.
var publishedImage = readEnvironmentVariable('SERVICE_BACKEND_IMAGE_NAME')
param imageName = !empty(publishedImage) ? publishedImage : fail('SERVICE_BACKEND_IMAGE_NAME must contain the published image.')
param chatDeploymentName = readEnvironmentVariable('CHAT_MODEL_DEPLOYMENT_NAME', 'chat')
param pdfPreviewEnabled = bool(readEnvironmentVariable('PDF_PREVIEW_ENABLED', 'false'))
param diagnosticsEnabled = bool(readEnvironmentVariable('DIAGNOSTICS_ENABLED', 'false'))
param diagnosticsBasicAuthSecret = readEnvironmentVariable('DIAGNOSTICS_BASIC_AUTH_SECRET', '')