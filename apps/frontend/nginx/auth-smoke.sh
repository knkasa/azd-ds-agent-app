#!/bin/sh
set -eu

export BACKEND_ORIGIN=https://127.0.0.1:9443
if FRONTEND_BASIC_AUTH_SECRET='' sh /docker-entrypoint.d/15-runtime-env.envsh >/dev/null 2>&1; then
  echo 'Missing credentials did not fail closed.' >&2
  exit 1
fi
test ! -e /tmp/nginx-auth/users
export FRONTEND_BASIC_AUTH_SECRET="$(htpasswd -nbB -C 12 test-user test-password-fixture-only | tr -d '\r\n' | sed 's/\$2y\$/\$2b\$/')"
export DIAGNOSTICS_ENABLED=true
export DIAGNOSTICS_BASIC_AUTH_SECRET="$(htpasswd -nbB -C 12 test-operator diagnostics-password-fixture-only | tr -d '\r\n' | sed 's/\$2y\$/\$2b\$/')"
printf '%%PDF-test-range-fixture\n' > /tmp/auth-test/fixture.pdf
cat > /etc/nginx/conf.d/auth-test.conf <<'EOF'
server {
    listen 9443 ssl;
    server_name 127.0.0.1;
    ssl_certificate /tmp/auth-test/cert.pem;
    ssl_certificate_key /tmp/auth-test/key.pem;
    access_log off;
    error_log /dev/stderr crit;
    location = /api/categories { if ($http_authorization != "") { return 418; } default_type application/json; return 200 "[]"; }
    location = /api/chat { if ($http_authorization != "") { return 418; } default_type application/json; return 200 "{}"; }
    location = /api/diagnostics { if ($http_authorization = "") { return 418; } default_type application/json; return 200 "{}"; }
    location = /api/documents/test/content {
        if ($http_authorization != "") { return 418; }
        default_type application/pdf;
        alias /tmp/auth-test/fixture.pdf;
    }
}
EOF
/docker-entrypoint.sh nginx -g 'daemon off;' > /tmp/auth-test/nginx.log 2>&1 &
nginx_pid=$!
trap 'kill "$nginx_pid" 2>/dev/null || true; wait "$nginx_pid" 2>/dev/null || true' EXIT
curl --silent --show-error --retry 20 --retry-connrefused --retry-delay 1 --max-time 3 --fail http://127.0.0.1:8080/health >/dev/null
test "$(stat -c '%u:%a' /tmp/nginx-auth)" = '101:700'
test "$(stat -c '%u:%a' /tmp/nginx-auth/users)" = '101:600'

check() {
  expected=$1
  route=$2
  shift 2
  actual="$(curl --silent --show-error --max-time 10 -o /tmp/auth-test/body -D /tmp/auth-test/headers -w '%{http_code}' "$@" "http://127.0.0.1:8080$route")"
  if [ "$actual" != "$expected" ]; then
    printf 'Authentication smoke failure: %s expected %s, received %s\n' "$route" "$expected" "$actual" >&2
    exit 1
  fi
}

for route in / /api /api/chat /api/categories /api/documents/test/content /assets/test.js /pdfjs/test.mjs /health/ /health-check; do
  check 401 "$route"
  grep -qi 'WWW-Authenticate: Basic realm="Knowledge Assistant"' /tmp/auth-test/headers
  check 401 "$route" -u test-user:wrong-password
done
check 200 /health
check 200 / -u test-user:test-password-fixture-only
asset="$(sed -n 's/.*src="\(\/assets\/[^" ]*\.js\)".*/\1/p' /tmp/auth-test/body | head -n 1)"
test -n "$asset"
check 200 "$asset" -u test-user:test-password-fixture-only
check 404 /api -u test-user:test-password-fixture-only
check 200 /api/categories -u test-user:test-password-fixture-only
check 200 /api/chat -u test-user:test-password-fixture-only -X POST -H 'Content-Type: application/json' --data '{}'
check 401 /api/documents/test/content -I
check 200 /api/documents/test/content -I -u test-user:test-password-fixture-only
check 401 /api/documents/test/content -H 'Range: bytes=0-3'
check 206 /api/documents/test/content -H 'Range: bytes=0-3' -u test-user:test-password-fixture-only
test "$(cat /tmp/auth-test/body)" = '%PDF'
for route in /diagnostics /diagnostics/ /api/diagnostics; do
  check 401 "$route"
  grep -qi 'WWW-Authenticate: Basic realm="Knowledge Diagnostics"' /tmp/auth-test/headers
  check 401 "$route" -u test-user:test-password-fixture-only
  check 200 "$route" -u test-operator:diagnostics-password-fixture-only
done
check 401 / -u test-operator:diagnostics-password-fixture-only
check 401 /api/chat -u test-operator:diagnostics-password-fixture-only
check 200 "$asset" -u test-operator:diagnostics-password-fixture-only
sed 's/\$2b\$/\$2y\$/' /tmp/nginx-auth/users > /tmp/auth-test/rotated
mv /tmp/auth-test/rotated /tmp/nginx-auth/users
check 200 / -u test-user:test-password-fixture-only

kill "$nginx_pid"
wait "$nginx_pid" 2>/dev/null || true
if FRONTEND_AUTH_MODE=invalid sh /docker-entrypoint.d/15-runtime-env.envsh >/dev/null 2>&1; then
  echo 'An unknown frontend authentication mode did not fail closed.' >&2
  exit 1
fi
if FRONTEND_AUTH_MODE=entra DIAGNOSTICS_ENABLED=true sh /docker-entrypoint.d/15-runtime-env.envsh >/dev/null 2>&1; then
  echo 'Entra mode accepted diagnostics Basic authentication.' >&2
  exit 1
fi
unset FRONTEND_BASIC_AUTH_SECRET DIAGNOSTICS_BASIC_AUTH_SECRET
export FRONTEND_AUTH_MODE=entra DIAGNOSTICS_ENABLED=false
/docker-entrypoint.sh nginx -g 'daemon off;' > /tmp/auth-test/nginx-entra.log 2>&1 &
nginx_pid=$!
curl --silent --show-error --retry 20 --retry-connrefused --retry-delay 1 --max-time 3 --fail http://127.0.0.1:8080/health >/dev/null
test "$(stat -c '%u:%a' /tmp/nginx-auth/users)" = '101:600'
test ! -s /tmp/nginx-auth/users
principal='X-MS-CLIENT-PRINCIPAL-ID: 00000000-0000-0000-0000-000000000001'
for route in / /api/chat /api/categories "$asset" /health/ /health-check; do
  check 401 "$route"
  if grep -qi '^WWW-Authenticate:' /tmp/auth-test/headers; then
    echo "Entra mode emitted a Basic challenge for $route." >&2
    exit 1
  fi
  check 401 "$route" -u test-user:test-password-fixture-only
done
check 200 /health
check 200 / -H "$principal"
check 200 "$asset" -H "$principal"
check 200 /api/categories -H "$principal" -u test-user:test-password-fixture-only
check 200 /api/chat -H "$principal" -X POST -H 'Content-Type: application/json' --data '{}'
for route in /diagnostics /api/diagnostics; do
  check 401 "$route" -H "$principal"
  check 401 "$route" -H "$principal" -u test-operator:diagnostics-password-fixture-only
done
echo 'Real Nginx authentication smoke passed: 401/200, bcrypt, health, assets, stripped upstream credentials, PDF HEAD and Range 206, and Entra principal enforcement.'