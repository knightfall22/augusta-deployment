# Augusta deployment guide (kind + Cilium)

How the Augusta deployment in `deployment/` is put together, what has to change
before it fully works, how to run it, and how TLS could be added with
cert-manager or with Cilium's own features.

## 1. The shape of it

```
            namespace: augusta-workers                     namespace: augusta
 ┌──────────────────────────────────────┐   ┌───────────────────────────────────────────────────┐
 │ worker-quick   worker-steady         │   │   Gateway "augusta" (Cilium Envoy)                │
 │ worker-slow    worker-flaky          │   │   Service cilium-gateway-augusta (LB 172.18.255.x)│
 │ worker-batch                         │   │                                                   │
 │                                      │   │   :50051 TLSRoute  ──► svc augusta-scheduler-leader│
 │  dial cilium-gateway-augusta         │──►│                        (only the pod labeled      │
 │       .augusta.svc:50051             │   │                         augusta.io/leader=true)   │
 └──────────────────────────────────────┘   │   :80    HTTPRoute ──► /tasks  svc augusta-scheduler│
                                            │                        /leader svc ...-leader      │
                                            │                                                   │
                                            │   StatefulSet augusta-scheduler ×3                │
                                            │     scheduler-0  scheduler-1  scheduler-2         │
                                            │     each + leader-labeler sidecar                 │
                                            │   Deployment augusta-kms                          │
                                            └───────────────────────────────────────────────────┘
                                                              │ your MongoDB URI (configs/mongo.env)
                                                              ▼
                                                     MongoDB replica set (yours, outside this deployment)
                                                              │ OTLP/HTTP :4318
                                            ┌───────────────────────────────────────────────────┐
                                            │ namespace: observability (deployment/observability)│
                                            │   otel-collector → tempo / prometheus / loki      │
                                            └───────────────────────────────────────────────────┘
```

Three namespaces: `augusta` (control plane), `augusta-workers`, and
`observability`. The observability stack lives in `deployment/observability`,
a copy of the augusta-observability repo without its git history. The apps
send OTLP to `http://otel-collector.observability.svc.cluster.local:4318`.
MongoDB is not deployed here: the schedulers and KMS use the URIs you put in
`k8s/configs/mongo.env`.

### Files

| Path | What |
|---|---|
| `Makefile` | `prereqs`, `worker-images`, `kind-load`, `deploy`, `undeploy`, `leader` |
| `workers/simworker/main.go` | The simulated worker: sleeps a random time per task, fails at a set rate |
| `workers/Dockerfile` | One source, five images via build args |
| `k8s/kustomization.yaml` | Entry point: `kubectl apply -k deployment/k8s` |
| `k8s/namespaces.yaml` | `augusta`, `augusta-workers` |
| `k8s/configs/*.env` | OTel, scheduler, KMS, worker settings |
| `k8s/configs/mongo.env.example` | Template for `mongo.env` (gitignored): your Mongo URIs, which become the `augusta-mongo` Secret |
| `k8s/scheduler/` | Scheduler StatefulSet, 3 Services, PDB, leader-labeler script + RBAC |
| `k8s/kms/kms.yaml` | KMS Deployment + ClusterIP Service |
| `k8s/gateway/gateway.yaml` | Gateway, TLSRoute, HTTPRoute |
| `k8s/gateway/lb-ipam.yaml` | Cilium LB IP pool + L2 announcement for the gateway |
| `k8s/policies/control-plane.yaml` | CiliumNetworkPolicies |
| `k8s/workers/workers.yaml` | Five worker Deployments |

### The five workers

| Image | Task duration | Failure rate | Why |
|---|---|---|---|
| `augusta-worker-quick:local` | 50–300 ms | 2% | High throughput |
| `augusta-worker-steady:local` | 1–3 s | 5% | Baseline |
| `augusta-worker-slow:local` | 5–20 s | 5% | Long tasks: exercises active-task heartbeats and lease extension |
| `augusta-worker-flaky:local` | 0.5–5 s | 30% | Exercises retries and backoff |
| `augusta-worker-batch:local` | 0.2–2 s | 5% | `AUGUSTA_WORKER_BATCH_TASK=true`: batched results |

The defaults are baked into each image as `SIM_*` env vars. Any of them can be
overridden in `k8s/workers/workers.yaml` without rebuilding. The scheduler
picks workers round-robin and ignores tags, so every worker gets the same share
of tasks; the profiles differ only in how they handle them.

