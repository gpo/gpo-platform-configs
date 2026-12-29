"""Stands in front of a fake Cloud Storage server and refuses what the
cedar-backup account may not do (tf/modules/app/cedar/backup.tf): it can create
and list objects, but not replace, read, or delete them. Cloud Storage asks for
the delete permission when an upload would replace an object. Also splits lists
into pages, as Cloud Storage does: the fake server cuts them short instead.
Usage: bucket-permissions.py <fake server's host> [objects per page] [pattern:
refuse to create the objects whose name it matches]"""
import http.client
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, parse_qsl, quote, urlencode, urlsplit

UPSTREAM = sys.argv[1]
PAGE = int(sys.argv[2]) if len(sys.argv) > 2 else 1000
REFUSE = sys.argv[3] if len(sys.argv) > 3 else None


def upstream(method, path, body=None, headers=None):
    conn = http.client.HTTPConnection(UPSTREAM, 4443, timeout=60)
    conn.request(method, path, body, headers or {})
    return conn.getresponse()


def upload_name(url, body):
    name = parse_qs(url.query).get("name")
    if name:
        return name[0]
    found = re.search(rb'"name":\s*("(?:[^"\\]|\\.)*")', body)
    return json.loads(found.group(1)) if found else None


def list_page(url):
    query = dict(parse_qsl(url.query))
    first = int(query.pop("pageToken", 0))
    last = first + min(int(query.pop("maxResults", PAGE)), PAGE)
    answer = upstream("GET", f"{url.path}?{urlencode(query)}")
    listing = json.loads(answer.read())
    items = listing.get("items", [])
    if first > 0:
        listing.pop("prefixes", None)
    listing["items"] = items[first:last]
    if last < len(items):
        listing["nextPageToken"] = str(last)
    return answer.status, {"Content-Type": "application/json"}, json.dumps(listing).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def refusal(self, url, body):
        """The missing permission, or None if the request is allowed."""
        if self.command == "PUT" and "upload_id" in url.query:
            return None
        if self.command == "GET":
            listing = re.fullmatch(r"/storage/v1/b/[^/]+(/o|/storageLayout)?", url.path)
            return None if listing else "storage.objects.get"
        create = re.fullmatch(r"/(?:resumable/)?upload/storage/v1/b/([^/]+)/o", url.path)
        if self.command == "POST" and create:
            name = upload_name(url, body)
            if REFUSE and re.match(REFUSE, name):
                return "storage.objects.create"
            existing = upstream("GET", f"/storage/v1/b/{create[1]}/o/{quote(name, safe='')}")
            existing.read()
            return "storage.objects.delete" if existing.status == 200 else None
        return "storage.objects.delete"

    def handle_request(self):
        url = urlsplit(self.path)
        body = self.read_body()
        missing = self.refusal(url, body)
        print(self.command, url.path, f"REFUSED {missing}" if missing else "ok", flush=True)
        if missing:
            message = f"cedar-backup does not have {missing} access"
            status, headers, data = 403, {}, json.dumps({"error": {"code": 403, "message": message}}).encode()
        elif self.command == "GET" and re.fullmatch(r"/storage/v1/b/[^/]+/o", url.path):
            status, headers, data = list_page(url)
        else:
            sent = {k: v for k, v in self.headers.items() if k.lower() not in ("transfer-encoding", "content-length")}
            # the fake server lacks the path gcloud starts large uploads on
            path = self.path.replace("/resumable/upload/", "/upload/", 1)
            answer = upstream(self.command, path, body, {**sent, "Content-Length": str(len(body))})
            status, headers, data = answer.status, dict(answer.getheaders()), answer.read()
        self.send_response(status)
        for key, value in headers.items():
            if key.lower() not in ("content-length", "transfer-encoding", "connection", "date", "server"):
                self.send_header(key, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def read_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length", 0)))
        body = b""
        while size := int(self.rfile.readline().split(b";")[0], 16):
            body += self.rfile.read(size)
            self.rfile.readline()
        self.rfile.readline()
        return body

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_request

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Handler).serve_forever()
