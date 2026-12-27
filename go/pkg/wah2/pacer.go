package wah2

import (
	"sync"
	"time"
)

// TokenBucketPacer enforces anti-ban outbound message pacing for consumer WhatsApp accounts.
type TokenBucketPacer struct {
	mu       sync.Mutex
	burst    float64
	interval time.Duration
	tokens   float64
	last     time.Time
}

// NewTokenBucketPacer creates a pacer (recommended: burst=2, interval=1500ms).
func NewTokenBucketPacer(burst int, interval time.Duration) *TokenBucketPacer {
	if burst < 1 {
		burst = 1
	}
	if interval <= 0 {
		interval = 1500 * time.Millisecond
	}
	return &TokenBucketPacer{
		burst:    float64(burst),
		interval: interval,
		tokens:   float64(burst),
		last:     time.Now(),
	}
}

// Wait blocks until a token is available or stopCh is closed. Returns false if stopped.
func (p *TokenBucketPacer) Wait(stopCh <-chan struct{}) bool {
	for {
		select {
		case <-stopCh:
			return false
		default:
		}
		p.mu.Lock()
		now := time.Now()
		elapsed := now.Sub(p.last)
		p.last = now
		p.tokens += elapsed.Seconds() / p.interval.Seconds()
		if p.tokens > p.burst {
			p.tokens = p.burst
		}
		if p.tokens >= 1.0 {
			p.tokens -= 1.0
			p.mu.Unlock()
			return true
		}
		need := (1.0 - p.tokens) * p.interval.Seconds()
		p.mu.Unlock()

		waitDur := time.Duration(need * float64(time.Second))
		if waitDur > 250*time.Millisecond {
			waitDur = 250 * time.Millisecond
		}
		timer := time.NewTimer(waitDur)
		select {
		case <-stopCh:
			timer.Stop()
			return false
		case <-timer.C:
		}
	}
}

// BatchCoalescer collects outbound frames over an adaptive window before calling flushFn.
type BatchCoalescer struct {
	mu             sync.Mutex
	interactiveDur time.Duration
	bulkDur        time.Duration
	maxBatch       int
	buf            []Frame
	timer          *time.Timer
	flushFn        func([]Frame)
}

// NewBatchCoalescer creates a coalescer (typical: interactive=80ms, bulk=250ms, maxBatch=32).
func NewBatchCoalescer(interactive, bulk time.Duration, maxBatch int, flushFn func([]Frame)) *BatchCoalescer {
	if maxBatch < 1 {
		maxBatch = 32
	}
	return &BatchCoalescer{
		interactiveDur: interactive,
		bulkDur:        bulk,
		maxBatch:       maxBatch,
		flushFn:        flushFn,
	}
}

// Push adds a frame to the coalescing buffer.
func (b *BatchCoalescer) Push(f Frame) {
	var immediate []Frame
	b.mu.Lock()
	b.buf = append(b.buf, f)
	if len(b.buf) >= b.maxBatch {
		immediate = b.buf
		b.buf = nil
		if b.timer != nil {
			b.timer.Stop()
			b.timer = nil
		}
	} else if b.timer == nil {
		delay := b.bulkDur
		if f.Flags&FlagUrgent != 0 {
			delay = b.interactiveDur
		}
		b.timer = time.AfterFunc(delay, b.Flush)
	}
	b.mu.Unlock()
	if len(immediate) > 0 && b.flushFn != nil {
		b.flushFn(immediate)
	}
}

// Flush immediately drains any buffered frames to flushFn.
func (b *BatchCoalescer) Flush() {
	b.mu.Lock()
	if b.timer != nil {
		b.timer.Stop()
		b.timer = nil
	}
	if len(b.buf) == 0 {
		b.mu.Unlock()
		return
	}
	batch := b.buf
	b.buf = nil
	b.mu.Unlock()
	if b.flushFn != nil {
		b.flushFn(batch)
	}
}
