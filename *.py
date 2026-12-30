cat << 'EOF' > /home/kali/android_8080_ctrl.py
#!/usr/bin/env python3
"""Local HTTP control UI for Termux/Android with Bearer auth and CLI bind flags."""

import argparse
import hmac
import json
import os
import secrets
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = {"duty_pct": 50, "auto_voc": True, "last_note": "ready"}
AUTH_TOKEN = ""


def _render_html() -> str:
    return """<!doctype html>
<html>
<head><meta charset="utf-8"><title>Android :8080 Control</title></head>
<body>
  <h3>Local Control</h3>
  <label>Bearer Token: <input id="token" type="password" placeholder="optional if disabled"></label>
  <button onclick="refresh()">Refresh</button>
  <br><br>
  <label>PWM Duty (%): <input id="duty" type="number" min="0" max="100" value="50"></label>
  <button onclick="sendDuty()">Apply</button>
  <pre id="out">Loading...</pre>
  <script>
    function authHeaders() {
      const tok = document.getElementById('token').value.trim();
      return tok ? {'Authorization': 'Bearer ' + tok} : {};
    }
    async function refresh() {
      const r = await fetch('/api/status', {headers: authHeaders()});
      const text = await r.text();
      document.getElementById('out').textContent = r.status + ': ' + text;
    }
    async function sendDuty() {
      const duty = Number(document.getElementById('duty').value);
      const r = await fetch('/api/duty', {
        method: 'POST',
        headers: Object.assign({'Content-Type': 'application/json'}, authHeaders()),
        body: JSON.stringify({duty_pct: duty})
      });
      const text = await r.text();
      document.getElementById('out').textContent = r.status + ': ' + text;
    }
    refresh();
  </script>
</body>
</html>
"""


def _is_authorized(auth_header: str | None) -> bool:
    if not AUTH_TOKEN:
        return True
    if not auth_header:
        return False
    scheme, _, token = auth_header.partition(" ")
    if scheme.lower() != "bearer" or not token:
        return False
    return hmac.compare_digest(token.encode("utf-8"), AUTH_TOKEN.encode("utf-8"))


class Handler(BaseHTTPRequestHandler):
    def _send_json(self, code: int, payload: dict) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _require_auth(self) -> bool:
        if _is_authorized(self.headers.get("Authorization")):
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Bearer realm="android-ctrl"')
        self.send_header("Content-Type", "application/json")
        body = b'{"error":"unauthorized"}'
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        return False

    def do_GET(self):
        if self.path == "/api/status":
            if not self._require_auth():
                return
            self._send_json(200, STATE)
            return
        body = _render_html().encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path != "/api/duty":
            self.send_error(404)
            return
        if not self._require_auth():
            return
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length) or b"{}")
        if "duty_pct" in payload:
            duty = max(0, min(100, int(payload["duty_pct"])))
            STATE["duty_pct"] = duty
            STATE["last_note"] = f"updated duty_pct={duty}"
        self._send_json(200, STATE)

    def log_message(self, fmt, *args):
        return


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Android local control HTTP server.")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1).")
    parser.add_argument("--port", type=int, default=8080, help="Bind port (default: 8080).")
    parser.add_argument(
        "--token",
        default=os.environ.get("ANDROID_CTRL_TOKEN", ""),
        help="Bearer token (or set ANDROID_CTRL_TOKEN).",
    )
    parser.add_argument(
        "--generate-token",
        action="store_true",
        help="Generate a random bearer token if none was provided.",
    )
    parser.add_argument(
        "--allow-remote",
        action="store_true",
        help="Allow binding outside loopback without a token (not recommended).",
    )
    return parser.parse_args()


def main() -> None:
    global AUTH_TOKEN
    args = parse_args()

    if args.generate_token and not args.token:
        AUTH_TOKEN = secrets.token_urlsafe(24)
        print(f"Generated Bearer token: {AUTH_TOKEN}")
    else:
        AUTH_TOKEN = args.token

    is_loopback = args.host in ("127.0.0.1", "localhost", "::1")
    if not is_loopback and not AUTH_TOKEN and not args.allow_remote:
        raise SystemExit(
            "Refusing non-loopback --host without --token / ANDROID_CTRL_TOKEN "
            "(pass --allow-remote to override)."
        )

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    auth_mode = "bearer-enabled" if AUTH_TOKEN else "auth-disabled"
    print(f"Listening on http://{args.host}:{args.port} ({auth_mode})")
    server.serve_forever()


if __name__ == "__main__":
    main()
EOF
chmod +x /home/kali/android_8080_ctrl.py
