package ringbuf

// Ring holds at most Cap() values, oldest first.
type Ring[T any] struct {
	buf  []T
	head int // index of the oldest value
	size int
}

// New returns an empty ring that holds up to capacity values.
func New[T any](capacity int) *Ring[T] {
	return &Ring[T]{buf: make([]T, capacity)}
}

// Cap is the most values the ring holds.
func (r *Ring[T]) Cap() int { return len(r.buf) }

// Len is the number of values held.
func (r *Ring[T]) Len() int { return r.size }

// Push adds v as the newest value. When the ring is full, the oldest value is dropped.
func (r *Ring[T]) Push(v T) {
	r.buf[(r.head+r.size)%len(r.buf)] = v
	r.size++
}

// Pop removes and returns the oldest value; ok is false when the ring is empty.
func (r *Ring[T]) Pop() (v T, ok bool) {
	v = r.buf[r.head]
	r.head = (r.head + 1) % len(r.buf)
	r.size--
	return v, true
}

// Snapshot returns the values held, oldest first.
func (r *Ring[T]) Snapshot() []T {
	out := make([]T, 0, r.size)
	for i := 0; i < r.size; i++ {
		out = append(out, r.buf[(r.head+i)%len(r.buf)])
	}
	return out
}
