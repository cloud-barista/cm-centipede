#!/usr/bin/env bash
#
# azure-db-matrix.sh — Azure managed-RDBMS version matrix
#
# The same matrix as aws-db-matrix.sh, against Azure Database for MySQL
# Flexible Server.
#
# ⚠ Engines: mysql only. Azure Database for MariaDB was retired on 2025-09-19,
#   and Azure's managed PostgreSQL exists but cm-beetle cannot ask for it yet
#   (BEETLE_ENGINES_AZURE in lib/beetle.sh).
#
# ⚠ Versions: 5.7 or 8.0.21 only (8.0 also means 8.0.21). cb-spider creates
#   every other version as 8.0.21 without saying so, so the pre-flight refuses
#   the rest. A source 8.4 against 8.0.21 is a downgrade and BLOCKs - that is
#   the right verdict.
#
# ⚠ Public access must be true (AZURE_DB_PUBLIC_ACCESS): with false cb-spider
#   would delegate the first subnet to Azure MySQL and never undo it.
#
# ⚠ Transport security: Flexible Server sets require_secure_transport=ON, so
#   TARGET_TLS_MODE=disable cannot reach it. auto, the default, uses TLS.
#
# Usage:
#   ./scripts/azure-db-matrix.sh
#   ./scripts/azure-db-matrix.sh --src-versions "8.0"
#   ./scripts/azure-db-matrix.sh --cleanup
#
# Settings live in .env at the root of this folder (never committed).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=./lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"
load_env_file "$ENV_FILE"

CSP="azure"
CSP_TITLE="Azure"

# shellcheck source=./lib/db-matrix.sh
. "$SCRIPT_DIR/lib/db-matrix.sh"

matrix_main "$@"