## 2. How "only the leader serves workers" works

### Why it needs doing at all

Every scheduler runs a gRPC server and accepts worker streams. Followers even
register the worker and send back an ack. But only the leader runs the
dispatcher, so a worker connected to a follower sits idle and never gets a task.
The gateway therefore has to send worker streams to the leader and nowhere else.

### The mechanism: a label, not readiness

```
scheduler pod ──► leader-labeler sidecar polls GET 127.0.0.1:8080/leader every 2s
                    200 → label augusta.io/leader=true
                    503 → label augusta.io/leader=false
Service augusta-scheduler-leader selects augusta.io/leader=true
TLSRoute → augusta-scheduler-leader:50051
```

This is the pattern Vault and Patroni use: the active node labels itself, and a
Service selects on the label.

The obvious alternative is to make the readiness probe `/leader`, which I
rejected. Followers would then never be Ready, so:

- a StatefulSet rolling update stalls, because it waits for each pod to become Ready;
- the task API, which every node should serve, loses two of its three backends;
- `kubectl get` reports 1/3 ready forever, and PDBs mean nothing.

With the label, readiness keeps meaning "this pod is healthy", and leadership is
a separate fact that the router can see.

The sidecar is a native sidecar: an `initContainer` with `restartPolicy: Always`,
running `curlimages/curl` and a 40-line shell script. RBAC lets it `get`/`patch`
only the three scheduler pods by name.

### Why a StatefulSet

`AUGUSTA_SCHEDULER_ID` is set to the pod name, and that ID is written to the
lease document in Mongo. Pod names in a StatefulSet are stable, so a leader
whose container restarts comes back as `augusta-scheduler-0`, matches
`candidate_id` in the CAS update, and reclaims its lease at once. With random
IDs it would have to wait for the lease to expire. Stable names also make logs
and traces readable.

### Failover timeline

With `AUGUSTA_SCHEDULER_LEASE_DURATION=15s`, the elector tries to renew every
7–14 s (a random 50–100% of the lease):

1. The leader pod dies. Its endpoint leaves the leader Service immediately, and
   its streams break.
2. On shutdown the elector deletes its lease, so if the pod was stopped cleanly a
   follower takes over at its next tick (up to about 14 s). After a crash, the lease has to
   expire first (up to 15 s more).
3. The new leader's sidecar sees `/leader` return 200 within 2 s and labels the pod.
4. New streams through the gateway reach the new leader.

Step 4 needs the worker to dial again, which it currently doesn't; see §3.2.

## 3. What must change before gRPC routing works

Everything except worker → leader routing works with the given images
(`sha-d55a8a9`): KMS, the three schedulers, leader election, the task
API through the gateway, and telemetry. These are the gaps, in priority order.

### 3.1 BLOCKER: `/leader` and `/healthz` are not routed (scheduler code)

`scheduler_server.go` defines `HTTPLeaderProbe` and `HTTPHealthCheck`, but
`initRouter` never registers them, and `Start` wraps the whole router in API-key
auth. So in the current image:

- `GET /leader` returns 401, the sidecar labels every pod `false`, the leader
  Service has no endpoints, and the gateway answers 503;
- the workers' `wait-for-leader` init container waits forever, which is
  better than connecting and hanging.

The fix registers both routes on an outer mux in front of auth:

```go
func (s *SchedulerServer) Start() error {
	s.initRouter()

	// Probes bypass API-key auth: the kubelet, the leader-labeler sidecar and
	// load balancers can't hold a key.
	root := http.NewServeMux()
	root.HandleFunc("GET /healthz", s.HTTPHealthCheck)
	root.HandleFunc("GET /leader", s.HTTPLeaderProbe)
	root.Handle("/", s.Authentication(s.Router))

	s.srv = &http.Server{
		Addr: s.Address,
		Handler: otelhttp.NewHandler(root, "augusta-scheduler-server",
			// The sidecar calls /leader every 2s on each pod; don't trace that.
			otelhttp.WithFilter(func(r *http.Request) bool {
				return r.URL.Path != "/leader" && r.URL.Path != "/healthz"
			})),
	}
	...
```

Also drop the `Infof` calls in `HTTPLeaderProbe` to `Debugf`. Otherwise Loki gets
about 1.5 "is (not) the leader" lines per second.

