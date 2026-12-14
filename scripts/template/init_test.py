#!/usr/bin/env python3
"""Tests for init.py's rename rules. Run by strip.test.sh (scripts/lint.sh `scripts`)."""

import unittest

import init


def rename(text, name="acme", bin_="ac", path="x.sh"):
    return init.rewrite(text, path, init.rules(name, bin_, "you", "acme-tools"), bin_)


class BareBinary(unittest.TestCase):
    def test_a_shell_variable_is_renamed_where_it_is_set_and_where_it_is_used(self):
        # The release smoke test once kept "$rb" while rb= became ac=: an empty command.
        text = 'rb="$work/rb"\n"$rb" --version\necho "${rb}" $rb\n'
        got = rename(text)
        self.assertEqual(got, 'ac="$work/ac"\n"$ac" --version\necho "${ac}" $ac\n')

    def test_names_that_only_contain_the_binary_stay(self):
        text = 'bar=1; "$rbx" "$x_rb" file.rb open(p, "rb") $PRB\n'
        self.assertEqual(rename(text), text)

    def test_commands_and_paths_are_renamed(self):
        self.assertEqual(rename("rb serve; apps/rb; rb::e2e"), "ac serve; apps/ac; ac::e2e")

    def test_lockfiles_get_no_bare_rule(self):
        self.assertEqual(rename('checksum = "rb"\n', path="Cargo.lock"), 'checksum = "rb"\n')


if __name__ == "__main__":
    unittest.main()
