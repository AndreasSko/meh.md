import unittest

from release_notes import TESTFLIGHT_LIMIT, paragraph, plain, testflight


class ParagraphTests(unittest.TestCase):
    def test_takes_the_first_paragraph_on_one_line(self):
        body = "Typing in large notes\nis smoother.\n\nTechnical details."
        self.assertEqual(paragraph(body), "Typing in large notes is smoother.")

    def test_skips_comments_headings_and_images(self):
        body = "<!-- template -->\n## Summary\n\n![Before](a.png)\n\nFixed it."
        self.assertEqual(paragraph(body), "Fixed it.")

    def test_keeps_prose_right_under_a_heading(self):
        self.assertEqual(paragraph("## Summary\nFixed a crash."), "Fixed a crash.")

    def test_empty_body(self):
        self.assertEqual(paragraph(""), "")


class PlainTests(unittest.TestCase):
    def test_turns_markdown_into_plain_text(self):
        markdown = (
            "## New\n\n"
            "- **Undo** after moving a note to [Trash](https://x.y) (#291)\n"
            "* Smoother typing in `large` notes (#290)\n\n\n\n"
            "Thanks for *testing*!"
        )
        self.assertEqual(
            plain(markdown),
            "New\n\n• Undo after moving a note to Trash\n"
            "• Smoother typing in large notes\n\nThanks for testing!",
        )

    def test_keeps_snake_case_and_lone_asterisks(self):
        self.assertEqual(plain("Use 2 * 3 in a_b_c"), "Use 2 * 3 in a_b_c")

    def test_keeps_emoji_for_the_app_store(self):
        self.assertEqual(plain("Show :) as 😊"), "Show :) as 😊")


class TestFlightTests(unittest.TestCase):
    def test_drops_characters_what_to_test_refuses(self):
        markdown = (
            "- 🎉 Show :) as 😊, or ❤️ as text (#407)\n"
            "- Family 👨‍👩‍👧 sync\n"
            "- Tap ⋯ › Reading Mode, then → Edit…"
        )
        self.assertEqual(
            testflight(markdown),
            "• Show :) as, or as text\n• Family sync\n"
            "• Tap ⋯ › Reading Mode, then → Edit…",
        )

    def test_short_notes_stay_whole(self):
        notes = "\n".join(f"- Change {n}" for n in range(10))
        self.assertEqual(testflight(notes), plain(notes))

    def test_cuts_long_notes_at_a_line(self):
        lines = [f"• Change {n} " + "x" * 300 for n in range(20)]
        notes = testflight("\n".join(lines))
        self.assertLessEqual(len(notes), TESTFLIGHT_LIMIT)
        kept, more = notes.rsplit("\n", 1)
        self.assertEqual(more, "…and more.")
        self.assertEqual(kept.split("\n"), lines[: len(kept.split("\n"))])

    def test_cuts_a_single_long_line(self):
        notes = testflight("x" * 5000)
        self.assertEqual(len(notes), TESTFLIGHT_LIMIT)
        self.assertTrue(notes.endswith("x\n…and more."))

    def test_leaves_room_below_a_lower_limit(self):
        self.assertEqual(len(testflight("x" * 5000, 3900)), 3900)


if __name__ == "__main__":
    unittest.main()
