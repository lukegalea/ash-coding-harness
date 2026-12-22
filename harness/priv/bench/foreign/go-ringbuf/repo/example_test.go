package ringbuf_test

import (
	"fmt"

	"example.com/ringbuf"
)

func Example() {
	r := ringbuf.New[string](2)
	r.Push("a")
	r.Push("b")
	v, _ := r.Pop()
	fmt.Println(v, r.Snapshot())
	// Output: a [b]
}
