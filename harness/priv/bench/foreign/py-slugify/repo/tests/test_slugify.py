import unittest

from slugify import slugify


class SlugifyTest(unittest.TestCase):
    def test_plain_words(self):
        self.assertEqual(slugify("Hello World"), "hello-world")

    def test_custom_separator(self):
        self.assertEqual(slugify("Hello World", separator="_"), "hello_world")

    def test_special_letters(self):
        self.assertEqual(slugify("Straße"), "strasse")

    def test_accents_become_base_letters(self):
        self.assertEqual(slugify("Crème Brûlée"), "creme-brulee")

    def test_runs_of_separators_collapse(self):
        self.assertEqual(slugify("  many   spaces  "), "many-spaces")

    def test_punctuation_is_a_separator(self):
        self.assertEqual(slugify("Hello, World!"), "hello-world")

    def test_max_length_keeps_whole_words(self):
        self.assertEqual(slugify("the quick brown fox", max_length=12), "the-quick")


if __name__ == "__main__":
    unittest.main()
