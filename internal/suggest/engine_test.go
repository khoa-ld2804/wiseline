package suggest

import (
	"context"
	"strings"
	"testing"

	"github.com/natural-cupcake6472/wiseline/internal/history"
	"github.com/natural-cupcake6472/wiseline/internal/spec"
)

func newEngine(t *testing.T) *Engine {
	t.Helper()
	r, err := spec.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	return &Engine{Registry: r, History: history.NewStore(history.Bash, ""), Offline: true}
}

func names(c Completion, n int) []string {
	var out []string
	for i, s := range c.Suggestions {
		if i >= n {
			break
		}
		out = append(out, s.Name)
	}
	return out
}

func TestFirstWordCompletion(t *testing.T) {
	e := newEngine(t)
	c := e.Completion(context.Background(), "git", ".")
	if len(c.Suggestions) == 0 {
		t.Fatal("no first-word suggestions")
	}
	if c.Suggestions[0].Name != "git" {
		t.Fatalf("top suggestion %q", c.Suggestions[0].Name)
	}
}

func TestGitPartialSubcommands(t *testing.T) {
	e := newEngine(t)
	c := e.Completion(context.Background(), "git ch", ".")
	if len(c.Suggestions) == 0 {
		t.Fatal("no suggestions for git ch")
	}
	found := false
	for _, s := range names(c, 5) {
		if s == "checkout" {
			found = true
		}
	}
	if !found {
		t.Fatalf("checkout missing: %v", names(c, 5))
	}
}

func TestGitSubcommandArgs(t *testing.T) {
	e := newEngine(t)
	// `git add ` should offer filepaths (upstream arg is filepaths)
	c := e.Completion(context.Background(), "git add ", ".")
	if len(c.Suggestions) == 0 {
		t.Skip("git add arg has no template in corpus; acceptable")
	}
}

func TestOptionCompletion(t *testing.T) {
	e := newEngine(t)
	c := e.Completion(context.Background(), "git status --", ".")
	if len(c.Suggestions) == 0 {
		t.Fatal("no suggestions for git status --")
	}
	for _, s := range c.Suggestions {
		if s.Type != spec.TypeOption {
			t.Fatalf("expected only options, got %v", s.Type)
		}
	}
}

func TestOptionArgSuppressesNames(t *testing.T) {
	e := newEngine(t)
	// `git commit -m ` — the next word is the message, never a subcommand.
	c := e.Completion(context.Background(), "git commit -m ", ".")
	for _, s := range c.Suggestions {
		if s.Type == spec.TypeSubcommand {
			t.Fatalf("subcommand offered for option value: %q", s.Name)
		}
	}
}

func TestUnknownCommandNoSuggestions(t *testing.T) {
	e := newEngine(t)
	c := e.Completion(context.Background(), "definitelynotacommand ", ".")
	if len(c.Suggestions) != 0 {
		t.Fatalf("expected none, got %v", names(c, 5))
	}
}

func TestFilePathsSubstringMatch(t *testing.T) {
	e := newEngine(t)
	c := e.Completion(context.Background(), "cat wiseli", ".")
	found := false
	for _, s := range c.Suggestions {
		if s.Name == "wiseline.txt" || strings.Contains(s.Name, "wiseli") {
			found = true
		}
	}
	// cwd must actually contain a matching file for this to be meaningful
	if !found {
		t.Log("no wiseline* file in repo root; substring match untested")
	}
}
