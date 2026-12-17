#!/bin/sh
set -eo pipefail

echo "🚀 Starting ${APP_NAME:-Simple Plan} (env: ${APP_ENV:-local})"

APP_ENV="${APP_ENV:-local}"
APP_WORKDIR="${APP_WORKDIR:-/var/www/simple-plan}"
PUBLIC_VOLUME="${PUBLIC_VOLUME:-/var/www/simple-plan/public}"

echo "📁 APP_WORKDIR=${APP_WORKDIR}"
cd "${APP_WORKDIR}"

if [ ! -f artisan ]; then
    echo "❌ Laravel artisan not found in ${APP_WORKDIR}"
    exit 1
fi

# ------------------------------------------------------------------
# Dynamic .env generation from .env.example + runtime env vars
# ------------------------------------------------------------------
echo "🧩 Generating .env from runtime environment variables..."

if [ -f .env.example ]; then
    cp .env.example .env
else
    : > .env
fi

format_env_value() {
    local value="$1"
    case "$value" in
        "")
            printf ''
            ;;
        *[[:space:]]*|*"#"*|*"'"*|*'"'*|*"\\"*|*"$"*)
            # Quote and escape values with spaces/special chars so phpdotenv parses them safely
            local escaped
            escaped=$(printf '%s' "$value" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\$/g')
            printf '"%s"' "$escaped"
            ;;
        *)
            printf '%s' "$value"
            ;;
    esac
}

set_env() {
    local key="$1" raw_value="$2"
    local formatted_value
    formatted_value="$(format_env_value "$raw_value")"

    if grep -q "^${key}=" .env 2>/dev/null; then
        local tmp_file
        tmp_file=$(mktemp)
        SET_ENV_KEY="$key" SET_ENV_VAL="$formatted_value" awk '
            BEGIN {
                k = ENVIRON["SET_ENV_KEY"]
                v = ENVIRON["SET_ENV_VAL"]
                prefix = k "="
                plen = length(prefix)
            }
            substr($0, 1, plen) == prefix {
                print prefix v
                next
            }
            { print }
        ' .env > "$tmp_file"
        cat "$tmp_file" > .env
        rm -f "$tmp_file"
    else
        if [ -s .env ] && [ "$(tail -c1 .env | od -An -tx1 | tr -d ' \n')" != "0a" ]; then
            echo >> .env
        fi
        printf '%s=%s\n' "$key" "$formatted_value" >> .env
    fi
}

run_as_www() {
    if command -v su-exec >/dev/null 2>&1; then
        su-exec www "$@"
    elif command -v gosu >/dev/null 2>&1; then
        gosu www "$@"
    elif [ "$(id -u)" = "0" ] && command -v su >/dev/null 2>&1; then
        su -s /bin/sh www -c "$(printf '%s ' "$@")"
    else
        "$@"
    fi
}

for var in \
    APP_NAME APP_ENV APP_DEBUG APP_WORKDIR PUBLIC_VOLUME APP_URL FRONTEND_URL TRUSTED_PROXIES \
    DB_CONNECTION DB_HOST DB_PORT DB_USERNAME DB_PASSWORD DB_DATABASE \
    CACHE_STORE QUEUE_CONNECTION SANCTUM_STATEFUL_DOMAINS \
    SESSION_DRIVER SESSION_LIFETIME SESSION_DOMAIN SESSION_PATH SESSION_SECURE_COOKIE SESSION_SAME_SITE SESSION_HTTPONLY \
    SKIP_PUBLIC_SYNC \
    FILESYSTEM_DISK AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION \
    AWS_BUCKET AWS_URL AWS_TEMPORARY_URL AWS_ENDPOINT AWS_USE_PATH_STYLE_ENDPOINT \
    BACKUP_AWS_BUCKET BACKUP_TEMPORARY_DIRECTORY \
    USE_SSO IAM_ENABLED IAM_APP_KEY IAM_HOST IAM_BASE_URL IAM_ISSUER IAM_JWT_SECRET IAM_JWT_ALGORITHM \
    IAM_IDENTIFIER_FIELD IAM_SYNC_ROLES IAM_SYNC_UNIT_KERJA IAM_UNIT_KERJA_MODEL IAM_LOGOUT_URL \
    IAM_ROLE_GUARD_NAME IAM_ALLOW_ROLELESS_SSO IAM_USER_SYNC_MODE IAM_ROLE_SYNC_MODE \
    IAM_USER_SYNC_FROM_IAM_ALLOW_CREATE IAM_ROLE_SYNC_FROM_IAM_ALLOW_CREATE \
    IAM_BACKCHANNEL_METHOD IAM_BACKCHANNEL_VERIFY IAM_BACKCHANNEL \
    IAM_VERIFY_ENDPOINT IAM_REFRESH_TOKEN_ENDPOINT \
    IAM_BACKCHANNEL_USER_APPLICATIONS_ENDPOINT IAM_USER_APPLICATIONS_ENDPOINT \
    LOG_CHANNEL LOG_STACK LOG_LEVEL; do
    eval "is_set=\${${var}+x}"
    if [ "$is_set" = "x" ]; then
        eval "val=\${$var}"
        set_env "$var" "$val"
    fi
