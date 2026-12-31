"""Stands in for api.github.com: serves the fixture directory given as the first argument.

GET /repos/<owner>/<repo>/<name>  -> <name>.json, or <name>.2.json for the cursor `p2`.
A file <name>.status turns the answer into that HTTP status. A page is linked to its successor the way
GitHub does it. The port is written to the file named by the second argument.
"""
import http.server
import os
import sys
from urllib.parse import parse_qs, urlparse

root, port_file = sys.argv[1:3]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        name = os.path.basename(url.path)
        # Rejects a token the way GitHub rejects an expired one, so the anonymous retry is covered.
        if "Authorization" in self.headers and "stale-token" in self.headers["Authorization"]:
            return self.answer(401, b'{"message": "Bad credentials"}')
        status = os.path.join(root, "current", name + ".status")
        if os.path.exists(status):
            return self.answer(int(open(status).read()), b'{"message": "no"}')
        second = parse_qs(url.query).get("after") == ["p2"]
        path = os.path.join(root, "current", name + (".2.json" if second else ".json"))
        if not os.path.exists(path):
            return self.answer(200, b"[]")
        link = None
        if not second and os.path.exists(os.path.join(root, "current", name + ".2.json")):
            link = '<https://elsewhere.invalid/x?per_page=100&after=p2>; rel="next", <https://elsewhere.invalid/x?before=p0>; rel="prev"'
        return self.answer(200, open(path, "rb").read(), link)

    def answer(self, code, body, link=None):
        self.send_response(code)
        if link:
            self.send_header("link", link)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(port_file + ".tmp", port_file)
server.serve_forever()
