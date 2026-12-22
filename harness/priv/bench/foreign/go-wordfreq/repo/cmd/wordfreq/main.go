// Command wordfreq prints the most frequent words read from standard input.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"

	"example.com/wordfreq"
)

func main() {
	n := flag.Int("n", 10, "how many words to print")
	flag.Parse()
	text, err := io.ReadAll(os.Stdin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	for _, e := range wordfreq.Top(string(text), *n) {
		fmt.Printf("%7d %s\n", e.Count, e.Word)
	}
}
