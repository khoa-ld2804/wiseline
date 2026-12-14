//go:build !windows

// Platform backend, POSIX flavor: a classic PTY via creack/pty, SIGWINCH
// for resize, deadline-based drain. The Windows twin (pty_windows.go)
// speaks ConPTY instead — session.go sees only the functions below.

package session

import (
	"io"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"

	"github.com/creack/pty"
)

// startPTY spawns cmd on a PTY sized rows x cols and returns the
// parent-side file: reads child output, writes child input.
func startPTY(cmd *exec.Cmd, rows, cols int) (io.ReadWriteCloser, error) {
	return pty.StartWithSize(cmd, &pty.Winsize{Rows: uint16(rows), Cols: uint16(cols)})
}

// prepareConsole: a POSIX terminal already speaks VT and UTF-8.
func prepareConsole() func() { return func() {} }

// resizePTY pushes a size change into the PTY.
func resizePTY(p io.ReadWriteCloser, rows, cols int) error {
	f, ok := p.(*os.File)
	if !ok {
		return nil
	}
	return pty.Setsize(f, &pty.Winsize{Rows: uint16(rows), Cols: uint16(cols)})
}

// resizeSignal converts SIGWINCH into a generic resize notification.
func resizeSignal() (<-chan struct{}, func()) {
	winch := make(chan os.Signal, 1)
	signal.Notify(winch, syscall.SIGWINCH)
	out := make(chan struct{}, 1)
	done := make(chan struct{})
	go func() {
		for {
			select {
			case <-winch:
				select {
				case out <- struct{}{}:
				default:
				}
			case <-done:
				signal.Stop(winch)
				return
			}
		}
	}()
	return out, func() { close(done) }
}

// exitCodeOf decodes the child's wait status (signal deaths become the
// usual 128+sig shell convention).
func exitCodeOf(cmd *exec.Cmd) int {
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok {
		if ws.Exited() {
			return ws.ExitStatus()
		}
		if ws.Signaled() {
			return 128 + int(ws.Signal())
		}
	}
	return 0
}

// drain reads the exited child's remaining output for up to 300 ms so
// exit-screen text (motd, last prints) reaches the user. PTY files
// support read deadlines.
func (s *Session) drain() {
	f, ok := s.pty.(*os.File)
	if !ok {
		return
	}
	deadline := time.Now().Add(300 * time.Millisecond)
	buf := make([]byte, 4096)
	for time.Now().Before(deadline) {
		_ = f.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
		n, err := f.Read(buf)
		if n > 0 {
			s.handlePTY(buf[:n])
			s.writeBuf()
		}
		if err != nil {
			return
		}
	}
	_ = f.SetReadDeadline(time.Time{})
}
