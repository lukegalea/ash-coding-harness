# wordfreq

The most frequent words of a text.

```
go run ./cmd/wordfreq -n 5 < testdata/sample.txt
```

`wordfreq.Top(text, n)` returns up to `n` words with their counts, most frequent first. Run the
tests with `go test ./...`.
