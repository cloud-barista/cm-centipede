#!/usr/bin/env bash
#
# lib/db-matrix.sh — the CSP-agnostic matrix runner
#
# The entry point (scripts/<csp>-db-matrix.sh) sets the CSP and title, then calls
# matrix_main.
#
#   engine
#     └ one target version ─── cm-beetle creates the managed instance (5-30 min)
#          └ source versions ── cell: source container -> target DB -> honeybee -> centipede -> validation
#        ─── cm-beetle deletes it
#
# The number of instances equals the number of target versions, not the number of
# cells. The source is not an official image but one this folder builds with
# systemd in it, so it is built once per version and cached (lib/source.sh).
#
# ── The migration and the verdict belong to someone else ────────────────────
# This matrix does not call data-mig. cm-honeybee collects the source and
# cm-centipede plans, migrates and validates; this file calls the two and turns
# the answers into a table. So a verdict rests on centipede's validationStatus
# rather than on a snapshot string comparison.
#
# Verdicts
#   PASS  — migration completed and validation passed
#   BLOCK — a higher-to-lower pair that POST /plans/target refused with a 400 (expected)
#   FAIL  — anything else
#   SKIP  — filtered out by ONLY_CELLS/ONLY_ENGINES, or the column could not be
#           prepared (instance failed, endpoint unreachable, creation probe failed)

if [ -n "${MATRIX_DB_MATRIX_SH:-}" ]; then return 0; fi
MATRIX_DB_MATRIX_SH=1

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=./beetle.sh
. "$LIB_DIR/beetle.sh"
# shellcheck source=./source.sh
. "$LIB_DIR/source.sh"
# shellcheck source=./honeybee.sh
. "$LIB_DIR/honeybee.sh"
# shellcheck source=./centipede.sh
. "$LIB_DIR/centipede.sh"

MATRIX_DIR="$(cd "$LIB_DIR/../.." && pwd)"

# Updated per column - carried into the result JSON as is.
COLUMN_GRANT_PUBLIC=""
# The schema PostgreSQL cells were restored into. Empty means public, the normal
# case; a name means public was unusable and the probe found this one workable, so
# a PASS in that column is a PASS into this schema.
COLUMN_PG_SCHEMA=""

declare -A CELL_STATUS CELL_ELAPSED CELL_DETAIL CELL_SRCVER CELL_MIGID CELL_VALID
CREATED_INSTANCES=()
ACTIVE_TARGET_DB=""
ACTIVE_INSTANCE=""
ACTIVE_ENGINE=""
MATRIX_FAILED=0
COLUMN_ERRORS=0
NETWORK_READY=0

# honeybee's SourceGroup id — obtained once per run.
HB_SG_ID=""

# ---------------------------------------------------------------------------
# Reading the settings
# ---------------------------------------------------------------------------
engines_of()      { printf '%s' "${ONLY_ENGINES:-$(csp_env "$CSP" ENGINES)}"; }
src_versions_of() { csp_env "$CSP" "$(upper "$1")_SRC_VERSIONS"; }
dst_versions_of() { csp_env "$CSP" "$(upper "$1")_DST_VERSIONS"; }

usage() {
	cat <<USAGE
$CSP_TITLE managed-RDBMS version matrix — usage

  $(basename "$0") [options]

Options:
  --engines "E1 E2"            engines to run (default: $(upper "$CSP")_ENGINES)
  --src-versions "V1 V2"       source versions — only with a single engine
  --dst-versions "V1 V2"       target versions — only with a single engine
  --only "SRC:DST ..."         run only these cells ("engine:SRC:DST" also works)
  --mode direct|ssh            how honeybee reaches the source (default: $MODE)
  --keep-instance              keep the managed instances at the end (they keep billing)
  --keep-on-fail               keep a failed cell's source container
  --stop-on-fail               stop at the first FAIL
  --tls-mode MODE              transport security for the target (default: $TARGET_TLS_MODE)
                               auto|disable|prefer|require|verify-ca|verify-full
                               auto — centipede picks it from cm-beetle's report
  --target-db-create WHO       who creates the target database (default: $TARGET_DB_CREATE)
                               centipede — centipede creates it and owns it, so a
                                           failed migration drops it whole
                               matrix    — this script creates it first, so
                                           centipede finds it and only empties it
  --cleanup                    do not run the matrix; reclaim everything this
                               matrix left in the cb-tumblebug namespace
  -h, --help                   this help

⚠ Requires cm-honeybee, cm-centipede, cm-beetle and cb-tumblebug to be running,
  with the <csp>-<region> connection registered. Checked in steps 1 and 2.

Options that do not exist, and why:
  --scope                centipede's DBMS migration is always full scope.
  --async                centipede is always asynchronous; polling is the only way.
  --skip-version-check   the centipede API has no way to skip the version check.
  --secure-transport     there is no parameter-group API anywhere in the beetle
                         stack, so the CSP's setting cannot be changed from here.

One managed instance is created per target version, and creating one takes 5-30
minutes. If an interrupted run left resources behind, --cleanup reclaims them by
listing the namespace - there is no local state file to lose.
USAGE
}

parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
		--engines)      ONLY_ENGINES="$2"; shift 2 ;;
		--src-versions) CLI_SRC_VERSIONS="$2"; shift 2 ;;
		--dst-versions) CLI_DST_VERSIONS="$2"; shift 2 ;;
		--only)         ONLY_CELLS="$2"; shift 2 ;;
		--mode)         MODE="$2"; shift 2 ;;
		--keep-instance) KEEP_INSTANCE=1; shift ;;
		--keep-on-fail) KEEP_ON_FAIL=1; shift ;;
		--stop-on-fail) STOP_ON_FAIL=1; shift ;;
		--tls-mode)     TARGET_TLS_MODE="$2"; shift 2 ;;
		--target-db-create) TARGET_DB_CREATE="$2"; shift 2 ;;
		--cleanup)      CLEANUP_ONLY=1; shift ;;
		-h|--help)      usage; exit 0 ;;
		--scope|--async|--skip-version-check)
			die "$1 does not exist in this folder — the centipede API has no counterpart. See --help." ;;
		--secure-transport)
			die "--secure-transport does not exist on the beetle path — there is no parameter-group
       API in the stack, so the CSP's require_secure_transport cannot be changed. See --help." ;;
		*) echo "unknown option: $1" >&2; usage; exit 1 ;;
		esac
	done
}

