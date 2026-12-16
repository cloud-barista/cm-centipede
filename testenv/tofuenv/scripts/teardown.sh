#!/usr/bin/env bash
# ==============================================================================
# teardown.sh — delete resources (tofu destroy)
# ------------------------------------------------------------------------------
#   ./scripts/teardown.sh <csp> <resource> [--engine e1,e2]
#     aws     : bucket | vm | database
#     ncp     : bucket | vm | database
#     alibaba : bucket | vm | database
#     azure   : bucket | vm | database
#     gcp     : bucket | vm | database
#
#   Examples:
#     ./scripts/teardown.sh aws database
#     ./scripts/teardown.sh aws database --engine postgresql
#     ./scripts/teardown.sh ncp database --engine mongodb
#
#   One engine at a time (database only):
#     --engine destroys just the engines named; the others keep running untouched.
#     aws: mysql | mariadb | postgresql, ncp: mysql | postgresql | mongodb,
#     alibaba: mysql | mariadb | postgresql | mongodb, azure: mysql | postgresql | mongodb,
#     gcp: mysql | postgresql.
#     It is a targeted destroy of those engines' own resources (see
#     db_engine_targets in scripts/lib/db-engines.sh), not an apply of the shorter
#     engine list: an apply would also roll any .env change into the engines that
#     stay, and on NCP that re-creates them. Removing the last engine left destroys
#     the whole module, shared subnet group / security group included, exactly as
#     a run without --engine does. A targeted destroy leaves the outputs as they
#     were, so it is followed by a refresh-only apply that clears the removed
#     engine's *_host / *_port - it changes no infrastructure.
#
#   One environment per prefix:
#     Only the workspace of the prefix .env sets is destroyed (see
#     scripts/lib/workspace.sh). To remove an environment made under another prefix,
#     put that prefix in .env and run this again. A workspace the destroy empties is
#     deleted, so ./scripts/list.sh stops listing it.
#
#   Retries:
#     A failed destroy is retried once, 60 seconds later (2 attempts in total). NCP
#     answers some delete calls with 500 / returnCode 1300 while the server the
#     resource belongs to is still being released, and the same call then succeeds.
#     If the second attempt fails too, the error is printed again at the end and the
#     script exits non-zero.
#
#   Stale NCP login keys:
#     A login key is the one failure that does not recover that way, and it is not
#     retried at all. When a destroy has removed everything except ncloud_login_key,
#     NCP keeps answering 500 / returnCode 1300 to the delete call - observed
#     unchanged over 12 minutes, and calling deleteLoginKeys directly answers the
#     same - so waiting only delays an identical failure and leaves the module stuck,
#     blocking the tofu/ncp/network cleanup. Recovery is immediate and runs in two
#     reported steps: drop the key from state, then re-run destroy to clear the
#     outputs.
#     Forgetting a key that may still exist is safe here because login key names carry
#     a random suffix (see random_id in tofu/ncp/vm and tofu/ncp/database): the next
#     preparation asks for a different name, so a leftover cannot collide with it.
#
#   NCP notes:
#     - ncp/bucket is emptied before it is destroyed. ncloud_objectstorage_bucket
#       has no force_destroy the way aws_s3_bucket does, and DeleteBucket fails
#       with 409 BucketNotEmpty while any object is left, so gendata deletes them
#       first (./scripts/gen-data.sh --target bucket --cleanup, needs go).
#     - tofu/ncp/network is handled automatically, mirroring prepare.sh. Only
#       tofu/ncp/vm and tofu/ncp/database resolve it by name, so once neither of
#       them holds state in the prefix any more this script destroys its network too.
#     - A module that tracks no resource is skipped rather than destroyed: the
#       destroy would be a no-op that still costs a full plan, and on NCP that plan
#       reads the by-name lookups.
#     - If NCP has not finished releasing the servers yet, destroying the network
#       can fail. That is reported as a warning, not an error: the requested
#       resource is already gone, and re-running this command converges.
#     - The ncloud provider hard-codes its delete wait (MySQL 5 min,
#       PostgreSQL/MongoDB 10 min) and does not support a timeouts block.
#       If the wait times out the delete API call has already been sent, so
#       simply re-running this command converges.
#
#   Alibaba notes:
#     - alibaba/bucket is emptied before it is destroyed, as ncp/bucket is.
#       alicloud_oss_bucket sets force_destroy, but the provider (2.2.0) lists
#       only one page of up to 1000 objects per attempt and gives up after
#       5 minutes, so a bucket holding a migration test's objects fails with
#       409 BucketNotEmpty. gendata empties it first, all pages, no time limit.
#     - tofu/alibaba/network is destroyed automatically once neither
#       alibaba/vm nor alibaba/database holds state, as ncp/network is.
#
#   Azure notes:
#     - azure/bucket removes only the container, blobs and all; the storage
#       account (AZURE_S3_ACCESS_KEY) existed before and is left in place.
#     - azure/vm and azure/database delete their resource group, and with it
#       everything in it. There is no network module to clean up.
#
#   GCP notes:
#     - gcp/bucket is NOT emptied first: google_storage_bucket sets force_destroy,
#       so the destroy deletes the objects itself. The HMAC key is left in place.
#     - gcp/vm deletes its own VPC with the VM. There is no network module to
#       clean up. The project APIs are left enabled, as they were found.
# ==============================================================================
set -euo pipefail

