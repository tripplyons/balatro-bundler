#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["libzim>=3.4"]
# ///
# Fallback reader server for when kiwix-serve is not available.
# usage: uv run --python 3.12 tests/zim/zimserve.py ZIM PORT
# Serves a .zim like kiwix-serve: /content/balatro-modded/<path>, mimetypes from the archive.
# Test pages: noidb.html (index.html with IndexedDB removed) and nostore.html
# (no IndexedDB, and localStorage throws), as in some in-app viewers.
import http.server, sys
from libzim.reader import Archive
zim = Archive(sys.argv[1]); PREFIX = "/content/balatro-modded/"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/" or path == PREFIX.rstrip("/"): path = PREFIX + "index.html"
        rel = path[len(PREFIX):] if path.startswith(PREFIX) else None
        if rel == "nostore.html":  # test page: no IndexedDB and no localStorage
            data = bytes(zim.get_entry_by_path("index.html").get_item().content).replace(b"<script>", b"<script>Object.defineProperty(window,'indexedDB',{get:function(){return undefined}});Object.defineProperty(window,'localStorage',{get:function(){throw new Error('denied')}});", 1)
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(data); return
        if rel == "noidb.html":  # test page: index.html with IndexedDB removed
            data = bytes(zim.get_entry_by_path("index.html").get_item().content).replace(b"<script>", b"<script>Object.defineProperty(window,'indexedDB',{get:function(){return undefined}});", 1)
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(data); return
        if rel is None or not zim.has_entry_by_path(rel):
            self.send_response(404); self.end_headers(); return
        item = zim.get_entry_by_path(rel).get_item()
        data = bytes(item.content)
        self.send_response(200); self.send_header("Content-Type", item.mimetype)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass
print("main", zim.main_entry.get_item().path, "entries", zim.entry_count, "meta", zim.metadata_keys, flush=True)
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