# assert_tls_mode ENGINES — check the target TLS mode is usable before anything is created.
assert_tls_mode() {
	local engines="$1" mode m engine known=0
	mode="$(target_tls_mode)"

	for m in $TLS_MODES; do
		[ "$m" = "$mode" ] && { known=1; break; }
	done
	if [ "$known" -ne 1 ]; then
		fail "unknown TARGET_TLS_MODE value: '$TARGET_TLS_MODE'"
		fail "  Allowed values: $TLS_MODES"
		return 1
	fi

	# MongoDB has no prefer: a client either negotiates TLS or it does not, with
	# nowhere to fall back to, and data-mig's ValidateDBMS rejects it for the same
	# reason. It does not stop the run: when one CSP is run with several engines,
	# standing the other columns still over one mongodb costs too much. The mongodb
	# cells alone drop, and the result records which mode they ran at.
	for engine in $engines; do
		tls_mode_downgraded "$engine" || continue
		warn "$engine cannot use TLS mode $mode, so it runs at $(target_tls_mode "$engine")."
		warn "  To check it over TLS, run with --tls-mode require (it applies to every engine)."
	done

	# auto verifies against the CA cb-spider collected from the instance, so the
	# trust-store warning belongs to the explicit verify modes alone.
	case "$mode" in
	auto)
		info "TLS mode auto: centipede decides per connection from cm-beetle's secure-transport"
		info "  report; the mode it settled on is in centipede's server log." ;;
	verify-ca|verify-full)
		warn "TLS mode $mode uses the system trust store only."
		warn "  RDS and NCP sign with their own CAs, so verification may fail."
		warn "  --tls-mode auto verifies against the CA cb-spider collected instead." ;;
	esac
	return 0
}

# assert_target_db_create — the value is legal, before anything is created.
#
#   It also normalises. matrix_defaults lowers what .env supplied, but parse_args
#   runs after it, so --target-db-create MATRIX would reach the cells as written
#   and fail every later comparison against "matrix" - silently taking the other
#   mode rather than erroring. Lowering here, after both, is the one place that
#   sees the final value.
assert_target_db_create() {
	TARGET_DB_CREATE="$(lower "${TARGET_DB_CREATE:-}")"
	case "$TARGET_DB_CREATE" in
	centipede|matrix) return 0 ;;
	esac
	fail "unknown TARGET_DB_CREATE value: '$TARGET_DB_CREATE'"
	fail "  Allowed values: centipede matrix"
	return 1
}

# assert_managed_engines ENGINES — engines centipede will accept behind a
#   beetleDb target reference, before anything is created.
#
#   This folder names its target as a beetleDb reference, and centipede's
#   validateManagedEngine (core/migration/dbms.go) rejects any engine but mysql
#   and mariadb there - cb-tumblebug prepares no other kind. That is the same
#   set beetle_engines already allows, so this refuses nothing that would
#   otherwise have run; it exists so the day BEETLE_ENGINES_<CSP> is widened, the
#   second wall is named here rather than found at plan time.
assert_managed_engines() {
	local engines="$1" engine
	for engine in $engines; do
		case "$(lower "$engine")" in
		mysql|mariadb) continue ;;
		esac
		fail "$engine cannot be a target behind a beetleDb connection."
		fail "  cm-centipede's validateManagedEngine accepts mysql and mariadb only there,"
		fail "  because cb-tumblebug prepares no other managed engine. This folder always"
		fail "  names its target as a beetleDb reference, so there is no inline-db path to"
		fail "  fall back to."
		fail "  If cm-beetle has since gained this engine, widen validateManagedEngine in"
		fail "  cm-centipede (pkg/core/migration/dbms.go) as well as BEETLE_ENGINES_$(upper "$CSP")."
		return 1
	done
	return 0
}

# cell_selected ENGINE SVER DVER — the ONLY_CELLS filter
cell_selected() {
	[ -z "$ONLY_CELLS" ] && return 0
	grep -qw -- "$1:$2:$3" <<<"$ONLY_CELLS" && return 0
	grep -qw -- "$2:$3"    <<<"$ONLY_CELLS" && return 0
	return 1
}

# ---------------------------------------------------------------------------
# Cells
# ---------------------------------------------------------------------------
finish_cell() {
	CELL_STATUS["$1"]="$2"; CELL_ELAPSED["$1"]="$3"; CELL_DETAIL["$1"]="$4"
	case "$2" in
	PASS)  echo -e "  ${C_OK}▣ $1 : PASS${C_OFF}  ($(secs_fmt "$3"))" ;;
	BLOCK) echo -e "  ${C_WARN}▣ $1 : BLOCK${C_OFF} ($(secs_fmt "$3")) — $4" ;;
	SKIP)  echo -e "  ▣ $1 : SKIP — $4" ;;
	*)     echo -e "  ${C_ERR}▣ $1 : FAIL${C_OFF}  ($(secs_fmt "$3")) — $4" ;;
	esac
	pause
}

# cleanup_cell ENGINE RC — tidy up after a cell. The target database always goes,
#   under either TARGET_DB_CREATE: centipede drops only what it created and only
#   when the migration failed, so a cell that passed always leaves one behind, and
#   the next cell in this column needs the name free and empty. Dropping one that
#   centipede already dropped is not an error - logical_db_drop treats absent as
#   done.
cleanup_cell() {
	local engine="$1" rc="$2"
	if [ -n "$ACTIVE_TARGET_DB" ]; then
		target_db_drop "$CSP" "$engine" "$ACTIVE_TARGET_DB" >/dev/null 2>&1
		ACTIVE_TARGET_DB=""
	fi
	cp_delete_migration
	if [ "$rc" -ne 0 ] && [ "$KEEP_ON_FAIL" = "1" ]; then
		warn "KEEP_ON_FAIL=1 — keeping the source container ($(src_container "$engine"))"
		KEEP_CONTAINERS=1
		return 0
	fi
	src_stop "$engine"
}

