package logs

import (
	"fmt"
	"strings"
	"sync"

	"github.com/EscapeVelocityOperations/hatch-cli/internal/api"
	"github.com/EscapeVelocityOperations/hatch-cli/internal/auth"
	"github.com/EscapeVelocityOperations/hatch-cli/internal/resolve"
	"github.com/EscapeVelocityOperations/hatch-cli/internal/ui"
	"github.com/spf13/cobra"
)

// Log streams accepted by --stream.
const (
	streamStdout = "stdout"
	streamStderr = "stderr"
	streamAll    = "all"
)

var (
	lines  int
	follow bool
	build  bool
	stream = streamAll
	stderr bool
)

// Deps holds injectable dependencies for testing.
type Deps struct {
	GetToken   func() (string, error)
	StreamLogs func(token, slug string, lines int, follow bool, logType string, handler func(string)) error
}

func defaultDeps() *Deps {
	return &Deps{
		GetToken: auth.GetToken,
		StreamLogs: func(token, slug string, lines int, follow bool, logType string, handler func(string)) error {
			return api.NewClient(token).StreamLogs(slug, lines, follow, logType, handler)
		},
	}
}

var deps = defaultDeps()

// NewCmd returns the logs command.
func NewCmd() *cobra.Command {
	cmd := &cobra.Command{
		Use:   "logs [slug]",
		Short: "View egg logs",
		Long: `Stream logs from a Hatch egg. If no slug is provided, the egg is detected from the current git remote.

By default both the stdout and stderr of the container are shown (two streams,
merged as they arrive). Many apps write their whole log to stderr, so showing
stdout alone would look empty. Use --stream stdout or --stream stderr (or the
--stderr shortcut) to select a single stream.

With --stream all, --lines applies to each stream: up to twice that many lines
are shown, stdout and stderr are not ordered relative to each other.`,
		Args: cobra.MaximumNArgs(1),
		RunE: runLogs,
	}
	cmd.Flags().IntVarP(&lines, "lines", "n", 100, "number of recent log lines to show")
	cmd.Flags().BoolVarP(&follow, "follow", "f", true, "follow log output (live tail)")
	cmd.Flags().StringVar(&stream, "stream", streamAll, "container stream to show: stdout, stderr or all")
	cmd.Flags().BoolVar(&stderr, "stderr", false, "show only the container stderr (shortcut for --stream stderr)")
	cmd.Flags().BoolVar(&build, "build", false, "deprecated, kept for compatibility: shows the container stderr, NOT build logs (use --stderr)")
	return cmd
}

func runLogs(cmd *cobra.Command, args []string) error {
	token, err := deps.GetToken()
	if err != nil {
		return fmt.Errorf("checking auth: %w", err)
	}
	if token == "" {
		return fmt.Errorf("not logged in. Run 'hatch login', set HATCH_TOKEN, or use --token")
	}

	slug, err := resolveSlug(args)
	if err != nil {
		return err
	}

	streams, err := selectStreams()
	if err != nil {
		return err
	}

	switch {
	case build:
		ui.Info(fmt.Sprintf("Streaming stderr logs for %s (--build does not show build logs)...", ui.Bold(slug)))
	case len(streams) == 1:
		ui.Info(fmt.Sprintf("Streaming %s logs for %s...", streams[0], ui.Bold(slug)))
	default:
		ui.Info(fmt.Sprintf("Streaming stdout and stderr logs for %s...", ui.Bold(slug)))
	}
	fmt.Println()

	// One handler shared by all streams: lines are printed whole, never interleaved.
	var mu sync.Mutex
	handler := func(line string) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Println(line)
	}

	// Goroutines below may outlive this call (first error returns early):
	// they must not read the package-level state afterwards.
	streamLogs, tail, followLogs := deps.StreamLogs, lines, follow

	if len(streams) == 1 {
		return streamLogs(token, slug, tail, followLogs, streams[0], handler)
	}

	// stdout and stderr are separate server-side requests (the API serves one
	// stream per request): read both at once. The first error ends the command;
	// a clean end of one stream waits for the other.
	results := make(chan error, len(streams))
	for _, logType := range streams {
		go func(logType string) {
			results <- streamLogs(token, slug, tail, followLogs, logType, handler)
		}(logType)
	}
	for range streams {
		if err := <-results; err != nil {
			return err
		}
	}
	return nil
}

// selectStreams returns the log types to request for the flags in effect.
// --build is the legacy alias: the server maps type=build to the container stderr.
func selectStreams() ([]string, error) {
	choice := strings.ToLower(strings.TrimSpace(stream))
	if choice == "" {
		choice = streamAll
	}
	if choice != streamAll && choice != streamStdout && choice != streamStderr {
		return nil, fmt.Errorf("invalid --stream %q: must be stdout, stderr or all", stream)
	}

	if build && (stderr || choice != streamAll) {
		return nil, fmt.Errorf("--build cannot be combined with --stderr or --stream")
	}
	if stderr && choice != streamAll {
		return nil, fmt.Errorf("--stderr cannot be combined with --stream")
	}

	switch {
	case build:
		return []string{"build"}, nil
	case stderr:
		return []string{streamStderr}, nil
	case choice == streamAll:
		return []string{streamStdout, streamStderr}, nil
	}
	return []string{choice}, nil
}

func resolveSlug(args []string) (string, error) {
	if len(args) > 0 {
		return args[0], nil
	}
	if slug := resolve.SlugFromToml(); slug != "" {
		return slug, nil
	}
	return "", fmt.Errorf("no egg specified. Usage: hatch logs <slug> (or set slug in .hatch.toml)")
}
