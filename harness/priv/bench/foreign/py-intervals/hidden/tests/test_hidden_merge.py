import unittest

from intervals import merge, total_length


class HiddenMergeTest(unittest.TestCase):
    def test_contained_interval(self):
        self.assertEqual(merge([(1, 10), (2, 3), (4, 5)]), [(1, 10)])

    def test_empty(self):
        self.assertEqual(merge([]), [])
        self.assertEqual(total_length([]), 0)

    def test_points(self):
        self.assertEqual(merge([(2, 2), (2, 2), (1, 1)]), [(1, 1), (2, 2)])

    def test_adjacent_integers_do_not_touch(self):
        self.assertEqual(merge([(1, 2), (3, 4)]), [(1, 2), (3, 4)])

    def test_floats_and_negatives(self):
        self.assertEqual(merge([(0.5, 1.5), (-2, 0.5)]), [(-2, 1.5)])
        self.assertEqual(total_length([(0.5, 1.5), (-2, 0.5)]), 3.5)

    def test_lists_are_accepted_and_tuples_returned(self):
        self.assertEqual(merge([[3, 4], [1, 2]]), [(1, 2), (3, 4)])

    def test_any_iterable(self):
        self.assertEqual(merge(iter([(4, 6), (1, 5)])), [(1, 6)])

    def test_input_is_not_modified(self):
        data = [(5, 8), (1, 3), (2, 4)]
        merge(data)
        self.assertEqual(data, [(5, 8), (1, 3), (2, 4)])

    def test_reversed_interval_is_refused(self):
        with self.assertRaises(ValueError):
            merge([(1, 2), (5, 4)])
        with self.assertRaises(ValueError):
            total_length([(3, 1)])

    def test_many_chained(self):
        chain = [(i, i + 1) for i in range(100, 0, -1)]
        self.assertEqual(merge(chain), [(1, 101)])
        self.assertEqual(total_length(chain), 100)


if __name__ == "__main__":
    unittest.main()
