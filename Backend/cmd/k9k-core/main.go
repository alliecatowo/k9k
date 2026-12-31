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

const usageText = `Usage: k9k-core [serve] [-h | --help]
       k9k-core --version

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

func writeUnknownArg(stderr io.Writer, arg string) {
	if strings.HasPrefix(arg, "-") {
		fmt.Fprintf(stderr, "k9k-core: unknown flag %q\n\n%s", arg, usageText)
	} else {
		fmt.Fprintf(stderr, "k9k-core: unknown command %q\n\n%s", arg, usageText)
	}
}

func writeStdout(stdout, stderr io.Writer, text string) int {
	if _, err := io.WriteString(stdout, text); err != nil {
		fmt.Fprintf(stderr, "k9k-core: write stdout: %s\n", protocol.SanitizeErrorMessage(err.Error()))
		return 1
	}
	return 0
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
			return writeStdout(stdout, stderr, usageText)
		case "--version":
			return writeStdout(stdout, stderr, versionLine())
		default:
			writeUnknownArg(stderr, args[0])
			return 2
		}
	case 2:
		if args[0] == "serve" && (args[1] == "-h" || args[1] == "--help") {
			return writeStdout(stdout, stderr, usageText)
		}
	}

	switch args[0] {
	case "serve":
		if args[1] == "-h" || args[1] == "--help" {
			fmt.Fprintf(stderr, "k9k-core: unexpected argument %q after %q\n\n%s", args[2], args[1], usageText)
		} else if strings.HasPrefix(args[1], "-") {
			fmt.Fprintf(stderr, "k9k-core: unknown flag %q for \"serve\"\n\n%s", args[1], usageText)
		} else {
			fmt.Fprintf(stderr, "k9k-core: unexpected argument %q for \"serve\"\n\n%s", args[1], usageText)
		}
	case "-h", "--help", "--version":
		fmt.Fprintf(stderr, "k9k-core: unexpected argument %q after %q\n\n%s", args[1], args[0], usageText)
	default:
		writeUnknownArg(stderr, args[0])
	}
	return 2
}

func serve() int {
	cluster, err := kube.New()
	if err != nil {
		fmt.Fprintf(os.Stderr, "k9k-core: initialize Kubernetes client: %s\n", protocol.SanitizeErrorMessage(err.Error()))
		return 1
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := api.NewServer(cluster, os.Stdin, os.Stdout).Run(ctx); err != nil {
		fmt.Fprintf(os.Stderr, "k9k-core: %s\n", protocol.SanitizeErrorMessage(err.Error()))
		return 1
	}
	return 0
}

func main() {
	if code := run(os.Args[1:], os.Stdout, os.Stderr, serve); code != 0 {
		os.Exit(code)
	}
}
