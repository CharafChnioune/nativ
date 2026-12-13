"""Generate the app plist from the baseline used by the sync merge itself."""
import json
import plistlib
import re
import sys
from pathlib import Path


def generate(template, baseline):
    sha = baseline["integrated_sha"]
    if baseline["upstream_repository"] != "Neywa-Labs/nativ" or not re.fullmatch("[0-9a-f]{40}", sha):
        raise ValueError("Invalid upstream baseline")
    tags = sorted(tag for tag, commit in baseline["tag_identities"].items() if commit == sha)
    return dict(template, NativUpstreamSHA=sha, NativUpstreamTag=tags[-1] if tags else "")


if __name__ == "__main__":
    config = Path(__file__).resolve().parents[1] / "Configuration"
    info = generate(plistlib.loads((config / "Nativ-Info.plist").read_bytes()),
                    json.loads((config / "UpstreamBaseline.json").read_text()))
    Path(sys.argv[1]).write_bytes(plistlib.dumps(info))