RUNNER="tofuenv-runner"
GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'

usage() {
    cat >&2 <<'EOF'
Usage: teardown.sh <csp> <resource> [--engine e1,e2]
  aws     : bucket | vm | database
  ncp     : bucket | vm | database
  alibaba : bucket | vm | database
  azure   : bucket | vm | database
  gcp     : bucket | vm | database

  --engine (database only) destroys just the engines named; the others stay.
    aws     : mysql | mariadb | postgresql
    ncp     : mysql | postgresql | mongodb
    alibaba : mysql | mariadb | postgresql | mongodb
    azure   : mysql | postgresql | mongodb
    gcp     : mysql | postgresql
  Removing the last engine destroys the whole database module.

  ncp/network and alibaba/network are destroyed automatically once neither vm nor
  database remains.
EOF
    exit 1
}

CSP=""; RESOURCE=""; ENGINE_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)  usage ;;
        --engine)
            [ $# -ge 2 ] || { echo "--engine needs a value" >&2; usage; }
            ENGINE_ARG="$2"; shift ;;
        --engine=*) ENGINE_ARG="${1#--engine=}" ;;
        *)
            if [ -z "$CSP" ]; then
                CSP="$1"
            elif [ -z "$RESOURCE" ]; then
                RESOURCE="$1"
            else
                echo "unexpected argument: $1" >&2; usage
            fi
            ;;
    esac
    shift
done
[ -z "$CSP" ] || [ -z "$RESOURCE" ] && usage

case "$CSP" in
    aws|ncp|alibaba|azure|gcp) ;;
    *) echo "invalid csp: $CSP (supported: aws, ncp, alibaba, azure, gcp)" >&2; usage ;;
esac

case "$RESOURCE" in
    bucket|vm|database) ;;
    *) echo "invalid resource for ${CSP}: $RESOURCE" >&2; usage ;;
esac

if [ -n "$ENGINE_ARG" ] && [ "$RESOURCE" != "database" ]; then
    echo "--engine only applies to database" >&2; usage
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
MODULE="tofu/${CSP}/${RESOURCE}"

if [ ! -d "$ROOT_DIR/$MODULE" ]; then
    echo -e "${RED}module not found: $MODULE${NC}" >&2; exit 1
fi
if ! docker ps --format '{{.Names}}' | grep -q "^${RUNNER}$"; then
    echo -e "${RED}The ${RUNNER} container is not running. Run ./scripts/up.sh first.${NC}" >&2; exit 1
fi

# shellcheck source=./lib/workspace.sh
. "$SCRIPT_DIR/lib/workspace.sh"
ws_load "$CSP"
# shellcheck source=./lib/db-engines.sh
. "$SCRIPT_DIR/lib/db-engines.sh"

ENGINE_REQ=""
if [ -n "$ENGINE_ARG" ]; then
    ENGINE_REQ="$(db_parse_engines "$ENGINE_ARG")" || usage
fi

