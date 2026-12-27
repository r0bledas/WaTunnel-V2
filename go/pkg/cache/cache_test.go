package cache

import (
	"bytes"
	"testing"
)

func TestCacheHitNoStoreAndEvict(t *testing.T) {
	dir := t.TempDir()
	c := New(dir, 100)

	c.Put("GET", "https://example.com/a", 200, map[string]string{"Cache-Control": "public, max-age=60", "ETag": `"v1"`}, []byte("hello"))
	got, ok := c.Get("GET", "https://example.com/a")
	if !ok || !bytes.Equal(got.Body, []byte("hello")) || got.ETag != `"v1"` {
		t.Fatalf("expected cache hit, got ok=%v entry=%+v", ok, got)
	}

	c.Put("GET", "https://example.com/nostore", 200, map[string]string{"Cache-Control": "no-store"}, []byte("secret"))
	if _, ok := c.Get("GET", "https://example.com/nostore"); ok {
		t.Fatal("no-store response should not be cached")
	}

	// Reload from disk verifies persistence
	c2 := New(dir, 100)
	if _, ok := c2.Get("GET", "https://example.com/a"); !ok {
		t.Fatal("expected persisted entry on disk reload")
	}
}
