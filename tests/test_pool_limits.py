"""Regression cases for bounded runs and narrow nonce ranges on a loopback pool."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

BINARY = Path(__file__).resolve().parents[1] / "build/miner/Build/Products/Release/verusmetal"
WALLET = "R9HDHYTuwAr3PyRkXrhYgwycrxC7Xja8zs"  # Synthetic test address.


def test_pool(narrow):
    with tempfile.TemporaryDirectory() as temp, socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        server.settimeout(8)
        endpoint = f"stratum+tcp://127.0.0.1:{server.getsockname()[1]}"
        log = Path(temp) / "events.jsonl"
        command = [str(BINARY), "mine", "--pool", endpoint, "--wallet", WALLET,
                   "--duration", "3", "--stats-file", str(log)]
        env = os.environ.copy()
        env.pop("VERUSMETAL_POOL_PASSWORD", None)
        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
            try:
                connection, _ = server.accept()
                with connection, connection.makefile("rb") as stream:
                    connection.settimeout(5)

                    def send(**message):
                        connection.sendall((json.dumps(message) + "\n").encode())

                    prefix = "01" * (14 if narrow else 4)
                    subscribe = json.loads(stream.readline())
                    send(id=subscribe["id"], result=[None, prefix])
                    authorize = json.loads(stream.readline())
                    send(id=authorize["id"], result=True)
                    target = 1 if narrow else (1 << 256) - 1
                    send(method="mining.set_target", params=[f"{target:064x}"])
                    job = ["a", "04000100", "11"*32, "22"*32, "33"*32, "12345678", "ffff071f", True, "04"]
                    send(method="mining.notify", params=job)
                    if narrow:
                        def wait_for_exhaustion(count):
                            deadline = time.monotonic() + 2
                            while log.read_text().count('"nonce_range_exhausted"') < count:
                                assert proc.poll() is None and time.monotonic() < deadline
                                time.sleep(0.01)

                        wait_for_exhaustion(1)
                        # A new target leaves the exhausted input unchanged.
                        send(method="mining.set_target", params=[f"{2:064x}"])
                        wait_for_exhaustion(2)
                        job[0], job[5] = "b", "22345678"
                        send(method="mining.notify", params=job)
                        wait_for_exhaustion(3)
                    else:
                        # Keep the connection open with the pending queue full.
                        for _ in range(1024):
                            assert json.loads(stream.readline())["method"] == "mining.submit"
                    output, _ = proc.communicate(timeout=5)
                    assert proc.returncode == 0, output
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
        events = [json.loads(line) for line in log.read_text().splitlines()]
        end = events[-1]["fields"]
        assert events[-1]["type"] == "session_ended" and end["state"] == "stopped"
        assert 3 <= float(end["uptime_seconds"]) < 5
        if narrow:
            assert end["nonces"] == "512" and end["dispatches"] == "2", end
        else:
            assert end["submitted"] == end["unresolved"] == "1024", end


if __name__ == "__main__":
    test_pool(True)
    test_pool(False)
    print("Loopback limits passed for short nonce ranges and an unresponsive share queue.")
