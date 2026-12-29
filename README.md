# Augusta on Kubernetes

A local, multi-node Kubernetes deployment of [Augusta](https://github.com/knightfall22/augusta), my distributed task scheduler written in Go. It covers leader-aware routing, end-to-end mTLS, network isolation, and full observability.

![Grafana dashboard](observability/assets/dashboard.png)

## Architecture

```mermaid
flowchart LR
    client([Client]) -->|HTTP :80| gw
    subgraph workers[augusta-workers]
        w[5 simulated workers]
    end
    subgraph augusta[augusta]
        gw[Cilium Gateway]
        leader[Leader scheduler]
        standby[2 standby schedulers]
        kms[KMS]
    end
    subgraph obs[observability]
        otel[OTel Collector] --> stack[Prometheus, Loki, Tempo] --> grafana[Grafana]
    end
    w -->|gRPC over mTLS :50051| gw
    gw -->|TLS passthrough| leader
    gw -->|task API| leader & standby
    leader & standby & kms --> mongo[(MongoDB)]
    augusta & workers -.->|OTLP| otel
```

## Highlights

- **Leader-aware routing:** three schedulers elect a leader. A sidecar labels the leader's pod, so worker traffic always follows it, including after a failover.
- **End-to-end mTLS:** the gateway routes on the TLS server name without decrypting. Workers and schedulers verify each other's certificates directly.
- **Network isolation:** Cilium policies allow workers to reach the schedulers only through the gateway, and keep the KMS private to its namespace.
- **Observability:** metrics, logs, and traces go through OpenTelemetry to a pre-loaded Grafana dashboard, with alerts sent to Slack.
- **Realistic load:** five worker types (quick, steady, slow, flaky, batch) exercise retries, long tasks, and batching.

## Delivery and GitOps

The cluster's desired state lives in this repo as Kustomize manifests, separate from the application code:

1. A merge to `main` in [`augusta`](https://github.com/knightfall22/augusta) runs the tests, then publishes scheduler and KMS images to GHCR, tagged with the commit SHA.
2. A commit here updates the pinned image tag, so every release is traceable and can be rolled back with `git revert`.
3. `make deploy` applies the change.

Syncing is manual for now. The next step is Argo CD, to apply changes automatically and correct drift.

## Stack

Kubernetes (kind) · Cilium · Gateway API · Kustomize · OpenTelemetry · Prometheus · Loki · Tempo · Grafana · Alertmanager · MongoDB · Go

## Run it

You need Docker, `kubectl`, `cfssl`, a MongoDB replica set, and a kind cluster running Cilium 1.20 with Gateway API enabled.

```bash
git clone https://github.com/knightfall22/augusta && cd augusta
git clone https://github.com/knightfall22/augusta-deployment deployment
make gencert                 # local CA

cd deployment
cp k8s/configs/mongo.env.example k8s/configs/mongo.env    # add your MongoDB URIs
echo "<slack-webhook-url>" > observability/k8s/configs/slack-webhook.secret

make prereqs                 # Gateway API CRDs
make certs                   # scheduler and worker certificates
make worker-images kind-load # build the workers and load them into kind
make deploy
```

Run `make leader` to see which scheduler is leading. Delete that pod to watch a failover.

## Layout

| Path | Contents |
|---|---|
| [`k8s/`](k8s) | Schedulers, KMS, workers, gateway, and network policies |
| [`observability/`](observability) | Telemetry stack, dashboard, and alerts |
| [`workers/`](workers) | Simulated worker and its Dockerfile |
| [`deployment_guide.md`](deployment_guide.md) | Design decisions and details |