After a new image is pushed: update the tag in `k8s/scheduler/scheduler.yaml`,
and change the scheduler's `readinessProbe` from `tcpSocket` to
`httpGet: {path: /healthz, port: http}`.

### 3.2 Failover: workers and lost streams

**Done (worker side).** `Worker.Start` opens one stream and never reconnects.
Before the fix, when that stream ended the worker's goroutines returned but the
process kept waiting for SIGTERM, a zombie that Kubernetes thought was healthy.
`Worker.Done()` (in `worker.go`) now returns a channel that closes when the
session ends: the stream ended or dropped, a heartbeat couldn't be sent, or
`Close` was called. `simworker/main.go` and `cmd/worker/main.go` exit with
status 1 on it, so the kubelet restarts the container and it dials the gateway
again. Covered by `TestWorkerDoneWhenLeaderStops` in `worker_test.go`.

Expect this after a failover:

- Init containers don't re-run when a container restarts, so a worker that
  restarts before the new leader is labelled finds no leader, exits again,
  and goes into CrashLoopBackOff (10s, 20s, 40s … capped at 5 min). It
  recovers by itself, but the wait can grow to minutes, and `kubectl get pods`
  shows restarts. That is normal here.
- A task in progress when the stream drops dies with the process. The
  scheduler's reaper re-queues it once its lease expires.

The fuller fix is a reconnect loop with jittered backoff inside `Worker`. It
recovers in seconds, keeps in-flight tasks, and needs no restarts. It is more
work, because `w.stream` is shared without a lock by several goroutines.

**Still open (scheduler side).** If the leader loses its lease without dying
(a Mongo blip, a long GC pause), its worker streams stay open to what is now a
follower. Nothing breaks, so `Done()` never fires, and those workers go idle.
Envoy doesn't close existing streams when an endpoint leaves the Service. The
fix is for the scheduler to close the worker sessions it holds when its
dispatcher stops on losing leadership; `Done()` then moves the workers to the
new leader.

### 3.3 VERIFY: Envoy's 15 s route timeout vs. a never-ending stream

Envoy's default route timeout is 15 s, measured over the whole request. A
worker's `ConnectSession` stream is meant to last forever. GRPCRoute has no
`timeouts` field, and I couldn't confirm from Cilium's docs whether its
translation disables the timeout for GRPCRoute. Once 3.1 is in, check it:

```sh
kubectl -n augusta-workers logs deploy/augusta-worker-steady -f | grep -i -E "stream|receive"
```

If the stream drops roughly 15 s after connecting, there are two fallbacks:

- Replace the GRPCRoute with an HTTPRoute on the same listener. gRPC is HTTP/2,
  and HTTPRoute can turn the timeout off:

  ```yaml
  apiVersion: gateway.networking.k8s.io/v1
  kind: HTTPRoute
  metadata: {name: augusta-workers, namespace: augusta}
  spec:
    parentRefs: [{name: augusta, sectionName: grpc}]   # listener must also allow kind HTTPRoute
    rules:
      - matches: [{path: {type: PathPrefix, value: /augusta.v1.SchedulerService/}}]
        timeouts: {request: "0s"}                          # 0 = no timeout
        backendRefs: [{name: augusta-scheduler-leader, port: 50051}]
  ```

- TLS passthrough with a TLSRoute (§6.4). It is plain TCP proxying, which has no
  request timeout.

### 3.4 NOTE: the lease renewal margin can be as small as 1 s (elector)

`NewElector` renews after `d/2 + rand(d - d/2)` whole seconds. With a 15 s lease
that is 7–14 s, so the worst case leaves 1 s of slack, and that is true for any
lease length. A slow Mongo write or a GC pause can let the lease expire while the
leader still thinks it holds it. Renewing at a fixed third of the lease, plus a
little jitter, is the usual choice. This doesn't block the deployment.

### 3.5 NOTE: `Processor` exposes an internal type (library API)

`Processor.Process(ctx, *domain.Task)` uses `internal/domain`, which only code
inside the augusta module can import. That is why the simulated worker lives in
this repository (`deployment/workers/simworker`), and why the "copy this
Dockerfile into your project" advice in `cmd/worker/Dockerfile` can't work for
an outside project yet.

## 4. Prerequisite: Cilium's gateway controller is off