# run_cell ENGINE SVER DVER
run_cell() {
	local engine="$1" sver="$2" dver="$3"
	local key="$engine:$sver:$dver"
	local started ended elapsed img conn_id db_json src_model mig_name expect_block=0
	version_gt "$sver" "$dver" && expect_block=1

	# Clear what the previous cell left. If this cell ends at the plan step,
	# cp_migrate is never called, and cleanup_cell would then delete the previous
	# cell's migration record.
	CP_MIGRATION_ID=""; CP_STATUS=""; CP_VALIDATION=""; CP_ERROR=""

	banner "cell [$engine] $sver -> $dver   (source $MODE -> target direct, TLS=$(target_tls_mode "$engine"))"
	started="$(date +%s)"

	# ── 1) Source ───────────────────────────────────────────────────────────
	sub "1) source container — image, start, wait for initialization"
	img="$(src_image "$engine" "$sver")" \
		|| { finish_cell "$key" FAIL 0 "source image build failed ($engine:$sver)"; return; }
	src_start "$engine" "$sver" "$img" "$MODE" \
		|| { finish_cell "$key" FAIL 0 "source container failed to start"; cleanup_cell "$engine" 1; return; }
	src_wait_ready "$engine" \
		|| { finish_cell "$key" FAIL 0 "source initialization failed (matrix-init.service)"; cleanup_cell "$engine" 1; return; }
	if [ "$MODE" = "ssh" ]; then
		src_inject_ssh_key "$engine" \
			|| { finish_cell "$key" FAIL 0 "source SSH setup failed"; cleanup_cell "$engine" 1; return; }
	fi
	CELL_SRCVER["$key"]="$(src_server_version "$engine")"
	info "source server version: ${CELL_SRCVER[$key]:-(unreadable)}   (asked for $sver)"

	# ── 2) Target database ──────────────────────────────────────────────────
	# Who creates it is TARGET_DB_CREATE's whole job, and it decides more than it
	# looks: centipede's EnsureTargetDatabase reports whether it created the
	# database, and that flag is what picks the undo path for a failed cell - a
	# database centipede made is dropped whole, one it found is emptied by
	# data-mig's rollback and kept.
	#
	# Either way anything left from a previous cell goes first. data-mig requires
	# the target to exist and be empty, so a leftover fails as target-not-empty
	# under "matrix", and under "centipede" it also makes centipede find a database
	# it does not own - taking the wrong undo path for the rest of the cell.
	#
	# ACTIVE_TARGET_DB is set in both modes: it names what cleanup_cell has to
	# reclaim, not what this script created.
	if [ "$TARGET_DB_CREATE" = "matrix" ]; then
		sub "2) creating the target database — $ACTIVE_INSTANCE (this script)"
		target_db_create "$CSP" "$engine" "$DST_DB" \
			|| { finish_cell "$key" FAIL 0 "target database creation failed ($DST_DB)"; cleanup_cell "$engine" 1; return; }
	else
		sub "2) target database — $ACTIVE_INSTANCE (left to cm-centipede)"
		target_db_clear "$CSP" "$engine" "$DST_DB"
		info "target database: $DST_DB will be created by cm-centipede through cm-beetle"
	fi
	ACTIVE_TARGET_DB="$DST_DB"

	# ── 3) honeybee ─────────────────────────────────────────────────────────
	sub "3) collecting the source — cm-honeybee"
	conn_id="$(hb_connection "$HB_SG_ID" "$engine")" \
		|| { finish_cell "$key" FAIL 0 "honeybee connection could not be obtained"; cleanup_cell "$engine" 1; return; }
	hb_import "$HB_SG_ID" "$conn_id" \
		|| { finish_cell "$key" FAIL 0 "honeybee source collection failed"; cleanup_cell "$engine" 1; return; }
	db_json="$(hb_databases "$HB_SG_ID" "$conn_id")" \
		|| { finish_cell "$key" FAIL 0 "honeybee collection result could not be read"; cleanup_cell "$engine" 1; return; }

	local db_count
	db_count="$(printf '%s' "$db_json" | jq -r '(.databases // []) | length' 2>/dev/null)"
	if [ "${db_count:-0}" -eq 0 ]; then
		finish_cell "$key" FAIL 0 "no databases collected (check the source account and address)"
		cleanup_cell "$engine" 1; return
	fi
	printf '%s' "$db_json" | jq -r '(.databases // [])[] | "    - \(.database)  (tables: \(.tables // [] | length))"'
	src_model="$(hb_source_model "$conn_id" "$db_json")"

	# ── 4) Plan ─────────────────────────────────────────────────────────────
	sub "4) target plan — POST /plans/target"
	if ! cp_plan "$src_model" "$engine" "$SRC_DB" "$DST_DB"; then
		ended="$(date +%s)"; elapsed=$((ended - started))
		if [ "$CP_DOWNGRADE" = "1" ] && [ "$expect_block" = "1" ]; then
			# Higher-to-lower is an expected refusal; no migration was even created.
			# It is not a failure, so cleanup runs with rc=0: there is no reason to
			# keep the source container even with KEEP_ON_FAIL on, and one left
			# behind would block the next cell's port.
			finish_cell "$key" BLOCK "$elapsed" "plan refused (downgrade) - $CP_ERROR"
			cleanup_cell "$engine" 0
		else
			finish_cell "$key" FAIL "$elapsed" "plan failed - $CP_ERROR"
			explain_centipede_beetle "$CP_ERROR"
			explain_dbtype_mismatch "$CP_ERROR" "$engine"
			explain_insecure_transport "$CP_ERROR" "$CSP"
			explain_pg_maintenance_db "$CP_ERROR"
			cleanup_cell "$engine" 1
		fi
		return
	fi
	cp_plan_summary

	# ── 5) Migration ────────────────────────────────────────────────────────
	mig_name="${MIGRATION_PREFIX:-cpbdb}-$engine-${sver//./_}-${dver//./_}-$(date '+%Y%m%d-%H%M%S')"
	sub "5) migration — POST /migration ($mig_name)"
	if ! cp_migrate "$mig_name"; then
		ended="$(date +%s)"; elapsed=$((ended - started))
		finish_cell "$key" FAIL "$elapsed" "migration could not be created - $CP_ERROR"
		cleanup_cell "$engine" 1
		return
	fi
	CELL_MIGID["$key"]="$CP_MIGRATION_ID"
	info "MIGRATION_ID=$CP_MIGRATION_ID   dbmsOnFailure=${DBMS_ON_FAILURE:-cleanup}"

	if ! cp_poll; then
		ended="$(date +%s)"; elapsed=$((ended - started))
		# The migration never finished, so validation is not reached and step 7
		# never runs - the log is read here instead, where it says what broke.
		sub "6) migration log — GET /migration/$CP_MIGRATION_ID/logs"
		cp_migration_logs
		finish_cell "$key" FAIL "$elapsed" "[$CP_STATUS] $CP_ERROR"
		explain_centipede_beetle "$CP_ERROR"
		explain_insecure_transport "$CP_ERROR" "$CSP"
		explain_pg_maintenance_db "$CP_ERROR"
		cleanup_cell "$engine" 1
		return
	fi

	# ── 6) Validation ───────────────────────────────────────────────────────
	sub "6) validation — POST /migration/$CP_MIGRATION_ID/validation"
	cp_validate || true
	CELL_VALID["$key"]="$CP_VALIDATION"
	cp_validation_summary

	# ── 7) Migration log ────────────────────────────────────────────────────
	# Read after validation rather than before it: by now the log also carries
	# what any rollback did, and the verdict above is easier to read against the
	# per-item detail than the other way round.
	sub "7) migration log — GET /migration/$CP_MIGRATION_ID/logs"
	cp_migration_logs

	ended="$(date +%s)"; elapsed=$((ended - started))
	if [ "$CP_VALIDATION" = "passed" ]; then
		finish_cell "$key" PASS "$elapsed" "validation passed (source ${CELL_SRCVER[$key]:-?})"
		cleanup_cell "$engine" 0
	else
		finish_cell "$key" FAIL "$elapsed" "validation $CP_VALIDATION - $CP_ERROR"
		cleanup_cell "$engine" 1
	fi
}

# ---------------------------------------------------------------------------
# Running one column (one target version)
# ---------------------------------------------------------------------------
mark_column_skipped() {
	local engine="$1" dver="$2" reason="$3" sver key
	for sver in $(src_versions_of "$engine"); do
		key="$engine:$sver:$dver"
		[ -n "${CELL_STATUS[$key]:-}" ] && continue
		CELL_STATUS["$key"]="SKIP"; CELL_ELAPSED["$key"]=0; CELL_DETAIL["$key"]="$reason"
	done
}

