package notarize

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
)

const (
	// commandTimeout limits a single command, as a hung request would otherwise
	// block forever.
	commandTimeout = 20 * time.Minute

	// waitDelay is how long to wait for a command's output to be closed after
	// the command itself is gone.
	waitDelay = 5 * time.Second
)

// run executes a tool through xcrun once, and returns its stdout. Errors are
// temporary if the command timed out, or isPermanent returns false for its exit
// code and output.
func (n *notarizer) run(
	ctx context.Context,
	name string,
	args []string,
	isPermanent func(exitCode int, output string) bool,
) ([]byte, error) {
	cmdCtx, cancel := context.WithTimeout(ctx, n.commandTimeout)
	defer cancel()

	n.logger.Debug(
		"executing",
		"command", n.xcrun, "args", n.redact(strings.Join(args, " ")),
	)

	var stdout, stderr bytes.Buffer
	cmd := exec.CommandContext(cmdCtx, n.xcrun, args...) //nolint:gosec
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	cmd.WaitDelay = waitDelay

	err := cmd.Run()
	// ErrWaitDelay means that the command succeeded, but that something it
	// started still holds its output open.
	if err == nil || errors.Is(err, exec.ErrWaitDelay) {
		return stdout.Bytes(), nil
	}

	// notarytool reports errors on stderr, and stapler on stdout.
	output := strings.TrimSpace(stderr.String() + "\n" + stdout.String())

	var exitErr *exec.ExitError
	timedOut := cmdCtx.Err() != nil && ctx.Err() == nil
	temporary := timedOut || (errors.As(err, &exitErr) &&
		!strings.Contains(output, "xcrun: error:") &&
		!isPermanent(exitErr.ExitCode(), output))

	if timedOut {
		err = fmt.Errorf("killed after %s", n.commandTimeout)
	}
	err = fmt.Errorf("%s: %w", name, err)
	if output != "" {
		err = fmt.Errorf("%w: %s", err, n.redact(output))
	}
	if temporary {
		return nil, retry.Temporary(err)
	}

	return nil, err
}

// redact removes the password, which a command may have echoed, from s.
func (n *notarizer) redact(s string) string {
	if n.opts.Password == "" {
		return s
	}

	return strings.ReplaceAll(s, n.opts.Password, "[REDACTED]")
}

// httpStatus matches both "HTTP status code: 401" and the
// "HTTPError(statusCode: Optional(401)" form.
var httpStatus = regexp.MustCompile(
	`(?i)status ?code: (?:Optional\()?([0-9]{3})`,
)

func isPermanentSubmitError(exitCode int, output string) bool {
	return isPermanentNotarytoolError(
		exitCode, output, "408", "425", "429",
	)
}

// isPermanentInfoError accepts a 404, as a new submission may not be visible
// right away.
func isPermanentInfoError(exitCode int, output string) bool {
	return isPermanentNotarytoolError(
		exitCode, output, "404", "408", "425", "429",
	)
}

// isPermanentNotarytoolError returns false for unknown errors, as an upload can
// fail with many different network errors.
func isPermanentNotarytoolError(
	exitCode int,
	output string,
	temporary4xx ...string,
) bool {
	if exitCode == 64 ||
		strings.Contains(strings.ToLower(output), "developer team id") ||
		strings.Contains(output, "REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED") {
		return true
	}

	m := httpStatus.FindStringSubmatch(output)

	return m != nil && m[1][0] == '4' && !slices.Contains(temporary4xx, m[1])
}

// isPermanentStaplerError knows stapler's exit codes: 64 usage, 66 file is
// missing, unsigned, or has the wrong format, 73 cannot write ticket, and 77
// ticket is revoked. A ticket that is not published yet exits with 65.
func isPermanentStaplerError(exitCode int, _ string) bool {
	return slices.Contains([]int{64, 66, 73, 77}, exitCode)
}
