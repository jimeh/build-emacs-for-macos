package sign

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/hashicorp/go-hclog"
	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
)

const (
	// totalTimeout limits a whole signing operation, including all retries.
	totalTimeout = 2 * time.Hour

	// waitDelay is how long to wait for codesign's output to be closed after
	// codesign itself is gone.
	waitDelay = 5 * time.Second
)

// timestampErrors are the codesign messages for failures of Apple's timestamp
// service. codesign exits with 1 for all errors, so only the message tells
// these apart from permanent ones. They are the English messages, and macOS has
// translations of them.
var timestampErrors = []string{
	"A timestamp was expected but was not found.",
	"The timestamp service is not available.",
	"The time source for the Timestamp Authority is not available.",
	"The timestamp request cannot be handled due to system failure.",
}

// Files signs each of the given files with Apple's codesign utility. Failures
// of Apple's timestamp service are retried according to opts.Retry.
func Files(ctx context.Context, files []string, opts *Options) error {
	if len(files) == 0 {
		return errors.New("no files to sign")
	}

	ctx, cancel := withTotalTimeout(ctx)
	defer cancel()

	logger := hclog.FromContext(ctx).Named("sign")
	args := []string{}

	if opts.Identity != "" {
		args = append(args, "--sign", opts.Identity)
	}
	if opts.Deep {
		args = append(args, "--deep")
	}
	if opts.Timestamp {
		args = append(args, "--timestamp")
	}
	if opts.Force {
		args = append(args, "--force")
	}
	if opts.Verbose {
		args = append(args, "--verbose")
	}
	if len(opts.Options) > 0 {
		args = append(args, "--options", strings.Join(opts.Options, ","))
	}

	if opts.EntitlementsFile != "" {
		args = append(args, "--entitlements", opts.EntitlementsFile)
	} else if opts.Entitlements != nil {
		entitlementsFile, err := opts.Entitlements.TempFile()
		if err != nil {
			return err
		}
		defer os.Remove(entitlementsFile)
		logger.Debug("wrote entitlements", "file", entitlementsFile)

		args = append(args, "--entitlements", entitlementsFile)
	}

	baseCmd := opts.CodeSignCmd
	if baseCmd == "" {
		path, err := exec.LookPath("codesign")
		if err != nil {
			return err
		}
		baseCmd = path
	}

	// Without --force, codesign stops at the first file which is already
	// signed. Signing files one by one keeps a retry from including files that
	// an earlier attempt signed.
	for _, file := range files {
		step := "codesign " + filepath.Base(file)
		err := retry.Do(ctx, opts.Retry, step, func() error {
			err := codesign(ctx, baseCmd, args, file, opts.Output)
			if err != nil {
				return fmt.Errorf("%s: %w", step, err)
			}

			return nil
		})
		if err != nil {
			return err
		}
	}

	return nil
}

func withTotalTimeout(
	ctx context.Context,
) (context.Context, context.CancelFunc) {
	return context.WithTimeoutCause(
		ctx, totalTimeout,
		fmt.Errorf("signing took longer than %s", totalTimeout),
	)
}

func codesign(
	ctx context.Context,
	baseCmd string,
	args []string,
	file string,
	output io.Writer,
) error {
	args = append(args[:len(args):len(args)], file)

	logger := hclog.FromContext(ctx).Named("sign")
	logger.Debug("executing", "command", baseCmd, "args", args)

	var buf bytes.Buffer
	var w io.Writer = &buf
	if output != nil {
		w = io.MultiWriter(&buf, output)
	}

	cmd := exec.CommandContext(ctx, baseCmd, args...)
	cmd.Stdout = w
	cmd.Stderr = w
	cmd.WaitDelay = waitDelay

	err := cmd.Run()
	// ErrWaitDelay means that codesign succeeded, but that something it started
	// still holds its output open.
	if err == nil || errors.Is(err, exec.ErrWaitDelay) {
		return nil
	}

	// A killed codesign can leave temporary files in the bundle, so signing it
	// again is not safe.
	var exitErr *exec.ExitError
	exited := errors.As(err, &exitErr) && exitErr.Exited()

	if msg := errorMessage(buf.String()); msg != "" {
		err = fmt.Errorf("%w: %s", err, msg)
	}
	if exited && isTimestampError(buf.String()) {
		return retry.Temporary(err)
	}

	return err
}

func isTimestampError(output string) bool {
	for _, msg := range timestampErrors {
		if strings.Contains(output, msg) {
			return true
		}
	}

	return false
}

// errorMessage returns codesign's output without its progress messages.
func errorMessage(output string) string {
	var lines []string
	for _, line := range strings.Split(output, "\n") {
		if strings.HasSuffix(line, ": replacing existing signature") ||
			strings.Contains(line, ": signed ") {
			continue
		}
		lines = append(lines, line)
	}

	return strings.TrimSpace(strings.Join(lines, "\n"))
}
