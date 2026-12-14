package spec

import (
	"testing"
	"time"
)

func TestWiscRegistryLoadsGit(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	git := r.GetSpec("git")
	if git == nil {
		t.Fatal("git spec missing from corpus")
	}
	if len(git.Subcommands) < 30 {
		t.Fatalf("git spec too small: %d subcommands", len(git.Subcommands))
	}
	// aliased root lookup
	if r.GetSpec("docker") == nil {
		t.Fatal("docker spec missing")
	}
}

func TestResolveGitPartial(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	git := r.GetSpec("git")
	tokens := ParseCommand("git ch")
	res := ResolveWithRegistry(git, tokens, r, false)
	if res.Subcommand == nil || res.Subcommand.Name() != "git" {
		t.Fatalf("resolved to %v", res.Subcommand)
	}
	if res.ActivePartial == nil || res.ActivePartial.Token != "ch" {
		t.Fatalf("active partial: %+v", res.ActivePartial)
	}
	// `git ch` should expose checkout among candidates
	found := false
	for _, s := range res.Subcommand.Subcommands {
		if s.Matches("checkout") {
			found = true
		}
	}
	if !found {
		t.Fatal("checkout subcommand missing")
	}
}

func TestResolveSubcommandOptions(t *testing.T) {
	r, _ := NewWiscRegistry()
	git := r.GetSpec("git")
	tokens := ParseCommand("git status --")
	res := ResolveWithRegistry(git, tokens, r, false)
	if res.Subcommand.Name() != "status" {
		t.Fatalf("expected status, got %q", res.Subcommand.Name())
	}
	if len(res.PersistentOptions) == 0 {
		t.Fatal("status should expose options")
	}
}

func TestResolveUnknownOptionSkipped(t *testing.T) {
	r, _ := NewWiscRegistry()
	git := r.GetSpec("git")
	tokens := ParseCommand("git --bogus status --sh")
	res := ResolveWithRegistry(git, tokens, r, false)
	if res.Subcommand.Name() != "status" {
		t.Fatalf("unknown option aborted resolution: %q", res.Subcommand.Name())
	}
}

func TestResolveUnknownWordStops(t *testing.T) {
	r, _ := NewWiscRegistry()
	git := r.GetSpec("git")
	tokens := ParseCommand("git chekout ")
	res := ResolveWithRegistry(git, tokens, r, false)
	if len(res.Subcommand.Subcommands) != 0 {
		t.Fatal("unknown word must not offer subcommands")
	}
	if !res.ArgsDepleted {
		t.Fatal("unknown word depletes args")
	}
}

func TestRegistryLookupPerf(t *testing.T) {
	r, _ := NewWiscRegistry()
	// cold lookup + parse of one spec must stay in the tens of ms
	start := nowMs()
	_ = r.GetSpec("kubectl")
	if d := nowMs() - start; d > 500 {
		t.Fatalf("cold spec load took %dms", d)
	}
	start = nowMs()
	for _, n := range r.Names()[:200] {
		_ = r.Has(n)
	}
	if d := nowMs() - start; d > 100 {
		t.Fatalf("200 lookups took %dms", d)
	}
}

func nowMs() int64 { return time.Now().UnixMilli() }