`kubectl get gatewayclass cilium` shows `Accepted: Unknown, Waiting for
controller`. The cilium-operator log says why:

```
Required GatewayAPI resources are not found ...
  tlsroutes.gateway.networking.k8s.io not found
  CRD referencegrants.gateway.networking.k8s.io does not have version v1
  backendtlspolicies.gateway.networking.k8s.io not found
```

The cluster has Gateway API **v1.3.0** CRDs, and Cilium **1.20.1** needs
**v1.5.x** (TLSRoute and ReferenceGrant at v1, plus BackendTLSPolicy). The
operator checks only at startup, so after installing the CRDs it has to be
restarted:

```sh
make -C deployment prereqs
# = kubectl apply --server-side -f .../gateway-api/releases/download/v1.5.1/standard-install.yaml
#   kubectl -n kube-system rollout restart deployment/cilium-operator
#   kubectl wait --for=condition=Accepted gatewayclass/cilium
```

No Gateways or routes exist in the cluster today, so upgrading the CRDs can't
break anything that's running.

### LoadBalancer IP

Cilium exposes the Gateway as a `LoadBalancer` Service named
`cilium-gateway-augusta`. `gateway/lb-ipam.yaml` gives it an address from
`172.18.255.200–209`, part of the kind Docker network, and has Cilium answer ARP
for it (L2 announcements are already on). Both objects are cluster-scoped but
select only this gateway's Service.

The workers don't depend on this: they use the Service's ClusterIP through DNS.
The LB IP is only for reaching the gateway from your machine:
`curl http://172.18.255.200/leader`.

## 5. Running it

```sh
# once per cluster
make -C deployment prereqs

# your MongoDB URIs (the file is gitignored)
cp deployment/k8s/configs/mongo.env.example deployment/k8s/configs/mongo.env
$EDITOR deployment/k8s/configs/mongo.env

# observability is applied first by `make deploy`; on its own:
make -C deployment deploy-observability

# workers
make -C deployment worker-images kind-load

# everything else
make -C deployment deploy

# watch
kubectl -n augusta get pods -w
make -C deployment leader            # shows the augusta.io/leader column
kubectl -n augusta get gateway augusta
kubectl -n augusta get svc cilium-gateway-augusta
```

The workers wait in `wait-for-leader` until a scheduler is elected.

Your MongoDB has to be:

- **A replica set**, Atlas, or a sharded cluster. Not a standalone `mongod`,
  because the task store uses transactions. A single-member replica set
  (`mongod --replSet rs0` + `rs.initiate()`) is enough.
- **Reachable from the pods.** `localhost` in the URI means the pod itself. For
  a MongoDB on your machine outside kind, use the host's IP on the kind Docker
  network (usually `172.18.0.1`) and bind `mongod` to it. A replica set
  advertises its members by the names in its config, and drivers connect to
  those, so the advertised hostnames must resolve from inside the pods too.
  Otherwise add `directConnection=true` to the URI.

Egress isn't restricted, so no network policy change is needed for wherever it
lives.

### Create an API key and send tasks

The task API requires a key from KMS. KMS isn't on the gateway because its
`/keys` endpoints are unauthenticated:

```sh
kubectl -n augusta port-forward svc/augusta-kms 8029 &
KEY=$(curl -s localhost:8029/keys -d '{"name":"local","ttl_seconds":86400}' | jq -r .data.key)

GW=$(kubectl -n augusta get svc cilium-gateway-augusta -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
curl -s http://$GW/tasks -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" \
  -d '{"name":"hello","task_type":"sim","command":{"note":"opaque to the scheduler"},"schedule":"PT5S","reoccurrence":-1,"retries":3}'
```

`scripts/traffic` posts to `localhost:8080` without a key. Point it at
`http://$GW/tasks` and add the header, or port-forward `svc/augusta-scheduler
8080` and run the scheduler with `AUGUSTA_SCHEDULER_API_AUTH=false`.

### Try a failover

Once §3.1 and §3.2 are in:

```sh
make -C deployment leader                                      # say scheduler-1 leads
kubectl -n augusta delete pod augusta-scheduler-1
watch make -C deployment leader                                # another takes over within ~15s
kubectl -n augusta-workers get pods                            # workers restart, reconnect
```

In Grafana, active workers should dip to 0 and come back on the new leader's
`service.instance.id`.