# has_managed_state <module> — true when the module still tracks a real resource.
#   Data sources are filtered out: a module can hold nothing but its vault lookup, and
#   destroying that is a no-op that still costs a full plan. Outputs alone are not a
#   reliable signal here, since a half-destroyed module keeps resources without them.
has_managed_state() {
    local mod="$1" out
    out="$(ws_exec bash -c '
        cd "/work/'"$mod"'" 2>/dev/null || exit 0
        tofu state list 2>/dev/null || true
    ' | grep -v '^data\.' || true)"
    [ -n "$(printf %s "$out" | tr -d '[:space:]')" ]
}

# managed_state <module> — the module's managed resource addresses, one per line.
managed_state() {
    local mod="$1"
    ws_exec bash -c '
        cd "/work/'"$mod"'" 2>/dev/null || exit 0
        tofu state list 2>/dev/null || true
    ' | grep -v '^data\.' || true
}

# login_keys_only <module> — true when the only CSP resource left is a login key, i.e.
#   the destroy got everything else and stopped on the key alone.
#   random_/tls_/local_ entries are ignored. They exist only in state, are destroyed
#   without any API call, and are still listed here purely because the login key that
#   depends on them could not go first - they are never why a destroy is stuck. The
#   random_id that makes the key name unique is exactly such an entry.
LOCAL_ONLY_PREFIXES='^(random_|tls_|local_)'
login_keys_only() {
    local mod="$1" left
    left="$(managed_state "$mod" | grep -vE "$LOCAL_ONLY_PREFIXES" || true)"
    [ -n "$left" ] && ! printf '%s\n' "$left" | grep -qv '^ncloud_login_key\.'
}

# has_csp_state <module> — true when the module still holds a resource that exists at
#   the CSP. Used to decide whether anything still needs tofu/<csp>/network: a leftover
#   random_id or generated key file lives only in state, does not sit in the VPC, and
#   must not keep the network alive on its own.
has_csp_state() {
    [ -n "$(managed_state "$1" | grep -vE "$LOCAL_ONLY_PREFIXES" || true)" ]
}

# login_key_addrs <module> — the ncloud_login_key addresses in state.
login_key_addrs() {
    managed_state "$1" | grep '^ncloud_login_key\.' || true
}

# login_key_name <module> <address> — the key_name NCP knows this resource by.
login_key_name() {
    local mod="$1" addr="$2"
    ws_exec bash -c "
        cd /work/${mod}
        tofu state show -no-color '${addr}' 2>/dev/null || true
    " | sed -n 's/^ *key_name *= *"\(.*\)"$/\1/p' | head -1
}

# drop_login_keys <module> — forget the login keys, reporting each name so the leftover
#   can be found in the console.
drop_login_keys() {
    local mod="$1" addr key
    while read -r addr; do
        [ -n "$addr" ] || continue
        key="$(login_key_name "$mod" "$addr")"
        echo "  tofu state rm ${addr}${key:+   (${key})}"
        ws_exec bash -c '
            cd "/work/'"$mod"'"
            tofu state rm "'"$addr"'"
        ' >/dev/null
    done <<< "$(login_key_addrs "$mod")"
}

# empty_bucket — delete every object in the NCP or Alibaba bucket, so the destroy
#   can run.
#   ncloud_objectstorage_bucket has no force_destroy (tofu/aws/bucket sets one on
#   aws_s3_bucket), and the S3 API answers DeleteBucket with 409 BucketNotEmpty
#   while a single object is left:
#     Error: DELETING ERROR
#     operation error S3: DeleteBucket, https response error StatusCode: 409,
#     api error BucketNotEmpty: The bucket you tried to delete is not empty.
#   alicloud_oss_bucket does set force_destroy, but the provider deletes one page
#   of up to 1000 objects per attempt and stops retrying after 5 minutes, so a
#   large bucket still fails:
#     oss: service returned error: StatusCode=409, ErrorCode=BucketNotEmpty,
#     ErrorMessage="The bucket has objects. Please delete them first."
#   gendata is what speaks S3 here - nothing in the runner image does - so the
#   emptying goes through it, and it needs go on the host like gen-data.sh does.
#   Not being able to empty the bucket is reported and then left to the destroy:
#   an already empty bucket is deleted regardless, and if it was not empty the
#   error above says so precisely.
empty_bucket() {
    echo -e "${CYAN}=== emptying the bucket first ===${NC}"
    if [ "$CSP" = "alibaba" ]; then
        echo "  alicloud_oss_bucket's force_destroy deletes only up to 1000 objects per"
        echo "  attempt within 5 minutes, so a large bucket is emptied here first."
    else
        echo "  ncloud_objectstorage_bucket has no force_destroy, so NCP refuses to"
        echo "  delete a bucket that still holds objects."
    fi
    if ! command -v go >/dev/null 2>&1; then
        echo -e "${YELLOW}  go is not installed, so gendata cannot run - skipping this step.${NC}" >&2
        manual_empty_hint
        return 0
    fi
    if ! "$SCRIPT_DIR/gen-data.sh" --provider "$CSP" --target bucket --cleanup; then
        echo -e "${YELLOW}  Could not empty the bucket; destroying anyway.${NC}" >&2
        manual_empty_hint
    fi
    echo
}

