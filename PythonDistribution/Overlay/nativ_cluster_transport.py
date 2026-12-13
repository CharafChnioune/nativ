"""Authenticated per-session TCP relays adapt the MLX IPv4 loopback ring to either tailnet family."""
from __future__ import annotations

import hashlib
import hmac
import ipaddress
import json
import os
import socket
import threading
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from pathlib import Path

from nativ_cluster_plan import ClusterError

TRUSTED = (ipaddress.ip_network("100.64.0.0/10"), ipaddress.ip_network("fd7a:115c:a1e0::/48"))


def trusted_address(address):
    try:
        ip = ipaddress.ip_address(address)
        return ip.is_loopback or any(ip in network for network in TRUSTED)
    except ValueError:
        return False


def require_trusted(address):
    if not trusted_address(address):
        raise ClusterError("cluster_untrusted_network", "Use a Tailscale or loopback address for the MLX cluster.")


def resolve(host):
    for family, _, _, _, sockaddr in socket.getaddrinfo(host, None, type=socket.SOCK_STREAM):
        if family in (socket.AF_INET, socket.AF_INET6) and trusted_address(sockaddr[0]):
            return sockaddr[0]
    raise ClusterError("cluster_untrusted_network", "The cluster endpoint does not resolve to a trusted address.")


def toward(host):
    address = resolve(host)
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as s:
        s.connect((address, 9))
        result = s.getsockname()[0]
        require_trusted(result)
        return result


def validated_url(url):
    p = urllib.parse.urlsplit(url)
    if (p.scheme not in ("http", "https") or not p.hostname or p.username or p.password or
            p.query or p.fragment or p.path.strip("/")):
        raise ClusterError("cluster_invalid_url", "A cluster node must be an HTTP(S) origin.")
    if p.scheme == "http" and p.hostname != "localhost":
        require_trusted(p.hostname)
    resolve(p.hostname)
    return url.rstrip("/")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


def open_peer(url, route, key, *, body=None, timeout=15):
    url = validated_url(url)
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = "Bearer " + key
    data = None if body is None else json.dumps(body).encode()
    try:
        return _opener.open(urllib.request.Request(url + route, data=data, headers=headers), timeout=timeout)
    except urllib.error.HTTPError as error:
        with closing(error):
            try:
                detail = json.loads(error.read(4096)).get("detail", {})
            except (TypeError, ValueError):
                detail = {}
        if isinstance(detail, dict) and isinstance(detail.get("code"), str):
            raise ClusterError(detail["code"], str(detail.get("message", "Node refused the request.")), node=url, status=error.code) from None
        raise ClusterError("cluster_node_refused", f"The node answered HTTP {error.code}.", node=url, status=error.code) from None
    except OSError:
        raise ClusterError("cluster_node_unreachable", "The node cannot be reached.", node=url, status=503) from None


def request(url, route, key, body=None, timeout=15):
    with open_peer(url, route, key, body=body, timeout=timeout) as response:
        return json.load(response)


def listener(address):
    require_trusted(address)
    s = socket.socket(socket.AF_INET6 if ":" in address else socket.AF_INET, socket.SOCK_STREAM)
    try:
        if s.family == socket.AF_INET6:
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((address, 0))
        s.listen(32)
        return s
    except BaseException:
        s.close()
        raise


def _pump(source, sink):
    try:
        while chunk := source.recv(256 << 10):
            sink.sendall(chunk)
    except OSError:
        pass
    finally:
        try:
            sink.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def _splice(a, b):
    with a, b:
        a.settimeout(None); b.settimeout(None)
        a.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        b.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        thread = threading.Thread(target=_pump, args=(a, b), daemon=True)
        thread.start()
        _pump(b, a)
        thread.join()


class RingBridge:
    """The pinned MLX ring parses IPv4 literals only. Bind MLX locally, relay over its paired transport."""
    def __init__(self, inbound, endpoints, rank, secret, hosts_path, allowed_ips=None):
        self.inbound, self.endpoints, self.rank = inbound, endpoints, rank
        self.secret = bytes.fromhex(secret)
        self.allowed_ips = []
        for i, endpoint in enumerate(endpoints):
            ips = {ipaddress.ip_address(endpoint[0])}
            for alias in (allowed_ips or [[] for _ in endpoints])[i]:
                require_trusted(alias)
                ips.add(ipaddress.ip_address(alias))
            if ipaddress.ip_address(endpoint[0]).is_loopback:
                ips.update((ipaddress.ip_address("127.0.0.1"), ipaddress.ip_address("::1")))
            self.allowed_ips.append(ips)
        self.closed = threading.Event()
        self.sockets = [inbound]
        with listener("127.0.0.1") as temporary:
            self.native = temporary.getsockname()
        rows = []
        for i, endpoint in enumerate(endpoints):
            require_trusted(endpoint[0])
            if not isinstance(endpoint[1], int) or not 1 <= endpoint[1] <= 65535:
                raise ClusterError("cluster_invalid_plan", "Invalid ring endpoint.")
            if i == rank:
                port = self.native[1]
            else:
                outgoing = listener("127.0.0.1")
                self.sockets.append(outgoing)
                port = outgoing.getsockname()[1]
                self._accept(outgoing, lambda conn, addr, peer=i: self._outgoing(conn, peer))
            rows.append([f"127.0.0.1:{port}"])
        self._accept(self.inbound, self._incoming)
        Path(hosts_path).write_text(json.dumps(rows))

    def _accept(self, server, handle):
        def run():
            while not self.closed.is_set():
                try:
                    sock, addr = server.accept()
                except OSError:
                    break
                def serve(sock=sock, addr=addr):
                    try:
                        handle(sock, addr)
                    except OSError:
                        pass
                    finally:
                        sock.close()
                threading.Thread(target=serve, daemon=True).start()
        threading.Thread(target=run, daemon=True).start()

    def _mac(self, source, target, nonce):
        return hmac.digest(self.secret, bytes([source, target]) + nonce, hashlib.sha256)

    def _outgoing(self, conn, target):
        other = socket.create_connection(tuple(self.endpoints[target]), 10)
        with other:
            nonce = os.urandom(16)
            other.sendall(bytes([self.rank]) + nonce + self._mac(self.rank, target, nonce))
            if other.recv(1) != b"Y":
                return
            _splice(conn, other)

    def _incoming(self, conn, addr):
        conn.settimeout(4)
        buf = bytearray()
        while len(buf) < 49:
            chunk = conn.recv(49-len(buf))
            if not chunk:
                return
            buf.extend(chunk)
        rank = buf[0]
        if rank >= len(self.endpoints) or ipaddress.ip_address(addr[0]) not in self.allowed_ips[rank]:
            return
        if not hmac.compare_digest(buf[17:], self._mac(rank, self.rank, buf[1:17])):
            return
        # While peers stage their shards the native MLX listener may not have bound yet.
        for _ in range(500):
            if self.closed.is_set():
                return
            try:
                local = socket.create_connection(self.native, 1)
                break
            except OSError:
                self.closed.wait(.05)
        else:
            return
        with local:
            conn.sendall(b"Y")
            _splice(conn, local)

    def close(self):
        self.closed.set()
        for s in self.sockets:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            s.close()
