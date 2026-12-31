"""Linux kernel integration. Run as root with ip, wg, nft, ss, nsenter and unshare."""
import contextlib
import ipaddress
import os
import subprocess
import sys
import tempfile
import time
import uuid
from types import SimpleNamespace

from gateway import Gateway, GUARD_SECONDS, Peer, observe, run


@contextlib.contextmanager
def netns():
    child = subprocess.Popen(["unshare", "--net", "sleep", "120"])
    path = f"/proc/{child.pid}/ns/net"
    try:
        for _ in range(100):
            if os.path.exists(path) and not os.path.samefile(path, "/proc/self/ns/net"):
                break
            time.sleep(.02)
        else:
            raise RuntimeError("test namespace creation failed")
        yield path
    finally:
        child.terminate()
        child.wait()


def in_ns(ns, *args, check=True, stdin=None):
    return run("nsenter", "--net=" + ns, "--", *args, check=check, stdin=stdin)


def test():
    # The WireGuard UDP endpoints are in this throwaway namespace, never on the host.
    run("ip", "link", "set", "lo", "up")
    with netns() as business, netns() as client, tempfile.TemporaryDirectory() as temp:
        gw_key = run("wg", "genkey").stdout
        cl_key = run("wg", "genkey").stdout
        for name, key in (("server", gw_key), ("client", cl_key)):
            with open(temp + "/" + name, "w") as f:
                os.fchmod(f.fileno(), 0o600)
                f.write(key)
        vip = ipaddress.ip_address("10.203.77.1")
        net = ipaddress.ip_network("10.203.77.0/24")
        gw = Gateway(SimpleNamespace(key_file=temp + "/server", port=50443), net, vip, business, (443, 2222, 3389, 5001, 5525, 15900))
        with contextlib.ExitStack() as cleanup:
            cleanup.callback(gw.close)
            for ns in (client, business):
                in_ns(ns, "ip", "link", "set", "lo", "up")
            gw.start()
            run("ip", "link", "add", "pa-client", "type", "wireguard")
            run("ip", "link", "set", "pa-client", "netns", client)
            server_pub = run("wg", "pubkey", stdin=gw_key).stdout.strip()
            client_pub = run("wg", "pubkey", stdin=cl_key).stdout.strip()
            in_ns(client, "wg", "set", "pa-client", "private-key", "/dev/stdin",
                  "peer", server_pub, "endpoint", "127.0.0.1:50443", "allowed-ips", "10.203.77.0/24", stdin=cl_key)
            in_ns(client, "ip", "addr", "add", "10.203.77.2/24", "dev", "pa-client")
            in_ns(client, "ip", "link", "set", "pa-client", "up")
            servers = """
import selectors, socket
sel = selectors.DefaultSelector()
for port in (443, 2222, 3389, 5001, 5525, 15900, 5555):
    listener=socket.socket()
    listener.bind(('0.0.0.0', port))
    listener.listen()
    sel.register(listener,selectors.EVENT_READ)
while True:
    for key,_ in sel.select():
        conn,_=key.fileobj.accept()
        conn.sendall(b'OK')
        # Keep live until the gateway closes the transport.
        conns=globals().setdefault('conns',[])
        conns.append(conn)
"""
            serv = subprocess.Popen(["nsenter", "--net=" + business, "--", sys.executable, "-c", servers])
            cleanup.callback(serv.wait)
            cleanup.callback(serv.terminate)
            for _ in range(30):
                if ":2222" in in_ns(business, "ss", "-lnt").stdout:
                    break
                time.sleep(.05)
            connect = """import socket,sys
s=socket.create_connection(('10.203.77.1',int(sys.argv[1])), 1)
assert s.recv(2)==b'OK'
"""
            def accessible(port):
                return in_ns(client, sys.executable, "-c", connect, str(port), check=False).returncode == 0

            lease = Peer("10.203.77.2", client_pub, str(uuid.uuid4()), time.time() + 120)
            wanted = {lease.address: lease}
            assert not accessible(2222)
            gw.reconcile(wanted)
            # A handshake attempted before the grant is retried by the kernel.
            for _ in range(10):
                gw.reconcile(wanted)
                if accessible(443):
                    break
            else:
                raise AssertionError("granted peer could not reach the HTTPS listener")
            for port in (2222, 3389, 5001, 5525, 15900):
                assert accessible(port)
            status, = observe(gw, gw.peers, True)["peers"]
            assert status["address"] == lease.address and status["last_handshake_at_ms"] > 0
            assert status["rx_bytes"] > 0 and status["tx_bytes"] > 0
            assert not accessible(5555)
            gw.reconcile(wanted)
            conn = subprocess.Popen(["nsenter", "--net=" + client, "--", sys.executable, "-c",
                                     connect + "import time; time.sleep(12)", "2222"])
            cleanup.callback(conn.wait)
            cleanup.callback(conn.terminate)
            for _ in range(30):
                if "ESTAB" in in_ns(business, "ss", "-nt", "src", str(vip)).stdout:
                    break
                time.sleep(.05)
            else:
                raise AssertionError("expected a live TCP socket")
            gw.reconcile({})
            assert observe(gw, gw.peers, True)["peers"] == []
            assert "ESTAB" not in in_ns(business, "ss", "-nt", "src", str(vip)).stdout
            assert not accessible(2222)
            # Login after a revoke starts a fresh tunnel on the desktop.
            in_ns(client, "wg", "set", "pa-client", "peer", server_pub, "remove")
            in_ns(client, "wg", "set", "pa-client", "peer", server_pub, "endpoint", "127.0.0.1:50443",
                  "allowed-ips", "10.203.77.0/24", stdin=cl_key)
            gw.reconcile(wanted)
            for port in (2222, 3389, 5001, 5525, 15900):
                assert accessible(port)
            time.sleep(GUARD_SECONDS + .5)
            assert not accessible(2222)
            print("isolated Linux WireGuard, port isolation, live socket revocation and kernel expiry passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--in-isolated-netns"]:
        test()
    else:
        subprocess.run(["unshare", "--net", sys.executable, __file__, "--in-isolated-netns"], check=True)
