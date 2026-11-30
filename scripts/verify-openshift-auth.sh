#!/usr/bin/env bash
#
# Verifies Phase 10: OpenShift-native authentication and tool authorization.
#
# Proves four things, in this order, because each one rules out a different
# failure that the next test would otherwise hide:
#
#   1. No token          -> 401        (the authn policy on "mcp" is attached)
#   2. User token        -> tools/call works       (TokenReview accepts an opaque
#                                                   OAuth token, RBAC allows)
#   3. ServiceAccount    -> allowed tool works,
#                           denied tool returns 403 (the SAR is really deciding)
#   4. oc auth can-i     -> same verdicts outside the gateway
#
# Step 3 is the one that matters. A gateway with a broken authz policy passes
# initialize and tools/list happily, and only a real tools/call shows it.
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "\n${BLUE}==> $*${NC}"; }

RUN_RATE_LIMIT=false
if [[ "${1:-}" == "--rate-limit" ]]; then
    RUN_RATE_LIMIT=true
fi

for cmd in oc curl jq; do
    command -v "$cmd" &>/dev/null || { log_error "$cmd is required but not found"; exit 1; }
done

if ! oc whoami &>/dev/null; then
    log_error "Not logged into an OpenShift cluster. Run 'oc login' first."
    exit 1
fi

MCP_NS="${MCP_NS:-mcp-gateway}"
AGENT_NS="${AGENT_NS:-mcp-test}"
AGENT_SA="${AGENT_SA:-mcp-agent}"
# Derive the audience the same way phase_10 does. A hardcoded default mints a
# token the policy rejects on a cluster with a cloud STS issuer (ROSA/HCP).
if [[ -z "${AUDIENCE:-}" ]]; then
    AUDIENCE=$(oc get authentication.config/cluster -o jsonpath='{.spec.serviceAccountIssuer}' 2>/dev/null)
    AUDIENCE="${AUDIENCE:-https://kubernetes.default.svc}"
fi

CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
MCP_HOSTNAME="mcp.${CLUSTER_DOMAIN}"
MCP_URL="https://${MCP_HOSTNAME}/mcp"

HEADER_FILE=$(mktemp /tmp/mcp_headers.XXXXXX)
cleanup() { rm -f "$HEADER_FILE"; }
trap cleanup EXIT

FAILURES=0
fail() { log_error "$*"; FAILURES=$((FAILURES + 1)); }

# These requests carry a cluster bearer token. By default we skip certificate
# verification, because workshop clusters serve an ingress cert from a CA the
# client does not trust - this is also what scripts/verify.sh does. Set
# MCP_CACERT to a bundle to verify instead, which you should do on any cluster
# whose network you do not control.
if [[ -n "${MCP_CACERT:-}" ]]; then
    CURL_TLS=(--cacert "$MCP_CACERT")
    log_info "TLS:            verifying against $MCP_CACERT"
else
    CURL_TLS=(-k)
    log_warn "TLS verification is OFF and these requests send your cluster token."
    log_warn "Set MCP_CACERT=/path/to/ca.crt to verify the gateway certificate."
fi

log_info "Gateway URL:    $MCP_URL"
log_info "User:           $(oc whoami)"
log_info "Agent identity: system:serviceaccount:${AGENT_NS}:${AGENT_SA}"

# Open an MCP session with the given bearer token and echo the session id.
open_session() {
    local token="$1" response
    response=$(curl -s "${CURL_TLS[@]}" -D "$HEADER_FILE" -X POST "$MCP_URL" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -H "Authorization: Bearer ${token}" \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify-openshift-auth","version":"1.0.0"}}}')
    if ! echo "$response" | jq -e '.result.serverInfo' >/dev/null 2>&1; then
        echo "INIT_FAILED:${response}"
        return 0
    fi
    # || true: this pipeline is the function's last command, and without it a
    # response with no session header returns non-zero and set -e kills the
    # whole script inside the command substitution, with no message.
    grep -i "mcp-session-id:" "$HEADER_FILE" | cut -d' ' -f2 | tr -d '\r' || true
}

# Echo the HTTP status code of a tools/call.
call_tool_code() {
    local token="$1" session="$2" name="$3" args="$4"
    curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -H "mcp-session-id: ${session}" \
        -H "Authorization: Bearer ${token}" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"${name}\",\"arguments\":${args}}}"
}

# ---------------------------------------------------------------- policies
log_step "Step 0: Phase 10 policies are attached"

oc get authpolicy -n "$MCP_NS" \
    -o custom-columns='NAME:.metadata.name,ENFORCED:.status.conditions[?(@.type=="Enforced")].status'

for policy in mcp-auth-policy-openshift mcp-authz-policy-openshift; do
    enforced=$(oc get authpolicy "$policy" -n "$MCP_NS" \
        -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo "")
    if [[ "$enforced" == "True" ]]; then
        log_ok "$policy is Enforced"
    else
        fail "$policy is not Enforced (got '${enforced:-missing}')"
    fi
done

if oc get authpolicy mcp-auth-policy -n "$MCP_NS" &>/dev/null; then
    log_warn "The Phase 7 policy mcp-auth-policy is still present. Two policies on one"
    log_warn "listener means one of them is silently not enforced. Delete it."
fi

# ---------------------------------------------------------------- 401
log_step "Step 1: No token returns 401"

UNAUTH_CODE=$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')

if [[ "$UNAUTH_CODE" == "401" ]]; then
    log_ok "Unauthenticated request returns 401"
else
    fail "Unauthenticated request returned $UNAUTH_CODE (expected 401)"
fi

# Regression test. The /.well-known exclusion used to be written against
# request.path, which includes the query string, so this URL matched the
# exclusion, skipped the whole AuthPolicy and returned a usable session to an
# unauthenticated caller. Both policies now use request.url_path.
BYPASS_CODE=$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' -X POST "${MCP_URL}?probe=/.well-known" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"bypass-probe","version":"1.0.0"}}}')

