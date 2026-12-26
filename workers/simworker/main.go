// Command simworker is an Augusta worker that simulates work: each task sleeps
// for a random duration and fails with a configurable probability. It is used
// by the deployment in deployment/k8s to exercise the scheduler cluster.
//
// The worker itself is configured through AUGUSTA_WORKER_* and the standard
// OTEL_* variables, like any Augusta worker. The simulation is configured
// through SIM_* variables, whose defaults are baked into each worker image by
// deployment/workers/Dockerfile.
package main

import (
	"context"
	"fmt"
	"log"
	"math/rand/v2"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/caarlos0/env/v11"
	"github.com/knightfall22/augusta"
	"github.com/knightfall22/augusta/internal/domain"
	"github.com/knightfall22/augusta/internal/telemetry"
)

// simConfig describes how long simulated work takes and how often it fails.
type simConfig struct {
	// Profile names the work profile, e.g. "slow". It is only reported in logs.
	Profile string `env:"PROFILE" envDefault:"default"`
	// Each task takes a uniformly random duration in [MinDuration, MaxDuration].
	MinDuration time.Duration `env:"MIN_DURATION" envDefault:"500ms"`
	MaxDuration time.Duration `env:"MAX_DURATION" envDefault:"2s"`
	// FailureRate is the probability, from 0 to 1, that a task fails.
	FailureRate float64 `env:"FAILURE_RATE" envDefault:"0.05"`
}

func (c simConfig) validate() error {
	if c.MinDuration < 0 || c.MaxDuration < c.MinDuration {
		return fmt.Errorf("SIM_MIN_DURATION (%s) must be >= 0 and <= SIM_MAX_DURATION (%s)", c.MinDuration, c.MaxDuration)
	}
	if c.FailureRate < 0 || c.FailureRate > 1 {
		return fmt.Errorf("SIM_FAILURE_RATE (%v) must be between 0 and 1", c.FailureRate)
	}
	return nil
}

// simProcessor sleeps for a random duration, then succeeds or fails at random.
type simProcessor struct {
	cfg simConfig
}

func (p simProcessor) Process(ctx context.Context, task *domain.Task) error {
	d := p.cfg.MinDuration
	if spread := p.cfg.MaxDuration - p.cfg.MinDuration; spread > 0 {
		d += rand.N(spread + 1)
	}

	timer := time.NewTimer(d)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return fmt.Errorf("task %s cancelled after starting %s of simulated work: %w", task.ID, d, ctx.Err())
	case <-timer.C:
	}

	if rand.Float64() < p.cfg.FailureRate {
		return fmt.Errorf("simulated failure of task %s after %s (profile %s)", task.ID, d, p.cfg.Profile)
	}
	return nil
}

func main() {
	ctx := context.Background()

	sim, err := env.ParseAsWithOptions[simConfig](env.Options{Prefix: "SIM_"})
	if err != nil {
		log.Fatalf("Invalid simulation configuration: %v", err)
	}
	if err := sim.validate(); err != nil {
		log.Fatalf("Invalid simulation configuration: %v", err)
	}

	opts, err := augusta.WorkerOptsFromEnv()
	if err != nil {
		log.Fatal(err)
	}
	if opts.Certs == nil {
		log.Print("WARNING: AUGUSTA_WORKER_TLS_* not set, connecting to the scheduler over plaintext gRPC")
	}

	providers, err := telemetry.Setup(ctx, "augusta-worker")
	if err != nil {
		log.Fatalf("Failed to set up telemetry: %v", err)
	}
	defer providers.Shutdown(ctx)

	opts.Processor = simProcessor{cfg: sim}
	opts.Logger = providers.LoggerProvider
	opts.TracerProvider = providers.TracerProvider

	worker, err := augusta.NewWorker(opts)
	if err != nil {
		log.Fatal(err)
	}
	if err := worker.Start(ctx); err != nil {
		log.Fatal(err)
	}
	log.Printf("Started simulated worker, profile %q, %s-%s per task, failure rate %.2f",
		sim.Profile, sim.MinDuration, sim.MaxDuration, sim.FailureRate)

	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	select {
	case <-quit:
		worker.Close()
	case <-worker.Done():
		// The worker doesn't reconnect. Exit non-zero so Kubernetes restarts
		// the container, which dials the gateway and reaches the current leader.
		log.Print("Lost the session with the scheduler, exiting so the worker is restarted")
		worker.Close()
		providers.Shutdown(ctx) // os.Exit skips deferred calls; flush telemetry first
		os.Exit(1)
	}
}
