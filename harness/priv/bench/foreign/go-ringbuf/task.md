---
title: Make the ring buffer drop its oldest value when full
test: go test ./...
scope:
  - ring.go
---
`Ring` in `ring.go` is meant to keep the most recent `Cap()` values, but pushing past capacity
corrupts it: after pushing 1 to 5 into a ring of capacity 3, `Len()` is 5 and `Snapshot()` is wrong.
`Pop()` on an empty ring reports a value and drives `Len()` negative.

Required behaviour:

- `Push` on a full ring drops the oldest value; `Len()` never exceeds `Cap()`.
- `Pop` returns the oldest value and `true`, or the zero value and `false` on an empty ring, which it
  leaves unchanged.
- `Snapshot` returns a new slice of the values held, oldest first; changing it does not change the
  ring.
- `New` panics when the capacity is less than 1.

Keep the exported API as it is. Do not change the tests.
