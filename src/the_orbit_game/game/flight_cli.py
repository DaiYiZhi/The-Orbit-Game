"""Attach-only terminal and JSONL client. This script also runs from an immutable install."""
from __future__ import annotations

import argparse
import asyncio
import hmac
import json
import os
from pathlib import Path
import secrets
import shlex
import socket
import sys
import tempfile
import uuid


def _encode(packet):
    return (json.dumps(packet, ensure_ascii=False, allow_nan=False, separators=(",", ":")) + "\n").encode()


class Endpoint:
    """Bound the work and buffering per connection. Only the owner opens access."""

    def __init__(self, directory, commands):
        self.directory = Path(directory)
        self.commands = commands
        self.server = None
        self.secret = None
        self.writers = {}
        self.scratch = None
        self.command = ""

    async def start(self):
        self.server = await asyncio.start_server(self._serve, "127.0.0.1", 0, limit=65536)

    def revoke(self):
        self.secret = None
        self.command = ""
        for writer, task in tuple(self.writers.items()):
            writer.close()
            task.cancel()
        if self.scratch:
            self.scratch.cleanup()
            self.scratch = None

    async def close(self):
        if self.server:
            self.server.close()
            await self.server.wait_closed()
        self.revoke()

    def enable(self):
        if self.secret:
            return self.command
        if self.server is None:
            raise ValueError("not_running")
        # DrvFS cannot always enforce 0600. Keep credentials on a Linux filesystem.
        base = self.directory if not self.directory.resolve().is_relative_to("/mnt") else Path("/tmp")
        base.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.scratch = tempfile.TemporaryDirectory(prefix="the-orbit-game-flight-", dir=base)
        descriptor = Path(self.scratch.name) / "session.json"
        secret = secrets.token_urlsafe(32)
        with os.fdopen(os.open(descriptor, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as file:
            file.write(_encode({"port": self.server.sockets[0].getsockname()[1], "auth": secret,
                                "session_id": self.commands.world.session_id}))
        self.secret = secret
        self.command = shlex.join([sys.executable, str(Path(__file__).resolve()), "--session", str(descriptor)])
        return self.command

    async def _serve(self, reader, writer):
        if self.secret is None or len(self.writers) >= 8:
            writer.close()
            return
        self.writers[writer] = asyncio.current_task()
        try:
            secret = self.secret
            auth = json.loads(await asyncio.wait_for(reader.readline(), timeout=3))
            if not isinstance(auth, dict) or not hmac.compare_digest(str(auth.get("auth", "")), secret):
                return
            while secret == self.secret and not writer.is_closing():
                line = await asyncio.wait_for(reader.readline(), timeout=60)
                if not line or secret != self.secret:
                    break
                try:
                    request = json.loads(line)
                except (ValueError, RecursionError):
                    request = {}
                reply = self.commands.external(request)
                writer.write(_encode(reply))
                await asyncio.wait_for(writer.drain(), timeout=2)
                if reply.get("status") == "watching":
                    await self._watch(reader, writer, request, reply, secret)
                    break
                # Fairness for persistent connections. Never wait on I/O in the simulation task.
                await asyncio.sleep(.02)
        except (ValueError, TypeError, RecursionError, OSError, asyncio.TimeoutError):
            pass
        finally:
            self.writers.pop(writer, None)
            writer.close()

    async def _watch(self, reader, writer, request, reply, secret):
        previous = reply["data"]["frame_seq"]
        last_state = self.commands.state_stamp()
        while not reader.at_eof() and not writer.is_closing():
            await asyncio.sleep(1 / reply["hz"])
            if secret != self.secret:
                break
            if last_state == self.commands.state_stamp():
                continue
            last_state = self.commands.state_stamp()
            reply = self.commands.external(request)
            if reply["ok"]:
                seq = reply["data"]["frame_seq"]
                reply["skipped"] = max(0, seq - previous - 1)
                previous = seq
            writer.write(_encode(reply))
            await asyncio.wait_for(writer.drain(), timeout=2)
            if not reply["ok"]:
                break


def exchange(session, request):
    """One connection per transaction. An interrupted subscription can be dropped independently."""
    with socket.create_connection(("127.0.0.1", session["port"]), timeout=5) as conn:
        conn.sendall(_encode({"auth": session["auth"]}) + _encode(request))
        with conn.makefile("rb") as stream:
            while True:
                data = stream.readline()
                if not data:
                    raise ConnectionError("session_disconnected")
                reply = json.loads(data)
                yield reply
                if reply.get("status") != "watching":
                    return
                conn.settimeout(None)


def main():
    parser = argparse.ArgumentParser(description="Attach to a running flight in The Orbit Game")
    parser.add_argument("--session", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--once", metavar="COMMAND")
    mode.add_argument("--jsonl", action="store_true")
    options = parser.parse_args()
    try:
        session = json.loads(options.session.read_bytes())
    except (OSError, ValueError):
        print("Flight access unavailable. Copy the current attach command from Pro.", file=sys.stderr)
        return 1
    while True:
        try:
            if options.jsonl:
                line = sys.stdin.readline()
                if not line:
                    return 0
                request = json.loads(line)
                if not isinstance(request, dict):
                    raise ValueError
                request.setdefault("session_id", session["session_id"])
            else:
                if options.once is None:
                    print("flight> ", end="", file=sys.stderr, flush=True)
                line = options.once if options.once is not None else input()
                if line.strip() in {"quit", "exit"}:
                    return 0
                request = dict(v=1, request_id=uuid.uuid4().hex, session_id=session["session_id"],
                               op="text", args={"line": line})
            for result in exchange(session, request):
                sys.stdout.buffer.write(_encode(result))
                sys.stdout.buffer.flush()
            if options.once is not None:
                return 0 if result["ok"] else 1
        except (TypeError, ValueError, RecursionError):
            print('{"v":1,"ok":false,"status":"rejected","error":{"code":"invalid_request"}}', flush=True)
            if options.once is not None:
                return 1
        except KeyboardInterrupt:
            if options.once is not None:
                return 0
        except EOFError:
            return 0
        except OSError:
            print("Flight connection closed. Query result before submitting a new request.", file=sys.stderr)
            return 1


if __name__ == "__main__":
    sys.exit(main())