# wait_target_reachable — wait until the endpoint accepts a TCP connection.
wait_target_reachable() {
	local waited=0 timeout="${TARGET_REACH_TIMEOUT:-180}" waiting=0
	if [ -z "$RDBMS_HOST" ] || [ -z "$RDBMS_PORT" ]; then
		fail "the target address is unknown (host='${RDBMS_HOST}' port='${RDBMS_PORT}')."
		return 1
	fi
	while [ "$waited" -lt "$timeout" ]; do
		if (echo > "/dev/tcp/$RDBMS_HOST/$RDBMS_PORT") >/dev/null 2>&1; then
			[ "$waiting" -eq 1 ] && printf '\n' >&2
			ok "target reachable: $RDBMS_HOST:$RDBMS_PORT"
			return 0
		fi
		waiting=1
		printf '\r    waiting for the target — %s:%s (%s)' "$RDBMS_HOST" "$RDBMS_PORT" "$(secs_fmt "$waited")" >&2
		sleep 5
		waited=$((waited + 5))
	done
	printf '\n' >&2
	fail "cannot reach the target endpoint: $RDBMS_HOST:$RDBMS_PORT (${timeout}s)"
	# What opens the address differs per CSP. Only on AWS is it the matrix's own
	# security group; the managed services below ignore it and are opened by
	# cb-spider instead, so that is where to look.
	case "$(lower "$CSP")" in
	alibaba)
		fail "  Check public access (publicAccess=$RDBMS_PUBLIC). cb-spider allocates the public"
		fail "  endpoint and sets the IP whitelist to 0.0.0.0/0; the security group plays no part."
		fail "  An allocation that failed three times rolls the instance back, so a reused"
		fail "  instance without one is worth checking in the RDS console."
		return 1 ;;
	azure)
		fail "  Check public access (publicAccess=$RDBMS_PUBLIC). cb-spider adds an AllowAll"
		fail "  firewall rule after the create and only logs a warning if that fails - look"
		fail "  for it under the server's Networking in the Azure portal. The security group"
		fail "  plays no part."
		return 1 ;;
	gcp)
		fail "  Check public access (publicAccess=$RDBMS_PUBLIC). cb-spider authorizes 0.0.0.0/0"
		fail "  on the instance (Connections > Networking in the Cloud SQL console); the"
		fail "  security group plays no part."
		return 1 ;;
	ncp) ;;
	*)
		fail "  Check public access (publicAccess=$RDBMS_PUBLIC) and the inbound rule on"
		fail "  security group $(sg_name "$CSP") ($MATRIX_ALLOWED_CIDR)."
		return 1 ;;
	esac
	# On NCP the matrix's security group plays no part: Cloud DB ignores it and
	# runs behind an ACG of its own. Two things gate the address, checked in order.
	if [ "$RDBMS_PUBLIC" != "true" ]; then
		fail "  No public domain (publicAccess=$RDBMS_PUBLIC). publicAccess is an observation,"
		fail "  not an echo of the request: cb-spider sets it true only when the instance"
		fail "  actually has a public domain, and falls back to the private one otherwise"
		fail "  (ncp/resources/RDBMSHandler.go). $RDBMS_HOST is the private domain, which is"
		fail "  unreachable from outside the VPC. Request the public domain in the console."
	fi
	if [ "$RDBMS_ACG_OPEN" != "true" ]; then
		fail "  The instance ACG has no inbound rule from cb-spider (ncpDBACGToAllowAllInbound="
		fail "  ${RDBMS_ACG_OPEN:-?}). Add TCP $RDBMS_PORT in the NCP console: Server > ACG > the ACG"
		fail "  of $RDBMS_CSP_NAME > Inbound - or set NCP_DB_ACG_ALLOW_ALL_INBOUND=true and"
		fail "  recreate the instance."
	fi
	if [ "$RDBMS_PUBLIC" = "true" ] && [ "$RDBMS_ACG_OPEN" = "true" ]; then
		fail "  Public domain and ACG rule are both in place - check this host's own outbound"
		fail "  path to $RDBMS_HOST:$RDBMS_PORT."
	fi
	return 1
}

run_column() {
	local engine="$1" dver="$2" sver key

	# No instance is created for a column with no cell to run.
	local any=0
	for sver in $(src_versions_of "$engine"); do
		if cell_selected "$engine" "$sver" "$dver"; then any=1; break; fi
	done
	if [ "$any" -eq 0 ]; then
		mark_column_skipped "$engine" "$dver" "excluded by filter"
		info "[$engine $dver] no cell to run, so no instance is created."
		return 0
	fi

	banner "[$engine] target version $dver — preparing the managed instance"
	if ! create_rdbms "$CSP" "$engine" "$dver"; then
		mark_column_skipped "$engine" "$dver" "target instance could not be prepared"
		if [ -n "$RDBMS_NAME" ]; then
			CREATED_INSTANCES+=("$RDBMS_NAME")
			ACTIVE_INSTANCE="$RDBMS_NAME"
		fi
		return 1
	fi
	CREATED_INSTANCES+=("$RDBMS_NAME")
	ACTIVE_INSTANCE="$RDBMS_NAME"
	ACTIVE_ENGINE="$engine"

	# Per-CSP hook — NCP waits here for the public-domain console step.
	if declare -F csp_after_instance_ready >/dev/null; then
		if ! csp_after_instance_ready "$engine" "$dver"; then
			mark_column_skipped "$engine" "$dver" "target access could not be prepared"
			return 1
		fi
	fi

	if ! wait_target_reachable; then
		mark_column_skipped "$engine" "$dver" "target endpoint unreachable"
		return 1
	fi

	COLUMN_GRANT_PUBLIC=""
	COLUMN_PG_SCHEMA=""

	# PostgreSQL is asked first whether a GRANT is needed. This is value gathering,
	# not a gate: whether this column can run is decided by the probe below, which
	# actually creates something.
	if [ "$(lower "$engine")" = "postgresql" ]; then
		pg_privilege_preflight "$CSP" || true
		COLUMN_GRANT_PUBLIC="$PG_GRANT_EFFECTIVE"
	fi

	# Create a target database once and drop it. Folding the whole column and
	# recording the sentence the CSP actually produced reads better than every cell
	# dying of the same error one at a time.
	if ! target_db_probe "$CSP" "$engine"; then
		mark_column_skipped "$engine" "$dver" "${TARGET_PROBE_REASON:-target database creation probe failed}"
		return 1
	fi
	# The probe, not the privilege query, decides which schema the cells write into,
	# so it is read after the probe has run.
	COLUMN_PG_SCHEMA="${PG_TARGET_SCHEMA:-}"

	for sver in $(src_versions_of "$engine"); do
		key="$engine:$sver:$dver"
		if ! cell_selected "$engine" "$sver" "$dver"; then
			CELL_STATUS["$key"]="SKIP"; CELL_ELAPSED["$key"]=0; CELL_DETAIL["$key"]="excluded by filter"
			continue
		fi
		run_cell "$engine" "$sver" "$dver"
		if [ "$STOP_ON_FAIL" = "1" ] && [ "${CELL_STATUS[$key]}" = "FAIL" ]; then
			warn "STOP_ON_FAIL=1 — stopping at the first failure."
			return 2
		fi
	done
	return 0
}

