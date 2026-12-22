# template

Fill `{name}` placeholders in a string from a mapping.

```python
from template import render

render("Hello, {name}!", {"name": "Ada"})   # "Hello, Ada!"
```

Run the tests with `python3 -m unittest discover -s tests -t .`.
