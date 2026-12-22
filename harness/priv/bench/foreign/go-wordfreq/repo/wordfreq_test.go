package wordfreq

import (
	"os"
	"reflect"
	"testing"
)

func TestCaseAndPunctuationDoNotMakeNewWords(t *testing.T) {
	got := Top("Go go, GO! gopher", 2)
	want := []Entry{{"go", 3}, {"gopher", 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestTiesAreAlphabetical(t *testing.T) {
	for i := 0; i < 20; i++ {
		got := Top("pear apple fig apple fig pear", 3)
		want := []Entry{{"apple", 2}, {"fig", 2}, {"pear", 2}}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
}

func TestSample(t *testing.T) {
	text, err := os.ReadFile("testdata/sample.txt")
	if err != nil {
		t.Fatal(err)
	}
	got := Top(string(text), 4)
	want := []Entry{{"the", 6}, {"cat", 2}, {"dog", 2}, {"don't", 2}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}
