import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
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
const compile = name => JSON.parse(execFileSync(bicep, ['build', join(infra, 'service-search', name), '--stdout'], {
  encoding: 'utf8', maxBuffer: 8 * 1024 * 1024,
}));
const main = compile('main.bicep');
const apps = compile('apps.bicep');
const resources = template => Object.values(template.resources ?? {}).filter(item => !item.existing);
const byType = (template, type) => resources(template).filter(item => item.type === type);
const nested = (template, name) => resources(template).find(item => item.name === name).properties.template;
const foundation = nested(main, 'benefit-search-foundation');

test('new foundation contains only preview infrastructure, not RAG or application placeholders', () => {
  assert.match(main.$schema, /subscriptionDeploymentTemplate/);
  const group = byType(main, 'Microsoft.Resources/resourceGroups')[0];
  assert.equal(group.name, "[parameters('resourceGroupName')]");
  assert.equal(group.tags.application, 'benefit-search-preview');
  const allowed = new Set([
    'Microsoft.Resources/resourceGroups', 'Microsoft.Resources/deployments',
    'Microsoft.OperationalInsights/workspaces', 'Microsoft.ManagedIdentity/userAssignedIdentities',
    'Microsoft.ContainerRegistry/registries', 'Microsoft.App/managedEnvironments',
    'Microsoft.Authorization/roleAssignments',
  ]);
  const visit = template => {
    for (const resource of resources(template)) {
      assert.ok(allowed.has(resource.type), `Unexpected resource type ${resource.type}`);
      if (resource.type === 'Microsoft.Resources/deployments') visit(resource.properties.template);
    }
  };
  visit(main);
  assert.equal(byType(nested(foundation, 'preview-identities'), 'Microsoft.ManagedIdentity/userAssignedIdentities').length, 2);
  const registry = byType(nested(foundation, 'preview-registry'), 'Microsoft.ContainerRegistry/registries')[0];
  assert.equal(registry.properties.adminUserEnabled, false);
  assert.equal(registry.properties.policies.azureADAuthenticationAsArmPolicy.status, 'enabled');
  const pullRoles = nested(foundation, 'preview-pull-roles');
  const role = byType(pullRoles, 'Microsoft.Authorization/roleAssignments')[0];
  assert.match(pullRoles.variables.acrPullRoleId, /7f951dda-4ed3-4680-a7ca-43fe172d538d/);
  assert.equal(role.properties.roleDefinitionId, "[variables('acrPullRoleId')]");
  assert.equal(role.properties.principalType, 'ServicePrincipal');
  const monitor = nested(foundation, 'preview-monitoring');
  assert.equal(monitor.parameters.diagnosticsEnabled.defaultValue, false);
  assert.equal(byType(monitor, 'Microsoft.Authorization/roleAssignments')[0].condition, "[parameters('diagnosticsEnabled')]");
});

test('real app images are isolated, HTTPS-only and ready for the existing updater', () => {
  const containers = byType(apps, 'Microsoft.App/containerApps');
  assert.equal(containers.length, 2);
  const backend = containers.find(app => app.name === "[parameters('backendAppName')]");
  const frontend = containers.find(app => app.name === "[parameters('frontendAppName')]");
  for (const [app, port, external] of [[backend, 8000, false], [frontend, 8080, true]]) {
    assert.equal(app.identity.type, 'UserAssigned');
    assert.equal(app.properties.configuration.activeRevisionsMode, 'Single');
    assert.equal(app.properties.configuration.ingress.targetPort, port);
    assert.equal(app.properties.configuration.ingress.external, external);
    assert.equal(app.properties.configuration.ingress.allowInsecure, false);
    assert.equal(app.properties.template.revisionSuffix, "[parameters('imageTag')]");
    assert.equal(app.properties.template.containers.length, 1);
    const container = app.properties.template.containers[0];
    assert.match(container.image, /service-search-(backend|frontend)/);
    assert.match(container.image, /parameters\('imageTag'\)/);
    assert.equal(container.command, undefined);
    assert.equal(container.args, undefined);
    assert.equal(app.properties.configuration.registries.length, 1);
  }
  const backendProbes = backend.properties.template.containers[0].copy.find(item => item.name === 'probes');
  assert.match(JSON.stringify(backendProbes), /\/ready/);
  assert.match(JSON.stringify(backendProbes), /\/health/);
  const backendEnv = Object.fromEntries(backend.properties.template.containers[0].env.map(item => [item.name, item.value]));
  assert.equal(backendEnv.SERVICE_SEARCH_DATA_PATH, '/app/data/services.csv');
  assert.equal(backendEnv.DIAGNOSTICS_ENABLED, 'false');
  assert.equal(backendEnv.LOCAL_DIAGNOSTICS_ENABLED, 'false');
  assert.ok(frontend.dependsOn.some(item => item.includes('backend')));
  assert.doesNotMatch(JSON.stringify(apps), /quickstart|:latest|CHAT_MODEL_DEPLOYMENT_NAME|AZURE_SEARCH_ENDPOINT/);
});

