import unittest

from intervals import merge, total_length


class MergeTest(unittest.TestCase):
    def test_sorted_and_overlapping(self):
        self.assertEqual(merge([(1, 3), (2, 4), (6, 8)]), [(1, 4), (6, 8)])

    def test_unsorted_input(self):
        self.assertEqual(merge([(5, 8), (1, 3), (2, 4)]), [(1, 4), (5, 8)])

    def test_touching_intervals_merge(self):
        self.assertEqual(merge([(1, 3), (3, 5)]), [(1, 5)])

    def test_total_length(self):
        self.assertEqual(total_length([(2, 6), (1, 3)]), 5)


if __name__ == "__main__":
    unittest.main()
