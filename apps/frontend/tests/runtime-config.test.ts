// @vitest-environment node
import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import bcrypt from 'bcryptjs';

const read = (name: string) => readFileSync(new URL(`../${name}`, import.meta.url), 'utf8');
const template = read('nginx/default.conf.template');
const dockerfile = read('Dockerfile');
const hook = read('nginx/15-runtime-env.envsh');
const shell = process.platform === 'win32'
  ? [
    path.join(process.env.ProgramFiles ?? 'C:\\Program Files', 'Git', 'bin', 'bash.exe'),
    path.join(process.env.LOCALAPPDATA ?? '', 'Programs', 'Git', 'bin', 'bash.exe'),
  ].find(existsSync) ?? ''
  : '/bin/sh';
const testAuthSecret = `test-user:$2b$12$${'a'.repeat(53)}`;

describe('operator credential generation', () => {
  const generate = (input: object) => spawnSync(process.execPath, [
    fileURLToPath(new URL('../scripts/hash-basic-auth.mjs', import.meta.url)),
  ], { input: JSON.stringify(input), encoding: 'utf8' });
  const password = 'local-test-fixture-only';

  it('creates a cost-12 hash that verifies without echoing the password', () => {
    const result = generate({ username: 'test-user', password, confirmation: password });
    expect(result.status).toBe(0);
    expect(result.stdout).toMatch(/^test-user:\$2[by]\$12\$[./A-Za-z0-9]{53}$/);
    expect(bcrypt.compareSync(password, result.stdout.slice('test-user:'.length))).toBe(true);
    expect(result.stdout + result.stderr).not.toContain(password);
  });

  it.each([
    { username: 'bad:user', password, confirmation: password },
    { username: 'test-user\n', password, confirmation: password },
    { username: 'test-user', password: 'short', confirmation: 'short' },
    { username: 'test-user', password, confirmation: 'different' },
    { username: 'test-user', password: 'a'.repeat(73), confirmation: 'a'.repeat(73) },
    { username: 'test-user', password: '\u3042'.repeat(25), confirmation: '\u3042'.repeat(25) },
    { username: 'test-user', password: `${password}\n`, confirmation: `${password}\n` },
  ])('rejects invalid credentials without emitting a hash %#', input => {
    const result = generate(input);
    expect(result.status).toBe(2);
    expect(result.stdout).toBe('');
    expect(result.stderr).toContain('Invalid credentials');
    expect(result.stderr).not.toContain(input.password);
  });
});

