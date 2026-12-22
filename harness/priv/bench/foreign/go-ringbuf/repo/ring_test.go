package ringbuf

import (
	"reflect"
	"testing"
)

func TestPushUnderCapacity(t *testing.T) {
	r := New[int](3)
	r.Push(1)
	r.Push(2)
	if r.Len() != 2 || !reflect.DeepEqual(r.Snapshot(), []int{1, 2}) {
		t.Fatalf("len %d snapshot %v", r.Len(), r.Snapshot())
	}
}

func TestPushOverCapacityDropsTheOldest(t *testing.T) {
	r := New[int](3)
	for i := 1; i <= 5; i++ {
		r.Push(i)
	}
	if r.Len() != 3 {
		t.Fatalf("len %d, want 3", r.Len())
	}
	if got := r.Snapshot(); !reflect.DeepEqual(got, []int{3, 4, 5}) {
		t.Fatalf("snapshot %v, want [3 4 5]", got)
	}
}

func TestPopEmpty(t *testing.T) {
	r := New[string](2)
	if v, ok := r.Pop(); ok || v != "" {
		t.Fatalf("pop on empty: %q %v", v, ok)
	}
	if r.Len() != 0 {
		t.Fatalf("len %d after pop on empty", r.Len())
	}
}
