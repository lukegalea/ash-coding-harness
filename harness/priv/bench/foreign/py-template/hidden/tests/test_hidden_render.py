import unittest

from template import render


class HiddenRenderTest(unittest.TestCase):
    def test_dotted_names(self):
        values = {"user": {"name": "Ada", "team": {"id": 7}}}
        self.assertEqual(render("{user.name} #{user.team.id}", values), "Ada #7")

    def test_spaces_inside_braces(self):
        self.assertEqual(render("{ name }|{  a.b }", {"name": "x", "a": {"b": "y"}}), "x|y")

    def test_replacements_are_not_scanned_again(self):
        self.assertEqual(render("{a} {b}", {"a": "{b}", "b": "B"}), "{b} B")

    def test_missing_dotted_name_reports_the_full_name(self):
        for template, name in [("{ user.age }", "user.age"), ("{x.y}", "x.y"), ("{user.name.first}", "user.name.first")]:
            with self.subTest(template=template):
                with self.assertRaises(KeyError) as ctx:
                    render(template, {"user": {"name": "Ada"}})
                self.assertEqual(ctx.exception.args[0], name)

    def test_escapes_mix_with_placeholders(self):
        self.assertEqual(render("{{{name}}}", {"name": "Ada"}), "{Ada}")
        self.assertEqual(render("}}{{", {}), "}{")

    def test_lone_and_empty_braces_raise_value_error(self):
        for template in ["{", "}", "a {name", "name} b", "{}", "{ }", "{name}}"]:
            with self.subTest(template=template):
                with self.assertRaises(ValueError):
                    render(template, {"name": 1})

    def test_non_mapping_in_the_middle_is_a_missing_name(self):
        with self.assertRaises(KeyError) as ctx:
            render("{a.b}", {"a": 5})
        self.assertEqual(ctx.exception.args[0], "a.b")
