package retry

import (
	"bytes"
	"context"
	"errors"
	"testing"
	"time"

	"github.com/hashicorp/go-hclog"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// fakeClock advances only when something waits for it, and records the waits.
type fakeClock struct {
	time   time.Time
	waits  []time.Duration
	onWait func()
}

func (c *fakeClock) clock() clock {
	return clock{
		now: func() time.Time { return c.time },
		after: func(d time.Duration) <-chan time.Time {
			c.waits = append(c.waits, d)
			if c.onWait != nil {
				c.onWait()

				return nil
			}
			c.time = c.time.Add(d)
			ch := make(chan time.Time, 1)
			ch <- c.time

			return ch
		},
	}
}

func TestDo_givesUpAtTimeout(t *testing.T) {
	var logs bytes.Buffer
	ctx := hclog.WithContext(
		context.Background(), hclog.New(&hclog.LoggerOptions{Output: &logs}),
	)
	clk := &fakeClock{}
	errDown := errors.New("service is down")
	attempts := 0
	var firstFailure time.Time

	err := do(ctx, clk.clock(), NewPolicy(DefaultTimeout), "upload",
		func() error {
			attempts++
			if attempts == 1 {
				// The timeout starts with the failure, not with the attempt.
				clk.time = clk.time.Add(time.Hour)
				firstFailure = clk.time
			}

			return Temporary(errDown)
		},
	)

	require.ErrorIs(t, err, errDown)
	assert.EqualError(t, err,
		"gave up after 11 attempts in 1h30m0s: service is down",
	)
	assert.Equal(t, 11, attempts)
	assert.Equal(t, DefaultTimeout, clk.time.Sub(firstFailure))
	assert.Equal(t,
		[]time.Duration{
			15 * time.Second,
			30 * time.Second,
			time.Minute,
			2 * time.Minute,
			4 * time.Minute,
			5 * time.Minute,
			5 * time.Minute,
			5 * time.Minute,
			5 * time.Minute,
			135 * time.Second,
		},
		clk.waits,
	)
	assert.Contains(t, logs.String(),
		"[WARN]  retry: temporary failure, will retry: step=upload attempt=2 "+
			"error=\"service is down\" delay=30s",
	)
}

func TestDo_keepsMaxDelay(t *testing.T) {
	clk := &fakeClock{}

	err := do(
		context.Background(), clk.clock(), NewPolicy(24*time.Hour), "upload",
		func() error { return Temporary(errors.New("service is down")) },
	)

	require.Error(t, err)
	// The last wait is cut to the remaining time.
	for _, wait := range clk.waits[5 : len(clk.waits)-1] {
		require.Equal(t, 5*time.Minute, wait)
	}
}

func TestDo_stopsWithoutWaiting(t *testing.T) {
	errFail := errors.New("fail")

	tests := []struct {
		name     string
		policy   Policy
		errs     []error
		wantErr  error
		attempts int
		waits    int
	}{
		{
			name:     "success",
			policy:   NewPolicy(time.Minute),
			errs:     []error{nil},
			attempts: 1,
		},
		{
			name:     "success after temporary error",
			policy:   NewPolicy(time.Minute),
			errs:     []error{Temporary(errFail), nil},
			attempts: 2,
			waits:    1,
		},
		{
			name:     "permanent error",
			policy:   NewPolicy(time.Minute),
			errs:     []error{errFail},
			wantErr:  errFail,
			attempts: 1,
		},
		{
			name:     "permanent error after temporary error",
			policy:   NewPolicy(time.Minute),
			errs:     []error{Temporary(errors.New("other")), errFail},
			wantErr:  errFail,
			attempts: 2,
			waits:    1,
		},
		{
			name:     "temporary error with zero policy",
			errs:     []error{Temporary(errFail)},
			wantErr:  errFail,
			attempts: 1,
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			clk := &fakeClock{}
			attempts := 0

			err := do(
				context.Background(), clk.clock(), tt.policy, "step",
				func() error {
					attempts++

					return tt.errs[attempts-1]
				},
			)

			if tt.wantErr == nil {
				require.NoError(t, err)
			} else {
				require.ErrorIs(t, err, tt.wantErr)
				assert.EqualError(t, err, tt.wantErr.Error())
			}
			assert.Equal(t, tt.attempts, attempts)
			assert.Len(t, clk.waits, tt.waits)
		})
	}
}

func TestDo_contextDone(t *testing.T) {
	errCause := errors.New("overall limit reached")
	errFail := errors.New("fail")

	t.Run("before the first attempt", func(t *testing.T) {
		ctx, cancel := context.WithCancelCause(context.Background())
		cancel(errCause)

		err := Do(ctx, NewPolicy(time.Minute), "step", func() error {
			t.Error("unexpected attempt")

			return nil
		})

		require.ErrorIs(t, err, errCause)
	})

	t.Run("during an attempt", func(t *testing.T) {
		ctx, cancel := context.WithCancelCause(context.Background())
		clk := &fakeClock{}

		err := do(ctx, clk.clock(), NewPolicy(time.Minute), "step",
			func() error {
				cancel(errCause)

				return errFail
			},
		)

		require.ErrorIs(t, err, errCause)
		require.ErrorIs(t, err, errFail)
		assert.Empty(t, clk.waits)
	})

	t.Run("during a wait", func(t *testing.T) {
		ctx, cancel := context.WithCancelCause(context.Background())
		clk := &fakeClock{onWait: func() { cancel(errCause) }}
		attempts := 0

		err := do(ctx, clk.clock(), NewPolicy(time.Minute), "step",
			func() error {
				attempts++

				return Temporary(errFail)
			},
		)

		require.ErrorIs(t, err, errCause)
		assert.EqualError(t, err,
			"step: overall limit reached (last error: fail)",
		)
		assert.Equal(t, 1, attempts)
	})
}
