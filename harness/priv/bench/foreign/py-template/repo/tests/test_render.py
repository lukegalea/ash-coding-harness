import unittest

from template import render


class RenderTest(unittest.TestCase):
    def test_plain_placeholders(self):
        self.assertEqual(render("Hello, {name}!", {"name": "Ada"}), "Hello, Ada!")
        self.assertEqual(render("{a}{b}", {"a": 1, "b": 2}), "12")

    def test_text_without_placeholders_is_unchanged(self):
        self.assertEqual(render("nothing here", {"a": 1}), "nothing here")

    def test_doubled_braces_are_literal_braces(self):
        self.assertEqual(render("{{name}} is {name}", {"name": "Ada"}), "{name} is Ada")

    def test_missing_name_raises_key_error_with_the_name(self):
        with self.assertRaises(KeyError) as ctx:
            render("Hello, {who}!", {"name": "Ada"})
        self.assertEqual(ctx.exception.args[0], "who")


if __name__ == "__main__":
    unittest.main()
