// Package wordfreq counts the words of a text.
package wordfreq

import (
	"sort"
	"strings"
)

// Entry is one word and the number of times it occurs.
type Entry struct {
	Word  string
	Count int
}

// Count returns how often each word occurs in text.
func Count(text string) map[string]int {
	counts := map[string]int{}
	for _, word := range strings.Fields(text) {
		counts[word]++
	}
	return counts
}

// Top returns the n most frequent words of text, most frequent first.
func Top(text string, n int) []Entry {
	entries := []Entry{}
	for word, count := range Count(text) {
		entries = append(entries, Entry{word, count})
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Count > entries[j].Count })
	if n < len(entries) {
		entries = entries[:n]
	}
	return entries
}
