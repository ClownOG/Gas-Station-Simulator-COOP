"""Gas Station Simulator Co-op Network Relay & State Broker.
Runs silently in background with ZERO console clutter.
Handles UDP state replication, peer handshake, character selection sync, and multi-subnet broadcast beacons.

Lead Architect & Creator: Nithin Kumar (@Nithinkumaru777)
Repository: https://github.com/Nithinkumaru777/GasStationCoop
"""
import os
import sys
import time
import socket
import select
import ctypes
import subprocess
import threading
import argparse

DEFAULT_PORT = 7777
SIO_UDP_CONNRESET = 0x9800000C
CREATE_NO_WINDOW = 0x08000000


def disable_udp_connreset(sock):
    """Prevent Windows WSAECONNRESET (10054) ICMP errors on UDP recvfrom."""
    try:
        sock.ioctl(SIO_UDP_CONNRESET, False)
    except Exception:
        pass


def is_port_in_use(port=DEFAULT_PORT):
    """Check if relay is already running on this port to prevent duplicate instances."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(("0.0.0.0", port))
        return False
    except Exception:
        return True
    finally:
        try:
            s.close()
        except Exception:
            pass


def _is_vpn_ip(ip, adapter_name=""):
    name = (adapter_name or "").lower()
    if any(k in name for k in ("radmin", "zerotier", "hamachi", "tailscale", "wireguard", "vpn")):
        return True
    parts = ip.split(".")
    if len(parts) == 4:
        try:
            a, b = int(parts[0]), int(parts[1])
            if a in (25, 26):
                return True
            if a == 100 and 64 <= b <= 127:
                return True
        except ValueError:
            pass
    return False


def get_all_local_ips():
    """Return local IPv4 addresses sorted with VPN adapters (Radmin/ZeroTier/Hamachi/Tailscale) first."""
    candidates = []  # list of (priority, ip)
    seen = set()

    def add_ip(ip, adapter_name="", is_default_route=False):
        if not ip or ip in seen or ip.startswith("127.") or ip.startswith("169.254."):
            return
        seen.add(ip)
        if _is_vpn_ip(ip, adapter_name):
            prio = 0
        elif is_default_route:
            prio = 1
        else:
            prio = 2
        candidates.append((prio, ip))

    try:
        out = subprocess.check_output(
            "ipconfig", text=True, stderr=subprocess.DEVNULL, creationflags=CREATE_NO_WINDOW
        )
        current_adapter = ""
        for line in out.splitlines():
            stripped = line.strip()
            if not line.startswith(" ") and stripped.endswith(":"):
                current_adapter = stripped[:-1]
            elif "IPv4" in line and ":" in line:
                val = line.split(":")[-1].strip()
                if "(" in val:
                    val = val.split("(")[0].strip()
                add_ip(val, current_adapter)
    except Exception:
        pass

    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            primary = s.getsockname()[0]
            add_ip(primary, "", is_default_route=True)
        finally:
            s.close()
    except Exception:
        pass

    candidates.sort(key=lambda item: item[0])
    return [ip for _, ip in candidates]


def get_local_ip():
    ips = get_all_local_ips()
    return ips[0] if ips else "127.0.0.1"


def get_broadcast_targets(port=DEFAULT_PORT):
    """Calculates all broadcast targets across default, 255.255.255.255, loopback, VPN, and local subnets."""
    targets = {("<broadcast>", port), ("255.255.255.255", port), ("127.0.0.1", port)}
    try:
        for ip in get_all_local_ips():
            parts = ip.split(".")
            if len(parts) == 4 and not ip.startswith("127."):
                targets.add((f"{parts[0]}.{parts[1]}.{parts[2]}.255", port))
                if ip.startswith("26."):
                    targets.add(("26.255.255.255", port))
                elif ip.startswith("25."):
                    targets.add(("25.255.255.255", port))
    except Exception:
        pass
    return list(targets)


def get_profile(netdir, default_name="Player", default_char="biker"):
    name = default_name
    char = default_char
    try:
        np = os.path.join(netdir, "player_name.txt")
        if os.path.exists(np):
            with open(np, "r", encoding="utf-8") as f:
                c = f.read().strip()
                if c:
                    name = c
        cp = os.path.join(netdir, "character.txt")
        if os.path.exists(cp):
            with open(cp, "r", encoding="utf-8") as f:
                c = f.read().strip().lower()
                if c:
                    char = c
    except Exception:
        pass
    return name, char


def atomic_write(filepath, content_bytes):
    tmp_path = filepath + ".tmp"
    try:
        with open(tmp_path, "wb") as f:
            f.write(content_bytes)
        if os.path.exists(filepath):
            os.replace(tmp_path, filepath)
        else:
            os.rename(tmp_path, filepath)
    except Exception:
        pass


_last_peer_state = {"key": None, "time": 0.0, "char": None, "name": None}


def write_peer_state(netdir, connected, role, ip, name, char_id, force=False):
    now = time.time()
    key = (connected, role, ip, name, char_id)
    if not force and _last_peer_state["key"] == key and (now - _last_peer_state["time"] < 0.5):
        return

    os.makedirs(netdir, exist_ok=True)
    state_file = os.path.join(netdir, "peer.state")
    content = (
        f"CONNECTED={'1' if connected else '0'}\n"
        f"ROLE={role}\n"
        f"IP={ip}\n"
        f"NAME={name}\n"
        f"CHAR={char_id}\n"
        f"TIMESTAMP={now:.2f}\n"
    )
    atomic_write(state_file, content.encode("utf-8"))
    _last_peer_state["key"] = key
    _last_peer_state["time"] = now

    if connected and char_id and _last_peer_state["char"] != char_id:
        atomic_write(os.path.join(netdir, "remote_character.txt"), char_id.encode("utf-8"))
        _last_peer_state["char"] = char_id
    if connected and name and _last_peer_state["name"] != name:
        atomic_write(os.path.join(netdir, "remote_name.txt"), name.encode("utf-8"))
        _last_peer_state["name"] = name


class NetworkRelayHost:
    def __init__(self, netdir, port=DEFAULT_PORT, server_name=None):
        self.netdir = netdir
        self.port = port
        self.server_name = server_name or (os.getenv("USERNAME") or "Host")
        os.makedirs(self.netdir, exist_ok=True)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        disable_udp_connreset(self.sock)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
            self.sock.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x10)
        except Exception:
            pass
        self.sock.bind(("0.0.0.0", self.port))
        self.sock.setblocking(False)
        self.client_addr = None
        self.peer_name = "Partner"
        self.peer_char = "delivery"
        self.last_peer_packet = 0
        self.running = True

    def close(self):
        self.running = False
        try:
            self.sock.close()
        except Exception:
            pass

    def start(self):
        local_name, local_char = get_profile(self.netdir, default_name="Host", default_char="biker")
        write_peer_state(self.netdir, False, "guest", "", "", "", force=True)

        t_beacon = threading.Thread(target=self._beacon_loop, daemon=True)
        t_beacon.start()

        t_recv = threading.Thread(target=self._recv_loop, daemon=True)
        t_recv.start()

        local_state_file = os.path.join(self.netdir, "local_player.state")
        events_out_file = os.path.join(self.netdir, "events.out")
        last_mtime = 0
        last_heartbeat = 0
        last_profile_sync = 0
        was_connected = False

        try:
            while self.running:
                now = time.time()
                is_connected = self.client_addr is not None and (now - self.last_peer_packet < 5.0)
                if was_connected and not is_connected:
                    write_peer_state(self.netdir, False, "guest", "", "", "", force=True)
                was_connected = is_connected

                if now - last_profile_sync > 1.0:
                    local_name, local_char = get_profile(self.netdir, default_name="Host", default_char="biker")
                    if is_connected and self.client_addr:
                        sync_pkt = f"CHAR:{local_char}:{local_name}".encode("utf-8")
                        try:
                            self.sock.sendto(sync_pkt, self.client_addr)
                        except Exception:
                            pass
                    last_profile_sync = now

                if is_connected:
                    if os.path.exists(local_state_file):
                        try:
                            mtime = os.path.getmtime(local_state_file)
                            if mtime != last_mtime or (now - last_heartbeat > 0.25):
                                with open(local_state_file, "rb") as f:
                                    st_bytes = f.read().strip()
                                if st_bytes:
                                    self.sock.sendto(b"POS:" + st_bytes, self.client_addr)
                                last_mtime = mtime
                                last_heartbeat = now
                        except Exception:
                            pass

                    if os.path.exists(events_out_file):
                        try:
                            with open(events_out_file, "r") as f:
                                lines = f.read()
                            os.remove(events_out_file)
                            for line in lines.splitlines():
                                line = line.strip()
                                if line:
                                    self.sock.sendto(b"EVT:" + line.encode("utf-8"), self.client_addr)
                        except Exception:
                            pass

                time.sleep(0.025 if is_connected else 0.1)
        except Exception:
            pass
        finally:
            self.close()

    def _beacon_loop(self):
        beacon_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        disable_udp_connreset(beacon_sock)
        beacon_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        beacon_msg = f"GSS_BEACON:{self.port}:{self.server_name}".encode("utf-8")
        targets = get_broadcast_targets(self.port)
        last_refresh = time.time()

        try:
            while self.running:
                if time.time() - last_refresh > 15.0:
                    targets = get_broadcast_targets(self.port)
                    last_refresh = time.time()
                for bcast_ip, bcast_port in targets:
                    try:
                        beacon_sock.sendto(beacon_msg, (bcast_ip, bcast_port))
                    except Exception:
                        pass
                time.sleep(1.5)
        finally:
            try:
                beacon_sock.close()
            except Exception:
                pass

    def _recv_loop(self):
        remote_state_file = os.path.join(self.netdir, "remote_player.state")
        events_in_file = os.path.join(self.netdir, "events.in")
        last_pos_bytes = None

        while self.running:
            try:
                ready, _, _ = select.select([self.sock], [], [], 0.05)
                if not ready:
                    continue
                data, addr = self.sock.recvfrom(4096)
                if not data:
                    continue

                if data == b"GSS_DISCOVER":
                    offer = f"GSS_OFFER:{self.port}:{self.server_name}".encode("utf-8")
                    self.sock.sendto(offer, addr)
                    continue

                self.client_addr = addr
                self.last_peer_packet = time.time()

                if data.startswith(b"HELLO:"):
                    parts = data.decode("utf-8", errors="replace").split(":", 2)
                    if len(parts) >= 2 and parts[1]:
                        self.peer_name = parts[1]
                    if len(parts) >= 3 and parts[2]:
                        self.peer_char = parts[2]
                    write_peer_state(self.netdir, True, "guest", addr[0], self.peer_name, self.peer_char, force=True)

                    loc_name, loc_char = get_profile(self.netdir, default_name="Host", default_char="biker")
                    resp = f"WELCOME:{loc_name}:{loc_char}".encode("utf-8")
                    self.sock.sendto(resp, addr)

                elif data.startswith(b"CHAR:"):
                    parts = data.decode("utf-8", errors="replace").split(":", 2)
                    if len(parts) >= 2 and parts[1]:
                        self.peer_char = parts[1]
                    if len(parts) >= 3 and parts[2]:
                        self.peer_name = parts[2]
                    write_peer_state(self.netdir, True, "guest", addr[0], self.peer_name, self.peer_char)

                elif data.startswith(b"PING"):
                    self.sock.sendto(b"PONG", addr)
                    write_peer_state(self.netdir, True, "guest", addr[0], self.peer_name, self.peer_char)

                elif data.startswith(b"POS:"):
                    pos_bytes = data[4:]
                    if pos_bytes != last_pos_bytes:
                        atomic_write(remote_state_file, pos_bytes)
                        last_pos_bytes = pos_bytes
                    write_peer_state(self.netdir, True, "guest", addr[0], self.peer_name, self.peer_char)

                elif data.startswith(b"EVT:"):
                    evt_str = data[4:].decode("utf-8", errors="replace") + "\n"
                    with open(events_in_file, "a") as f:
                        f.write(evt_str)
                    write_peer_state(self.netdir, True, "guest", addr[0], self.peer_name, self.peer_char)

            except BlockingIOError:
                time.sleep(0.01)
            except OSError:
                if not self.running:
                    break
                time.sleep(0.02)
            except Exception:
                time.sleep(0.02)


class NetworkRelayClient:
    def __init__(self, host_ip, netdir, port=DEFAULT_PORT, server_name=None):
        self.host_addr = (host_ip, port)
        self.netdir = netdir
        self.server_name = server_name or "Host's Gas Station"
        os.makedirs(self.netdir, exist_ok=True)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        disable_udp_connreset(self.sock)
        try:
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
            self.sock.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x10)
        except Exception:
            pass
        self.sock.setblocking(False)
        self.running = True
        self.connected = False
        self.peer_name = "Host"
        self.peer_char = "biker"
        self.last_peer_packet = 0

    def close(self):
        self.running = False
        try:
            self.sock.close()
        except Exception:
            pass

    def start(self):
        local_name, local_char = get_profile(self.netdir, default_name="Partner", default_char="delivery")
        write_peer_state(self.netdir, False, "host", self.host_addr[0], self.peer_name, self.peer_char, force=True)

        t = threading.Thread(target=self._recv_loop, daemon=True)
        t.start()

        local_state_file = os.path.join(self.netdir, "local_player.state")
        events_out_file = os.path.join(self.netdir, "events.out")
        last_mtime = 0
        last_ping = 0
        last_heartbeat = 0
        last_hello = 0

        try:
            while self.running:
                now = time.time()

                if not self.connected or (now - last_hello > 2.0):
                    local_name, local_char = get_profile(self.netdir, default_name="Partner", default_char="delivery")
                    hello_pkt = f"HELLO:{local_name}:{local_char}".encode("utf-8")
                    try:
                        self.sock.sendto(hello_pkt, self.host_addr)
                    except Exception:
                        pass
                    last_hello = now

                if now - last_ping > 1.5:
                    try:
                        self.sock.sendto(b"PING", self.host_addr)
                    except Exception:
                        pass
                    last_ping = now

                if self.connected and (now - self.last_peer_packet > 5.0):
                    self.connected = False
                    write_peer_state(self.netdir, False, "host", self.host_addr[0], self.peer_name, self.peer_char, force=True)

                if self.connected and os.path.exists(local_state_file):
                    try:
                        mtime = os.path.getmtime(local_state_file)
                        if mtime != last_mtime or (now - last_heartbeat > 0.25):
                            with open(local_state_file, "rb") as f:
                                st_bytes = f.read().strip()
                            if st_bytes:
                                self.sock.sendto(b"POS:" + st_bytes, self.host_addr)
                            last_mtime = mtime
                            last_heartbeat = now
                    except Exception:
                        pass

                if self.connected and os.path.exists(events_out_file):
                    try:
                        with open(events_out_file, "r") as f:
                            lines = f.read()
                        os.remove(events_out_file)
                        for line in lines.splitlines():
                            line = line.strip()
                            if line:
                                self.sock.sendto(b"EVT:" + line.encode("utf-8"), self.host_addr)
                    except Exception:
                        pass

                time.sleep(0.025 if self.connected else 0.1)
        except Exception:
            pass
        finally:
            self.close()

    def _recv_loop(self):
        remote_state_file = os.path.join(self.netdir, "remote_player.state")
        events_in_file = os.path.join(self.netdir, "events.in")
        last_pos_bytes = None

        while self.running:
            try:
                ready, _, _ = select.select([self.sock], [], [], 0.05)
                if not ready:
                    continue
                data, addr = self.sock.recvfrom(4096)
                if not data:
                    continue

                self.connected = True
                self.last_peer_packet = time.time()

                if data.startswith(b"WELCOME:"):
                    parts = data.decode("utf-8", errors="replace").split(":", 2)
                    if len(parts) >= 2 and parts[1]:
                        self.peer_name = parts[1]
                    if len(parts) >= 3 and parts[2]:
                        self.peer_char = parts[2]
                    write_peer_state(self.netdir, True, "host", addr[0], self.peer_name, self.peer_char, force=True)

                elif data.startswith(b"CHAR:"):
                    parts = data.decode("utf-8", errors="replace").split(":", 2)
                    if len(parts) >= 2 and parts[1]:
                        self.peer_char = parts[1]
                    if len(parts) >= 3 and parts[2]:
                        self.peer_name = parts[2]
                    write_peer_state(self.netdir, True, "host", addr[0], self.peer_name, self.peer_char)

                elif data == b"PONG":
                    write_peer_state(self.netdir, True, "host", addr[0], self.peer_name, self.peer_char)

                elif data.startswith(b"POS:"):
                    pos_bytes = data[4:]
                    if pos_bytes != last_pos_bytes:
                        atomic_write(remote_state_file, pos_bytes)
                        last_pos_bytes = pos_bytes
                    write_peer_state(self.netdir, True, "host", addr[0], self.peer_name, self.peer_char)

                elif data.startswith(b"EVT:"):
                    evt_str = data[4:].decode("utf-8", errors="replace") + "\n"
                    with open(events_in_file, "a") as f:
                        f.write(evt_str)
                    write_peer_state(self.netdir, True, "host", addr[0], self.peer_name, self.peer_char)

            except BlockingIOError:
                time.sleep(0.01)
            except OSError:
                if not self.running:
                    break
                time.sleep(0.02)
            except Exception:
                time.sleep(0.02)


def terminate_previous_relay(old_pid):
    """Terminate an older python/pythonw relay process using stdlib Win32 API (no psutil needed)."""
    if not old_pid or old_pid == os.getpid():
        return
    try:
        kernel32 = ctypes.windll.kernel32
        PROCESS_TERMINATE = 0x0001
        PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
        SYNCHRONIZE = 0x00100000
        h = kernel32.OpenProcess(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, False, int(old_pid))
        if not h:
            return
        try:
            buf = ctypes.create_unicode_buffer(512)
            size = ctypes.c_ulong(512)
            if kernel32.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)):
                exe = buf.value.lower()
                if "python" in exe:
                    kernel32.TerminateProcess(h, 0)
                    kernel32.WaitForSingleObject(h, 1500)
        finally:
            kernel32.CloseHandle(h)
    except Exception:
        pass


def main():
    parser = argparse.ArgumentParser(description="Gas Station Simulator Co-op Network Relay")
    parser.add_argument("--mode", choices=["host", "client", "auto"], default="auto")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--connect", type=str, default="127.0.0.1")
    parser.add_argument("--netdir", type=str, default="net")
    args = parser.parse_args()

    pid_file = os.path.join(args.netdir, "relay.pid")
    os.makedirs(args.netdir, exist_ok=True)
    try:
        if os.path.exists(pid_file):
            with open(pid_file, "r") as f:
                old_pid = int(f.read().strip())
            terminate_previous_relay(old_pid)
    except Exception:
        pass

    try:
        with open(pid_file, "w") as f:
            f.write(str(os.getpid()))
    except Exception:
        pass

    # Clear stale event/state files from previous sessions
    for stale_name in ("events.in", "events.out", "remote_player.state"):
        stale_path = os.path.join(args.netdir, stale_name)
        try:
            if os.path.exists(stale_path):
                os.remove(stale_path)
        except Exception:
            pass

    mode = args.mode
    target_ip = args.connect
    if mode == "auto":
        role = "host"
        for p in [os.path.join(args.netdir, "role.txt"), "role.txt"]:
            if os.path.exists(p):
                try:
                    with open(p, "r") as f:
                        c = f.read().strip().lower()
                        if c in ("host", "guest"):
                            role = c
                            break
                except Exception:
                    pass
        if role == "guest":
            mode = "client"
            target_ip = "127.0.0.1"
            for p in [os.path.join(args.netdir, "host_ip.txt"), "host_ip.txt"]:
                if os.path.exists(p):
                    try:
                        with open(p, "r") as f:
                            saved = f.read().strip()
                        if saved:
                            target_ip = saved
                            break
                    except Exception:
                        pass
        else:
            mode = "host"

    if mode == "host":
        # Wait briefly if previous relay just terminated and is releasing UDP port
        for _ in range(10):
            if not is_port_in_use(args.port):
                break
            time.sleep(0.1)
        if is_port_in_use(args.port):
            return
        relay = NetworkRelayHost(netdir=args.netdir, port=args.port)
        relay.start()
    else:
        relay = NetworkRelayClient(host_ip=target_ip, netdir=args.netdir, port=args.port)
        relay.start()

if __name__ == "__main__":
    main()
