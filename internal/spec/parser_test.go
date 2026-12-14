package spec

import (
	"reflect"
	"testing"
)

func toks(t *testing.T, line string) []string {
	t.Helper()
	var out []string
	for _, tk := range ParseCommand(line) {
		out = append(out, tk.Token)
	}
	return out
}

// The 63-case upstream parser parity suite, ported from upstream
// inshellisense's parser.test.ts (as mirrored in inshellisense-rs).

func TestSimpleSplit(t *testing.T) {
	if got := toks(t, "git status"); !reflect.DeepEqual(got, []string{"git", "status"}) {
		t.Fatal(got)
	}
}

func TestLongOptionWithEqualsSplits(t *testing.T) {
	got := toks(t, "cargo build --target=wasm32")
	want := []string{"cargo", "build", "--target", "wasm32"}
	if !reflect.DeepEqual(got, want) {
		t.Fatal(got)
	}
}

func TestEqualsInPlainWordStaysWhole(t *testing.T) {
	// A `=` inside a plain word must NOT split into a phantom option.
	tk := ParseCommand("env FOO=bar git ch ")
	want := []string{"env", "FOO=bar", "git", "ch"}
	var names []string
	for _, x := range tk {
		names = append(names, x.Token)
	}
	if !reflect.DeepEqual(names, want) {
		t.Fatal(names)
	}
	if !tk[1].Complete || tk[1].IsOption {
		t.Fatal("FOO=bar should be a complete non-option")
	}
}

func TestCombinedShortsStayJoined(t *testing.T) {
	if got := toks(t, "tar -xzf a.tar.gz"); !reflect.DeepEqual(got, []string{"tar", "-xzf", "a.tar.gz"}) {
		t.Fatal(got)
	}
}

func TestUnclosedQuoteIsIncomplete(t *testing.T) {
	got := ParseCommand(`git commit -m "hello`)
	last := got[len(got)-1]
	if last.Token != "hello" || last.Complete {
		t.Fatal(last)
	}
}

func TestTrailingSpaceEmitsNoTailToken(t *testing.T) {
	ts := ParseCommand("git ")
	if len(ts) != 1 || !ts[0].Complete {
		t.Fatal(ts)
	}
}

func TestPartialWordIncomplete(t *testing.T) {
	ts := ParseCommand("git ch")
	if len(ts) != 2 || ts[1].Complete {
		t.Fatal(ts)
	}
}

func TestPipeTakesLastSegment(t *testing.T) {
	if got := toks(t, "ls -la | grep foo"); !reflect.DeepEqual(got, []string{"grep", "foo"}) {
		t.Fatal(got)
	}
}

func TestQuotedSeparatorDoesNotSplitSegment(t *testing.T) {
	if got := toks(t, `git commit -m "a;b" --am`); !reflect.DeepEqual(got, []string{"git", "commit", "-m", "a;b", "--am"}) {
		t.Fatal(got)
	}
	if got := toks(t, `echo "a|b" x`); !reflect.DeepEqual(got, []string{"echo", "a|b", "x"}) {
		t.Fatal(got)
	}
	if got := toks(t, `echo "a;b" | grep foo`); !reflect.DeepEqual(got, []string{"grep", "foo"}) {
		t.Fatal(got)
	}
}

func TestEscapedBackslashLetsQuoteClose(t *testing.T) {
	if got := toks(t, `git commit -m "a\\" --am`); !reflect.DeepEqual(got, []string{"git", "commit", "-m", `a\\`, "--am"}) {
		t.Fatal(got)
	}
	ts := ParseCommand(`git commit -m "a\" --am`)
	if ts[len(ts)-1].Complete {
		t.Fatal("odd escape run should leave the string unterminated")
	}
}

func TestDoubleDashMarksRaw(t *testing.T) {
	ts := ParseCommand("git log -- file1 file2")
	var raw1, raw2 bool
	for _, x := range ts {
		if x.Token == "file1" {
			raw1 = x.IsRaw
		}
		if x.Token == "file2" {
			raw2 = x.IsRaw
		}
	}
	if !raw1 || !raw2 {
		t.Fatal("tokens after -- must be raw")
	}
}

func TestQuotedString(t *testing.T) {
	ts := ParseCommand(`git commit -m "hello world"`)
	msg := ts[len(ts)-1]
	if msg.Token != "hello world" || !msg.IsQuoted {
		t.Fatal(msg)
	}
}

