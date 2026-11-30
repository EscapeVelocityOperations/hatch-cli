package logs

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
)

func captureOutput(fn func()) string {
	old := os.Stdout
	r, w, _ := os.Pipe()
	os.Stdout = w
	fn()
	w.Close()
	os.Stdout = old
	var buf bytes.Buffer
	io.Copy(&buf, r)
	return buf.String()
}

func TestRunLogs_NotLoggedIn(t *testing.T) {
	deps = &Deps{
		GetToken: func() (string, error) { return "", nil },
	}
	defer func() { deps = defaultDeps() }()

	err := runLogs(nil, nil)
	if err == nil {
		t.Fatal("expected error")
	}
	if err.Error() != "not logged in. Run 'hatch login', set HATCH_TOKEN, or use --token" {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestRunLogs_WithSlugArg(t *testing.T) {
	var mu sync.Mutex
	streamedSlug := ""
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			mu.Lock()
			streamedSlug = slug
			mu.Unlock()
			handler("log line 1")
			return nil
		},
	}
	defer func() { deps = defaultDeps() }()

	output := captureOutput(func() {
		err := runLogs(nil, []string{"myapp"})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	if streamedSlug != "myapp" {
		t.Fatalf("expected slug 'myapp', got %q", streamedSlug)
	}
	if !contains(output, "log line 1") {
		t.Fatalf("expected log output, got: %s", output)
	}
}

func TestRunLogs_NoArg(t *testing.T) {
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
	}
	defer func() { deps = defaultDeps() }()

	err := runLogs(nil, nil)
	if err == nil {
		t.Fatal("expected error")
	}
	if !contains(err.Error(), "no egg specified") {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestRunLogs_StreamError(t *testing.T) {
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			return fmt.Errorf("connection reset")
		},
	}
	defer func() { deps = defaultDeps() }()

	captureOutput(func() {
		err := runLogs(nil, []string{"myapp"})
		if err == nil {
			t.Fatal("expected error")
		}
		if err.Error() != "connection reset" {
			t.Fatalf("unexpected error: %v", err)
		}
	})
}

func TestRunLogs_BuildFlag(t *testing.T) {
	var capturedLogType string
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			capturedLogType = logType
			handler("build output")
			return nil
		},
	}
	defer func() { deps = defaultDeps() }()

	build = true
	defer func() { build = false }()

	output := captureOutput(func() {
		err := runLogs(nil, []string{"myapp"})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	if capturedLogType != "build" {
		t.Fatalf("expected logType 'build', got %q", capturedLogType)
	}
	if !contains(output, "build output") {
		t.Fatalf("expected build output, got: %s", output)
	}
}

// resetFlags restores the package-level flag state changed by a test.
func resetFlags() {
	build = false
	stderr = false
	stream = streamAll
	lines = 100
	follow = true
}

// recordingDeps returns Deps whose StreamLogs records the requested log types
// and emits one "<logType> line" per stream. Safe for concurrent streams.
func recordingDeps() (*Deps, func() []string) {
	var mu sync.Mutex
	var types []string
	d := &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			mu.Lock()
			types = append(types, logType)
			mu.Unlock()
			handler(logType + " line")
			return nil
		},
	}
	return d, func() []string {
		mu.Lock()
		defer mu.Unlock()
		out := append([]string(nil), types...)
		sort.Strings(out)
		return out
	}
}

