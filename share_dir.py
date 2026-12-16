#!/usr/bin/env python3

# Symlink to your ~/.local/bin/ directory, as share-dir
#
# Shares a folder through a Cloudflare quick tunnel, to show a mockup to a client:
#
#   share-dir [--local] <dir>
#
# Prints the link to send: the tunnel's address and a secret path, both drawn afresh at
# each start. Anything outside that path is a 404, so the scanners that find the tunnel
# see nothing; under it, every file of <dir> except hidden ones, never a folder's listing.
# Caching is off: a reload shows the files as they are now. Ctrl-C stops the tunnel too,
# and the link dies with it. --local serves on loopback only, without the tunnel.

from __future__ import annotations

import argparse
import functools
import http.server
import re
import secrets
import subprocess
import sys
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Union
from urllib.parse import quote, unquote, urlsplit


@dataclass(frozen=True)
class Redirect:
    location: str


@dataclass(frozen=True)
class Serve:
    relative_path: str


@dataclass(frozen=True)
class NotFound:
    pass


Route = Union[Redirect, Serve, NotFound]


def route(url_path: str, prefix: str, root: Path) -> Route:
    if url_path == prefix.rstrip("/"):
        return Redirect(prefix)
    if not url_path.startswith(prefix):
        return NotFound()
    relative = unquote(url_path[len(prefix):])
    if relative == "" or relative.endswith("/"):
        relative += "index.html"
    if "\0" in relative or any(part == "" or part.startswith(".") for part in relative.split("/")):
        return NotFound()
    root = root.resolve()
    target = (root / relative).resolve()
    if not target.is_relative_to(root) or not target.is_file():
        return NotFound()
    return Serve(target.relative_to(root).as_posix())


def public_url(cloudflared_line: str) -> str | None:
    found = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", cloudflared_line)
    return found.group(0) if found else None


class Handler(http.server.SimpleHTTPRequestHandler):
    prefix = ""

    def do_GET(self):
        if self.routed():
            super().do_GET()

    def do_HEAD(self):
        if self.routed():
            super().do_HEAD()

    def routed(self) -> bool:
        match route(urlsplit(self.path).path, self.prefix, Path(self.directory)):
            case Redirect(location):
                self.send_response(301)
                self.send_header("Location", location)
                self.end_headers()
                return False
            case Serve(relative_path):
                self.path = "/" + quote(relative_path)
                return True
            case NotFound():
                self.send_error(404)
                return False

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Robots-Tag", "noindex, nofollow")
        self.send_header("Referrer-Policy", "no-referrer")
        super().end_headers()


def tunnel(local_url: str, prefix: str) -> None:
    """Runs cloudflared until it exits, printing the link to send once it is known."""
    try:
        cloudflared = subprocess.Popen(
            ["cloudflared", "tunnel", "--no-autoupdate", "--url", local_url],
            stderr=subprocess.PIPE, text=True,
        )
    except FileNotFoundError:
        sys.exit("cloudflared is not installed")
    assert cloudflared.stderr
    try:
        for line in cloudflared.stderr:
            url = public_url(line)
            if url:
                print(f"\nLink to send: {url}{prefix}\n", flush=True)
            elif " ERR " in line:
                print(line, end="", flush=True)
    finally:
        cloudflared.terminate()
        cloudflared.wait()


def main() -> None:
    parser = argparse.ArgumentParser(description="Share a folder through a Cloudflare quick tunnel.")
    parser.add_argument("--local", action="store_true", help="serve on loopback only, without the tunnel")
    parser.add_argument("dir", type=Path)
    args = parser.parse_args()
    if not args.dir.is_dir():
        sys.exit(f"not a folder: {args.dir}")

    prefix = f"/{secrets.token_urlsafe(24)}/"
    handler = functools.partial(type("Shared", (Handler,), {"prefix": prefix}), directory=str(args.dir.resolve()))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    local_url = f"http://127.0.0.1:{server.server_address[1]}"
    print(f"Serving {args.dir.resolve()} at {local_url}{prefix}", flush=True)
    try:
        if args.local:
            server.serve_forever()
        else:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            tunnel(local_url, prefix)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
