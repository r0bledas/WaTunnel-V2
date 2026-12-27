package cache

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

var maxAgeRe = regexp.MustCompile(`(?i)max-age=(\d+)`)

// Entry stores a cached HTTP response on disk/memory.
type Entry struct {
	Key       string            `json:"key"`
	Status    int               `json:"status"`
	Headers   map[string]string `json:"headers"`
	Body      []byte            `json:"body"`
	ETag      string            `json:"etag,omitempty"`
	ExpiresAt time.Time         `json:"expires_at"`
	LastUsed  time.Time         `json:"last_used"`
	Size      int               `json:"size"`
}

// Cache is a thread-safe LRU HTTP response cache honoring ETag and Cache-Control: max-age.
type Cache struct {
	mu       sync.Mutex
	dir      string
	maxBytes int64
	curBytes int64
	entries  map[string]*Entry
}

// New creates a cache stored optionally under dir (in-memory only if dir == "").
func New(dir string, maxBytes int64) *Cache {
	if maxBytes <= 0 {
		maxBytes = 50 * 1024 * 1024
	}
	c := &Cache{
		dir:      dir,
		maxBytes: maxBytes,
		entries:  make(map[string]*Entry),
	}
	if dir != "" {
		_ = os.MkdirAll(dir, 0o755)
		c.loadDisk()
	}
	return c
}

func keyHash(method, url string) string {
	sum := sha256.Sum256([]byte(strings.ToUpper(method) + " " + url))
	return hex.EncodeToString(sum[:16])
}

func parseMaxAge(cc string) (time.Duration, bool) {
	if cc == "" {
		return 0, false
	}
	low := strings.ToLower(cc)
	if strings.Contains(low, "no-store") || strings.Contains(low, "no-cache") {
		return 0, false
	}
	m := maxAgeRe.FindStringSubmatch(cc)
	if len(m) != 2 {
		return 0, false
	}
	sec, err := strconv.Atoi(m[1])
	if err != nil || sec <= 0 {
		return 0, false
	}
	return time.Duration(sec) * time.Second, true
}

func headerGetCI(h map[string]string, name string) string {
	for k, v := range h {
		if strings.EqualFold(k, name) {
			return v
		}
	}
	return ""
}

// Get returns a fresh cached entry if available and not expired.
func (c *Cache) Get(method, url string) (*Entry, bool) {
	if !strings.EqualFold(method, "GET") && !strings.EqualFold(method, "HEAD") {
		return nil, false
	}
	k := keyHash(method, url)
	now := time.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.entries[k]
	if !ok {
		return nil, false
	}
	if now.After(e.ExpiresAt) {
		delete(c.entries, k)
		c.curBytes -= int64(e.Size)
		if c.dir != "" {
			_ = os.Remove(filepath.Join(c.dir, k+".json"))
		}
		return nil, false
	}
	e.LastUsed = now
	cp := *e
	cp.Body = append([]byte(nil), e.Body...)
	return &cp, true
}

// Put stores a cacheable HTTP response (200/301/404 with positive max-age).
func (c *Cache) Put(method, url string, status int, headers map[string]string, body []byte) {
	if !strings.EqualFold(method, "GET") || (status != 200 && status != 301 && status != 404) {
		return
	}
	ttl, ok := parseMaxAge(headerGetCI(headers, "Cache-Control"))
	if !ok || int64(len(body)) > c.maxBytes/4 {
		return
	}
	k := keyHash(method, url)
	now := time.Now()
	hdrCopy := make(map[string]string, len(headers))
	for hk, hv := range headers {
		hdrCopy[hk] = hv
	}
	e := &Entry{
		Key:       k,
		Status:    status,
		Headers:   hdrCopy,
		Body:      append([]byte(nil), body...),
		ETag:      headerGetCI(headers, "ETag"),
		ExpiresAt: now.Add(ttl),
		LastUsed:  now,
		Size:      len(body),
	}

	c.mu.Lock()
	if old, exists := c.entries[k]; exists {
		c.curBytes -= int64(old.Size)
	}
	c.entries[k] = e
	c.curBytes += int64(e.Size)
	c.evictLocked()
	c.mu.Unlock()

	if c.dir != "" {
		if raw, err := json.Marshal(e); err == nil {
			_ = os.WriteFile(filepath.Join(c.dir, k+".json"), raw, 0o644)
		}
	}
}

func (c *Cache) evictLocked() {
	if c.curBytes <= c.maxBytes {
		return
	}
	list := make([]*Entry, 0, len(c.entries))
	for _, e := range c.entries {
		list = append(list, e)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].LastUsed.Before(list[j].LastUsed)
	})
	for _, e := range list {
		if c.curBytes <= c.maxBytes {
			break
		}
		delete(c.entries, e.Key)
		c.curBytes -= int64(e.Size)
		if c.dir != "" {
			_ = os.Remove(filepath.Join(c.dir, e.Key+".json"))
		}
	}
}

func (c *Cache) loadDisk() {
	des, err := os.ReadDir(c.dir)
	if err != nil {
		return
	}
	now := time.Now()
	for _, de := range des {
		if de.IsDir() || !strings.HasSuffix(de.Name(), ".json") {
			continue
		}
		p := filepath.Join(c.dir, de.Name())
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var e Entry
		if err := json.Unmarshal(raw, &e); err != nil || now.After(e.ExpiresAt) {
			_ = os.Remove(p)
			continue
		}
		c.entries[e.Key] = &e
		c.curBytes += int64(e.Size)
	}
}
