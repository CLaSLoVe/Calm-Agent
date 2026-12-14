"""Check a fresh, synthetic coding task in the signed app without opening a window."""
import json
import os
import plistlib
import random
import subprocess
import sys
import tempfile
from pathlib import Path

if not os.environ.get("ORVLET_BUILD_SLOT") or os.environ["ORVLET_BUILD_SLOT"] != os.environ["ORVLET_RUN_DIR"]:
    sys.exit("Use python3 scripts/build_workspace.py --locked python3 Tests/check_program_release.py --allow-live-services")
if "--allow-live-services" not in sys.argv:
    sys.exit("This one synthetic task requires --allow-live-services")
bundle = Path(__file__).resolve().parents[1] / "dist/Ferrila.app"
app = bundle / "Contents/MacOS/Ferrila"
subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)
with tempfile.TemporaryDirectory(prefix="orvlet-program-") as state:
    payload = subprocess.check_output(
        [app, "--background-checks", "--check-card-runtime", "--check-program-workspace", "--allow-live-services"],
        env={**os.environ, "ORVLET_CHECK_STATE": state, "ORVLET_NATIVE_CHECK_PROFILE": state}, timeout=220)
    result = json.loads(payload)
assert not Path(result["directory"]).exists()
domain = subprocess.run(["defaults", "export", result["suite"], "-"], capture_output=True)
assert domain.returncode or not plistlib.loads(domain.stdout)
print("Isolated data cleared. Actual tool calls", result["trace"], result.get("issue", ""), flush=True)
assert result["completed"] and len(result["fields"]) == len(result["handlers"]) == 1
field, = result["fields"]
handler, = result["handlers"]
assert not handler.startswith("program:")
rng = random.SystemRandom()
examples = [[-9], [3, 3, 3], [-2, -1, 0, 0, 1], [7, 3, 4, 5, 1, 2]]
examples.extend([rng.randrange(-12, 13) for _ in range(20)] for _ in range(6))
for data in examples:
    expected = max(j-i+1 for i in range(len(data)) for j in range(i, len(data))
                   if all(data[k] < data[k+1] for k in range(i, j)))
    job = {"mode": "execute", "code": handler, "input": {field: ",".join(map(str, data))},
           "state": result["state"], "declaredInputs": [field]}
    raw = subprocess.check_output([app, "--task-code-worker"], input=json.dumps(job).encode(), timeout=5)
    output = json.loads(raw)["result"]["state"]
    displayed = [str(value) for key, value in output.items() if key != field and key in result["bindings"]]
    assert str(expected) in displayed, (expected, displayed)
print("Generated handler matched an independent implementation for", len(examples), "unseen inputs")
assert any(s.startswith("program_revision") for s in result["trace"]), "Draft execution was skipped"
assert any(s.startswith("program_bound") for s in result["trace"]), "Published code was not bound to a passing revision"
