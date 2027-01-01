package notarize

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/hashicorp/go-hclog"
	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
)

const (
	// totalTimeout limits a whole notarization, including all retries and the
	// time Apple needs to process the submission.
	totalTimeout = 3 * time.Hour

	pollInterval = 10 * time.Second
)

type Options struct {
	File     string
	BundleID string
	Username string
	Password string
	Provider string
	Staple   bool
	Retry    retry.Policy
}

// Notarize submits a file to Apple's notary service, waits for the result, and
// optionally staples the ticket to the file. Temporary failures of each step
// are retried according to opts.Retry.
func Notarize(ctx context.Context, opts *Options) error {
	if opts.Username == "" || opts.Password == "" || opts.Provider == "" {
		return errors.New(
			"notarization needs an Apple Connect username, password, and " +
				"provider",
		)
	}

	xcrun, err := exec.LookPath("xcrun")
	if err != nil {
		return err
	}

	ctx, cancel := context.WithTimeoutCause(
		ctx, totalTimeout,
		fmt.Errorf("notarization took longer than %s", totalTimeout),
	)
	defer cancel()

	n := &notarizer{
		opts:           opts,
		logger:         hclog.FromContext(ctx).Named("notarize"),
		xcrun:          xcrun,
		pollInterval:   pollInterval,
		commandTimeout: commandTimeout,
	}

	return n.notarize(ctx)
}

type notarizer struct {
	opts           *Options
	logger         hclog.Logger
	xcrun          string
	pollInterval   time.Duration
	commandTimeout time.Duration
}

func (n *notarizer) notarize(ctx context.Context) error {
	file := filepath.Base(n.opts.File)

	n.logger.Info("submitting file for notarization", "file", file)
	id, err := n.submit(ctx)
	if err != nil {
		return err
	}

	shownID := n.redact(id)
	n.logger.Info("submitted, waiting for result from Apple", "id", shownID)
	err = n.waitForResult(ctx, id)
	if err != nil {
		return fmt.Errorf("notarization submission %s: %w", shownID, err)
	}

	if n.opts.Staple {
		n.logger.Info("stapling", "file", file)
		err = n.staple(ctx)
		if err != nil {
			return fmt.Errorf("notarization submission %s: %w", shownID, err)
		}
		n.logger.Info("stapling complete", "file", file)
	}

	return nil
}

// submission is the part of notarytool's JSON output that we use. The submit
// command does not set Status.
type submission struct {
	ID      string `json:"id"`
	Status  string `json:"status"`
	Message string `json:"message"`
}

// submit uploads the file and returns the ID of the submission.
func (n *notarizer) submit(ctx context.Context) (string, error) {
	s, err := n.notarytool(ctx, "submit", n.opts.File)
	if err != nil {
		return "", err
	}
	if s.ID == "" {
		return "", errors.New("notarytool submit: no submission ID in output")
	}

	return s.ID, nil
}

// waitForResult polls the submission until Apple has accepted or refused it.
func (n *notarizer) waitForResult(ctx context.Context, id string) error {
	var lastStatus string
	var lastLogged time.Time

	for {
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case <-time.After(n.pollInterval):
		}

		s, err := n.notarytool(ctx, "info", id)
		if err != nil {
			return err
		}
		status, message := n.redact(s.Status), n.redact(s.Message)

		switch s.Status {
		case "Accepted":
			n.logger.Info(
				"notarization complete", "status", status, "message", message,
			)

			return nil
		case "In Progress":
			if status != lastStatus || time.Since(lastLogged) >= time.Minute {
				n.logger.Info("status update", "status", status)
				lastStatus, lastLogged = status, time.Now()
			}
		default:
			return fmt.Errorf("status %q: %s", status, message)
		}
	}
}

// notarytool runs a notarytool command for a file or submission ID, with
// retries.
func (n *notarizer) notarytool(
	ctx context.Context,
	command string,
	target string,
) (*submission, error) {
	name := "notarytool " + command
	args := []string{
		"notarytool", command, target,
		"--apple-id", n.opts.Username,
		"--password", n.opts.Password,
		"--team-id", n.opts.Provider,
		"--output-format", "json",
	}

	isPermanent := isPermanentSubmitError
	if command == "info" {
		isPermanent = isPermanentInfoError
	}

	var result submission
	err := retry.Do(ctx, n.opts.Retry, name, func() error {
		stdout, err := n.run(ctx, name, args, isPermanent)
		if err != nil {
			return err
		}

		err = json.Unmarshal(stdout, &result)
		if err != nil {
			return fmt.Errorf(
				"%s: cannot parse output: %w: %s",
				name, err, n.redact(string(stdout)),
			)
		}

		return nil
	})
	if err != nil {
		return nil, err
	}

	return &result, nil
}

func (n *notarizer) staple(ctx context.Context) error {
	name := "stapler staple"
	args := []string{"stapler", "staple", n.opts.File}

	return retry.Do(ctx, n.opts.Retry, name, func() error {
		_, err := n.run(ctx, name, args, isPermanentStaplerError)

		return err
	})
}
