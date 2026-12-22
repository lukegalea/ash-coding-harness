---
title: Render placeholders strictly: escapes, dotted names, errors
test: python3 -m unittest discover -s tests -t .
scope:
  - template/core.py
---
`render(template, values)` in `template/core.py` fills `{name}` placeholders, but it only does
plain string replacement: `render("{{name}}", {"name": "Ada"})` returns `"{Ada}"`, a missing name
is silently left in the output, and a replaced value that itself contains `{other}` is expanded a
second time.

Make it follow these rules:

- `{name}` becomes `str(values[name])`. Spaces inside the braces are ignored: `{ name }` is `{name}`.
- A dotted name looks inside nested mappings: `{user.name}` is `values["user"]["name"]`.
- `{{` is a literal `{` and `}}` is a literal `}`. The text between them is not a placeholder, so
  `{{name}}` renders as `{name}`.
- Text produced by a replacement is never scanned again.
- A name that is not found (at any level of a dotted name) raises `KeyError` whose single argument is
  the full name as written, without the surrounding spaces.
- A lone `{` or `}` that does not form a placeholder or an escape, and an empty placeholder `{}`,
  raise `ValueError`.

Do not change the tests.
