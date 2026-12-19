// k9k-core is the Kubernetes-facing companion process bundled with K9k.
// It communicates exclusively through versioned, newline-delimited JSON on
// stdin/stdout; diagnostics intentionally go to stderr.
package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"runtime/debug"
	"strings"
	"syscall"

	"github.com/k9k-app/k9k/backend/internal/api"
	"github.com/k9k-app/k9k/backend/internal/kube"
	"github.com/k9k-app/k9k/backend/internal/protocol"
)

const usageText = `Usage: k9k-core [serve] [flags]

k9k-core is the Kubernetes-facing companion process bundled with K9k.
It serves K9k's versioned newline-delimited JSON protocol over stdin/stdout.

Commands:
  serve       Run the NDJSON helper server on stdin/stdout (default)

Flags:
  -h, --help  Show this help message and exit
  --version   Print version and protocol information and exit
`

func versionLine() string {
	var rev string
	var modified bool
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, setting := range info.Settings {
			switch setting.Key {
			case "vcs.revision":
				rev = setting.Value
				if len(rev) > 12 {
					rev = rev[:12]
				}
			case "vcs.modified":
				modified = setting.Value == "true"
			}
		}
	}
	if rev != "" {
		if modified {
			rev += "-dirty"
		}
		return fmt.Sprintf("k9k-core (protocol v%d, commit %s)\n", protocol.Version, rev)
	}
	return fmt.Sprintf("k9k-core (protocol v%d)\n", protocol.Version)
}

func run(args []string, stdout, stderr io.Writer, serveFn func() int) int {
	switch len(args) {
	case 0:
		return serveFn()
	case 1:
		switch args[0] {
		case "serve":
			return serveFn()
		case "-h", "--help":
			_, _ = io.WriteString(stdout, usageText)
			return 0
		case "--version":
			_, _ = io.WriteString(stdout, versionLine())
			return 0
		default:
			if strings.HasPrefix(args[0], "-") {
				fmt.Fprintf(stderr, "k9k-core: unknown flag %q\n\n%s", args[0], usageText)
			} else {
				fmt.Fprintf(stderr, "k9k-core: unknown command %q\n\n%s", args[0], usageText)
			}
			return 2
		}
	case 2:
		if args[0] == "serve" && (args[1] == "-h" || args[1] == "--help") {
			_, _ = io.WriteString(stdout, usageText)
			return 0
		}
	}

	switch args[0] {
	case "serve":
		if strings.HasPrefix(args[1], "-") {
			fmt.Fprintf(stderr, "k9k-core: unknown flag %q for \"serve\"\n\n%s", args[1], usageText)
		} else {
			fmt.Fprintf(stderr, "k9k-core: unexpected argument %q for \"serve\"\n\n%s", args[1], usageText)
		}
	case "-h", "--help", "--version":
		fmt.Fprintf(stderr, "k9k-core: unexpected argument %q after %q\n\n%s", args[1], args[0], usageText)
	default:
		if strings.HasPrefix(args[0], "-") {
			fmt.Fprintf(stderr, "k9k-core: unknown flag %q\n\n%s", args[0], usageText)
		} else {
			fmt.Fprintf(stderr, "k9k-core: unknown command %q\n\n%s", args[0], usageText)
		}
	}
	return 2
}

func serve() int {
	cluster, err := kube.New()
	if err != nil {
		fmt.Fprintf(os.Stderr, "k9k-core: initialize Kubernetes client: %v\n", err)
		return 1
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := api.NewServer(cluster, os.Stdin, os.Stdout).Run(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "k9k-core: %v\n", err)
		return 1
	}
	return 0
}

func main() {
	if code := run(os.Args[1:], os.Stdout, os.Stderr, serve); code != 0 {
		os.Exit(code)
	}
}
