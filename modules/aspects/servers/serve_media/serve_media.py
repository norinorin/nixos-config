#!/usr/bin/env python3

import argparse
import base64
import json
import logging
import mimetypes
import os
import re
import socket
import struct
import sys
import threading
import time
import xml.etree.ElementTree as ET
from contextlib import suppress
from dataclasses import dataclass
from email.utils import formatdate
from functools import partial
from html import escape
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from pathlib import Path, PurePosixPath
from typing import TypedDict, override
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, quote, unquote, urlparse
from urllib.request import urlopen

from anime_rpc.matcher import generate_regex_pattern

VIDEO_EXTENSIONS = {".mp4", ".mkv", ".avi", ".mov"}
ANIME_RPC_HOST = "127.0.0.1"
ANIME_RPC_PORT = 56727
ORIGIN_NAME = "serve_media"
DISPLAY_NAME = "mpv-android (Streaming via WebDAV)"
_LOGGER = logging.getLogger(__name__)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)


@dataclass
class Args:
    port: int
    path: Path


class TelemetryPayload(TypedDict):
    path: str
    title: str
    duration: float
    position: float
    paused: bool
    stopped: bool
    speed: float


class RPCConfig(TypedDict):
    title: str
    image_url: str
    url: str
    rewatching: bool
    episode_offset: int
    disable_tracking: bool
    application_id: int | str
    match: str


parser = argparse.ArgumentParser("serve_media")
_ = parser.add_argument("--port", "-p", type=int, default=8000)
_ = parser.add_argument("path", default=Path.cwd().resolve(), nargs="?", type=Path)
args = parser.parse_args(namespace=Args)


class MinimalWSClient:
    def __init__(self, host: str, port: int, path: str = "/ws") -> None:
        self.host = host
        self.port = port
        self.path = path
        self.sock: socket.socket | None = None

    def connect(self) -> bool:
        if self.sock is not None:
            return True
        try:
            sock = socket.create_connection((self.host, self.port), timeout=2.0)
            key = base64.b64encode(os.urandom(16)).decode("ascii")
            handshake = (
                f"GET {self.path} HTTP/1.1\r\n"
                f"Host: {self.host}:{self.port}\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\n"
                "Sec-WebSocket-Version: 13\r\n\r\n"
            )
            sock.sendall(handshake.encode("utf-8"))

            response = b""
            while b"\r\n\r\n" not in response:
                chunk = sock.recv(1024)
                if not chunk:
                    sock.close()
                    return False
                response += chunk

            if b"101" not in response.split(b"\r\n", 1)[0]:
                sock.close()
                return False

            sock.setblocking(False)
            self.sock = sock
            return True
        except OSError:
            return False

    def _build_frame(self, opcode: int, payload: bytes) -> bytes:
        length = len(payload)
        header = bytearray([0x80 | opcode])
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))

        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        return bytes(header) + mask + masked

    def _drain_incoming(self) -> None:
        if self.sock is None:
            return
        try:
            while True:
                chunk = self.sock.recv(4096)
                if not chunk or (chunk[0] & 0x0F) == 0x8:  # EOF or WS close frame
                    self.close()
                    return
                if (chunk[0] & 0x0F) == 0x9:  # WS ping
                    self.sock.setblocking(True)
                    self.sock.sendall(self._build_frame(0xA, b""))
                    self.sock.setblocking(False)
        except BlockingIOError:
            pass
        except OSError:
            self.close()

    def send_json(self, payload: dict[str, object]) -> bool:
        if self.sock is not None:
            self._drain_incoming()

        if not self.connect() or self.sock is None:
            return False

        frame = self._build_frame(0x1, json.dumps(payload).encode("utf-8"))
        for _attempt in range(2):
            try:
                self.sock.setblocking(True)
                self.sock.sendall(frame)
                self.sock.setblocking(False)
                return True
            except OSError:
                self.close()
                if not self.connect() or self.sock is None:
                    return False
        return False

    def close(self) -> None:
        if self.sock is not None:
            with suppress(OSError):
                self.sock.setblocking(True)
                self.sock.sendall(self._build_frame(0x8, b""))
            with suppress(OSError):
                self.sock.close()
            self.sock = None


