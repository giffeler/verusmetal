#!/usr/bin/env python3
"""Exercise the built CLI without credentials or external pool connections."""

import json
import math
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
BINARY = pathlib.Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "build/miner/Build/Products/Release/verusmetal"


def run(*arguments, success=True):
    result = subprocess.run([str(BINARY), *arguments], capture_output=True, text=True, timeout=20)
    assert result.returncode == (0 if success else 2), (arguments, result.returncode, result.stderr)
    if success:
        assert not result.stderr, (arguments, result.stderr)
    else:
        assert not result.stdout, (arguments, result.stdout)
        assert "error:" in result.stderr
    return result.stdout


assert run("--version").strip() == "VerusMetal 0.3.0"
for command in ["devices", "verify", "benchmark", "mine"]:
    assert f"verusmetal {command}" in run(command, "--help")
    assert run(command, "--help") == run(command, "-h")
for arguments in [[], ["unknown"], ["--version", "--json"], ["help", "--unknown"],
                  ["mine"], ["mine", "--pool", "stratum+tcp://127.0.0.1:1"],
                  ["devices", "--json", "true"], ["benchmark", "--batch-nonces"],
                  ["benchmark", "--batch", "64", "--batch-nonces", "64"],
                  ["benchmark", "--batch-nonces", "0"], ["benchmark", "--batch", "32769"],
                  ["benchmark", "--duration", "0"], ["mine", "--password"], ["mine", "--help", "--unknown"]]:
    run(*arguments, success=False)

devices = json.loads(run("devices", "--json"))
assert devices and all(isinstance(d["name"], str) and isinstance(d["unifiedMemory"], bool)
                       and d["recommendedWorkingSetBytes"] > 0 for d in devices)
for version, count in [("22", 148), ("23", 80)]:
    path = ROOT / f"tests/v{version}-vectors.json"
    assert f"Verified {count} " in run("verify", "--fixtures", str(path))
with tempfile.TemporaryDirectory() as directory:
    fixture = pathlib.Path(directory) / "fixture.json"
    for algorithm, vectors in [("VerusHash v2.3", []), ("unknown", [json.loads(path.read_text())["vectors"][0]])]:
        fixture.write_text(json.dumps({"algorithm": algorithm, "vectors": vectors}))
        run("verify", "--fixtures", str(fixture), success=False)
run("benchmark", "--hash-version", "2.4", success=False)
for option in ["--batch-nonces", "--batch"]:
    extra = ["--hash-version", "2.2"] if option == "--batch" else []
    report = json.loads(run("benchmark", "--duration", "1", option, "64", "--json", *extra))
    assert report["hashVersion"] == ("2.2" if extra else "2.3")
    assert report["schemaVersion"] == 1 and report["batchNonces"] == 64
    assert report["requestedDurationSeconds"] == 1 and report["durationSeconds"] >= 1
    assert report["nonces"] == report["dispatches"] * 64 > 0
    for rate, seconds in [("gpuHashrate", "gpuSeconds"), ("averageHashrate", "commandWallSeconds"),
                          ("effectiveHashrate", "durationSeconds")]:
        assert math.isfinite(report[rate]) and report[rate] > 0
        assert math.isclose(report[rate], report["nonces"] / report[seconds], rel_tol=1e-9)
print("CLI passed: help, version, strict errors, device JSON, batch alias and benchmark rate accounting.")

for arguments, code in [
    (["--quiet", "--version"], 0), (["devices", "--json", "--quiet"], 0),
    (["mine", "--help", "--quiet"], 0), (["--quiet", "mine"], 2),
    (["mine", "--unknown", "--quiet"], 2),
    (["--quiet", "devices", "--quiet"], 2), (["devices", "--quiet", "true"], 2),
]:
    result = subprocess.run([str(BINARY), *arguments], capture_output=True, timeout=20)
    assert result.returncode == code and result.stdout == result.stderr == b"", (arguments, result)
print("Quiet mode passed: success, help, errors, flag placement and unchanged exit codes.")
