// Dependency-free, offline contract tests. No Azure login, ARM calls, container
// builds, package installs, generated files, or azd lifecycle commands.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const infra = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const root = resolve(infra, '..');
const bicep = process.env.BICEP_CLI_PATH || [
  join(homedir(), '.azure', 'bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep'),
  join(homedir(), '.azd', 'bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep'),
].find(existsSync) || 'bicep';
const cache = new Map();
const text = path => readFileSync(join(infra, path), 'utf8').replace(/^\uFEFF/, '').replace(/\r\n/g, '\n');
const json = path => JSON.parse(text(path));
const compiled = path => {
  if (!cache.has(path)) {
    cache.set(path, JSON.parse(execFileSync(bicep, ['build', join(infra, path), '--stdout'], {
      encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    })));
  }
  return cache.get(path);
};
const resources = template => Object.values(template.resources ?? {});
const resource = (template, type) => {
  const found = resources(template).filter(r => r.type === type && !r.existing);
  assert.equal(found.length, 1, `Exactly one created ${type}`);
  return found[0];
};
const nested = (template, name) => resources(template).find(r => r.name === name)?.properties.template;
const main = () => compiled('main.bicep');
const rg = () => resource(main(), 'Microsoft.Resources/deployments').properties.template;
const moduleTemplate = name => {
  const found = nested(rg(), name);
  assert.ok(found, `Module ${name} exists`);
  return found;
};
const roleDefinition = id => `[subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '${id}')]`;

// azd 1.35.1 / 1.37.0 BicepProvider.loadParameters, scalar/string Path B:
// JSON-marshal one parameter, envsubst the JSON text, then JSON-unmarshal it.
// Deliberately only supports the ${NAME[=default]} mappings used in this repo;
// replacing parsed values instead would hide the raw-tag JSON regression.
const substituteAzdStringParameter = (mapping, env) => JSON.parse(JSON.stringify(mapping).replace(
  /\$\{([A-Z_][A-Z0-9_]*)(?:=([^}]*))?\}/g,
  (_, name, fallback = '') => env[name] || fallback,
));
// Evaluate only the selected codec, separately from the exact compiled ARM
// dispatch asserted below. Bicep console can eagerly validate unused literals.
const suppliedResourceGroupTags = ({ resourceGroupTagsBase64 = '', resourceGroupTagsJson = '' } = {}) => (
  resourceGroupTagsBase64 === ''
    ? (resourceGroupTagsJson === '' ? {} : JSON.parse(resourceGroupTagsJson))
    : JSON.parse(Buffer.from(resourceGroupTagsBase64, 'base64').toString('utf8'))
);

