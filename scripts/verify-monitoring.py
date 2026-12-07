#!/usr/bin/env python3
"""Black-box checks against a synthetic collector; never registers launchd or uses SSH.

Only fresh, script-owned temporary roots are used. The --fixture collector must
not inspect real services. A failing assertion still stops owned child processes.
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid


class Client:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(8)
        self.socket.connect(str(path))
        self.reader = self.socket.makefile("rb")

    def close(self):
        self.reader.close()
        self.socket.close()

    def response(self):
        line = self.reader.readline(16_777_218)
        assert line.endswith(b"\n"), "missing response frame"
        return json.loads(line)

    def call(self, method, **kwargs):
        self.socket.sendall(json.dumps(dict(v=1, id="qa", method=method, **kwargs)).encode() + b"\n")
        response = self.response()
        assert response.get("id") == "qa", response
        return response

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def stop(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=8)
        except subprocess.TimeoutExpired:
            child.kill()  # Exact process created by this test, never a name-based kill.
            child.wait(timeout=3)
            raise AssertionError("collector ignored SIGTERM")


def launch(binary, root):
    return subprocess.Popen([str(binary), "--root", str(root), "--fixture", "--interval", "0.2"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def ready(child, path):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if child.poll() is not None:
            raise AssertionError("collector exited: " + child.stderr.read(4096).decode(errors="replace"))
        try:
            with Client(path) as client:
                hello = client.call("hello")
                assert hello["ok"], hello
                snapshot = client.call("snapshot")
                if snapshot["ok"] and snapshot["snapshot"]["collection"]["state"] == "ok":
                    return hello["hello"], snapshot["snapshot"]
        except (OSError, KeyError):
            pass
        time.sleep(0.05)
    raise AssertionError("fixture collector did not become ready")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--collector", type=Path, required=True)
    parser.add_argument("--cli", type=Path, required=True)
    args = parser.parse_args()
    collector, cli = args.collector.resolve(strict=True), args.cli.resolve(strict=True)
    since = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() - 60))
    checks = []
    with tempfile.TemporaryDirectory(prefix="lb-qa-", dir="/tmp") as directory:
        root = Path(directory).resolve()
        path = root / "run" / "collector.sock"
        child = launch(collector, root)
        try:
            hello, first = ready(child, path)
            server_id = hello["server"]["serverID"]
            session_id = hello["collector"]["sessionID"]
            assert first["serverID"] == server_id
            assert first["collectorSessionID"] == session_id
            assert hello["readOnly"] is True
            checks.append("hello and snapshot identity")

            with Client(path) as a, Client(path) as b:
                assert a.call("hello")["hello"] == b.call("hello")["hello"]
                baseline = a.call("snapshot")["snapshot"]["sequence"]
                time.sleep(0.85)
                after = b.call("snapshot")["snapshot"]
                assert after["collectorSessionID"] == session_id
                assert after["sequence"] >= baseline + 3
                assert after["store"]["available"] is True, after["store"]
                checks.append("two clients share session; three background samples")
                for method in ("start", "stop", "restart", "exec", "logs", "environment"):
                    response = a.call(method)
                    assert not response["ok"] and response["error"]["code"] == "readOnly", response
                response = a.call("madeUp")
                assert not response["ok"] and response["error"]["code"] == "unknownMethod", response
                checks.append("read-only policy and unknown method")
                service = next(s for s in after["services"] if s.get("pid"))
                response = a.call("history", history=dict(domain=service["domain"], label=service["label"],
                                  since=since, resolution="raw", maxPoints=2))
                assert response["ok"], response
                history = response["history"]
                assert history["serverID"] == server_id
                assert 0 < len(history["points"]) <= 2
                assert history["truncated"] is True
                checks.append("persisted bounded history")
                forbidden = {"path", "logs", "environment", "environmentVariables"}
                assert all(not forbidden.intersection(s) for s in after["services"])
                checks.append("snapshot excludes private definition and log fields")
                assert {"groups.read", "groups.edit"}.issubset(hello["capabilities"])
                groups = a.call("groups.read")
                assert groups["ok"] and groups["groups"]["groups"] == [], groups
                mutation = dict(targetServerID=server_id, targetUserName=hello["server"]["userName"],
                                targetUID=hello["server"]["uid"], targetDomain=hello["server"]["domain"],
                                collectorSessionID=session_id, expectedRevision=groups["groups"]["revision"],
                                edit=dict(create=dict(id=str(uuid.uuid4()).upper(), name="Synthetic group")))
                wrong = dict(mutation, targetUID=mutation["targetUID"] + 1)
                denied = a.call("groups.edit", groupMutation=wrong)
                assert not denied["ok"] and denied["error"]["code"] == "invalidRequest", denied
                created = a.call("groups.edit", groupMutation=mutation)
                assert created["ok"] and created["groups"]["groups"][0]["name"] == "Synthetic group", created
                duplicate = a.call("groups.edit", groupMutation=mutation)
                assert not duplicate["ok"] and duplicate["error"]["code"] == "conflict", duplicate
                checks.append("groups framed read/edit, target identity and stale CAS")

            duplicate = launch(collector, root)
            try:
                assert duplicate.wait(timeout=8) != 0, "second collector acquired live lock"
            finally:
                stop(duplicate)
                duplicate.stderr.close()
            checks.append("second collector refused")

            with Client(path) as client:
                frame = b'{"v":1,"id":"partial","method":"hello"}\n'
                client.socket.sendall(frame[:12])
                time.sleep(0.03)
                client.socket.sendall(frame[12:])
                assert client.response()["id"] == "partial"
                client.socket.sendall(b'{"v":999,"id":"version","method":"hello"}\n')
                response = client.response()
                assert not response["ok"] and response["error"]["code"] == "versionMismatch"
            checks.append("partial framing and version rejection")

            with Client(path) as client:
                try:
                    client.socket.sendall(b"x" * 65_537 + b"\n")
                except BrokenPipeError:
                    pass
                response = client.response()
                assert not response["ok"] and response["error"]["code"] == "tooLarge", response
            checks.append("oversized frame rejected")

            with Client(path) as client:
                client.socket.sendall(b'{"v":1')
                started = time.monotonic()
                response = client.response()
                assert not response["ok"] and response["error"]["code"] == "timeout", response
                assert time.monotonic() - started < 8
            checks.append("incomplete frame deadline")

            process = subprocess.run([str(cli), "bridge", "--root", str(root)],
                                     input=b'{"v":1,"id":"bridge","method":"hello"}\n'
                                           + b'{"v":1,"id":"bridge-groups","method":"groups.read"}\n',
                                     capture_output=True, timeout=12)
            assert process.returncode == 0, process.stderr.decode(errors="replace")
            frames = [json.loads(line) for line in process.stdout.splitlines()]
            assert len(frames) == 2 and frames[0]["hello"]["server"]["serverID"] == server_id
            assert frames[1]["ok"] and frames[1]["groups"]["groups"][0]["name"] == "Synthetic group"
            checks.append("CLI bridge forwards groups without extra stdout")

            stop(child)
            child.stderr.close()
            child = launch(collector, root)
            resumed, _ = ready(child, path)
            assert resumed["server"]["serverID"] == server_id
            assert resumed["collector"]["sessionID"] != session_id
            with Client(path) as client:
                persisted = client.call("groups.read")
                assert persisted["ok"] and persisted["groups"]["groups"][0]["name"] == "Synthetic group"
            checks.append("restart preserves server-owned groups")
            with Client(path) as client:
                restored = client.call("history", history=dict(domain=service["domain"], label=service["label"],
                                       since=since, resolution="raw", maxPoints=100))
                assert restored["ok"] and len(restored["history"]["points"]) >= 3
            checks.append("restart preserves server ID and history; renews session ID")
            stop(child)
            assert not path.exists(), "graceful shutdown left owned socket"
            path.write_text("owned QA sentinel", encoding="utf-8")
            rejected = launch(collector, root)
            try:
                assert rejected.wait(timeout=8) != 0, "regular file accepted as socket"
                assert path.read_text(encoding="utf-8") == "owned QA sentinel"
            finally:
                stop(rejected)
                rejected.stderr.close()
            checks.append("regular file at socket path preserved and rejected")
        finally:
            stop(child)
            child.stderr.close()
    print(json.dumps({"passed": len(checks), "checks": checks, "scope": "synthetic only; no launchd registration or SSH"}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
