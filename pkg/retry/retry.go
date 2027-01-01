// Package retry repeats steps which depend on remote services that can be
// temporarily unavailable.
package retry

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/hashicorp/go-hclog"
)

// DefaultTimeout is how long a failing step is retried by default.
const DefaultTimeout = 30 * time.Minute

// Policy controls how long and how often a step is retried. The zero value
// disables retries.
type Policy struct {
	InitialDelay time.Duration
	MaxDelay     time.Duration

	// Timeout is the time from the first failure of a step to the start of its
	// last attempt. Retries are disabled if it is zero or less.
	Timeout time.Duration
}

// NewPolicy returns a Policy with default delays and the given timeout.
func NewPolicy(timeout time.Duration) Policy {
	return Policy{
		InitialDelay: 15 * time.Second,
		MaxDelay:     5 * time.Minute,
		Timeout:      timeout,
	}
}

type temporaryError struct {
	err error
}

func (e *temporaryError) Error() string { return e.err.Error() }
func (e *temporaryError) Unwrap() error { return e.err }

// Temporary marks err as worth retrying. Do treats all other errors as
// permanent.
func Temporary(err error) error {
	return &temporaryError{err: err}
}

type clock struct {
	now   func() time.Time
	after func(time.Duration) <-chan time.Time
}

// Do calls fn until it succeeds, returns a permanent error, or policy.Timeout
// has passed since its first failure. The delay doubles after each attempt.
//
// Once ctx is done no further attempt is made, and a failure is returned as an
// error that wraps context.Cause(ctx).
func Do(
	ctx context.Context,
	policy Policy,
	name string,
	fn func() error,
) error {
	return do(ctx, clock{time.Now, time.After}, policy, name, fn)
}

func do(
	ctx context.Context,
	clk clock,
	policy Policy,
	name string,
	fn func() error,
) error {
	if ctx.Err() != nil {
		return fmt.Errorf("%s: %w", name, context.Cause(ctx))
	}

	logger := hclog.FromContext(ctx).Named("retry")
	start := clk.now()
	delay := policy.InitialDelay
	var deadline time.Time

	for attempt := 1; ; attempt++ {
		err := fn()
		if err == nil {
			return nil
		}
		if ctx.Err() != nil {
			return stopped(ctx, name, err)
		}

		var temporary *temporaryError
		if !errors.As(err, &temporary) || policy.Timeout <= 0 {
			return err
		}

		now := clk.now()
		if attempt == 1 {
			deadline = now.Add(policy.Timeout)
		}
		remaining := deadline.Sub(now)
		if remaining <= 0 {
			return fmt.Errorf(
				"gave up after %d attempts in %s: %w",
				attempt, now.Sub(start).Round(time.Second), err,
			)
		}

		wait := min(delay, policy.MaxDelay, remaining)
		delay = min(delay*2, policy.MaxDelay)

		logger.Warn(
			"temporary failure, will retry",
			"step", name, "attempt", attempt, "error", err, "delay", wait,
		)

		select {
		case <-ctx.Done():
		case <-clk.after(wait):
		}
		if ctx.Err() != nil {
			return stopped(ctx, name, err)
		}
	}
}

func stopped(ctx context.Context, name string, lastErr error) error {
	return fmt.Errorf(
		"%s: %w (last error: %w)", name, context.Cause(ctx), lastErr,
	)
}