func TestRunLogs_DefaultShowsStdoutAndStderr(t *testing.T) {
	d, requested := recordingDeps()
	deps = d
	defer func() { deps = defaultDeps() }()
	defer resetFlags()

	output := captureOutput(func() {
		if err := runLogs(nil, []string{"myapp"}); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	if got := requested(); !reflect.DeepEqual(got, []string{"stderr", "stdout"}) {
		t.Fatalf("expected stdout and stderr requests, got %v", got)
	}
	if !contains(output, "stdout line") || !contains(output, "stderr line") {
		t.Fatalf("expected lines from both streams, got: %s", output)
	}
}

func TestRunLogs_StreamSelection(t *testing.T) {
	tests := []struct {
		name    string
		args    []string
		want    []string
		wantErr string
	}{
		{"default", []string{"myapp"}, []string{"stderr", "stdout"}, ""},
		{"stderr shortcut", []string{"myapp", "--stderr"}, []string{"stderr"}, ""},
		{"stream stderr", []string{"myapp", "--stream", "stderr"}, []string{"stderr"}, ""},
		{"stream stdout", []string{"myapp", "--stream", "stdout"}, []string{"stdout"}, ""},
		{"stream all", []string{"myapp", "--stream", "all"}, []string{"stderr", "stdout"}, ""},
		{"stream case-insensitive", []string{"myapp", "--stream", "STDERR"}, []string{"stderr"}, ""},
		{"legacy build", []string{"myapp", "--build"}, []string{"build"}, ""},
		{"stream invalid", []string{"myapp", "--stream", "build"}, nil, `invalid --stream "build": must be stdout, stderr or all`},
		{"stderr + stream", []string{"myapp", "--stderr", "--stream", "stdout"}, nil, "--stderr cannot be combined with --stream"},
		{"build + stderr", []string{"myapp", "--build", "--stderr"}, nil, "--build cannot be combined with --stderr or --stream"},
		{"build + stream", []string{"myapp", "--build", "--stream", "stdout"}, nil, "--build cannot be combined with --stderr or --stream"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			d, requested := recordingDeps()
			deps = d
			defer func() { deps = defaultDeps() }()
			defer resetFlags()

			cmd := NewCmd()
			cmd.SetArgs(tt.args)
			cmd.SilenceUsage = true
			cmd.SilenceErrors = true

			var err error
			captureOutput(func() { err = cmd.Execute() })

			if tt.wantErr != "" {
				if err == nil || err.Error() != tt.wantErr {
					t.Fatalf("expected error %q, got %v", tt.wantErr, err)
				}
				if got := requested(); len(got) != 0 {
					t.Fatalf("no stream must be opened on invalid flags, got %v", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if got := requested(); !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("expected requests %v, got %v", tt.want, got)
			}
		})
	}
}

func TestRunLogs_AllStreamsErrorWhenOneFails(t *testing.T) {
	// stderr fails only once stdout has delivered its line, so no stream is
	// still printing when captureOutput restores os.Stdout.
	stdoutDone := make(chan struct{})
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			if logType == "stderr" {
				<-stdoutDone
				return fmt.Errorf("stderr stream failed")
			}
			handler("stdout line")
			close(stdoutDone)
			return nil
		},
	}
	defer func() { deps = defaultDeps() }()
	defer resetFlags()

	var err error
	output := captureOutput(func() { err = runLogs(nil, []string{"myapp"}) })

	if err == nil || err.Error() != "stderr stream failed" {
		t.Fatalf("expected stderr stream error, got %v", err)
	}
	if !contains(output, "stdout line") {
		t.Fatalf("stdout line must still be shown, got: %s", output)
	}
}

func TestRunLogs_PassesLinesAndFollowToEachStream(t *testing.T) {
	var mu sync.Mutex
	got := map[string][2]any{}
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			mu.Lock()
			got[logType] = [2]any{linesN, followN}
			mu.Unlock()
			return nil
		},
	}
	defer func() { deps = defaultDeps() }()
	defer resetFlags()

	lines = 7
	follow = false
	captureOutput(func() {
		if err := runLogs(nil, []string{"myapp"}); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	want := map[string][2]any{"stdout": {7, false}, "stderr": {7, false}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("expected %v, got %v", want, got)
	}
}

func TestBuildFlagHelpDoesNotClaimBuildLogs(t *testing.T) {
	f := NewCmd().Flags().Lookup("build")
	if f == nil {
		t.Fatal("--build flag missing (kept for compatibility)")
	}
	if strings.Contains(strings.ToLower(f.Usage), "show build logs") {
		t.Fatalf("--build help still claims build logs: %q", f.Usage)
	}
	if !contains(f.Usage, "stderr") || !contains(f.Usage, "deprecated") {
		t.Fatalf("--build help must say it is deprecated and shows stderr: %q", f.Usage)
	}
}

func TestRunLogs_LinesFlag(t *testing.T) {
	var mu sync.Mutex
	var capturedLines int
	deps = &Deps{
		GetToken: func() (string, error) { return "tok123", nil },
		StreamLogs: func(token, slug string, linesN int, followN bool, logType string, handler func(string)) error {
			mu.Lock()
			capturedLines = linesN
			mu.Unlock()
			return nil
		},
	}
	defer func() { deps = defaultDeps() }()

	lines = 50
	defer func() { lines = 100 }()

	captureOutput(func() {
		err := runLogs(nil, []string{"myapp"})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	if capturedLines != 50 {
		t.Fatalf("expected 50 lines, got %d", capturedLines)
	}
}

func contains(s, substr string) bool {
	for i := 0; i <= len(s)-len(substr); i++ {
		if s[i:i+len(substr)] == substr {
			return true
		}
	}
	return false
}
