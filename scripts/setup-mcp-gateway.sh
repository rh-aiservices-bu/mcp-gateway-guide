#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "  ${CYAN}-->  $*${NC}"; }
log_phase() { echo -e "\n${GREEN}========================================${NC}"; echo -e "${GREEN}  Phase $1: $2${NC}"; echo -e "${GREEN}========================================${NC}"; }

WITH_AUTH=false
WITH_OPENSHIFT_AUTH=false
FROM_PHASE=0
DRY_RUN=false
MCP_NS="mcp-gateway"

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --with-auth       Include phases 6-9 (RHBK realm, auth, authz, virtual servers)"
    echo "  --with-openshift-auth"
    echo "                    Include phase 10 instead: OpenShift token auth and tool RBAC,"
    echo "                    no Keycloak. Cannot be combined with --with-auth, because both"
    echo "                    tracks attach an AuthPolicy to the same Gateway listeners."
    echo "  --from-phase N    Start from phase N (skip completed phases)"
    echo "  --namespace NS    MCP gateway namespace (default: mcp-gateway)"
    echo "  --dry-run         Print commands without executing"
    echo "  -h, --help        Show this help"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-auth)    WITH_AUTH=true; shift ;;
        --with-openshift-auth) WITH_OPENSHIFT_AUTH=true; shift ;;
        --from-phase)   FROM_PHASE="$2"; shift 2 ;;
        --namespace)    MCP_NS="$2"; shift 2 ;;
        --dry-run)      DRY_RUN=true; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)              log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
done

if [[ "$WITH_AUTH" == "true" && "$WITH_OPENSHIFT_AUTH" == "true" ]]; then
    log_error "--with-auth and --with-openshift-auth are mutually exclusive."
    log_error "Gateway API allows one AuthPolicy per listener, so the RHBK and the"
    log_error "OpenShift-native policies cannot both be attached. Pick one track."
    exit 1
fi

run() {
    if [[ "$DRY_RUN" == "true" ]]; then
        echo "  [DRY-RUN] $*"
    else
        eval "$@"
    fi
}

check_prerequisites() {
    log_info "Checking prerequisites..."

    for cmd in oc envsubst curl jq; do
        if ! command -v "$cmd" &>/dev/null; then
            log_error "$cmd is required but not found"
            exit 1
        fi
    done
    log_ok "All required tools found"

    if ! oc whoami &>/dev/null; then
        log_error "Not logged into an OpenShift cluster. Run 'oc login' first."
        exit 1
    fi
    log_ok "Logged into cluster as $(oc whoami)"

    export CLUSTER_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
    export MCP_HOSTNAME="mcp.${CLUSTER_DOMAIN}"

    # Consumed by envsubst on the Phase 2 templates. Without these the Gateway
    # renders with an empty namespace and gatewayClassName. Override both before
    # running this script when the cluster already has a Gateway API provider
    # (Track B), e.g. GATEWAY_CLASS=openshift-default.
    export GATEWAY_CLASS="${GATEWAY_CLASS:-istio}"
    export GATEWAY_NAMESPACE="${GATEWAY_NAMESPACE:-mcp-gateway}"

    log_ok "Cluster domain: $CLUSTER_DOMAIN"
    log_ok "MCP hostname:   $MCP_HOSTNAME"
    log_ok "GatewayClass:   $GATEWAY_CLASS"
    log_ok "Gateway ns:     $GATEWAY_NAMESPACE"
}

