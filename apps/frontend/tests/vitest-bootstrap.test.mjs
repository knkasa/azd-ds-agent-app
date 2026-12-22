import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { realpathSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const frontend = realpathSync.native(fileURLToPath(new URL('..', import.meta.url)));
const launcher = fileURLToPath(new URL('../scripts/run-vitest.mjs', import.meta.url));
const probe = `data:text/javascript,${encodeURIComponent(`
  process.on('exit', () => console.log('vitest-bootstrap-state:' + JSON.stringify({
    cwd: process.cwd(), args: process.argv.slice(2),
  })));
`)}`;
const drives = process.platform === 'win32' ? ['lowercase', 'uppercase'] : ['native'];

for (const drive of drives) {
  test(`Vitest starts with a canonical cwd from the ${drive} path and forwards arguments`, () => {
    const spelling = (value) => value.replace(/^[a-z]:/i, (prefix) =>
      drive === 'lowercase' ? prefix.toLowerCase() : prefix.toUpperCase());
    const result = spawnSync(process.execPath, ['--import', probe, spelling(launcher), '--help'], {
      cwd: spelling(frontend), encoding: 'utf8', timeout: 30_000,
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /vitest/i);
    const state = result.stdout.match(/^vitest-bootstrap-state:(.+)$/m);
    assert.ok(state, 'the launcher must reach the CLI in the same process');
    assert.deepEqual(JSON.parse(state[1]), { cwd: frontend, args: ['--help'] });
  });
}

test('the launcher preserves a failing Vitest CLI exit status', () => {
  const result = spawnSync(process.execPath, [launcher, '--bootstrap-invalid-option'], {
    cwd: frontend, encoding: 'utf8', timeout: 30_000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /Unknown option/);
});