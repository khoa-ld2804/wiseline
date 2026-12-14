//go:build windows

// Platform backend, Windows flavor: ConPTY. The pseudoconsole API
// (CreatePseudoConsole + PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE on
// CreateProcess) gives the wrapped shell a real terminal whose output
// we read back as a VT byte stream — the same contract the POSIX PTY
// provides. No SIGWINCH on Windows: a poller watches the console size.
//
// Requires Win10 1809+ (ConPTY); startPTY returns a plain error on
// older systems, surfaced to the user as a message, not a hang.

package session

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
	"unsafe"

	xterm "golang.org/x/term"
	"golang.org/x/sys/windows"
)

// conPTY is the parent side of a pseudoconsole session: write() feeds
// the child's input, read() drains its rendered output.
type conPTY struct {
	hpc windows.Handle
	in  *os.File // parent → child stdin
	out *os.File // child stdout → parent
}

func (c *conPTY) Read(b []byte) (int, error)  { return c.out.Read(b) }
func (c *conPTY) Write(b []byte) (int, error) { return c.in.Write(b) }

func (c *conPTY) Close() error {
	c.in.Close()
	c.out.Close()
	windows.ClosePseudoConsole(c.hpc)
	return nil
}

// startPTY spawns cmd attached to a ConPTY sized rows x cols.
func startPTY(cmd *exec.Cmd, rows, cols int) (io.ReadWriteCloser, error) {
	// Pipe ends we hand to the pseudoconsole: it consumes inR (reads
	// child input from it) and outW (writes child output to it). The
	// parent keeps inW and outR.
	var inR, inW, outR, outW windows.Handle
	sa := &windows.SecurityAttributes{InheritHandle: 1}
	if err := windows.CreatePipe(&inR, &inW, sa, 0); err != nil {
		return nil, fmt.Errorf("conpty: input pipe: %w", err)
	}
	if err := windows.CreatePipe(&outR, &outW, sa, 0); err != nil {
		return nil, fmt.Errorf("conpty: output pipe: %w", err)
	}

	var hpc windows.Handle
	size := windows.Coord{X: int16(cols), Y: int16(rows)}
	if err := windows.CreatePseudoConsole(size, inR, outW, 0, &hpc); err != nil {
		return nil, fmt.Errorf("conpty: CreatePseudoConsole (needs Win10 1809+): %w", err)
	}
	// ConPTY owns these ends now.
	windows.CloseHandle(inR)
	windows.CloseHandle(outW)

	// Attribute list carrying the pseudoconsole handle to the child.
	al, err := windows.NewProcThreadAttributeList(1)
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: attribute list: %w", err)
	}
	defer al.Delete()
	if err := al.Update(windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
		unsafe.Pointer(&hpc), unsafe.Sizeof(hpc)); err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: pseudoconsole attribute: %w", err)
	}

	siex := windows.StartupInfoEx{ProcThreadAttributeList: al.List()}
	siex.Cb = uint32(unsafe.Sizeof(siex))

	// Command line + environment block (UTF-16, NUL-separated,
	// double-NUL-terminated), argv properly escaped.
	cmdline, err := windows.UTF16FromString(strings.Join(escapeArgs(cmd.Args), " ") + "\x00")
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, err
	}
	env := cmd.Env
	if env == nil {
		env = os.Environ()
	}
	envBlock, err := windows.UTF16FromString(strings.Join(env, "\x00") + "\x00\x00")
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, err
	}

	var pi windows.ProcessInformation
	err = windows.CreateProcess(nil, &cmdline[0], nil, nil, true,
		windows.EXTENDED_STARTUPINFO_PRESENT, &envBlock[0], nil,
		&siex.StartupInfo, &pi)
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: CreateProcess: %w", err)
	}
	windows.CloseHandle(pi.Thread)

	// Hand the process to exec.Cmd so Wait()/exit-code plumbing stays
	// shared. On Windows FindProcess never fails; it wraps the handle.
	proc, _ := os.FindProcess(int(pi.Process))
	cmd.Process = proc

	return &conPTY{
		hpc: hpc,
		in:  os.NewFile(uintptr(inW), "conpty-in"),
		out: os.NewFile(uintptr(outR), "conpty-out"),
	}, nil
}

// escapeArgs applies the Windows argv quoting rules to every argument.
func escapeArgs(argv []string) []string {
	out := make([]string, len(argv))
	for i, a := range argv {
		out[i] = syscall.EscapeArg(a)
	}
	return out
}

// resizePTY pushes a size change into the pseudoconsole.
func resizePTY(p io.ReadWriteCloser, rows, cols int) error {
	c, ok := p.(*conPTY)
	if !ok {
		return nil
	}
	return windows.ResizePseudoConsole(c.hpc, windows.Coord{X: int16(cols), Y: int16(rows)})
}

// resizeSignal polls the console size — Windows has no SIGWINCH. The
// first observation only sets the baseline; notifications fire on
// change, matching the POSIX signal's semantics.
func resizeSignal() (<-chan struct{}, func()) {
	out := make(chan struct{}, 1)
	done := make(chan struct{})
	go func() {
		var lastW, lastH int
		for {
			select {
			case <-done:
				return
			case <-time.After(250 * time.Millisecond):
			}
			w, h, err := xterm.GetSize(int(os.Stdin.Fd()))
			if err != nil {
				continue
			}
			if (lastW != 0 || lastH != 0) && (w != lastW || h != lastH) {
				select {
				case out <- struct{}{}:
				default:
				}
			}
			lastW, lastH = w, h
		}
	}()
	return out, func() { close(done) }
}

// exitCodeOf: on Windows the exit code comes from the process state.
func exitCodeOf(cmd *exec.Cmd) int {
	if cmd.ProcessState == nil {
		return 0
	}
	return cmd.ProcessState.ExitCode()
}

// drain reads the exited child's remaining output for up to 300 ms.
// ConPTY pipes are not deadline-capable, so a helper goroutine feeds a
// channel with a timeout.
func (s *Session) drain() {
	ch := make(chan []byte, 16)
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := s.pty.Read(buf)
			if n > 0 {
				chunk := make([]byte, n)
				copy(chunk, buf[:n])
				ch <- chunk
			}
			if err != nil {
				close(ch)
				return
			}
		}
	}()
	deadline := time.After(300 * time.Millisecond)
	for {
		select {
		case <-deadline:
			return
		case chunk, ok := <-ch:
			if !ok {
				return
			}
			s.handlePTY(chunk)
			s.writeBuf()
		}
	}
}
