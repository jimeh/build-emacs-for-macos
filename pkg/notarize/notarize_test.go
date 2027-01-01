package notarize

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/hashicorp/go-hclog"
	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

const (
	testPassword = "abcd-efgh-ijkl-mnop"

	submitOK   = `echo '{"id": "ID-1", "message": "Uploaded"}'`
	infoOK     = `echo '{"id": "ID-1", "status": "Accepted"}'`
	inProgress = `echo '{"id": "ID-1", "status": "In Progress"}'`

	networkError = `echo 'Error: HTTPError(statusCode: nil, error: Error ` +
		`Domain=NSURLErrorDomain Code=-1202 "The certificate for this ` +
		`server is invalid.")' >&2; exit 1`
)

// fakeTools has the shell code that a fake xcrun runs for each command. The
// code can use $n, the number of the run of that command.
type fakeTools struct {
	submit string
	info   string
	staple string
}

// httpError returns shell code that fails like notarytool does.
func httpError(text string) string {
	return "echo 'Error: HTTP status code: " + text + "' >&2; exit 1"
}

// failOnce returns shell code that fails in the first run only.
func failOnce(failure, success string) string {
	return `if [ "$n" = 1 ]; then ` + failure + "; fi\n" + success
}

type fixture struct {
	*notarizer
	runs func(command string) []string
	logs *bytes.Buffer
	ctx  context.Context
}

// newFixture puts a fake xcrun first in PATH.
func newFixture(t *testing.T, tools fakeTools) *fixture {
	t.Helper()

	if tools.submit == "" {
		tools.submit = submitOK
	}
	if tools.info == "" {
		tools.info = infoOK
	}

	dir := t.TempDir()
	script := `#!/bin/sh
runs="` + dir + `/$2"
echo "$*" >> "$runs"
n=$(($(wc -l < "$runs")))
case "$1 $2" in
"notarytool submit")
` + tools.submit + `
;;
"notarytool info")
` + tools.info + `
;;
"stapler staple")
` + tools.staple + `
;;
*) exit 99 ;;
esac
`
	xcrun := filepath.Join(dir, "xcrun")
	err := os.WriteFile(xcrun, []byte(script), 0o755) //nolint:gosec
	require.NoError(t, err)
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	logs := &bytes.Buffer{}
	logger := hclog.New(&hclog.LoggerOptions{
		Level: hclog.Debug, Output: logs,
	})

	return &fixture{
		notarizer: &notarizer{
			opts: &Options{
				File:     "/tmp/Emacs.dmg",
				Username: "me@example.com",
				Password: testPassword,
				Provider: "TEAM",
				Staple:   true,
				Retry: retry.Policy{
					InitialDelay: time.Millisecond,
					MaxDelay:     time.Millisecond,
					Timeout:      10 * time.Second,
				},
			},
			logger:         logger,
			xcrun:          xcrun,
			pollInterval:   time.Millisecond,
			commandTimeout: time.Minute,
		},
		runs: func(command string) []string {
			content, err := os.ReadFile(filepath.Join(dir, command))
			if os.IsNotExist(err) {
				return nil
			}
			require.NoError(t, err)

			return strings.Split(strings.TrimSpace(string(content)), "\n")
		},
		logs: logs,
		ctx:  hclog.WithContext(context.Background(), logger),
	}
}

