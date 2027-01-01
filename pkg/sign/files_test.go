package sign

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const timestampFailure = `echo "$file: replacing existing signature" >&2
echo "$file: The timestamp service is not available." >&2
echo "In subcomponent: /nested.eln" >&2
exit 1
`

var testPolicy = retry.Policy{
	InitialDelay: time.Millisecond,
	MaxDelay:     time.Millisecond,
	Timeout:      10 * time.Second,
}

// fakeCodesign writes a codesign script which records its arguments, one run
// per line, and returns its path and a function that reads the recorded runs.
// The body can use $n, the number of the run, and $file, the last argument.
func fakeCodesign(t *testing.T, body string) (string, func() []string) {
	t.Helper()

	dir := t.TempDir()
	cmd := filepath.Join(dir, "codesign")
	runs := filepath.Join(dir, "runs")
	script := `#!/bin/sh
echo "$*" >> "` + runs + `"
n=$(($(wc -l < "` + runs + `")))
for file; do :; done
` + body
	err := os.WriteFile(cmd, []byte(script), 0o755) //nolint:gosec
	require.NoError(t, err)

	return cmd, func() []string {
		content, err := os.ReadFile(runs)
		if os.IsNotExist(err) {
			return nil
		}
		require.NoError(t, err)

		return strings.Split(strings.TrimSpace(string(content)), "\n")
	}
}

func TestFiles_retriesTimestampErrors(t *testing.T) {
	for _, msg := range timestampErrors {
		t.Run(msg, func(t *testing.T) {
			cmd, runs := fakeCodesign(t, `
if [ "$n" = 1 ]; then echo "$file: `+msg+`" >&2; exit 1; fi
echo "$file: signed generic [x]" >&2
`)
			var output bytes.Buffer

			err := Files(context.Background(), []string{"/a.eln"}, &Options{
				Identity:     "Me",
				Entitlements: &Entitlements{"com.example"},
				Options:      []string{"runtime"},
				Deep:         true,
				Timestamp:    true,
				Output:       &output,
				CodeSignCmd:  cmd,
				Retry:        testPolicy,
			})

			require.NoError(t, err)
			require.Len(t, runs(), 2)
			assert.Equal(t, runs()[0], runs()[1])
			assert.Regexp(t,
				"^--sign Me --deep --timestamp --options runtime "+
					"--entitlements [^ ]+ /a.eln$",
				runs()[0],
			)
			assert.Equal(t,
				"/a.eln: "+msg+"\n/a.eln: signed generic [x]\n",
				output.String(),
			)
		})
	}
}

func TestFiles_permanentErrors(t *testing.T) {
	tests := []struct {
		name    string
		body    string
		wantErr string
	}{
		{
			name: "no identity",
			body: `echo "Me: no identity found" >&2; exit 1`,
			wantErr: "codesign a.eln: exit status 1: " +
				"Me: no identity found",
		},
		{
			name: "already signed",
			body: `echo "$file: is already signed" >&2; exit 1`,
			wantErr: "codesign a.eln: exit status 1: " +
				"/a.eln: is already signed",
		},
		{
			name: "killed after timestamp error",
			body: `echo "The timestamp service is not available."; kill -9 $$`,
			wantErr: "codesign a.eln: signal: killed: " +
				"The timestamp service is not available.",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cmd, runs := fakeCodesign(t, tt.body)

			err := Files(context.Background(), []string{"/a.eln"}, &Options{
				CodeSignCmd: cmd,
				Retry:       testPolicy,
			})

			assert.EqualError(t, err, tt.wantErr)
			assert.Len(t, runs(), 1)
		})
	}
}

func TestFiles_noRetries(t *testing.T) {
	cmd, runs := fakeCodesign(t, timestampFailure)

	err := Files(context.Background(), []string{"/a.eln"}, &Options{
		CodeSignCmd: cmd,
	})

	assert.EqualError(t, err,
		"codesign a.eln: exit status 1: "+
			"/a.eln: The timestamp service is not available.\n"+
			"In subcomponent: /nested.eln",
	)
	assert.Len(t, runs(), 1)
}

