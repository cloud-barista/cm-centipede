#!/usr/bin/env bash
#
# alibaba-db-matrix.sh — Alibaba Cloud managed-RDBMS version matrix
#
# The same matrix as aws-db-matrix.sh, against ApsaraDB RDS. Nothing waits on a
# console step: the public endpoint is allocated through the API.
#
# ⚠ Engines: mysql and mariadb. Alibaba sells managed PostgreSQL and MongoDB too,
#   but cm-beetle cannot ask for them yet (BEETLE_ENGINES_ALIBABA in lib/beetle.sh).
#
# ⚠ Zone: ALIBABA_ZONE has to be the zone connection alibaba-ap-northeast-2 is
#   assigned. cb-spider places the instance there and hands it the first subnet
#   as its vSwitch; the pre-flight stops the run when the two disagree.
#
# ⚠ MariaDB is sold as HighAvailability only, so a mariadb column runs two nodes
#   and is billed for both, although a single node is asked for.
#
# ⚠ Time: a column's teardown takes about nine minutes on top of the create -
#   Alibaba deletes asynchronously and cb-tumblebug waits for the vSwitch.
#
# Usage:
#   ./scripts/alibaba-db-matrix.sh
#   ./scripts/alibaba-db-matrix.sh --engines mysql --dst-versions "8.0"
#   ./scripts/alibaba-db-matrix.sh --cleanup
#
# Settings live in .env at the root of this folder (never committed).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=./lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"
load_env_file "$ENV_FILE"

CSP="alibaba"
CSP_TITLE="Alibaba"

# shellcheck source=./lib/db-matrix.sh
. "$SCRIPT_DIR/lib/db-matrix.sh"

matrix_main "$@"
