#!/usr/bin/env bash
#
# gcp-db-matrix.sh — GCP managed-RDBMS version matrix
#
# The same matrix as aws-db-matrix.sh, against Cloud SQL for MySQL.
#
# ⚠ Engines: mysql only. GCP has no managed MariaDB or MongoDB, and Cloud SQL
#   for PostgreSQL exists but cm-beetle cannot ask for it yet
#   (BEETLE_ENGINES_GCP in lib/beetle.sh).
#
# ⚠ Public access must be true (GCP_DB_PUBLIC_ACCESS): a private Cloud SQL
#   instance needs Service Networking peering, which cb-spider does not create.
#   With true cb-spider authorizes 0.0.0.0/0 on the instance.
#
# ⚠ Versions: 8.0 and earlier only. From 8.4 on GCP creates Cloud SQL as
#   Enterprise Plus when no edition is named, which cb-spider does not do, and
#   that edition refuses the tier beetle recommends (db-n1-standard-2). Such a
#   column fails at creation - the pre-flight does not stop it. A larger source
#   profile does not help: beetle never recommends an Enterprise Plus tier -
#   GCP's catalogue lists them with vCpuCount -1, which beetle skips - and that
#   edition would turn the binary log on and stop the seed's stored function
#   anyway.
#
# Usage:
#   ./scripts/gcp-db-matrix.sh
#   ./scripts/gcp-db-matrix.sh --dst-versions "8.4"
#   ./scripts/gcp-db-matrix.sh --cleanup
#
# Settings live in .env at the root of this folder (never committed).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=./lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"
load_env_file "$ENV_FILE"

CSP="gcp"
CSP_TITLE="GCP"

# shellcheck source=./lib/db-matrix.sh
. "$SCRIPT_DIR/lib/db-matrix.sh"

matrix_main "$@"
