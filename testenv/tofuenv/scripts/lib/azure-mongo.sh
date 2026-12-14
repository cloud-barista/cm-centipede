#!/usr/bin/env bash
# ==============================================================================
# azure-mongo.sh — the host and port behind Azure MongoDB vCore's SRV name
# ------------------------------------------------------------------------------
#   Sourced by prepare.sh and conn-info.sh, which print the result under the
#   azure/database outputs.
#
#   Azure Cosmos DB for MongoDB vCore hands out a mongodb+srv:// string only.
#   Its host (the mongodb_host output) is a name with an SRV record and no
#   address: a mongodb+srv:// client looks up _mongodb._tcp.<name> and is sent
#   to the cluster's real host and port. A client that takes mongodb://host:port
#   - cm-centipede (data-mig) does - cannot use that name: it fails with
#   "no such host". So the SRV record is resolved here, with dig in the runner,
#   and the host and port it points to are printed next to the outputs.
#
#   The caller sets RUNNER and WS_PREFIX (ws_load) first.
# ==============================================================================

# show_azure_mongo_direct <module> — print the host and port the module's
#   mongodb_host resolves to. Prints nothing when the module has no MongoDB.
#   A failed lookup only warns: the outputs above it are still valid.
show_azure_mongo_direct() {
    local mod="$1" srv raw line rc=0
    srv="$(ws_exec bash -c '
        cd "/work/'"$mod"'" 2>/dev/null || exit 0
        tofu output -raw mongodb_host 2>/dev/null || true
    ')"
    [ -n "$srv" ] || return 0

    # Exit 3: the runner was built before dnsutils was added to its image.
    raw="$(docker exec "$RUNNER" bash -c '
        command -v dig >/dev/null 2>&1 || exit 3
        dig +short SRV "_mongodb._tcp.$1"
    ' _ "$srv" 2>/dev/null)" || rc=$?

    echo -e "  ${YELLOW}--- mongodb_host is a mongodb+srv:// name: an SRV record, no address ---${NC}"
    if [ "$rc" -eq 3 ]; then
        echo -e "  ${YELLOW}The runner has no dig to resolve it. Rebuild it:${NC}"
        echo "    docker compose build tofu-runner && ./scripts/up.sh"
        return 0
    fi

    # "priority weight port target." - the lowest priority first, then the
    # highest weight.
    line="$(printf '%s\n' "$raw" | awk 'NF == 4' | sort -n -k1,1 -k2,2r | head -1)"
    if [ -z "$line" ]; then
        echo -e "  ${YELLOW}Its SRV record (_mongodb._tcp.${srv}) did not resolve. A new cluster${NC}"
        echo -e "  ${YELLOW}can take a few minutes to publish it: run ./scripts/conn-info.sh azure database later.${NC}"
        return 0
    fi

    # shellcheck disable=SC2086 # split the four fields
    set -- $line
    echo "  For a mongodb://host:port client (cm-centipede), connect to:"
    echo "  mongodb_direct_host = \"${4%.}\""
    echo "  mongodb_direct_port = $3"
    echo "  mongodb_tls_mode    = \"require\"   (the cluster accepts TLS connections only)"
}
