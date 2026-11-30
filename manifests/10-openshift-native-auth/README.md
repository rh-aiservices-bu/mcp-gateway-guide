# Phase 10: OpenShift-Native Auth Manifests

The Keycloak-free identity track. Authentication uses the cluster's own
TokenReview, authorization uses the cluster's own RBAC, and nothing here needs a
second identity provider.

These policies replace the Phase 7 and Phase 8 ones. They do not sit next to
them: Gateway API allows one AuthPolicy per listener, so attaching both tracks
leaves one of them non-enforced.

| File | Applied with | Purpose |
|---|---|---|
| `authorino-auth-delegator.yaml.tmpl` | `envsubst` | Fallback only. The Authorino operator normally grants this already |
| `mcpgatewayextension-oauth-openshift.yaml.tmpl` | `envsubst` | Advertises OpenShift's OAuth server in the protected-resource metadata |
| `authpolicy-authn-openshift.yaml.tmpl` | `envsubst` | TokenReview authentication on the public `mcp` listener |
| `authpolicy-authz-openshift.yaml.tmpl` | `envsubst` | SubjectAccessReview tool authorization on the internal `mcps` listener |
| `rbac/` | `oc apply -f` / `envsubst` | ClusterRoles, the agent ServiceAccount and the bindings |
| `ratelimitpolicy-per-user.yaml` | `oc apply -f` | 30 requests a minute per identity |
| `oauthclient-mcp-inspector.yaml.tmpl` | reference only | Pre-registered OAuth client, since OpenShift has no DCR |

## Why not a `jwt` authentication rule

An OpenShift OAuth access token is an opaque `sha256~...` string. It has no
header, no claims and no signature, so there is nothing for a `jwt` rule to
validate and nothing to read a `sub` or a `resource_access` claim out of. The
only component that can resolve such a token is the API server, which is exactly
what `kubernetesTokenReview` asks it to do.

That single fact drives the whole phase:

- Authentication has to be TokenReview, not `jwt`.
- Authorization cannot read claims, so it uses SubjectAccessReview against RBAC
  instead of a CEL expression over `resource_access`.
- Rate limiting cannot key on `x-mcp-verified-sub`, because the router fills
  that header from a verified JWT's `sub`.

If the cluster uses external/direct OIDC instead of the built-in OAuth server
(OpenShift 4.19+, `Authentication` CR with `type: OIDC`), tokens are real JWTs
again and the Phase 7 manifests apply as written.

## The audience

```yaml
kubernetesTokenReview:
  audiences:
    - ${MCP_TOKEN_AUDIENCE}
```

This is the API server's own audience (`--api-audiences`). One value covers both
identities the phase uses:

- `oc create token mcp-agent -n mcp-test --audience="$MCP_TOKEN_AUDIENCE"`
  mints a projected token that carries it.
- `oc whoami -t` returns an OAuth token with no audience at all, which the API
  server accepts because the audience being asked for is its own.

Derive it rather than hardcoding `https://kubernetes.default.svc`. Both the
kube-apiserver's and the oauth-apiserver's `--api-audiences` track
`.spec.serviceAccountIssuer`, which is a cloud STS URL on ROSA and HCP:

```bash
MCP_TOKEN_AUDIENCE=$(oc get authentication.config/cluster -o jsonpath='{.spec.serviceAccountIssuer}')
export MCP_TOKEN_AUDIENCE="${MCP_TOKEN_AUDIENCE:-https://kubernetes.default.svc}"
```

A mismatch fails every token with a bare `401`, user and ServiceAccount alike.
Omitting `audiences` is not a fix either: Authorino then expects the requested
service's host name among the audiences, which no OpenShift token carries.

## Authorino's permissions

Authorino needs `create` on `tokenreviews` and `subjectaccessreviews`. The
Authorino operator already grants both, through a ClusterRoleBinding named
`authorino-k8s-auth` bound to the `authorino-manager-k8s-auth-role` ClusterRole.
It is *not* bound to `system:auth-delegator`, so looking for that role name
always comes up empty and is a misleading check.

Test the permission instead:

```bash
AUTHORINO_NS=$(oc get authorino -A -o jsonpath='{.items[0].metadata.namespace}')
oc auth can-i create tokenreviews.authentication.k8s.io \
  --as=system:serviceaccount:${AUTHORINO_NS}:authorino-authorino
oc auth can-i create subjectaccessreviews.authorization.k8s.io \
  --as=system:serviceaccount:${AUTHORINO_NS}:authorino-authorino
```

The ServiceAccount is `authorino-authorino`: the operator names it
`<Authorino CR name>-authorino` and Kuadrant names the CR `authorino`, the same
pattern as the `authorino-authorino-authorization` Service that
`manifests/07-authentication/envoyfilter-auth-ssl.yaml` already points at.
`authorino-auth-delegator.yaml.tmpl` is the fallback for when the answer really
is `no`.

## How a tool call becomes an RBAC question

The router sets the headers before the Kuadrant WASM filter runs, so the
authorization rule can build a review out of them:

| SAR attribute | Expression | Example value |
|---|---|---|
| `group` | fixed | `mcp.kuadrant.io` |
| `resource` | `request.headers['x-mcp-servername']` | `mcp-test/risk-server` |
| `name` | `request.headers['x-mcp-toolname']` | `calculate_dti` |
| `verb` | fixed | `use` |

and a ClusterRole answers it:

```yaml
rules:
  - apiGroups:     [mcp.kuadrant.io]
    resources:     ["mcp-test/risk-server"]
    resourceNames: ["calculate_dti"]   # omit this line to grant every tool
    verbs:         [use]
```

