# intervals

Closed numeric intervals `(start, end)` with `start <= end`.

```python
from intervals import merge, total_length

merge([(5, 8), (1, 3), (2, 4)])   # [(1, 4), (5, 8)]
total_length([(1, 3), (2, 6)])    # 5
```

Run the tests with `python3 -B -m unittest discover -s tests -t .` (`-B` keeps bytecode caches out
of the tree).
