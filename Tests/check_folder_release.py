"""Exercise the signed app in a private profile, without opening any user folder."""
import base64
import json
import os
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path

if not os.environ.get("ORVLET_BUILD_SLOT") or os.environ["ORVLET_BUILD_SLOT"] != os.environ["ORVLET_RUN_DIR"]:
    sys.exit("Use python3 scripts/build_workspace.py --locked python3 Tests/check_folder_release.py")
bundle = Path(__file__).resolve().parents[1] / "dist/Ferrila.app"
app = bundle / "Contents/MacOS/Ferrila"
subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)
with tempfile.TemporaryDirectory(prefix="orvlet-folder-check-") as state:
    result = json.loads(subprocess.check_output(
        [app, "--background-checks", "--check-card-runtime", "--check-folder-workspace"],
        env={**os.environ, "ORVLET_CHECK_STATE": state, "ORVLET_NATIVE_CHECK_PROFILE": state}, timeout=60))
record = result["folder"]
assert not Path(record["temporary"]).exists() and not Path(result["directory"]).exists()
domain = subprocess.run(["defaults", "export", result["suite"], "-"], capture_output=True)
assert domain.returncode or not plistlib.loads(domain.stdout)
assert record["original"].startswith("Input-") and record["backup"] == record["original"]
assert record["changed"] == record["original"].lower() and record["latest"] == "external edit"
assert base64.b64decode(record["binary"]) == bytes([0, 255, 33, 18])
assert record["blocked"] == 6 and record["unchangedBeforeApproval"]
assert record["action"].strip() == "list, read UTF-8, write, copy, mkdir"
preview = base64.b64decode(record.pop("preview"))
assert preview.startswith(b"\x89PNG\r\n\x1a\n") and len(preview) > 2048
if "--preview" in sys.argv:
    Path(sys.argv[sys.argv.index("--preview") + 1]).write_bytes(preview)
print("Verified synthetic files, approval preview, refused writes and clean profile.", record)