test('frontend uses a required secure parameter and secret reference from first creation', () => {
  assert.equal(apps.parameters.frontendBasicAuthSecret.type.toLowerCase(), 'securestring');
  assert.equal(apps.parameters.frontendBasicAuthSecret.defaultValue, undefined);
  const frontend = byType(apps, 'Microsoft.App/containerApps').find(app => app.name === "[parameters('frontendAppName')]");
  assert.deepEqual(frontend.properties.configuration.secrets, [
    { name: 'frontend-basic-auth', value: "[parameters('frontendBasicAuthSecret')]" },
  ]);
  const env = frontend.properties.template.containers[0].env;
  assert.deepEqual(env.find(item => item.name === 'FRONTEND_BASIC_AUTH_SECRET'),
    { name: 'FRONTEND_BASIC_AUTH_SECRET', secretRef: 'frontend-basic-auth' });
  assert.match(env.find(item => item.name === 'BACKEND_ORIGIN').value, /https:.*backend/);
  assert.equal(apps.outputs, undefined);
});

test('manual creation requires billing consent and shares the existing deployment lock', () => {
  const workflow = readFileSync(join(root, '.github', 'workflows', 'provision-service-search.yml'), 'utf8');
  const update = readFileSync(join(root, '.github', 'workflows', 'deploy-service-search.yml'), 'utf8');
  const concurrency = text => text.match(/group: (deploy-rag-.+)/)[1];
  assert.equal(concurrency(workflow), concurrency(update));
  assert.match(workflow, /workflow_dispatch:/);
  assert.match(workflow, /confirm_creation:[\s\S]*?default: false/);
  assert.match(workflow, /PREVIEW_CONFIRM_CREATION -cne 'true'/);
  assert.match(workflow, /FRONTEND_BASIC_AUTH_SECRET: \$\{\{ secrets.FRONTEND_AUTH \}\}/);
  assert.match(workflow, /id-token: write/);
  assert.doesNotMatch(workflow, /\n  (push|pull_request):|persist-credentials: true|azd provision/);
});

test('main-only diagnostics deployment reuses the updater, the lock and separate credentials', () => {
  const diagnostics = readFileSync(join(root, '.github', 'workflows', 'deploy-service-search-diagnostics.yml'), 'utf8').replace(/\r\n/g, '\n');
  const update = readFileSync(join(root, '.github', 'workflows', 'deploy-service-search.yml'), 'utf8');
  const concurrency = text => text.match(/group: (deploy-rag-.+)/)[1];
  assert.equal(concurrency(diagnostics), concurrency(update));
  assert.match(diagnostics, /workflow_dispatch:/);
  assert.doesNotMatch(diagnostics, /\n  (push|pull_request|pull_request_target|schedule):|persist-credentials: true|azd provision/);
  assert.match(diagnostics, /\n    if: github\.ref == 'refs\/heads\/main'\n/);
  assert.match(diagnostics, /id-token: write/);
  assert.match(diagnostics, /DIAGNOSTICS_BASIC_AUTH_SECRET: \$\{\{ secrets\.DIAGNOSTICS_AUTH \}\}/);
  assert.match(diagnostics, /FRONTEND_BASIC_AUTH_SECRET: \$\{\{ secrets\.FRONTEND_AUTH \}\}/);
  assert.match(diagnostics, /DIAGNOSTICS_AUTH must use a different username from FRONTEND_AUTH/);
  assert.equal([...diagnostics.matchAll(/-EnableDiagnostics/g)].length, 2);
  assert.match(diagnostics, /-DiagnosticsStorageAccountName \$env:PREVIEW_DIAGNOSTICS_STORAGE -Apply/);
  // Credential validation and local input checks precede every Azure sign-in.
  assert.ok(diagnostics.indexOf('Validate separate diagnostics authentication') < diagnostics.indexOf('Sign in with isolated Azure CLI OIDC'));
  assert.ok(diagnostics.indexOf('Validate inputs locally before login') < diagnostics.indexOf('Sign in with isolated Azure CLI OIDC'));
  // Inputs are passed through environment variables, never interpolated into run scripts.
  for (const run of diagnostics.matchAll(/ {8}run: \|\n((?: {10}[^\n]*\n|\n)+)/g)) assert.doesNotMatch(run[1], /\$\{\{/);
  // The existing, default updater keeps diagnostics disabled.
  assert.doesNotMatch(update, /Diagnostics|DIAGNOSTICS/);
});