## 6. TLS: cert-manager, and what Cilium offers instead

Worker gRPC uses Augusta's own mTLS, passed through the gateway untouched
(§6.4). The certificates come from `make -C deployment certs`, which signs them
with the CA from `make gencert`. They last one year: run it again and redeploy
to renew. cert-manager and Cilium's encryption, below, are options that aren't
applied.

### 6.1 What Augusta's mTLS needs

The scheduler and the worker read three PEM files each:

| | Scheduler | Worker |
|---|---|---|
| own cert | `AUGUSTA_SCHEDULER_TLS_CERT_FILE` (server cert) | `AUGUSTA_WORKER_TLS_CERT_FILE` (client cert) |
| own key | `..._TLS_KEY_FILE` | `..._TLS_KEY_FILE` |
| CA to trust | `..._TLS_CA_FILE` (verifies workers) | `..._TLS_CA_FILE` (verifies scheduler) |
| name check | — | `AUGUSTA_WORKER_TLS_SERVER_NAME` |

The scheduler uses `RequireAndVerifyClientCert`: a worker without a cert signed
by the CA can't connect. Locally, `make gencert` creates these with cfssl
(`certs/*.json`). In Kubernetes, something has to create them, store them in
Secrets, and renew them. That is cert-manager's job.

### 6.2 cert-manager in five minutes

cert-manager is a controller, installed with Helm, that turns "I want a
certificate" objects into Secrets containing a key and a signed cert, and renews
them before they expire. Three resource kinds matter:

- **Issuer / ClusterIssuer** says who signs. An Issuer works in one namespace; a
  ClusterIssuer works for all of them. Types include `selfSigned`, `ca` (sign
  with a CA whose key is in a Secret), `acme` (Let's Encrypt, for public names),
  and `vault`.
- **Certificate** says what you want: DNS names, client and/or server usage,
  lifetime, and which Secret to write. cert-manager generates the key, gets it
  signed, and writes a `kubernetes.io/tls` Secret with `tls.crt`, `tls.key` and
  `ca.crt`.
- **CertificateRequest** is created by cert-manager for each signing. You
  rarely touch it, but it's where to look when issuance is stuck
  (`kubectl describe certificaterequest`).

A private CA, which is what `make gencert` builds, takes three steps. You
bootstrap a CA, then issue from it:

```yaml
# 1. An issuer that self-signs, used only to create the CA.
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: selfsigned}
spec: {selfSigned: {}}
---
# 2. The CA itself: a self-signed cert with isCA. Its Secret holds the CA key.
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: augusta-ca, namespace: cert-manager}
spec:
  isCA: true
  commonName: augusta-ca
  secretName: augusta-ca
  duration: 87600h            # 10 years
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {kind: ClusterIssuer, name: selfsigned}
---
# 3. An issuer that signs with that CA. A ClusterIssuer reads its Secret from
#    the cert-manager namespace.
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: augusta-ca}
spec: {ca: {secretName: augusta-ca}}
```

Then one Certificate per side:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: augusta-scheduler-tls, namespace: augusta}
spec:
  secretName: augusta-scheduler-tls
  duration: 2160h             # 90 days
  renewBefore: 360h           # renew 15 days early
  usages: [server auth]
  dnsNames:
    - scheduler.augusta.internal                         # the name workers check
    - cilium-gateway-augusta.augusta.svc.cluster.local
  issuerRef: {kind: ClusterIssuer, name: augusta-ca}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: augusta-worker-tls, namespace: augusta-workers}
spec:
  secretName: augusta-worker-tls
  duration: 2160h
  renewBefore: 360h
  usages: [client auth]
  commonName: augusta-worker
  issuerRef: {kind: ClusterIssuer, name: augusta-ca}
```

Mount each Secret and point the env vars at the files:

```yaml
env:
  - {name: AUGUSTA_SCHEDULER_TLS_CERT_FILE, value: /certs/tls.crt}
  - {name: AUGUSTA_SCHEDULER_TLS_KEY_FILE,  value: /certs/tls.key}
  - {name: AUGUSTA_SCHEDULER_TLS_CA_FILE,   value: /certs/ca.crt}