func TestNotarize_recovers(t *testing.T) {
	infoRun := "notarytool info ID-1 --apple-id me@example.com " +
		"--password " + testPassword + " --team-id TEAM --output-format json"
	submitRun := strings.Replace(
		infoRun, "info ID-1", "submit /tmp/Emacs.dmg", 1,
	)
	stapleRun := "stapler staple /tmp/Emacs.dmg"

	tests := []struct {
		name        string
		tools       fakeTools
		wantSubmits int
		wantInfos   int
		wantStaples int
	}{
		{
			name: "no failure", wantSubmits: 1, wantInfos: 1, wantStaples: 1,
		},
		{
			name:        "network error in submit",
			tools:       fakeTools{submit: failOnce(networkError, submitOK)},
			wantSubmits: 2, wantInfos: 1, wantStaples: 1,
		},
		{
			name: "HTTP 503 in submit",
			tools: fakeTools{
				submit: failOnce(httpError("503. Unavailable"), submitOK),
			},
			wantSubmits: 2, wantInfos: 1, wantStaples: 1,
		},
		{
			name: "HTTP 429 in submit",
			tools: fakeTools{
				submit: failOnce(httpError("429. Slow down"), submitOK),
			},
			wantSubmits: 2, wantInfos: 1, wantStaples: 1,
		},
		{
			name:        "network error in info",
			tools:       fakeTools{info: failOnce(networkError, infoOK)},
			wantSubmits: 1, wantInfos: 2, wantStaples: 1,
		},
		{
			name: "submission not visible yet",
			tools: fakeTools{
				info: failOnce(httpError("404. Not found"), infoOK),
			},
			wantSubmits: 1, wantInfos: 2, wantStaples: 1,
		},
		{
			name: "in progress",
			tools: fakeTools{
				info: failOnce(inProgress+"; exit 0", infoOK),
			},
			wantSubmits: 1, wantInfos: 2, wantStaples: 1,
		},
		{
			name: "ticket not published yet",
			tools: fakeTools{
				staple: failOnce("echo 'Record not found'; exit 65", ""),
			},
			wantSubmits: 1, wantInfos: 1, wantStaples: 2,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t, tt.tools)

			require.NoError(t, f.notarize(f.ctx))

			assert.Equal(t,
				slices.Repeat([]string{submitRun}, tt.wantSubmits),
				f.runs("submit"),
			)
			assert.Equal(t,
				slices.Repeat([]string{infoRun}, tt.wantInfos),
				f.runs("info"),
			)
			assert.Equal(t,
				slices.Repeat([]string{stapleRun}, tt.wantStaples),
				f.runs("staple"),
			)
			assert.NotContains(t, f.logs.String(), testPassword)
		})
	}
}

func TestNotarize_permanentErrors(t *testing.T) {
	const submissionPrefix = "notarization submission ID-1: "

	tests := []struct {
		name    string
		tools   fakeTools
		command string
		wantErr string
	}{
		{
			name: "bad credentials",
			tools: fakeTools{
				submit: httpError("401. Invalid credentials."),
			},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"Error: HTTP status code: 401. Invalid credentials.",
		},
		{
			name: "HTTPError with status",
			tools: fakeTools{
				submit: "echo 'HTTPError(statusCode: Optional(403))' >&2; " +
					"exit 1",
			},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"HTTPError(statusCode: Optional(403))",
		},
		{
			name:    "404 in submit",
			tools:   fakeTools{submit: httpError("404. Not found")},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"Error: HTTP status code: 404. Not found",
		},
		{
			name:    "usage error",
			tools:   fakeTools{submit: "echo 'Error: No file' >&2; exit 64"},
			command: "submit",
			wantErr: "notarytool submit: exit status 64: Error: No file",
		},
		{
			name: "wrong team",
			tools: fakeTools{
				submit: "echo 'Invalid Developer Team ID' >&2; exit 1",
			},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"Invalid Developer Team ID",
		},
		{
			name: "missing agreement",
			tools: fakeTools{
				submit: "echo REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED; exit 1",
			},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED",
		},
		{
			name: "xcrun error",
			tools: fakeTools{
				submit: "echo 'xcrun: error: invalid path' >&2; exit 1",
			},
			command: "submit",
			wantErr: "notarytool submit: exit status 1: " +
				"xcrun: error: invalid path",
		},
		{
			name:    "no submission ID",
			tools:   fakeTools{submit: "echo '{}'"},
			command: "submit",
			wantErr: "notarytool submit: no submission ID in output",
		},
		{
			name:    "no JSON",
			tools:   fakeTools{submit: "echo oops " + testPassword},
			command: "submit",
			wantErr: "notarytool submit: cannot parse output: invalid " +
				"character 'o' looking for beginning of value: " +
				"oops [REDACTED]\n",
		},
		{
			name: "invalid",
			tools: fakeTools{
				info: `echo '{"status": "Invalid", "message": "Bad"}'`,
			},
			command: "info",
			wantErr: submissionPrefix + `status "Invalid": Bad`,
		},
		{
			name: "rejected, with password in message",
			tools: fakeTools{
				info: `printf '%s' '{"status": "Rejected", "message": ` +
					`"Bad \u0061bcd-efgh-ijkl-mnop"}'`,
			},
			command: "info",
			wantErr: submissionPrefix + `status "Rejected": Bad [REDACTED]`,
		},
		{
			name:    "unknown status",
			tools:   fakeTools{info: `echo '{"status": "New"}'`},
			command: "info",
			wantErr: submissionPrefix + `status "New": `,
		},
		{
			name:    "unsigned file",
			tools:   fakeTools{staple: "echo 'Not signed'; exit 66"},
			command: "staple",
			wantErr: submissionPrefix +
				"stapler staple: exit status 66: Not signed",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newFixture(t, tt.tools)

			err := f.notarize(f.ctx)

			assert.EqualError(t, err, tt.wantErr)
			assert.Len(t, f.runs(tt.command), 1)
			assert.NotContains(t, f.logs.String(), testPassword)
		})
	}
}

