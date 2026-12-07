#!/usr/bin/env bash
set -euo pipefail

# Health check script for Simple Plan (BE + FE)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

BE_PORT="${SIMPLE_PLAN_HOST_PORT:-7400}"
FE_PORT="${FE_SIMPLE_PLAN_HOST_PORT:-7410}"
HOST_IP="${HOST_IP:-127.0.0.1}"

if [ -f "${PROJECT_DIR}/env/local.env" ]; then
    BE_PORT=$(grep -E '^SIMPLE_PLAN_HOST_PORT=' "${PROJECT_DIR}/env/local.env" | cut -d'=' -f2 | tr -d '\r"' || echo "7400")
    FE_PORT=$(grep -E '^FE_SIMPLE_PLAN_HOST_PORT=' "${PROJECT_DIR}/env/local.env" | cut -d'=' -f2 | tr -d '\r"' || echo "7410")
fi

echo "=== SIMPLE PLAN HEALTH CHECK ==="
echo ""

for c in simple-plan-app fe-simple-plan simple-plan-queue simple-plan-scheduler; do
    state=$(docker inspect -f '{{.State.Status}} (health: {{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}})' "$c" 2>/dev/null || echo "not running")
    printf "  %-24s : %s\n" "$c" "$state"
done

echo ""
if command -v curl >/dev/null 2>&1; then
    be_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://${HOST_IP}:${BE_PORT}/health" || echo "000")
    fe_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://${HOST_IP}:${FE_PORT}/health" || echo "000")
    echo "  BE Endpoint (http://${HOST_IP}:${BE_PORT}/health) : HTTP ${be_http}"
    echo "  FE Endpoint (http://${HOST_IP}:${FE_PORT}/health) : HTTP ${fe_http}"
fi
echo ""