volumeMounts: [{name: tls, mountPath: /certs, readOnly: true}]
volumes: [{name: tls, secret: {secretName: augusta-scheduler-tls}}]
```

One gotcha: when cert-manager renews, the Secret changes and the mounted files
update within about a minute. But Augusta reads the files once at startup
(`tls.LoadX509KeyPair` in `config/tls.go`), so the pods keep the old cert until
they restart. Either restart on change, for example with stakater/Reloader
watching the Secret, or have Augusta load certs through
`tls.Config.GetCertificate` / `GetClientCertificate` so each handshake reads the
current files.

Install:
`helm install cert-manager oci://quay.io/jetstack/charts/cert-manager -n cert-manager --create-namespace --set crds.enabled=true`.

### 6.3 Is there a "Cilium cert-manager"?

Not exactly. Cilium doesn't issue certificates for your applications. Two
Cilium features cover much of the same ground at a different layer, with no
change to the app:

**Transparent encryption (WireGuard or IPsec).** The Cilium agents encrypt all
pod-to-pod traffic that crosses nodes, in the datapath. There are no
certificates to manage; each node has a WireGuard key, rotated by Cilium.
Augusta keeps speaking plaintext gRPC, but the packets between nodes are
encrypted. Limits: traffic between two pods on the same node isn't encrypted
(it never leaves the node), and it proves nothing about which workload is
talking. To turn it on:

```sh
helm upgrade cilium cilium/cilium -n kube-system --version 1.20.1 --reuse-values \
  --set encryption.enabled=true --set encryption.type=wireguard
kubectl -n kube-system rollout restart ds/cilium
cilium encryption status
```

**Mutual authentication (SPIFFE/SPIRE).** Cilium runs a SPIRE server, and every
Cilium identity (pods with the same labels) gets a SPIFFE certificate. A network
policy rule with `authentication: {mode: required}` makes the two agents
authenticate each other with those certificates before any traffic is allowed.
SPIRE issues and rotates the certificates. The app never sees them and keeps
speaking plaintext, so pair it with WireGuard for encryption. It has been beta
for several releases; check the current Cilium docs before relying on it.

In short:

| | cert-manager + Augusta mTLS | Cilium WireGuard | Cilium mutual auth |
|---|---|---|---|
| Who encrypts | the app (TLS) | the kernel (datapath) | — (pair with WireGuard) |
| Identity checked | worker cert, by the scheduler | none | Cilium identity, by the agents |
| App changes | env vars + mounts (+ reload on renewal) | none | none |
| Works outside the cluster | yes | no | no |
| Maturity | stable | stable | beta |

### 6.4 How TLS would fit the gateway

The gateway sits between workers and schedulers, so it matters where TLS ends:

- **Terminate at the gateway** (HTTPS listener + GRPCRoute). The worker's TLS
  session ends at Envoy, and Envoy opens a new connection to the scheduler. The
  scheduler never sees the worker's client cert, so `RequireAndVerifyClientCert`
  breaks, unless the gateway presents its own client cert to the backend
  (BackendTLSPolicy plus Gateway backend client certificates). Then the scheduler
  only authenticates the gateway, not each worker.
- **Pass through** (TLS listener in `Passthrough` mode + TLSRoute). Envoy reads
  only the SNI to choose a route, then forwards the encrypted bytes. The worker
  and the scheduler do mTLS end to end, exactly as with `make gencert` locally.
  This also removes the 15 s route-timeout question (§3.3), because it is plain
  TCP proxying.

Passthrough fits Augusta best, and is what `k8s/gateway/gateway.yaml` does:

```yaml
# Gateway listener
- name: grpc-tls
  protocol: TLS
  port: 50051
  hostname: scheduler.augusta.internal
  tls: {mode: Passthrough}
  allowedRoutes: {kinds: [{kind: TLSRoute}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: TLSRoute
metadata: {name: augusta-workers, namespace: augusta}
spec:
  parentRefs: [{name: augusta, sectionName: grpc-tls}]
  hostnames: [scheduler.augusta.internal]
  rules:
    - backendRefs: [{name: augusta-scheduler-leader, port: 50051}]
```

Workers keep dialing `cilium-gateway-augusta.augusta.svc.cluster.local:50051`
and set `AUGUSTA_WORKER_TLS_SERVER_NAME=scheduler.augusta.internal`. gRPC sends
that as SNI, which matches the route, and checks it against the server cert's
DNS names. The leader Service's grpc port has no `appProtocol`, since Envoy
doesn't speak HTTP to it.

