"""Independent TLS receiver with explicit CMAF segment rejection scenarios."""

import argparse
import json
import ssl
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Receiver(BaseHTTPRequestHandler):
    received = []
    first_precondition_sent = False

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length > 1024 * 1024 or (length == 0 and not self.path.endswith("/")):
            self.send_error(413)
            return
        body = self.rfile.read(length)
        self.received.append({
            "path": self.path,
            "content_type": self.headers.get("Content-Type"),
            "body": body.hex(),
        })
        status = 201
        if self.path.endswith(".m4s"):
            if "/session_42/" in self.path and not self.first_precondition_sent:
                type(self).first_precondition_sent = True
                status = 412
            elif "/session_43/" in self.path or "/session_45/" in self.path:
                status = 412
            elif "/session_44/" in self.path:
                status = 403
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        if self.path != "/__received":
            self.send_error(404)
            return
        body = json.dumps(self.received).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--certificate", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--port-file", required=True)
    arguments = parser.parse_args()
    server = HTTPServer(("127.0.0.1", 0), Receiver)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(arguments.certificate, arguments.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    Path(arguments.port_file).write_text(str(server.server_port))
    server.serve_forever()
