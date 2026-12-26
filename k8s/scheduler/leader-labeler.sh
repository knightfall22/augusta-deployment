#!/bin/sh
# Runs as a sidecar in each scheduler pod. Every INTERVAL seconds it asks the
# scheduler next to it whether it holds the lease (GET /leader answers 200 only
# on the leader) and writes the answer to this pod's augusta.io/leader label.
# The augusta-scheduler-leader Service selects augusta.io/leader=true, so the
# gateway only ever sends worker streams to the leader.
#
# Needs POD_NAME and POD_NAMESPACE (downward API), and RBAC to patch this pod.
set -u

INTERVAL="${INTERVAL:-2}"
PROBE_URL="${PROBE_URL:-http://127.0.0.1:8080/leader}"
# Schedulers built before the stateTransition lock fix answer /leader only at
# the elector's next tick, up to 14s with a 15s lease. A shorter timeout makes
# the label flap, and the gateway with it.
PROBE_TIMEOUT="${PROBE_TIMEOUT:-20}"
SA=/var/run/secrets/kubernetes.io/serviceaccount
API="https://kubernetes.default.svc/api/v1/namespaces/${POD_NAMESPACE}/pods/${POD_NAME}"

current=""
while true; do
  if curl -fsS -o /dev/null --max-time "$PROBE_TIMEOUT" "$PROBE_URL" 2>/dev/null; then
    want=true
  else
    want=false
  fi

  if [ "$want" != "$current" ]; then
    # Re-read the token each time: the kubelet rotates it on disk.
    if curl -fsS -o /dev/null --max-time 5 \
      --cacert "$SA/ca.crt" \
      -H "Authorization: Bearer $(cat "$SA/token")" \
      -H "Content-Type: application/merge-patch+json" \
      -X PATCH "$API" \
      -d "{\"metadata\":{\"labels\":{\"augusta.io/leader\":\"$want\"}}}"; then
      echo "Set label augusta.io/leader=$want on Pod $POD_NAME"
      current="$want"
    else
      echo "Could not patch label on Pod $POD_NAME, retrying" >&2
    fi
  fi

  sleep "$INTERVAL"
done
