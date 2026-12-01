//go:build !linux && !darwin && !freebsd

package move

import "os"

// seekExtents reports that holes can't be found here, so whole files are
// treated as data.
func seekExtents(*os.File, int64) ([]extent, bool, error) { return nil, false, nil }
