"""Letters that Unicode decomposition does not reduce to plain ASCII.

Keys are lower-case; `slugify` lower-cases its input before it looks them up.
"""

SPECIAL = {
    "ß": "ss",
    "æ": "ae",
    "œ": "oe",
    "ø": "o",
    "ł": "l",
    "đ": "d",
    "þ": "th",
}
