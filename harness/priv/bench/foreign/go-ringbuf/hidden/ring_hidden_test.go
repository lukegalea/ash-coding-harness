package ringbuf

import (
	"reflect"
	"testing"
)

func TestHiddenPopAfterOverwriteReturnsOldestSurvivor(t *testing.T) {
	r := New[int](3)
	for i := 1; i <= 7; i++ {
		r.Push(i)
	}
	for _, want := range []int{5, 6, 7} {
		v, ok := r.Pop()
		if !ok || v != want {
			t.Fatalf("pop %d %v, want %d", v, ok, want)
		}
	}
	if _, ok := r.Pop(); ok {
		t.Fatal("pop past empty reported a value")
	}
}

func TestHiddenInterleavedAgainstAModel(t *testing.T) {
	r := New[int](4)
	var model []int
	seq := []int{1, 1, 1, 0, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 0, 1}
	next := 100
	for step, push := range seq {
		if push == 1 {
			r.Push(next)
			model = append(model, next)
			if len(model) > 4 {
				model = model[1:]
			}
			next++
		} else {
			v, ok := r.Pop()
			if len(model) == 0 {
				if ok {
					t.Fatalf("step %d: pop on empty returned %d", step, v)
				}
			} else {
				if !ok || v != model[0] {
					t.Fatalf("step %d: pop %d %v, want %d", step, v, ok, model[0])
				}
				model = model[1:]
			}
		}
		got := r.Snapshot()
		if len(model) == 0 {
			if len(got) != 0 {
				t.Fatalf("step %d: snapshot %v, want empty", step, got)
			}
		} else if !reflect.DeepEqual(got, model) {
			t.Fatalf("step %d: snapshot %v, want %v", step, got, model)
		}
		if r.Len() != len(model) {
			t.Fatalf("step %d: len %d, want %d", step, r.Len(), len(model))
		}
	}
}

func TestHiddenCapacityOne(t *testing.T) {
	r := New[string](1)
	r.Push("x")
	r.Push("y")
	if got := r.Snapshot(); !reflect.DeepEqual(got, []string{"y"}) {
		t.Fatalf("snapshot %v", got)
	}
	if r.Cap() != 1 {
		t.Fatalf("cap %d", r.Cap())
	}
}

func TestHiddenSnapshotIsACopy(t *testing.T) {
	r := New[int](2)
	r.Push(1)
	r.Push(2)
	s := r.Snapshot()
	s[0] = 99
	if got := r.Snapshot(); !reflect.DeepEqual(got, []int{1, 2}) {
		t.Fatalf("ring changed through its snapshot: %v", got)
	}
}

func TestHiddenNewRefusesNonPositiveCapacity(t *testing.T) {
	for _, c := range []int{0, -1} {
		func() {
			defer func() {
				if recover() == nil {
					t.Fatalf("New(%d) did not panic", c)
				}
			}()
			New[int](c)
		}()
	}
}
