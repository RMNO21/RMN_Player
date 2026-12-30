#!/usr/bin/env python3
"""
Minimal pure-stdlib TLS MQTT 3.1.1 bridge for RMN-Player Watch Together.
Uses zero external dependencies. Maintains a single persistent TLS socket with
RETAIN=1 state publishes, MQTT LWT, strict PINGRESP timeout, zero-loss outbox
flushing, and anti-split-brain broker failover.

Args: <brokers_csv> <port> <topic> <outbox_jsonl> <inbox_jsonl> <client_id> [lwt_payload]
"""
import json
import os
import select
import socket
import ssl
import struct
import sys
import time


CHAT_LIKE_TYPES = ("chat", "chat_ack", "presence", "sync_probe", "sync_pong")


def enc_rem_len(n):
    out = bytearray()
    while True:
        b = n % 128
        n //= 128
        if n > 0:
            b |= 0x80
        out.append(b)
        if n == 0:
            break
    return bytes(out)


def dec_rem_len(buf, idx):
    mult = 1
    val = 0
    while True:
        if idx >= len(buf):
            return None, idx
        b = buf[idx]
        idx += 1
        val += (b & 0x7F) * mult
        if (b & 0x80) == 0:
            return val, idx
        mult *= 128
        if mult > 128 * 128 * 128:
            return None, idx


def enc_str(s):
    raw = s.encode("utf-8")
    return struct.pack("!H", len(raw)) + raw


def pkt_connect(client_id, keepalive=25, lwt_topic=None, lwt_payload=None):
    if lwt_topic and lwt_payload:
        flags = 0x06  # CleanSession (0x02) | WillFlag (0x04), WillQoS=0, WillRetain=0
        vh = enc_str("MQTT") + bytes([4, flags]) + struct.pack("!H", keepalive)
        pl = enc_str(client_id) + enc_str(lwt_topic) + enc_str(lwt_payload)
    else:
        vh = enc_str("MQTT") + bytes([4, 0x02]) + struct.pack("!H", keepalive)
        pl = enc_str(client_id)
    return b"\x10" + enc_rem_len(len(vh) + len(pl)) + vh + pl


def pkt_subscribe_many(topics, pid=1):
    vh = struct.pack("!H", pid)
    pl = b"".join(enc_str(t) + b"\x00" for t in topics)
    return b"\x82" + enc_rem_len(len(vh) + len(pl)) + vh + pl


def pkt_publish(topic, payload_str, retain=True):
    hdr = 0x31 if retain else 0x30
    vh = enc_str(topic)
    pl = payload_str.encode("utf-8")
    return bytes([hdr]) + enc_rem_len(len(vh) + len(pl)) + vh + pl


def append_inbox(inbox_path, obj_or_raw):
    if isinstance(obj_or_raw, dict):
        line = json.dumps(obj_or_raw, ensure_ascii=False) + "\n"
    else:
        line = str(obj_or_raw).rstrip("\r\n") + "\n"
    with open(inbox_path, "a", encoding="utf-8") as f:
        f.write(line)
        f.flush()


def recv_exact(sock, n, timeout=6.0):
    sock.settimeout(timeout)
    data = bytearray()
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise ConnectionError("EOF")
        data.extend(chunk)
    return bytes(data)


