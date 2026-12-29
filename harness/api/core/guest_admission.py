"""One enrolled operation. Mount only behind a trusted local scope provider."""
import asyncio
import json
import re
from dataclasses import dataclass


@dataclass(frozen=True)
class Enrollment:
    caller: str
    session: int
    operation: str
    role: str

    def __post_init__(self):
        if (type(self.session) is not int or not 0 <= self.session < 2**32
                or self.role not in ("automation", "agent")
                or any(not re.fullmatch("[0-9a-f]{64}", v) or not int(v, 16)
                       for v in (self.caller, self.operation))):
            raise ValueError("invalid enrollment")


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate key")
    return result


class Admission:
    """The host binds a single broker to this exact trusted enrollment object.

    A request cannot supply that object via headers or JSON. The injected
    broker must verify both proofs and recheck the desktop on every start.
    """
    def __init__(self, enrollment, broker):
        if type(enrollment) is not Enrollment:
            raise ValueError("missing enrollment")
        self._binding = enrollment
        self._broker = broker
        self._uncertain = False
        self._busy = False

    async def __call__(self, scope, receive, send):
        if scope["type"] == "websocket":
            await send({"type": "websocket.close", "code": 4403})
            return
        if scope["type"] != "http":
            raise RuntimeError("unsupported scope")
        status, result = 403, {"state": "denied"}
        path = scope.get("path")
        if (scope.get("enrollment") is self._binding
                and scope.get("method") == "POST"
                and path in ("/challenge", "/dispatch")
                and scope.get("raw_path") == path.encode()
                and not scope.get("root_path") and not scope.get("query_string")
                and [v for k, v in scope.get("headers", [])
                     if k.lower() == b"content-type"] == [b"application/json"]):
            try:
                payload = await asyncio.wait_for(self._read(receive), 2)
                if self._valid(path, payload):
                    status, result = await self._invoke(path, payload)
            except (ValueError, RecursionError, asyncio.TimeoutError):
                pass
        await send({"type": "http.response.start", "status": status,
                    "headers": [(b"content-type", b"application/json"),
                                (b"cache-control", b"no-store")]})
        await send({"type": "http.response.body", "body": json.dumps(result).encode()})

    @staticmethod
    async def _read(receive):
        buf = bytearray()
        for _ in range(8):
            msg = await receive()
            chunk = msg.get("body", b"")
            if msg["type"] != "http.request" or len(buf) + len(chunk) > 1024:
                raise ValueError("bad frame")
            buf.extend(chunk)
            if not msg.get("more_body"):
                return json.loads(buf.decode("utf8"), object_pairs_hook=unique)
        raise ValueError("too many frames")

    @staticmethod
    def _valid(path, p):
        if type(p) is not dict or p.get("action") != "run-enrolled":
            return False
        if path == "/challenge":
            return len(p) == 1
        return (len(p) == 3 and all(type(p.get(k)) is str and
                re.fullmatch("[0-9a-f]{128}", p[k]) for k in ("owner", "caller")))

    async def _invoke(self, path, p):
        # One event loop per binding. Latch uncertainty before yielding.
        if self._uncertain:
            return 503, {"state": "unknown"}
        if self._busy:
            return 409, {"state": "busy"}
        self._busy = True
        self._uncertain = path == "/dispatch"
        try:
            if path == "/challenge":
                pair = await self._broker.challenge(self._binding)
                if pair is None:
                    return 403, {"state": "denied"}
                owner, caller = pair
                if all(type(m) is bytes and 0 < len(m) <= 4096 for m in pair):
                    return 200, {"owner": owner.hex(), "caller": caller.hex()}
            else:
                state = await self._broker.dispatch(
                    self._binding, bytes.fromhex(p["owner"]), bytes.fromhex(p["caller"]))
                if type(state) is str and state in ("started", "denied"):
                    self._uncertain = False
                    return (202 if state == "started" else 403), {"state": state}
        except Exception:
            pass
        finally:
            self._busy = False
        return 503, {"state": "unknown"}