test('subscription scope, explicit resource group, enforced single location and safety tags', () => {
  assert.match(main().$schema, /subscriptionDeploymentTemplate/);
  const group = resource(main(), 'Microsoft.Resources/resourceGroups');
  assert.equal(group.name, "[parameters('resourceGroupName')]");
  assert.equal(main().parameters.resourceGroupLocation.defaultValue, "[parameters('location')]");
  assert.equal(group.location, "[variables('deploymentLocation')]");
  assert.match(main().variables.deploymentLocation, /resourceGroupLocation.*location.*fail\(/);
  assert.equal(main().variables.tags,
    "[union(createObject('azd-env-name', parameters('environmentName'), 'pdf-rag-template', 'true'), if(empty(parameters('deploymentId')), createObject(), createObject('DeploymentId', parameters('deploymentId'))))]");
  assert.equal(resources(main()).length, 2);
  assert.equal(main().parameters.principalId.minLength, 36);
  assert.equal(main().parameters.principalId.maxLength, 36);
});

test('RG tags preserve supplied tags while ownership and optional DeploymentId take precedence', () => {
  const parameters = main().parameters;
  const mappings = json('main.parameters.json').parameters;
  for (const [parameter, env] of Object.entries({
    deploymentId: 'DEPLOYMENT_ID', resourceGroupTagsBase64: 'RESOURCE_GROUP_TAGS_BASE64',
  })) {
    assert.equal(parameters[parameter].type, 'string');
    assert.equal(parameters[parameter].defaultValue, '');
    assert.equal(mappings[parameter].value, `\${${env}=}`);
  }
  assert.equal(parameters.resourceGroupTagsJson.type, 'string');
  assert.equal(parameters.resourceGroupTagsJson.defaultValue, '');
  assert.equal(mappings.resourceGroupTagsJson, undefined, 'Legacy JSON is direct-Bicep only, never azd substituted');
  assert.doesNotMatch(text('main.parameters.json'), /RESOURCE_GROUP_TAGS_JSON/);
  const group = resource(main(), 'Microsoft.Resources/resourceGroups');
  assert.equal(group.tags,
    "[union(if(empty(parameters('resourceGroupTagsBase64')), if(empty(parameters('resourceGroupTagsJson')), createObject(), json(parameters('resourceGroupTagsJson'))), base64ToJson(parameters('resourceGroupTagsBase64'))), variables('tags'))]");
  const deployment = resource(main(), 'Microsoft.Resources/deployments');
  assert.equal(deployment.properties.parameters.tags.value, "[variables('tags')]");
  assert.equal(deployment.properties.parameters.deploymentId.value, "[parameters('deploymentId')]");
  for (const name of ['resourceGroupTagsJson', 'resourceGroupTagsBase64']) {
    assert.equal(deployment.properties.parameters[name], undefined,
      'Preserved RG tags must not propagate to child resources');
  }
});

test('azd scalar substitution reproduces the nonempty raw-JSON failure, not just a codec roundtrip', () => {
  const legacyMapping = { value: '${RESOURCE_GROUP_TAGS_JSON=}' };
  assert.equal(substituteAzdStringParameter(legacyMapping, { RESOURCE_GROUP_TAGS_JSON: '{}' }).value, '{}');
  assert.throws(() => substituteAzdStringParameter(legacyMapping, {
    RESOURCE_GROUP_TAGS_JSON: JSON.stringify({ CostCenter: 'shared' }),
  }), SyntaxError, 'Previously quoted JSON breaks before Bicep can consume it');
  const mappings = json('main.parameters.json').parameters;
  for (const env of [{}, { RESOURCE_GROUP_TAGS_BASE64: '' }]) {
    assert.equal(substituteAzdStringParameter(mappings.resourceGroupTagsBase64, env).value, '');
  }
});

test('actual azd tag mapping survives UTF-8 JSON with quotes, backslashes, newlines, commas and Unicode', () => {
  const mappings = json('main.parameters.json').parameters;
  const fixtures = [
    {},
    { CostCenter: 'shared', Owner: 'retained' },
    {
      'quote"key': 'say "hello", then \\continue',
      Path: 'C:\\shared\\tags\\', Lines: 'first\nsecond\r\nthird\tend',
      Unicode: '日本語・café・🛒・e\u0301', Empty: '',
      'azd-env-name': 'old', 'pdf-rag-template': 'false', DeploymentId: 'old',
    },
  ];
  for (const fixture of fixtures) {
    for (const indent of [undefined, 2]) {
      const raw = JSON.stringify(fixture, null, indent);
      const encoded = Buffer.from(raw, 'utf8').toString('base64');
      const env = { RESOURCE_GROUP_TAGS_BASE64: encoded, RESOURCE_GROUP_TAGS_JSON: 'stale "invalid\nJSON' };
      // Parse every real scalar mapping just as azd does. A leftover legacy raw
      // mapping would throw here even if the new Base64 mapping were correct.
      const resolved = Object.fromEntries(Object.entries(mappings).map(([name, mapping]) => [
        name, substituteAzdStringParameter(mapping, env).value,
      ]));
      assert.equal(resolved.resourceGroupTagsBase64, encoded);
      assert.equal(resolved.resourceGroupTagsJson, undefined);
      assert.deepEqual(Buffer.from(resolved.resourceGroupTagsBase64, 'base64'), Buffer.from(raw, 'utf8'));
      assert.deepEqual(suppliedResourceGroupTags(resolved), fixture);
      const expected = { ...fixture, 'azd-env-name': 'current', 'pdf-rag-template': 'true', DeploymentId: 'current-id' };
      const merged = { ...suppliedResourceGroupTags(resolved), 'azd-env-name': 'current', 'pdf-rag-template': 'true', DeploymentId: 'current-id' };
      assert.deepEqual(merged, expected, 'Existing caller tags survive; mandatory ownership and supplied deployment ID win');
    }
  }
});

test('tag transport selects Base64 exclusively when nonempty and legacy direct-Bicep JSON only when empty', () => {
  const legacy = { CostCenter: 'legacy', DeploymentId: 'previous-id' };
  const preferred = { CostCenter: 'preferred', Unicode: '日本語🛒' };
  const resourceGroupTagsJson = JSON.stringify(legacy);
  const resourceGroupTagsBase64 = Buffer.from(JSON.stringify(preferred), 'utf8').toString('base64');
  assert.deepEqual(suppliedResourceGroupTags(), {});
  assert.deepEqual(suppliedResourceGroupTags({ resourceGroupTagsBase64: '', resourceGroupTagsJson }), legacy);
  assert.deepEqual(suppliedResourceGroupTags({ resourceGroupTagsJson }), legacy);
  assert.deepEqual(suppliedResourceGroupTags({ resourceGroupTagsBase64, resourceGroupTagsJson }), preferred);
  assert.deepEqual(suppliedResourceGroupTags({ resourceGroupTagsBase64, resourceGroupTagsJson: 'invalid JSON' }), preferred);
  assert.deepEqual(suppliedResourceGroupTags({ resourceGroupTagsBase64: 'e30=', resourceGroupTagsJson }), {},
    'Encoded empty object is nonempty transport and must not fall back');
  assert.throws(() => suppliedResourceGroupTags({ resourceGroupTagsBase64: '', resourceGroupTagsJson: 'invalid JSON' }), SyntaxError);
  assert.throws(() => suppliedResourceGroupTags({
    resourceGroupTagsBase64: Buffer.from('invalid JSON', 'utf8').toString('base64'), resourceGroupTagsJson,
  }), SyntaxError, 'Invalid selected Base64 payload must not silently fall back to legacy tags');
  assert.deepEqual({ ...suppliedResourceGroupTags({ resourceGroupTagsJson }), 'azd-env-name': 'current', 'pdf-rag-template': 'true' }, {
    CostCenter: 'legacy', DeploymentId: 'previous-id', 'azd-env-name': 'current', 'pdf-rag-template': 'true',
  }, 'Without a new DeploymentId the existing tag is preserved');
});

test('DeploymentId reaches every existing tagged resource and both root and standalone service deployments', () => {
  const taggedTypes = {
    monitoring: ['Microsoft.OperationalInsights/workspaces'],
    'app-identities': ['Microsoft.ManagedIdentity/userAssignedIdentities', 'Microsoft.ManagedIdentity/userAssignedIdentities'],
    registry: ['Microsoft.ContainerRegistry/registries'],
    storage: ['Microsoft.Storage/storageAccounts'],
    foundry: ['Microsoft.CognitiveServices/accounts', 'Microsoft.CognitiveServices/accounts/projects'],
    'container-environment': ['Microsoft.App/managedEnvironments'],
  };
  for (const [name, types] of Object.entries(taggedTypes)) {
    const deployment = resources(rg()).find(item => item.name === name);
    assert.equal(deployment.properties.parameters.tags.value, "[parameters('tags')]", name);
    const tagged = resources(moduleTemplate(name)).filter(item => item.tags !== undefined);
    assert.deepEqual(tagged.map(item => item.type).sort(), types.sort(), name);
    for (const item of tagged) assert.equal(item.tags, "[parameters('tags')]", item.type);
  }
  for (const service of ['backend', 'frontend']) {
    const deployment = resources(rg()).find(item => item.name === service);
    assert.equal(deployment.properties.parameters.deploymentId.value, "[parameters('deploymentId')]");
    for (const template of [moduleTemplate(service), compiled(`modules/container-apps/${service}.bicep`)]) {
      assert.equal(template.parameters.deploymentId.defaultValue, '');
      assert.equal(template.variables.tags,
        `[union(createObject('azd-env-name', parameters('environmentName'), 'pdf-rag-template', 'true', 'azd-service-name', '${service}'), if(empty(parameters('deploymentId')), createObject(), createObject('DeploymentId', parameters('deploymentId'))))]`);
      assert.equal(resource(template, 'Microsoft.App/containerApps').tags, "[variables('tags')]");
    }
  }
});

test('six existing module areas and deterministic names shared with service revisions', () => {
  assert.deepEqual(readdirSync(join(infra, 'modules')).sort(), [
    'ai-search', 'container-apps', 'container-registry', 'foundry', 'monitoring', 'storage',
  ]);
  assert.match(text('resources.bicep'), /uniqueString\(subscription\(\)\.id, resourceGroup\(\)\.name, environmentName\)/);
  for (const service of ['backend', 'frontend']) {
    assert.match(text(`modules/container-apps/${service}.bicep`), /resourceNames\(uniqueString\(subscription\(\)\.id, resourceGroup\(\)\.name, environmentName\)\)/);
  }
  assert.doesNotMatch(text('naming.bicep'), /newGuid|utcNow/);
});

const expectedParameters = {
  environmentName: 'AZURE_ENV_NAME', location: 'AZURE_LOCATION', resourceGroupName: 'AZURE_RESOURCE_GROUP',
  deploymentId: 'DEPLOYMENT_ID', resourceGroupTagsBase64: 'RESOURCE_GROUP_TAGS_BASE64',
  deploymentPrincipalType: 'AZURE_PRINCIPAL_TYPE',
  principalId: 'AZURE_PRINCIPAL_ID', chatModelName: 'CHAT_MODEL_NAME',
  chatModelVersion: 'CHAT_MODEL_VERSION', chatDeploymentName: 'CHAT_MODEL_DEPLOYMENT_NAME',
  chatModelSku: 'CHAT_MODEL_SKU', chatModelCapacity: 'CHAT_MODEL_CAPACITY',
  embeddingModelName: 'EMBEDDING_MODEL_NAME', embeddingModelVersion: 'EMBEDDING_MODEL_VERSION',
  embeddingDeploymentName: 'EMBEDDING_MODEL_DEPLOYMENT_NAME', embeddingModelCapacity: 'EMBEDDING_MODEL_CAPACITY',
  embeddingDimensions: 'EMBEDDING_DIMENSIONS', allowedFrontendIpCidr: 'ALLOWED_FRONTEND_IP_CIDR',
  frontendBasicAuthSecret: 'FRONTEND_BASIC_AUTH_SECRET',
  frontendAuthMode: 'FRONTEND_AUTH_MODE', entraClientId: 'ENTRA_CLIENT_ID',
  entraTenantId: 'ENTRA_TENANT_ID', entraClientSecret: 'ENTRA_CLIENT_SECRET',
  diagnosticsEnabled: 'DIAGNOSTICS_ENABLED',
  diagnosticsBasicAuthSecret: 'DIAGNOSTICS_BASIC_AUTH_SECRET',
  containerMinReplicas: 'CONTAINER_MIN_REPLICAS', containerMaxReplicas: 'CONTAINER_MAX_REPLICAS',
  backendImageName: 'SERVICE_BACKEND_IMAGE_NAME',
  frontendImageName: 'SERVICE_FRONTEND_IMAGE_NAME',
  pdfPreviewEnabled: 'PDF_PREVIEW_ENABLED',
  storageNetworkAccess: 'STORAGE_NETWORK_ACCESS',
  preserveFoundryProjectAssociation: 'PRESERVE_FOUNDRY_PROJECT_ASSOCIATION',
  additionalStorageIpCidrs: 'ADDITIONAL_STORAGE_IP_CIDRS',
};

test('exact stable azd environment mappings and complete parameter coverage', () => {
  const mappings = json('main.parameters.json').parameters;
  assert.deepEqual(Object.keys(mappings).sort(), Object.keys(expectedParameters).sort());
  for (const [param, env] of Object.entries(expectedParameters)) {
    assert.match(mappings[param].value, new RegExp(`^\\$\\{${env}(?:=[^}]*)?\\}$`));
    assert.ok(main().parameters[param], param);
  }
  assert.deepEqual(Object.keys(main().parameters).sort(), [...Object.keys(expectedParameters), 'resourceGroupLocation', 'resourceGroupTagsJson'].sort());
  for (const key of ['chatModelName', 'chatModelVersion', 'principalId']) {
    assert.equal(main().parameters[key].defaultValue, undefined, `${key} must be required`);
  }
  for (const [key, value] of Object.entries({
    chatDeploymentName: 'chat', chatModelSku: 'GlobalStandard', chatModelCapacity: 10,
    embeddingModelName: 'text-embedding-3-small', embeddingModelVersion: '1', embeddingDeploymentName: 'embedding',
    embeddingModelCapacity: 10, embeddingDimensions: 1536, containerMinReplicas: 0, containerMaxReplicas: 2,
  })) assert.equal(main().parameters[key].defaultValue, value, key);
});

test('exact required 18 public outputs and output types', () => {
  const expected = [
    'AZURE_LOCATION', 'AZURE_RESOURCE_GROUP', 'AZURE_CONTAINER_REGISTRY_ENDPOINT', 'AZURE_CONTAINER_REGISTRY_NAME',
    'BACKEND_APP_NAME', 'FRONTEND_APP_NAME', 'FRONTEND_URL', 'AZURE_AI_PROJECT_ENDPOINT',
    'AZURE_LANGUAGE_ENDPOINT',
    'AZURE_STORAGE_ACCOUNT_NAME', 'AZURE_STORAGE_RESOURCE_ID', 'AZURE_STORAGE_CONTAINER_NAME',
    'FOUNDRY_ACCOUNT_ENDPOINT', 'AZURE_OPENAI_ENDPOINT', 'CHAT_MODEL_DEPLOYMENT_NAME',
    'EMBEDDING_MODEL_DEPLOYMENT_NAME', 'EMBEDDING_MODEL_NAME', 'EMBEDDING_DIMENSIONS',
  ];
  assert.deepEqual(Object.keys(main().outputs).sort(), expected.sort());
  assert.equal(main().outputs.EMBEDDING_DIMENSIONS.type, 'int');
  for (const [name, output] of Object.entries(main().outputs)) {
    if (name !== 'EMBEDDING_DIMENSIONS') assert.equal(output.type, 'string');
    assert.doesNotMatch(name, /SECRET|PASSWORD|KEY$/);
  }
});

test('Foundry stable APIs, system identities, no Search connection and explicit model selections', () => {
  const foundry = moduleTemplate('foundry');
  for (const r of resources(foundry)) assert.equal(r.apiVersion, '2026-07-01');
  const account = resource(foundry, 'Microsoft.CognitiveServices/accounts');
  assert.equal(account.kind, 'AIServices');
  assert.equal(account.sku.name, 'S0');
  assert.equal(account.identity.type, 'SystemAssigned');
  const accountProperties = foundry.variables.accountProperties;
  assert.equal(accountProperties.allowProjectManagement, true);
  assert.equal(accountProperties.disableLocalAuth, true);
  assert.equal(accountProperties.customSubDomainName, "[parameters('name')]");
  assert.equal(accountProperties.publicNetworkAccess, 'Enabled');
  assert.match(account.properties, /union\(variables\('accountProperties'\), if\(parameters\('preserveExistingProjectAssociation'\)/);
  assert.match(account.properties, /'associatedProjects', createArray\(parameters\('projectName'\)\), 'defaultProject', parameters\('projectName'\)/);
  assert.match(account.properties, /, createObject\(\)\)\)\]$/);
  assert.equal(foundry.parameters.preserveExistingProjectAssociation.defaultValue, false);
  const foundryDeployment = resources(rg()).find(r => r.name === 'foundry');
  assert.equal(main().parameters.preserveFoundryProjectAssociation.defaultValue, false);
  assert.equal(foundryDeployment.properties.parameters.preserveExistingProjectAssociation.value, "[parameters('preserveFoundryProjectAssociation')]");
  const project = resource(foundry, 'Microsoft.CognitiveServices/accounts/projects');
  assert.equal(project.identity.type, 'SystemAssigned');
  assert.ok(project.properties.displayName);
  assert.ok(project.properties.description);
  assert.equal(resources(foundry).filter(r => r.type.endsWith('/connections')).length, 0);
  const deployments = resources(foundry).filter(r => r.type.endsWith('/deployments'));
  assert.equal(deployments.length, 2);
  for (const deployment of deployments) {
    assert.equal(deployment.properties.model.format, 'OpenAI');
    assert.match(deployment.properties.model.name, /parameters\(/);
    assert.match(deployment.properties.model.version, /parameters\(/);
    assert.match(deployment.sku.capacity, /parameters\(/);
    assert.equal(deployment.properties.raiPolicyName, 'Microsoft.DefaultV2');
    assert.equal(deployment.properties.versionUpgradeOption, 'NoAutoUpgrade');
  }
  assert.match(foundry.outputs.accountEndpoint.value, /services\.ai\.azure\.com/);
  assert.match(foundry.outputs.projectEndpoint.value, /api\/projects/);
  assert.match(foundry.outputs.openAIEndpoint.value, /openai\.azure\.com/);
});

test('Language uses the existing AIServices custom subdomain and flows through outputs and both backend deployment paths', () => {
  const foundry = moduleTemplate('foundry');
  assert.deepEqual(resources(foundry).map(item => item.type).sort(), [
    'Microsoft.CognitiveServices/accounts',
    'Microsoft.CognitiveServices/accounts/deployments',
    'Microsoft.CognitiveServices/accounts/deployments',
    'Microsoft.CognitiveServices/accounts/projects',
  ], 'No detector child resource or additional account');
  const accounts = [];
  const inspectAccounts = template => {
    for (const item of resources(template)) {
      if (item.type === 'Microsoft.CognitiveServices/accounts' && !item.existing) accounts.push(item);
      if (item.properties?.template) inspectAccounts(item.properties.template);
    }
  };
  inspectAccounts(main());
  assert.equal(accounts.length, 1, 'Exactly the existing Foundry account is provisioned');
  assert.equal(foundry.outputs.languageEndpoint.type, 'string');
  assert.equal(foundry.outputs.languageEndpoint.value,
    "[format('https://{0}.cognitiveservices.azure.com', parameters('name'))]");
  assert.match(rg().outputs.languageEndpoint.value, /reference\(.*foundry.*\)\.outputs\.languageEndpoint\.value/);
  assert.match(main().outputs.AZURE_LANGUAGE_ENDPOINT.value, /reference\(.*\)\.outputs\.languageEndpoint\.value/);
  for (const template of [moduleTemplate('backend'), compiled('modules/container-apps/backend.bicep')]) {
    const env = resource(template, 'Microsoft.App/containerApps').properties.template.containers[0].env;
    assert.equal((env.match(/'name', 'AZURE_LANGUAGE_ENDPOINT'/g) ?? []).length, 1);
    assert.ok(env.includes(
      "createObject('name', 'AZURE_LANGUAGE_ENDPOINT', 'value', format('https://{0}.cognitiveservices.azure.com', variables('names').foundry))"));
  }
  for (const template of [main(), rg(), foundry, moduleTemplate('backend')]) {
    assert.deepEqual(Object.keys(template.parameters).filter(name => /language|pii|guardrail|confidence|detector/i.test(name)), [],
      'Mandatory input PII has no endpoint override, API version, enable switch or confidence customization');
  }
  for (const path of ['main.parameters.json', 'environments/poc/main.bicepparam', 'modules/container-apps/backend.bicepparam']) {
    assert.doesNotMatch(text(path), /AZURE_LANGUAGE_ENDPOINT|PII|GUARDRAIL|CONFIDENCE|DETECTOR/i);
  }
});

test('default compiled deployment has no Search resources, connections, grants or settings', () => {
  const created = [];
  const inspect = template => {
    for (const item of resources(template)) {
      if (!item.existing) created.push(item);
      if (item.properties?.template) inspect(item.properties.template);
    }
    assert.doesNotMatch(JSON.stringify(template.parameters ?? {}), /searchSku|searchPrincipalId|searchEndpoint|searchConnectionName|searchIndexName|searchQueryMode|semanticRankerEnabled|semanticConfiguration|semanticScoreThreshold|maxRetrievedDocuments|maxPagesPerDocument/);
    assert.doesNotMatch(JSON.stringify(template.outputs ?? {}), /AZURE_SEARCH_|AZURE_AI_SEARCH_CONNECTION_NAME|searchEndpoint|searchConnectionName/);
  };
  inspect(main());
  assert.equal(created.filter(item => item.type.startsWith('Microsoft.Search/')).length, 0);
  assert.equal(created.filter(item => item.properties?.category === 'CognitiveSearch').length, 0);
  assert.equal(created.filter(item => item.type === 'Microsoft.App/containerApps').length, 2);
  assert.equal(created.filter(item => item.type === 'Microsoft.CognitiveServices/accounts').length, 1);
  for (const item of created) {
    if (item.type === 'Microsoft.Authorization/roleAssignments') {
      assert.doesNotMatch(JSON.stringify(item), /Microsoft.Search|searchPrincipalId/);
    }
  }
  assert.doesNotMatch(JSON.stringify(main()), /7ca78c08-252a-4471-8644-bb5ff32d4ba0|8ebe5a00-799e-43f5-93ac-243d3dce84a7|1407120a-92aa-4202-b7e9-c0e197c71c8f/);
});

test('standalone legacy Search module retains Basic minimum, RBAC-only connectivity and free semantic tier', () => {
  const template = compiled('modules/ai-search/main.bicep');
  const search = resource(template, 'Microsoft.Search/searchServices');
  assert.equal(search.apiVersion, '2025-05-01');
  assert.equal(search.identity.type, 'SystemAssigned');
  assert.equal(search.properties.disableLocalAuth, true);
  assert.equal(search.properties.authOptions, undefined);
  assert.equal(search.properties.publicNetworkAccess, 'Enabled');
  assert.equal(search.properties.semanticSearch, 'free');
  assert.equal(search.properties.replicaCount, 1);
  assert.equal(search.properties.partitionCount, 1);
  assert.ok(template.parameters.sku.allowedValues.includes('standard'));
  assert.ok(!template.parameters.sku.allowedValues.includes('free'));
});

test('private source container, identity-only default and opt-in firewall with operator /31-/32 handling', () => {
  const storage = moduleTemplate('storage');
  const account = resource(storage, 'Microsoft.Storage/storageAccounts');
  assert.equal(account.properties.allowBlobPublicAccess, false);
  assert.equal(account.properties.allowSharedKeyAccess, false);
  assert.equal(account.properties.supportsHttpsTrafficOnly, true);
  assert.equal(account.properties.minimumTlsVersion, 'TLS1_2');
  assert.equal(account.properties.publicNetworkAccess, 'Enabled');
  assert.equal(account.properties.defaultToOAuthAuthentication, true);
  assert.equal(main().parameters.storageNetworkAccess.defaultValue, 'identity');
  assert.deepEqual(main().parameters.storageNetworkAccess.allowedValues, ['identity', 'restricted']);
  assert.equal(storage.parameters.networkAccess.defaultValue, 'identity');
  assert.equal(account.properties.networkAcls.defaultAction, "[if(equals(parameters('networkAccess'), 'restricted'), 'Deny', 'Allow')]");
  const storageDeployment = resources(rg()).find(r => r.name === 'storage');
  assert.equal(storageDeployment.properties.parameters.networkAccess.value, "[parameters('storageNetworkAccess')]");
  const rootDeployment = resource(main(), 'Microsoft.Resources/deployments');
  assert.equal(rootDeployment.properties.parameters.storageNetworkAccess.value, "[parameters('storageNetworkAccess')]");
  assert.equal(json('main.parameters.json').parameters.storageNetworkAccess.value, '${STORAGE_NETWORK_ACCESS=identity}');
  assert.equal(account.properties.networkAcls.bypass, 'AzureServices');
  for (const service of ['blob', 'file']) {
    assert.deepEqual(account.properties.encryption.services[service], { enabled: true, keyType: 'Account' });
  }
  assert.match(JSON.stringify(account.properties.networkAcls.ipRules), /operatorRules/);
  assert.match(storage.variables.operatorRules, /operatorNetwork/);
  assert.match(text('modules/storage/main.bicep'), /operatorNetwork!\.cidr >= 31/);
  assert.match(text('modules/storage/main.bicep'), /operatorNetwork!\.cidr == 31/);
  const container = resources(storage).find(r => r.type === 'Microsoft.Storage/storageAccounts/blobServices/containers' && r.name.includes("parameters('containerName')"));
  assert.equal(container.properties.publicAccess, 'None');
  assert.equal(container.name.includes("parameters('containerName')"), true);
});

test('exact role IDs, principal types and retained resource/container scopes (10 assignments)', () => {
  const roleModules = {
    'storage-roles': {
      blobReaderRoleId: '2a2b9908-6ea1-4ae2-8e65-a410df84e7d1',
      blobContributorRoleId: 'ba92f5b4-2d11-453d-a403-e96b0029c9fe',
    },
    'foundry-roles': {
      cognitiveServicesUserRoleId: 'a97b65f3-24c7-4388-baec-2e87135dc908',
      foundryUserRoleId: '53ca6127-db72-4b80-b1b0-d745d6d5456d',
      agentConsumerRoleId: 'eed3b665-ab3a-47b6-8f48-c9382fb1dad6',
    },
    'registry-roles': { acrPullRoleId: '7f951dda-4ed3-4680-a7ca-43fe172d538d' },
  };
  let count = 0;
  for (const [name, definitions] of Object.entries(roleModules)) {
    const template = moduleTemplate(name);
    assert.deepEqual(template.variables, Object.fromEntries(Object.entries(definitions).map(([k, v]) => [k, roleDefinition(v)])));
    for (const role of resources(template).filter(r => r.type === 'Microsoft.Authorization/roleAssignments')) {
      count += role.copy ? 2 : 1;
      assert.match(role.name, /^\[guid\(/);
      assert.equal(role.apiVersion, '2022-04-01');
      assert.ok(role.scope, 'Never assign at RG/subscription scope');
      assert.equal(role.properties.principalType, role.properties.principalId === "[parameters('deploymentPrincipalId')]"
        ? "[parameters('deploymentPrincipalType')]" : 'ServicePrincipal');
      if (name === 'storage-roles') assert.match(role.scope, /containers/);
    }
  }
  assert.equal(count, 10);
  const foundryRoles = resources(moduleTemplate('foundry-roles')).filter(r => r.type.endsWith('/roleAssignments'));
  const consumer = foundryRoles.find(r => r.properties.roleDefinitionId.includes('agentConsumerRoleId'));
  assert.match(consumer.scope, /projects/);
  assert.equal(consumer.properties.principalId, "[parameters('backendPrincipalId')]");
  const backendUser = foundryRoles.filter(r => r.properties.principalId === "[parameters('backendPrincipalId')]"
    && r.properties.roleDefinitionId === "[variables('foundryUserRoleId')]");
  assert.equal(backendUser.length, 1, 'Backend also requires Azure AI User');
  assert.equal(backendUser[0].scope, consumer.scope);
  assert.equal(backendUser[0].properties.principalType, 'ServicePrincipal');
  assert.match(backendUser[0].name, /backendPrincipalId.*foundryUserRoleId/);
  const project = foundryRoles.find(r => r.properties.principalId.includes('projectPrincipalId'));
  assert.doesNotMatch(project.scope, /projects/);
  const searchRoles = resources(compiled('modules/ai-search/roles.bicep')).filter(r => r.type.endsWith('/roleAssignments'));
  assert.equal(searchRoles.find(r => r.properties.principalId.includes('foundryPrincipalId')).properties.principalType, 'ServicePrincipal');
  assert.equal(searchRoles.find(r => r.properties.principalId.includes('deploymentPrincipalId')).properties.principalType, "[parameters('deploymentPrincipalType')]");
  const projectSearch = searchRoles.filter(r => r.properties.principalId === "[parameters('projectPrincipalId')]");
  assert.equal(projectSearch.length, 1, 'Project Search grants are one two-role loop');
  assert.ok(projectSearch[0].copy);
  assert.equal(projectSearch[0].properties.principalType, 'ServicePrincipal');
  assert.equal(projectSearch[0].scope, searchRoles.find(r => r.properties.principalId.includes('foundryPrincipalId')).scope);
  assert.match(projectSearch[0].name, /projectPrincipalId/);
  assert.match(projectSearch[0].properties.roleDefinitionId, /indexReaderRoleId.*serviceContributorRoleId/);
  assert.doesNotMatch(projectSearch[0].properties.roleDefinitionId, /indexContributorRoleId/);
  const backendSearch = searchRoles.filter(r => r.properties.principalId === "[parameters('backendPrincipalId')]");
  assert.equal(backendSearch.length, 1);
  assert.equal(backendSearch[0].properties.roleDefinitionId, "[variables('indexReaderRoleId')]");
  assert.equal(backendSearch[0].properties.principalType, 'ServicePrincipal');
  const backendStorage = resources(moduleTemplate('storage-roles')).filter(r =>
    r.properties?.principalId === "[parameters('backendPrincipalId')]");
  assert.equal(backendStorage.length, 1);
  assert.equal(backendStorage[0].properties.roleDefinitionId, "[variables('blobReaderRoleId')]");
  assert.match(backendStorage[0].scope, /containers/);
});

test('backend MI and local operator each receive Cognitive Services User on the account, retaining project grants', () => {
  const roles = resources(moduleTemplate('foundry-roles')).filter(item => item.type.endsWith('/roleAssignments'));
  const accountScope = roles.find(item => item.properties.principalId === "[parameters('backendPrincipalId')]"
    && item.properties.roleDefinitionId === "[variables('cognitiveServicesUserRoleId')]").scope;
  assert.doesNotMatch(accountScope, /projects/);
  const accountUsers = roles.filter(item => item.properties.roleDefinitionId === "[variables('cognitiveServicesUserRoleId')]");
  assert.deepEqual(accountUsers.map(item => item.properties.principalId).sort(), [
    "[parameters('backendPrincipalId')]", "[parameters('deploymentPrincipalId')]",
  ]);
  for (const principal of ['backendPrincipalId', 'deploymentPrincipalId']) {
    const grants = accountUsers.filter(item => item.properties.principalId === `[parameters('${principal}')]`);
    assert.equal(grants.length, 1, `${principal} has exactly one new account grant`);
    assert.equal(grants[0].scope, accountScope);
    assert.equal(grants[0].name,
      `[guid(resourceId('Microsoft.CognitiveServices/accounts', parameters('name')), parameters('${principal}'), variables('cognitiveServicesUserRoleId'))]`);
    assert.equal(grants[0].properties.principalType,
      principal === 'deploymentPrincipalId' ? "[parameters('deploymentPrincipalType')]" : 'ServicePrincipal');
    const projectGrants = roles.filter(item => item.properties.principalId === `[parameters('${principal}')]`
      && item.scope !== accountScope);
    assert.equal(projectGrants.length, principal === 'backendPrincipalId' ? 2 : 1, 'Existing project RBAC is retained');
    for (const grant of projectGrants) assert.match(grant.scope, /Microsoft\.CognitiveServices\/accounts\/projects/);
  }
});

test('operator roles accept service principals end-to-end, default to User and retain resource scopes', () => {
  const deployment = resource(main(), 'Microsoft.Resources/deployments');
  assert.equal(main().parameters.deploymentPrincipalType.defaultValue, 'User');
  assert.deepEqual(main().parameters.deploymentPrincipalType.allowedValues, ['User', 'ServicePrincipal']);
  assert.equal(json('main.parameters.json').parameters.deploymentPrincipalType.value, '${AZURE_PRINCIPAL_TYPE=User}');
  assert.equal(deployment.properties.parameters.deploymentPrincipalType.value, "[parameters('deploymentPrincipalType')]");
  assert.equal(rg().parameters.deploymentPrincipalType.defaultValue, 'User');
  assert.deepEqual(rg().parameters.deploymentPrincipalType.allowedValues, ['User', 'ServicePrincipal']);
  for (const [name, scope] of Object.entries({
    'storage-roles': /Microsoft\.Storage\/storageAccounts\/blobServices\/containers/,
    'foundry-roles': /Microsoft\.CognitiveServices\/accounts/,
  })) {
    const roles = resources(rg()).find(item => item.name === name);
    assert.equal(roles.properties.parameters.deploymentPrincipalId.value, "[parameters('principalId')]");
    assert.equal(roles.properties.parameters.deploymentPrincipalType.value, "[parameters('deploymentPrincipalType')]");
    const template = moduleTemplate(name);
    assert.equal(template.parameters.deploymentPrincipalType.defaultValue, 'User');
    assert.deepEqual(template.parameters.deploymentPrincipalType.allowedValues, ['User', 'ServicePrincipal']);
    const operatorRoles = resources(template).filter(item =>
      item.properties?.principalId === "[parameters('deploymentPrincipalId')]");
    assert.equal(operatorRoles.length, name === 'foundry-roles' ? 2 : 1, name);
    for (const role of operatorRoles) {
      assert.equal(role.properties.principalType, "[parameters('deploymentPrincipalType')]");
      assert.match(role.scope, scope);
    }
  }
});

test('project identity grants wait for Foundry project creation without Search dependencies', () => {
  const deployments = resources(rg());
  const foundryRoles = deployments.find(r => r.name === 'foundry-roles');
  assert.match(foundryRoles.properties.parameters.projectPrincipalId.value,
    /reference\(.*foundry.*\)\.outputs\.projectPrincipalId\.value/);
  assert.match(moduleTemplate('foundry').outputs.projectPrincipalId.value, /project.*identity\.principalId/);
  for (const roleModule of [foundryRoles]) {
    assert.ok(roleModule.dependsOn.some(d => d.includes('foundry')), `${roleModule.name} waits for Foundry`);
    assert.ok(!roleModule.dependsOn.some(d => d.includes('search')), `${roleModule.name} does not wait for Search`);
  }
});

test('managed identities, ACR Basic without admin and platform-only Log Analytics credentials', () => {
  const registry = resource(moduleTemplate('registry'), 'Microsoft.ContainerRegistry/registries');
  assert.equal(registry.sku.name, 'Basic');
  assert.equal(registry.properties.adminUserEnabled, false);
  assert.equal(registry.properties.policies.azureADAuthenticationAsArmPolicy.status, 'enabled');
  assert.equal(resources(moduleTemplate('app-identities')).length, 2);
  const environment = resource(moduleTemplate('container-environment'), 'Microsoft.App/managedEnvironments');
  assert.equal(environment.apiVersion, '2025-07-01');
  assert.equal(environment.properties.appLogsConfiguration.destination, 'log-analytics');
  assert.match(environment.properties.appLogsConfiguration.logAnalyticsConfiguration.sharedKey, /listKeys/);
  assert.equal(resource(moduleTemplate('monitoring'), 'Microsoft.OperationalInsights/workspaces').properties.retentionInDays, 30);
});

test('all RBAC and environment dependencies precede both ACA apps', () => {
  const deployments = resources(rg());
  const backend = deployments.find(r => r.name === 'backend');
  const frontend = deployments.find(r => r.name === 'frontend');
  for (const role of ['registry-roles', 'foundry-roles', 'storage-roles']) {
    for (const app of [backend, frontend]) assert.ok(app.dependsOn.some(d => d.includes(role) || d.includes(role.replace(/-([a-z])/g, (_, c) => c.toUpperCase()))), role);
  }
  assert.ok(frontend.dependsOn.some(d => d.includes('backend')));
  assert.ok(backend.dependsOn.some(d => /managedEnvironment|container-environment/.test(d)));
});

test('healthy official placeholder on 80; actual deployment ports and probes change atomically without CMD override', () => {
  for (const [service, targetPort] of [['backend', 8000], ['frontend', 8080]]) {
    const template = compiled(`modules/container-apps/${service}.bicep`);
    const app = resource(template, 'Microsoft.App/containerApps');
    const container = app.properties.template.containers[0];
    assert.equal(template.variables.bootstrap, "[empty(parameters('imageName'))]");
    assert.equal(template.variables.port, `[if(variables('bootstrap'), 80, ${targetPort})]`);
    assert.equal(app.properties.configuration.ingress.targetPort, "[variables('port')]");
    assert.equal(container.image, "[if(variables('bootstrap'), 'mcr.microsoft.com/k8se/quickstart:latest', parameters('imageName'))]");
    const probes = service === 'backend'
      ? JSON.stringify(container.copy.find(item => item.name === 'probes')) : container.probes;
    assert.match(probes, /healthProbes\(variables\('port'\), if\(variables\('bootstrap'\), '\/', '\/health'\)\)/);
    assert.equal(container.command, undefined);
    assert.equal(container.args, undefined);
    assert.equal(container.resources.cpu, service === 'backend' ? "[json('2.0')]" : "[json('0.5')]");
    assert.equal(container.resources.memory, service === 'backend' ? '4Gi' : '1Gi');
    assert.equal(app.identity.type, 'UserAssigned');
    assert.match(app.properties.configuration.registries[0].identity, /userAssignedIdentities/);
    assert.equal(app.properties.configuration.ingress.allowInsecure, false);
    assert.match(app.properties.template.scale, /replicaScale/);
    assert.deepEqual(template.functions[0].members.healthProbes.output.value.map(p => p.type), ['Startup', 'Readiness', 'Liveness']);
  }
});

test('backend root and standalone revisions override only real-image readiness and retain SQLite runtime paths', () => {
  for (const template of [moduleTemplate('backend'), compiled('modules/container-apps/backend.bicep')]) {
    const app = resource(template, 'Microsoft.App/containerApps');
    const container = app.properties.template.containers[0];
    const sharedProbes = "__bicep.healthProbes(variables('port'), if(variables('bootstrap'), '/', '/health'))";
    const probes = container.copy.filter(item => item.name === 'probes');
    assert.deepEqual(probes, [{
      name: 'probes',
      count: `[length(${sharedProbes})]`,
      input: `[union(${sharedProbes}[copyIndex('probes')], if(and(equals(${sharedProbes}[copyIndex('probes')].type, 'Readiness'), not(variables('bootstrap'))), createObject('httpGet', createObject('port', variables('port'), 'path', '/ready', 'scheme', 'HTTP')), createObject()))]`,
    }], 'Bootstrap keeps / on port 80; only application Readiness changes from /health to /ready');
    for (const probe of template.functions[0].members.healthProbes.output.value) {
      assert.deepEqual(probe.httpGet, { port: "[parameters('port')]", path: "[parameters('path')]", scheme: 'HTTP' });
    }
    for (const [name, value] of Object.entries({
      ANALYSIS_DATA_DIR: '/app/data',
      ANALYSIS_DB_PATH: '/app/data/sales.db',
      ANALYSIS_WORK_DIR: '/app/data/analysis-jobs',
      LOCAL_DIAGNOSTICS_ENABLED: 'false',
    })) {
      assert.equal((container.env.match(new RegExp(`'name', '${name}'`, 'g')) ?? []).length, 1, name);
      assert.ok(container.env.includes(`createObject('name', '${name}', 'value', '${value}')`), name);
    }
    assert.ok(container.env.includes("createObject('name', 'AZURE_CLIENT_ID', 'value', reference('identity').clientId)"));
    assert.ok(container.env.includes("createObject('name', 'AZURE_AI_PROJECT_ENDPOINT', 'value', format('https://{0}.services.ai.azure.com/api/projects/{1}', variables('names').foundry, variables('names').project))"));
    assert.ok(container.env.includes("createObject('name', 'CHAT_MODEL_DEPLOYMENT_NAME', 'value', parameters('chatDeploymentName'))"));
    assert.equal(app.properties.configuration.ingress.external, false);
    assert.equal(app.properties.template.scale, '[__bicep.replicaScale(1, 1)]', 'Keep local jobs on one always-on backend');
  }
});

test('backend and bootstrap internal only; authenticated frontend has no IP restriction; proxy origin server-side only', () => {
  const backend = resource(compiled('modules/container-apps/backend.bicep'), 'Microsoft.App/containerApps');
  const frontendTemplate = compiled('modules/container-apps/frontend.bicep');
  const frontend = resource(frontendTemplate, 'Microsoft.App/containerApps');
  assert.equal(backend.properties.configuration.ingress.external, false);
  assert.equal(frontend.properties.configuration.ingress.external, "[not(variables('bootstrap'))]");
  assert.match(frontendTemplate.outputs.FRONTEND_URL.value, /format\('https:\/\/\{0\}\.\{1\}'.*variables\('appName'\).*defaultDomain/);
  assert.doesNotMatch(frontendTemplate.outputs.FRONTEND_URL.value, /ingress\.fqdn/);
  const rules = frontend.properties.configuration.ingress.ipSecurityRestrictions;
  assert.deepEqual(rules, []);
  assert.doesNotMatch(JSON.stringify(frontendTemplate.variables), /additionalIpRules|operatorCidr/);
  assert.equal(frontendTemplate.parameters.allowedFrontendIpCidr, undefined);
  assert.equal(frontendTemplate.parameters.additionalFrontendIpCidrs, undefined);
  assert.equal(main().parameters.additionalFrontendIpCidrs, undefined);
  assert.equal(main().parameters.allowedFrontendIpCidr.defaultValue, '');
  const rootFrontend = resources(rg()).find(item => item.name === 'frontend');
  assert.deepEqual(resource(rootFrontend.properties.template, 'Microsoft.App/containerApps').properties.configuration.ingress.ipSecurityRestrictions, []);
  assert.equal(rootFrontend.properties.parameters.allowedFrontendIpCidr, undefined);
  assert.equal(rootFrontend.properties.parameters.additionalFrontendIpCidrs, undefined);
  const env = frontend.properties.template.containers[0].env;
  assert.match(JSON.stringify(env), /BACKEND_ORIGIN/);
  assert.match(JSON.stringify(env), /https:\/\//);
  assert.match(JSON.stringify(env), /reference\('backend'\)/);
  assert.match(JSON.stringify(env), /FRONTEND_BASIC_AUTH_SECRET.*secretRef.*frontend-basic-auth/);
  assert.equal(frontendTemplate.parameters.frontendBasicAuthSecret.type, 'securestring');
  assert.equal(main().parameters.frontendBasicAuthSecret.type, 'securestring');
  assert.match(frontend.properties.configuration.secrets,
    /^\[concat\(if\(variables\('entraMode'\), createArray\(.*\), if\(and\(variables\('bootstrap'\), empty\(parameters\('frontendBasicAuthSecret'\)\)\), createArray\(\), /);
  for (const name of ['frontend']) {
    const deployment = resources(rg()).find(item => item.name === name);
    assert.equal(deployment.properties.parameters.frontendBasicAuthSecret.value, "[parameters('frontendBasicAuthSecret')]");
  }
  const backendEnv = backend.properties.template.containers[0].env;
  for (const name of [
    'ANALYSIS_DATA_DIR', 'ANALYSIS_DB_PATH', 'ANALYSIS_WORK_DIR', 'LOCAL_DIAGNOSTICS_ENABLED',
    'AZURE_CLIENT_ID', 'AZURE_AI_PROJECT_ENDPOINT', 'AZURE_LANGUAGE_ENDPOINT',
    'CHAT_MODEL_DEPLOYMENT_NAME',
    'PDF_PREVIEW_ENABLED', 'AZURE_STORAGE_ACCOUNT_NAME', 'AZURE_STORAGE_CONTAINER_NAME',
    'AZURE_AI_PROJECTS_CONSOLE_LOGGING', 'AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING', 'CITATION_ALLOWED_HOSTS',
  ]) assert.ok(backendEnv.includes(`'name', '${name}'`), name);
  assert.ok(backendEnv.includes("'name', 'CITATION_ALLOWED_HOSTS', 'value', format('{0}.blob.{1}', variables('names').storage, environment().suffixes.storage)"));
});

test('bootstrap preserves secure input for exact retry recovery in root and standalone frontend without exposing it', () => {
  const rootDeployment = resource(main(), 'Microsoft.Resources/deployments');
  const frontendDeployment = resources(rg()).find(item => item.name === 'frontend');
  for (const deployment of [rootDeployment, frontendDeployment]) {
    assert.equal(deployment.properties.parameters.frontendBasicAuthSecret.value, "[parameters('frontendBasicAuthSecret')]");
  }
  const frontends = [moduleTemplate('frontend'), compiled('modules/container-apps/frontend.bicep')];
  for (const template of [main(), rg(), ...frontends]) {
    assert.equal(template.parameters.frontendBasicAuthSecret.type, 'securestring');
    assert.doesNotMatch(JSON.stringify(template.outputs ?? {}), /frontendBasicAuthSecret|FRONTEND_BASIC_AUTH_SECRET|frontend-basic-auth/);
  }
  for (const template of frontends) {
    const frontend = resource(template, 'Microsoft.App/containerApps');
    assert.equal(template.parameters.frontendBasicAuthSecret.defaultValue, '');
    assert.equal(template.variables.bootstrap, "[empty(parameters('imageName'))]");
    assert.equal(frontend.properties.configuration.ingress.external, "[not(variables('bootstrap'))]");
    // Only an empty bootstrap may omit the secret. Preserve supplied bytes for retry;
    // application images still fail closed when the secure input is missing.
    assert.ok(frontend.properties.configuration.secrets.includes(
      "if(and(variables('bootstrap'), empty(parameters('frontendBasicAuthSecret'))), createArray(), createArray(createObject('name', 'frontend-basic-auth', 'value', if(not(empty(parameters('frontendBasicAuthSecret'))), parameters('frontendBasicAuthSecret'), fail('FRONTEND_BASIC_AUTH_SECRET is required for application images.')))))"));
    assert.ok(frontend.properties.template.containers[0].env.includes(
      "if(variables('bootstrap'), createArray(), if(variables('entraMode'), createArray(createObject('name', 'FRONTEND_AUTH_MODE', 'value', 'entra')), createArray(createObject('name', 'FRONTEND_BASIC_AUTH_SECRET', 'secretRef', 'frontend-basic-auth'))))"));
    assert.ok(frontend.properties.template.containers[0].env.includes(
      "if(or(variables('bootstrap'), not(parameters('diagnosticsEnabled'))), createArray()"));
  }
});

test('azd two Docker services use infrastructure revision modules, remote builds, and no hooks', () => {
  const yaml = readFileSync(join(root, 'azure.yaml'), 'utf8').replace(/\r\n/g, '\n');
  assert.doesNotMatch(yaml, /^\s*hooks:/m);
  assert.match(yaml, /resourceGroup: \$\{AZURE_RESOURCE_GROUP\}/);
  assert.equal((yaml.match(/^  (?:backend|frontend):$/gm) ?? []).length, 2);
  for (const [service, project, dockerfile] of [
    ['backend', '.', 'apps/backend/Dockerfile.preview'],
    ['frontend', 'apps/frontend', 'Dockerfile'],
  ]) {
    const block = yaml.split(`  ${service}:\n`)[1].split(/^  \w+:$/m)[0];
    assert.equal(block.match(/^    project: (.+)$/m)?.[1], project);
    assert.match(block, /host: containerapp/);
    assert.match(block, /language: docker/);
    assert.equal(block.match(/^      path: (.+)$/m)?.[1], dockerfile);
    assert.match(block, /^      context: \.\n      remoteBuild: true$/m);
    assert.ok(existsSync(resolve(root, project, dockerfile)), `${service} Dockerfile resolves relative to its service project`);
    assert.match(block, new RegExp(`resourceName: \\$\\{${service.toUpperCase()}_APP_NAME\\}`));
    assert.match(block, new RegExp(`module: modules/container-apps/${service}`));
    assert.ok(existsSync(join(infra, `modules/container-apps/${service}.bicepparam`)));
  }
});

test('azd backend reuses the repository-root preview image with CSV, code, requirements and a writable SQLite location', () => {
  const dockerfile = readFileSync(join(root, 'apps/backend/Dockerfile.preview'), 'utf8');
  const ignoreRules = readFileSync(join(root, '.dockerignore'), 'utf8').trim().split(/\r?\n/);
  for (const source of ['apps/backend/requirements.txt', 'apps/backend/src', 'sample-data/ontology.json']) {
    assert.ok(existsSync(join(root, source)), `${source} is inside the repository-root build context`);
    assert.match(dockerfile, new RegExp(`^COPY(?: --chown=app:app)? ${source.replaceAll('.', '\\.')} `, 'm'));
  }
  // Any number of CSVs: every top-level sample-data CSV is sent and copied; the ontology selects tables.
  assert.match(dockerfile, /^COPY --chown=app:app sample-data\/\*\.csv \.\/data\/$/m);
  for (const source of ['apps/backend/requirements.txt', 'apps/backend/src', 'sample-data/ontology.json', 'sample-data/*.csv']) {
    const directory = source.slice(0, source.lastIndexOf('/'));
    const inclusion = Math.max(ignoreRules.indexOf(`!${source}`), ignoreRules.indexOf(`!${source}/`));
    assert.ok(inclusion > ignoreRules.indexOf(`${directory}/*`),
      `${source} must be explicitly included after its parent exclusion in .dockerignore`);
  }
  const ontology = JSON.parse(readFileSync(join(root, 'sample-data/ontology.json'), 'utf8').replace(/^\uFEFF/, ''));
  for (const entity of ontology.entities) {
    assert.ok(existsSync(join(root, 'sample-data', `${entity.source ?? entity.name}.csv`)), `${entity.name} has a CSV`);
  }
  assert.ok(ignoreRules.includes('!sample-data/'), '.dockerignore must include the parent data directory');
  assert.match(dockerfile, /ANALYSIS_DATA_DIR=\/app\/data/);
  assert.match(dockerfile, /ANALYSIS_DB_PATH=\/app\/data\/sales\.db/);
  assert.match(dockerfile, /ANALYSIS_WORK_DIR=\/app\/data\/analysis-jobs/);
  assert.doesNotMatch(dockerfile, /^COPY.*sample-data\/services\.csv/m);
  assert.match(dockerfile, /chown app:app \/app\/data/);
  assert.match(dockerfile, /^USER 10001:10001$/m);
  assert.match(dockerfile, /^CMD \["python", "-m", "uvicorn", "src\.preview:app",/m);
});

const serviceEnv = {
  ...process.env, AZURE_ENV_NAME: 'poc-test', AZURE_LOCATION: 'eastus',
  SERVICE_BACKEND_IMAGE_NAME: 'test.azurecr.io/backend:test', SERVICE_FRONTEND_IMAGE_NAME: 'test.azurecr.io/frontend:test',
  ALLOWED_FRONTEND_IP_CIDR: '203.0.113.10/32', CONTAINER_MIN_REPLICAS: '0', CONTAINER_MAX_REPLICAS: '2',
  DEPLOYMENT_ID: '', RESOURCE_GROUP_TAGS_BASE64: '', RESOURCE_GROUP_TAGS_JSON: '', AZURE_PRINCIPAL_TYPE: 'User',
};

test('standalone service parameter entry points retain DeploymentId and support unset/empty defaults', () => {
  for (const service of ['backend', 'frontend']) {
    for (const value of [undefined, '', 'automation-deployment-42']) {
      const env = { ...serviceEnv };
      if (value === undefined) delete env.DEPLOYMENT_ID; else env.DEPLOYMENT_ID = value;
      const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, `modules/container-apps/${service}.bicepparam`), '--stdout'], {
        encoding: 'utf8', env, maxBuffer: 4 * 1024 * 1024,
      }));
      const parameters = JSON.parse(result.parametersJson).parameters;
      assert.equal(parameters.deploymentId.value, value ?? '', service);
    }
  }
});

test('direct root parameters compile Base64 and legacy JSON separately with unset, empty and preferred payloads', () => {
  const baseEnv = { ...serviceEnv,
    AZURE_RESOURCE_GROUP: 'rg-poc-test', AZURE_PRINCIPAL_ID: '00000000-0000-0000-0000-000000000001',
    CHAT_MODEL_NAME: 'explicit-test-model', CHAT_MODEL_VERSION: 'explicit-version',
  };
  for (const name of ['DEPLOYMENT_ID', 'RESOURCE_GROUP_TAGS_BASE64', 'RESOURCE_GROUP_TAGS_JSON', 'AZURE_PRINCIPAL_TYPE']) delete baseEnv[name];
  const retainedTags = JSON.stringify({ CostCenter: 'shared', Owner: 'retained "日本語🛒"\\\nnext,line', 'azd-env-name': 'old', DeploymentId: 'old' });
  const encodedTags = Buffer.from(retainedTags, 'utf8').toString('base64');
  for (const overrides of [
    {},
    { DEPLOYMENT_ID: '', RESOURCE_GROUP_TAGS_BASE64: '', RESOURCE_GROUP_TAGS_JSON: '', AZURE_PRINCIPAL_TYPE: 'User' },
    { DEPLOYMENT_ID: 'automation-deployment-42', RESOURCE_GROUP_TAGS_JSON: retainedTags, AZURE_PRINCIPAL_TYPE: 'ServicePrincipal' },
    { RESOURCE_GROUP_TAGS_BASE64: encodedTags },
    { RESOURCE_GROUP_TAGS_BASE64: encodedTags, RESOURCE_GROUP_TAGS_JSON: 'invalid legacy JSON' },
    { RESOURCE_GROUP_TAGS_BASE64: '', RESOURCE_GROUP_TAGS_JSON: retainedTags },
  ]) {
    const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'environments/poc/main.bicepparam'), '--stdout'], {
      encoding: 'utf8', env: { ...baseEnv, ...overrides }, maxBuffer: 16 * 1024 * 1024,
    }));
    const parameters = JSON.parse(result.parametersJson).parameters;
    assert.equal(parameters.deploymentId.value, overrides.DEPLOYMENT_ID ?? '');
    assert.equal(parameters.resourceGroupTagsBase64.value, overrides.RESOURCE_GROUP_TAGS_BASE64 ?? '');
    assert.equal(parameters.resourceGroupTagsJson.value, overrides.RESOURCE_GROUP_TAGS_JSON ?? '');
    assert.equal(parameters.deploymentPrincipalType.value, overrides.AZURE_PRINCIPAL_TYPE ?? 'User');
    assert.equal(resource(JSON.parse(result.templateJson), 'Microsoft.Resources/resourceGroups').tags,
      resource(main(), 'Microsoft.Resources/resourceGroups').tags);
    assert.deepEqual(suppliedResourceGroupTags(Object.fromEntries(
      Object.entries(parameters).map(([name, parameter]) => [name, parameter.value]),
    )), overrides.RESOURCE_GROUP_TAGS_BASE64 || overrides.RESOURCE_GROUP_TAGS_JSON ? JSON.parse(retainedTags) : {});
  }
});

test('backend revisions preserve model settings but ignore stale Search environment overrides', () => {
  const template = compiled('modules/container-apps/backend.bicep');
  const backend = resource(template, 'Microsoft.App/containerApps');
  const env = backend.properties.template.containers[0].env;
  for (const [variable, parameter] of Object.entries({
    CHAT_MODEL_DEPLOYMENT_NAME: 'chatDeploymentName',
  })) assert.ok(env.includes(`'name', '${variable}', 'value', parameters('${parameter}')`), variable);
  for (const [variable, parameter] of Object.entries({
    PDF_PREVIEW_ENABLED: 'pdfPreviewEnabled',
  })) assert.ok(env.includes(`'name', '${variable}', 'value', string(parameters('${parameter}'))`), variable);
  assert.ok(!env.includes('AZURE_AI_AGENT_NAME'));
  assert.equal(template.parameters.pdfPreviewEnabled.defaultValue, false);
  assert.doesNotMatch(env, /'name', '(?:AZURE_SEARCH_|SEARCH_QUERY_MODE|SEMANTIC_|SEARCH_SEMANTIC_CONFIGURATION|MAX_RETRIEVED_DOCUMENTS|MAX_PAGES_PER_DOCUMENT)/);
  assert.ok(env.includes("'name', 'AZURE_STORAGE_ACCOUNT_NAME', 'value', variables('names').storage"));
  assert.ok(env.includes("'name', 'AZURE_STORAGE_CONTAINER_NAME', 'value', variables('names').documents"));
  assert.ok(env.includes("'name', 'AZURE_AI_PROJECTS_CONSOLE_LOGGING', 'value', 'false'"));
  assert.ok(env.includes("'name', 'AZURE_EXPERIMENTAL_ENABLE_GENAI_TRACING', 'value', 'false'"));
  const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'modules/container-apps/backend.bicepparam'), '--stdout'], {
    encoding: 'utf8', env: { ...serviceEnv,
      AZURE_LANGUAGE_ENDPOINT: 'https://caller-override.example.invalid',
      CHAT_MODEL_DEPLOYMENT_NAME: 'custom-chat', SEARCH_QUERY_MODE: 'hybrid',
      SEMANTIC_RANKER_ENABLED: 'false', SEARCH_SEMANTIC_CONFIGURATION: 'custom-semantic',
      SEMANTIC_SCORE_THRESHOLD: '2.5', MAX_RETRIEVED_DOCUMENTS: '2', MAX_PAGES_PER_DOCUMENT: '4',
      PDF_PREVIEW_ENABLED: 'true',
    },
  }));
  const parameters = JSON.parse(result.parametersJson).parameters;
  assert.equal(parameters.languageEndpoint, undefined, 'Caller endpoint is ignored; service redeploy derives the account hostname');
  for (const [name, value] of Object.entries({
    chatDeploymentName: 'custom-chat', pdfPreviewEnabled: true,
  })) assert.equal(parameters[name].value, value, name);
  assert.doesNotMatch(JSON.stringify(parameters), /searchIndexName|searchQueryMode|semanticRankerEnabled|semanticConfiguration|semanticScoreThreshold|maxRetrievedDocuments|maxPagesPerDocument/);
});

test('provisioning preserves model selection and backend identity without Search settings or roles', () => {
  const deployments = resources(rg());
  const backend = deployments.find(r => r.name === 'backend');
  for (const [parameter, value] of Object.entries({
    pdfPreviewEnabled: false,
  })) {
    assert.equal(main().parameters[parameter].defaultValue, value);
    assert.equal(moduleTemplate('backend').parameters[parameter].defaultValue, value);
    assert.equal(backend.properties.parameters[parameter].value, `[parameters('${parameter}')]`);
  }
  assert.equal(backend.properties.parameters.chatDeploymentName.value, "[parameters('chatDeploymentName')]");
  for (const name of ['storage-roles', 'foundry-roles']) {
    const roles = deployments.find(r => r.name === name);
    assert.match(roles.properties.parameters.backendPrincipalId.value, /backendPrincipalId/);
    assert.ok(roles.dependsOn.some(dependency => /identities|app-identities/.test(dependency)));
  }
  const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'environments/poc/main.bicepparam'), '--stdout'], {
    encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    env: { ...serviceEnv,
      AZURE_RESOURCE_GROUP: 'rg-poc-test', AZURE_PRINCIPAL_ID: '00000000-0000-0000-0000-000000000001',
      CHAT_MODEL_NAME: 'explicit-test-model', CHAT_MODEL_VERSION: 'explicit-version',
      CHAT_MODEL_DEPLOYMENT_NAME: 'custom-chat', SEARCH_QUERY_MODE: 'hybrid',
      SEMANTIC_RANKER_ENABLED: 'false', SEARCH_SEMANTIC_CONFIGURATION: 'custom-semantic',
      SEMANTIC_SCORE_THRESHOLD: '2.5', MAX_RETRIEVED_DOCUMENTS: '2', MAX_PAGES_PER_DOCUMENT: '4',
      PDF_PREVIEW_ENABLED: 'true',
    },
  }));
  const parameters = JSON.parse(result.parametersJson).parameters;
  assert.deepEqual(Object.keys(parameters).sort(), [...Object.keys(expectedParameters), 'resourceGroupTagsJson'].sort());
  for (const [parameter, value] of Object.entries({
    chatDeploymentName: 'custom-chat', pdfPreviewEnabled: true,
  })) assert.equal(parameters[parameter].value, value, parameter);
});

