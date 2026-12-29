"""Disposable driver. Run from the Go qualification test only."""
import asyncio
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "core"))
from guest_admission import Admission, Enrollment


def fixture(mode, **fields):
    print(json.dumps(dict(mode=mode, **fields)), flush=True)
    return json.loads(input())


class Channel:
    def __init__(self, binding):
        self.binding = binding

    async def challenge(self, binding):
        assert binding is self.binding
        return tuple(bytes.fromhex(m) for m in fixture("challenge"))

    async def dispatch(self, binding, owner, caller):
        assert binding is self.binding
        return fixture("dispatch", owner=owner.hex(), caller=caller.hex())


async def main():
    binding = Enrollment(**json.loads(input()))
    broker = Channel(binding)
    app = Admission(binding, broker)
    action = {"action": "run-enrolled"}

    async def request(status, data=action, path="/challenge", **options):
        scope = dict(type="http", path=path, raw_path=path.encode(), method="POST",
                     enrollment=binding, headers=[(b"content-type", b"application/json")])
        scope.update(options)
        raw = data if type(data) is bytes else json.dumps(data).encode()
        frames = [raw[:4], raw[4:]]
        sent = []

        async def receive():
            return dict(type="http.request", body=frames.pop(0), more_body=bool(frames))

        async def send(frame):
            sent.append(frame)

        await app(scope, receive, send)
        if scope["type"] == "websocket":
            assert sent == [{"type": "websocket.close", "code": 4403}]
            return
        assert len(sent) == 2 and sent[0]["status"] == status
        result = json.loads(sent[1]["body"])
        if status != 200:
            assert result == {"state": {403: "denied", 202: "started", 503: "unknown"}[status]}
        return result

    await request(403, type="websocket")
    for option in (dict(method="GET"), dict(path="/run"), dict(path="/challenge/"),
                   dict(query_string=b"override=1"), dict(raw_path=b"/%63hallenge"),
                   dict(root_path="/other"), dict(headers=[]), dict(enrollment=None),
                   dict(enrollment=Enrollment(**vars(binding))),
                   dict(enrollment=Enrollment(**{**vars(binding), "session": binding.session ^ 1}))):
        await request(403, **option)
    for data in (b'{"action":"run-enrolled","action":"run-enrolled"}', b'[]', b'x'*1025,
                 dict(action=True), dict(action="RUN-ENROLLED"), dict(action="run-enrolled/"),
                 dict(action="run-enrolled", user_ack=True), dict(action="run-enrolled", command="other")):
        await request(403, data)

    async def signed():
        pair = await request(200)
        owner, caller = fixture("fixture-proof", **pair)
        return dict(action="run-enrolled", owner=owner, caller=caller)

    proof = await signed()
    for change in (dict(owner=""), dict(caller=True), dict(session=binding.session),
                   dict(role="agent"), dict(operation=binding.operation)):
        await request(403, {**proof, **change}, "/dispatch")
    await request(403, dict(action="run-enrolled", owner=proof["caller"], caller=proof["owner"]), "/dispatch")
    assert fixture("fixture-check") == "clean"
    if sys.argv[1:] == ["--lost-reply"]:
        # Go cuts the return pipe only after the actual worker starts.
        await request(503, proof, "/dispatch")
        await request(503, proof, "/dispatch")
        await request(503)
        print(json.dumps({"mode": "fixture-restart"}), flush=True)
        return
    await request(202, proof, "/dispatch")
    await request(403, proof, "/dispatch")
    assert fixture("fixture-restart") == "reopened"
    app = Admission(binding, broker)
    await request(403, await signed(), "/dispatch")

    class LostReply:
        calls = 0

        async def dispatch(self, *_):
            self.calls += 1
            raise OSError("fixture-only failure")

    lost = LostReply()
    app = Admission(binding, lost)
    await request(503, proof, "/dispatch")
    await request(503, proof, "/dispatch")
    await request(503)
    assert lost.calls == 1


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    asyncio.run(main())
