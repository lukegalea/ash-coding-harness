import unittest
from decimal import Decimal

from ledger import Ledger, parse_amount, statement


class LedgerTest(unittest.TestCase):
    def test_small_postings_add_up_exactly(self):
        book = Ledger()
        for _ in range(3):
            book.post("cash", "0.10")
        self.assertEqual(book.balance("cash"), Decimal("0.30"))

    def test_thousands_separator(self):
        self.assertEqual(parse_amount("1,234.50"), Decimal("1234.50"))

    def test_more_than_two_decimals_is_refused(self):
        with self.assertRaises(ValueError):
            parse_amount("1.005")

    def test_transfer_moves_money_between_accounts(self):
        book = Ledger()
        book.post("cash", "100.00")
        book.transfer("cash", "savings", "30.10")
        self.assertEqual(book.balance("cash"), Decimal("69.90"))
        self.assertEqual(book.balance("savings"), Decimal("30.10"))

    def test_statement(self):
        book = Ledger()
        book.post("cash", "1,000.00", "opening")
        book.post("cash", "-0.01", "fee")
        self.assertEqual(statement(book, "cash"), "opening: 1,000.00\nfee: -0.01\nbalance: 999.99")


if __name__ == "__main__":
    unittest.main()
