import re

from .translit import SPECIAL


def slugify(text, separator="-", max_length=None):
    """Return a lower-case slug of `text`, words joined by `separator`."""
    text = text.lower()
    for letter, replacement in SPECIAL.items():
        text = text.replace(letter, replacement)
    slug = re.sub(r"[^a-z0-9]", separator, text)
    if max_length is not None:
        slug = slug[:max_length]
    return slug
