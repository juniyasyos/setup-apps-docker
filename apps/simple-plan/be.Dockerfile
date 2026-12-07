# ============================================
# Simple Plan Backend Image (PHP 8.4 FPM Alpine)
# Includes: Headless Chromium + Node/Puppeteer (Browsershot) & MySQL Client (Backup/Restore)
# Optimized: Build once, use 3x (app/queue/scheduler)
# ============================================
ARG PHP_VERSION=8.4
ARG ALPINE_VERSION=""
FROM php:${PHP_VERSION}-fpm-alpine${ALPINE_VERSION} AS base

ARG UID=1000
ARG GID=1000
ARG TZ=Asia/Jakarta
ARG APP_NAME="Simple Plan"

ENV TZ=${TZ} \
    APP_ENV=local \
    PHP_MEMORY_LIMIT=512M \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=1 \
    APP_NAME=${APP_NAME} \
    PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true \
    PUPPETEER_EXECUTABLE_PATH=/usr/local/bin/chromium-headless \
    CHROME_PATH=/usr/local/bin/chromium-headless

# Install system dependencies, PHP extensions, Node.js, and Headless Chromium for Browsershot
RUN set -eux; \
    apk add --no-cache \
        tzdata \
        bash \
        shadow \
        ca-certificates \
        unzip \
        curl \
        openssl \
        su-exec \
        mariadb-client \
        mariadb-connector-c \
        libpq \
        icu-libs \
        oniguruma \
        libzip \
        zlib \
        libpng \
        libjpeg-turbo \
        freetype \
        libxml2 \
        nodejs \
        npm \
        chromium \
        nss \
        harfbuzz \
        ttf-freefont \
        font-noto \
    ; \
    apk add --no-cache --virtual .build-deps \
        $PHPIZE_DEPS \
        linux-headers \
        icu-dev \
        oniguruma-dev \
        libzip-dev \
        zlib-dev \
        libpng-dev \
        libjpeg-turbo-dev \
        freetype-dev \
        libxml2-dev \
        postgresql-dev \
    ; \
    cp /usr/share/zoneinfo/${TZ} /etc/localtime; \
    echo "${TZ}" > /etc/timezone; \
    docker-php-ext-configure intl; \
    docker-php-ext-configure gd --with-freetype --with-jpeg; \
    docker-php-ext-install -j"$(nproc)" \
        intl \
        mbstring \
        pdo \
        pdo_mysql \
        pdo_pgsql \
        pgsql \
        zip \
        gd \
        bcmath \
        exif \
        pcntl \
        sockets \
        opcache \
    ; \
    pecl install igbinary apcu; \
    docker-php-ext-enable igbinary apcu; \
    apk del --no-network .build-deps; \
    rm -rf \
        /var/cache/apk/* \
        /tmp/* \
        /usr/src/php* \
        /root/.pearrc

# Wrapper for Chromium inside unprivileged Docker container (required by Browsershot when APP_ENV != testing)
RUN set -eux; \
    mkdir -p /etc/chromium /etc/my.cnf.d; \
    echo 'CHROMIUM_FLAGS="--no-sandbox --disable-setuid-sandbox --disable-dev-shm-usage --disable-gpu"' > /etc/chromium/chromium.conf; \
    printf '#!/bin/sh\nBIN="/usr/lib/chromium/chromium"\n[ -x "$BIN" ] || BIN="/usr/bin/chromium-browser"\nexec "$BIN" --no-sandbox --disable-setuid-sandbox --disable-dev-shm-usage --disable-gpu "$@"\n' > /usr/local/bin/chromium-headless; \
    chmod +x /usr/local/bin/chromium-headless; \
    printf '[client]\nskip-ssl\n' > /etc/my.cnf.d/skip-ssl.cnf

# Create non-root user
RUN set -eux; \
    addgroup -g "${GID}" www; \
    adduser -D -G www -u "${UID}" www; \
    sed -ri 's/^user = .*/user = www/' /usr/local/etc/php-fpm.d/www.conf; \
    sed -ri 's/^group = .*/group = www/' /usr/local/etc/php-fpm.d/www.conf; \
    sed -ri 's|^;?clear_env =.*|clear_env = no|' /usr/local/etc/php-fpm.d/www.conf

# ============================================
# Stage 2: Build & Dependencies (Composer + Puppeteer JS)
# ============================================
FROM base AS builder

ARG APP_DIR=simple-plan/be

ENV COMPOSER_ALLOW_SUPERUSER=1 \
    COMPOSER_CACHE_DIR=/tmp/composer-cache \
    COMPOSER_MEMORY_LIMIT=-1 \
    COMPOSER_NO_INTERACTION=1 \
    PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true

WORKDIR /build

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

COPY sources/${APP_DIR}/composer.json sources/${APP_DIR}/composer.lock* ./