describe('container and Nginx configuration', () => {
  it('protects the entire app except exact health and strips credentials upstream', () => {
    expect(template).toContain('auth_basic "${NGINX_APP_AUTH_REALM}";');
    expect(hook).toContain('basic) NGINX_APP_AUTH_REALM="Knowledge Assistant" ;;');
    expect(template).toContain('auth_basic_user_file /tmp/nginx-auth/users;');
    expect(template).toMatch(/location = \/health\s*\{\s*auth_basic off;/);
    expect(template.match(/auth_basic off;/g)).toHaveLength(1);
    expect(template).toContain('proxy_set_header Authorization "";');
    expect(template).toContain('error_log /dev/stderr crit;');
    expect(template).toMatch(/auth_basic_user_file[^;]+;\s*access_log off;/);
  });

  it('requires the Entra principal header in Entra mode on every path except exact health', () => {
    expect(template).toMatch(/map "\$\{NGINX_FRONTEND_AUTH_MODE\}:\$http_x_ms_client_principal_id" \$frontend_identity_missing \{\s*default 0;\s*"entra:" 1;\s*\}/);
    const server = template.split('server {')[1];
    const guard = server.indexOf('if ($frontend_identity_required) {\n        return 401;');
    expect(guard).toBeGreaterThan(0);
    expect(server.indexOf('if ($uri = /health) {\n        set $frontend_identity_required 0;')).toBeLessThan(guard);
    expect(guard).toBeLessThan(server.indexOf('location '));
    expect(template.match(/set \$frontend_identity_required 0;/g)).toHaveLength(1);
  });

  it('isolates the direct diagnostics page and API from ordinary app credentials', () => {
    for (const route of ['/diagnostics', '/diagnostics/', '/api/diagnostics']) {
      const block = template.split(`location = ${route} {`)[1]?.split('\n    }')[0];
      expect(block).toContain('auth_basic "Knowledge Diagnostics"');
      expect(block).toContain('auth_basic_user_file /tmp/nginx-auth/diagnostics');
      expect(block).toContain('limit_req zone=diagnostics');
    }
    expect(template).toContain('proxy_set_header Authorization $http_authorization;');
    expect(template).toContain('auth_basic_user_file /tmp/nginx-auth/assets;');
    expect(read('src/App.tsx')).not.toContain('/diagnostics');
    expect(read('src/main.tsx')).toContain('if (!diagnosticsPage) installGlobalErrorReporting()');
  });

  it('declares Japanese page metadata without introducing external fonts', () => {
    const html = read('index.html');
    expect(html).toContain('<html lang="ja">');
    expect(html).toContain('<title>Data Science Assistant | デモ</title>');
    expect(html).toContain('SQLとPythonで分析');
    expect(read('src/styles.css')).toContain('"Yu Gothic UI"');
    expect(html).not.toMatch(/fonts\.googleapis|fonts\.gstatic/);
  });

  it('serves PDF workers/assets locally and suppresses identifier-bearing API access logs', () => {
    const csp = template.match(/add_header Content-Security-Policy "([^"]+)" always;/)?.[1];
    expect(csp).toContain("worker-src 'self'");
    expect(csp).toContain("object-src 'none'");
    expect(csp).toContain("script-src 'self';");
    expect(csp).toContain("style-src 'self' 'unsafe-inline';");
    expect(csp).toContain("img-src 'self' blob: data:;");
    expect(csp).not.toContain('unsafe-eval');
    expect(template).toMatch(/location \^~ \/api\/\s*\{\s*access_log off;\s*proxy_buffering off;/);
    expect(template).toContain('types { application/javascript mjs; }');
    expect(template).toMatch(/location \/pdfjs\/\s*\{\s*try_files \$uri =404;/);
    const vite = read('vite.config.ts');
    expect(vite).toContain("worker-src 'self'");
    expect(vite).toContain("['cmaps', 'standard_fonts', 'wasm']");
  });

  it('loads the authored stylesheet and defines the rendered component classes', () => {
    const css = read('src/styles.css');
    const components = ['App.tsx', 'Icon.tsx', 'SourceCard.tsx']
      .map((name) => read(`src/${name}`)).join('\n');
    const classes = new Set([...components.matchAll(/className="([^"]+)"/g)]
      .flatMap((match) => match[1].split(/\s+/)));
    expect(read('src/main.tsx')).toContain("import './styles.css'");
    expect([...classes].filter((name) => !css.includes(`.${name}`))).toEqual([]);
    for (const name of ['composer-invalid', 'cancel-button', 'at-limit']) {
      expect(css).toContain(`.${name}`);
    }
  });

  it('uses a locked Node 22 build and an unprivileged runtime on 8080', () => {
    expect(dockerfile).toContain('FROM node:22-alpine AS build');
    expect(dockerfile).toContain('COPY package.json package-lock.json ./');
    expect(dockerfile).toContain('RUN npm ci');
    expect(dockerfile).toContain('FROM nginxinc/nginx-unprivileged:1.28-alpine');
    expect(dockerfile).toContain('apk add --no-cache ca-certificates');
    expect(dockerfile).toContain('update-ca-certificates');
    expect(dockerfile).toContain('test -s /etc/ssl/certs/ca-certificates.crt');
    expect(dockerfile).toContain('USER 101:101');
    expect(dockerfile).toContain('EXPOSE 8080');
    expect(template).toContain('listen 8080;');
  });

  it('substitutes only the explicit environment names, preserving Nginx variables', () => {
    const filter = dockerfile.match(/NGINX_ENVSUBST_FILTER="([^"]+)"/)?.[1];
    expect(filter).toBeTruthy();
    const allowed = new RegExp(filter!);
    const env = {
      NGINX_BACKEND_ORIGIN: 'https://backend.internal.example.test',
      NGINX_BACKEND_HOST: 'backend.internal.example.test',
      NGINX_RESOLVER: '10.0.0.10',
      NGINX_FRONTEND_AUTH_MODE: 'entra',
      NGINX_APP_AUTH_REALM: 'off',
    };
    const substituted = template.replace(/\$\{(\w+)\}|\$(\w+)/g, (match, braced: string | undefined, bare: string | undefined) => {
      const name = braced ?? bare ?? '';
      return allowed.test(name) && name in env ? env[name as keyof typeof env] : match;
    });
    expect(substituted).toContain('map "entra:$http_x_ms_client_principal_id" $frontend_identity_missing {');
    expect(substituted).toContain('auth_basic "off";');
    expect(substituted).toContain('if ($frontend_identity_required) {');
    expect(substituted).toContain('set $BACKEND_ORIGIN "https://backend.internal.example.test";');
    expect(substituted).toContain('resolver 10.0.0.10 valid=30s ipv6=off;');
    expect(substituted).toContain('proxy_pass $BACKEND_ORIGIN$request_uri;');
    expect(substituted).toContain('proxy_set_header Host "backend.internal.example.test";');
    expect(substituted).toContain('proxy_ssl_name "backend.internal.example.test";');
    expect(substituted).toContain('try_files $uri $uri/ /index.html;');
    expect(substituted).not.toContain('${NGINX_');
  });

  it('preserves API paths, verifies upstream TLS, and bounds request size and timeouts', () => {
    expect(template).toContain('location ^~ /api/');
    expect(template).toContain('proxy_pass $BACKEND_ORIGIN$request_uri;');
    expect(template).toContain('proxy_ssl_server_name on;');
    expect(template).toContain('proxy_ssl_name "${NGINX_BACKEND_HOST}";');
    expect(template).toContain('proxy_set_header Host "${NGINX_BACKEND_HOST}";');
    expect(template).toContain('proxy_ssl_verify on;');
    expect(template).toContain('proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;');
    expect(template).not.toContain('proxy_ssl_verify off;');
    expect(template).toContain('proxy_read_timeout 180s;');
    expect(template).toContain('client_max_body_size 16k;');
    expect(template).not.toContain('rewrite ');
    expect(template).not.toContain('127.0.0.11');
  });

  it('has a plain frontend health endpoint, SPA fallback, and same-origin production CSP', () => {
    expect(template).toMatch(/location = \/health\s*\{[^}]*default_type text\/plain;[^}]*return 200 "ok\\n";/);
    const csp = template.match(/add_header Content-Security-Policy "([^"]+)" always;/)?.[1];
    expect(csp).toContain("connect-src 'self';");
    expect(csp).toContain("frame-ancestors 'none'");
    expect(csp).toContain("script-src 'self';");
    expect(csp).not.toMatch(/localhost|unsafe-eval/);
  });

  it('sources the resolver hook before official template substitution', () => {
    expect(dockerfile).toContain('/docker-entrypoint.d/15-runtime-env.envsh');
    expect(dockerfile).toContain('chmod 755 /docker-entrypoint.d/15-runtime-env.envsh');
    expect(hook).toContain('/etc/resolv.conf');
    expect(hook).toContain('export NGINX_BACKEND_ORIGIN NGINX_BACKEND_HOST NGINX_RESOLVER');
  });

  it('keeps authored shell scripts and the Nginx template free of carriage returns', () => {
    for (const file of ['start.sh', '../backend/start.sh', 'nginx/15-runtime-env.envsh', 'nginx/default.conf.template']) {
      expect(read(file), file).not.toContain('\r');
    }
  });

  it('normalizes copied runtime files before chmod and preserves official config generation', () => {
    const normalize = "sed -i 's/\\r$//' /docker-entrypoint.d/15-runtime-env.envsh /etc/nginx/templates/default.conf.template";
    expect(dockerfile).toContain(normalize);
    expect(dockerfile.indexOf(normalize)).toBeLessThan(dockerfile.indexOf('chmod 755'));
    expect(dockerfile).toContain('nginx/default.conf.template /etc/nginx/templates/default.conf.template');
    expect(dockerfile.indexOf('rm -f /etc/nginx/conf.d/default.conf'))
      .toBeLessThan(dockerfile.indexOf('COPY --from=build'));
    expect(dockerfile).not.toMatch(/^\s*ENTRYPOINT\s/m);
  });
});