# Phase 1: Prerequisites
phase_1() {
    log_phase 1 "Prerequisites - Install Service Mesh and MCP Gateway Operator"

    log_step "Installing OpenShift Service Mesh 3 operator"
    run "oc apply -k ${REPO_ROOT}/manifests/01-prerequisites/service-mesh/"

    log_step "Waiting for OSSM3 operator CSV to succeed..."
    for i in {1..30}; do
        CSV_PHASE=$(oc get csv -n openshift-operators -l operators.coreos.com/servicemeshoperator3.openshift-operators="" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Pending")
        if [[ "$CSV_PHASE" == "Succeeded" ]]; then
            log_ok "OSSM3 operator ready"
            break
        fi
        sleep 10
    done

    log_step "Creating Istio control plane"
    run "oc apply -f ${REPO_ROOT}/manifests/01-prerequisites/service-mesh/istio.yaml"

    log_step "Waiting for Istio to be ready..."
    for i in {1..30}; do
        READY=$(oc get istio default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
        if [[ "$READY" == "True" ]]; then
            log_ok "Istio control plane ready"
            break
        fi
        sleep 10
    done

    log_step "Creating namespace and MCP Gateway operator subscription"
    run "oc apply -k ${REPO_ROOT}/manifests/01-prerequisites/operators/"

    log_step "Waiting for MCP Gateway operator CSV to succeed (this may take a few minutes)..."
    run "sleep 30"
    for i in {1..30}; do
        CSV_PHASE=$(oc get csv -n ${MCP_NS} -l operators.coreos.com/mcp-gateway.${MCP_NS}="" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Pending")
        if [[ "$CSV_PHASE" == "Succeeded" ]]; then
            log_ok "MCP Gateway operator ready"
            break
        fi
        sleep 10
    done

    log_step "Verifying CRDs"
    run "oc get crd mcpgatewayextensions.mcp.kuadrant.io"
    run "oc get crd mcpserverregistrations.mcp.kuadrant.io"

    log_ok "Phase 1 complete"
}

# Phase 2: Gateway Setup
phase_2() {
    log_phase 2 "Gateway Setup"

    log_step "Creating Gateway with MCP listener"
    run "envsubst < ${REPO_ROOT}/manifests/02-gateway-setup/gateway.yaml.tmpl | oc apply -f -"

    log_step "Waiting for Gateway to be accepted and proxy pod to be ready..."
    run "oc wait gateway/mcp-gateway -n ${MCP_NS} --for=condition=Accepted --timeout=120s"
    for i in {1..30}; do
        POD_READY=$(oc get pods -n ${MCP_NS} -l gateway.networking.k8s.io/gateway-name=mcp-gateway -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
        if [[ "$POD_READY" == "True" ]]; then
            log_ok "Gateway proxy pod is ready"
            break
        fi
        sleep 5
    done

    log_step "Creating OpenShift Route for external access"
    run "envsubst < ${REPO_ROOT}/manifests/02-gateway-setup/route.yaml.tmpl | oc apply -f -"

    log_ok "Phase 2 complete"
}

# Phase 3: MCP Gateway Extension
phase_3() {
    log_phase 3 "MCP Gateway Extension"

    log_step "Creating MCPGatewayExtension and ReferenceGrant"
    run "oc apply -k ${REPO_ROOT}/manifests/03-mcp-gateway-extension/"

    log_step "Waiting for MCPGatewayExtension to be Ready..."
    run "oc wait mcpgatewayextension/mcp-extension -n ${MCP_NS} --for=condition=Ready --timeout=60s"

    log_ok "Phase 3 complete"
}

# Phase 4: Register MCP Servers
phase_4() {
    log_phase 4 "Register MCP Servers"

    log_step "Creating mcp-test namespace"
    run "oc apply -f ${REPO_ROOT}/manifests/04-register-mcp-servers/namespace.yaml"

    log_step "Deploying test server"
    run "oc apply -k ${REPO_ROOT}/manifests/04-register-mcp-servers/test-server/"

    log_step "Deploying risk server"
    run "oc apply -k ${REPO_ROOT}/manifests/04-register-mcp-servers/risk-server/"

    log_step "Waiting for MCP server pods to be ready..."
    run "oc wait pod -n mcp-test -l app=test-server1 --for=condition=Ready --timeout=120s" || log_warn "Test server not ready yet"
    run "oc wait pod -n mcp-test -l app=mcp-risk-server --for=condition=Ready --timeout=120s" || log_warn "Risk server not ready yet"

    log_step "Creating HTTPRoutes"
    run "oc apply -f ${REPO_ROOT}/manifests/04-register-mcp-servers/httproute-test.yaml"
    run "oc apply -f ${REPO_ROOT}/manifests/04-register-mcp-servers/httproute-risk.yaml"

    log_step "Creating MCPServerRegistrations"
    run "oc apply -f ${REPO_ROOT}/manifests/04-register-mcp-servers/mcpsr-test.yaml"
    run "oc apply -f ${REPO_ROOT}/manifests/04-register-mcp-servers/mcpsr-risk.yaml"

    log_step "Registering external (off-cluster) MCP server via TLS-origination proxy"
    run "oc apply -k ${REPO_ROOT}/manifests/04-register-mcp-servers/external-server/"
    run "oc wait pod -n mcp-test -l app=external-mcp-proxy --for=condition=Ready --timeout=120s" || log_warn "External MCP proxy not ready yet"

    log_step "Restarting broker to load server config"
    run "oc rollout restart deployment/mcp-gateway -n ${MCP_NS}"
    run "oc rollout status deployment/mcp-gateway -n ${MCP_NS} --timeout=60s"

    log_step "Waiting for MCPServerRegistrations to become Ready..."
    for i in {1..20}; do
        READY_COUNT=$(oc get mcpsr -A -o jsonpath='{range .items[*]}{.status.ready}{"\n"}{end}' 2>/dev/null | grep -c "true" || true)
        if [[ "$READY_COUNT" -ge 3 ]]; then
            log_ok "All MCPServerRegistrations ready ($READY_COUNT)"
            break
        fi
        sleep 5
    done

    log_step "Checking MCPServerRegistration status"
    run "oc get mcpsr -A"

    log_ok "Phase 4 complete"
}

# Phase 5: Verification
phase_5() {
    log_phase 5 "Verification"

    log_step "Running verification script"
    run "bash ${REPO_ROOT}/scripts/verify.sh"

    log_ok "Phase 5 complete"
}

# Phase 6: Configure RHBK
phase_6() {
    log_phase 6 "Configure RHBK (Deploy Keycloak + Realm Import)"

    log_step "Installing RHBK operator in mcp-test namespace"
    run "oc apply -k ${REPO_ROOT}/manifests/06-deploy-keycloak/operator/"

    log_step "Waiting for RHBK operator CSV to succeed..."
    for i in {1..30}; do
        CSV_PHASE=$(oc get csv -n mcp-test -l operators.coreos.com/rhbk-operator.mcp-test="" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "Pending")
        if [[ "$CSV_PHASE" == "Succeeded" ]]; then
            log_ok "RHBK operator ready"
            break
        fi
        sleep 10
    done

    log_step "Deploying PostgreSQL, Keycloak CR, and realm import"
    run "oc apply -k ${REPO_ROOT}/manifests/06-deploy-keycloak/keycloak/"

    log_step "Waiting for PostgreSQL to be ready..."
    run "oc wait pod -n mcp-test -l app=keycloak-pgsql --for=condition=Ready --timeout=120s" || log_warn "PostgreSQL not ready yet"

    log_step "Waiting for Keycloak to be ready..."
    run "oc wait keycloak/keycloak -n mcp-test --for=condition=Ready --timeout=300s" || {
        log_warn "Keycloak ready check timed out. Checking status..."
        oc get keycloak keycloak -n mcp-test 2>/dev/null || true
    }

    log_step "Waiting for KeycloakRealmImport to complete..."
    run "sleep 10"
    run "oc wait keycloakrealmimport/mcp -n mcp-test --for=condition=Done=true --timeout=120s" || {
        log_warn "KeycloakRealmImport condition wait timed out. Checking status..."
        oc get keycloakrealmimport mcp -n mcp-test 2>/dev/null || true
    }

    # The Route ships in manifests/06-deploy-keycloak/keycloak/route.yaml and was
    # applied with the kustomization above. The RHBK operator does not create one:
    # it creates a hostless Ingress, which yields no usable URL.
    log_step "Resolving Keycloak Route"
    KC_HOST=$(oc get route keycloak -n mcp-test -o jsonpath='{.spec.host}' 2>/dev/null || true)
    if [[ -z "$KC_HOST" ]]; then
        log_warn "No keycloak Route found; re-applying Keycloak manifests"
        run "oc apply -k ${REPO_ROOT}/manifests/06-deploy-keycloak/keycloak/"
        sleep 5
        KC_HOST=$(oc get route keycloak -n mcp-test -o jsonpath='{.spec.host}' 2>/dev/null || true)
    fi
    if [[ -z "$KC_HOST" ]]; then
        log_warn "Still no keycloak Route. Phases 7-9 will fail without it."
        return 1
    fi

    export KEYCLOAK_URL="https://${KC_HOST}"
    export KEYCLOAK_ISSUER="${KEYCLOAK_URL}/realms/mcp"
    log_ok "RHBK URL: $KEYCLOAK_URL"

    log_step "Verifying OIDC discovery"
    run "sleep 5"
    run "curl -sk '${KEYCLOAK_ISSUER}/.well-known/openid-configuration' | jq '.issuer'"

    log_ok "Phase 6 complete"
}

# Phase 7: Authentication
phase_7() {
    log_phase 7 "Authentication"

    export KEYCLOAK_URL="https://$(oc get route keycloak -n mcp-test -o jsonpath='{.spec.host}')"
    export KEYCLOAK_ISSUER="${KEYCLOAK_URL}/realms/mcp"
    export MCP_URL="https://${MCP_HOSTNAME}/mcp"

    log_step "Creating Kuadrant CR (if not already present)"
    run "oc apply -f ${REPO_ROOT}/manifests/07-authentication/kuadrant.yaml"

    log_step "Waiting for Kuadrant to be ready..."
    for i in {1..20}; do
        READY=$(oc get kuadrant kuadrant -n ${MCP_NS} -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
        if [[ "$READY" == "True" ]]; then
            log_ok "Kuadrant ready"
            break
        fi
        if [[ "$i" -eq 5 ]]; then
            log_step "Restarting Kuadrant operator (may need to detect Istio)..."
            oc delete pod -n ${MCP_NS} -l app.kubernetes.io/component=manager,app.kubernetes.io/part-of=kuadrant 2>/dev/null || \
            oc delete pod -n ${MCP_NS} $(oc get pods -n ${MCP_NS} -o name | grep kuadrant-operator-controller | head -1 | sed 's|pod/||') 2>/dev/null || true
        fi
        sleep 10
    done

    log_step "Configuring OAuth via MCPGatewayExtension oauthProtectedResource"
    run "envsubst < ${REPO_ROOT}/manifests/07-authentication/mcpgatewayextension-oauth-patch.yaml.tmpl | oc apply -f -"

    log_step "Waiting for broker rollout..."
    run "sleep 10"
    run "oc rollout status deployment/mcp-gateway -n ${MCP_NS} --timeout=60s"

    log_step "Applying authentication AuthPolicy"
    run "envsubst < ${REPO_ROOT}/manifests/07-authentication/authpolicy-auth.yaml.tmpl | oc apply -f -"

    log_step "Waiting for AuthPolicy to be Enforced..."
    run "sleep 10"
    run "oc wait authpolicy/mcp-auth-policy -n ${MCP_NS} --for=condition=Enforced --timeout=60s" || log_warn "AuthPolicy enforcement check timed out"

    log_step "Verifying OAuth discovery"
    run "curl -sk 'https://${MCP_HOSTNAME}/.well-known/oauth-protected-resource' | jq '.resource_name'"

    log_step "Verifying unauthenticated request returns 401"
    HTTP_CODE=$(curl -sk -o /dev/null -w '%{http_code}' -X POST "https://${MCP_HOSTNAME}/mcp" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
    if [[ "$HTTP_CODE" == "401" ]]; then
        log_ok "Unauthenticated request correctly returns 401"
    else
        log_warn "Unauthenticated request returned $HTTP_CODE (expected 401)"
    fi

    log_ok "Phase 7 complete"
}

# Phase 8: Authorization
phase_8() {
    log_phase 8 "Authorization"

    export KEYCLOAK_URL="https://$(oc get route keycloak -n mcp-test -o jsonpath='{.spec.host}')"
    export KEYCLOAK_ISSUER="${KEYCLOAK_URL}/realms/mcp"

    log_step "Applying authorization AuthPolicy (targets internal mcps listener)"
    run "envsubst < ${REPO_ROOT}/manifests/08-authorization/authpolicy-authz.yaml.tmpl | oc apply -f -"

    log_step "Waiting for AuthPolicy to be Enforced..."
    run "sleep 10"
    run "oc wait authpolicy/mcp-authz-policy -n ${MCP_NS} --for=condition=Enforced --timeout=60s" || log_warn "AuthPolicy enforcement check timed out"

    log_step "Verifying two-policy architecture"
    run "oc get authpolicy -n ${MCP_NS}"

    log_ok "Phase 8 complete - Auth on public 'mcp' listener, Authz on internal 'mcps' listener"
}

# Phase 9: Virtual MCP Servers
phase_9() {
    log_phase 9 "Virtual MCP Servers"

    log_step "Creating mcp-system namespace (required for virtual server config)"
    run "oc create ns mcp-system --dry-run=client -o yaml | oc apply -f -"

    log_step "Creating MCPVirtualServer resources"
    run "oc apply -k ${REPO_ROOT}/manifests/09-virtual-servers/"

    log_step "Waiting for virtual server reconciliation..."
    run "sleep 10"

    log_step "Merging virtual server config into broker config secret"
    run "bash ${REPO_ROOT}/scripts/merge-virtualserver-config.sh ${MCP_NS}" \
        || log_warn "Virtual server config merge failed; X-Mcp-Virtualserver requests will not work"

    log_step "Restarting broker to load virtual server config"
    run "oc rollout restart deployment/mcp-gateway -n ${MCP_NS}"
    run "oc rollout status deployment/mcp-gateway -n ${MCP_NS} --timeout=60s"

    log_step "Verifying virtual servers"
    run "oc get mcpvirtualserver -n ${MCP_NS}"

    log_ok "Phase 9 complete"
}

# Phase 10: OpenShift-Native Auth (no Keycloak)
phase_10() {
    log_phase 10 "OpenShift-Native Auth - TokenReview and RBAC, no Keycloak"

    export MCP_USER="$(oc whoami)"

    # Authorino lives in the namespace of whichever Kuadrant instance reconciles
    # this gateway: mcp-gateway when you followed Phase 7, kuadrant-system next
    # to OpenShift AI MaaS. Find it rather than guessing.
    AUTHORINO_SA_NAMESPACE=$(oc get deploy -A -o jsonpath='{range .items[?(@.metadata.name=="authorino")]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null | head -1)
    export AUTHORINO_SA_NAMESPACE="${AUTHORINO_SA_NAMESPACE:-$MCP_NS}"
    log_info "Authorino namespace: $AUTHORINO_SA_NAMESPACE"

    # Both the kube-apiserver and the oauth-apiserver derive --api-audiences
    # from .spec.serviceAccountIssuer. It is https://kubernetes.default.svc on a
    # normal cluster but a cloud STS URL on ROSA/HCP, where a hardcoded value
    # rejects every token with a bare 401.
    MCP_TOKEN_AUDIENCE=$(oc get authentication.config/cluster -o jsonpath='{.spec.serviceAccountIssuer}' 2>/dev/null)
    export MCP_TOKEN_AUDIENCE="${MCP_TOKEN_AUDIENCE:-https://kubernetes.default.svc}"
    log_info "Token audience: $MCP_TOKEN_AUDIENCE"

    export OPENSHIFT_OAUTH_ISSUER="https://$(oc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}' 2>/dev/null)"
    if [[ "$OPENSHIFT_OAUTH_ISSUER" == "https://" ]]; then
        log_warn "Could not read the oauth-openshift Route. The cluster may use external OIDC."
        log_warn "oauthProtectedResource will advertise an empty issuer; set OPENSHIFT_OAUTH_ISSUER by hand."
    else
        log_info "OpenShift OAuth issuer: $OPENSHIFT_OAUTH_ISSUER"
    fi

    log_step "Removing the RHBK AuthPolicies if present (one policy per listener)"
    run "oc delete authpolicy mcp-auth-policy mcp-authz-policy -n ${MCP_NS} --ignore-not-found"

    log_step "Creating Kuadrant CR (if not already present)"
    run "oc apply -f ${REPO_ROOT}/manifests/07-authentication/kuadrant.yaml"

    log_step "Waiting for Kuadrant to be ready..."
    for i in {1..20}; do
        READY=$(oc get kuadrant kuadrant -n ${MCP_NS} -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
        if [[ "$READY" == "True" ]]; then
            log_ok "Kuadrant ready"
            break
        fi
        sleep 10
    done

    # Restart the gateway proxy so it fetches the Kuadrant WASM plugin. A proxy
    # that came up before the plugin was available can fail the first fetch and
    # then block all traffic. The Phase 7 page documents the same restart.
    #
    # Search all namespaces by label: which namespace holds the proxy is decided
    # by the GatewayClass, so it is mcp-gateway on Track A (istio) but can be
    # elsewhere on Track B. A lookup pinned to one namespace silently finds
    # nothing on the other track and skips the reload.
    log_step "Restarting the gateway proxy to load the Kuadrant WASM plugin"
    # One call, so the namespace and the name always come from the same object.
    # Two separate calls could pair a namespace with a name from a different
    # Deployment if more than one matches the label.
    read -r GW_DEPLOY_NS GW_DEPLOY_NAME <<<"$(oc get deploy -A -l gateway.networking.k8s.io/gateway-name=mcp-gateway -o jsonpath='{.items[0].metadata.namespace}{" "}{.items[0].metadata.name}' 2>/dev/null)"
    if [[ -n "$GW_DEPLOY_NS" && -n "$GW_DEPLOY_NAME" ]]; then
        run "oc rollout restart deployment/${GW_DEPLOY_NAME} -n ${GW_DEPLOY_NS}"
        run "oc rollout status deployment/${GW_DEPLOY_NAME} -n ${GW_DEPLOY_NS} --timeout=120s"
    else
        log_warn "Could not find a gateway proxy Deployment in any namespace"
    fi

    # Creating the Kuadrant CR above is what makes Kuadrant deploy Authorino, so
    # re-read the namespace now rather than before it existed.
    AUTHORINO_SA_NAMESPACE=$(oc get authorino -A -o jsonpath='{.items[0].metadata.namespace}' 2>/dev/null)
    export AUTHORINO_SA_NAMESPACE="${AUTHORINO_SA_NAMESPACE:-$MCP_NS}"

    # The Authorino operator already binds authorino-manager-k8s-auth-role for
    # every instance, so this is normally a no-op. Test the permission rather
    # than guessing at role names, and only bind if it is genuinely missing.
    log_step "Checking Authorino can create TokenReviews and SubjectAccessReviews"
    AUTHORINO_SA="system:serviceaccount:${AUTHORINO_SA_NAMESPACE}:authorino-authorino"
    CAN_TR=$(oc auth can-i create tokenreviews.authentication.k8s.io --as="$AUTHORINO_SA" 2>/dev/null || echo no)
    CAN_SAR=$(oc auth can-i create subjectaccessreviews.authorization.k8s.io --as="$AUTHORINO_SA" 2>/dev/null || echo no)
    if [[ "$CAN_TR" == "yes" && "$CAN_SAR" == "yes" ]]; then
        log_ok "Authorino already has both permissions, no binding needed"
    else
        log_warn "Authorino is missing TokenReview ($CAN_TR) or SubjectAccessReview ($CAN_SAR) access"
        log_step "Applying the fallback system:auth-delegator binding"
        run "envsubst < ${REPO_ROOT}/manifests/10-openshift-native-auth/authorino-auth-delegator.yaml.tmpl | oc apply -f -"
    fi

    log_step "Pointing oauthProtectedResource at the OpenShift OAuth server"
    run "envsubst < ${REPO_ROOT}/manifests/10-openshift-native-auth/mcpgatewayextension-oauth-openshift.yaml.tmpl | oc apply -f -"

    log_step "Waiting for broker rollout..."
    run "sleep 10"
    run "oc rollout status deployment/mcp-gateway -n ${MCP_NS} --timeout=60s"

    log_step "Applying authentication AuthPolicy (public mcp listener)"
    run "envsubst < ${REPO_ROOT}/manifests/10-openshift-native-auth/authpolicy-authn-openshift.yaml.tmpl | oc apply -f -"

    log_step "Waiting for AuthPolicy to be Enforced..."
    run "sleep 10"
    if ! run "oc wait authpolicy/mcp-auth-policy-openshift -n ${MCP_NS} --for=condition=Enforced --timeout=60s"; then
        log_error "Authentication AuthPolicy never reached Enforced. The gateway is not protected."
        log_error "Check: oc get authpolicy -n ${MCP_NS} -o yaml | grep -A5 conditions"
        exit 1
    fi

    log_step "Applying authorization AuthPolicy (internal mcps listener)"
    run "envsubst < ${REPO_ROOT}/manifests/10-openshift-native-auth/authpolicy-authz-openshift.yaml.tmpl | oc apply -f -"

    log_step "Waiting for AuthPolicy to be Enforced..."
    run "sleep 10"
    if ! run "oc wait authpolicy/mcp-authz-policy-openshift -n ${MCP_NS} --for=condition=Enforced --timeout=60s"; then
        log_error "Authorization AuthPolicy never reached Enforced. Tool access is NOT restricted."
        log_error "A reason of Overridden means a Phase 7 or 8 policy is still attached."
        exit 1
    fi

    log_step "Creating tool RBAC (ClusterRoles, ServiceAccount and bindings)"
    run "oc apply -f ${REPO_ROOT}/manifests/10-openshift-native-auth/rbac/clusterrole-mcp-tools-full.yaml"
    run "oc apply -f ${REPO_ROOT}/manifests/10-openshift-native-auth/rbac/clusterrole-mcp-tools-greet-only.yaml"
    run "oc apply -f ${REPO_ROOT}/manifests/10-openshift-native-auth/rbac/serviceaccount-mcp-agent.yaml"
    run "envsubst < ${REPO_ROOT}/manifests/10-openshift-native-auth/rbac/clusterrolebinding-user.yaml.tmpl | oc apply -f -"
    run "oc apply -f ${REPO_ROOT}/manifests/10-openshift-native-auth/rbac/clusterrolebinding-sa.yaml"
    log_ok "Granted $MCP_USER full tool access, mcp-agent only test-server1/greet"

    log_step "Applying per-user RateLimitPolicy"
    run "oc apply -f ${REPO_ROOT}/manifests/10-openshift-native-auth/ratelimitpolicy-per-user.yaml"
    # Deliberately not fatal, unlike the two AuthPolicies. Rate limiting is a
    # quota control, not an access control: without it the gateway is still
    # authenticated and authorized, just unmetered. Say so plainly rather than
    # letting a bare warning scroll past.
    if ! run "oc wait ratelimitpolicy/mcp-gateway-ratelimit -n ${MCP_NS} --for=condition=Enforced --timeout=60s"; then
        log_warn "RateLimitPolicy is NOT enforced. Authentication and authorization are"
        log_warn "unaffected, but there is no per-user limit. Phase 10 is otherwise complete."
        log_warn "Check: oc get ratelimitpolicy -n ${MCP_NS} -o yaml | grep -A5 conditions"
    fi

    # A policy that lost to a leftover from Phase 7 or 8 reports
    # Enforced=False with reason=Overridden, not an error.
    log_step "Checking no policy was overridden by a leftover from Phase 7 or 8"
    oc get authpolicy -n ${MCP_NS} -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Enforced")].status}{"\t"}{.status.conditions[?(@.type=="Enforced")].reason}{"\n"}{end}'

    log_step "Verifying unauthenticated request returns 401"
    HTTP_CODE=$(curl -sk -o /dev/null -w '%{http_code}' -X POST "https://${MCP_HOSTNAME}/mcp" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
    if [[ "$HTTP_CODE" == "401" ]]; then
        log_ok "Unauthenticated request correctly returns 401"
    else
        log_warn "Unauthenticated request returned $HTTP_CODE (expected 401)"
    fi

    log_ok "Phase 10 complete - run './scripts/verify-openshift-auth.sh' to exercise the RBAC matrix"
}

# Main
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}  MCP Gateway on OpenShift - Setup Script${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""

check_prerequisites

PHASES=(1 2 3 4 5)
if [[ "$WITH_AUTH" == "true" ]]; then
    PHASES+=(6 7 8 9)
fi
if [[ "$WITH_OPENSHIFT_AUTH" == "true" ]]; then
    PHASES+=(10)
fi

for phase in "${PHASES[@]}"; do
    if [[ "$phase" -ge "$FROM_PHASE" ]]; then
        "phase_${phase}"
    else
        log_info "Skipping phase $phase (--from-phase $FROM_PHASE)"
    fi
done

echo ""
log_ok "Setup complete!"
if [[ "$WITH_AUTH" == "true" ]]; then
    log_info "Run './scripts/verify.sh --with-auth' to verify the full setup"
elif [[ "$WITH_OPENSHIFT_AUTH" == "true" ]]; then
    log_info "Run './scripts/verify-openshift-auth.sh' to verify the full setup"
else
    log_info "Run './scripts/verify.sh' to verify the setup"
    log_info "Run '$0 --with-auth --from-phase 6' to add authentication and authorization"
    log_info "Run '$0 --with-openshift-auth --from-phase 10' for the Keycloak-free track instead"
fi
