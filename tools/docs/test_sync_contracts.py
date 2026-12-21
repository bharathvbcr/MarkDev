"""Unit tests for tools/docs/sync_contracts.py."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

DOCS_TOOLS_DIR = Path(__file__).resolve().parent
if str(DOCS_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(DOCS_TOOLS_DIR))

import sync_contracts  # noqa: E402


class SyncContractsTests(unittest.TestCase):
    def test_sync_check_passes_against_committed_repo(self) -> None:
        self.assertEqual(sync_contracts.sync_all(check=True), 0)

    def test_website_mermaid_html_export_lists_supported_kinds_only(self) -> None:
        ledger = json.loads(sync_contracts.MERMAID_LEDGER_PATH.read_text(encoding="utf-8"))
        rendered = sync_contracts.render_website_mermaid_html_export(ledger)
        self.assertEqual(rendered, "flowchart, sequence, class, state, ER, and Gantt")
        self.assertNotIn("XY charts", rendered)

    def test_user_guide_and_readme_shortcut_tables_include_export_and_vault_search(self) -> None:
        contract = json.loads(sync_contracts.COMMANDS_CONTRACT_PATH.read_text(encoding="utf-8"))
        user_guide = sync_contracts.render_user_guide_shortcuts_table(contract)
        readme = sync_contracts.render_readme_shortcuts_table(contract)

        for expected in [
            "| `⌥⌘E` | Export and Publish… |",
            "| `⌥⌘P` | Preview in Browser |",
            "| `⌘F` | Find… |",
            "| `⌥⌘F` | Find and Replace… |",
            "| `⇧⌘F` | Find in Vault… |",
            "| `⌥⇧⌘F` | Replace in Vault… |",
        ]:
            self.assertIn(expected, user_guide)

        for expected in [
            "| `⌥ ⌘ E` | Open Export Studio (PDF, HTML, Vault Website) |",
            "| `⌥ ⌘ P` | Preview Note in Browser |",
            "| `⇧ ⌘ F` | Find in Vault… |",
            "| `⌥ ⇧ ⌘ F` | Replace in Vault… |",
        ]:
            self.assertIn(expected, readme)

    def test_replace_managed_block_raises_when_markers_missing(self) -> None:
        with self.assertRaises(ValueError):
            sync_contracts.replace_managed_block("plain text", "missing-block", "rendered")


if __name__ == "__main__":
    unittest.main()