test('azd revision parameter compilation uses published image and typed integer defaults', () => {
  for (const service of ['backend', 'frontend']) {
    const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, `modules/container-apps/${service}.bicepparam`), '--stdout'], { encoding: 'utf8', env: serviceEnv, maxBuffer: 4 * 1024 * 1024 }));
    const parameters = JSON.parse(result.parametersJson).parameters;
    assert.equal(parameters.imageName.value, serviceEnv[`SERVICE_${service.toUpperCase()}_IMAGE_NAME`]);
    if (service === 'frontend') {
      assert.equal(parameters.containerMinReplicas.value, 0);
      assert.equal(parameters.containerMaxReplicas.value, 2);
    } else {
      assert.equal(parameters.containerMinReplicas, undefined);
      assert.equal(parameters.containerMaxReplicas, undefined);
    }
    assert.equal(parameters.location.value, 'eastus');
  }
});

test('revision deployment refuses unset and empty published image references', () => {
  for (const service of ['backend', 'frontend']) {
    const key = `SERVICE_${service.toUpperCase()}_IMAGE_NAME`;
    for (const value of [undefined, '']) {
      const env = { ...serviceEnv };
      if (value === undefined) delete env[key]; else env[key] = value;
      const result = spawnSync(bicep, ['build-params', join(infra, `modules/container-apps/${service}.bicepparam`), '--stdout'], { encoding: 'utf8', env });
      assert.notEqual(result.status, 0, `${service}: unset/empty image must fail closed`);
    }
  }
});

