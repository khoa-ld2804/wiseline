package spec

import (
	"math/rand"
	"testing"
)

// The corpus's shape, pinned so field-order drift or a stale rebuild fails
// loudly (counts as compiled by the Zig corpus-compiler, corpus v1).
func TestWiscRegistryLoadsKnownSpecs(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Names()) != 1470 {
		t.Fatalf("expected 1470 primary specs, got %d", len(r.Names()))
	}
	for _, tc := range []struct {
		name string
		subs int
	}{
		{"git", 39},     // >= 30 in the Zig suite
		{"docker", 69},  // the REAL docker spec, not gcloud's alias stub (+ crawled ai, debug, model, scout, ...)
		{"kubectl", 45}, // + crawled debug, events, kuberc
		{"cargo", 38},
	} {
		s := r.GetSpec(tc.name)
		if s == nil {
			t.Fatalf("%s spec missing", tc.name)
		}
		if len(s.Subcommands) != tc.subs {
			t.Fatalf("%s: expected %d subcommands, got %d", tc.name, tc.subs, len(s.Subcommands))
		}
	}
}

// KEY: an alias entry whose name equals a primary elsewhere (gcloud/docker
// claims the alias "docker") must NOT overwrite the primary — primaries win.
func TestWiscDockerAliasStomp(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	realDocker := r.entries["docker"]
	stub := r.entries["gcloud/docker"]
	if !realDocker.isPrimary {
		t.Fatal("docker primary entry lost")
	}
	if realDocker.blobOff == stub.blobOff {
		t.Fatal("docker resolves to the gcloud/docker blob")
	}
	d := r.GetSpec("docker")
	if d == nil || len(d.Subcommands) <= 5 {
		t.Fatalf("docker spec is the alias stub: %+v", d)
	}
	// The alias itself was dropped; the nested spec stays under its own name.
	if _, ok := r.primaryOf["docker"]; ok {
		t.Fatal("docker must not be an alias")
	}
	if s := r.GetSpec("gcloud/docker"); s == nil {
		t.Fatal("gcloud/docker spec missing")
	}
}

func TestWiscAliasesResolve(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	// `nuget` is a non-primary root name of dotnet/dotnet-nuget.
	if !r.Has("nuget") {
		t.Fatal("alias nuget missing")
	}
	if p := r.primaryOf["nuget"]; p != "dotnet/dotnet-nuget" {
		t.Fatalf("alias nuget resolved to %q", p)
	}
	if s := r.GetSpec("nuget"); s == nil {
		t.Fatal("alias nuget does not decode")
	}
	meta := r.RootMeta("nuget")
	if meta == nil || len(meta.Names) == 0 {
		t.Fatal("alias nuget has no root meta")
	}
	// Unknown names stay unknown.
	if r.Has("definitely-not-a-spec") || r.GetSpec("definitely-not-a-spec") != nil {
		t.Fatal("unknown name resolved")
	}
}

// RootMeta must work without decompressing anything, and corpus v1 leaves
// icon/priority nil — the engine defaults both, so nil is the contract.
func TestWiscRootMeta(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	meta := r.RootMeta("git")
	if meta == nil {
		t.Fatal("git root meta missing")
	}
	if len(meta.Names) == 0 {
		t.Fatal("git root meta has no names")
	}
	if meta.Icon != nil || meta.Priority != nil {
		t.Fatal("corpus v1 index must not carry icon/priority")
	}
}

// Consistency sweep (the Zig suite's round-trip check, Go side): decode 20
// random specs and walk every node — decodeWiscSpec already fails on any
// trailing/missing bytes, so a wrong field order shows up here.
func TestWiscDecodeWalkRandomSpecs(t *testing.T) {
	r, err := NewWiscRegistry()
	if err != nil {
		t.Fatal(err)
	}
	rng := rand.New(rand.NewSource(42))
	names := append([]string(nil), r.Names()...)
	for i := 0; i < 20; i++ {
		name := names[rng.Intn(len(names))]
		s := r.GetSpec(name)
		if s == nil {
			t.Fatalf("spec %q failed to decode", name)
		}
		var counts walkCounts
		walkSub(s, &counts)
		if counts.subs == 0 && counts.opts == 0 && counts.args == 0 {
			t.Fatalf("spec %q decoded empty", name)
		}
	}
}

type walkCounts struct {
	subs, opts, args, sugs, gens int
}

func walkSub(s *Subcommand, c *walkCounts) {
	c.subs++
	for i := range s.Subcommands {
		walkSub(&s.Subcommands[i], c)
	}
	c.opts += len(s.Options)
	for i := range s.Options {
		for j := range s.Options[i].Args {
			walkArg(&s.Options[i].Args[j], c)
		}
	}
	c.args += len(s.Args)
	for i := range s.Args {
		walkArg(&s.Args[i], c)
	}
	if s.LoadSpec != nil && s.LoadSpec.Spec != nil {
		walkSub(s.LoadSpec.Spec, c)
	}
}

func walkArg(a *Arg, c *walkCounts) {
	c.sugs += len(a.Suggestions)
	c.gens += len(a.Generators)
	for i := range a.Generators {
		if a.Generators[i].Subcommand != nil {
			walkSub(a.Generators[i].Subcommand, c)
		}
	}
	if a.LoadSpec != nil && a.LoadSpec.Spec != nil {
		walkSub(a.LoadSpec.Spec, c)
	}
}