# release_column NAME — destroy the instance this column used.
release_column() {
	local name="$1" i
	[ -n "$name" ] || return 0
	if [ "${KEEP_INSTANCE:-0}" = "1" ]; then
		warn "KEEP_INSTANCE=1 — keeping the instance: $name  (it keeps billing)"
		warn "  $(rdbms_csp_label)"
		warn "  Reclaim it later: ./scripts/$(lower "$CSP")-db-matrix.sh --cleanup"
		ACTIVE_INSTANCE=""
		return 0
	fi
	delete_rdbms "$CSP" "$name"
	for i in "${!CREATED_INSTANCES[@]}"; do
		[ "${CREATED_INSTANCES[$i]}" = "$name" ] && unset 'CREATED_INSTANCES[i]'
	done
	CREATED_INSTANCES=("${CREATED_INSTANCES[@]}")
	ACTIVE_INSTANCE=""
}

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
cell_text() {
	local st="${CELL_STATUS[$1]:-SKIP}"
	case "$st" in
	PASS|FAIL|BLOCK) printf '%-5s %s' "$st" "$(secs_fmt "${CELL_ELAPSED[$1]:-0}")" ;;
	*)               printf 'SKIP' ;;
	esac
}
cell_color() {
	case "${CELL_STATUS[$1]:-SKIP}" in
	PASS)  printf '%b' "$C_OK" ;;
	BLOCK) printf '%b' "$C_WARN" ;;
	FAIL)  printf '%b' "$C_ERR" ;;
	*)     printf '' ;;
	esac
}

print_matrix() {
	local engine sver dver key line w=11
	local pass=0 blocked=0 failed=0 skipped=0

	local cond="  tls=$(target_tls_mode)"
	[ -n "$COLUMN_GRANT_PUBLIC" ] && cond="$cond  publicGrant=$COLUMN_GRANT_PUBLIC"
	[ -n "$COLUMN_PG_SCHEMA" ] && cond="$cond  pgTargetSchema=$COLUMN_PG_SCHEMA"
	banner "$CSP_TITLE version matrix result — source $MODE -> target direct  (beetle + honeybee + centipede)$cond"

	for engine in $(engines_of); do
		sub "$engine  (rows = source version, columns = target managed version)$(tls_mode_downgraded "$engine" && printf '  ⚠ TLS=%s' "$(target_tls_mode "$engine")")"
		line="  src \\ dst   │"
		for dver in $(dst_versions_of "$engine"); do line+="$(printf ' %-*s' "$w" "$dver")"; done
		echo -e "${C_HDR}$line${C_OFF}"
		line="  ────────────┼"
		for dver in $(dst_versions_of "$engine"); do line+="$(printf -- '-%.0s' $(seq 1 $((w + 1))))"; done
		echo "$line"
		for sver in $(src_versions_of "$engine"); do
			printf '  %-11s │' "$sver"
			for dver in $(dst_versions_of "$engine"); do
				key="$engine:$sver:$dver"
				printf ' %b%-*s%b' "$(cell_color "$key")" "$w" "$(cell_text "$key")" "$C_OFF"
			done
			echo
		done
	done

	for engine in $(engines_of); do
		for sver in $(src_versions_of "$engine"); do
			for dver in $(dst_versions_of "$engine"); do
				case "${CELL_STATUS[$engine:$sver:$dver]:-SKIP}" in
				PASS)  pass=$((pass + 1)) ;;
				BLOCK) blocked=$((blocked + 1)) ;;
				FAIL)  failed=$((failed + 1)) ;;
				*)     skipped=$((skipped + 1)) ;;
				esac
			done
		done
	done

	echo
	echo -e "  ${C_OK}PASS $pass${C_OFF} / ${C_WARN}BLOCKED(expected) $blocked${C_OFF} / ${C_ERR}FAIL $failed${C_OFF} / SKIP $skipped" \
		"  $((pass + blocked + failed + skipped)) cells   elapsed $(secs_fmt "$(( $(date +%s) - RUN_STARTED ))")"
	if [ "$COLUMN_ERRORS" -gt 0 ]; then
		fail "  $COLUMN_ERRORS column(s) had no target instance — their cells are left SKIP."
	fi

	sub "cell detail"
	for engine in $(engines_of); do
		for sver in $(src_versions_of "$engine"); do
			for dver in $(dst_versions_of "$engine"); do
				key="$engine:$sver:$dver"
				[ -n "${CELL_STATUS[$key]:-}" ] || continue
				printf '    %-8s %-8s → %-8s %-5s  %s\n' "$engine" "$sver" "$dver" \
					"${CELL_STATUS[$key]}" "${CELL_DETAIL[$key]:-}"
			done
		done
	done

	MATRIX_FAILED="$failed"
}

