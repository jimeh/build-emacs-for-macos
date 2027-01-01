package cli

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// Each fake tool fails with a temporary error in its first run. xcrun then
// fails with a permanent one, so that no test has to wait for a poll.
var fakeTools = map[string]string{
	"codesign": `[ "$n" -gt 1 ] && exit 0
echo "The timestamp service is not available."
exit 1
`,
	"xcrun": `[ "$n" -gt 1 ] && echo "HTTP status code: 401." && exit 1
echo "HTTP status code: 503."
exit 1
`,
	"dmgbuild": `for file; do :; done
echo dmg > "$file"
`,
}

func TestCommands_retryTimeout(t *testing.T) {
	credentials := []string{
		"--ac-username", "me", "--ac-password", "secret", "--ac-provider", "T",
	}

	tests := []struct {
		name string
		args []string
		// wantErr is empty if the command succeeds with retries.
		wantErr  string
		wantRuns map[string]int
	}{
		{
			name:     "sign",
			args:     []string{"sign", "--sign", "Me", "SOURCE/Emacs.app"},
			wantRuns: map[string]int{"codesign": 2},
		},
		{
			name:     "sign-files",
			args:     []string{"sign-files", "--sign", "Me", "a.eln"},
			wantRuns: map[string]int{"codesign": 2},
		},
		{
			name:     "notarize",
			args:     append([]string{"notarize"}, credentials...),
			wantErr:  "HTTP status code: 401.",
			wantRuns: map[string]int{"xcrun": 2},
		},
		{
			name:     "package",
			args:     append([]string{"package", "--sign"}, credentials...),
			wantErr:  "HTTP status code: 401.",
			wantRuns: map[string]int{"codesign": 2, "xcrun": 2},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			tools := t.TempDir()
			for name, body := range fakeTools {
				runs := filepath.Join(tools, name+".runs")
				script := "#!/bin/sh\necho run >> '" + runs + "'\n" +
					"n=$(($(wc -l < '" + runs + "')))\n" + body
				err := os.WriteFile( //nolint:gosec
					filepath.Join(tools, name), []byte(script), 0o755,
				)
				require.NoError(t, err)
			}
			t.Setenv(
				"PATH", tools+string(os.PathListSeparator)+os.Getenv("PATH"),
			)

			source := filepath.Join(t.TempDir(), "Emacs")
			err := os.MkdirAll(
				filepath.Join(source, "Emacs.app", "Contents"), 0o755,
			)
			require.NoError(t, err)

			// The first delay is cut to the timeout.
			args := []string{
				"emacs-builder", tt.args[0], "--retry-timeout", "1ms",
			}
			for _, arg := range tt.args[1:] {
				args = append(args, strings.Replace(arg, "SOURCE", source, 1))
			}
			if tt.wantErr != "" {
				args = append(args, source)
			}

			err = New("", "", "").Run(args)

			if tt.wantErr == "" {
				require.NoError(t, err)
			} else {
				require.ErrorContains(t, err, tt.wantErr)
			}
			for name, want := range tt.wantRuns {
				content, err := os.ReadFile(
					filepath.Join(tools, name+".runs"),
				)
				require.NoError(t, err)
				assert.Equal(t,
					want, strings.Count(string(content), "\n"), name,
				)
			}
		})
	}
}
