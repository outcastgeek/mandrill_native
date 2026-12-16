#!/usr/bin/env python3
"""Black-box end-to-end verifier for `examples/mer_traversal_cms`.

Verifies real SQL persistence across server restart, Vite embedded `.rodata` static
assets, hybrid SQL traversal, MultiView (`text/html`, `text/markdown`, `application/json`),
`X-VHM-Root`, signed-cookie auth, child-to-root ACLs (`public`, `admin_only`, `@@edit`,
`@@delete`), constant-time CSRF enforcement, CRUD + revision history + restore, live
search, HTML5 Declarative Shadow DOM Suspense streaming, and strict 0-leak teardown.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path


def _pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _http_request(
    port: int,
    path: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    body: bytes | None = None,
) -> tuple[int, dict[str, str], list[tuple[str, str]], bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10.0)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        raw_hdrs = resp.getheaders()
        hdrs = {k.lower(): v for k, v in raw_hdrs}
        data = resp.read()
        return resp.status, hdrs, raw_hdrs, data
    finally:
        conn.close()


def _extract_cookie(raw_hdrs: list[tuple[str, str]], name: str) -> str | None:
    prefix = f"{name}="
    for k, v in raw_hdrs:
        if k.lower() == "set-cookie" and v.startswith(prefix):
            return v.split(";", 1)[0]
    return None


def _extract_csrf(html: str) -> str:
    m = re.search(r'data-cms-csrf="([^"]+)"', html)
    assert m is not None, f"Missing data-cms-csrf attribute in HTML:\n{html[:800]}"
    return m.group(1)


def _form_body(fields: dict[str, str]) -> bytes:
    return urllib.parse.urlencode(fields).encode("utf-8")


def _stream_lines(
    proc: subprocess.Popen[str], lines: list[str], ready_ev: threading.Event
) -> None:
    assert proc.stdout is not None
    for raw in proc.stdout:
        line = raw.rstrip("\r\n")
        lines.append(line)
        if "MER_CMS_READY" in line:
            ready_ev.set()


class _ServerProcess:
    def __init__(self, binary: Path, db_path: Path) -> None:
        self.binary = binary
        self.db_path = db_path
        self.port = _pick_free_port()
        self.output_lines: list[str] = []
        self.ready_event = threading.Event()
        self.proc: subprocess.Popen[str] | None = None
        self.reader: threading.Thread | None = None

    def start(self) -> None:
        self.proc = subprocess.Popen(
            [
                str(self.binary),
                "--host",
                "127.0.0.1",
                "--port",
                str(self.port),
                "--db-path",
                str(self.db_path),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            env={**os.environ},
        )
        self.reader = threading.Thread(
            target=_stream_lines,
            args=(self.proc, self.output_lines, self.ready_event),
            daemon=True,
        )
        self.reader.start()
        if not self.ready_event.wait(timeout=20.0):
            raise RuntimeError(
                "Timed out waiting for MER_CMS_READY. Output:\n"
                + "\n".join(self.output_lines)
            )
        if self.proc.poll() is not None:
            raise RuntimeError(
                f"mer_traversal_cms exited prematurely ({self.proc.returncode}):\n"
                + "\n".join(self.output_lines)
            )

    def stop_and_assert_clean(self) -> None:
        assert self.proc is not None
        assert self.reader is not None
        self.proc.send_signal(signal.SIGTERM)
        exit_code = self.proc.wait(timeout=15.0)
        self.reader.join(timeout=5.0)
        joined = "\n".join(self.output_lines)
        assert exit_code == 0, f"Expected exit code 0, got {exit_code}:\n{joined}"
        assert "MER_CMS_READY" in joined, f"Missing MER_CMS_READY:\n{joined}"
        assert "segments=7" in joined, f"Expected 7 active segments:\n{joined}"
        assert "MER_CMS_SHUTDOWN_OK active_bytes=0" in joined, (
            f"Missing 0-leak shutdown confirmation:\n{joined}"
        )

    def kill_if_running(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=5.0)
            time.sleep(0.05)


def _login(port: int, username: str, password: str) -> tuple[str, str]:
    status, hdrs, raw_hdrs, body = _http_request(
        port,
        "/login",
        method="POST",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        body=_form_body({"username": username, "password": password}),
    )
    assert status == 303, f"Login for {username} expected 303, got {status}: {body!r}"
    assert hdrs.get("location") == "/wiki/", hdrs
    cookie = _extract_cookie(raw_hdrs, "mer_cms_session")
    assert cookie is not None, f"Missing mer_cms_session Set-Cookie: {raw_hdrs}"
    set_cookie_line = next(
        v for k, v in raw_hdrs if k.lower() == "set-cookie" and "mer_cms_session=" in v
    )
    assert "httponly" in set_cookie_line.lower(), set_cookie_line

    status, _, _, wiki_body = _http_request(
        port, "/wiki/", headers={"Cookie": cookie}
    )
    assert status == 200, f"Authenticated /wiki/ expected 200, got {status}"
    csrf = _extract_csrf(wiki_body.decode("utf-8"))
    return cookie, csrf


def verify_mer_traversal_cms(binary: Path) -> None:
    if not binary.is_file():
        raise FileNotFoundError(f"mer_traversal_cms binary not found: {binary}")

    with tempfile.TemporaryDirectory(prefix="mer_cms_e2e_") as tmpdir:
        db_path = Path(tmpdir) / "wiki.db"

        # -------------------------------------------------------------------
        # Phase 1: Initial Startup, Seed, Assets, Traversal, MultiView, CRUD
        # -------------------------------------------------------------------
        srv1 = _ServerProcess(binary, db_path)
        try:
            srv1.start()
            port = srv1.port

            # 1. GET / landing dashboard + outer tween + CSP nonce + @ui-sdk/web tree
            status, hdrs, _, body = _http_request(port, "/")
            html = body.decode("utf-8")
            assert status == 200, f"GET / expected 200, got {status}: {html!r}"
            assert "text/html" in hdrs.get("content-type", ""), hdrs
            assert hdrs.get("x-mer-cms-tween") == "active", hdrs
            assert "content-security-policy" in hdrs, hdrs
            assert 'property="csp-nonce"' in html, html
            assert 'id="cms-nav-tree"' in html, html
            assert "Mer Traversal CMS" in html, html
            assert "Documentation" in html and "Guides" in html, html
            # Admin folder must NOT leak into guest navigation tree
            assert 'data-href="/wiki/admin"' not in html, html

            # 2. Embedded Vite /static/* CSS & JS serving + RFC 9110 ETag 304
            css_match = re.search(r'href="(/static/[^"]+\.css)"', html)
            js_match = re.search(r'src="(/static/[^"]+\.js)"', html)
            assert css_match is not None, f"Missing Vite CSS link in HTML:\n{html[:1200]}"
            assert js_match is not None, f"Missing Vite JS module in HTML:\n{html[:1200]}"
            for asset_url, expected_ct in [
                (css_match.group(1), "text/css"),
                (js_match.group(1), "javascript"),
            ]:
                st, ah, _, ab = _http_request(port, asset_url)
                assert st == 200, f"GET {asset_url} expected 200, got {st}"
                assert expected_ct in ah.get("content-type", ""), ah
                assert len(ab) > 0, f"Empty Vite asset: {asset_url}"
                etag = ah.get("etag")
                assert etag, f"Missing ETag on {asset_url}: {ah}"
                st304, _, _, b304 = _http_request(
                    port, asset_url, headers={"If-None-Match": etag}
                )
                assert st304 == 304 and len(b304) == 0, (st304, len(b304))

            # 3. append_slash=True: /wiki -> 301 /wiki/ (+ query preservation)
            status, hdrs, _, _ = _http_request(port, "/wiki")
            assert status == 301 and hdrs.get("location") == "/wiki/", (status, hdrs)
            assert hdrs.get("x-mer-cms-tween") == "active", hdrs

            status, hdrs, _, _ = _http_request(port, "/wiki?ref=nav")
            assert status == 301 and hdrs.get("location") == "/wiki/?ref=nav", (
                status,
                hdrs,
            )

            # 4. GET /wiki/ -> 200 HTML root index
            status, hdrs, _, body = _http_request(port, "/wiki/")
            assert status == 200 and "Mer CMS Wiki" in body.decode("utf-8")

            # 5. Starter hierarchy traversal + MultiView (HTML with real browser Accept + Accept-Language / Markdown / JSON)
            status, hdrs, _, body = _http_request(
                port,
                "/wiki/docs/getting-started",
                headers={
                    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    "Accept-Language": "en-US,en;q=0.9",
                },
            )
            text = body.decode("utf-8")
            assert status == 200, f"GET getting-started expected 200, got {status}"
            assert hdrs.get("x-mer-renderer") == "html", hdrs
            assert "<!DOCTYPE html>" in text and "Getting Started" in text
            assert "<ui-toolbar" in text and text.rstrip().endswith("</html>")

            status, hdrs, _, body = _http_request(
                port,
                "/wiki/docs/getting-started",
                headers={"Accept": "text/markdown"},
            )
            md = body.decode("utf-8")
            assert status == 200, md
            assert hdrs.get("content-type") == "text/markdown; charset=utf-8", hdrs
            assert hdrs.get("x-mer-renderer") == "markdown", hdrs
            assert md.startswith("# Getting Started"), md
            assert "- Site: Mer Traversal CMS" in md, md
            assert "- Path: `/wiki/docs/getting-started`" in md, md

            status, hdrs, _, body = _http_request(
                port,
                "/wiki/docs/getting-started",
                headers={"Accept": "application/json"},
            )
            parsed = json.loads(body.decode("utf-8"))
            assert status == 200 and hdrs.get("x-mer-renderer") == "json", (status, hdrs)
            assert parsed["slug"] == "getting-started", parsed
            assert parsed["title"] == "Getting Started", parsed
            assert parsed["path"] == "/wiki/docs/getting-started", parsed
            assert parsed["revision"] == 1, parsed
            assert parsed["published"] is True, parsed

            # 6. Virtual Host Monster (`X-VHM-Root: /wiki`)
            status, _, _, body = _http_request(
                port,
                "/wiki/docs/getting-started",
                headers={"Accept": "application/json", "X-VHM-Root": "/wiki"},
            )
            vhm_json = json.loads(body.decode("utf-8"))
            assert status == 200, vhm_json
            assert vhm_json["virtual_root"] == "/wiki", vhm_json
            assert vhm_json["path"] == "/docs/getting-started", vhm_json

            # 7. Guest ACL enforcement (403 on admin_only & @@edit + Sign-In CTA)
            status, hdrs, _, body = _http_request(port, "/wiki/admin/settings")
            text = body.decode("utf-8")
            assert status == 403, f"Guest admin expected 403, got {status}"
            assert hdrs.get("x-mer-exception-view") == "forbidden", hdrs
            assert "403 Access Forbidden" in text and 'href="/login"' in text

            status, hdrs, _, _ = _http_request(
                port, "/wiki/docs/getting-started/@@edit"
            )
            assert status == 403 and hdrs.get("x-mer-exception-view") == "forbidden"

            # 8. Invalid login rejected (401)
            status, _, _, _ = _http_request(
                port,
                "/login",
                method="POST",
                headers={"Content-Type": "application/x-www-form-urlencoded"},
                body=_form_body({"username": "editor", "password": "wrong"}),
            )
            assert status == 401, f"Bad login expected 401, got {status}"

            # 9. Login as Editor -> CSRF rejection check -> @@new -> @@edit -> @@history -> @@restore
            editor_cookie, editor_csrf = _login(port, "editor", "editor-demo")

            # Missing/bad CSRF rejected with 400
            status, _, _, _ = _http_request(
                port,
                "/wiki/docs/@@new",
                method="POST",
                headers={
                    "Cookie": editor_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body(
                    {
                        "csrf_token": "tampered-token",
                        "slug": "bad-csrf",
                        "title": "Should Fail",
                        "kind": "page",
                        "acl_preset": "public",
                    }
                ),
            )
            assert status == 400, f"Bad CSRF expected 400, got {status}"

            # Create nested page under /wiki/docs via @@new
            status, hdrs, raw_hdrs, body = _http_request(
                port,
                "/wiki/docs/@@new",
                method="POST",
                headers={
                    "Cookie": editor_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body(
                    {
                        "csrf_token": editor_csrf,
                        "slug": "release-notes",
                        "title": "Release Notes",
                        "kind": "page",
                        "acl_preset": "public",
                        "summary": "Initial release notes",
                        "body_md": "# Release Notes\n\nFirst published milestone.",
                    }
                ),
            )
            assert status == 303, f"@@new expected 303, got {status}: {body!r}"
            assert hdrs.get("location") == "/wiki/docs/release-notes", hdrs
            updated_cookie = _extract_cookie(raw_hdrs, "mer_cms_session") or editor_cookie
            status, _, _, page_body = _http_request(
                port, "/wiki/docs/release-notes", headers={"Cookie": updated_cookie}
            )
            page_html = page_body.decode("utf-8")
            assert status == 200 and "Created Release Notes" in page_html, page_html
            assert "First published milestone." in page_html, page_html

            # GET @@edit renders @ui-sdk/web tabs + switch + select
            status, hdrs, _, edit_body = _http_request(
                port,
                "/wiki/docs/release-notes/@@edit",
                headers={"Cookie": editor_cookie},
            )
            edit_html = edit_body.decode("utf-8")
            assert status == 200 and hdrs.get("x-mer-view") == "edit", (status, hdrs)
            assert 'id="cms-editor-tabs"' in edit_html, edit_html
            assert 'id="cms-published-switch"' in edit_html, edit_html
            assert 'id="cms-acl-select"' in edit_html, edit_html

            # POST @@edit saves rev #2
            status, hdrs, raw_hdrs, body = _http_request(
                port,
                "/wiki/docs/release-notes/@@edit",
                method="POST",
                headers={
                    "Cookie": editor_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body(
                    {
                        "csrf_token": editor_csrf,
                        "title": "Release Notes v2",
                        "summary": "Updated release notes",
                        "body_md": "# Release Notes v2\n\nSecond immutable revision.",
                        "published": "1",
                        "acl_preset": "public",
                        "note": "Bump to v2",
                    }
                ),
            )
            assert status == 303, f"@@edit POST expected 303, got {status}: {body!r}"
            assert hdrs.get("location") == "/wiki/docs/release-notes", hdrs
            flash_cookie = _extract_cookie(raw_hdrs, "mer_cms_session") or editor_cookie
            status, _, _, after_edit_body = _http_request(
                port, "/wiki/docs/release-notes", headers={"Cookie": flash_cookie}
            )
            assert status == 200 and "Saved rev #2" in after_edit_body.decode("utf-8")

            # GET @@history lists both rev #2 and rev #1 inside <ui-timeline>
            status, _, _, hist_body = _http_request(
                port,
                "/wiki/docs/release-notes/@@history",
                headers={"Cookie": editor_cookie},
            )
            hist_html = hist_body.decode("utf-8")
            assert status == 200, hist_html
            assert 'id="cms-history-timeline"' in hist_html, hist_html
            assert "Revision #2" in hist_html and "Revision #1" in hist_html

            # POST @@restore rev #1 appends rev #3 with original content
            status, hdrs, raw_hdrs, body = _http_request(
                port,
                "/wiki/docs/release-notes/@@restore",
                method="POST",
                headers={
                    "Cookie": editor_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body({"csrf_token": editor_csrf, "rev_num": "1"}),
            )
            assert status == 303, f"@@restore expected 303, got {status}: {body!r}"
            rest_cookie = _extract_cookie(raw_hdrs, "mer_cms_session") or editor_cookie
            status, _, _, rest_body = _http_request(
                port, "/wiki/docs/release-notes", headers={"Cookie": rest_cookie}
            )
            assert status == 200 and "Restored rev #1" in rest_body.decode("utf-8")

            # Editor cannot delete (permission="delete" requires role:admin)
            status, hdrs, _, _ = _http_request(
                port,
                "/wiki/docs/release-notes/@@delete",
                method="POST",
                headers={
                    "Cookie": editor_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body({"csrf_token": editor_csrf}),
            )
            assert status == 403 and hdrs.get("x-mer-exception-view") == "forbidden"

            # Clean SIGTERM shutdown of Server #1 (0 leaks, 7 segments)
            srv1.stop_and_assert_clean()
        finally:
            srv1.kill_if_running()

        # -------------------------------------------------------------------
        # Phase 2: Restart Against Same SQLite File -> Persistence, Search, Admin Delete, Stream
        # -------------------------------------------------------------------
        srv2 = _ServerProcess(binary, db_path)
        try:
            srv2.start()
            port = srv2.port

            # 10. Persisted page & rev #3 survived full server restart!
            status, _, _, body = _http_request(
                port,
                "/wiki/docs/release-notes",
                headers={"Accept": "application/json"},
            )
            persisted = json.loads(body.decode("utf-8"))
            assert status == 200, persisted
            assert persisted["title"] == "Release Notes", persisted
            assert persisted["revision"] == 3, persisted
            assert "First published milestone." in persisted["body_md"], persisted

            # 11. Live SQL search (HTML with real browser Accept-Language + JSON MultiView)
            status, hdrs, _, s_html = _http_request(
                port,
                "/search?q=Release",
                headers={
                    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    "Accept-Language": "en-US,en;q=0.9",
                },
            )
            assert status == 200 and "text/html" in hdrs.get("content-type", "")
            assert "Release Notes" in s_html.decode("utf-8")

            status, hdrs, _, s_json_bytes = _http_request(
                port,
                "/search?q=Release",
                headers={"Accept": "application/json"},
            )
            s_json = json.loads(s_json_bytes.decode("utf-8"))
            assert status == 200 and s_json["total"] >= 1, s_json
            assert any(
                item["slug"] == "release-notes" for item in s_json["items"]
            ), s_json

            # Guest search must NOT leak admin_only pages
            status, _, _, leak_bytes = _http_request(
                port,
                "/search?q=Settings",
                headers={"Accept": "application/json"},
            )
            leak_json = json.loads(leak_bytes.decode("utf-8"))
            assert status == 200 and leak_json["total"] == 0, leak_json

            # 12. Login as Admin -> access /wiki/admin/settings (200) -> delete created test page
            admin_cookie, admin_csrf = _login(port, "admin", "admin-demo")
            status, _, _, admin_body = _http_request(
                port, "/wiki/admin/settings", headers={"Cookie": admin_cookie}
            )
            assert status == 200 and "System Settings" in admin_body.decode("utf-8")

            status, hdrs, _, del_body = _http_request(
                port,
                "/wiki/docs/release-notes/@@delete",
                method="POST",
                headers={
                    "Cookie": admin_cookie,
                    "Content-Type": "application/x-www-form-urlencoded",
                },
                body=_form_body({"csrf_token": admin_csrf}),
            )
            assert status == 303, f"Admin @@delete expected 303, got {status}: {del_body!r}"
            assert hdrs.get("location") == "/wiki/docs", hdrs

            status, hdrs, _, _ = _http_request(port, "/wiki/docs/release-notes")
            assert status == 404 and hdrs.get("x-mer-exception-view") == "notfound"

            # 13. GET /stream -> Live SQL HTML5 DSD Suspense
            status, hdrs, _, stream_bytes = _http_request(port, "/stream")
            stream_html = stream_bytes.decode("utf-8")
            assert status == 200 and "text/html" in hdrs.get("content-type", "")
            assert '<template shadowrootmode="open">' in stream_html, stream_html
            assert '<slot name="cms-feed">' in stream_html, stream_html
            assert '<div slot="cms-feed">' in stream_html, stream_html
            assert "Resolved Wiki Revision Feed" in stream_html, stream_html
            assert "Getting Started" in stream_html, stream_html
            assert stream_html.rstrip().endswith("</html>"), stream_html

            # 14. Custom 404 Not Found checks
            status, hdrs, _, miss_body = _http_request(port, "/missing")
            assert status == 404 and hdrs.get("x-mer-exception-view") == "notfound"
            assert "404 Page Not Found" in miss_body.decode("utf-8")

            status, hdrs, _, _ = _http_request(port, "/wiki/does-not-exist")
            assert status == 404 and hdrs.get("x-mer-exception-view") == "notfound"

            # 15. Clean SIGTERM shutdown of Server #2 (0 leaks, 7 segments)
            srv2.stop_and_assert_clean()
        finally:
            srv2.kill_if_running()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="E2E black-box verifier for mer_traversal_cms"
    )
    parser.add_argument(
        "--binary",
        type=Path,
        default=Path(__file__).resolve().parent.parent
        / "zig-out"
        / "bin"
        / "mer_traversal_cms",
        help="Path to compiled mer_traversal_cms executable",
    )
    args = parser.parse_args()
    verify_mer_traversal_cms(args.binary)
    print("verify_mer_traversal_cms: ALL E2E CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