write_result_json() {
	local engine sver dver key engines="[]" cells
	for engine in $(engines_of); do
		cells="[]"
		for sver in $(src_versions_of "$engine"); do
			for dver in $(dst_versions_of "$engine"); do
				key="$engine:$sver:$dver"
				cells="$(jq -c \
					--arg s "$sver" --arg d "$dver" \
					--arg st "${CELL_STATUS[$key]:-SKIP}" \
					--arg de "${CELL_DETAIL[$key]:-}" \
					--arg sv "${CELL_SRCVER[$key]:-}" \
					--arg mid "${CELL_MIGID[$key]:-}" \
					--arg val "${CELL_VALID[$key]:-}" \
					--argjson el "${CELL_ELAPSED[$key]:-0}" \
					'. + [{srcVersion:$s, dstVersion:$d, status:$st, elapsedSec:$el,
					       srcServerVersion:$sv, migrationId:$mid,
					       validationStatus:$val, detail:$de}]' <<<"$cells")"
			done
		done
		# tlsMode is recorded per engine. MongoDB cannot use prefer and drops to
		# disable, so a run-wide targetTLSMode alone would make that column's PASS
		# read as something it is not.
		#
		# auto is recorded as auto. The mode centipede settled on is decided per
		# connection and reported only in centipede's server log, so nothing here
		# can read it back.
		engines="$(jq -c --arg e "$engine" --argjson c "$cells" \
			--arg tls "$(target_tls_mode "$engine")" \
			'. + [{engine:$e, tlsMode:$tls, cells:$c}]' <<<"$engines")"
	done
	# The conditions the result was obtained under are recorded with it. A PASS won
	# by attaching a parameter group that allows plaintext is not the same statement
	# as a PASS against untouched CSP defaults.
	jq -n --arg csp "$CSP" --arg prefix "$MATRIX_NAME_PREFIX" --arg ns "$MATRIX_NS" \
		--arg sm "$MODE" --arg ts "$(date '+%F %T')" --argjson e "$engines" \
		--arg gp "$COLUMN_GRANT_PUBLIC" --arg pgs "$COLUMN_PG_SCHEMA" \
		--arg tls "$(target_tls_mode)" --arg onfail "${DBMS_ON_FAILURE:-cleanup}" \
		--arg tdc "$TARGET_DB_CREATE" \
		'{csp:$csp, namePrefix:$prefix, nsId:$ns, preparer:"cm-beetle",
		  migrator:"cm-centipede", collector:"cm-honeybee", srcMode:$sm, dstMode:"direct",
		  dstConnection:"beetleDb", targetDbCreate:$tdc,
		  targetTLSMode:$tls, dbmsOnFailure:$onfail,
		  grantedPublicSchema:(if $gp == "" then null else ($gp == "true") end),
		  pgTargetSchema:(if $pgs == "" then null else $pgs end),
		  finishedAt:$ts, engines:$e}' \
		> "$RESULT_FILE"
	info "result JSON: $RESULT_FILE"
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
# cleanup_exit — however the run ends, no managed resource is left behind. An
#   instance surviving a Ctrl-C keeps billing. Only KEEP_INSTANCE=1 keeps one.
cleanup_exit() {
	local engine name
	trap - EXIT INT TERM

	if [ -n "$ACTIVE_TARGET_DB" ] && [ -n "$ACTIVE_INSTANCE" ]; then
		target_db_drop "$CSP" "$ACTIVE_ENGINE" "$ACTIVE_TARGET_DB" >/dev/null 2>&1
	fi
	if [ "${KEEP_CONTAINERS:-0}" != "1" ]; then
		for engine in $(engines_of); do src_stop "$engine"; done
	fi

	if [ "${#CREATED_INSTANCES[@]}" -gt 0 ]; then
		if [ "${KEEP_INSTANCE:-0}" = "1" ]; then
			warn "KEEP_INSTANCE=1 — keeping the instances (they keep billing). Columns left:"
			for name in "${CREATED_INSTANCES[@]}"; do
				warn "  instance $name  (namespace $MATRIX_NS)"
			done
			warn "  Reclaim: ./scripts/$(lower "$CSP")-db-matrix.sh --cleanup"
		else
			sub "removing the managed instances left"
			for name in "${CREATED_INSTANCES[@]}"; do delete_rdbms "$CSP" "$name"; done
			CREATED_INSTANCES=()
		fi
	fi

	if [ "$NETWORK_READY" = "1" ] && [ "${KEEP_INSTANCE:-0}" != "1" ] && [ "${KEEP_NETWORK:-0}" != "1" ]; then
		sub "removing the network"
		release_network "$CSP"
	fi

	rm -rf "${MATRIX_TMP:-/nonexistent}"
	exec 1>&- 2>&-
	wait "${LOG_TEE_PID:-}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# The body
# ---------------------------------------------------------------------------
matrix_main() {
	matrix_defaults
	CLI_SRC_VERSIONS=""; CLI_DST_VERSIONS=""
	parse_args "$@"

	# Logs — the two .log files accumulate across runs, each run opening with a
	# separator (see log_run_header). The result JSON is not a log but a single
	# document, so it is replaced; the run that produced it is in the run log.
	LOG_DIR="${LOG_DIR:-$MATRIX_DIR/logs}"
	LOG_NAME="$(lower "$CSP")-db-matrix"
	LOG_FILE="${LOG_FILE:-$LOG_DIR/$LOG_NAME.log}"
	API_LOG_FILE="${API_LOG_FILE:-$LOG_DIR/$LOG_NAME-api.log}"
	RESULT_FILE="${RESULT_FILE:-$LOG_DIR/$LOG_NAME-result.json}"

	# Created outside the NO_LOG check, because NO_LOG only silences the two .log
	# files - write_result_json still writes the result JSON in here. Creating it
	# only when logging is on would leave that write to fail at the very end of a
	# run, and these scripts run under `set -uo pipefail` without -e, so a failed
	# redirect does not stop anything: the run would print "result JSON: <path>"
	# and exit 0 having written nothing.
	mkdir -p "$LOG_DIR" || { echo "ERROR: could not create the log directory: $LOG_DIR" >&2; exit 1; }

	if [ "${NO_LOG:-0}" != "1" ]; then
		# The separator goes in before the tee is attached, so it lands in the file
		# without also being echoed to the terminal.
		log_run_header "$LOG_FILE" "$LOG_NAME" "$@"
		exec > >(tee >(sed -u -r 's/\x1b\[[0-9;]*[mK]//g' >> "$LOG_FILE")) 2>&1
		LOG_TEE_PID=$!
		api_log_init "$LOG_NAME" "$@"
		echo "run log     : $LOG_FILE  (appended)"
		echo "API call log: $API_LOG_FILE  (appended)"
		echo "result JSON : $RESULT_FILE  (replaced)"
	else
		API_LOG_FILE=""
	fi

	MATRIX_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cpmatrix.XXXXXX")"
	RUN_STARTED="$(date +%s)"
	KEEP_CONTAINERS=0
	trap 'cleanup_exit' EXIT INT TERM

	require_cmd docker jq curl
	docker info >/dev/null 2>&1 || die "the docker daemon is not running."

	# Before --cleanup too: it calls beetle and tumblebug with these credentials.
	assert_no_placeholder || die "placeholder check failed. Nothing was created."

	# --cleanup — do not run the matrix; only reclaim what is left.
	#   cb-tumblebug's namespace is the state, so this needs nothing from a previous
	#   run: the instances are found by name prefix in the list beetle returns.
	if [ "${CLEANUP_ONLY:-0}" = "1" ]; then
		banner "$CSP_TITLE — reclaiming what this matrix left in namespace $MATRIX_NS"
		beetle_preflight
		cleanup_all "$CSP"
		trap - EXIT INT TERM
		rm -rf "${MATRIX_TMP:-/nonexistent}"
		exit 0
	fi

	local engines engine
	engines="$(engines_of)"
	[ -n "$engines" ] || die "$(upper "$CSP")_ENGINES is empty. Name the engines to run."

	# --src-versions/--dst-versions are allowed with a single engine only. One list
	# across several engines would ask mariadb for mysql 8.0.
	if [ -n "$CLI_SRC_VERSIONS$CLI_DST_VERSIONS" ]; then
		[ "$(printf '%s\n' $engines | wc -l)" -eq 1 ] \
			|| die "--src-versions/--dst-versions need a single engine (name one with --engines)."
		local up; up="$(upper "$CSP")_$(upper "$engines")"
		[ -n "$CLI_SRC_VERSIONS" ] && export "${up}_SRC_VERSIONS=$CLI_SRC_VERSIONS"
		[ -n "$CLI_DST_VERSIONS" ] && export "${up}_DST_VERSIONS=$CLI_DST_VERSIONS"
	fi

	# Checked before the summary below rather than with the other asserts, because
	# the summary prints which mode is active and normalises nothing itself.
	assert_target_db_create || die "TARGET_DB_CREATE check failed. Nothing was created."

	banner "0. pre-flight — $CSP_TITLE managed-RDBMS version matrix"
	info "name prefix : $MATRIX_NAME_PREFIX   namespace: $MATRIX_NS"
	info "region/zones: $(csp_env "$CSP" REGION)   $(csp_env "$CSP" ZONE) / $(csp_env "$CSP" ZONE2)   connection: $(connection_name "$CSP")"
	info "prepare     : beetle $BEETLE_URL   tumblebug $TUMBLEBUG_URL"
	info "collect/move: honeybee $HB_BASE   centipede $CP_BASE"
	info "engines     : $engines"
	info "              managed by this CSP: $(csp_engines "$CSP")   creatable by beetle: $(beetle_engines "$CSP")"
	for engine in $engines; do
		info "  $engine — source [$(src_versions_of "$engine")]  ->  target [$(dst_versions_of "$engine")]"
	done
	info "source access: $MODE ($HOST_IP)   target access: direct"
	info "databases   : source $SRC_DB -> target $DST_DB"
	info "target conn : beetleDb reference (nsId=$MATRIX_NS) — centipede resolves the address"
	info "              through cm-beetle, so its own centipede.beetle.endpoint must name the"
	info "              same beetle as BEETLE_URL above"
	if [ "$TARGET_DB_CREATE" = "matrix" ]; then
		info "target db   : TARGET_DB_CREATE=matrix — this script creates it, so centipede finds"
		info "              one it does not own and a failed cell is emptied rather than dropped"
	else
		info "target db   : TARGET_DB_CREATE=centipede — centipede creates it through beetle and"
		info "              owns it, so a failed cell drops it whole"
	fi
	if [ "$(target_tls_mode)" = "auto" ]; then
		info "target TLS  : TARGET_TLS_MODE=auto   (centipede picks the migration's mode from cm-beetle)"
	else
		info "target TLS  : TARGET_TLS_MODE=$(target_tls_mode)   (data-mig's connection setting for the migration)"
	fi
	for engine in $engines; do
		tls_mode_downgraded "$engine" \
			&& info "              $engine alone runs at $(target_tls_mode "$engine") — it does not support $(target_tls_mode)"
	done
	info "on failure  : dbmsOnFailure=${DBMS_ON_FAILURE:-cleanup}"
	if [ "$(db_acg_open "$CSP")" = "true" ]; then
		warn "target ACG  : NCP_DB_ACG_ALLOW_ALL_INBOUND=true — cb-spider opens TCP 0.0.0.0/0 -> DB port"
		warn "              on each instance's ACG. Test instances only; each is deleted with its column."
	elif [ "$(lower "$CSP")" = "ncp" ]; then
		warn "target ACG  : NCP_DB_ACG_ALLOW_ALL_INBOUND=false — the instance ACG keeps no inbound"
		warn "              rule, so add one in the console or the target will not be reachable."
	fi
	[ -n "$ONLY_CELLS" ] && info "cells       : $ONLY_CELLS"

	assert_tls_mode "$engines" || die "TLS mode check failed. Nothing was created."
	assert_managed_engines "$engines" || die "engine check failed. Nothing was created."

	# Every CSP needs a network here, so every one needs two zones - there is no
	# default-VPC shortcut on either.
	local missing=""
	[ -n "$MATRIX_NS" ]                    || missing="$missing MATRIX_NS"
	[ -n "$(csp_env "$CSP" REGION)" ]      || missing="$missing $(upper "$CSP")_REGION"
	[ -n "$(csp_env "$CSP" ZONE)" ]        || missing="$missing $(upper "$CSP")_ZONE"
	[ -n "$(csp_env "$CSP" ZONE2)" ]       || missing="$missing $(upper "$CSP")_ZONE2"
	[ -n "$(csp_env "$CSP" VNET_CIDR)" ]   || missing="$missing $(upper "$CSP")_VNET_CIDR"
	[ -n "$missing" ] && die "these settings are empty:$missing
       Fill them in in $ENV_FILE."
	[ "$(csp_env "$CSP" ZONE)" != "$(csp_env "$CSP" ZONE2)" ] \
		|| die "$(upper "$CSP")_ZONE and _ZONE2 are the same. A managed RDBMS wants subnets in two zones.
       Nothing was created."

	# Every engine is checked first: learning that the fourth engine is impossible
	# after building three instances wastes all three.
	local engine_error=0
	for engine in $engines; do
		if ! assert_engine_known "$engine" "$CSP"; then
			engine_error=1
			continue
		fi
		[ -n "$(src_versions_of "$engine")" ] || die "$(upper "$CSP")_$(upper "$engine")_SRC_VERSIONS is empty."
		[ -n "$(dst_versions_of "$engine")" ] || die "$(upper "$CSP")_$(upper "$engine")_DST_VERSIONS is empty."
	done
	[ "$engine_error" -eq 0 ] || die "engine check failed. Nothing was created."

	assert_src_ports "$engines" || die "source port check failed. Nothing was created."

	# MongoDB runs direct-only: data-mig requires both sides to use the same
	# accessType, and a managed target has no shell, so it is always direct.
	if [ "$MODE" = "ssh" ]; then
		case " $engines " in
		*" mongodb "*) die "mongodb cannot run with MODE=ssh (both sides need the same accessType, and the target is direct).
       Drop it from --engines, or run with --mode direct." ;;
		esac
	fi

	# The env file holds the managed instance's master password in plain text, and
	# the file mode is the whole protection - there is no vault on this path.
	if [ -f "$ENV_FILE" ]; then
		local mode=""
		mode="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || stat -f '%Lp' "$ENV_FILE" 2>/dev/null || true)"
		case "$mode" in
		''|600|400) ;;
		*) warn "$ENV_FILE is mode $mode — it holds passwords, so chmod 600 is advised." ;;
		esac
	fi

	# The migration stack is checked first. Learning that honeybee is not running
	# should never cost a 30-minute instance.
	sub "1) migration stack — cm-honeybee / cm-centipede"
	hb_preflight || die "honeybee check failed. Nothing was created."
	cp_preflight || die "centipede check failed. Nothing was created."
	HB_SG_ID="$(hb_source_group "${HB_SOURCE_GROUP:-cpbdb-matrix}")" \
		|| die "could not obtain the honeybee SourceGroup. Nothing was created."
	info "honeybee SourceGroup: ${HB_SOURCE_GROUP:-cpbdb-matrix} ($HB_SG_ID)"

	sub "2) preparer — cm-beetle / cb-tumblebug"
	beetle_preflight
	assert_connection "$CSP" || die "connection check failed. Nothing was created."
	assert_db_zone "$CSP" || die "zone check failed. Nothing was created."
	assert_src_passwords || die "credential check failed. Nothing was created."
	assert_db_password "$CSP" || die "credential check failed. Nothing was created."
	assert_db_access "$CSP" || die "access setting check failed. Nothing was created."
	ensure_namespace || die "could not prepare the namespace. Nothing was created."

	sub "3) target versions — checked against the cb-tumblebug catalogue"
	local version_error=0
	for engine in $engines; do
		assert_target_versions "$CSP" "$engine" "$(dst_versions_of "$engine")" || version_error=1
	done
	[ "$version_error" -eq 0 ] || die "target version check failed. Nothing was created."

	if [ "$MODE" = "ssh" ]; then
		require_cmd ssh-keygen
		ensure_ssh_key || die "could not prepare the SSH key"
	fi

	for engine in $engines; do src_stop "$engine"; done

	sub "4) network — vNet with two subnets, plus a security group"
	# Every CSP. There is no default-VPC shortcut on the beetle path, and a managed
	# RDBMS wants subnets in two zones on any of them.
	NETWORK_READY=1
	ensure_network "$CSP" "$engines" || die "could not prepare the network."

	local dver rc
	for engine in $engines; do
		for dver in $(dst_versions_of "$engine"); do
			run_column "$engine" "$dver"
			rc=$?
			release_column "$ACTIVE_INSTANCE"
			[ "$rc" -eq 1 ] && COLUMN_ERRORS=$((COLUMN_ERRORS + 1))
			if [ "$rc" -eq 2 ]; then break 2; fi
		done
	done

	print_matrix
	write_result_json
	[ "${NO_LOG:-0}" != "1" ] && info "run log : $LOG_FILE"

	# A column that could not be prepared is a failure too. Ending with 0 while
	# leaving only SKIPs would read as success in CI.
	{ [ "$MATRIX_FAILED" -eq 0 ] && [ "$COLUMN_ERRORS" -eq 0 ]; } || exit 1
	exit 0
}