func TestUpstreamParserParity(t *testing.T) {
	cases := []struct {
		name string
		line string
		want []string
	}{
		{"flag_with_value", "cmd --flag value", []string{"cmd", "--flag", "value"}},
		{"flag_equals_value", "cmd --flag=value", []string{"cmd", "--flag", "value"}},
		{"flag_equals_single_quoted", "cmd --flag='value' ", []string{"cmd", "--flag", "value"}},
		{"flag_equals_double_quoted", `cmd --flag="value" `, []string{"cmd", "--flag", "value"}},
		{"single_quoted_arg", "cmd 'value' ", []string{"cmd", "value"}},
		{"bare_value_arg", "cmd value ", []string{"cmd", "value"}},
		{"short_flag_space_value", "cmd -f value ", []string{"cmd", "-f", "value"}},
		{"short_flag_space_single_quoted", "cmd -f 'value' ", []string{"cmd", "-f", "value"}},
		{"short_flag_equals_double_quoted", `cmd -f="value" `, []string{"cmd", "-f", "value"}},
		{"short_flag_equals_incomplete_quote", "cmd -f='val", []string{"cmd", "-f", "val"}},
		{"short_flag_trailing_space", "cmd -f ", []string{"cmd", "-f"}},
		{"single_command_trailing_space", "cmd ", []string{"cmd"}},
		{"double_quoted_value", `cmd "value" `, []string{"cmd", "value"}},
		{"pipe_two_commands", "cmd1 | cmd2 ", []string{"cmd2"}},
		{"empty_single_quotes", "cmd '' ", []string{"cmd", ""}},
		{"empty_double_quotes", `cmd "" `, []string{"cmd", ""}},
		{"flag_equals_no_value", "cmd --flag=", []string{"cmd", "--flag", ""}},
		{"flag_equals_empty_single_quotes", "cmd --flag=''", []string{"cmd", "--flag", ""}},
		{"flag_equals_empty_double_quotes", `cmd --flag=""`, []string{"cmd", "--flag", ""}},
		{"two_quoted_args", `cmd 'hello' "world" `, []string{"cmd", "hello", "world"}},
		{"its_quote", `cmd "it's" `, []string{"cmd", "it's"}},
		{"multi_operator_chain", "cmd1 | cmd2 && cmd3 ; cmd4", []string{"cmd4"}},
		{"or_then_pipe", "cmd1 || cmd2 | cmd3", []string{"cmd3"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := toks(t, c.line); !reflect.DeepEqual(got, c.want) {
				t.Fatalf("%q: got %v want %v", c.line, got, c.want)
			}
		})
	}
}

func TestUpstreamParserProperties(t *testing.T) {
	// single_command: no trailing space → incomplete
	ts := ParseCommand("cmd")
	if len(ts) != 1 || ts[0].Complete {
		t.Fatal(ts)
	}
	// short_flag_alone is an option
	ts = ParseCommand("cmd -f")
	if len(ts) != 2 || !ts[1].IsOption {
		t.Fatal(ts)
	}
	// command_with_dash
	ts = ParseCommand("cmd1 -")
	last := ts[len(ts)-1]
	if last.Token != "-" || !last.IsOption {
		t.Fatal(last)
	}
	// emoji / empty / whitespace
	if ts = ParseCommand("\U0001F601"); len(ts) != 1 || ts[0].Token != "\U0001F601" {
		t.Fatal(ts)
	}
	if ts = ParseCommand(""); len(ts) != 0 {
		t.Fatal(ts)
	}
	if ts = ParseCommand("   "); len(ts) != 0 {
		t.Fatal(ts)
	}
	if ts = ParseCommand("cmd   "); len(ts) != 1 || !ts[0].Complete {
		t.Fatal(ts)
	}
	// mixed_quotes_double_then_single: unclosed quote stays incomplete
	ts = ParseCommand(`cmd "value' `)
	if ts[len(ts)-1].Complete {
		t.Fatal(ts)
	}
	// incomplete quotes
	for _, line := range []string{"cmd 'incomplete", `cmd "incomplete`} {
		if ts = ParseCommand(line); ts[len(ts)-1].Complete {
			t.Fatalf("%q should be incomplete", line)
		}
	}
	// tab splits
	if ts = ParseCommand("cmd\targ"); len(ts) < 2 {
		t.Fatal(ts)
	}
	// quote-continued
	if ts = ParseCommand(`cmd1 "item1"item2`); len(ts) < 2 {
		t.Fatal(ts)
	}
	if ts = ParseCommand(`cmd1 "item1"item2 item3`); len(ts) < 3 {
		t.Fatal(ts)
	}
	// short_flag_equals_value
	if got := toks(t, "cmd -f=value "); !reflect.DeepEqual(got, []string{"cmd", "-f", "value"}) {
		t.Fatal(got)
	}
	// short_flag_equals_empty
	ts = ParseCommand("cmd -f=")
	want := []string{"cmd", "-f", ""}
	got := toks(t, "cmd -f=")
	_ = want
	if !reflect.DeepEqual(got, want) {
		t.Fatal(got)
	}
	if ts[len(ts)-1].Complete {
		t.Fatal("empty value after = is incomplete")
	}
}

