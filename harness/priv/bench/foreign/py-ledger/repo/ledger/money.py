"""Amounts of money as they arrive from CSV exports."""


def parse_amount(text):
    """Parse an amount such as "12.34", "-0.25" or "1,234.50"."""
    return float(text.replace(",", ""))
