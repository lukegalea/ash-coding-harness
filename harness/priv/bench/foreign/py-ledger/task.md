---
title: Keep ledger amounts exact to the cent
test: python3 -m unittest discover -s tests -t .
scope:
  - ledger/**
---
Ledger balances drift. Posting `"0.10"` to an account three times gives a balance of
`0.30000000000000004`, so `book.balance("cash") == Decimal("0.30")` is false. The ledger package
(`ledger/money.py`, `ledger/book.py`) parses amounts into floats.

Amounts must be exact:

- `parse_amount(text)` returns a `decimal.Decimal`. Accepted text is an optional leading minus, then
  either plain digits or digits grouped in threes with commas (`1,234,567`), then optionally a
  decimal point followed by one or two digits. Anything else raises `ValueError`, including more
  than two decimals (`"1.005"`), exponents (`"1.5e2"`), `"NaN"`, a bare `"12."` or `".5"`, and badly
  grouped commas (`"1,23.00"`).
- `Ledger.balance(account)` is a `Decimal`, `Decimal("0")` for an account with no postings.
- A posting or transfer whose amount is refused raises `ValueError` and records nothing.

`format_amount` and `statement` keep their output. Do not change the tests.
