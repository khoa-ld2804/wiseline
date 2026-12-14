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
	// Not inheritable: the child talks to the pseudoconsole, never to these
	// pipes. An inherited parent end would keep the output pipe open after
	// the shell exits, so reads would never see EOF.
	var inR, inW, outR, outW windows.Handle
	if err := windows.CreatePipe(&inR, &inW, nil, 0); err != nil {
		return nil, fmt.Errorf("conpty: input pipe: %w", err)
	}
	if err := windows.CreatePipe(&outR, &outW, nil, 0); err != nil {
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
	// KEY: this attribute's value is the HPCON itself, not a pointer to it
	// (a pointer gives the child an invalid console: it dies with
	// 0xC0000142). Reinterpret the handle bits as the pointer argument.
	if err := al.Update(windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
		*(*unsafe.Pointer)(unsafe.Pointer(&hpc)), unsafe.Sizeof(hpc)); err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: pseudoconsole attribute: %w", err)
	}

	siex := windows.StartupInfoEx{ProcThreadAttributeList: al.List()}
	siex.Cb = uint32(unsafe.Sizeof(siex))
	// Null std handles + STARTF_USESTDHANDLES: the child gets the
	// pseudoconsole for all three. Without it a redirected parent stderr is
	// handed down, and bash with a non-tty stderr starts non-interactive
	// (no prompt, no --init-file).
	siex.Flags = windows.STARTF_USESTDHANDLES

	// Command line + environment block, argv properly escaped. KEY:
	// UTF16FromString appends the terminating NUL itself and rejects any
	// NUL inside the string with EINVAL, so the block is built entry by entry.
	cmdline, err := windows.UTF16PtrFromString(strings.Join(escapeArgs(cmd.Args), " "))
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: command line: %w", err)
	}
	env := cmd.Env
	if env == nil {
		env = os.Environ()
	}
	envBlock, err := envBlockOf(env)
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: environment: %w", err)
	}

	// bInheritHandles false: the pseudoconsole attribute supplies the
	// child's console; the block is UTF-16, which CreateProcess must be told.
	var pi windows.ProcessInformation
	err = windows.CreateProcess(nil, cmdline, nil, nil, false,
		windows.EXTENDED_STARTUPINFO_PRESENT|windows.CREATE_UNICODE_ENVIRONMENT, envBlock, nil,
		&siex.StartupInfo, &pi)
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: CreateProcess: %w", err)
	}
	windows.CloseHandle(pi.Thread)

	// Hand the process to exec.Cmd so Wait()/exit-code plumbing stays
	// shared. FindProcess takes the PID and opens its own handle.
	proc, err := os.FindProcess(int(pi.ProcessId))
	windows.CloseHandle(pi.Process)
	if err != nil {
		windows.ClosePseudoConsole(hpc)
		return nil, fmt.Errorf("conpty: open child process: %w", err)
	}
	cmd.Process = proc

	return &conPTY{
		hpc: hpc,
		in:  os.NewFile(uintptr(inW), "conpty-in"),
		out: os.NewFile(uintptr(outR), "conpty-out"),
	}, nil
}

// envBlockOf builds a CreateProcess environment block: each KEY=VALUE as
// NUL-terminated UTF-16, plus one more NUL ending the block.
func envBlockOf(env []string) (*uint16, error) {
	var block []uint16
	for _, kv := range env {
		u, err := windows.UTF16FromString(kv)
		if err != nil {
			return nil, err
		}
		block = append(block, u...)
	}
	block = append(block, 0)
	if len(block) == 1 { // an empty block still needs two NULs
		block = append(block, 0)
	}
	return &block[0], nil
}

// escapeArgs applies the Windows argv quoting rules to every argument.
func escapeArgs(argv []string) []string {
	out := make([]string, len(argv))
	for i, a := range argv {
		out[i] = syscall.EscapeArg(a)
	}
	return out
}

// cpUTF8 is the UTF-8 console code page (x/sys/windows has no constant).
const cpUTF8 = 65001

// prepareConsole switches the console to what the session speaks: VT
// sequences on output and UTF-8 both ways (a CP932 or CP437 console would
// garble the box drawing and icons). The returned func restores it all;
// code pages belong to the console, so they would otherwise outlive wis.
func prepareConsole() func() {
	out := windows.Handle(os.Stdout.Fd())
	var mode uint32
	haveMode := windows.GetConsoleMode(out, &mode) == nil
	if haveMode {
		_ = windows.SetConsoleMode(out, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
	}
	inCP, inErr := windows.GetConsoleCP()
	outCP, outErr := windows.GetConsoleOutputCP()
	_ = windows.SetConsoleCP(cpUTF8)
	_ = windows.SetConsoleOutputCP(cpUTF8)
	return func() {
		if haveMode {
			_ = windows.SetConsoleMode(out, mode)
		}
		if inErr == nil {
			_ = windows.SetConsoleCP(inCP)
		}
		if outErr == nil {
			_ = windows.SetConsoleOutputCP(outCP)
		}
	}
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
			w, h, err := termSize()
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
