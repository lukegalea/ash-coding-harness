---
title: Merge intervals in any order, including touching ones
test: python3 -B -m unittest discover -s tests -t .
scope:
  - intervals/core.py
---
`merge()` in `intervals/core.py` only works on input that is already sorted, and it keeps touching
intervals apart: `merge([(1, 3), (3, 5)])` returns both instead of `[(1, 5)]`. `total_length()` is
wrong whenever `merge()` is.

Intervals are closed: `(start, end)` covers every number from `start` to `end`, both included, and
`start <= end`. `merge(intervals)` takes any iterable of pairs (tuples or lists) and returns a list
of tuples, sorted by start, in which no two intervals overlap or touch: overlapping or touching
intervals (one's end equal to the next one's start) become one. `(1, 2)` and `(3, 4)` do not touch.
A pair with `start > end` raises `ValueError`. The caller's list is not modified.
`total_length(intervals)` is the length of the union.

Do not change the tests.
