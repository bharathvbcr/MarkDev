"""Unit tests for static site validation and live smoke-test tooling."""

from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import shutil
import tempfile
import threading
import unittest

import check_site
import smoke_test_site


REPO_ROOT = Path(__file__).resolve().parents[2]
WEBSITE_DIR = REPO_ROOT / "website"


def _make_edge_handler(site_dir, simulate_spa_fallback=False):
    header_rules = check_site.parse_headers_file((site_dir / "_headers").read_text(encoding="utf-8"))

    class EdgeHandler(BaseHTTPRequestHandler):
        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path == "/":
                target = site_dir / "index.html"
                status = 200
            else:
                candidate = site_dir / path.lstrip("/")
                if candidate.is_file():
                    target = candidate
                    status = 200
                elif simulate_spa_fallback:
                    target = site_dir / "index.html"
                    status = 200
                else:
                    target = site_dir / "404.html"
                    status = 404

            body = target.read_bytes()
            self.send_response(status)
            merged_headers = dict(header_rules.get("/*", {}))
            if path in header_rules:
                merged_headers.update(header_rules[path])
            if status == 404 and "/404.html" in header_rules:
                merged_headers.update(header_rules["/404.html"])
            for key, value in merged_headers.items():
                self.send_header(key, value)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):  # noqa: A002
            pass

    return EdgeHandler


class CheckSiteTests(unittest.TestCase):
    def test_repository_website_passes(self):
        errors, page_count, checked = check_site.check_site(WEBSITE_DIR, REPO_ROOT)
        self.assertEqual(errors, [])
        self.assertGreaterEqual(page_count, 2)
        self.assertGreaterEqual(checked, 32)

    def test_detects_spa_fallback_and_forbidden_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp)
            tmp_site = tmp_root / "website"
            shutil.copytree(WEBSITE_DIR, tmp_site)
            (tmp_site / "_redirects").write_text("/* /index.html 200\n", encoding="utf-8")
            (tmp_site / "robots.txt").write_text(
                "User-agent: *\nAllow: /\nSitemap: https://bharath.vbcr.dev/sitemap.xml\n",
                encoding="utf-8",
            )
            errors = check_site.check_crawler_and_edge_files(tmp_site, tmp_root)
            joined = "\n".join(errors)
            self.assertIn("SPA fallback", joined)
            self.assertIn("bharath.vbcr.dev", joined)


class SmokeTestSiteTests(unittest.TestCase):
    def _run_server(self, simulate_spa_fallback=False):
        handler = _make_edge_handler(WEBSITE_DIR, simulate_spa_fallback=simulate_spa_fallback)
        server = HTTPServer(("127.0.0.1", 0), handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        port = server.server_address[1]
        return server, f"http://127.0.0.1:{port}"

    def test_smoke_test_passes_with_edge_headers_and_404(self):
        server, base_url = self._run_server(simulate_spa_fallback=False)
        try:
            errors = smoke_test_site.verify_site(base_url, require_hsts=True)
            self.assertEqual(errors, [])
        finally:
            server.shutdown()
            server.server_close()

    def test_smoke_test_fails_when_spa_fallback_serves_200(self):
        server, base_url = self._run_server(simulate_spa_fallback=True)
        try:
            errors = smoke_test_site.verify_site(base_url, require_hsts=True)
            joined = "\n".join(errors)
            self.assertIn("/markdev: expected HTTP 404, got 200", joined)
            self.assertIn("/waylode: expected HTTP 404, got 200", joined)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
