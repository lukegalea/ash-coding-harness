# slugify

Turn titles into URL slugs.

```python
from slugify import slugify

slugify("Hello World")                       # "hello-world"
slugify("Hello World", separator="_")        # "hello_world"
slugify("the quick brown fox", max_length=12)
```

Run the tests with `python3 -m unittest discover -s tests -t .`.
