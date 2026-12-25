#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = [
#   "pillow>=10.1",
#   "zeroconf>=0.130",
# ]
# ///
"""Pretend to be a set of eSCL (AirScan) scanners, for testing without hardware.

Every scanner shows up in the app's network scanner list and behaves in one
particular way, so each case can be tried by picking its name. Stop with Ctrl-C.

    scripts/mock_escl_scanner.py            # all scanners
    scripts/mock_escl_scanner.py --pages 10 --page-delay 3
"""

import argparse
import io
import re
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont
from zeroconf import ServiceInfo, Zeroconf

# Path on the server -> (name in the app, what should happen)
SCANNERS = {
    "ok": ("Mock 1 OK", "scans all pages"),
    "https": ("Mock 2 HTTPS", "same, over HTTPS with a self-signed certificate"),
    "jpeg": ("Mock 3 JPEG only", "same, but the app has to build the PDF itself"),
    "busy": ("Mock 4 slow", "answers 503 between pages; the scan still completes"),
    "jam": ("Mock 5 paper jam", "feeder error after page 1; flatbed works"),
    "empty": ("Mock 6 empty feeder", "'no pages' error; flatbed works"),
    "inuse": ("Mock 7 in use", "'busy' error"),
    "hang": ("Mock 8 hangs", "page 2 never comes: cancel it, or wait for the timeout"),
}

NAMESPACES = (
    'xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm" '
    'xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03"'
)
COLOR_MODES = {"RGB24": "RGB", "Grayscale8": "L", "BlackAndWhite1": "1"}
RESOLUTIONS = (150, 300, 600)


class Job:
    def __init__(self, source: str, dpi: int, mode: str, mime: str, pages: int):
        self.id = str(uuid.uuid4())
        self.source, self.dpi, self.mode, self.mime = source, dpi, mode, mime
        self.pages = pages
        self.sent = 0
        self.rejected = False  # whether the pending page already got its 503
        self.ended = threading.Event()


class Scanner:
    def __init__(self, key: str):
        self.key = key
        self.name = SCANNERS[key][0]
        self.lock = threading.Lock()
        self.job: Job | None = None
        self.jammed = False

    @property
    def idle(self) -> bool:
        return self.key != "inuse" and (self.job is None or self.job.ended.is_set())


def capabilities(scanner: Scanner) -> str:
    formats = ["image/jpeg"] + ([] if scanner.key == "jpeg" else ["application/pdf"])
    profile = (
        "<scan:SettingProfiles><scan:SettingProfile><scan:ColorModes>"
        + "".join(f"<scan:ColorMode>{m}</scan:ColorMode>" for m in COLOR_MODES)
        + "</scan:ColorModes><scan:DocumentFormats>"
        + "".join(f"<pwg:DocumentFormat>{f}</pwg:DocumentFormat>" for f in formats)
        + "</scan:DocumentFormats><scan:SupportedResolutions><scan:DiscreteResolutions>"
        + "".join(
            f"<scan:DiscreteResolution><scan:XResolution>{r}</scan:XResolution>"
            f"<scan:YResolution>{r}</scan:YResolution></scan:DiscreteResolution>"
            for r in RESOLUTIONS
        )
        + "</scan:DiscreteResolutions></scan:SupportedResolutions>"
        "</scan:SettingProfile></scan:SettingProfiles>"
    )
    return (
        f'<?xml version="1.0" encoding="UTF-8"?><scan:ScannerCapabilities {NAMESPACES}>'
        f"<pwg:Version>2.63</pwg:Version><pwg:MakeAndModel>{scanner.name}</pwg:MakeAndModel>"
        f"<scan:Platen><scan:PlatenInputCaps>{profile}</scan:PlatenInputCaps></scan:Platen>"
        f"<scan:Adf><scan:AdfSimplexInputCaps>{profile}</scan:AdfSimplexInputCaps>"
        f"<scan:AdfDuplexInputCaps>{profile}</scan:AdfDuplexInputCaps></scan:Adf>"
        "</scan:ScannerCapabilities>"
    )


