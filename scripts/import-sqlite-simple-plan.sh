#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Import Data SQLite (simple-plan/be/database/database.sqlite) ke MySQL
# =============================================================================
# Alur kerja aman:
#   1. Menjalankan `php artisan migrate --force` di container simple-plan-app
#      agar schema MySQL 8.0 dibuat murni dari Laravel Migrations (DDL akurat).
#   2. Mengekstrak seluruh data domain dari database.sqlite (mode read-only),
#      menormalisasi nilai tanggal SQLite (mis. warranty_until 'YYYY-MM-DD HH:MM:SS'
#      pada kolom DATE menjadi 'YYYY-MM-DD'), serta membungkus dalam transaksi
#      dengan FOREIGN_KEY_CHECKS=0 + TRUNCATE TABLE.
#   3. Mengimpor SQL data tersebut ke MySQL container (`database-core` -> `simple_plan_db`).
#   4. Mereset cache permission Spatie & cache Laravel di container aplikasi.
#
# Penggunaan:
#   ./scripts/import-sqlite-simple-plan.sh
#   ./scripts/import-sqlite-simple-plan.sh /path/custom/database.sqlite
#   ./scripts/import-sqlite-simple-plan.sh --export-only [output.sql]
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEFAULT_SQLITE="${PROJECT_DIR}/sources/simple-plan/be/database/database.sqlite"
DEFAULT_EXPORT="${PROJECT_DIR}/apps/simple-plan/sqlite-seed-data.sql"

DB_NAME="${DB_DATABASE:-simple_plan_db}"
DB_USER="${DB_USERNAME:-simple_plan_user}"
DB_PASS="${DB_PASSWORD:-simple_plan_password}"
APP_CONTAINER="simple-plan-app"

EXPORT_ONLY="false"
SQLITE_PATH="$DEFAULT_SQLITE"
OUTPUT_SQL="$DEFAULT_EXPORT"

if [ "${1:-}" = "--export-only" ]; then
    EXPORT_ONLY="true"
    OUTPUT_SQL="${2:-$DEFAULT_EXPORT}"
elif [ -n "${1:-}" ]; then
    SQLITE_PATH="$1"
fi

if [ ! -f "$SQLITE_PATH" ]; then
    echo "❌ File SQLite tidak ditemukan: $SQLITE_PATH" >&2
    exit 1
fi

echo "📦 Membaca SQLite (read-only): ${SQLITE_PATH}"
echo "📝 Menghasilkan dump MySQL data-only: ${OUTPUT_SQL}"

python3 - "$SQLITE_PATH" "$OUTPUT_SQL" <<'PY'
import sys, sqlite3, re

sqlite_path, out_path = sys.argv[1], sys.argv[2]

# Tabel runtime/ephemeral yang TIDAK perlu diimpor dari SQLite lokal
SKIP_TABLES = {
    "migrations",
    "sessions",
    "cache",
    "cache_locks",
    "jobs",
    "job_batches",
    "failed_jobs",
    "personal_access_tokens",
    "password_reset_tokens",
}

conn = sqlite3.connect(f"file:{sqlite_path}?mode=ro", uri=True)
cur = conn.cursor()

tables = [
    r[0]
    for r in cur.execute(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
    ).fetchall()
    if r[0] not in SKIP_TABLES
]

def sql_literal(val, col_type: str) -> str:
    if val is None:
        return "NULL"
    ctype = (col_type or "").strip().lower()
    if isinstance(val, (int, float)):
        return str(val)
    if isinstance(val, bytes):
        return "X'" + val.hex() + "'"
    s = str(val)
    # Normalisasi kolom DATE murni di MySQL strict mode jika SQLite menyimpan 'YYYY-MM-DD HH:MM:SS'
    if ctype == "date" and re.match(r"^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}", s):
        s = s[:10]
    s = (
        s.replace("\\", "\\\\")
         .replace("'", "\\'")
         .replace("\r", "\\r")
         .replace("\n", "\\n")
         .replace("\x00", "\\0")
    )
    return f"'{s}'"

