import unittest
from decimal import Decimal

from ledger import Ledger, format_amount, parse_amount


class HiddenLedgerTest(unittest.TestCase):
    def test_balance_is_a_decimal(self):
        book = Ledger()
        book.post("cash", "0.10")
        self.assertIsInstance(book.balance("cash"), Decimal)

    def test_unknown_account_is_zero(self):
        self.assertEqual(Ledger().balance("nowhere"), Decimal("0"))

    def test_many_cents(self):
        book = Ledger()
        for _ in range(1000):
            book.post("cash", "0.01")
        self.assertEqual(book.balance("cash"), Decimal("10.00"))
        self.assertEqual(format_amount(book.balance("cash")), "10.00")

    def test_valid_shapes(self):
        self.assertEqual(parse_amount("-0.25"), Decimal("-0.25"))
        self.assertEqual(parse_amount("12"), Decimal("12"))
        self.assertEqual(parse_amount("12.5"), Decimal("12.50"))
        self.assertEqual(parse_amount("1,234,567.89"), Decimal("1234567.89"))
        self.assertEqual(parse_amount("1234567.89"), Decimal("1234567.89"))
        self.assertIsInstance(parse_amount("3.30"), Decimal)

    def test_invalid_shapes(self):
        for text in ["abc", "", "1.5e2", "NaN", "Infinity", "12.", ".5", "1,23.00", "12,3456", "--1", "1.2.3", "0.001"]:
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    parse_amount(text)

    def test_refused_posting_changes_nothing(self):
        book = Ledger()
        book.post("cash", "5.00")
        with self.assertRaises(ValueError):
            book.post("cash", "0.333")
        with self.assertRaises(ValueError):
            book.transfer("cash", "savings", "1.001")
        self.assertEqual(book.balance("cash"), Decimal("5.00"))
        self.assertEqual(book.balance("savings"), Decimal("0"))

    def test_transfers_keep_the_book_balanced(self):
        book = Ledger()
        book.post("cash", "0.30")
        book.transfer("cash", "a", "0.10")
        book.transfer("cash", "b", "0.20")
        total = sum((book.balance(name) for name in book.accounts()), Decimal("0"))
        self.assertEqual(total, Decimal("0.30"))
        self.assertEqual(book.balance("cash"), Decimal("0.00"))


if __name__ == "__main__":
    unittest.main()
