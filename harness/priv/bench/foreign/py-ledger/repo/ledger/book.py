from .money import parse_amount


class Ledger:
    """Postings per account; an account's balance is the sum of its postings."""

    def __init__(self):
        self._postings = []

    def post(self, account, amount, memo=""):
        self._postings.append((account, parse_amount(amount), memo))

    def transfer(self, source, target, amount, memo="transfer"):
        value = parse_amount(amount)
        self._postings.append((source, -value, memo))
        self._postings.append((target, value, memo))

    def balance(self, account):
        return sum(value for name, value, _memo in self._postings if name == account)

    def postings(self, account):
        return [(value, memo) for name, value, memo in self._postings if name == account]

    def accounts(self):
        return sorted({name for name, _value, _memo in self._postings})
