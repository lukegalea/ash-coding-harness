# ringbuf

A fixed-capacity ring buffer that keeps the most recent values.

```go
r := ringbuf.New[int](3)
for i := 1; i <= 5; i++ {
	r.Push(i)
}
r.Snapshot() // [3 4 5]
```

Run the tests with `go test ./...`.