with open(out_path, "w", encoding="utf-8") as out:
    out.write("-- =========================================================================\n")
    out.write("-- Auto-generated MySQL Data Import from simple-plan SQLite\n")
    out.write("-- Target DB: simple_plan_db (run AFTER `php artisan migrate --force`)\n")
    out.write("-- =========================================================================\n\n")
    out.write("SET NAMES utf8mb4;\n")
    out.write("SET TIME_ZONE = '+07:00';\n")
    out.write("SET FOREIGN_KEY_CHECKS = 0;\n")
    out.write("SET UNIQUE_CHECKS = 0;\n\n")

    # Truncate semua tabel domain agar idempotent saat di-run ulang
    for t in tables:
        out.write(f"TRUNCATE TABLE `{t}`;\n")
    out.write("\n")

    total_rows = 0
    populated_tables = 0

    for t in tables:
        col_info = cur.execute(f'PRAGMA table_info("{t}")').fetchall()
        col_names = [c[1] for c in col_info]
        col_types = [c[2] for c in col_info]
        rows = cur.execute(f'SELECT * FROM "{t}"').fetchall()
        if not rows:
            continue

        populated_tables += 1
        total_rows += len(rows)
        cols_sql = ", ".join(f"`{c}`" for c in col_names)
        out.write(f"-- Table `{t}` ({len(rows)} rows)\n")

        # Batch per 200 baris
        batch_size = 200
        for i in range(0, len(rows), batch_size):
            chunk = rows[i : i + batch_size]
            values_list = []
            for row in chunk:
                vals = ", ".join(sql_literal(v, col_types[idx]) for idx, v in enumerate(row))
                values_list.append(f"  ({vals})")
            out.write(f"INSERT INTO `{t}` ({cols_sql}) VALUES\n" + ",\n".join(values_list) + ";\n")
        out.write("\n")

    out.write("SET UNIQUE_CHECKS = 1;\n")
    out.write("SET FOREIGN_KEY_CHECKS = 1;\n")

print(f"✅ Berhasil mengekspor {total_rows} baris dari {populated_tables} tabel berisi data.")
PY

if [ "$EXPORT_ONLY" = "true" ]; then
    echo "✨ Mode --export-only selesai. File SQL siap di: ${OUTPUT_SQL}"
    exit 0
fi

if ! command -v docker >/dev/null 2>&1; then
    echo "❌ Command 'docker' belum tersedia di sesi ini. Aktifkan Docker Desktop WSL2 terlebih dahulu." >&2
    echo "ℹ️  File SQL hasil konversi sudah tersimpan di: ${OUTPUT_SQL}"
    exit 1
fi

DB_CONTAINER="database-core"
if ! docker ps --format '{{.Names}}' | grep -q "^database-core$" && docker ps --format '{{.Names}}' | grep -q "^database-service$"; then
    DB_CONTAINER="database-service"
fi

if ! docker ps --format '{{.Names}}' | grep -q "^${DB_CONTAINER}$"; then
    echo "❌ Container database '${DB_CONTAINER}' belum berjalan. Jalankan: ./rsch infra up && ./rsch db init" >&2
    exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -q "^${APP_CONTAINER}$"; then
    echo "❌ Container aplikasi '${APP_CONTAINER}' belum berjalan. Jalankan: ./rsch run-app simple-plan" >&2
    exit 1
fi

echo "🛠️  Menjalankan Laravel migrations pada MySQL (${DB_NAME})..."
docker exec "${APP_CONTAINER}" php artisan migrate --force

echo "📥 Mengimpor data SQLite ke MySQL (${DB_CONTAINER} -> ${DB_NAME})..."
docker exec -i "${DB_CONTAINER}" mysql --default-character-set=utf8mb4 -u"${DB_USER}" -p"${DB_PASS}" "${DB_NAME}" < "${OUTPUT_SQL}"

echo "🧹 Mereset cache Spatie Permission & Laravel..."
docker exec "${APP_CONTAINER}" php artisan permission:cache-reset || true
docker exec "${APP_CONTAINER}" php artisan cache:clear || true

echo "🎉 Import SQLite → MySQL (${DB_NAME}) selesai dengan sukses!"
