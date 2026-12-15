package spec

import (
	"encoding/json"
	"testing"
)

func TestOptionPlaceholderNames(t *testing.T) {
	var o Opt
	if err := json.Unmarshal([]byte(`{"name":["-e","--execute=COMMAND"]}`), &o); err != nil {
		t.Fatal(err)
	}
	if len(o.Names) != 2 || o.Names[1] != "--execute=COMMAND" {
		t.Fatalf("display names rewritten: %v", o.Names)
	}
	for _, tok := range []string{"--execute", "--execute=COMMAND", "-e"} {
		if !o.Matches(tok) {
			t.Fatalf("option did not match %q", tok)
		}
	}
	if o.Matches("--execute-other") {
		t.Fatal("matched unrelated option")
	}
	if !NameEq("--execute", "--execute=COMMAND") || !NameEq("--execute=COMMAND", "--execute") {
		t.Fatal("NameEq did not tolerate placeholder form")
	}
	if NameEq("--execute", "--exec") {
		t.Fatal("NameEq matched a different prefix")
	}
}