# manual_empty_hint — what to do when the bucket could not be emptied from here.
manual_empty_hint() {
    echo -e "${YELLOW}  If the destroy below fails with BucketNotEmpty, empty the bucket by hand${NC}" >&2
    if [ "$CSP" = "alibaba" ]; then
        echo -e "${YELLOW}  (Alibaba console > OSS > the bucket > delete every object,${NC}" >&2
    else
        echo -e "${YELLOW}  (NCP console > Object Storage > the bucket > delete every object,${NC}" >&2
    fi
    echo -e "${YELLOW}  incomplete multipart uploads included) and re-run this command.${NC}" >&2
}

# DESTROY_TARGETS — -target flags destroy_module passes to tofu destroy. Empty
#   destroys the whole module; teardown --engine narrows it to those engines.
DESTROY_TARGETS=""

# destroy_module <module> — init + destroy inside the runner
destroy_module() {
    local mod="$1"
    ws_exec bash -c '
        set -euo pipefail
        set -a; . /work/.env; set +a
        export VAULT_ADDR=http://openbao:8200
        mkdir -p /work/.tofu-plugin-cache /work/ssh_keys
        cd "/work/'"$mod"'"
        '"$WS_INIT"'
        . /work/scripts/lib/csp-env.sh
        tofu destroy -auto-approve '"$DESTROY_TARGETS"'
    '
}

# refresh_outputs <module> — bring the module's outputs back in line with its state.
#   A targeted destroy (teardown --engine) leaves outputs it did not re-evaluate,
#   so the removed engine's *_host / *_port could keep pointing at a database that is
#   gone - conn-info.sh would list it and gen-data.sh would try to load into it. A
#   refresh-only apply re-reads what exists and recomputes every output, and it
#   creates and changes nothing, so a .env edited since cannot touch the engines
#   that stay - the same guarantee the targeted destroy was chosen for.
#   The engines left are handed over as TF_VAR_<csp>_db_engines: without it the
#   default (every engine) applies, and the outputs that index a removed engine's
#   [0] fail on its empty resource list.
refresh_outputs() {
    local mod="$1" exports="$2"
    ws_exec bash -c '
        set -euo pipefail
        set -a; . /work/.env; set +a
        '"$exports"'
        export VAULT_ADDR=http://openbao:8200
        cd "/work/'"$mod"'"
        . /work/scripts/lib/csp-env.sh
        tofu apply -refresh-only -auto-approve
    '
}

# destroy_with_retry <module> [report_error] — destroy, retrying once after a pause.
#   NCP answers some delete calls with 500 / returnCode 1300 ("Temporarily out of
#   service") while the server the resource belongs to is still being released; the
#   very same call succeeds a moment later. Output is streamed as it happens and also
#   captured, so the failure can be repeated at the end where it is easy to see.
#
#   A login key is the exception and is not retried at all. Once it is the only thing
#   left, the same 1300 keeps coming back - observed unchanged over 12 minutes, and
#   calling deleteLoginKeys directly answers the same - so a retry only spends a
#   minute to fail identically. The caller drops the key from state instead.
# Retries AFTER the first attempt, so 1 means the destroy runs at most twice.
DESTROY_RETRIES=1
DESTROY_RETRY_WAIT=60

