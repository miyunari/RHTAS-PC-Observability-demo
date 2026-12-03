// tuf-otel: drop-in replacement for the RHTAS tuf container
// (ubi9/httpd-24) with OpenTelemetry tracing.
//
// Serves the TUF repository directory over plain HTTP with otelhttp
// server spans, continuing traces propagated by clients (e.g. the
// policy-controller webhook fetching trust material). Installed as
// /usr/local/bin/run-httpd — the name the RHTAS operator's tuf startup
// script execs.
//
// Configuration (env):
//
//	TUF_SERVE_DIR              directory to serve (default /var/www/html)
//	TUF_LISTEN                 listen address (default :8080)
//	OTEL_EXPORTER_OTLP_ENDPOINT OTLP gRPC collector endpoint, e.g.
//	                           http://tracing-collector.ns.svc:4317
//	                           (tracing disabled when unset)
//	OTEL_SERVICE_NAME          service name for spans (default "tuf")
package main

import (
	"context"
	"errors"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.26.0"
)

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// hostPort strips an http(s):// scheme from the OTLP endpoint env var:
// otlptracegrpc wants host:port.
func hostPort(endpoint string) string {
	for _, p := range []string{"http://", "https://"} {
		if strings.HasPrefix(endpoint, p) {
			return strings.TrimPrefix(endpoint, p)
		}
	}
	return endpoint
}

func initTracing(ctx context.Context) (shutdown func(context.Context) error, ok bool) {
	endpoint := os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT")
	if endpoint == "" {
		return nil, false
	}
	// The in-cluster collector is plain gRPC; https endpoints would need TLS.
	exporter, err := otlptracegrpc.New(ctx,
		otlptracegrpc.WithEndpoint(hostPort(endpoint)),
		otlptracegrpc.WithInsecure(),
	)
	if err != nil {
		log.Printf("tuf-otel: OTLP exporter init failed, tracing disabled: %v", err)
		return nil, false
	}
	serviceName := env("OTEL_SERVICE_NAME", "tuf")
	tp := sdktrace.NewTracerProvider(
		sdktrace.WithBatcher(exporter),
		sdktrace.WithResource(resource.NewWithAttributes(
			semconv.SchemaURL,
			semconv.ServiceName(serviceName),
		)),
	)
	otel.SetTracerProvider(tp)
	// TraceContext propagation is what makes client spans (webhook) and
	// server spans (this server) join into one trace.
	otel.SetTextMapPropagator(propagation.NewCompositeTextMapPropagator(
		propagation.TraceContext{},
		propagation.Baggage{},
	))
	return tp.Shutdown, true
}

func main() {
	dir := env("TUF_SERVE_DIR", "/var/www/html")
	addr := env("TUF_LISTEN", ":8080")

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	shutdown, traced := initTracing(ctx)
	if !traced {
		log.Printf("tuf-otel: OTEL_EXPORTER_OTLP_ENDPOINT not set, serving without tracing")
	}

	mux := http.NewServeMux()
	mux.Handle("/", http.FileServer(http.Dir(dir)))

	var handler http.Handler = mux
	if traced {
		handler = otelhttp.NewHandler(mux, "tuf",
			// Skip spans for kubelet liveness/readiness probes — they
			// flood the tuf service with parentless traces every 10 s
			// and bury the interesting (client-propagated) ones.
			otelhttp.WithFilter(func(r *http.Request) bool {
				return !strings.HasPrefix(r.UserAgent(), "kube-probe/")
			}),
		)
	}

	server := &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		log.Printf("tuf-otel: serving %s on %s (tracing: %v)", dir, addr, traced)
		errCh <- server.ListenAndServe()
	}()

	select {
	case err := <-errCh:
		if !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("tuf-otel: server error: %v", err)
		}
	case <-ctx.Done():
		// Graceful shutdown so the batch span processor flushes
		// pending spans to the collector.
		shCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = server.Shutdown(shCtx)
		if shutdown != nil {
			if err := shutdown(shCtx); err != nil {
				log.Printf("tuf-otel: tracer shutdown: %v", err)
			}
		}
	}
}
