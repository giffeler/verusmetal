import json
import subprocess

for fixture, version in [("v22", "2.2"), ("v23", "2.3")]:
    with open(f"tests/{fixture}-vectors.json") as source:
        vectors = json.load(source)["vectors"]
    result = subprocess.run(
        ["build/v22/check-sanitized", version],
        input="\n".join(vector["input"] for vector in vectors) + "\n",
        text=True, capture_output=True, check=True,
    )
    if result.stderr:
        raise SystemExit(result.stderr)
    if result.stdout.splitlines() != [vector["digest"] for vector in vectors]:
        raise SystemExit("Reference digest mismatch")
    print(f"ASan/UBSan: v{version}, {len(vectors)} reference vectors passed")
