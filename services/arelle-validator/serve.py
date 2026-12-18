"""The validator's HTTP server: the same process locally and in the container.

    ARELLE_VALIDATOR_TOKEN=<any text> python serve.py [port]

Listens on 127.0.0.1 unless HOST says otherwise (the Dockerfile sets 0.0.0.0),
on the port given, else PORT, else 8787. Then point the application at it:

    BOLAGSVERKET_ARELLE_VALIDATOR_URL=http://127.0.0.1:8787/api/validate
    BOLAGSVERKET_ARELLE_VALIDATOR_TOKEN=<the same text>

Everything the server does is in arelle_validator.service, which knows nothing
about HTTP servers or hosts.
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from arelle_validator.service import handle  # noqa: E402


class Handler(BaseHTTPRequestHandler):
    server_version = "nonox-arelle-validator"
    sys_version = ""

    def _answer(self) -> None:
        status, body = handle(self.command, self.path, self.headers, self.rfile.read)
        payload = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = _answer

    def log_message(self, format, *args) -> None:  # noqa: A002
        """Silent: the service writes its own line per request, with no path and no names."""


def load_handler():
    return Handler


def main() -> None:
    port = int(sys.argv[1] if len(sys.argv) > 1 else os.environ.get("PORT") or 8787)
    host = os.environ.get("HOST") or "127.0.0.1"
    server = ThreadingHTTPServer((host, port), Handler)
    print(f"Arelle validator on http://{host}:{server.server_port}/api/validate", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
