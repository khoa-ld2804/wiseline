//go:build !windows

package gen

import (
	"os/exec"
	"syscall"
)

// prepareTree runs the generator in its own process group so a timeout
// kills every descendant (`cmd &` children included), not just the shell.
func prepareTree(cmd *exec.Cmd) (afterStart, release func()) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	noop := func() {}
	return noop, noop
}
