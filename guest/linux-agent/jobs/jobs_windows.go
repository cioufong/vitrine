//go:build windows

package jobs

import (
	"context"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// Supported: not on Windows yet. The agent's scheduled task ends its child
// processes with it, so a job needs another way to start there.
const Supported = false

// Supervise is never used on Windows.
func Supervise(string) int { return 1 }

// Handle refuses: the host doesn't ask agents without the capability.
func Handle(_ context.Context, req protocol.JobRequest) protocol.JobResult {
	why := "not available in Windows guests yet"
	return protocol.JobResult{ID: req.ID, Jobs: []protocol.JobInfo{}, Output: []byte{}, Error: &why}
}