if [[ "$BYPASS_CODE" == "401" ]]; then
    log_ok "Query-string bypass is closed (/mcp?probe=/.well-known returns 401)"
else
    fail "Query-string bypass is OPEN: /mcp?probe=/.well-known returned $BYPASS_CODE (expected 401)"
    log_error "The /.well-known predicate must use request.url_path, not request.path."
fi

DISCOVERY_CODE=$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' "https://${MCP_HOSTNAME}/.well-known/oauth-protected-resource")
if [[ "$DISCOVERY_CODE" == "200" ]]; then
    log_ok "Real discovery is still public (200)"
else
    fail "Discovery returned $DISCOVERY_CODE (expected 200); clients cannot find the auth server"
fi

# ---------------------------------------------------------------- user token
log_step "Step 2: OpenShift user token (oc whoami -t)"

USER_TOKEN=$(oc whoami -t)
case "$USER_TOKEN" in
    sha256~*) log_info "Token is an opaque OAuth token - only TokenReview can validate this" ;;
    *)        log_info "Token does not look like an OpenShift OAuth token; external OIDC?" ;;
esac

USER_SESSION=$(open_session "$USER_TOKEN")
if [[ "$USER_SESSION" == INIT_FAILED:* ]]; then
    fail "Could not initialize a session with the user token: ${USER_SESSION#INIT_FAILED:}"
    log_error "If Authorino cannot create TokenReviews every token fails. Check:"
    log_error "  oc logs -n $MCP_NS deployment/authorino --tail=50 | grep -i tokenreview"
    exit 1
fi
log_ok "Session initialized: $USER_SESSION"