def main():
    if len(sys.argv) < 7:
        sys.exit(2)
    brokers = [b.strip() for b in sys.argv[1].split(",") if b.strip()]
    if not brokers:
        sys.exit(2)
    port = int(sys.argv[2])
    topic = sys.argv[3]
    chat_topic = topic + "/chat"
    outbox_path = sys.argv[4]
    inbox_path = sys.argv[5]
    client_id = sys.argv[6]
    lwt_payload = sys.argv[7] if len(sys.argv) >= 8 else ""

    open(outbox_path, "a").close()
    open(inbox_path, "a").close()
    out_offset = 0
    b_idx = 0
    primary_tries = 0
    rtt_ewma = None

    ctx = ssl.create_default_context()

    while True:
        cur_idx = b_idx % len(brokers)
        host = brokers[cur_idx]
        sock = None
        reprobe_primary = False
        try:
            raw_sock = socket.create_connection((host, port), timeout=7.0)
            sock = ctx.wrap_socket(raw_sock, server_hostname=host)
            use_lwt = bool(lwt_payload)
            sock.sendall(pkt_connect(client_id, keepalive=25, lwt_topic=chat_topic if use_lwt else None, lwt_payload=lwt_payload if use_lwt else None))
            ack = recv_exact(sock, 4, timeout=7.0)
            if len(ack) < 4 or ack[0] != 0x20 or ack[3] != 0x00:
                if use_lwt:
                    # Fallback cleanly without LWT if broker rejects Will Flag on anonymous connections
                    try:
                        sock.close()
                    except Exception:
                        pass
                    raw_sock = socket.create_connection((host, port), timeout=7.0)
                    sock = ctx.wrap_socket(raw_sock, server_hostname=host)
                    sock.sendall(pkt_connect(client_id, keepalive=25))
                    ack = recv_exact(sock, 4, timeout=7.0)
                    if len(ack) < 4 or ack[0] != 0x20 or ack[3] != 0x00:
                        raise ConnectionError(f"Bad CONNACK: {ack.hex()}")
                    use_lwt = False
                else:
                    raise ConnectionError(f"Bad CONNACK: {ack.hex()}")
            sock.sendall(pkt_subscribe_many([topic, chat_topic], pid=1))
            sock.setblocking(False)
            primary_tries = 0
            append_inbox(inbox_path, {
                "event": "open",
                "broker": host,
                "is_backup": (cur_idx != 0),
                "lwt": use_lwt,
                "time": time.time(),
            })

            rx_buf = bytearray()
            ping_sent_at = time.monotonic()
            sock.sendall(b"\xC0\x00")  # immediate initial RTT ping
            last_ping = ping_sent_at

            while True:
                # 1. Flush queued outbound JSON lines one-by-one (zero-loss: advance out_offset only after sendall succeeds)
                try:
                    with open(outbox_path, "rb") as f:
                        f.seek(out_offset)
                        raw_chunk = f.read()
                    if raw_chunk:
                        nl = raw_chunk.rfind(b"\n")
                        if nl >= 0:
                            complete = raw_chunk[:nl + 1]
                            lines = complete.splitlines(True)
                            for raw_line in lines:
                                byte_len = len(raw_line)
                                line = raw_line.decode("utf-8", errors="replace").strip()
                                if not line:
                                    out_offset += byte_len
                                    continue
                                is_chat = False
                                is_clear = False
                                is_reprobe = False
                                try:
                                    obj = json.loads(line)
                                    if isinstance(obj, dict):
                                        if obj.get("__rmn_reprobe_primary") is True:
                                            is_reprobe = True
                                        elif obj.get("__rmn_clear") is True:
                                            is_clear = True
                                        elif obj.get("ch") == "chat" or obj.get("t") in CHAT_LIKE_TYPES:
                                            is_chat = True
                                except Exception:
                                    pass
                                if is_reprobe:
                                    out_offset += byte_len
                                    reprobe_primary = True
                                    b_idx = 0
                                    primary_tries = 0
                                    break
                                if is_clear:
                                    sock.sendall(pkt_publish(topic, "", retain=True))
                                elif is_chat:
                                    sock.sendall(pkt_publish(chat_topic, line, retain=False))
                                else:
                                    sock.sendall(pkt_publish(topic, line, retain=True))
                                out_offset += byte_len
                            if reprobe_primary:
                                break
                except FileNotFoundError:
                    break

                # 2. Strict keepalive + PINGRESP timeout (fixes silent half-open TCP disconnects)
                now = time.monotonic()
                if ping_sent_at is not None and (now - ping_sent_at >= 8.0):
                    raise TimeoutError("PINGRESP timeout (8s) — connection lost")
                if ping_sent_at is None and (now - last_ping >= 10.0):
                    sock.sendall(b"\xC0\x00")
                    ping_sent_at = now
                    last_ping = now

                # 3. Wait briefly for incoming MQTT packets
                rlist, _, _ = select.select([sock], [], [], 0.05)
                if rlist:
                    try:
                        data = sock.recv(8192)
                    except ssl.SSLWantReadError:
                        continue
                    if not data:
                        raise ConnectionError("Broker closed socket")
                    rx_buf.extend(data)

                    while len(rx_buf) >= 2:
                        pkt_type = rx_buf[0] & 0xF0
                        rem_len, hdr_end = dec_rem_len(rx_buf, 1)
                        if rem_len is None or len(rx_buf) < hdr_end + rem_len:
                            break
                        body = bytes(rx_buf[hdr_end:hdr_end + rem_len])
                        del rx_buf[:hdr_end + rem_len]

                        if pkt_type == 0xD0:  # PINGRESP -> compute exact RTT
                            if ping_sent_at is not None:
                                sample = max(0.005, min(5.0, time.monotonic() - ping_sent_at))
                                ping_sent_at = None
                                rtt_ewma = sample if rtt_ewma is None else (rtt_ewma * 0.65 + sample * 0.35)
                                append_inbox(inbox_path, {
                                    "event": "rtt",
                                    "rtt": round(rtt_ewma, 4),
                                    "time": time.time(),
                                })
                        elif pkt_type == 0x30:  # PUBLISH
                            if len(body) >= 2:
                                tlen = struct.unpack("!H", body[:2])[0]
                                idx = 2 + tlen
                                if idx <= len(body):
                                    msg_text = body[idx:].decode("utf-8", errors="replace").strip()
                                    if msg_text:
                                        append_inbox(inbox_path, {
                                            "event": "message",
                                            "time": time.time(),
                                            "message": msg_text,
                                        })
            if reprobe_primary:
                append_inbox(inbox_path, {
                    "event": "disconnected",
                    "broker": host,
                    "error": "Reprobing primary broker",
                    "time": time.time(),
                })
                continue
        except Exception as e:
            err_s = str(e)
            append_inbox(inbox_path, {
                "event": "disconnected",
                "broker": host,
                "error": err_s,
                "time": time.time(),
            })
            append_inbox(inbox_path, {
                "event": "error",
                "broker": host,
                "error": err_s,
                "time": time.time(),
            })
            if cur_idx == 0 and primary_tries < 1:
                primary_tries += 1
                time.sleep(1.0)
            else:
                primary_tries = 0
                b_idx += 1
                time.sleep(1.5)
        finally:
            if sock:
                try:
                    sock.close()
                except Exception:
                    pass


if __name__ == "__main__":
    main()
