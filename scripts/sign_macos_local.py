#!/usr/bin/env python3
"""Sign a local fork build with this Mac's own certificate, or ad-hoc. This does not produce a distributable release."""
from __future__ import annotations
import pathlib
import plistlib
import subprocess
import sys
import tempfile
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from sign_generation_resources import prepare, refresh

NAMESPACE = 'io.github.charafchnioune.nativ'
MACH_O = {b'\xfe\xed\xfa\xce', b'\xce\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca'}
# The certificate keeps the app's former name: a new certificate is a new code identity and loses every privacy grant.
SIGNING_NAME = 'Amsi Nativ Local Signing'
SIGNING_KEYCHAIN = pathlib.Path.home() / 'Library/Keychains/amsi-nativ-signing.keychain-db'

def identity() -> list[str]:
    """Keep the designated requirement stable for privacy grants and local updates.
    Login Keychain items may still be tied to a build's code hash. See
    Docs/development/fork-maintenance.md for local certificate setup."""
    if not SIGNING_KEYCHAIN.is_file():
        return ['--sign', '-']
    subprocess.run(['/usr/bin/security', 'unlock-keychain', '-p', '', str(SIGNING_KEYCHAIN)], check=True, timeout=60)
    return ['--keychain', str(SIGNING_KEYCHAIN), '--sign', SIGNING_NAME]

def validate_app(app: pathlib.Path) -> None:
    with (app / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    if info.get('CFBundleIdentifier') != NAMESPACE:
        raise ValueError('Local signing is restricted to this fork bundle identity')
    if not (app / 'Contents/MacOS/Nativ').is_file():
        raise ValueError('The local Nativ executable is missing')

def sign(app: pathlib.Path) -> None:
    app = app.resolve()
    validate_app(app)
    codec_snapshot = prepare(app)
    signer = identity()
    # Local builds use the source updater. Published builds keep signed Sparkle feeds.
    plist = app / 'Contents/Info.plist'
    info = plistlib.loads(plist.read_bytes())
    info['NativLocalUpdates'] = True
    plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    def run(args): subprocess.run(args, check=True, timeout=60)
    def codesign(path, extra=()):
        run(['/usr/bin/codesign', '--force', *signer, '--timestamp=none', *extra, str(path)])
    paths = sorted(app.rglob('*'), key=lambda path: len(path.parts), reverse=True)
    for path in paths:
        if path.is_symlink() or not path.is_file(): continue
        with path.open('rb') as stream: magic = stream.read(4)
        if magic in MACH_O: codesign(path)
    # Mach-O signatures change codec bytes; update their verified receipt before
    # any containing framework/app resource seal is created.
    refresh(app, codec_snapshot)
    for path in paths:
        if path.is_dir() and not path.is_symlink() and path.suffix in {'.app', '.framework', '.xpc', '.appex'}:
            if path == app / 'Contents/XPCServices/StudioToolRunner.xpc':
                # The recursive Mach-O pass stripped the service's sandbox.
                policy = pathlib.Path(__file__).resolve().parents[1] / 'Configuration/StudioToolRunner.entitlements'
                codesign(path, ('--options', 'runtime', '--entitlements', str(policy)))
            else:
                codesign(path)
    with tempfile.NamedTemporaryFile(suffix='.plist') as entitlements:
        entitlements.write(plistlib.dumps({'com.apple.security.device.audio-input': True,
                                           'com.apple.security.personal-information.calendars': True}))
        entitlements.flush()
        codesign(app, ('--entitlements', entitlements.name))
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(app)])
    if signer == ['--sign', '-']:
        print('Verified local ad-hoc fork build. Privacy grants may need renewal after rebuilding; no signed update is available.')
    else:
        print(f'Verified local fork build signed with "{SIGNING_NAME}". Privacy grants carry over between builds; no signed update is available.')

if __name__ == '__main__':
    if len(sys.argv) != 2: raise SystemExit('Usage: sign_macos_local.py <Nativ.app>')
    sign(pathlib.Path(sys.argv[1]))
