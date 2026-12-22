def format_amount(value):
    """Two decimals, with a thousands separator: 1234.5 -> "1,234.50"."""
    return f"{value:,.2f}"


def statement(book, account):
    lines = [f"{memo or '-'}: {format_amount(value)}" for value, memo in book.postings(account)]
    lines.append(f"balance: {format_amount(book.balance(account))}")
    return "\n".join(lines)