`oc auth can-i` cannot ask this question, so do not use it to check. Its
two-argument form is `VERB TYPE/NAME`, so the slash becomes the resource-name
separator rather than a subresource, and for an unresolvable resource the API
group is dropped. Use a raw `SubjectAccessReview`, or `SelfSubjectAccessReview`
for your own identity.

Four details decide whether this works:

1. **The tool name is unprefixed.** The router runs
   `strings.CutPrefix(toolName, serverInfo.Prefix)` before setting
   `x-mcp-toolname`, so a client calling `risk_calculate_dti` produces the name
   `calculate_dti`. Putting the prefixed name in `resourceNames` denies every
   call, and the denial is indistinguishable from a missing binding. The Phase 6
   realm import has the same note for its Keycloak role names.
2. **The server name keeps its slash.** Kubernetes RBAC joins a request's
   resource and subresource back into one string before comparing, so a rule
   listing the whole `mcp-test/risk-server` matches exactly.
3. **The review is cluster-scoped.** There is no `namespace` in
   `resourceAttributes`, so only ClusterRoleBindings are consulted. A namespaced
   RoleBinding to the same ClusterRole grants nothing.
4. **Groups are a union, not a membership check.** When a review carries both a
   user and groups, RBAC allows if either matches, and the API server does not
   verify membership. A TokenReview for an OpenShift user returns
   `system:authenticated`, so granting `use` on `mcp.kuadrant.io` to that group
   would grant every tool to everyone who can log in.

Keeping the server in `resources` and the tool in `resourceNames` is deliberate.
RBAC has no wildcard for resource names, so "every tool on this server" is only
expressible by leaving `resourceNames` out - which would be impossible if the
tool name lived in `resources`.

## Why the authorization rule needs both `when` predicates

```yaml
when:
  - predicate: "request.headers.exists(h, h == 'x-mcp-toolname')"
  - predicate: "request.headers['x-mcp-method'] == 'tools/call'"
```

The broker sets `x-mcp-toolname` on everything it forwards, including
`initialize` and `notifications/initialized`. With only the first predicate the
policy denies session setup, and the broker wraps that 403 as
`500 Internal Server Error: failed to create session`, which sends you looking
in entirely the wrong place. With both, session setup passes and only real tool
calls are reviewed.

The predicates stay on the rule, not on a `defaults` block. At `defaults` level
they would skip the authentication rule too, and anything without an
`x-mcp-toolname` header would cross the internal listener unauthenticated.

## Why authentication is declared twice

Each listener is evaluated on its own. The policy on `mcps` repeats the
`kubernetesTokenReview` rule so that `auth.identity` is populated on the
internal hop - without it the review would be made for an anonymous user and
every call would be denied. The Phase 8 policy repeats its `jwt` rule for the
same reason.

## The rate limit counter

```yaml
# in the AuthPolicy, on the mcp listener
response:
  success:
    filters:
      "identity":
        json:
          properties:
            "username":
              expression: auth.identity.user.username
```

```yaml
# in the RateLimitPolicy
counters:
  - expression: auth.identity.username
```

Authorino emits Envoy dynamic metadata only for what a `filters` block declares,
so the rate limit phase cannot see the raw TokenReview identity. The filter name
(`identity`) and the property name (`username`) together form the path the
counter reads.

An empty counter does not raise an error, it quietly turns a per-user limit into
a single global bucket. Confirm the limit is really per identity by exhausting
one identity's budget and checking that a second one still gets its own.

`auth.identity` means two different things in those two snippets. In the
AuthPolicy it is Authorino's authorization JSON, where the TokenReview status
lives (`auth.identity.user.username`). In the RateLimitPolicy it is the Envoy
dynamic metadata the AuthPolicy emitted, whose root key is the filter name
(`auth.identity.username`). Same prefix, different namespace.

On RHCL 1.4 the `filters` block is required, not an optimisation: 1.4 moved the
WASM plugin to EnvoyFilter resources, which broke automatic passing of identity
data into the plugin context, so a counter without an explicit export fails
silently and nothing is rate limited (RHOAIENG-76586).

The limit also carries `when: [!request.url_path.contains('/.well-known')]`, because
the AuthPolicy skips authentication there and an unresolvable counter would make
discovery traffic unlimited.

## Template variables

| Variable | Where it comes from |
|---|---|
| `MCP_HOSTNAME` | `mcp.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')` |
| `MCP_USER` | `oc whoami` |
| `AUTHORINO_SA_NAMESPACE` | `oc get authorino -A -o jsonpath='{.items[0].metadata.namespace}'` - `mcp-gateway` after Phase 7, `kuadrant-system` next to OpenShift AI MaaS |
| `MCP_TOKEN_AUDIENCE` | `oc get authentication.config/cluster -o jsonpath='{.spec.serviceAccountIssuer}'`, falling back to `https://kubernetes.default.svc` |
| `OPENSHIFT_OAUTH_ISSUER` | `https://$(oc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}')` |

## Request flow

```
client ── Authorization: Bearer sha256~... ──> mcp listener (:8080)
                                                  │
                                    AuthPolicy: kubernetesTokenReview
                                    → API server resolves the token
                                    → identity = TokenReview status
                                    → filters export the username
                                    → RateLimitPolicy counts per username
                                                  │
                                              broker (ext_proc)
                                    sets x-mcp-servername, x-mcp-toolname,
                                         x-mcp-method
                                                  │
                                           mcps listener (:8080)
                                                  │
                              AuthPolicy: kubernetesSubjectAccessReview
                              → API server evaluates RBAC
                              → allowed? forward : 403 JSON-RPC error
                                                  │
                                         backend MCP server
```

Both listeners are on port 8080 - see Phase 2 for why that is a hard
requirement rather than a style choice.
