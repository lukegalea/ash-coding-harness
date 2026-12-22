package wordfreq

import (
	"reflect"
	"testing"
)

func TestHiddenQuotesAroundWordsAreNotPartOfThem(t *testing.T) {
	got := Top("'hello' \"hello\" hello' it's", 5)
	want := []Entry{{"hello", 3}, {"it's", 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestHiddenNonASCIILetters(t *testing.T) {
	got := Top("Café café CAFÉ naïve", 5)
	want := []Entry{{"café", 3}, {"naïve", 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestHiddenDigitsAndHyphens(t *testing.T) {
	got := Top("route-66 route 66 2024", 5)
	want := []Entry{{"66", 2}, {"route", 2}, {"2024", 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestHiddenLimits(t *testing.T) {
	if got := Top("a b c", 0); len(got) != 0 {
		t.Fatalf("n=0: got %v", got)
	}
	if got := Top("a b c", -1); len(got) != 0 {
		t.Fatalf("n<0: got %v", got)
	}
	got := Top("b a b", 10)
	want := []Entry{{"b", 2}, {"a", 1}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("n>words: got %v, want %v", got, want)
	}
	if got := Top("  ...  ", 3); len(got) != 0 {
		t.Fatalf("no words: got %v", got)
	}
}

func TestHiddenCount(t *testing.T) {
	got := Count("Rock'n'roll, ROCK'N'ROLL! 'twas")
	want := map[string]int{"rock'n'roll": 2, "twas": 1}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}