describe.skipIf(!existsSync(shell))('POSIX runtime hook execution', () => {
  function runHook(origin: string, resolvConf = 'nameserver 10.0.0.10\n', authSecret = testAuthSecret, diagnosticsSecret = '', enabled = 'false', mode?: string) {
    const directory = mkdtempSync(path.join(tmpdir(), 'rag-auth-test-'));
    const authDirectory = path.join(directory, 'auth').replaceAll('\\', '/');
    // Supply resolv.conf via stdin so DNS cases are deterministic and read-only.
    const script = hook.replace('/etc/resolv.conf', '/dev/stdin')
      .replace('auth_directory=/tmp/nginx-auth', `auth_directory='${authDirectory}'`)
      + '\nprintf "ORIGIN=%s\\nHOST=%s\\nRESOLVER=%s\\nSECRET=%s\\nMODE=%s\\nREALM=%s\\n" "$NGINX_BACKEND_ORIGIN" "$NGINX_BACKEND_HOST" "$NGINX_RESOLVER" "${FRONTEND_BASIC_AUTH_SECRET-unset}" "$NGINX_FRONTEND_AUTH_MODE" "$NGINX_APP_AUTH_REALM"\n';
    try {
      const result = spawnSync(shell, ['-c', script], {
        input: resolvConf,
        encoding: 'utf8',
        env: { ...process.env, BACKEND_ORIGIN: origin, FRONTEND_BASIC_AUTH_SECRET: authSecret, DIAGNOSTICS_BASIC_AUTH_SECRET: diagnosticsSecret, DIAGNOSTICS_ENABLED: enabled, NGINX_BACKEND_HOST: 'ignored-host', NGINX_RESOLVER: 'ignored-value', ...(mode === undefined ? {} : { FRONTEND_AUTH_MODE: mode }) },
      });
      const file = path.join(authDirectory, 'users');
      const diagnosticsFile = path.join(authDirectory, 'diagnostics');
      const assetsFile = path.join(authDirectory, 'assets');
      return { ...result, authFile: existsSync(file) ? readFileSync(file, 'utf8') : null,
        diagnosticsFile: existsSync(diagnosticsFile) ? readFileSync(diagnosticsFile, 'utf8') : null,
        assetsFile: existsSync(assetsFile) ? readFileSync(assetsFile, 'utf8') : null };
    } finally {
      rmSync(directory, { recursive: true, force: true });
    }
  }

  it('creates a single-user authentication file and unsets the secret without logging it', () => {
    const result = runHook('https://backend');
    expect(result.status).toBe(0);
    expect(result.authFile).toBe(`${testAuthSecret}\n`);
    expect(result.stdout).toContain('SECRET=unset');
    expect(result.stdout + result.stderr).not.toContain(testAuthSecret);
    expect(hook).toContain('umask 077');
    expect(hook).toContain('chmod 700 "$auth_directory"');
    expect(hook).toContain('chmod 600 "$auth_temporary"');
  });

  it('creates separate diagnostics users and allows both credentials for shared static assets only', () => {
    const secret = testAuthSecret.replace('test-user:', 'operator:');
    const result = runHook('https://backend', undefined, testAuthSecret, secret, 'true');
    expect(result.status).toBe(0);
    expect(result.authFile).toBe(`${testAuthSecret}\n`);
    expect(result.diagnosticsFile).toBe(`${secret}\n`);
    expect(result.assetsFile).toBe(`${testAuthSecret}\n${secret}\n`);
    expect(result.stdout + result.stderr).not.toContain(secret);
  });

  it.each(['', 'operator:plaintext', testAuthSecret])('fails closed for missing, invalid or reused diagnostics usernames %#', secret => {
    expect(runHook('https://backend', undefined, testAuthSecret, secret, 'true').status).not.toBe(0);
  });

  it('keeps the diagnostics authentication file empty when disabled', () => {
    expect(runHook('https://backend').diagnosticsFile).toBe('');
  });

  it('defaults to Basic mode and exports the Basic realm', () => {
    const result = runHook('https://backend');
    expect(result.stdout).toContain('MODE=basic\nREALM=Knowledge Assistant\n');
  });

  it('runs Entra mode without Basic credentials and leaves every Basic user file empty', () => {
    const result = runHook('https://backend', undefined, '', '', 'false', 'entra');
    expect(result.stderr).toBe('');
    expect(result.status).toBe(0);
    expect(result.stdout).toContain('MODE=entra\nREALM=off\n');
    expect(result.stdout).toContain('SECRET=unset');
    expect([result.authFile, result.diagnosticsFile, result.assetsFile]).toEqual(['', '', '']);
  });

  it('ignores and unsets a leftover Basic secret in Entra mode', () => {
    const result = runHook('https://backend', undefined, testAuthSecret, '', 'false', 'entra');
    expect(result.status).toBe(0);
    expect(result.authFile).toBe('');
    expect(result.stdout).toContain('SECRET=unset');
    expect(result.stdout + result.stderr).not.toContain(testAuthSecret);
  });

  it.each([
    ['diagnostics in Entra mode', 'entra', 'true', 'Diagnostics Basic authentication is not supported'],
    ['an unknown mode', 'saml', 'false', 'FRONTEND_AUTH_MODE must be basic or entra'],
  ])('fails closed for %s', (_name, mode, enabled, message) => {
    const secret = testAuthSecret.replace('test-user:', 'operator:');
    const result = runHook('https://backend', undefined, '', secret, enabled, mode);
    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain(message);
    expect(result.authFile).toBeNull();
  });

  it.each(['', 'user:plaintext', `bad user:${testAuthSecret.split(':')[1]}`, `${testAuthSecret}\n${testAuthSecret}`, testAuthSecret.replace('$12$', '$04$'), `${testAuthSecret}\r`])('fails closed for malformed credentials %#', (secret) => {
    const result = runHook('https://backend', 'nameserver 10.0.0.10\n', secret);
    expect(result.status).not.toBe(0);
    expect(result.authFile).toBeNull();
    expect(result.stderr).toContain('must contain one valid user');
    if (secret) expect(result.stdout + result.stderr).not.toContain(secret);
  });

  it('extracts supplied platform DNS, including IPv6, and exports the HTTPS backend', () => {
    const result = runHook('https://backend-app-name', '# platform DNS\nnameserver 10.0.0.10\nnameserver fd00::53\nsearch internal\n');
    expect(result.stderr).toBe('');
    expect(result.status).toBe(0);
    expect(result.stdout).toContain('ORIGIN=https://backend-app-name');
    expect(result.stdout).toContain('HOST=backend-app-name\n');
    expect(result.stdout).toContain('RESOLVER=10.0.0.10 [fd00::53]');
    expect(result.stdout).not.toContain('ignored-value');
    expect(result.stdout).not.toContain('ignored-host');
  });

  it('derives the DNS hostname, without the scheme or port, for SNI and Host', () => {
    const result = runHook('https://backend.internal.example.test:443');
    expect(result.status).toBe(0);
    expect(result.stdout).toContain('ORIGIN=https://backend.internal.example.test:443');
    expect(result.stdout).toContain('HOST=backend.internal.example.test\n');
  });

  it.each(['', 'http://backend', 'https://backend/', 'https://backend/api', 'https://user:secret@backend', 'https://backend?x=1', 'https://backend;bad', 'https://backend\nother'])('fails closed for invalid BACKEND_ORIGIN %s', (origin) => {
    const result = runHook(origin);
    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain('BACKEND_ORIGIN must be an HTTPS origin');
  });

  it('fails closed without a platform nameserver', () => {
    const result = runHook('https://backend', 'search internal\n');
    expect(result.status).not.toBe(0);
    expect(result.stderr).toContain('No DNS nameserver found');
  });
});