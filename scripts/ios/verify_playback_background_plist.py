import argparse
import plistlib
import re
import subprocess
import zipfile
from pathlib import Path


def compare_source(reference):
    path = "ios/Runner/Info.plist"
    base = plistlib.loads(subprocess.check_output(["git", "show", f"{reference}:{path}"]))
    current = plistlib.loads(Path(path).read_bytes())
    modes = base.get("UIBackgroundModes", [])
    expected = {**base, "UIBackgroundModes": list(dict.fromkeys([*modes, "audio"]))}
    if current != expected:
        differing = sorted(
            key for key in expected.keys() | current.keys()
            if current.get(key) != expected.get(key)
        )
        raise SystemExit(f"Unexpected playback Info.plist differences: {', '.join(differing)}")
    print("Runner Info.plist matches its baseline with playback audio enabled")


def verify_ipa(path):
    with zipfile.ZipFile(path) as ipa:
        entries = [name for name in ipa.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        if len(entries) != 1:
            raise SystemExit("Expected one application Info.plist in the IPA")
        plist = plistlib.loads(ipa.read(entries[0]))
    if "audio" not in plist.get("UIBackgroundModes", []):
        raise SystemExit("The built application is missing the audio background mode")
    print("IPA Info.plist includes UIBackgroundModes/audio")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    check = parser.add_mutually_exclusive_group(required=True)
    check.add_argument("--baseline")
    check.add_argument("--ipa", type=Path)
    args = parser.parse_args()
    if args.baseline:
        compare_source(args.baseline)
    else:
        verify_ipa(args.ipa)
