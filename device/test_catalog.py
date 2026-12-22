import json
import sqlite3
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from catalog import TOOLS, discover


class CatalogTests(unittest.TestCase):
    def test_separate_sources_and_exclude_private_content(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            roots = {
                "Codex": root / "codex",
                "Claude Code": root / "claude",
                "OMP": root / "omp",
                "DeepSeek Harness": root / "dsh",
            }
            for path in roots.values():
                path.mkdir()
            for origin, source in [("Codex Desktop", "vscode"), ("codex_cli_rs", "cli")]:
                meta = dict(id=origin, originator=origin, source=source, cwd="/work/project")
                (roots["Codex"] / (origin + ".jsonl")).write_text(
                    json.dumps(dict(type="session_meta", payload=meta))
                )
            (roots["Claude Code"] / "c.jsonl").write_text(
                json.dumps(dict(sessionId="c", cwd="/work/project", message="private"))
            )
            (roots["OMP"] / "o.jsonl").write_text('{"type":"title"}\n{"type":"session","id":"o"}')
            dsh = roots["DeepSeek Harness"]
            (dsh / "session.v2.jsonl").write_text('{"type":"session","id":"d"}')
            (dsh / ".segments").mkdir()
            conn = sqlite3.connect(dsh / ".segments/sessions.sqlite")
            conn.executescript("""
                CREATE TABLE sessions(session_id, cwd, created_at, parent_session, last_opened_at);
                INSERT INTO sessions VALUES ('d', '/work/project', 1000, NULL, 2000);
                INSERT INTO sessions VALUES ('child', '/work/project', 1000, 'd', 3000);
            """)
            conn.close()
            (root / "omp/broken.jsonl").write_text('{"type":')
            results = discover(roots)
            self.assertCountEqual([s["tool"] for s in results], TOOLS)
            self.assertNotIn("private", json.dumps(results))
            (dsh / "session.v2.jsonl").unlink()
            self.assertEqual(discover({"DeepSeek Harness": dsh})[0]["updated"], 2)


if __name__ == "__main__":
    unittest.main()