destroy_with_retry() {
    local mod="$1" report="${2:-yes}" retry=0 log rc
    log="$(mktemp)"
    while true; do
        rc=0
        destroy_module "$mod" 2>&1 | tee "$log" || rc=$?
        if [ "$rc" -eq 0 ]; then
            rm -f "$log"
            return 0
        fi
        # Nothing but the login key left: waiting will not change the answer, so
        # hand back to the stale-key recovery without burning the retry.
        if [ "$CSP" = "ncp" ] && login_keys_only "$mod"; then
            rm -f "$log"
            return "$rc"
        fi
        if [ "$retry" -ge "$DESTROY_RETRIES" ]; then
            if [ "$report" = "yes" ]; then
                echo >&2
                echo -e "${RED}=== destroy failed, ${retry} retry/retries used: ${mod} ===${NC}" >&2
                grep -E 'Error|^│|^╷|^╵' "$log" >&2 || tail -n 20 "$log" >&2
            fi
            rm -f "$log"
            return "$rc"
        fi
        retry=$((retry + 1))
        echo
        echo -e "${YELLOW}destroy failed — retry ${retry}/${DESTROY_RETRIES} in ${DESTROY_RETRY_WAIT}s${NC}" >&2
        sleep "$DESTROY_RETRY_WAIT"
    done
}

# --engine: destroy only the engines named, unless nothing else would be left.
PARTIAL=0
WHAT="${CSP}/${RESOURCE}"
if [ -n "$ENGINE_REQ" ]; then
    CURRENT="$(db_state_engines "$MODULE")"
    REMOVE="$(db_intersect "$ENGINE_REQ" "$CURRENT")"
    if [ -z "$REMOVE" ]; then
        echo -e "${YELLOW}${CSP}/database (prefix ${WS_PREFIX}) runs no $(db_cli_names "$ENGINE_REQ") - nothing to destroy.${NC}"
        if [ -n "$CURRENT" ]; then
            echo "  running: $(db_cli_names "$CURRENT")"
        fi
        exit 0
    fi
    KEEP="$(db_minus "$CURRENT" "$REMOVE")"
    if [ -n "$KEEP" ]; then
        PARTIAL=1
        WHAT="${CSP}/database $(db_cli_names "$REMOVE")"
        DESTROY_TARGETS="$(db_engine_targets "$REMOVE")"
    fi
fi

echo -e "${CYAN}=== teardown(destroy): ${WHAT} (prefix ${WS_PREFIX}) ===${NC}"
if [ -n "$ENGINE_REQ" ]; then
    if [ "$PARTIAL" -eq 1 ]; then
        echo "  keeping : $(db_cli_names "$KEEP")"
    else
        echo "  $(db_cli_names "$REMOVE") is all that is left, so the whole database module goes."
    fi
fi

