#!/usr/bin/env python3
"""The bench site on IPv6 loopback: http://[::1]:<port>/ (a host the filter lists have no entry for)."""
import http.server, socketserver, socket, sys, os
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()
class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 256
os.chdir(sys.argv[1])
S(("::1", int(sys.argv[2])), H).serve_forever()