TOOLS=$(curl -s "${CURL_TLS[@]}" -X POST "$MCP_URL" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -H "mcp-session-id: ${USER_SESSION}" \
    -H "Authorization: Bearer ${USER_TOKEN}" \
    -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
TOOL_COUNT=$(echo "$TOOLS" | jq -e '.result.tools | arrays | length' 2>/dev/null || echo "")
if [[ -n "$TOOL_COUNT" && "$TOOL_COUNT" -gt 0 ]]; then
    log_ok "tools/list returned $TOOL_COUNT tools"
else
    fail "tools/list did not return a non-empty result.tools array"
    log_error "Response: $(echo "$TOOLS" | head -c 300)"
fi

log_step "Step 3: User calls risk_calculate_dti (bound to mcp-tools-full)"
CODE=$(call_tool_code "$USER_TOKEN" "$USER_SESSION" "risk_calculate_dti" '{"monthly_income":8000,"monthly_debts":2400}')
if [[ "$CODE" == "200" ]]; then
    log_ok "Allowed tool returned 200"
else
    fail "Allowed tool returned $CODE (expected 200)"
    if [[ "$CODE" == "500" ]]; then
        log_error "A 500 here usually means the authz policy is missing the"
        log_error "x-mcp-method == 'tools/call' predicate, so it denied session setup."
    fi
fi

# ---------------------------------------------------------------- SA token
log_step "Step 4: ServiceAccount token (restricted to test-server1/greet)"

if ! SA_TOKEN=$(oc create token "$AGENT_SA" -n "$AGENT_NS" --audience="$AUDIENCE" 2>/dev/null); then
    fail "Could not mint a token for ${AGENT_NS}/${AGENT_SA}. Was Phase 10 Step 7 applied?"
    SA_TOKEN=""
fi

if [[ -n "$SA_TOKEN" ]]; then
    SA_SESSION=$(open_session "$SA_TOKEN")
    if [[ "$SA_SESSION" == INIT_FAILED:* ]]; then
        fail "ServiceAccount token rejected at initialize: ${SA_SESSION#INIT_FAILED:}"
        log_error "A projected SA token carries the audience you asked for. If this fails but"
        log_error "the user token worked, the policy audience does not match $AUDIENCE."
    else
        log_ok "Session initialized: $SA_SESSION"

        CODE=$(call_tool_code "$SA_TOKEN" "$SA_SESSION" "test1_greet" '{}')
        if [[ "$CODE" == "200" ]]; then
            log_ok "Allowed tool test1_greet returned 200"
        else
            fail "test1_greet returned $CODE (expected 200)"
            log_error "Check that the ClusterRole uses the UNPREFIXED tool name 'greet'."
        fi

        CODE=$(call_tool_code "$SA_TOKEN" "$SA_SESSION" "risk_calculate_dti" '{"monthly_income":8000,"monthly_debts":2400}')
        if [[ "$CODE" == "403" ]]; then
            log_ok "Denied tool risk_calculate_dti returned 403"
        else
            fail "Denied tool returned $CODE (expected 403)"
            log_error "A 200 here means the SubjectAccessReview is not deciding anything."
        fi
    fi
fi

# ---------------------------------------------------------------- RBAC cross-check
log_step "Step 5: Same verdicts from RBAC directly, outside the gateway"

# Ask the API server the same question the gateway's AuthPolicy asks.
#
# This cannot use `oc auth can-i`. That command's two-argument form is
# "VERB TYPE/NAME", so the slash in mcp-test/risk-server is consumed as the
# resource-name separator, and for a resource the RESTMapper cannot resolve it
# silently drops the API group. A raw SubjectAccessReview is the only way to
# send these exact attributes.
check_sar() {
    local subject="$1" server="$2" tool="$3" want="$4" allowed
    allowed=$(oc create -o jsonpath='{.status.allowed}' -f - <<EOF 2>/dev/null || echo error
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: ${subject}
  resourceAttributes:
    group: mcp.kuadrant.io
    resource: ${server}
    name: ${tool}
    verb: use
EOF
)
    case "$allowed" in
        true)  allowed=yes ;;
        false) allowed=no ;;
    esac

    if [[ "$allowed" == "$want" ]]; then
        log_ok "SAR use ${server}/${tool} as ${subject} -> $allowed"
    elif [[ "$allowed" == "error" ]]; then
        fail "Could not create a SubjectAccessReview for ${server}/${tool}, so RBAC was not verified"
        log_error "These checks need 'create' on subjectaccessreviews, so run this script as a"
        log_error "user who has it. SelfSubjectAccessReview is not a substitute: it only answers"
        log_error "for the caller's own identity and cannot check the ServiceAccount cases below."
    else
        fail "SAR use ${server}/${tool} as ${subject} -> $allowed (expected $want)"
    fi
}

log_info "These reviews pass only a user, which matches the bindings this phase ships:"
log_info "one User and one ServiceAccount. If you rebind a tool to a Group instead, these"
log_info "three checks will FAIL even though the gateway correctly allows the call, because"
log_info "the policy also passes authorizationGroups while this review does not. In that"
log_info "case add 'groups: [<group>]' to the review bodies below before trusting the result."

check_sar "$(oc whoami)" "mcp-test/risk-server" "calculate_dti" "yes"
check_sar "system:serviceaccount:${AGENT_NS}:${AGENT_SA}" "mcp-test/test-server1" "greet" "yes"
check_sar "system:serviceaccount:${AGENT_NS}:${AGENT_SA}" "mcp-test/risk-server" "calculate_dti" "no"

# ---------------------------------------------------------------- rate limit
if [[ "$RUN_RATE_LIMIT" == "true" ]]; then
    log_step "Step 6: Per-user rate limit (35 calls, limit is 30/min)"

    GOT_429=false
    for i in $(seq 1 35); do
        CODE=$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json, text/event-stream" \
            -H "mcp-session-id: ${USER_SESSION}" \
            -H "Authorization: Bearer ${USER_TOKEN}" \
            -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
        if [[ "$CODE" == "429" ]]; then
            log_ok "Rate limited after $i requests"
            GOT_429=true
            break
        fi
    done
    [[ "$GOT_429" == "true" ]] || fail "No 429 after 35 requests - is the RateLimitPolicy Enforced?"

    if [[ -n "${SA_TOKEN:-}" && "${SA_SESSION:-}" != INIT_FAILED:* && -n "${SA_SESSION:-}" ]]; then
        CODE=$(curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json, text/event-stream" \
            -H "mcp-session-id: ${SA_SESSION}" \
            -H "Authorization: Bearer ${SA_TOKEN}" \
            -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
        case "$CODE" in
            200) log_ok "The second identity still has its own budget (200), so the counter is per-user" ;;
            429) fail "The second identity is also rate limited - the counter is one shared bucket" ;;
            *)   fail "Isolation check inconclusive: the second identity returned $CODE, expected 200" ;;
        esac
    fi
else
    log_info "Skipping the rate limit test. Re-run with --rate-limit to include it."
fi

echo ""
if [[ "$FAILURES" -eq 0 ]]; then
    log_ok "All checks passed."
else
    log_error "$FAILURES check(s) failed."
    exit 1
fi