def status(scanner: Scanner) -> str:
    adf = "ScannerAdfJam" if scanner.jammed else "ScannerAdfLoaded"
    return (
        f'<?xml version="1.0" encoding="UTF-8"?><scan:ScannerStatus {NAMESPACES}>'
        "<pwg:Version>2.63</pwg:Version>"
        f"<pwg:State>{'Idle' if scanner.idle else 'Processing'}</pwg:State>"
        f"<scan:AdfState>{adf}</scan:AdfState></scan:ScannerStatus>"
    )


def render(scanner: Scanner, job: Job, number: int) -> bytes:
    """An A4 page that says which page it is and how it was scanned."""
    dpi = job.dpi
    image = Image.new("RGB", (round(8.27 * dpi), round(11.69 * dpi)), "white")
    draw = ImageDraw.Draw(image)
    draw.rectangle((0, 0, image.width, dpi // 2), fill=(30, 110, 200))
    draw.text(
        (dpi, 2 * dpi),
        f"Page {number} of {job.pages}",
        fill="black",
        font=ImageFont.load_default(size=dpi * 0.6),
    )
    draw.text(
        (dpi, 3 * dpi),
        f"{scanner.name}\n{job.source}, {job.mode}, {dpi} dpi",
        fill="black",
        font=ImageFont.load_default(size=dpi * 0.25),
    )
    image = image.convert(COLOR_MODES[job.mode])
    buffer = io.BytesIO()
    if job.mime == "application/pdf":
        image.save(buffer, "PDF", resolution=dpi)
    else:
        image.convert("L" if image.mode == "1" else image.mode).save(
            buffer, "JPEG", dpi=(dpi, dpi)
        )
    return buffer.getvalue()


class Handler(BaseHTTPRequestHandler):
    scanners: dict[str, Scanner] = {}
    pages = 3
    page_delay = 1.5

    def log_message(self, format, *args):
        pass

    def route(self) -> tuple[Scanner | None, str]:
        key, _, rest = self.path.strip("/").partition("/")
        return self.scanners.get(key), rest

    def reply(self, code: int, body: bytes = b"", mime: str = "text/xml", **headers):
        name = self.path.strip("/").split("/")[0]
        print(
            f"{time.strftime('%H:%M:%S')} {name:6} {self.command:6} {code} {self.path}",
            flush=True,
        )
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        scanner, rest = self.route()
        if scanner is None:
            self.reply(404)
        elif rest == "ScannerCapabilities":
            self.reply(200, capabilities(scanner).encode())
        elif rest == "ScannerStatus":
            self.reply(200, status(scanner).encode())
        elif match := re.fullmatch(r"ScanJobs/([^/]+)/NextDocument", rest):
            self.next_document(scanner, match[1])
        else:
            self.reply(404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        scanner, rest = self.route()
        if scanner is None or rest != "ScanJobs":
            return self.reply(404)

        def setting(name: str, default: str) -> str:
            match = re.search(rf"<\w+:{name}>(.*?)</", body)
            return match[1] if match else default

        source = setting("InputSource", "Platen")
        mode = setting("ColorMode", "RGB24")
        dpi = int(setting("XResolution", "300"))
        mime = setting("DocumentFormatExt", setting("DocumentFormat", "image/jpeg"))
        if mode not in COLOR_MODES or dpi not in RESOLUTIONS:
            return self.reply(409)

        if source == "Platen":
            pages = 1
        elif setting("Duplex", "false") == "true":
            source, pages = "Feeder (both sides)", self.pages * 2
        else:
            pages = self.pages

        with scanner.lock:
            if not scanner.idle:
                return self.reply(503)
            scanner.jammed = False
            job = scanner.job = Job(source, dpi, mode, mime, pages)
        self.reply(201, Location=f"/{scanner.key}/ScanJobs/{job.id}")

    def do_DELETE(self):
        scanner, rest = self.route()
        job = scanner.job if scanner else None
        if job is None or rest != f"ScanJobs/{job.id}":
            return self.reply(404)
        job.ended.set()
        self.reply(200)

    def next_document(self, scanner: Scanner, job_id: str):
        job = scanner.job
        if job is None or job.id != job_id or job.ended.is_set():
            return self.reply(404)

        feeder = job.source != "Platen"
        jam = scanner.key == "jam" and feeder and job.sent == 1
        empty = scanner.key == "empty" and feeder
        if jam or empty or job.sent >= job.pages:
            scanner.jammed = jam
            job.ended.set()
            return self.reply(404)

        if scanner.key == "busy" and not job.rejected:
            job.rejected = True
            return self.reply(503)
        job.rejected = False

        hang = scanner.key == "hang" and job.sent == 1
        if job.ended.wait(300 if hang else self.page_delay) or hang:
            return self.reply(404)

        job.sent += 1
        self.reply(200, render(scanner, job, job.sent), job.mime)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port: int, tls: ssl.SSLContext | None = None):
        self.tls = tls
        super().__init__(("0.0.0.0", port), Handler)

    def finish_request(self, request, client_address):
        # Handshake here, on the connection's own thread: the app opens a bare
        # TCP connection during discovery, which must not block the others.
        if self.tls:
            request.settimeout(10)
            request = self.tls.wrap_socket(request, server_side=True)
            request.settimeout(None)
        super().finish_request(request, client_address)

    def handle_error(self, request, client_address):
        pass  # clients hanging up is part of the test


def self_signed_context() -> ssl.SSLContext:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    with tempfile.TemporaryDirectory() as directory:
        key, cert = Path(directory, "key.pem"), Path(directory, "cert.pem")
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30"]
            + ["-subj", "/CN=mock-scanner", "-keyout", str(key), "-out", str(cert)],
            check=True,
            capture_output=True,
        )
        context.load_cert_chain(cert, key)
    return context


def local_address() -> str:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            # Sends nothing; only asks which interface the default route uses.
            probe.connect(("192.0.2.1", 9))
            return probe.getsockname()[0]
        except OSError:
            return "127.0.0.1"


def service(scanner: Scanner, address: str, port: int, secure: bool) -> ServiceInfo:
    kind = "_uscans._tcp.local." if secure else "_uscan._tcp.local."
    return ServiceInfo(
        kind,
        f"{scanner.name}.{kind}",
        port=port,
        addresses=[socket.inet_aton(address)],
        server="mock-escl-scanner.local.",
        properties={
            "txtvers": "1",
            "Vers": "2.63",
            "uuid": str(uuid.uuid5(uuid.NAMESPACE_DNS, f"mock-escl-{scanner.key}")),
            "rs": scanner.key,
            "ty": scanner.name,
            "note": SCANNERS[scanner.key][1],
            "pdl": "image/jpeg,application/pdf",
            "cs": "color,grayscale,binary",
            "is": "platen,adf",
            "duplex": "T",
        },
    )


def main():
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument(
        "--port", type=int, default=8089, help="HTTPS uses the next one"
    )
    parser.add_argument("--pages", type=int, default=3, help="sheets in the feeder")
    parser.add_argument(
        "--page-delay", type=float, default=1.5, help="seconds per page"
    )
    parser.add_argument("--address", default=local_address(), help="IPv4 to advertise")
    args = parser.parse_args()

    Handler.scanners = {key: Scanner(key) for key in SCANNERS}
    Handler.pages, Handler.page_delay = args.pages, args.page_delay

    for server in (Server(args.port), Server(args.port + 1, self_signed_context())):
        threading.Thread(target=server.serve_forever, daemon=True).start()

    zeroconf = Zeroconf()
    try:
        print(f"Advertising on {args.address}, ports {args.port} and {args.port + 1}:")
        for key, scanner in Handler.scanners.items():
            secure = key == "https"
            port = args.port + secure
            zeroconf.register_service(service(scanner, args.address, port, secure))
            print(f"  {scanner.name:20} {SCANNERS[key][1]}")
        print("Ready. Ctrl-C to stop.", flush=True)
        threading.Event().wait()
    except KeyboardInterrupt:
        pass
    finally:
        zeroconf.unregister_all_services()
        zeroconf.close()


if __name__ == "__main__":
    main()