# ---------------------------------------------------------------------------
# Defaults — the env file and real shell variables win (${VAR:-default})
#   Precedence: CLI option > real shell variable > .env > here
# ---------------------------------------------------------------------------
matrix_defaults() {
	MATRIX_NAME_PREFIX="${MATRIX_NAME_PREFIX:-cpbdb}"
	MATRIX_ALLOWED_CIDR="${MATRIX_ALLOWED_CIDR:-0.0.0.0/0}"
	MATRIX_NS="${MATRIX_NS:-cpbdb01}"

	# The preparer. Every resource call goes to beetle; tumblebug answers the
	# namespace, the connection catalogue and the engine version lists only.
	# None of the credentials has a default: they are PLACEHOLDER_VARS, which the
	# operator sets in .env (see assert_no_placeholder).
	BEETLE_URL="${BEETLE_URL:-http://localhost:8056/beetle}"
	TUMBLEBUG_URL="${TUMBLEBUG_URL:-http://localhost:1323/tumblebug}"

	# The migration stack
	HB_BASE="${HB_BASE:-http://localhost:8081/honeybee}"
	CP_BASE="${CP_BASE:-http://localhost:8085/centipede}"
	HB_SOURCE_GROUP="${HB_SOURCE_GROUP:-cpbdb-matrix}"
	MIGRATION_PREFIX="${MIGRATION_PREFIX:-cpbdb}"
	KEEP_MIGRATION="${KEEP_MIGRATION:-1}"
	DBMS_ON_FAILURE="${DBMS_ON_FAILURE:-cleanup}"
	# POLL_INTERVAL is centipede's. beetle's async waits use RDBMS_POLL_INTERVAL:
	# a migration settles in seconds, a managed instance in tens of minutes, and one
	# value cannot serve both without either hammering beetle or dozing through a
	# finished migration.
	POLL_INTERVAL="${POLL_INTERVAL:-5}"
	MIGRATION_TIMEOUT="${MIGRATION_TIMEOUT:-1800}"
	VALIDATION_TIMEOUT="${VALIDATION_TIMEOUT:-600}"

	# How the source is reached. The target is managed and therefore always direct,
	# so there is no DST_MODE.
	MODE="${MODE:-direct}"

	HOST_IP="${HOST_IP:-127.0.0.1}"
	SRC_DB_USER="${SRC_DB_USER:-centipede}"
	SRC_DB="${SRC_DB:-matrix_db}"
	DST_DB="${DST_DB:-matrix_db}"
	SRC_PROVIDER="${SRC_PROVIDER:-onprem}"

	# No ADMIN_DB here. The target database is created and dropped through
	# cm-beetle's own logical database API, so nothing in this folder ever connects
	# to the instance to do it - whichever side makes the call.
	#
	# Who makes it is this. centipede is the default: the target is named as a
	# beetleDb reference, and creating the database behind such a reference is
	# something centipede does for itself (core/migration EnsureTargetDatabase),
	# through the same beetle API this script would have used. Letting it do so is
	# what this folder is here to exercise.
	#
	# "matrix" creates it first instead. centipede then finds a database it did not
	# create, and that flag decides the undo path for a failed cell: a database
	# centipede owns is dropped whole, one it merely found is emptied by data-mig's
	# rollback and kept. Both are real situations - an operator who prepares the
	# target ahead of time gets the second - so both are runnable.
	TARGET_DB_CREATE="$(lower "${TARGET_DB_CREATE:-centipede}")"

	# Transport security for the target. auto is the default because it is what a
	# beetleDb reference does when nothing is said: centipede asks cm-beetle how the
	# instance does TLS and connects to match - verified where cb-spider collected
	# a CA, plaintext where the instance offers no TLS (NCP).
	TARGET_TLS_MODE="${TARGET_TLS_MODE:-auto}"
	MONGODB_AUTH_SOURCE="${MONGODB_AUTH_SOURCE:-admin}"

	# There is no secure-transport switch and no PostgreSQL template setting on this
	# path. Both belonged to resources the matrix created itself; cm-beetle owns the
	# instance and its logical databases, and exposes neither a parameter group nor a
	# template argument.

	ONLY_ENGINES="${ONLY_ENGINES:-}"
	ONLY_CELLS="${ONLY_CELLS:-}"
	CLEANUP_ONLY="${CLEANUP_ONLY:-0}"
	STOP_ON_FAIL="${STOP_ON_FAIL:-0}"
	KEEP_ON_FAIL="${KEEP_ON_FAIL:-0}"
	KEEP_INSTANCE="${KEEP_INSTANCE:-0}"
	KEEP_NETWORK="${KEEP_NETWORK:-0}"
	REUSE_INSTANCE="${REUSE_INSTANCE:-1}"
	SRC_BUILD_TIMEOUT="${SRC_BUILD_TIMEOUT:-900}"
	READY_TIMEOUT="${READY_TIMEOUT:-300}"
	TARGET_REACH_TIMEOUT="${TARGET_REACH_TIMEOUT:-180}"
	# Creating a managed instance, and how often the async request is polled.
	RDBMS_TIMEOUT="${RDBMS_TIMEOUT:-2400}"
	RDBMS_POLL_INTERVAL="${RDBMS_POLL_INTERVAL:-15}"
	# 3, not 1: cb-tumblebug returns "deletion unconfirmed" while the CSP is still
	# releasing a resource, and NCP takes minutes over it.
	DELETE_RETRIES="${DELETE_RETRIES:-3}"
	DELETE_RETRY_WAIT="${DELETE_RETRY_WAIT:-60}"
	NO_PAUSE="${NO_PAUSE:-1}"
	NO_LOG="${NO_LOG:-0}"
	ENV_FILE="${ENV_FILE:-$MATRIX_DIR/.env}"
}