func TestNotarize_passwordNeverShown(t *testing.T) {
	// The tool echoes its arguments, which include the password.
	f := newFixture(t, fakeTools{
		submit: failOnce(`echo "busy: $*" >&2; exit 1`,
			`echo "HTTP status code: 401. $*" >&2; exit 1`),
	})

	err := f.notarize(f.ctx)

	require.ErrorContains(t, err, "--password [REDACTED]")
	assert.NotContains(t, err.Error(), testPassword)
	assert.Contains(t, f.logs.String(), "busy: notarytool submit")
	assert.NotContains(t, f.logs.String(), testPassword)
}

func TestNotarize_commandTimeoutIsTemporary(t *testing.T) {
	f := newFixture(t, fakeTools{info: failOnce("exec sleep 60", infoOK)})
	f.commandTimeout = 2 * time.Second

	require.NoError(t, f.notarize(f.ctx))

	assert.Greater(t, len(f.runs("info")), 1)
	assert.Contains(t, f.logs.String(), "notarytool info: killed after 2s")
}

func TestNotarize_cancelDuringPollWait(t *testing.T) {
	f := newFixture(t, fakeTools{})
	f.pollInterval = time.Hour
	errCause := errors.New("canceled by test")
	ctx, cancel := context.WithCancelCause(f.ctx)
	defer cancel(nil)

	f.logger = hclog.New(&hclog.LoggerOptions{
		Output: writerFunc(func(p []byte) {
			if bytes.Contains(p, []byte("waiting for result")) {
				cancel(errCause)
			}
		}),
	})

	err := f.notarize(ctx)

	require.ErrorIs(t, err, errCause)
	require.ErrorContains(t, err, "ID-1")
	assert.Empty(t, f.runs("info"))
}

// writerFunc calls itself for each write, so that a test can act on a log line.
type writerFunc func([]byte)

func (f writerFunc) Write(p []byte) (int, error) {
	f(p)

	return len(p), nil
}

func TestNotarize_findsXcrunInPath(t *testing.T) {
	f := newFixture(t, fakeTools{submit: httpError("401.")})

	err := Notarize(f.ctx, f.opts)

	require.ErrorContains(t, err, "401")
	assert.Len(t, f.runs("submit"), 1)
}

func TestNotarize_passwordInSubmissionID(t *testing.T) {
	f := newFixture(t, fakeTools{
		submit: `echo '{"id": "` + testPassword + `"}'`,
		info:   httpError("401."),
	})

	err := f.notarize(f.ctx)

	require.ErrorContains(t, err, "notarization submission [REDACTED]: ")
	assert.NotContains(t, f.logs.String(), testPassword)
}

func TestNotarize_missingCredentials(t *testing.T) {
	for _, name := range []string{"username", "password", "provider"} {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t, fakeTools{})
			switch name {
			case "username":
				f.opts.Username = ""
			case "password":
				f.opts.Password = ""
			case "provider":
				f.opts.Provider = ""
			}

			err := Notarize(f.ctx, f.opts)

			require.ErrorContains(t, err, "notarization needs")
			assert.Empty(t, f.runs("submit"))
		})
	}
}

func TestIsPermanent(t *testing.T) {
	for status, want := range map[string]bool{
		"400": true, "401": true, "403": true, "404": true, "408": false,
		"425": false, "429": false, "500": false, "503": false,
	} {
		output := "Error: HTTP status code: " + status + "."
		assert.Equal(t, want, isPermanentSubmitError(1, output), status)
		assert.Equal(t,
			want && status != "404", isPermanentInfoError(1, output), status,
		)
	}
	for exitCode, want := range map[int]bool{
		64: true, 65: false, 66: true, 68: false, 73: true, 77: true,
	} {
		assert.Equal(t, want, isPermanentStaplerError(exitCode, ""), exitCode)
	}
}
