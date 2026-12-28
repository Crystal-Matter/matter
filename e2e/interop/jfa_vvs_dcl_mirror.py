#!/usr/bin/env python3
"""Test-only HTTPS DCL VID signer records for SDK and Compose JFA scenarios."""

import argparse
import base64
import json
import ssl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


VENDOR_ID = 0xFFF1
ROOT_PATH = f"/dcl/pki/noc-vid-root-certificates/{VENDOR_ID}"
ICA_PATH = f"/dcl/pki/noc-vid-ica-certificates/{VENDOR_ID}"
SIGNER_PATH = f"/dcl/pki/noc-vid-certificates/{VENDOR_ID}/"


def record(state, key, certificate_type, is_root, vendor_id=VENDOR_ID):
    der = base64.b64decode(state[key])
    pem = "-----BEGIN CERTIFICATE-----\n" + base64.encodebytes(der).decode() + "-----END CERTIFICATE-----\n"
    return {"vid": vendor_id, "certificateType": certificate_type,
            "isRoot": is_root, "pemCert": pem}


def response(state, path):
    mode = state["mode"]
    if path == ROOT_PATH:
        records = [] if mode == "removed" else [record(
            state, "wrong_root_der" if mode == "wrong-root" else "root_der",
            "OperationalPKI", True,
            VENDOR_ID + 1 if mode == "wrong-vid" else VENDOR_ID)]
        return {"nocRootCertificates": {"certs": records}}
    if path == ICA_PATH:
        records = [] if mode == "removed" else [record(state, "ica_der", "OperationalPKI", False)]
        return {"nocIcaCertificates": {"certs": records}}
    if path == SIGNER_PATH + state["signer_skid"]:
        records = [] if mode == "removed" else [record(
            state, "wrong_signer_der" if mode == "wrong-signer" else "signer_der",
            "VIDSignerPKI", False)]
        return {"nocCertificatesByVidAndSkid": {"certs": records}}
    if path.startswith("/dcl/pki/revocation-points/"):
        return {"pkiRevocationDistributionPointsByIssuerSubjectKeyID": {"points": []}}
    return None


def handler_for(state_path):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if (self.headers.get("Cache-Control") != "no-cache, no-store, max-age=0"
                    or self.headers.get("Pragma") != "no-cache"):
                self.send_error(412, "DCL query must bypass HTTP caches")
                return
            try:
                state = json.loads(state_path.read_text())
                payload = response(state, self.path)
            except (KeyError, ValueError) as error:
                self.send_error(500, str(error))
                return
            if payload is None:
                self.send_error(404)
                return
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Age", "7" if state["mode"] == "stale" else "0")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format_string, *args):
            print(format_string % args, flush=True)

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--cert", type=Path, required=True)
    parser.add_argument("--key", type=Path, required=True)
    # Compose peers need a reachable listener. The SDK harness runs on one host.
    parser.add_argument("--bind", choices=("0.0.0.0", "127.0.0.1"), default="0.0.0.0")
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.bind, 443), handler_for(args.state))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print(f"JFA test DCL mirror listening on {args.bind}:443", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
