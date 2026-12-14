package spec

import "testing"

func BenchmarkNewWiscRegistry(b *testing.B) {
	for b.Loop() {
		r, err := NewWiscRegistry()
		if err != nil {
			b.Fatal(err)
		}
		_ = r.Names()[0]
	}
}

func BenchmarkGetSpecCold(b *testing.B) {
	r, _ := NewWiscRegistry()
	b.ResetTimer()
	for b.Loop() {
		r.mu.Lock()
		r.parsed = map[string]*Subcommand{} // simulate cold
		r.mu.Unlock()
		_ = r.GetSpec("kubectl")
	}
}

func BenchmarkGetSpecWarm(b *testing.B) {
	r, _ := NewWiscRegistry()
	_ = r.GetSpec("kubectl")
	b.ResetTimer()
	for b.Loop() {
		_ = r.GetSpec("kubectl")
	}
}
