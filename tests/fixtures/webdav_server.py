"""Read-only localhost WebDAV fixture. Credentials: fixture / fixture; not for deployment."""
import base64
import sys
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.etree import ElementTree

AUTH = "Basic " + base64.b64encode(b"fixture:fixture").decode()
FOLDERS = {
    "/dav-a/": ["/dav-a/vault/"],
    "/dav-a/vault/": [],
    "/dav-b/": [],
}


class DAV(BaseHTTPRequestHandler):
    def do_PROPFIND(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.headers.get("Authorization") != AUTH:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Issue 1 fixture"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path not in FOLDERS:
            self.send_error(404)
            return
        paths = [self.path]
        if self.headers.get("Depth") != "0":
            paths += FOLDERS[self.path]
        responses = "".join(
            f"<D:response><D:href>{path}</D:href><D:propstat><D:prop>"
            "<D:resourcetype><D:collection/></D:resourcetype>"
            "<D:getlastmodified>Fri, 04 Dec 2026 12:00:00 GMT</D:getlastmodified>"
            "<D:getcontentlength>0</D:getcontentlength></D:prop>"
            "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            for path in paths
        )
        body = ('<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">' + responses + "</D:multistatus>").encode()
        self.send_response(207)
        self.send_header("Content-Type", "application/xml; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check():
    server = ThreadingHTTPServer(("127.0.0.1", 0), DAV)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/dav-a/"
    try:
        try:
            urllib.request.urlopen(urllib.request.Request(url, method="PROPFIND"))
            raise AssertionError("Unauthenticated request accepted")
        except urllib.error.HTTPError as error:
            assert error.code == 401
        request = urllib.request.Request(url, method="PROPFIND", headers={"Authorization": AUTH, "Depth": "1"})
        with urllib.request.urlopen(request) as response:
            assert response.status == 207
            root = ElementTree.fromstring(response.read())
            assert [item.text for item in root.findall(".//{DAV:}href")] == ["/dav-a/", "/dav-a/vault/"]
        request.add_header("Depth", "0")
        with urllib.request.urlopen(request) as response:
            assert len(ElementTree.fromstring(response.read()).findall("{DAV:}response")) == 1
        print("PASS: WebDAV fixture requires Basic auth and honors PROPFIND Depth")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    if "--check" in sys.argv:
        check()
    else:
        ThreadingHTTPServer(("127.0.0.1", 18761), DAV).serve_forever()