class AnimeRPCBridge:
    def __init__(self, media_root: Path) -> None:
        self.media_root = media_root.resolve()
        self.ws = MinimalWSClient(ANIME_RPC_HOST, ANIME_RPC_PORT)
        self.lock = threading.Lock()
        self.last_heartbeat = 0.0
        self.active = False
        self._rpc_cache: dict[Path, tuple[float, RPCConfig]] = {}
        self._client_streams: dict[str, Path] = {}

        threading.Thread(target=self._watchdog_loop, daemon=True).start()

    def _clear_presence(self) -> None:
        if self.active:
            _ = self.ws.send_json({"origin": ORIGIN_NAME})
            self.ws.close()
            self.active = False

    def _watchdog_loop(self) -> None:
        while True:
            time.sleep(2.0)
            with self.lock:
                if self.active and (time.monotonic() - self.last_heartbeat) > 6.0:
                    self._clear_presence()

    def _get_rpc_config(self, folder: Path) -> RPCConfig | None:
        rpc_file = folder / ".rpc"
        if not rpc_file.is_file():
            return None

        mtime = rpc_file.stat().st_mtime
        cached = self._rpc_cache.get(folder)
        if cached and cached[0] == mtime:
            return cached[1]

        url = f"http://{ANIME_RPC_HOST}:{ANIME_RPC_PORT}/rpc?dir={quote(str(folder))}"
        try:
            with urlopen(url, timeout=1.5) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                self._rpc_cache[folder] = (mtime, data)
                return data
        except (HTTPError, URLError, OSError):
            return None

    def record_stream(self, client_ip: str, file_path: Path) -> None:
        with self.lock:
            self._client_streams[client_ip] = file_path.resolve()

    def _resolve_local_file(self, payload: TelemetryPayload, client_ip: str) -> Path | None:
        raw_path = str(payload.get("path", ""))
        if raw_path.startswith(("http://", "https://")):
            rel = unquote(urlparse(raw_path).path).lstrip("/")
            candidate = (self.media_root / rel).resolve()
            if candidate.is_relative_to(self.media_root) and candidate.is_file():
                return candidate

        return self._client_streams.get(client_ip)

    @staticmethod
    def _extract_episode(filename: str, pattern: str, offset: int) -> tuple[str, str | None] | None:
        if pattern.lower() == "movie":
            return "Movie", None

        regex = pattern.replace("%ep%", r"(?P<ep>\d+(?:\.\d+)?)", 1).replace(
            "%title%", r"(?P<title>.+)", 1
        )
        match = re.search(regex, filename)
        if not match:
            return None

        ep = re.sub(r"^0+(?=\d)", "", match.group("ep"))
        ep_title = match.groupdict().get("title")
        if ep_title:
            ep_title = ep_title.strip()

        if offset:
            try:
                shifted = float(ep) + offset
                ep = str(int(shifted)) if shifted.is_integer() else f"{shifted:g}"
            except ValueError:
                pass

        return ep, ep_title

    def handle_telemetry(self, payload: TelemetryPayload, client_ip: str) -> None:
        with self.lock:
            if payload.get("stopped"):
                self._clear_presence()
                return

            local_file = self._resolve_local_file(payload, client_ip)
            if not local_file or not local_file.is_file():
                return

            config = self._get_rpc_config(local_file.parent)
            if not config:
                return

            duration_ms = int(float(payload.get("duration") or 0) * 1000)
            position_ms = int(float(payload.get("position") or 0) * 1000)
            if duration_ms <= 0:
                return

            state: dict[str, object] = {
                "origin": ORIGIN_NAME,
                "display_name": DISPLAY_NAME,
                "position": position_ms,
                "duration": duration_ms,
                "watching_state": 1 if payload.get("paused") else 2,
                "rewatching": config.get("rewatching", False),
                "disable_tracking": config.get("disable_tracking", False),
                "url": config.get("url", ""),
                "application_id": config.get("application_id", "default"),
                "speed": float(payload.get("speed")),
            }

            if title := config.get("title"):
                state["title"] = title
            if image_url := config.get("image_url"):
                state["image_url"] = image_url

            if pattern := (config.get("match") or generate_regex_pattern(local_file.parent)):
                parsed_ep = self._extract_episode(
                    local_file.name,
                    str(pattern),
                    int(config.get("episode_offset") or 0),
                )
                if not parsed_ep:
                    return
                state["episode"], ep_title = parsed_ep
                if ep_title:
                    state["episode_title"] = ep_title

            if self.ws.send_json(state):
                self.active = True
                self.last_heartbeat = time.monotonic()


