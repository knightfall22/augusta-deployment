# Builds one simulated worker image. The five images used by the deployment
# share this source and differ only in the SIM_* and AUGUSTA_WORKER_* defaults
# baked in with --build-arg; see the worker-images target in deployment/Makefile.
#
# Build from the repository root (the worker imports the augusta module):
#
#   docker build -f deployment/workers/Dockerfile \
#     --build-arg PROFILE=slow --build-arg MIN_DURATION=5s --build-arg MAX_DURATION=20s \
#     -t augusta-worker-slow:local .
#
# Local, single-platform images, so unlike the repository's Dockerfile this
# needs no BuildKit and builds for the machine's own platform.
FROM golang:1.27.5 AS build
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/worker ./deployment/workers/simworker

FROM gcr.io/distroless/static:nonroot
ARG PROFILE=default
ARG MIN_DURATION=500ms
ARG MAX_DURATION=2s
ARG FAILURE_RATE=0.05
ARG TAGS=
ARG BATCH_TASK=false
# Defaults only: the Kubernetes manifests can override any of them.
ENV SIM_PROFILE=$PROFILE \
    SIM_MIN_DURATION=$MIN_DURATION \
    SIM_MAX_DURATION=$MAX_DURATION \
    SIM_FAILURE_RATE=$FAILURE_RATE \
    AUGUSTA_WORKER_TAGS=$TAGS \
    AUGUSTA_WORKER_BATCH_TASK=$BATCH_TASK
COPY --from=build /out/worker /worker
USER nonroot:nonroot
ENTRYPOINT ["/worker"]