test('one application pair retains deterministic targets, identities and deployment ordering', () => {
  const deployments = resources(rg());
  assert.deepEqual(deployments.filter(r => ['backend', 'frontend', 'container-environment'].includes(r.name)).map(r => r.name).sort(),
    ['backend', 'container-environment', 'frontend']);
  assert.equal(deployments.filter(r => /vnet|network/.test(r.name)).length, 0);
  for (const name of ['backend', 'frontend', 'container-environment']) {
    assert.equal(deployments.find(r => r.name === name).condition, undefined);
  }
  for (const service of ['backend', 'frontend']) {
    const template = compiled(`modules/container-apps/${service}.bicep`);
    assert.equal(template.parameters.activeAppSlot, undefined);
    assert.equal(template.parameters.enableVnetAppSlot, undefined);
    assert.match(template.variables.appName, /expectedAppName/);
    assert.match(template.variables.appName, /fail\(/);
    const app = resource(template, 'Microsoft.App/containerApps');
    assert.equal(app.name, "[variables('appName')]");
    assert.match(app.properties.environmentId, /names.*managedEnvironment/);
    assert.match(JSON.stringify(app.identity), /names.*Identity/);
    const deployment = deployments.find(r => r.name === service);
    for (const role of ['registry-roles', 'foundry-roles', 'storage-roles']) {
      assert.ok(deployment.dependsOn.some(d => d.includes(role) || d.includes(role.replace(/-([a-z])/g, (_, character) => character.toUpperCase()))));
    }
  }
  const storage = compiled('modules/storage/main.bicep');
  assert.equal(storage.parameters.subnetIds, undefined);
  const account = resource(storage, 'Microsoft.Storage/storageAccounts');
  assert.equal(account.properties.networkAcls.defaultAction, "[if(equals(parameters('networkAccess'), 'restricted'), 'Deny', 'Allow')]");
  assert.deepEqual(account.properties.networkAcls.virtualNetworkRules, []);
});

test('single non-VNet environment retains the Consumption workload profile', () => {
  const template = compiled('modules/container-apps/environment.bicep');
  assert.equal(template.parameters.infrastructureSubnetId, undefined);
  const environment = resource(template, 'Microsoft.App/managedEnvironments');
  assert.equal(environment.properties.vnetConfiguration, undefined);
  assert.deepEqual(environment.properties.workloadProfiles, [{ name: 'Consumption', workloadProfileType: 'Consumption' }]);
});

test('Entra mode keeps the portal provider secret, drops Basic login and leaves only /health anonymous', () => {
  for (const template of [moduleTemplate('frontend'), compiled('modules/container-apps/frontend.bicep')]) {
    assert.deepEqual(template.parameters.frontendAuthMode.allowedValues, ['basic', 'entra']);
    assert.equal(template.parameters.frontendAuthMode.defaultValue, 'basic');
    assert.equal(template.parameters.entraClientSecret.type, 'securestring');
    assert.doesNotMatch(JSON.stringify(template.outputs ?? {}), /entraClientSecret|ENTRA_CLIENT_SECRET|microsoft-provider-authentication-secret/);
    assert.equal(template.variables.entraSecretName, 'microsoft-provider-authentication-secret');
    const app = resource(template, 'Microsoft.App/containerApps');
    assert.ok(app.properties.configuration.secrets.includes(
      "if(variables('entraMode'), createArray(createObject('name', variables('entraSecretName'), 'value', if(not(empty(parameters('entraClientSecret'))), parameters('entraClientSecret'), fail('ENTRA_CLIENT_SECRET is required when FRONTEND_AUTH_MODE is entra.'))))"));
    assert.ok(app.properties.configuration.secrets.includes(
      "if(variables('entraMode'), fail('Diagnostics Basic authentication is not supported when FRONTEND_AUTH_MODE is entra.')"));
    const auth = resource(template, 'Microsoft.App/containerApps/authConfigs');
    assert.equal(auth.condition, "[variables('entraMode')]");
    assert.equal(auth.name, "[format('{0}/{1}', variables('appName'), 'current')]");
    assert.deepEqual(auth.properties.platform, { enabled: true });
    assert.deepEqual(auth.properties.globalValidation, {
      unauthenticatedClientAction: 'RedirectToLoginPage', redirectToProvider: 'azureactivedirectory', excludedPaths: ['/health'],
    });
    assert.equal(auth.properties.login.allowedExternalRedirectUrls.length, 1);
    assert.match(auth.properties.login.allowedExternalRedirectUrls[0], /^\[format\('https:\/\/\{0\}\.\{1\}', variables\('appName'\), .*defaultDomain\)\]$/);
    const aad = auth.properties.identityProviders.azureActiveDirectory;
    assert.equal(aad.registration.clientSecretSettingName, "[variables('entraSecretName')]");
    assert.equal(aad.registration.clientId, "[variables('validEntraClientId')]");
    assert.equal(aad.registration.openIdIssuer, "[format('https://sts.windows.net/{0}/v2.0', variables('validEntraTenantId'))]");
    assert.deepEqual(aad.validation.allowedAudiences, ["[format('api://{0}', variables('validEntraClientId'))]"]);
    assert.match(template.variables.validEntraClientId, /fail\('ENTRA_CLIENT_ID must be the app registration GUID/);
    assert.match(template.variables.validEntraTenantId, /fail\('ENTRA_TENANT_ID must be the tenant GUID/);
  }
  const deployment = resources(rg()).find(item => item.name === 'frontend');
  for (const name of ['frontendAuthMode', 'entraClientId', 'entraTenantId', 'entraClientSecret']) {
    assert.equal(deployment.properties.parameters[name].value, `[parameters('${name}')]`, name);
  }
  assert.equal(main().parameters.entraClientSecret.type, 'securestring');
  const env = { ...serviceEnv, FRONTEND_AUTH_MODE: 'entra', ENTRA_CLIENT_ID: '11111111-2222-3333-4444-555555555555',
    ENTRA_TENANT_ID: '66666666-7777-8888-9999-000000000000', ENTRA_CLIENT_SECRET: 'fixture-only' };
  const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'modules/container-apps/frontend.bicepparam'), '--stdout'], {
    encoding: 'utf8', maxBuffer: 4 * 1024 * 1024, env,
  }));
  const parameters = JSON.parse(result.parametersJson).parameters;
  assert.deepEqual([parameters.frontendAuthMode.value, parameters.entraClientId.value, parameters.entraTenantId.value, parameters.entraClientSecret.value],
    ['entra', env.ENTRA_CLIENT_ID, env.ENTRA_TENANT_ID, 'fixture-only']);
  const basic = JSON.parse(JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'modules/container-apps/frontend.bicepparam'), '--stdout'], {
    encoding: 'utf8', maxBuffer: 4 * 1024 * 1024, env: serviceEnv,
  })).parametersJson).parameters;
  assert.equal(basic.frontendAuthMode.value, 'basic');
});

