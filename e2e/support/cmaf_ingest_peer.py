"""Independent HTTPS receiver for the CMAF publisher GitHub E2E lane."""

import argparse
import json
import socket
import ssl
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Receiver(BaseHTTPRequestHandler):
    received = []
    connections = []
    disconnect_first_segment = False
    disconnected = False
    allow_empty_probe = False

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        is_probe = self.allow_empty_probe and self.path == "/publishing/" and length == 0
        if not is_probe and not 0 < length <= 1024 * 1024:
            self.send_error(413)
            return
        body = self.rfile.read(length)
        self.received.append(
            {"path": self.path, "content_type": self.headers.get("Content-Type"), "body": body.hex()}
        )
        self.connections.append({"path": self.path, "source_port": self.client_address[1]})
        if self.disconnect_first_segment and not self.disconnected and self.path.endswith(".m4s"):
            type(self).disconnected = True
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        self.send_response(201)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        if self.path == "/__connections":
            body = json.dumps(self.connections).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != "/__received":
            self.send_error(404)
            return
        paths = {entry["path"] for entry in self.received}
        namespace = {"dash": "urn:mpeg:dash:schema:mpd:2011"}
        for entry in self.received:
            if not entry["path"].endswith("/index.mpd"):
                continue
            try:
                root = ET.fromstring(bytes.fromhex(entry["body"]))
                template = root.find(".//dash:SegmentTemplate", namespace)
                timeline = template.findall("dash:SegmentTimeline/dash:S", namespace) if template is not None else []
                representation = root.find(".//dash:Representation", namespace)
                if (root.tag != "{urn:mpeg:dash:schema:mpd:2011}MPD"
                        or root.get("type") != "static" or template is None
                        or representation is None or len(timeline) != 1
                        or not representation.get("codecs", "").startswith("avc1.")
                        or int(timeline[0].get("d", "0")) != 1000):
                    raise ValueError("invalid static video MPD")
                base = entry["path"].rsplit("/", 1)[0]
                initialization = template.get("initialization", "")
                number = int(template.get("startNumber", "0"))
                media = template.get("media", "").replace("$Number%04d$", f"{number:04d}")
                representation_id = representation.get("id", "")
                initialization = initialization.replace("$RepresentationID$", representation_id)
                media = media.replace("$RepresentationID$", representation_id)
                if not initialization or number != 1001 or not media:
                    raise ValueError("invalid CMAF segment template")
                if f"{base}/{initialization}" not in paths or f"{base}/{media}" not in paths:
                    raise ValueError("MPD references missing CMAF objects")
            except (ET.ParseError, ValueError) as error:
                self.send_error(422, str(error))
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
    parser.add_argument("--disconnect-first-segment", action="store_true")
    parser.add_argument("--allow-empty-probe", action="store_true")
    parser.add_argument("--track-connections", action="store_true")
    arguments = parser.parse_args()
    Receiver.disconnect_first_segment = arguments.disconnect_first_segment
    Receiver.allow_empty_probe = arguments.allow_empty_probe
    if arguments.track_connections:
        Receiver.protocol_version = "HTTP/1.1"
    server = ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(arguments.certificate, arguments.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    Path(arguments.port_file).write_text(str(server.server_port))
    server.serve_forever()
