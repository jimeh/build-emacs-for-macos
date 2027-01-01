package sign

import (
	"io"

	"github.com/jimeh/build-emacs-for-macos/pkg/retry"
)

type Options struct {
	Identity         string
	Entitlements     *Entitlements
	EntitlementsFile string
	Options          []string
	Deep             bool
	Timestamp        bool
	Force            bool
	Verbose          bool
	Output           io.Writer
	CodeSignCmd      string
	Retry            retry.Policy
}
