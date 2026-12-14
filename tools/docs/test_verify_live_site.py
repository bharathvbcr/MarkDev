"""Tests for tools/docs/verify_live_site.py."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading
import unittest

import verify_live_site


WEBSITE_DIR = Path(__file__).resolve().parents[2] / "website"


def _start_server(handler_cls: type[BaseHTTPRequestHandler]) -> tuple[ThreadingHTTPServer, str]:
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    host, port = server.server_address
    return server, f"http://{host}:{port}"


class _MarkDevSiteHandler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        routes = {
            "/": (200, "text/html; charset=utf-8", WEBSITE_DIR / "index.html"),
            "/llms.txt": (200, "text/plain; charset=utf-8", WEBSITE_DIR / "llms.txt"),
            "/robots.txt": (200, "text/plain; charset=utf-8", WEBSITE_DIR / "robots.txt"),
            "/sitemap.xml": (200, "application/xml; charset=utf-8", WEBSITE_DIR / "sitemap.xml"),
        }
        if self.path in routes:
            status, content_type, file_path = routes[self.path]
            payload = file_path.read_bytes()
        else:
            status = 404
            content_type = "text/html; charset=utf-8"
            payload = (WEBSITE_DIR / "404.html").read_bytes()

        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, format, *args):  # noqa: A002
        return


class _HttpsRedirectHandler(BaseHTTPRequestHandler):
    target_location = "https://markdev.vbcr.dev/"

    def do_GET(self):  # noqa: N802
        self.send_response(301)
        self.send_header("Location", self.target_location)
        self.end_headers()

    def log_message(self, format, *args):  # noqa: A002
        return


class _WrongSiteHandler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        if self.path == "/llms.txt":
            body = b"# Personal Portfolio\n\nBio and links.\n"
        elif self.path == "/robots.txt":
            body = b"User-agent: *\nAllow: /\nSitemap: https://vbcr.dev/sitemap.xml\n"
        elif self.path == "/sitemap.xml":
            body = b'<?xml version="1.0"?><urlset><url><loc>https://vbcr.dev/</loc></url></urlset>'
        else:
            body = b"<!doctype html><html><head><title>Personal Portfolio</title></head><body>Hello</body></html>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):  # noqa: A002
        return


class VerifyLiveSiteTests(unittest.TestCase):
    def test_passes_for_markdev_website_and_https_redirect(self):
        site_server, site_origin = _start_server(_MarkDevSiteHandler)
        redirect_server, http_origin = _start_server(_HttpsRedirectHandler)
        try:
            errors = verify_live_site.verify_live_site(
                https_origin=site_origin,
                http_origin=http_origin,
                expected_host="markdev.vbcr.dev",
                timeout=5.0,
            )
            self.assertEqual(errors, [])
            exit_code = verify_live_site.main(
                [
                    "--https-origin",
                    site_origin,
                    "--http-origin",
                    http_origin,
                    "--retries",
                    "1",
                    "--retry-delay",
                    "0",
                ]
            )
            self.assertEqual(exit_code, 0)
        finally:
            site_server.shutdown()
            site_server.server_close()
            redirect_server.shutdown()
            redirect_server.server_close()

    def test_fails_when_target_serves_non_markdev_html(self):
        wrong_server, wrong_origin = _start_server(_WrongSiteHandler)
        try:
            errors = verify_live_site.verify_live_site(
                https_origin=wrong_origin,
                http_origin=wrong_origin,
                expected_host="markdev.vbcr.dev",
                timeout=5.0,
            )
            joined = "\n".join(errors)
            self.assertIn("missing MarkDev title marker", joined)
            self.assertIn("missing GitHub Releases link", joined)
            self.assertIn("expected 3xx redirect", joined)
            self.assertIn("expected content starting with '# MarkDev'", joined)
            self.assertIn("robots.txt", joined)
            self.assertIn("sitemap.xml", joined)
            self.assertIn("expected HTTP 404, got 200", joined)

            exit_code = verify_live_site.main(
                [
                    "--https-origin",
                    wrong_origin,
                    "--http-origin",
                    wrong_origin,
                    "--retries",
                    "1",
                    "--retry-delay",
                    "0",
                ]
            )
            self.assertEqual(exit_code, 1)
        finally:
            wrong_server.shutdown()
            wrong_server.server_close()

    def test_fails_when_redirect_points_to_wrong_host(self):
        class _WrongRedirectHandler(_HttpsRedirectHandler):
            target_location = "https://vbcr.dev/"

        site_server, site_origin = _start_server(_MarkDevSiteHandler)
        redirect_server, http_origin = _start_server(_WrongRedirectHandler)
        try:
            errors = verify_live_site.verify_live_site(
                https_origin=site_origin,
                http_origin=http_origin,
                expected_host="markdev.vbcr.dev",
                timeout=5.0,
            )
            self.assertEqual(len(errors), 1)
            self.assertIn("expected redirect to https://markdev.vbcr.dev/", errors[0])
        finally:
            site_server.shutdown()
            site_server.server_close()
            redirect_server.shutdown()
            redirect_server.server_close()


if __name__ == "__main__":
    unittest.main()
