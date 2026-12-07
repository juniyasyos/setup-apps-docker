# =============================================================================
# Dockerfile — fe-simple-plan
# Type       : Frontend Static App
# Framework  : React 19 / TypeScript / Vite 8
# Build      : Node.js 24 Alpine
# Runtime    : Nginx Alpine (Port 7410)
# =============================================================================

# ─────────────────────────────────────────
# Stage 1: Build frontend
# ─────────────────────────────────────────
FROM node:24-alpine AS builder

ARG APP_NAME="fe-simple-plan"
ARG BACKEND_BASE_URL="http://127.0.0.1:7400"
ARG VITE_API_BASE_URL="VITE_API_BASE_URL_PLACEHOLDER"
ARG NODE_ENV="production"

ENV BACKEND_BASE_URL=${BACKEND_BASE_URL}
ENV VITE_API_BASE_URL=${VITE_API_BASE_URL}
ENV NODE_ENV=${NODE_ENV}
ENV HUSKY=0

WORKDIR /app

COPY package*.json ./

RUN npm config set fetch-retries 5 && \
    npm config set fetch-retry-mintimeout 20000 && \
    npm config set fetch-retry-maxtimeout 120000 && \
    if [ -f package-lock.json ]; then npm ci --include=dev --ignore-scripts; else npm install --include=dev --ignore-scripts; fi

COPY . .

RUN rm -f .env .env.local .env.production && npm run build

# ─────────────────────────────────────────
# Stage 2: Runtime Nginx
# ─────────────────────────────────────────
FROM nginx:1.27-alpine AS runtime

ARG APP_NAME="fe-simple-plan"

LABEL app.name="${APP_NAME}"
LABEL app.type="frontend-static"
LABEL app.framework="react-vite"

COPY --from=app_cfg fe-nginx.conf /etc/nginx/conf.d/default.conf

COPY --from=builder /app/dist /usr/share/nginx/html_template
RUN cp -r /usr/share/nginx/html_template/* /usr/share/nginx/html/

# Inject runtime environment variables into compiled static bundle
RUN echo '#!/bin/sh' > /docker-entrypoint.d/40-inject-env.sh && \
    echo 'cp -rf /usr/share/nginx/html_template/* /usr/share/nginx/html/' >> /docker-entrypoint.d/40-inject-env.sh && \
    echo 'find /usr/share/nginx/html -type f \( -name "*.js" -o -name "*.html" \) -exec sed -i "s|VITE_API_BASE_URL_PLACEHOLDER|${VITE_API_BASE_URL:-http://127.0.0.1:7400/api/v1}|g" {} \;' >> /docker-entrypoint.d/40-inject-env.sh && \
    chmod +x /docker-entrypoint.d/40-inject-env.sh

EXPOSE 7410

HEALTHCHECK --interval=30s --timeout=5s --retries=3 --start-period=10s \
  CMD wget -qO- http://127.0.0.1:7410/health >/dev/null 2>&1 || exit 1

CMD ["nginx", "-g", "daemon off;"]
