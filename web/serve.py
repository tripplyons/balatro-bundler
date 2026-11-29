#!/usr/bin/env python3
"""Serve the web app for testing on this Mac: python3 web/serve.py [DIR] [PORT]

Defaults: DIR = dist/web, PORT = 8765, address 127.0.0.1. Browsers allow
service workers on http://127.0.0.1, so offline mode works here too. A phone
needs HTTPS instead (see README.md).
"""
import functools
import http.server
import sys
from pathlib import Path


class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map,
                      ".wasm": "application/wasm", ".js": "text/javascript",
                      ".webmanifest": "application/manifest+json", ".data": "application/octet-stream"}

    def end_headers(self):
        # Needed only by the --threads build; harmless otherwise.
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Cache-Control", "no-cache")
        super().end_headers()


root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "dist/web"
port = int(sys.argv[2]) if len(sys.argv) > 2 else 8765
print(f"serving {root} at http://127.0.0.1:{port}/")
http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Handler, directory=str(root))).serve_forever()
