package gen

import (
	"os"
	"path/filepath"
	"testing"
)

func TestListExtensionFilepaths(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"z.js", "a.js", ".h.js", "b.txt", "A.JS"} {
		if err := os.WriteFile(filepath.Join(dir, name), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for _, d := range []string{"zdir", "adir", ".hid"} {
		if err := os.Mkdir(filepath.Join(dir, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	got := TemplateSuggestionsExt("filepaths", dir, "", nil, nil, true, []string{"mjs", "js", "cjs"})
	want := []string{"a.js", "z.js", ".h.js", "adir", "zdir", ".hid", ".."}
	if len(got) != len(want) {
		t.Fatalf("got %d suggestions, want %d: %+v", len(got), len(want), got)
	}
	for i, name := range want {
		if got[i].Name != name {
			t.Fatalf("index %d: got %q want %q", i, got[i].Name, name)
		}
	}
	partial := TemplateSuggestionsExt("filepaths", dir, "a", nil, nil, true, []string{"mjs", "js", "cjs"})
	wantPartial := []string{"a.js", "adir"}
	if len(partial) != len(wantPartial) {
		t.Fatalf("partial: got %d suggestions, want %d: %+v", len(partial), len(wantPartial), partial)
	}
	for i, name := range wantPartial {
		if partial[i].Name != name {
			t.Fatalf("partial index %d: got %q want %q", i, partial[i].Name, name)
		}
	}
}
