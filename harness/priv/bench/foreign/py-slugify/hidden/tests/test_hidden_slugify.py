import unittest

from slugify import slugify


class HiddenSlugifyTest(unittest.TestCase):
    def test_special_letters_inside_words(self):
        self.assertEqual(slugify("Ærøskøbing"), "aeroskobing")

    def test_cedilla_and_question_mark(self):
        self.assertEqual(slugify("Ça va?"), "ca-va")

    def test_diaereses(self):
        self.assertEqual(slugify("Ünïcödé"), "unicode")

    def test_existing_hyphens_are_not_doubled(self):
        self.assertEqual(slugify("--already--slugged--"), "already-slugged")

    def test_nothing_sluggable(self):
        self.assertEqual(slugify("!!!"), "")

    def test_digits_are_kept(self):
        self.assertEqual(slugify("Python 3.12 released"), "python-3-12-released")

    def test_separator_collapses_too(self):
        self.assertEqual(slugify("a  &  b", separator="_"), "a_b")

    def test_multi_character_separator(self):
        self.assertEqual(slugify("one two three", separator="--", max_length=8), "one--two")

    def test_first_word_longer_than_limit_is_cut(self):
        self.assertEqual(slugify("supercalifragilistic word", max_length=5), "super")

    def test_limit_exactly_at_a_word_end(self):
        self.assertEqual(slugify("the quick brown", max_length=9), "the-quick")

    def test_no_limit_keeps_everything(self):
        self.assertEqual(slugify("a b c d e f"), "a-b-c-d-e-f")

    def test_never_ends_with_separator(self):
        for limit in range(1, 25):
            slug = slugify("the quick brown fox jumps", max_length=limit)
            self.assertLessEqual(len(slug), limit)
            self.assertFalse(slug.endswith("-"), (limit, slug))
            self.assertFalse(slug.startswith("-"), (limit, slug))


if __name__ == "__main__":
    unittest.main()