done

echo "✅ .env assembled"

# Wait for MySQL database if configured
if [ "${DB_CONNECTION:-mysql}" = "mysql" ] && [ -n "${DB_HOST:-}" ]; then
    echo "⏳ Waiting for database (${DB_HOST}:${DB_PORT:-3306})..."
    php -r '
    $host  = getenv("DB_HOST") ?: "database-core";
    $port  = (int) (getenv("DB_PORT") ?: 3306);
    $start = time();
    while (true) {
        $fp = @fsockopen($host, $port, $e, $s, 2);
        if ($fp) { fclose($fp); fwrite(STDOUT, "✅ DB ready\n"); break; }
        if (time() - $start > 60) { fwrite(STDERR, "⚠️ DB wait timeout (continuing)\n"); break; }
        fwrite(STDOUT, "… waiting {$host}:{$port}\n");
        sleep(2);
    }
    '
fi

# Ensure APP_KEY is set
if [ -n "${APP_KEY:-}" ]; then
    set_env APP_KEY "${APP_KEY}"
else
    unset APP_KEY
fi

if ! grep -q "^APP_KEY=" .env; then
    echo "APP_KEY=" >> .env
fi

APP_KEY_VALUE=$(grep -E '^APP_KEY=' .env | head -1 | cut -d'=' -f2- | tr -d '\r' || true)
if [ -z "${APP_KEY_VALUE}" ] || [ "${APP_KEY_VALUE}" = "base64:" ] || [ "${#APP_KEY_VALUE}" -le 10 ]; then
    echo "🔐 Generating APP_KEY..."
    rm -f bootstrap/cache/*.php 2>/dev/null || true
    unset APP_KEY
    php artisan key:generate --force
fi

# Permissions & runtime directories
echo "🔧 Setting up storage & cache permissions..."
mkdir -p storage/framework/cache/data \
         storage/framework/sessions \
         storage/framework/views \
         storage/framework/testing \
         storage/logs \
         storage/app/public \
         storage/app/private \
         storage/app/browsershot-temp \
         storage/app/backup-temp \
         bootstrap/cache

touch storage/logs/laravel.log
rm -rf storage/framework/views/* 2>/dev/null || true
rm -rf bootstrap/cache/*.php 2>/dev/null || true

chown -R www:www storage bootstrap/cache 2>/dev/null || true
chmod -R ug+rwX storage bootstrap/cache 2>/dev/null || true
chmod 700 storage/app/browsershot-temp 2>/dev/null || true
chmod 664 storage/logs/laravel.log 2>/dev/null || true

echo "✅ Permissions set"

# Package discovery & cache handling
echo "🔍 Running package:discover..."
run_as_www php artisan package:discover --ansi 2>&1 || echo "⚠️ package:discover warning"

run_as_www php artisan config:clear >/dev/null 2>&1 || true
run_as_www php artisan route:clear  >/dev/null 2>&1 || true
run_as_www php artisan view:clear   >/dev/null 2>&1 || true
run_as_www php artisan event:clear  >/dev/null 2>&1 || true

if [ "${APP_ENV}" = "production" ]; then
    echo "♻️  Caching config & events for production..."
    run_as_www php artisan config:cache >/dev/null 2>&1 || echo "⚠️ config:cache warning"
    run_as_www php artisan event:cache  >/dev/null 2>&1 || echo "⚠️ event:cache warning"
fi

# Storage symlink if needed
if [ ! -L public/storage ] && [ ! -e public/storage ]; then
    run_as_www php artisan storage:link >/dev/null 2>&1 || true
fi

# Sync public assets if PUBLIC_VOLUME differs from APP_WORKDIR/public
if [ -n "${PUBLIC_VOLUME}" ] && [ -d "${PUBLIC_VOLUME}" ] && [ "${SKIP_PUBLIC_SYNC:-false}" != "true" ]; then
    SOURCE_REAL=$(cd "${APP_WORKDIR}/public" 2>/dev/null && pwd || echo "${APP_WORKDIR}/public")
    DEST_REAL=$(cd "${PUBLIC_VOLUME}" 2>/dev/null && pwd || echo "${PUBLIC_VOLUME}")
    if [ "${SOURCE_REAL}" != "${DEST_REAL}" ]; then
        echo "📦 Syncing public assets to ${PUBLIC_VOLUME}..."
        cp -r "${APP_WORKDIR}/public/." "${PUBLIC_VOLUME}/" 2>/dev/null || true
        chown -R www:www "${PUBLIC_VOLUME}" 2>/dev/null || true
    fi
fi

if [ $# -eq 0 ]; then
    set -- php-fpm -F
fi

echo "🚀 Starting: $*"
exec "$@"
