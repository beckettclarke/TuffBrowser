#!/usr/bin/env python3
"""Static server for the bench site. Threaded, quiet, keep-alive, no caching headers games."""
import http.server, socketserver, sys, os
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 256
os.chdir(sys.argv[1])
S(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
