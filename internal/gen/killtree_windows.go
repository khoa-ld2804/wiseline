//go:build windows

package gen

import (
	"os/exec"

	"golang.org/x/sys/windows"
)

// prepareTree puts the generator in a Job Object so a timeout kills its
// whole tree. KEY: Windows has no process groups, Git's bash.exe/sh.exe are
// launchers that start the real usr/bin shell as a child, and msys shells
// do not keep a Windows parent chain (`taskkill /T` missed `sleep 15 &`).
// Every process the generator starts joins its job.
func prepareTree(cmd *exec.Cmd) (afterStart, release func()) {
	noop := func() {}
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return noop, noop // falls back to killing the direct child only
	}
	cmd.Cancel = func() error {
		_ = windows.TerminateJobObject(job, 1)
		return cmd.Process.Kill()
	}
	afterStart = func() {
		h, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(cmd.Process.Pid))
		if err != nil {
			return
		}
		_ = windows.AssignProcessToJobObject(job, h)
		_ = windows.CloseHandle(h)
	}
	return afterStart, func() { _ = windows.CloseHandle(job) }
}