# Skip a module that tracks nothing but data sources. Destroying it is a no-op that
# still runs a full plan - and on NCP that plan reads the by-name lookups.
if has_managed_state "$MODULE"; then
    if { [ "$CSP" = "ncp" ] || [ "$CSP" = "alibaba" ]; } && [ "$RESOURCE" = "bucket" ]; then
        empty_bucket
    fi

    RC=0
    destroy_with_retry "$MODULE" || RC=$?

    # A destroy that got everything except the login key is the known NCP case: the key
    # is already gone from the console, but DeleteLoginKey answers 500 / returnCode 1300
    # instead of "not found", so tofu never gets to mark it destroyed. There is nothing
    # to wait for - the answer has been seen unchanged over 12 minutes, and destroy_with_retry
    # skips its retry for this very reason - so the key is dropped from state right away,
    # which empties the module and lets the network cleanup below run.
    if [ "$RC" -ne 0 ] && [ "$CSP" = "ncp" ] && login_keys_only "$MODULE"; then
        echo
        echo -e "${CYAN}=== stale login key recovery: ${MODULE} ===${NC}"
        echo "  Everything else is destroyed. What is left:"
        managed_state "$MODULE" | sed 's/^/    /'
        echo

        echo -e "${YELLOW}[1/2] dropping the key from state${NC}"
        drop_login_keys "$MODULE"
        echo -e "${GREEN}      state updated.${NC}"
        echo -e "${YELLOW}      The key above may still exist at NCP. Login key names carry a${NC}"
        echo -e "${YELLOW}      random suffix, so it blocks nothing, but it stays in the account:${NC}"
        echo -e "${YELLOW}      delete it under Server > Login Key when convenient.${NC}"
        echo

        # Nothing is left to destroy; this run only clears the module's outputs so the
        # next prepare.sh does not read them as a prepared resource.
        echo -e "${YELLOW}[2/2] re-running destroy to clear the module's outputs${NC}"
        RC=0
        destroy_with_retry "$MODULE" || RC=$?
        if [ "$RC" -eq 0 ]; then
            echo -e "${GREEN}      module is empty.${NC}"
        fi
        echo
    fi

    [ "$RC" -eq 0 ] || exit "$RC"
    echo -e "${GREEN}=== deleted: ${WHAT} (prefix ${WS_PREFIX}) ===${NC}"

    # The engines are gone either way; a refresh that fails only leaves stale
    # outputs behind, so it warns instead of failing the run.
    if [ "$PARTIAL" -eq 1 ]; then
        echo
        echo -e "${CYAN}=== refreshing outputs (refresh-only, nothing is changed) ===${NC}"
        # The hint below quotes it again inside bash -c '...', so each ' becomes '\''.
        KEEP_EXPORTS="$(db_engines_export "$KEEP")"
        if refresh_outputs "$MODULE" "$KEEP_EXPORTS"; then
            echo -e "${GREEN}outputs updated: $(db_cli_names "$REMOVE") no longer listed.${NC}"
        else
            echo -e "${YELLOW}Warning: the outputs could not be refreshed and may still list $(db_cli_names "$REMOVE").${NC}" >&2
            echo "  Refresh them by hand (changes nothing):" >&2
            echo "    docker exec -e TF_WORKSPACE=${WS_PREFIX} ${RUNNER} bash -c 'set -a; . /work/.env; set +a; ${KEEP_EXPORTS//\'/\'\\\'\'}; export VAULT_ADDR=http://openbao:8200; cd /work/${MODULE} && . /work/scripts/lib/csp-env.sh && tofu apply -refresh-only -auto-approve'" >&2
        fi
    fi
else
    echo -e "${YELLOW}${CSP}/${RESOURCE} (prefix ${WS_PREFIX}) holds no resources - nothing to destroy.${NC}"
fi
# A partial destroy leaves engines in the workspace; tofu would refuse to delete
# it anyway, but there is no point asking.
if [ "$PARTIAL" -eq 0 ]; then
    ws_drop "$MODULE"
fi

# tofu/<csp>/network (ncp, alibaba) is only referenced by that CSP's vm and
# database. Once neither of them holds state in this prefix, nothing needs its VPC
# any more, so clean it up as well. Other prefixes have networks of their own and
# are not looked at.
if { [ "$CSP" = "ncp" ] || [ "$CSP" = "alibaba" ]; } && { [ "$RESOURCE" = "vm" ] || [ "$RESOURCE" = "database" ]; }; then
    if has_managed_state "tofu/${CSP}/network"; then
        if has_csp_state "tofu/${CSP}/vm" || has_csp_state "tofu/${CSP}/database"; then
            echo -e "${YELLOW}Keeping ${CSP}/network: another module still uses it.${NC}"
            # Guarded with if, not `cmd && echo`: under set -e a false AND-list is the
            # statement's exit status and would end the script here.
            if has_csp_state "tofu/${CSP}/vm"; then
                echo "  - ${CSP}/vm is still prepared"
            fi
            if has_csp_state "tofu/${CSP}/database"; then
                echo "  - ${CSP}/database is still prepared"
            fi
        else
            echo
            echo -e "${CYAN}=== nothing uses ${CSP}/network any more — destroying it ===${NC}"
            # Not fatal: the requested resource is already gone, and the CSP sometimes
            # needs a moment before it lets the subnet or VPC go. The error is not
            # reported twice - the warning below says what to do about it.
            if destroy_with_retry "tofu/${CSP}/network" no; then
                ws_drop "tofu/${CSP}/network"
                echo -e "${GREEN}=== deleted: ${CSP}/network (prefix ${WS_PREFIX}) ===${NC}"
            else
                echo -e "${YELLOW}Warning: ${CSP}/network could not be destroyed yet.${NC}" >&2
                echo "  The CSP may still be releasing the servers. Re-run this command in a few minutes:" >&2
                echo "    ./scripts/teardown.sh ${CSP} ${RESOURCE}" >&2
            fi
        fi
    fi
fi