**My recommendation for this cluster:**

1. Now: mTLS with passthrough and certificates from `make certs`.
2. Next, at no app cost: turn on WireGuard.
3. When you want automatic renewal: cert-manager with the private CA above,
   writing the same Secrets. Fix cert reloading first, or schedule restarts.

## 7. Network policies (Cilium)

`policies/control-plane.yaml` holds ingress-only CiliumNetworkPolicies. Once a
pod is selected by an ingress rule, all other ingress to it is denied. Egress
stays open, so DNS, the collector, the API server and your MongoDB stay
reachable.

| Pod | Allowed in |
|---|---|
| schedulers | `:50051` and `:8080` from the **`ingress` entity** (the gateway's Envoy); `:8080` from pods in `augusta` |
| kms | `:8029` from pods in `augusta` |

`ingress` and `host` are Cilium's reserved identities. Traffic leaving the
gateway's Envoy toward a backend carries `ingress`. Kubelet probes and `kubectl
port-forward` arrive as `host`, which Cilium allows by default. Because workers
in `augusta-workers` are neither, the first rule means **a worker can reach a
scheduler only through the gateway**. That is enforced, not just a convention.

Debugging drops:

```sh
hubble observe --namespace augusta --verdict DROPPED -f
hubble observe --namespace augusta-workers --to-namespace augusta -f
```

## 8. OpenTelemetry settings

`configs/otel.env` is loaded into the scheduler and all workers with `envFrom`.
Everything in it is read by the Go SDK except two variables. These are marked in
the file and kept only for documentation:

- `OTEL_EXPORTER_OTLP_PROTOCOL`: `internal/telemetry` always uses OTLP/HTTP.
- `OTEL_PROPAGATORS`: the propagators are set in code.

`OTEL_EXPORTER_OTLP_HEADERS` is commented out because the Go SDK logs an error
when it is set but empty.

Per-pod values are set in each container's `env`, because `$(VAR)` expansion
only works there and not in `envFrom`:

- `OTEL_SERVICE_NAME`: `augusta-scheduler` / `augusta-worker`, matching the
  binaries' defaults, so existing dashboards still match.
- `OTEL_RESOURCE_ATTRIBUTES`: `service.instance.id` (the pod name, which is also
  the scheduler ID and worker ID, so logs, traces and the lease line up),
  `service.version`, `deployment.environment.name=kind`, `k8s.namespace.name`,
  `k8s.pod.name`, `k8s.pod.uid`, `k8s.node.name`,
  `k8s.statefulset.name`/`k8s.deployment.name`, `k8s.container.name`, and for
  workers `augusta.worker.profile`.

The KMS binary doesn't set up OpenTelemetry, so it gets none of these.

## 9. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Gateway `Accepted: Unknown` | §4: CRDs too old, or the operator wasn't restarted after installing them |
| Gateway has no address | LB pool not applied, or `serviceSelector` doesn't match `io.cilium.gateway/owning-gateway: augusta` |
| Every scheduler `augusta.io/leader=false` | §3.1: `/leader` not routed in the image; or no leader yet (first election takes 7–14 s after start) |
| Workers stuck in `Init:0/1` | Same as above: the gateway's `/leader` returns 503 |
| Workers Running but no tasks processed | The leader lost its lease but kept running, so workers sit on a follower (§3.2, still open): `kubectl -n augusta-workers rollout restart deploy` |
| Worker restarts / CrashLoopBackOff after a failover | Expected: `Done()` exits the worker and it retries until a leader is labelled (§3.2) |
| `kubectl apply -k` fails: `configs/mongo.env: no such file` | Copy `mongo.env.example` to `mongo.env` (§5) |
| Scheduler or KMS CrashLoopBackOff, "Failed to connect" | MongoDB unreachable from the pods: test with `kubectl -n augusta run mongo-test --rm -it --image=mongo:8.0 -- mongosh "<uri>"` |
| Scheduler logs "Transaction numbers are only allowed on a replica set member" | Your MongoDB is a standalone; run it as a replica set (§5) |
| Schedulers start, then time out on every query | The replica set advertises a hostname the pods can't resolve (§5) |
| `container has runAsNonRoot and image has non-numeric user` | A new image without the numeric `runAsUser`; the pod specs set 65532 |
| Anything blocked | `hubble observe --verdict DROPPED` (§7) |
