#!/usr/bin/env python3

import argparse
import base64
import json
import logging
import mimetypes
import os
import re
import socket
import stat
import struct
import sys
import threading
import time
import xml.etree.ElementTree as ET
from contextlib import suppress
from dataclasses import dataclass
from datetime import UTC
from email.utils import formatdate, parsedate_to_datetime
from functools import partial
from html import escape
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from pathlib import Path, PurePosixPath
from typing import ClassVar, TypedDict, override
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
_SENDFILE_MAX = 0x7FFFF000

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
        try:
            st = rpc_file.stat()
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None

        mtime = st.st_mtime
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

            if not (local_file := self._resolve_local_file(payload, client_ip)):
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
    root_dir: ClassVar[Path]

    def do_OPTIONS(self):
        self.send_response(HTTPStatus.OK)
        self.send_header("Allow", "OPTIONS, GET, HEAD, PROPFIND")
        self.send_header("DAV", "1")
        self.send_header("Content-Length", "0")
        self.end_headers()

    @override
    def do_HEAD(self) -> None:
        if not self._handle_file_or_playlist(send_body=False):
            super().do_HEAD()

    @override
    def do_GET(self) -> None:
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

        if not self._handle_file_or_playlist(send_body=True):
            super().do_GET()

    @staticmethod
    def _scan_videos(directory: Path) -> list[tuple[Path, os.stat_result]]:
        videos: list[tuple[Path, os.stat_result]] = []
        with os.scandir(directory) as it:
            for entry in it:
                if os.path.splitext(entry.name)[1].lower() not in VIDEO_EXTENSIONS:
                    continue
                try:
                    st = entry.stat()
                except OSError:
                    continue
                if stat.S_ISREG(st.st_mode):
                    videos.append((Path(entry.path), st))
        videos.sort(key=lambda pair: pair[0].name)
        return videos

    def _handle_file_or_playlist(self, *, send_body: bool) -> bool:
        parsed = urlparse(self.path)
        if playlist_dir := self._resolve_playlist_dir(parsed.path):
            content = self._build_playlist(self._scan_videos(playlist_dir))
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "application/x-mpegURL")
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            if send_body:
                _ = self.wfile.write(content)
            return True

        file_path = Path(self.translate_path(self.path))
        return self._serve_file(file_path, send_body=send_body)

    def _send_fd(self, fd: int, offset: int, length: int) -> None:
        self.wfile.flush()
        out_fd = self.connection.fileno()
        remaining = length
        while remaining > 0:
            sent = os.sendfile(out_fd, fd, offset, min(remaining, _SENDFILE_MAX))
            if sent == 0:
                self.close_connection = True
                break
            offset += sent
            remaining -= sent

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

    def _append_entry_dav(
        self,
        multistatus: ET.Element,
        display_name: str,
        rel: Path,
        st: os.stat_result,
        *,
        is_dir: bool,
    ) -> None:
        rel_str = rel.as_posix()
        href = "/" if rel_str == "." else "/" + quote(rel_str)
        if is_dir and not href.endswith("/"):
            href += "/"
        mime, _ = mimetypes.guess_type(display_name)
        self._append_dav_response(
            multistatus,
            href,
            display_name,
            st.st_mtime,
            is_dir=is_dir,
            content_length=st.st_size,
            content_type=mime or "application/octet-stream",
        )

    def do_PROPFIND(self) -> None:
        if self.headers.get("Transfer-Encoding"):
            self.close_connection = True
        elif (raw_length := self.headers.get("Content-Length")) is not None:
            try:
                content_length = int(raw_length)
            except ValueError:
                self.close_connection = True
                self.send_error(HTTPStatus.BAD_REQUEST, "Invalid Content-Length")
                return
            if content_length < 0:
                self.close_connection = True
                self.send_error(HTTPStatus.BAD_REQUEST, "Invalid Content-Length")
                return
            if content_length > 65536:
                self.close_connection = True
                self.send_error(HTTPStatus.REQUEST_ENTITY_TOO_LARGE)
                return
            if content_length > 0:
                _ = self.rfile.read(content_length)

        req_path = unquote(urlparse(self.path).path)
        multistatus = ET.Element("D:multistatus", {"xmlns:D": "DAV:"})

        if playlist_dir := self._resolve_playlist_dir(req_path):
            videos = self._scan_videos(playlist_dir)
            if not videos:
                self.send_error(HTTPStatus.NOT_FOUND)
                return

            content = self._build_playlist(videos)
            self._append_dav_response(
                multistatus,
                quote(req_path),
                PurePosixPath(req_path).name,
                max(st.st_mtime for _, st in videos),
                content_length=len(content),
                content_type="application/x-mpegURL",
            )
        else:
            fs_path = Path(self.translate_path(self.path))
            try:
                fs_stat = fs_path.stat()
            except OSError:
                self.send_error(HTTPStatus.NOT_FOUND)
                return

            fs_resolved = fs_path.resolve()
            try:
                rel_base = fs_resolved.relative_to(self.root_dir)
            except ValueError:
                self.send_error(HTTPStatus.NOT_FOUND)
                return

            fs_is_dir = stat.S_ISDIR(fs_stat.st_mode)
            self._append_entry_dav(multistatus, fs_path.name, rel_base, fs_stat, is_dir=fs_is_dir)

            depth = self.headers.get("Depth", "1")
            if fs_is_dir and depth != "0":
                with os.scandir(fs_path) as it:
                    entries = sorted(
                        (e for e in it if not e.name.startswith(".")),
                        key=lambda e: e.name.lower(),
                    )

                entry_names: set[str] = set()
                dir_videos: list[tuple[Path, os.stat_result]] = []
                for entry in entries:
                    entry_names.add(entry.name)
                    try:
                        st = entry.stat()
                    except OSError:
                        continue

                    if entry.is_symlink():
                        try:
                            rel = Path(entry.path).resolve().relative_to(self.root_dir)
                        except ValueError:
                            continue
                    else:
                        rel = rel_base / entry.name

                    is_dir = stat.S_ISDIR(st.st_mode)
                    self._append_entry_dav(multistatus, entry.name, rel, st, is_dir=is_dir)

                    if (
                        stat.S_ISREG(st.st_mode)
                        and os.path.splitext(entry.name)[1].lower() in VIDEO_EXTENSIONS
                    ):
                        dir_videos.append((Path(entry.path), st))

                playlist_name = f"{fs_path.name}.m3u8"
                if dir_videos and fs_resolved != self.root_dir and playlist_name not in entry_names:
                    dir_videos.sort(key=lambda pair: pair[0].name)
                    content = self._build_playlist(dir_videos)
                    self._append_dav_response(
                        multistatus,
                        f"/{quote(rel_base.as_posix())}/{quote(playlist_name)}",
                        playlist_name,
                        max(st.st_mtime for _, st in dir_videos),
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

    def _build_playlist(self, videos: list[tuple[Path, os.stat_result]]) -> bytes:
        host = self.headers.get("Host", "")
        playlist = ["#EXTM3U"]
        cleaned = [self._clean_filename(file.stem) for file, _ in videos]
        if cleaned:
            prefix = os.path.commonprefix(cleaned)  # noqa: RUF071
            suffix = os.path.commonprefix([s[::-1] for s in cleaned])[::-1]  # noqa: RUF071
        else:
            prefix = suffix = ""
        for (file, _), name in zip(videos, cleaned, strict=True):
            rel_path = file.relative_to(self.root_dir)
            url_path = "/".join(quote(part) for part in rel_path.parts)
            title = name[len(prefix) : len(name) - len(suffix) if suffix else None].strip(" _-")
            playlist.append(f"#EXTINF:-1,{title}")
            playlist.append(f"http://{host}/{url_path}")
        return "\n".join(playlist).encode("utf-8")

    def _resolve_playlist_dir(self, url_path: str) -> Path | None:
        if not url_path.endswith(".m3u8"):
            return None
        rel = PurePosixPath(unquote(url_path).lstrip("/"))
        direct = (self.root_dir / rel.with_suffix("")).resolve()
        if direct.is_relative_to(self.root_dir) and direct.is_dir():
            return direct

        parent = (self.root_dir / rel.parent).resolve()
        if (
            parent != self.root_dir
            and parent.is_relative_to(self.root_dir)
            and parent.is_dir()
            and rel.stem == parent.name
        ):
            return parent

        return None

    def _serve_file(self, file_path: Path, *, send_body: bool) -> bool:
        """Serve any regular file using one open+fstat, 304, Range, and sendfile.

        Returns False for directories so callers can delegate redirects/listings
        to SimpleHTTPRequestHandler.
        """
        try:
            fd = os.open(file_path, os.O_RDONLY | os.O_NONBLOCK)
        except (FileNotFoundError, NotADirectoryError):
            self.send_error(HTTPStatus.NOT_FOUND)
            return True
        except PermissionError:
            self.send_error(HTTPStatus.FORBIDDEN)
            return True

        try:
            st = os.fstat(fd)
            if stat.S_ISDIR(st.st_mode):
                return False
            if not stat.S_ISREG(st.st_mode):
                self.send_error(HTTPStatus.NOT_FOUND)
                return True

            file_size = st.st_size
            is_video = file_path.suffix.lower() in VIDEO_EXTENSIONS
            if is_video:
                content_type = "application/octet-stream"
            else:
                mime, _ = mimetypes.guess_type(file_path.name)
                content_type = mime or "application/octet-stream"

            range_header = self.headers.get("Range")
            if not range_header and (ims := self.headers.get("If-Modified-Since")):
                with suppress(TypeError, IndexError, OverflowError, ValueError):
                    ims_dt = parsedate_to_datetime(ims)
                    if ims_dt.tzinfo is None:
                        ims_dt = ims_dt.replace(tzinfo=UTC)
                    if int(st.st_mtime) <= int(ims_dt.timestamp()):
                        self.send_response(HTTPStatus.NOT_MODIFIED)
                        self.end_headers()
                        return True

            start, end = 0, file_size - 1
            status = HTTPStatus.OK
            if range_header and range_header.strip().startswith("bytes="):
                spec = range_header.strip().removeprefix("bytes=").split(",", 1)[0].strip()
                if spec == "-" or "-" not in spec:
                    self.send_error(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    return True
                start_str, end_str = spec.split("-", 1)
                try:
                    if not start_str and end_str:
                        start = max(0, file_size - int(end_str))
                        end = file_size - 1
                    else:
                        if start_str:
                            start = int(start_str)
                        if end_str:
                            end = int(end_str)
                except ValueError:
                    self.send_error(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    return True

                end = min(end, file_size - 1)
                if start > end or start < 0:
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{file_size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return True
                status = HTTPStatus.PARTIAL_CONTENT

            if send_body and is_video:
                bridge.record_stream(self.client_address[0], file_path)

            length = max(0, end - start + 1)
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(length))
            self.send_header("Last-Modified", formatdate(st.st_mtime, usegmt=True))
            self.send_header("Accept-Ranges", "bytes")
            if status is HTTPStatus.PARTIAL_CONTENT:
                self.send_header("Content-Range", f"bytes {start}-{end}/{file_size}")
            self.end_headers()

            if send_body and length > 0:
                self._send_fd(fd, start, length)
            return True
        finally:
            os.close(fd)

    @override
    def list_directory(self, path: str | os.PathLike[str]) -> BytesIO | None:
        # copied from https://github.com/python/cpython/blob/fd0400585eb957c7d10812d87a8cb9e1f3c72519/Lib/http/server.py#L817C1-L868C17
        try:
            with os.scandir(path) as it:
                entries = sorted(it, key=lambda e: e.name.lower())
        except OSError:
            self.send_error(HTTPStatus.NOT_FOUND, "No permission to list directory")
            return None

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
        if any(os.path.splitext(e.name)[1].lower() in VIDEO_EXTENSIONS for e in entries):
            playlist_path = displaypath.rstrip("/") + ".m3u8"
            playlist_name = playlist_path.rstrip("/").split("/")[-1]
            r.append(f'<li><a href="{quote(playlist_path)}">{escape(playlist_name)}</a></li>\n')
        for entry in entries:
            name = entry.name
            displayname = linkname = name
            if entry.is_dir(follow_symlinks=True):
                displayname = name + "/"
                linkname = name + "/"
            if entry.is_symlink():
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


class QuietThreadingHTTPServer(ThreadingHTTPServer):
    @override
    def handle_error(
        self, request: socket.socket | tuple[bytes, socket.socket], client_address: object
    ) -> None:
        exc = sys.exc_info()[1]
        if isinstance(exc, (ConnectionError, TimeoutError)):
            _LOGGER.debug("Client %s disconnected: %s", client_address, exc)
            return
        super().handle_error(request, client_address)


if __name__ == "__main__":
    media_root = args.path.resolve()
    _LOGGER.info("Serving %s at http://0.0.0.0:%d", media_root, args.port)
    bridge = AnimeRPCBridge(media_root)
    PlaylistHandler.root_dir = media_root
    try:
        handler = partial(PlaylistHandler, directory=str(media_root))
        QuietThreadingHTTPServer(("0.0.0.0", args.port), handler).serve_forever()  # noqa: S104
    except KeyboardInterrupt:
        _LOGGER.info("\nExiting...")
