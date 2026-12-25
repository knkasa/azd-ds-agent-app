# Build context: apps/frontend. No repository-root files are required.
FROM node:22-alpine AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY tsconfig.json vite.config.ts index.html ./
COPY src ./src
COPY public ./public
ARG VITE_API_BASE_URL=""
ENV VITE_API_BASE_URL=${VITE_API_BASE_URL}
RUN npm run build

FROM nginxinc/nginx-unprivileged:1.28-alpine AS runtime
USER root
# Alpine's system CA bundle is used for verified HTTPS to the backend ingress.
RUN apk add --no-cache ca-certificates \
  && update-ca-certificates \
  && test -s /etc/ssl/certs/ca-certificates.crt
# Remove only the base-image config; the official template hook recreates it at startup.
RUN rm -f /etc/nginx/conf.d/default.conf
COPY --from=build --chown=101:101 /app/dist /usr/share/nginx/html
COPY --chown=101:101 nginx/default.conf.template /etc/nginx/templates/default.conf.template
COPY --chown=101:101 nginx/15-runtime-env.envsh /docker-entrypoint.d/15-runtime-env.envsh
# Defend against CRLF in build contexts that bypass Git's line-ending normalization.
RUN sed -i 's/\r$//' /docker-entrypoint.d/15-runtime-env.envsh /etc/nginx/templates/default.conf.template \
  && chmod 755 /docker-entrypoint.d/15-runtime-env.envsh
# Only these environment variables are substituted by the official startup hook.
# Nginx variables such as $proxy_host and $request_uri must remain intact.
ENV NGINX_ENVSUBST_FILTER="^(NGINX_BACKEND_ORIGIN|NGINX_BACKEND_HOST|NGINX_RESOLVER|NGINX_FRONTEND_AUTH_MODE|NGINX_APP_AUTH_REALM)$"
USER 101:101
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD wget -q -O /dev/null http://127.0.0.1:8080/health || exit 1
CMD ["nginx", "-g", "daemon off;"]

FROM runtime AS auth-test
USER root
RUN apk add --no-cache curl openssl apache2-utils \
  && mkdir /tmp/auth-test \
  && openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
     -keyout /tmp/auth-test/key.pem -out /tmp/auth-test/cert.pem \
     -subj '/CN=127.0.0.1' -addext 'subjectAltName=DNS:127.0.0.1,IP:127.0.0.1' >/dev/null 2>&1 \
  && cat /tmp/auth-test/cert.pem >> /etc/ssl/certs/ca-certificates.crt \
  && chown -R 101:101 /tmp/auth-test
COPY --chown=101:101 nginx/auth-smoke.sh /tmp/auth-test/smoke.sh
RUN sed -i 's/\r$//' /tmp/auth-test/smoke.sh
USER 101:101
RUN sh /tmp/auth-test/smoke.sh

FROM runtime AS production