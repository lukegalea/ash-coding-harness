#!/usr/bin/env python3
"""Canned OpenAI-compatible SSE server for the crash probe.

Kernel sockets: the in-VM Erlang fake is unusable on this nix-OTP build
(pruned inet driver — see crash_probe.exs). Runs on the host; the app
reaches it on 127.0.0.1 via --network=host.
"""
import socket
import threading
import time

PORT = 18923

CHUNKS = [
    b'data: {"id":"c1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{"role":"assistant","content":"Hel"},"finish_reason":null}]}\r\n\r\n',
    b'data: {"id":"c1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{"content":"lo"},"finish_reason":null}]}\r\n\r\n',
    b'data: {"id":"c1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}\r\n\r\n',
    b'data: [DONE]\r\n\r\n',
]


def handle(conn):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            part = conn.recv(4096)
            if not part:
                return
            req += part

        print(f"fake: request {len(req)} bytes: {req[:120]!r}", flush=True)

        body = b"".join(CHUNKS)
        # Send chunks spaced out so the stream has a real duration.
        header = (
            b"HTTP/1.1 200 OK\r\n"
            b"content-type: text/event-stream\r\n"
            b"transfer-encoding: chunked\r\n"
            b"connection: close\r\n\r\n"
        )
        conn.sendall(header)

        for chunk in CHUNKS:
            time.sleep(0.15)
            conn.sendall(
                hex(len(chunk))[2:].encode() + b"\r\n" + chunk + b"\r\n"
            )

        # Zero-length chunk terminates the body; keep the socket open a
        # moment so the client finishes reading, then close.
        time.sleep(0.5)
        conn.sendall(b"0\r\n\r\n")
        time.sleep(0.5)
        conn.close()
    except Exception as exc:  # noqa: BLE001 - fake server, log and move on
        print(f"fake: handler error {exc!r}", flush=True)
        try:
            conn.close()
        except OSError:
            pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", PORT))
    srv.listen(16)
    print(f"fake: SSE server on 127.0.0.1:{PORT}", flush=True)
    while True:
        conn, _addr = srv.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
