"""Exercise the GUI listener handoff without importing models or requiring a GPU."""
import argparse
import array
import ast
import os
from pathlib import Path
import socket
import subprocess
import sys
from types import SimpleNamespace
import unittest


def run_child():
    source = Path(__file__).resolve().parents[2] / 'PythonDistribution/Overlay/nativ_server.py'
    main = next(node for node in ast.parse(source.read_text()).body
                if isinstance(node, ast.FunctionDef) and node.name == 'main')
    cli = SimpleNamespace(argparse=argparse)

    class Server:
        def __init__(self, _):
            self.started = False

        def run(self, sockets):
            self.started = True
            assert len(sockets) == 2
            for listener in sockets:
                with listener.accept()[0] as client:
                    client.sendall(b'owned-by-child')

    cli.uvicorn = SimpleNamespace(Config=lambda *args, **kw: object(), Server=Server)
    namespace = dict(array=array, Any=object, SimpleNamespace=SimpleNamespace, base_cli=cli, os=os, socket=socket,
                     install_metrics_overlay=lambda: None, install_metrics_access_log_filter=lambda: None,
                     base=SimpleNamespace(main=lambda: cli.uvicorn.run('app', workers=1)))
    exec(compile(ast.Module(body=[main], type_ignores=[]), str(source), 'exec'), namespace)
    namespace['main']()


class InheritedServerSocketTests(unittest.TestCase):
    def test_child_serves_on_exact_reserved_listener(self):
        with socket.socket() as first, socket.socket() as second:
            for listener in (first, second):
                listener.bind(('127.0.0.1', 0))
                listener.listen()
            addresses = [first.getsockname(), second.getsockname()]
            sender, receiver = socket.socketpair(type=socket.SOCK_DGRAM)
            with sender, receiver:
                descriptors = array.array('i', [first.fileno(), second.fileno()])
                sender.sendmsg([b'\x02'], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, descriptors)])
                with subprocess.Popen([sys.executable, __file__, '--socket-child'], stdin=receiver,
                                      env={**os.environ, 'NATIV_INHERITED_SERVER_SOCKET': '1'}) as process:
                    try:
                        # Match ReservedServerPort. Darwin can drop a queued connection
                        # if the sender closes the listeners before the child adopts them.
                        for address in addresses:
                            with socket.create_connection(address, timeout=5) as client:
                                self.assertEqual(client.recv(100), b'owned-by-child')
                        self.assertEqual(process.wait(timeout=5), 0)
                    finally:
                        if process.poll() is None:
                            process.kill()


if __name__ == '__main__':
    if sys.argv[1:] == ['--socket-child']:
        run_child()
    else:
        unittest.main()
