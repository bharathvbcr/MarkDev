"""Unit tests for tools/docs/check_live_site.py."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading
import unittest

import check_live_site

SITE_DIR = Path(__file__).resolve().parents[2] / "website"


def start_server(handler_cls: type[BaseHTTPRequestHandler]) -> tuple[ThreadingHTTPServer, str]:
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, f"http://127.0.0.1:{port}"


class StaticMarkDevHandler(BaseHTTPRequestHandler):
    """Simulates the vbcr.dev edge router serving MarkDev website/ with strict 404s."""

    def log_message(self, format: str, *args: object) -> None:
        return

    def do_GET(self) -> None:
        routes = {
            "/": ("index.html", "text/html; charset=utf-8"),
            "/robots.txt": ("robots.txt", "text/plain; charset=utf-8"),
            "/sitemap.xml": ("sitemap.xml", "application/xml; charset=utf-8"),
            "/llms.txt": ("llms.txt", "text/plain; charset=utf-8"),
        }
        if self.path in routes:
            filename, content_type = routes[self.path]
            body = (SITE_DIR / filename).read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.end_headers()
            self.wfile.write(body)
            return

        body = (SITE_DIR / "404.html").read_bytes()
        self.send_response(404)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)


class MisroutedPortfolioHandler(BaseHTTPRequestHandler):
    """Simulates the broken bharath.vbcr.dev portfolio SPA fallback behavior."""

    def log_message(self, format: str, *args: object) -> None:
        return

    def do_GET(self) -> None:
        if self.path == "/robots.txt":
            body = b"User-agent: *\nHost: bharath.vbcr.dev\nSitemap: https://bharath.vbcr.dev/sitemap.xml\n"
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/llms.txt":
            body = b"# Bharath Portfolio\nhttps://bharath.vbcr.dev/\n"
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/sitemap.xml":
            body = b'<?xml version="1.0"?><urlset><url><loc>https://bharath.vbcr.dev/</loc></url></urlset>'
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)
            return
        body = (
            b"<!doctype html><html><head>"
            b"<title>Bharath | Portfolio</title>"
            b'<link rel="canonical" href="https://bharath.vbcr.dev/">'
            b"</head><body>Portfolio SPA fallback</body></html>"
        )
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)


class SpaFallbackOn404Handler(StaticMarkDevHandler):
    """Serves MarkDev homepage/metadata but mistakenly rewrites missing routes to HTTP 200."""

    def do_GET(self) -> None:
        if self.path in ("/markdev", "/waylode"):
            body = (SITE_DIR / "index.html").read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
            return
        super().do_GET()


class CheckLiveSiteTests(unittest.TestCase):
    def test_healthy_markdev_origin_passes(self) -> None:
        server, base_url = start_server(StaticMarkDevHandler)
        try:
            errors = check_live_site.verify_site(base_url, timeout=5.0)
            self.assertEqual(errors, [])
        finally:
            server.shutdown()
            server.server_close()

    def test_misrouted_portfolio_fails_all_checks(self) -> None:
        server, base_url = start_server(MisroutedPortfolioHandler)
        try:
            errors = check_live_site.verify_site(base_url, timeout=5.0)
            joined = "\n".join(errors)
            self.assertIn("/: expected MarkDev title", joined)
            self.assertIn("bharath.vbcr.dev", joined)
            self.assertIn("/robots.txt: contains forbidden host bharath.vbcr.dev", joined)
            self.assertIn("/markdev: expected HTTP 404, got 200", joined)
            self.assertIn("/waylode: expected HTTP 404, got 200", joined)
        finally:
            server.shutdown()
            server.server_close()

    def test_spa_fallback_on_missing_routes_fails(self) -> None:
        server, base_url = start_server(SpaFallbackOn404Handler)
        try:
            errors = check_live_site.verify_site(base_url, timeout=5.0)
            self.assertEqual(
                errors,
                [
                    "/markdev: expected HTTP 404, got 200",
                    "/waylode: expected HTTP 404, got 200",
                ],
            )
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