RUN set -eux; \
    composer install \
      # --no-dev \
      # --prefer-dist \
      --no-interaction \
      --no-progress \
      --no-scripts \
      --optimize-autoloader \
      --classmap-authoritative; \
    rm -rf "$COMPOSER_CACHE_DIR" /root/.composer /tmp/*

# Install production Node dependency (puppeteer JS client only, using system Chromium)
COPY sources/${APP_DIR}/package.json sources/${APP_DIR}/package-lock.json* ./
RUN set -eux; \
    npm config set fetch-retries 5; \
    if [ -f package-lock.json ]; then \
      npm ci --omit=dev --ignore-scripts; \
    else \
      npm install --omit=dev --ignore-scripts; \
    fi; \
    npm cache clean --force; \
    rm -rf /root/.npm /tmp/*

COPY sources/${APP_DIR}/ ./

RUN set -eux; \
    rm -rf \
        .git \
        .github \
        tests \
        storage/logs/* \
        storage/framework/cache/* \
        storage/framework/sessions/* \
        storage/framework/views/* \
        bootstrap/cache/*.php \
        .env \
        .env.* \
        npm-debug.log \
        yarn-error.log \
        pnpm-debug.log \
    ; \
    composer dump-autoload --optimize --classmap-authoritative --no-scripts 2>/dev/null || true; \
    if [ -f artisan ]; then \
      php artisan config:clear 2>/dev/null || true; \
    fi; \
    rm -rf "$COMPOSER_CACHE_DIR" /root/.composer /tmp/*

# Copy platform default .env.example so entrypoint.sh has complete defaults
COPY apps/simple-plan/.env.example ./.env.example

# ============================================
# Stage 3: Runtime (Final Image)
# ============================================
FROM base AS runtime

ARG TZ=Asia/Jakarta
ARG APP_NAME="Simple Plan"

ENV APP_ENV=local \
    APP_WORKDIR=/var/www/simple-plan \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=1 \
    PHP_MEMORY_LIMIT=512M \
    APP_NAME=${APP_NAME}

WORKDIR ${APP_WORKDIR}

# PHP Configuration (proc_open & exec enabled for Browsershot & Spatie Laravel Backup)
RUN set -eux; \
  { \
    echo "memory_limit=${PHP_MEMORY_LIMIT}"; \
    echo "upload_max_filesize=64M"; \
    echo "post_max_size=64M"; \
    echo "max_execution_time=120"; \
    echo "max_input_time=120"; \
    echo "max_input_vars=3000"; \
    echo "date.timezone=${TZ}"; \
    echo "expose_php=Off"; \
    echo "display_errors=Off"; \
    echo "log_errors=On"; \
    echo "error_log=/proc/self/fd/2"; \
    echo "allow_url_fopen=On"; \
    echo "allow_url_include=Off"; \
    echo "session.upload_progress.enabled=Off"; \
    echo "session.use_strict_mode=1"; \
    echo "session.cookie_httponly=1"; \
    echo "disable_functions=passthru,shell_exec,system,popen,parse_ini_file,show_source"; \
  } > /usr/local/etc/php/conf.d/laravel.ini; \
  { \
    echo "opcache.enable=1"; \
    echo "opcache.enable_cli=0"; \
    echo "opcache.jit=1255"; \
    echo "opcache.jit_buffer_size=128M"; \
    echo "opcache.memory_consumption=256"; \
    echo "opcache.interned_strings_buffer=32"; \
    echo "opcache.max_accelerated_files=100000"; \
    echo "opcache.revalidate_freq=2"; \
    echo "opcache.validate_timestamps=${PHP_OPCACHE_VALIDATE_TIMESTAMPS}"; \
    echo "opcache.save_comments=1"; \
    echo "opcache.enable_file_override=1"; \
  } > /usr/local/etc/php/conf.d/opcache.ini; \
  { \
    echo "apc.enabled=1"; \
    echo "apc.shm_size=128M"; \
    echo "apc.enable_cli=0"; \
    echo "apc.ttl=3600"; \
  } > /usr/local/etc/php/conf.d/apcu.ini; \
  sed -ri 's|^;?pm =.*|pm = dynamic|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?pm\.max_children =.*|pm.max_children = 30|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?pm\.start_servers =.*|pm.start_servers = 6|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?pm\.min_spare_servers =.*|pm.min_spare_servers = 3|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?pm\.max_spare_servers =.*|pm.max_spare_servers = 12|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?pm\.max_requests =.*|pm.max_requests = 1000|' /usr/local/etc/php-fpm.d/www.conf; \
  sed -ri 's|^;?clear_env =.*|clear_env = no|' /usr/local/etc/php-fpm.d/www.conf

COPY --from=builder --chown=www:www /build ${APP_WORKDIR}

RUN set -eux; \
    mkdir -p \
      storage/app/public \
      storage/app/private \
      storage/app/browsershot-temp \
      storage/app/backup-temp \
      storage/framework/cache/data \
      storage/framework/sessions \
      storage/framework/views \
      storage/logs \
      bootstrap/cache; \
    chown -R www:www storage bootstrap/cache; \
    chmod -R ug+rwX storage bootstrap/cache; \
    chmod 700 storage/app/browsershot-temp; \
    chmod -R 775 storage/framework/views; \
    if [ -d public ]; then chmod -R 755 public; fi

COPY apps/simple-plan/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

EXPOSE 9000

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD php -r "exit(extension_loaded('opcache') && extension_loaded('pdo_mysql') ? 0 : 1);"

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["php-fpm", "-F"]