test('frontend revision parameters need no CIDRs and ignore retained legacy IP settings', () => {
  const env = { ...serviceEnv, ADDITIONAL_FRONTEND_IP_CIDRS: '175.107.152.215/32' };
  delete env.ALLOWED_FRONTEND_IP_CIDR;
  const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'modules/container-apps/frontend.bicepparam'), '--stdout'], {
    encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    env,
  }));
  const parameters = JSON.parse(result.parametersJson).parameters;
  assert.equal(parameters.allowedFrontendIpCidr, undefined);
  assert.equal(parameters.additionalFrontendIpCidrs, undefined);
});

test('Storage alone retains optional operator rules and requires them in restricted mode', () => {
  const template = compiled('modules/storage/main.bicep');
  assert.match(template.variables.operatorRules, /empty.*operatorIpCidr.*restricted.*fail\(/);
  assert.match(template.variables.operatorNetwork, /parseCidr.*operatorCidr/);
  assert.match(template.variables.operatorNetwork, /if\(empty.*null\(\).*parseCidr/);
  assert.equal(resource(template, 'Microsoft.Storage/storageAccounts').properties.networkAcls.ipRules,
    "[union(variables('operatorRules'), variables('additionalRules'))]");
  const storage = resources(rg()).find(item => item.name === 'storage');
  assert.equal(storage.properties.parameters.operatorIpCidr.value, "[parameters('allowedFrontendIpCidr')]");
});

test('diagnostics uses separate secure credentials, scoped Azure access and durable background execution', () => {
  assert.equal(main().parameters.diagnosticsEnabled.defaultValue, false);
  for (const template of [main(), rg(), moduleTemplate('backend'), moduleTemplate('frontend')]) {
    assert.equal(template.parameters.diagnosticsBasicAuthSecret.type, 'securestring');
    assert.doesNotMatch(JSON.stringify(template.outputs ?? {}), /diagnosticsBasicAuthSecret|DIAGNOSTICS_BASIC_AUTH_SECRET/);
  }
  for (const name of ['backend', 'frontend']) {
    const deployment = resources(rg()).find(r => r.name === name);
    assert.equal(deployment.properties.parameters.diagnosticsBasicAuthSecret.value, "[parameters('diagnosticsBasicAuthSecret')]");
    assert.equal(deployment.properties.parameters.diagnosticsEnabled.value, "[parameters('diagnosticsEnabled')]");
    const app = resource(moduleTemplate(name), 'Microsoft.App/containerApps');
    assert.match(app.properties.configuration.secrets, /diagnostics-basic-auth.*diagnosticsBasicAuthSecret/);
    assert.match(app.properties.template.containers[0].env, /DIAGNOSTICS_BASIC_AUTH_SECRET.*secretRef.*diagnostics-basic-auth/);
  }
  const monitoring = moduleTemplate('monitoring');
  const reader = resources(monitoring).find(r => r.type === 'Microsoft.Authorization/roleAssignments');
  assert.equal(reader.condition, "[parameters('diagnosticsEnabled')]");
  assert.match(reader.scope, /Microsoft\.OperationalInsights\/workspaces/);
  assert.equal(reader.properties.roleDefinitionId, roleDefinition('73c42c96-874c-492b-b04d-ab87d138a893'));
  const storage = moduleTemplate('storage');
  const writer = resources(storage).find(r => r.type === 'Microsoft.Authorization/roleAssignments');
  assert.match(writer.scope, /containers.*diagnostics/);
  assert.equal(writer.condition, "[parameters('diagnosticsEnabled')]");
  assert.equal(writer.properties.roleDefinitionId, roleDefinition('ba92f5b4-2d11-453d-a403-e96b0029c9fe'));
  const policy = resource(storage, 'Microsoft.Storage/storageAccounts/managementPolicies');
  assert.deepEqual(policy.properties.policy.rules[0].definition.filters.prefixMatch, ['diagnostics/summaries/']);
  assert.equal(policy.properties.policy.rules[0].definition.actions.baseBlob.delete.daysAfterModificationGreaterThan, 30);
  const backend = resource(moduleTemplate('backend'), 'Microsoft.App/containerApps');
  assert.equal(backend.properties.template.scale, '[__bicep.replicaScale(1, 1)]');
  assert.match(backend.properties.template.containers[0].env, /DIAGNOSTICS_WORKSPACE_ID.*customerId/);
  for (const service of ['backend', 'frontend']) {
    const result = JSON.parse(execFileSync(bicep, ['build-params', join(infra, `modules/container-apps/${service}.bicepparam`), '--stdout'], {
      encoding: 'utf8', maxBuffer: 4 * 1024 * 1024,
      env: { ...serviceEnv, DIAGNOSTICS_ENABLED: 'true', DIAGNOSTICS_BASIC_AUTH_SECRET: 'fixture-only' },
    }));
    const params = JSON.parse(result.parametersJson).parameters;
    assert.equal(params.diagnosticsEnabled.value, true);
    assert.equal(params.diagnosticsBasicAuthSecret.value, 'fixture-only');
  }
});

test('shared PoC configuration has exact agreed keys and safe incomplete operator/model fields', () => {
  assert.deepEqual(json('environments/poc/config.example.json'), {
    environmentName: 'poc', resourceGroupName: '', subscriptionId: '', location: 'japaneast', allowedFrontendIpCidr: '',
    chatModelName: '', chatModelVersion: '', chatModelDeploymentName: 'chat', chatModelSku: 'GlobalStandard', chatModelCapacity: 10,
    embeddingModelName: 'text-embedding-3-small', embeddingModelVersion: '1', embeddingModelDeploymentName: 'embedding',
    embeddingModelCapacity: 10, embeddingDimensions: 1536, containerMinReplicas: 0, containerMaxReplicas: 1,
    storageNetworkAccess: 'identity',
  });
  // A retained compatibility entry point must be a real, matching parameter file,
  // never the original comment-only stub. azd uses main.parameters.json instead.
  const compatibilityEnv = { ...serviceEnv, AZURE_RESOURCE_GROUP: 'rg-poc-test', AZURE_PRINCIPAL_ID: '00000000-0000-0000-0000-000000000001', CHAT_MODEL_NAME: 'explicit-test-model', CHAT_MODEL_VERSION: 'explicit-version' };
  delete compatibilityEnv.ALLOWED_FRONTEND_IP_CIDR;
  const compatibility = JSON.parse(execFileSync(bicep, ['build-params', join(infra, 'environments/poc/main.bicepparam'), '--stdout'], {
    encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
    env: compatibilityEnv,
  }));
  const params = JSON.parse(compatibility.parametersJson).parameters;
  assert.deepEqual(Object.keys(params).sort(), [...Object.keys(expectedParameters), 'resourceGroupTagsJson'].sort());
  assert.equal(params.resourceGroupName.value, 'rg-poc-test');
  assert.equal(params.allowedFrontendIpCidr.value, '');
  assert.equal(params.chatModelName.value, 'explicit-test-model');
  assert.equal(params.embeddingDimensions.value, 1536);
});
