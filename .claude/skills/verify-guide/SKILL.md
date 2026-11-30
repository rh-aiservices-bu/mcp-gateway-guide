---
name: verify-guide
description: "End-to-end verification of the mcp-gateway-guide content on a live OpenShift cluster. Installs MCP Gateway (Keycloak or OpenShift-native auth), runs verify.sh, 17 blind-spot regression checks, and validates guide commands produce correct output."
argument-hint: "<API_URL> <USERNAME> <PASSWORD> [--skip-install] [--skip-verify-sh] [--skip-blindspot] [--skip-guide-content] [--with-auth|--with-openshift-auth|--no-auth]"
allowed-tools: Bash(oc *), Bash(./*), Bash(envsubst *), Bash(curl *), Bash(jq *), Bash(grep *), Bash(dig *), Bash(wc *), Bash(awk *), Bash(sed *), Bash(head *), Bash(tail *), Bash(tr *), Bash(sort *), Bash(openssl *), Bash(python3 *), Bash(ls *), Bash(cat *), Bash(date *), Bash(mkdir *), Bash(echo *), Bash(bash *), Write, Read, AskUserQuestion
---

# Verify MCP Gateway Guide on Live Cluster

End-to-end verification that the mcp-gateway-guide content is correct and working on a live OpenShift cluster. Runs installation via setup-mcp-gateway.sh, the verify.sh E2E script, 10 blind-spot regression checks, and validates that AsciiDoc guide commands produce documented output.

## Arguments

Parse `$ARGUMENTS` for these values:

- `<API_URL>` -- (required) OpenShift API server URL (e.g. `https://api.cluster-abc.dyn.redhatworkshops.io:6443`)
- `<USERNAME>` -- (required) Cluster admin username (e.g. `admin` or `kubeadmin`)
- `<PASSWORD>` -- (required) Cluster admin password
- `--skip-install` -- Skip Phase 1 (setup-mcp-gateway.sh). Use when MCP Gateway is already installed.
- `--skip-verify-sh` -- Skip Phase 2 (verify.sh E2E).
- `--skip-blindspot` -- Skip Phase 3 (10 blind-spot checks).
- `--skip-guide-content` -- Skip Phase 4 (AsciiDoc content verification).
- `--with-auth` -- Install the RHBK (Keycloak) track (Phases 6-9 of setup-mcp-gateway.sh). Default: true.
- `--with-openshift-auth` -- Install the OpenShift-native track instead (Phase 10): TokenReview authentication and SubjectAccessReview tool RBAC, no Keycloak. Mutually exclusive with `--with-auth`, because Gateway API allows one AuthPolicy per listener.
- `--no-auth` -- Install without authentication (only Phases 1-5).
- `--from-phase N` -- Pass `--from-phase N` to setup-mcp-gateway.sh to resume.

If any of the three required arguments are missing, use `AskUserQuestion` to request them. Do NOT proceed without all three.

## Phases

| Phase | What it checks | Time |
|-------|---------------|------|
| 0 | Cluster login, preflight detection (platform, OCP version, nodes) | instant |
| 1 | Full MCP Gateway installation via `./scripts/setup-mcp-gateway.sh --with-auth` | 10-20 min |
| 2 | E2E verification via `./scripts/verify.sh --with-auth`, or `./scripts/verify-openshift-auth.sh --rate-limit` on the OpenShift-native track | 1-2 min |
| 3 | 17 blind-spot regression checks (10 shared, plus 7 for the OpenShift-native track) | 2-4 min |
| 4 | AsciiDoc guide commands produce documented output | 1-2 min |
| 5 | Report generation + save findings to memory | instant |

## CRITICAL: Continuation Policy

**NEVER stop on failure.** Every phase and every individual check MUST run regardless of previous failures. Accumulate all results (PASS/FAIL/WARN with details) and report them together in Phase 5. The entire purpose of this skill is to find ALL issues in a single run, not to stop at the first one.

Track results using these counters (initialize at the start):
- `TOTAL_PASSED=0`
- `TOTAL_FAILED=0`
- `TOTAL_WARNED=0`
- Keep a list of all individual results with their phase, check name, and status.

## Instructions

Run from the guide repo root (`mcp-gateway-guide/`). Make sure your working directory is correct before starting.

---

### Phase 0: Cluster Login & Preflight

**Step 0a: Login**

```bash
oc login --server=<API_URL> -u <USERNAME> -p '<PASSWORD>' --insecure-skip-tls-verify=true
```

Verify the login succeeded with `oc whoami`. If it fails, report the error and ask the user to check credentials.

**Step 0b: Verify cluster-admin**

```bash
oc auth can-i '*' '*' --all-namespaces
```

Must return `yes`. If not, FAIL and warn the user that cluster-admin is required.

**Step 0c: Detect cluster characteristics**

Run these in parallel and record all values:

```bash
# Platform type (AWS, None, BareMetal, VSphere, etc.)
oc get infrastructure cluster -o jsonpath='{.status.platformStatus.type}'

# OCP version
oc get clusterversion version -o jsonpath='{.status.desired.version}'

# Node count and roles
oc get nodes --no-headers -o custom-columns='NAME:.metadata.name,ROLES:.metadata.labels.node-role\.kubernetes\.io/worker,STATUS:.status.conditions[-1].type'

# Cluster domain
oc get ingresses.config/cluster -o jsonpath='{.spec.domain}'
```

Record these values for the report:
- `PLATFORM_TYPE` (e.g. "None", "AWS")
- `OCP_VERSION` (e.g. "4.21.25")
- `NODE_COUNT`
- `CLUSTER_DOMAIN`
- `IS_CLOUD` = true if PLATFORM_TYPE is AWS, Azure, or GCP; false otherwise

**Step 0d: Report preflight to user**

Print a summary of detected cluster characteristics before proceeding.

---

### Phase 1: Install MCP Gateway via setup-mcp-gateway.sh

Skip this phase if `--skip-install` was passed. Report "Phase 1: SKIPPED (--skip-install)" and move to Phase 2.

**Step 1a: Run the installer**

```bash
cd /path/to/mcp-gateway-guide
./scripts/setup-mcp-gateway.sh --with-auth 2>&1
```

If `--with-openshift-auth` was passed, use that flag instead. It runs Phases 1-5 then Phase 10 and skips Keycloak entirely:
```bash
./scripts/setup-mcp-gateway.sh --with-openshift-auth 2>&1
```

If `--no-auth` was passed, omit `--with-auth`:
```bash
./scripts/setup-mcp-gateway.sh 2>&1
```

If `--from-phase N` was passed, add it:
```bash
./scripts/setup-mcp-gateway.sh --with-auth --from-phase N 2>&1
```

**IMPORTANT**: This script can take 10-20 minutes. Run it and monitor the output.

**Step 1b: Handle known failures**

- If MCP Gateway operator CSV takes too long: wait for it, then resume with `--from-phase 2`
- If Keycloak pod fails readiness: check image pull status, then resume with `--from-phase 7`
- If AuthPolicy enforcement times out: check Kuadrant CR status and Authorino operator

**Step 1c: Record result**

- If setup-mcp-gateway.sh completes successfully: PASS
- If it fails but MCP Gateway is partially installed: WARN with details
- If it fails completely: FAIL with error details, but CONTINUE to Phase 2

---

### Phase 2: Run verify.sh E2E

Skip this phase if `--skip-verify-sh` was passed.

On the OpenShift-native track (`--with-openshift-auth`) run this instead of `verify.sh`, and parse its `[OK]`/`[ERROR]` lines the same way:

```bash
./scripts/verify-openshift-auth.sh --rate-limit 2>&1
```

It checks: both Phase 10 policies Enforced, 401 unauthenticated, a user token (`oc whoami -t`) listing tools and calling an allowed tool, a ServiceAccount token calling its one allowed tool and being denied another with 403, three SubjectAccessReviews matching those verdicts, and a 429 burst that confirms the rate limit counter is per-identity rather than one shared bucket. A non-zero exit means at least one check failed; record each `[ERROR]` line individually and continue.

**Step 2a: Run verification**

```bash
cd /path/to/mcp-gateway-guide
./scripts/verify.sh --with-auth 2>&1
```

If `--no-auth` was passed:
```bash
./scripts/verify.sh 2>&1
```

**Step 2b: Parse results**

From the output, extract:
- Every line containing `[OK]` or `[ERROR]` - record each individually
- Any `[WARN]` lines
- Final verification summary

Add results to TOTAL_PASSED/TOTAL_FAILED/TOTAL_WARNED.

---

### Phase 3: Blind Spot Checks

Skip this phase if `--skip-blindspot` was passed.

Route the checks by track. Running a check against a track that deliberately omits its components produces failures on a correct installation.

| Checks | Run on | Why |
|--------|--------|-----|
| 1-6 | every track | Gateway, Route, endpoint and CRD state, independent of identity |
| 7-10 | Keycloak track only (`--with-auth`) | They need Keycloak discovery, the Phase 7/8 policy names, Keycloak users and Phase 9 virtual servers, none of which exist on a Phase 10 install |
| 11-17 | OpenShift-native track only (`--with-openshift-auth`) | Phase 10 policies, RBAC and TokenReview |
| Content 1-7 | every track (6-7 Keycloak only) | As already marked per check |
| Content 8-11 | OpenShift-native track only | Phase 10 page claims |

Report the checks you skipped as SKIPPED with the reason, and do not count them as passes. Within the set you do run, run ALL of them regardless of individual failures.

Note on Checks 1, 2 and 4: they assume the `openshift-default` GatewayClass (Track B), where the proxy and its Route land in `gateway-system`. On Track A (`istio` GatewayClass, the script default) the proxy Deployment is `mcp-gateway-istio` in `mcp-gateway` and there is an explicit Route in `mcp-gateway`. Detect the class first and check the matching namespace:

```bash
GATEWAY_CLASS=$(oc get gateway mcp-gateway -n mcp-gateway -o jsonpath='{.spec.gatewayClassName}')
if [ "$GATEWAY_CLASS" = "istio" ]; then GW_NS=mcp-gateway; else GW_NS=gateway-system; fi
```

#### Check 1: Gateway Deployment in gateway-system

With `openshift-default` GatewayClass, the gateway proxy deploys to `gateway-system`, NOT to `mcp-gateway`.

```bash
GW_DEPLOY=$(oc get deployment -n gateway-system --no-headers -o custom-columns='NAME:.metadata.name' 2>/dev/null | grep mcp-gateway || echo "")
```

- PASS if a deployment matching `mcp-gateway-openshift-default` is found in `gateway-system`
- FAIL if no deployment found in `gateway-system` (might be in wrong namespace)
- Record the exact deployment name

#### Check 2: HTTPS Route Exists

With `openshift-default`, OpenShift creates a Route for TLS edge termination. All external traffic MUST go through HTTPS.

```bash
ROUTES=$(oc get routes -n gateway-system --no-headers 2>/dev/null | grep mcp || echo "")
```

- PASS if at least one Route exists for the gateway in `gateway-system`
- Verify the Route has TLS configured: `oc get route -n gateway-system -o jsonpath='{.items[0].spec.tls.termination}' 2>/dev/null`
- FAIL if no routes found
- WARN if route exists but has no TLS termination

#### Check 3: MCP Endpoint Reachable via HTTPS

```bash
CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
MCP_HOSTNAME="mcp.${CLUSTER_DOMAIN}"
HTTP_CODE=$(curl -sk --connect-timeout 10 --max-time 15 -o /dev/null -w '%{http_code}' "https://${MCP_HOSTNAME}/mcp" -X POST \
    -H "Content-Type: application/json" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1.0.0"}}}')
```

- PASS if HTTP code is 200, 401, or 403 (any valid response proves the endpoint works)
- FAIL if HTTP 000 (connection refused) or empty
- WARN if HTTP 404 or 502 (gateway not ready)

#### Check 4: HTTP Must NOT Work (Only HTTPS)

```bash
HTTP_CODE=$(curl -s --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' "http://${MCP_HOSTNAME}/mcp" 2>/dev/null || echo "000")
```

- PASS if HTTP returns 000 (connection refused), 301/302 (redirect to HTTPS), or 404
- FAIL if HTTP returns 200 (plain HTTP should not be serving the MCP endpoint)
- This validates the guide's migration from Istio (which had port 80) to openshift-default (HTTPS only)

#### Check 5: MCPGatewayExtension Ready

```bash
MGE_STATUS=$(oc get mcpgatewayextension mcp-extension -n mcp-gateway -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "UNKNOWN")
```

- PASS if status is "True"
- FAIL if status is "False" or "UNKNOWN"
- Check controller logs for errors: `oc logs deployment/mcp-gateway-controller -n mcp-gateway --tail=10 2>/dev/null`

#### Check 6: MCPServerRegistrations Ready

```bash
MCPSR_STATUS=$(oc get mcpsr -n mcp-gateway --no-headers 2>/dev/null || echo "")
```

- PASS if at least 2 MCPServerRegistrations exist (test-server1, risk-server)
- Check each for Ready condition
- FAIL if fewer than 2 or any not Ready
- Record the names and statuses

#### Check 7: Keycloak OIDC Discovery (auth mode only)

Skip if `--no-auth` was passed.

```bash
KEYCLOAK_URL="https://$(oc get route keycloak -n mcp-test -o jsonpath='{.spec.host}' 2>/dev/null || echo "")"
OIDC_RESP=$(curl -sk --connect-timeout 10 "${KEYCLOAK_URL}/realms/mcp/.well-known/openid-configuration" 2>/dev/null)
ISSUER=$(echo "$OIDC_RESP" | jq -r '.issuer // empty' 2>/dev/null)
```

- PASS if OIDC discovery returns a valid issuer URL
- FAIL if Keycloak route not found or OIDC returns empty/invalid
- WARN if issuer URL doesn't match the expected format

#### Check 8: AuthPolicy Enforcement (auth mode only)

Skip if `--no-auth` was passed.

```bash
# Check both auth policies exist and are enforced
AUTH_ENFORCED=$(oc get authpolicy mcp-auth-policy -n mcp-gateway -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo "UNKNOWN")
AUTHZ_ENFORCED=$(oc get authpolicy mcp-authz-policy -n mcp-gateway -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null || echo "UNKNOWN")
```

- PASS if both `mcp-auth-policy` (Enforced=True) AND `mcp-authz-policy` (Enforced=True)
- FAIL if either is missing or not Enforced
- Verify the two-listener architecture: auth targets `mcp` listener, authz targets `mcps` listener

#### Check 9: Restricted User Authorization (auth mode only)

Skip if `--no-auth` was passed.

Test that the `restricted` user gets denied access to risk tools but can use greet:

```bash
KEYCLOAK_ISSUER="${KEYCLOAK_URL}/realms/mcp"

# Get restricted user token
RESTRICTED_TOKEN=$(curl -sk -X POST "${KEYCLOAK_ISSUER}/protocol/openid-connect/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    -d "grant_type=password&client_id=mcp-gateway&username=restricted&password=restricted&scope=openid groups roles" | jq -r '.access_token')

# Initialize session
curl -sk -D /tmp/r_headers -X POST "https://${MCP_HOSTNAME}/mcp" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${RESTRICTED_TOKEN}" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1.0.0"}}}'

R_SESSION=$(grep -i "mcp-session-id:" /tmp/r_headers | cut -d' ' -f2 | tr -d '\r')

# Call risk_calculate_dti - should be denied (403)
RISK_CODE=$(curl -sk -o /dev/null -w '%{http_code}' -X POST "https://${MCP_HOSTNAME}/mcp" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${RESTRICTED_TOKEN}" \
    -H "mcp-session-id: ${R_SESSION}" \
    -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"risk_calculate_dti","arguments":{"monthly_income":8000,"monthly_debts":2400}}}')
```

- PASS if risk tool call returns 403 (restricted user denied access to risk tools)
- FAIL if returns 200 (authorization not enforced)
- WARN if returns 401 (authentication issue, not authorization)

#### Check 10: Virtual Server Filtering (auth mode only)

Skip if `--no-auth` was passed.

```bash
# Get mcp user token and session
TOKEN=$(curl -sk -X POST "${KEYCLOAK_ISSUER}/protocol/openid-connect/token" \
    -H "Content-Type: application/x-www-form-urlencoded" \
    -d "grant_type=password&client_id=mcp-gateway&username=mcp&password=mcp&scope=openid groups roles" | jq -r '.access_token')

curl -sk -D /tmp/v_headers -X POST "https://${MCP_HOSTNAME}/mcp" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${TOKEN}" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1.0.0"}}}'

V_SESSION=$(grep -i "mcp-session-id:" /tmp/v_headers | cut -d' ' -f2 | tr -d '\r')

# List tools with risk-analysis virtual server header
RISK_TOOLS=$(curl -sk -X POST "https://${MCP_HOSTNAME}/mcp" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "mcp-session-id: ${V_SESSION}" \
    -H "X-Mcp-Virtualserver: mcp-gateway/risk-analysis" \
    -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | jq -r '.result.tools[].name' 2>/dev/null)

RISK_TOOL_COUNT=$(echo "$RISK_TOOLS" | grep -c "risk_" || echo "0")
NON_RISK_COUNT=$(echo "$RISK_TOOLS" | grep -cv "risk_" 2>/dev/null || echo "0")
```

- PASS if RISK_TOOL_COUNT > 0 AND NON_RISK_COUNT == 0 (only risk tools returned)
- FAIL if non-risk tools appear in the risk-analysis virtual server response
- FAIL if no tools returned at all
- Check also that mcp-system namespace has the config secret: `oc get secret mcp-gateway-config -n mcp-system`


---

### Phase 3b: OpenShift-Native Auth Blind Spots (Checks 11-17)

Only on `--with-openshift-auth`. These were all developed from a live walkthrough; each one caught something real or guards a trap that silently passes other checks.

#### Check 11: Both Phase 10 policies Enforced, neither Overridden

```bash
oc get authpolicy -n mcp-gateway -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.conditions[?(@.type=="Enforced")].status}{"\t"}{.status.conditions[?(@.type=="Enforced")].reason}{"\n"}{end}'
```

- PASS if `mcp-auth-policy-openshift` and `mcp-authz-policy-openshift` are both `True`
- FAIL if either is `False` with reason `Overridden` -- a Phase 7/8 leftover is winning. Kuadrant has no `Conflicted` condition, so `Overridden` is the signal
- FAIL if `mcp-auth-policy` or `mcp-authz-policy` still exist at all

#### Check 12: Authorino can review tokens and access

```bash
AUTHORINO_NS=$(oc get authorino -A -o jsonpath='{.items[0].metadata.namespace}')
oc get sa authorino-authorino -n "$AUTHORINO_NS" -o name
oc auth can-i create tokenreviews.authentication.k8s.io --as="system:serviceaccount:${AUTHORINO_NS}:authorino-authorino" 2>/dev/null
oc auth can-i create subjectaccessreviews.authorization.k8s.io --as="system:serviceaccount:${AUTHORINO_NS}:authorino-authorino" 2>/dev/null
```

- PASS if the ServiceAccount exists and both answers are `yes`
- The SA is `authorino-authorino`, not `authorino`. The operator names it `<CR name>-authorino`
- Do NOT check for a `system:auth-delegator` binding. The Authorino operator binds `authorino-manager-k8s-auth-role` instead, so filtering on `system:auth-delegator` always comes up empty and is a false negative
- FAIL if either answer is `no`: every request then fails closed with a blanket 401 that looks like a bad token

#### Check 13: Policy audience matches the cluster

```bash
ISSUER=$(oc get authentication.config/cluster -o jsonpath='{.spec.serviceAccountIssuer}')
POLICY_AUD=$(oc get authpolicy mcp-auth-policy-openshift -n mcp-gateway -o jsonpath='{.spec.defaults.rules.authentication.openshift-users.kubernetesTokenReview.audiences[0]}')
```

- PASS if `POLICY_AUD` equals `ISSUER`, or `ISSUER` is empty and `POLICY_AUD` is `https://kubernetes.default.svc`
- An empty `serviceAccountIssuer` is normal and means the default. ROSA/HCP report a cloud STS URL, and a hardcoded audience there rejects every token with a bare 401
- FAIL on any other mismatch

#### Check 14: The SAR uses the UNPREFIXED tool name

The highest-value check here. The router strips the registration prefix before setting `x-mcp-toolname`, so RBAC must grant `greet`, not `test1_greet`. A wrong value denies everything and looks exactly like a missing binding.

```bash
oc get clusterrole mcp-tools-greet-only -o jsonpath='{.rules[0].resourceNames[*]}'
```

- PASS if it prints `greet`
- FAIL if it prints `test1_greet`

To prove it end to end rather than trust the manifest, patch in the prefixed name and confirm the call flips to 403, then restore it:

```bash
oc patch clusterrole mcp-tools-greet-only --type=json \
  -p='[{"op":"replace","path":"/rules/0/resourceNames","value":["test1_greet"]}]'
# call test1_greet with the SA token -> must become 403
oc patch clusterrole mcp-tools-greet-only --type=json \
  -p='[{"op":"replace","path":"/rules/0/resourceNames","value":["greet"]}]'
# -> must return to 200
```

- PASS only if the verdict actually flips both ways. Always restore the role

#### Check 15: RBAC is really the decider

A policy that is attached but not consulted passes every other check. Remove the binding and confirm the call fails.

```bash
oc delete clusterrolebinding mcp-tools-greet-only-agent
# call test1_greet with the SA token -> must be 403
oc apply -f manifests/10-openshift-native-auth/rbac/clusterrolebinding-sa.yaml
# -> must return to 200
```

- PASS only if 403 without the binding and 200 with it. Always re-apply the binding
- Allow ~5s after each RBAC change before calling

#### Check 16: No apostrophe in any AuthPolicy response body

The Kuadrant WASM shim renders deny responses through CEL and wraps the body in triple single quotes. An apostrophe closes that literal early, CEL fails to parse, and the shim panics, so no reply is sent: the request hangs until the Route times out and the client gets HTML `504 Gateway Time-out` instead of a JSON `403`. Authorino logs `authorized: false` correctly, so the decision was right and only the reply broke, which makes this very hard to attribute.

```bash
oc get authpolicy -n mcp-gateway -o json \
  | jq -r '.items[] | .metadata.name as $n
           | [.spec, .spec.defaults] | map(select(. != null)) | .[]
           | .rules.response // empty | tostring | select(test("'"'"'"))
           | "\($n) has an apostrophe in a response body"'
```

- PASS if nothing is printed
- FAIL for each policy that matches, and confirm with:
  `oc logs -n mcp-gateway deployment/mcp-gateway-istio --tail=50 | grep -A3 'wasm log'`
  looking for `panicked at src/kuadrant/pipeline/tasks/send_reply.rs` and `MissingOpeningQuote`
- Also treat a denied tool call returning 504 after ~30s as this bug until proven otherwise

#### Check 17: The rate limit counter is per-identity, not one global bucket

`x-mcp-verified-sub` is empty on this track, because the router derives it from a verified JWT and OpenShift tokens are opaque. A counter on it does not error, it silently collapses into one shared bucket.

```bash
oc get ratelimitpolicy mcp-gateway-ratelimit -n mcp-gateway -o jsonpath='{.spec.limits.per-user.counters[0].expression}{"\n"}'
oc get authpolicy mcp-auth-policy-openshift -n mcp-gateway -o jsonpath='{.spec.defaults.rules.response.success.filters}{"\n"}'
```

- FAIL if the counter expression mentions `x-mcp-verified-sub`
- FAIL if the counter reads `auth.identity.*` but the AuthPolicy has no `response.success.filters` block exporting it. Authorino only emits dynamic metadata it is told to, so without the export the counter is unresolvable
- PASS if the burst test in Phase 2 reported both a 429 and that a second identity kept its own budget

---

### Phase 4: Guide Content Verification

Skip this phase if `--skip-guide-content` was passed.

These checks verify that commands documented in the AsciiDoc guide pages produce the expected output.

#### Content Check 1: GatewayClass (02-gateway-setup.adoc)

The guide says `gatewayClassName: openshift-default`.

```bash
GW_CLASS=$(oc get gateway mcp-gateway -n mcp-gateway -o jsonpath='{.spec.gatewayClassName}' 2>/dev/null || echo "UNKNOWN")
```

- PASS if GW_CLASS is `openshift-default`
- FAIL if it's `istio` or anything else (guide migration incomplete)

#### Content Check 2: Gateway Listeners (02-gateway-setup.adoc)

The guide says the Gateway has two listeners: `mcp` (public) and `mcps` (internal).

```bash
LISTENERS=$(oc get gateway mcp-gateway -n mcp-gateway -o jsonpath='{range .spec.listeners[*]}{.name}{"\n"}{end}' 2>/dev/null)
```

- PASS if both `mcp` and `mcps` listeners exist
- FAIL if either is missing
- FAIL if an `http` listener exists on port 80 (leftover from Istio config)

#### Content Check 3: MCP Gateway CRDs (01-prerequisites.adoc)

```bash
CRDS=$(oc get crd --no-headers 2>/dev/null | grep -E 'mcp.*kuadrant' || echo "")
```

Expected CRDs: `mcpgatewayextensions.mcp.kuadrant.io`, `mcpserverregistrations.mcp.kuadrant.io`, `mcpvirtualservers.mcp.kuadrant.io`

- PASS for each CRD found
- FAIL for each missing CRD

#### Content Check 4: Route Namespace (02-gateway-setup.adoc)

The guide says to check routes in `gateway-system` (not `mcp-gateway`).

```bash
GW_ROUTES=$(oc get routes -n gateway-system --no-headers 2>/dev/null | grep mcp || echo "")
MCP_ROUTES=$(oc get routes -n mcp-gateway --no-headers 2>/dev/null | grep mcp || echo "")
```

- PASS if routes exist in `gateway-system`
- WARN if routes exist in `mcp-gateway` instead (guide may need updating)
- FAIL if no routes found in either namespace

#### Content Check 5: Operator CSV Status (01-prerequisites.adoc)

The guide documents the MCP Gateway operator must reach Succeeded:

```bash
MCP_CSV=$(oc get csv -n mcp-gateway --no-headers 2>/dev/null | grep mcp-gateway || echo "")
MCP_PHASE=$(echo "$MCP_CSV" | awk '{print $NF}')
```

- PASS if CSV exists and phase is Succeeded
- FAIL if CSV not found or phase is not Succeeded

#### Content Check 6: OAuth Discovery (07-authentication.adoc, auth mode only)

The guide says `curl -sk "https://${MCP_HOSTNAME}/.well-known/oauth-protected-resource"` should return the protected resource metadata.

```bash
OAUTH_DISC=$(curl -sk "https://${MCP_HOSTNAME}/.well-known/oauth-protected-resource" 2>/dev/null)
RESOURCE_NAME=$(echo "$OAUTH_DISC" | jq -r '.resource // empty' 2>/dev/null)
AUTH_SERVERS=$(echo "$OAUTH_DISC" | jq -r '.authorization_servers // empty' 2>/dev/null)
```

- PASS if response contains `resource` and `authorization_servers` fields
- PASS if `resource` value contains `https://` (not `http://`)
- FAIL if response is empty or malformed
- FAIL if `resource` uses `http://` (migration from Istio incomplete)

#### Content Check 7: Gateway Restart Command (07-authentication.adoc, auth mode only)

The guide documents restarting the gateway with:
```
oc rollout restart deployment/mcp-gateway-openshift-default -n gateway-system
```

Verify this deployment exists and the name matches what's in the guide:

```bash
DEPLOY_EXISTS=$(oc get deployment mcp-gateway-openshift-default -n gateway-system --no-headers 2>/dev/null | wc -l)
```

- PASS if deployment `mcp-gateway-openshift-default` exists in `gateway-system`
- FAIL if deployment name is different or not in that namespace


#### Content Check 8: Phase 10 discovery and OAuth limits (10-openshift-native-auth.adoc)

The page claims the gateway's own metadata is served unauthenticated, that OpenShift's RFC 8414 metadata lives on the kube-apiserver and NOT on the issuer host, and that there is no Dynamic Client Registration. Verify all three:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' "https://mcp.${CLUSTER_DOMAIN}/.well-known/oauth-protected-resource"
curl -sk "https://mcp.${CLUSTER_DOMAIN}/.well-known/oauth-protected-resource" | jq -c '{resource,authorization_servers}'

OAUTH_HOST=$(oc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}')
curl -sk -o /dev/null -w '%{http_code}\n' "https://${OAUTH_HOST}/.well-known/oauth-authorization-server"

oc get --raw '/.well-known/oauth-authorization-server' | jq -r '.issuer, has("registration_endpoint")'
```

- PASS if the protected-resource endpoint returns 200 without a token (proves the `!request.url_path.contains('/.well-known')` predicate works)
- Also assert the bypass is closed: `POST /mcp?probe=/.well-known` with no token MUST return 401. With `request.path` instead of `request.url_path` the query string matches the exclusion, the whole AuthPolicy is skipped, and an unauthenticated caller gets a session and can list every tool. FAIL on anything other than 401:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' -X POST "https://mcp.${CLUSTER_DOMAIN}/mcp?probe=/.well-known" \
  -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"p","version":"1"}}}'
```
- PASS if `authorization_servers` points at the oauth-openshift route
- PASS if the issuer host returns 404 and the kube-apiserver returns the document, with `issuer` equal to the oauth-openshift route URL. This is the RFC 8414 mismatch the page documents
- PASS if `registration_endpoint` is `false` (no DCR)
- FAIL on any difference, and update the page if OpenShift changed behaviour

#### Content Check 9: Token is opaque (10-openshift-native-auth.adoc)

```bash
oc whoami -t | cut -c1-7
oc get authentication.config/cluster -o jsonpath='{.spec.type}{"\n"}'
```

- PASS if the token starts with `sha256~` and the auth type is empty or `IntegratedOAuth`. This is the justification for `kubernetesTokenReview` over `jwt`
- WARN if the type is `OIDC`: tokens are real JWTs, so Phase 7 applies and Phase 10 is not needed. Note it in the report

#### Content Check 10: The documented 403 body (10-openshift-native-auth.adoc)

```bash
MCP_URL="https://mcp.${CLUSTER_DOMAIN}/mcp"
SA_TOKEN=$(oc create token mcp-agent -n mcp-test --audience="$MCP_TOKEN_AUDIENCE")

curl -sk -D /tmp/h-cc10 -o /dev/null -X POST "$MCP_URL" \
  -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
  -H "Authorization: Bearer $SA_TOKEN" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"cc10","version":"1"}}}'
SA_SESSION=$(grep -i 'mcp-session-id:' /tmp/h-cc10 | cut -d' ' -f2 | tr -d '\r')

curl -sk -X POST "$MCP_URL" \
  -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" \
  -H "Authorization: Bearer $SA_TOKEN" -H "mcp-session-id: $SA_SESSION" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"risk_calculate_dti","arguments":{"monthly_income":8000,"monthly_debts":2400}}}'
```

- PASS if the body is the documented JSON-RPC error with `"code": -32600`
- FAIL if HTML comes back instead, which means Check 16 (apostrophe) is firing
- FAIL if the call succeeds: `mcp-agent` must not have access to the risk server

#### Content Check 11: SelfSubjectAccessReview example (10-openshift-native-auth.adoc)

```bash
oc create -o jsonpath='{.status.allowed}{"\n"}' -f - <<'EOF'
apiVersion: authorization.k8s.io/v1
kind: SelfSubjectAccessReview
spec:
  resourceAttributes:
    group: mcp.kuadrant.io
    resource: mcp-test/risk-server
    name: calculate_dti
    verb: use
EOF
```

- PASS if it prints `true` for a user bound to `mcp-tools-full`
- This also confirms the slash in `resource` is accepted and matches by exact string compare

---

### Phase 5: Report Generation

#### Step 5a: Collect versions

```bash
MCP_GW_VERSION=$(oc get csv -n mcp-gateway --no-headers 2>/dev/null | grep mcp-gateway | awk '{print $1}' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || echo "UNKNOWN")
AUTHORINO_VERSION=$(oc get csv -n mcp-gateway --no-headers 2>/dev/null | grep authorino | awk '{print $1}' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' || echo "UNKNOWN")
KUADRANT_READY=$(oc get kuadrant -n mcp-gateway -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "UNKNOWN")
```

#### Step 5b: Print the report

Print a structured report to the user with these sections:

**Header:**
```
=== VERIFY-GUIDE REPORT (mcp-gateway-guide) ===
Date: <today's date>
Cluster: <API_URL>
Platform: <PLATFORM_TYPE> | OCP: <OCP_VERSION> | Nodes: <NODE_COUNT>
MCP GW: <version> | Authorino: <version> | Kuadrant Ready: <yes/no>
```

**Summary:**
```
Total: X checks | PASSED: Y | FAILED: Z | WARNINGS: W
```

**Phase Results Table:**
For each phase, list every individual check with PASS/FAIL/WARN status.

**Failures (if any):**
List every FAIL with its phase, check name, expected value, and actual value.

**Warnings (if any):**
List every WARN with details.

#### Step 5c: Save findings to memory

Use the `Write` tool to save findings to:
`/Users/rcarrata/.claude/projects/-Users-rcarrata-Code-MCPGateway/memory/project_mcp-gateway-verify-v<N>.md`

Determine the walkthrough number:
- If `--walkthrough-number N` was passed, use N
- Otherwise, check existing memory files and auto-increment from 1

Include:
- Frontmatter with name, description, metadata (type: project)
- Date, cluster, OCP version, platform
- Result summary
- Issues found (numbered, with severity and details)
- Positive findings
- Blind spots verified table
- Operator versions

#### Step 5d: Cleanup (optional)

Teardown is NOT run automatically. Inform the user they can run:

```bash
./scripts/teardown.sh
```

---

## Known Issues to Watch For

| Issue | Description | Status |
|-------|------------|--------|
| Gateway deploys to gateway-system | openshift-default puts the proxy deployment in gateway-system, not mcp-gateway | BY DESIGN |
| HTTPS required | OpenShift Routes provide TLS edge termination; HTTP doesn't work | BY DESIGN |
| Route in gateway-system | Routes created in gateway-system, not mcp-gateway | BY DESIGN |
| Deployment name pattern | Deployment is named `<gw-name>-<gatewayclass>`, e.g. `mcp-gateway-openshift-default` | BY DESIGN |
| OperatorGroup mode | MCP Gateway operator uses OwnNamespace; Authorino needs AllNamespaces - setup-mcp-gateway.sh recreates the OG | HANDLED |
| Kuadrant CR required | AuthPolicy won't enforce without Kuadrant CR in the namespace | HANDLED |
| mcp-system namespace | Virtual server config secret goes to mcp-system, must exist before creating MCPVirtualServer | HANDLED |
| envoyfilter-accept-header.yaml | Istio-specific, not used with openshift-default but still in the repo | KNOWN |
| Apostrophe in an AuthPolicy response body panics the Kuadrant WASM shim | The shim renders deny replies through CEL wrapped in triple single quotes. A `'` closes the literal, CEL fails to parse, the shim panics in `send_reply.rs`, no reply is sent, and the client gets HTML 504 after ~30s instead of 403. Authorino logs the correct `authorized: false`, so the decision is fine and only the reply breaks. Found on RHCL 1.4 / v0.7.1 | UPSTREAM |
| Authorino SA is `authorino-authorino` | Not `authorino`. The operator names it `<CR name>-authorino`. A ClusterRoleBinding to the wrong name applies cleanly and does nothing | BY DESIGN |
| Authorino is not bound to `system:auth-delegator` | It gets `authorino-manager-k8s-auth-role` from its operator instead, so probing for `system:auth-delegator` is a false negative | BY DESIGN |
| `oc auth can-i` cannot check tool access | Its two-arg form is `VERB TYPE/NAME`, so the slash in `mcp-test/risk-server` becomes the resource-name separator, and an unresolvable resource drops the API group. Use a raw SubjectAccessReview | BY DESIGN |
| `x-mcp-toolname` is unprefixed | RBAC must grant `greet`, not `test1_greet`. The router strips the registration prefix before setting the header | BY DESIGN |
| `serviceAccountIssuer` is often empty | That means the default `https://kubernetes.default.svc`. Derive the TokenReview audience from it with that fallback; ROSA/HCP report a cloud STS URL | BY DESIGN |

## Troubleshooting

- **`oc login` fails**: Verify the API URL includes the port (`:6443`). Try `--insecure-skip-tls-verify=true`.
- **MCP Gateway CSV stuck**: Check `oc get csv -n mcp-gateway`. May need to wait longer on constrained clusters.
- **AuthPolicy not Enforced**: Check Kuadrant CR: `oc get kuadrant -n mcp-gateway`. Check Authorino: `oc get pods -n mcp-gateway | grep authorino`.
- **verify.sh fails at Step 1**: Gateway may not be ready. Check `oc get gateway -n mcp-gateway` and `oc get deployment -n gateway-system`.
- **HTTP 000 on MCP endpoint**: Gateway pod restarting. Check `oc get pods -n gateway-system`.
- **Virtual server "not found"**: Check mcp-system namespace exists and config secret is present. Restart broker.
- **Restricted user gets 200 on risk tools**: Authorization policy not enforced on mcps listener. Check `oc get authpolicy -n mcp-gateway`.
- **Denied tool returns 504 after ~30s instead of 403** (Phase 10): apostrophe in the AuthPolicy response body, see blind-spot Check 16. Confirm with `oc logs -n mcp-gateway deployment/mcp-gateway-istio --tail=50 | grep -A3 'wasm log'`.
- **Every request returns 401 on Phase 10**: check Authorino can create TokenReviews (Check 12) and that the policy audience matches the cluster (Check 13), in that order.
- **403 on every tool you granted** (Phase 10): almost always the prefixed tool name in `resourceNames`, see Check 14. Second most likely is a RoleBinding where a ClusterRoleBinding is needed, since the review is cluster-scoped.
- **Nothing is ever rate limited on Phase 10**: the counter cannot resolve. Check the AuthPolicy exports the identity through `response.success.filters` (Check 17).