class PlaylistHandler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_OPTIONS(self):
        self.send_response(HTTPStatus.OK)
        self.send_header("Allow", "OPTIONS, GET, HEAD, PROPFIND")
        self.send_header("DAV", "1")
        self.send_header("Content-Length", "0")
        self.end_headers()

    @override
    def do_HEAD(self):
        parsed = urlparse(self.path)
        if playlist_dir := self._resolve_playlist_dir(parsed.path):
            content = self._build_playlist(playlist_dir)
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/x-mpegURL")
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            return

        file_path = Path(self.translate_path(self.path))
        if file_path.is_file() and file_path.suffix.lower() in VIDEO_EXTENSIONS:
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(file_path.stat().st_size))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            return
        super().do_HEAD()

    @override
    def do_GET(self):
        parsed = urlparse(self.path)

        if parsed.path == "/_rpc_status":
            qs = parse_qs(parsed.query)
            payload: TelemetryPayload = {
                "path": qs.get("path", [""])[0],
                "title": qs.get("title", [""])[0],
                "position": float(qs.get("position", [0])[0]),
                "duration": float(qs.get("duration", [0])[0]),
                "paused": qs.get("paused", ["false"])[0] == "true",
                "stopped": qs.get("stopped", ["false"])[0] == "true",
                "speed": float(qs.get("speed", [1])[0]),
            }
            bridge.handle_telemetry(payload, self.client_address[0])
            self.send_response(HTTPStatus.NO_CONTENT)
            self.end_headers()
            return

        if playlist_dir := self._resolve_playlist_dir(parsed.path):
            return self._serve_playlist(playlist_dir)

        file_path = Path(self.translate_path(self.path))
        if file_path.is_file() and file_path.suffix.lower() in VIDEO_EXTENSIONS:
            bridge.record_stream(self.client_address[0], file_path)
            return self._serve_file_range(file_path)

        return super().do_GET()

    @staticmethod
    def _append_dav_response(
        multistatus: ET.Element,
        href: str,
        display_name: str,
        mtime: float,
        *,
        is_dir: bool = False,
        content_length: int = 0,
        content_type: str = "application/octet-stream",
    ) -> None:
        resp = ET.SubElement(multistatus, "D:response")
        ET.SubElement(resp, "D:href").text = href
        propstat = ET.SubElement(resp, "D:propstat")
        prop = ET.SubElement(propstat, "D:prop")
        res_type = ET.SubElement(prop, "D:resourcetype")
        ET.SubElement(prop, "D:displayname").text = display_name
        ET.SubElement(prop, "D:getlastmodified").text = formatdate(mtime, usegmt=True)

        if is_dir:
            ET.SubElement(res_type, "D:collection")
        else:
            ET.SubElement(prop, "D:getcontentlength").text = str(content_length)
            ET.SubElement(prop, "D:getcontenttype").text = content_type

        ET.SubElement(propstat, "D:status").text = "HTTP/1.1 200 OK"

    def do_PROPFIND(self):
        req_path = unquote(urlparse(self.path).path)
        root_dir = Path(self.directory).resolve()
        multistatus = ET.Element("D:multistatus", {"xmlns:D": "DAV:"})

        if playlist_dir := self._resolve_playlist_dir(req_path):
            videos = [
                c
                for c in playlist_dir.iterdir()
                if c.is_file() and c.suffix.lower() in VIDEO_EXTENSIONS
            ]
            if not videos:
                self.send_error(HTTPStatus.NOT_FOUND)
                return

            content = self._build_playlist(playlist_dir)
            self._append_dav_response(
                multistatus,
                quote(req_path),
                PurePosixPath(req_path).name,
                max(v.stat().st_mtime for v in videos),
                content_length=len(content),
                content_type="application/x-mpegURL",
            )
        else:
            fs_path = Path(self.translate_path(self.path))
            if not fs_path.exists():
                self.send_error(HTTPStatus.NOT_FOUND)
                return

            depth = self.headers.get("Depth", "1")
            targets = [fs_path]
            if fs_path.is_dir() and depth != "0":
                targets.extend(
                    c
                    for c in sorted(fs_path.iterdir(), key=lambda p: p.name.lower())
                    if not c.name.startswith(".")
                )

            for item in targets:
                rel = item.resolve().relative_to(root_dir).as_posix()
                href = "/" if rel == "." else "/" + quote(rel)
                if item.is_dir() and not href.endswith("/"):
                    href += "/"

                stat = item.stat()
                mime, _ = mimetypes.guess_type(item.name)
                self._append_dav_response(
                    multistatus,
                    href,
                    item.name,
                    stat.st_mtime,
                    is_dir=item.is_dir(),
                    content_length=stat.st_size,
                    content_type=mime or "application/octet-stream",
                )

            if fs_path.is_dir() and depth != "0" and fs_path != root_dir:
                videos = [
                    c for c in targets[1:] if c.is_file() and c.suffix.lower() in VIDEO_EXTENSIONS
                ]
                playlist_name = f"{fs_path.name}.m3u8"
                if videos and not (fs_path / playlist_name).exists():
                    rel_dir = fs_path.resolve().relative_to(root_dir).as_posix()
                    content = self._build_playlist(fs_path)
                    self._append_dav_response(
                        multistatus,
                        f"/{quote(rel_dir)}/{quote(playlist_name)}",
                        playlist_name,
                        max(v.stat().st_mtime for v in videos),
                        content_length=len(content),
                        content_type="application/x-mpegURL",
                    )

        body = b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(
            multistatus, encoding="utf-8"
        )
        self.send_response(HTTPStatus.MULTI_STATUS)
        self.send_header("Content-Type", 'application/xml; charset="utf-8"')
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        _ = self.wfile.write(body)

    def _clean_filename(self, filename: str) -> str:
        return re.sub(r"\([^)]*\)|\[[^]]*\]", "", filename)

    def _build_playlist(self, dir: Path) -> bytes:
        host = self.headers.get("Host", "")
        playlist = ["#EXTM3U"]
        files = [f for f in sorted(dir.iterdir()) if f.suffix.lower() in VIDEO_EXTENSIONS]
        cleaned = [self._clean_filename(f.stem) for f in files]
        if cleaned:
            prefix = os.path.commonprefix(cleaned)  # noqa: RUF071
            suffix = os.path.commonprefix([s[::-1] for s in cleaned])[::-1]  # noqa: RUF071
        else:
            prefix = suffix = ""
        for file, name in zip(files, cleaned, strict=True):
            rel_path = file.relative_to(args.path)
            url_path = "/".join(quote(part) for part in rel_path.parts)
            url = f"http://{host}/{url_path}"
            title = name[len(prefix) : len(name) - len(suffix) if suffix else None].strip(" _-")
            playlist.append(f"#EXTINF:-1,{title}")
            playlist.append(url)
        return "\n".join(playlist).encode("utf-8")

    def _resolve_playlist_dir(self, url_path: str) -> Path | None:
        if not url_path.endswith(".m3u8"):
            return None
        root = args.path.resolve()
        rel = PurePosixPath(unquote(url_path).lstrip("/"))
        direct = (args.path / rel.with_suffix("")).resolve()
        if direct.is_relative_to(root) and direct.is_dir():
            return direct

        parent = (args.path / rel.parent).resolve()
        if (
            parent != root
            and parent.is_relative_to(root)
            and parent.is_dir()
            and rel.stem == parent.name
        ):
            return parent

        return None

    def _serve_playlist(self, dir: Path):
        content = self._build_playlist(dir)
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "application/x-mpegURL")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        with suppress(ConnectionResetError, BrokenPipeError):
            _ = self.wfile.write(content)

    def _serve_file_range(self, path: Path):
        file_size = path.stat().st_size
        range_header = self.headers.get("Range")

        start = 0
        end = file_size - 1

        if range_header:
            range_str = range_header.strip().split("=")[-1]
            if "-" in range_str:
                start_str, end_str = range_str.split("-", 1)
                if start_str:
                    start = int(start_str)
                if end_str:
                    end = int(end_str)

        end = min(end, file_size - 1)
        if start > end or start < 0:
            self.send_error(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
            return

        length = end - start + 1
        self.send_response(206 if range_header else 200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        if range_header:
            self.send_header("Content-Range", f"bytes {start}-{end}/{file_size}")
        self.end_headers()

        remaining = length
        with path.open("rb") as f, suppress(ConnectionResetError, BrokenPipeError):
            _ = f.seek(start)
            while remaining > 0:
                chunk = f.read(min(65536, remaining))
                if not chunk:
                    break
                _ = self.wfile.write(chunk)
                remaining -= len(chunk)

    @override
    def list_directory(self, path: str | os.PathLike[str]) -> BytesIO | None:
        # copied from https://github.com/python/cpython/blob/fd0400585eb957c7d10812d87a8cb9e1f3c72519/Lib/http/server.py#L817C1-L868C17
        try:
            paths = os.listdir(path)
        except OSError:
            self.send_error(HTTPStatus.NOT_FOUND, "No permission to list directory")
            return None
        paths.sort(key=lambda a: a.lower())
        r: list[str] = []
        displaypath = self.path
        displaypath = displaypath.split("#", 1)[0]
        displaypath = displaypath.split("?", 1)[0]
        try:
            displaypath = unquote(displaypath, errors="surrogatepass")
        except UnicodeDecodeError:
            displaypath = unquote(displaypath)
        displaypath = escape(displaypath, quote=False)
        enc = sys.getfilesystemencoding()
        title = f"Directory listing for {displaypath}"
        r.append("<!DOCTYPE HTML>")
        r.append('<html lang="en">')
        r.append("<head>")
        r.append(f'<meta charset="{enc}">')
        r.append('<style type="text/css">\n:root {\ncolor-scheme: light dark;\n}\n</style>')
        r.append(f"<title>{title}</title>\n</head>")
        r.append(f"<body>\n<h1>{title}</h1>")
        r.append("<hr>\n<ul>")
        url_path = PurePosixPath(urlparse(self.path).path)
        if url_path != PurePosixPath("/"):
            parent = str(url_path.parent)
            parent += "/" * (not parent.endswith("/"))
            r.append(f'<li><a href="{parent}">../</a></li>')
        if any(Path(name).suffix.lower() in VIDEO_EXTENSIONS for name in paths):
            playlist_path = displaypath.rstrip("/") + ".m3u8"
            playlist_name = playlist_path.rstrip("/").split("/")[-1]
            r.append(f'<li><a href="{quote(playlist_path)}">{escape(playlist_name)}</a></li>\n')
        for name in paths:
            fullname = os.path.join(path, name)
            displayname = linkname = name
            if os.path.isdir(fullname):
                displayname = name + "/"
                linkname = name + "/"
            if os.path.islink(fullname):
                displayname = name + "@"
            r.append(
                f'<li><a href="{quote(linkname, errors="surrogatepass")}">{escape(displayname, quote=False)}</a></li>'
            )
        r.append("</ul>\n<hr>\n</body>\n</html>\n")
        encoded = "\n".join(r).encode(enc, "surrogateescape")
        f = BytesIO()
        _ = f.write(encoded)
        _ = f.seek(0)
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-type", f"text/html; charset={enc}")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        return f


if __name__ == "__main__":
    _LOGGER.info("Serving %s at http://0.0.0.0:%d", args.path, args.port)
    bridge = AnimeRPCBridge(args.path)
    try:
        handler = partial(PlaylistHandler, directory=str(args.path))
        ThreadingHTTPServer(("0.0.0.0", args.port), handler).serve_forever()  # noqa: S104
    except KeyboardInterrupt:
        _LOGGER.info("\nExiting...")
