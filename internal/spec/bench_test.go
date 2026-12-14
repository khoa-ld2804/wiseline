package spec

import "testing"

func BenchmarkNewRegistry(b *testing.B) {
	for b.Loop() {
		r, err := NewRegistry()
		if err != nil {
			b.Fatal(err)
		}
		_ = r.Names()[0]
	}
}

func BenchmarkGetSpecCold(b *testing.B) {
	r, _ := NewRegistry()
	b.ResetTimer()
	for b.Loop() {
		r.parsed = map[string]*Subcommand{} // simulate cold
		_ = r.GetSpec("kubectl")
	}
}

func BenchmarkGetSpecWarm(b *testing.B) {
	r, _ := NewRegistry()
	_ = r.GetSpec("kubectl")
	b.ResetTimer()
	for b.Loop() {
		_ = r.GetSpec("kubectl")
	}
}