func TestFiles_givesUp(t *testing.T) {
	cmd, runs := fakeCodesign(t, timestampFailure)

	err := Files(context.Background(), []string{"/a.eln"}, &Options{
		CodeSignCmd: cmd,
		Retry: retry.Policy{
			InitialDelay: time.Millisecond,
			MaxDelay:     time.Millisecond,
			Timeout:      time.Millisecond,
		},
	})

	require.ErrorContains(t, err, "gave up after ")
	require.ErrorContains(t, err, "The timestamp service is not available.")
	assert.Greater(t, len(runs()), 1)
}

func TestFiles_signsFilesSeparately(t *testing.T) {
	cmd, runs := fakeCodesign(t, `
if [ "$n" = 2 ]; then
`+timestampFailure+`
fi
`)

	err := Files(context.Background(), []string{"/a", "/b", "/c"}, &Options{
		CodeSignCmd: cmd,
		Retry:       testPolicy,
	})

	require.NoError(t, err)
	assert.Equal(t, []string{"/a", "/b", "/b", "/c"}, runs())
}

func TestFiles_noFiles(t *testing.T) {
	cmd, runs := fakeCodesign(t, "")

	err := Files(context.Background(), nil, &Options{CodeSignCmd: cmd})

	assert.EqualError(t, err, "no files to sign")
	assert.Empty(t, runs())
}

// writerFunc calls itself for each write, so that a test can act on output.
type writerFunc func([]byte)

func (f writerFunc) Write(p []byte) (int, error) {
	f(p)

	return len(p), nil
}

func TestFiles_cancelKillsCodesign(t *testing.T) {
	cmd, runs := fakeCodesign(t, "echo started; exec sleep 60\n")
	errCause := errors.New("canceled by test")
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	start := time.Now()

	err := Files(ctx, []string{"/a"}, &Options{
		CodeSignCmd: cmd,
		Output:      writerFunc(func([]byte) { cancel(errCause) }),
		Retry:       testPolicy,
	})

	require.ErrorIs(t, err, errCause)
	assert.Less(t, time.Since(start), 30*time.Second)
	assert.Len(t, runs(), 1)
}

// The background process has to outlive waitDelay, for which os/exec has no
// clock to replace.
func TestFiles_successWithOpenOutput(t *testing.T) {
	t.Parallel()

	cmd, runs := fakeCodesign(t, "sleep 10 &\n")

	err := Files(context.Background(), []string{"/a"}, &Options{
		CodeSignCmd: cmd,
		Retry:       testPolicy,
	})

	require.NoError(t, err)
	assert.Len(t, runs(), 1)
}

func TestEmacs_retriesOnlyFailedFile(t *testing.T) {
	app := filepath.Join(t.TempDir(), "Emacs.app")
	var files []string
	for _, name := range []string{"a.eln", "b.eln", "MacOS/bin/emacs"} {
		file := filepath.Join(app, "Contents", name)
		require.NoError(t, os.MkdirAll(filepath.Dir(file), 0o755))
		require.NoError(t, os.WriteFile(file, nil, 0o600))
		files = append(files, file)
	}
	// Fail once for b.eln, and once for the bundle.
	cmd, runs := fakeCodesign(t, `
if [ "$n" = 2 ] || [ "$n" = 5 ]; then
`+timestampFailure+`
fi
`)

	err := Emacs(context.Background(), app, &Options{
		CodeSignCmd: cmd,
		Retry:       testPolicy,
	})

	require.NoError(t, err)
	var signed []string
	for _, run := range runs() {
		fields := strings.Fields(run)
		signed = append(signed, fields[len(fields)-1])
	}
	assert.Equal(t,
		[]string{files[0], files[1], files[1], files[2], app, app}, signed,
	)
}