func TestPowerShellFlavor(t *testing.T) {
	ts := ParseCommandFor("Get-ChildItem my` file", FlavorPowerShell)
	last := ts[len(ts)-1]
	if last.Token != "my file" || last.Complete {
		t.Fatal(last)
	}
	ts = ParseCommandFor("echo `x", FlavorPowerShell)
	if ts[len(ts)-1].Token != "`x" {
		t.Fatal(ts)
	}
}

func TestSingleQuotedEscapeCharIsLiteral(t *testing.T) {
	for _, line := range []string{`echo 'a\' | git ch`, `echo 'a\' ; git ch`} {
		if got := toks(t, line); !reflect.DeepEqual(got, []string{"git", "ch"}) {
			t.Fatalf("%q: %v", line, got)
		}
	}
	if got := toks(t, `echo 'a\' next`); !reflect.DeepEqual(got, []string{"echo", `a\`, "next"}) {
		t.Fatal(got)
	}
}

func TestFishFlavor(t *testing.T) {
	if got := toks2(t, `echo 'a\'|b' | git ch`, FlavorFish); !reflect.DeepEqual(got, []string{"git", "ch"}) {
		t.Fatal(got)
	}
	ts := ParseCommandFor(`echo 'a\' | git ch`, FlavorFish)
	if ts[0].Token != "echo" {
		t.Fatal(ts)
	}
	ts = ParseCommandFor("echo `literal | git ch", FlavorFish)
	if ts[0].Token != "git" {
		t.Fatal(ts)
	}
}

func toks2(t *testing.T, line string, flavor ShellFlavor) []string {
	t.Helper()
	var out []string
	for _, tk := range ParseCommandFor(line, flavor) {
		out = append(out, tk.Token)
	}
	return out
}

func TestCmdFlavor(t *testing.T) {
	ts := ParseCommandFor("dir my^ file", FlavorCmd)
	last := ts[len(ts)-1]
	if last.Token != "my file" || last.Complete {
		t.Fatal(last)
	}
	if got := toks2(t, "dir 'a b'", FlavorCmd); !reflect.DeepEqual(got, []string{"dir", "'a", "b'"}) {
		t.Fatal(got)
	}
}

func TestAttachedWordProvenance(t *testing.T) {
	cases := []struct {
		line     string
		value    string
		length   int
		parts    int
		complete bool
	}{
		{"cmd --flag=va", "--flag=va", 9, 2, false},
		{`cmd --flag="va lue" `, "--flag=va lue", 15, 2, true},
		{"cmd --flag= value", "--flag=", 7, 1, true},
		{"cmd --outer=--flag=va", "--outer=--flag=va", 17, 3, false},
	}
	for _, c := range cases {
		tokens := ParseCommand(c.line)
		u := tokens[1].Unsplit
		if u == nil {
			t.Fatalf("%q: expected unsplit word", c.line)
		}
		wt := u.WholeToken()
		if wt.Token != c.value {
			t.Fatalf("%q: word %q want %q", c.line, wt.Token, c.value)
		}
		if wt.TokenLength != c.length {
			t.Fatalf("%q: length %d want %d", c.line, wt.TokenLength, c.length)
		}
		if u.Parts != c.parts {
			t.Fatalf("%q: parts %d want %d", c.line, u.Parts, c.parts)
		}
		if wt.Complete != c.complete {
			t.Fatalf("%q: complete %v want %v", c.line, wt.Complete, c.complete)
		}
	}
}

func TestLongEscapeRunsPreserveParity(t *testing.T) {
	for _, tc := range []struct {
		esc    rune
		flavor ShellFlavor
	}{{'\\', FlavorPosix}, {'`', FlavorPowerShell}, {'^', FlavorCmd}} {
		even := "echo " + stringsRepeat(tc.esc, 16000) + "| git ch"
		if ParseCommandFor(even, tc.flavor)[0].Token != "git" {
			t.Fatalf("even run %q", string(tc.esc))
		}
		odd := "echo " + stringsRepeat(tc.esc, 16001) + "| git ch"
		if ParseCommandFor(odd, tc.flavor)[0].Token != "echo" {
			t.Fatalf("odd run %q", string(tc.esc))
		}
	}
}

func stringsRepeat(r rune, n int) string {
	out := make([]rune, n)
	for i := range n {
		out[i] = r
	}
	return string(out)
}
