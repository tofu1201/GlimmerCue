import ctypes
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile


runner, helper, signer = sys.argv[1:4]
repo = Path(__file__).resolve().parent.parent
pin = hashlib.sha256((repo / 'UpdateSigning.cer').read_bytes()).hexdigest()
libproc = ctypes.CDLL('/usr/lib/libproc.dylib')


def run(*args, valid=True):
    result = subprocess.run(list(map(str, args)), capture_output=True, text=True)
    assert (result.returncode == 0) == valid, (args, result.returncode, result.stdout, result.stderr)
    return result.stdout


def pids_at(executable):
    pids = (ctypes.c_int * 16384)()
    count = libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    found = []
    for pid in pids[:max(0, count)]:
        buf = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, buf, len(buf)) > 0 and os.fsdecode(buf.value) == str(executable):
            found.append(pid)
    return found


with tempfile.TemporaryDirectory(prefix='GlimmerCue-tests-') as temporary:
    root = Path(temporary).resolve()
    # Real ZIP parsing: paths, links, local/central filename mismatch and truncation.
    good = root / 'good.zip'
    with zipfile.ZipFile(good, 'w') as archive:
        archive.writestr('GlimmerCue.app/Contents/test', b'data')
    run(runner, 'archive', good)
    extracted = root / 'sandbox-extracted'
    run(runner, 'extract', good, extracted)
    assert (extracted / 'GlimmerCue.app/Contents/test').read_bytes() == b'data'
    for number, path in enumerate(['../outside', 'GlimmerCue.app/../outside', '/GlimmerCue.app/x', 'GlimmerCue.app/a\\b', 'Other.app/x']):
        bad = root / f'path-{number}.zip'
        with zipfile.ZipFile(bad, 'w') as archive:
            archive.writestr(path, b'data')
        run(runner, 'archive', bad, valid=False)
    bad = root / 'symlink.zip'
    with zipfile.ZipFile(bad, 'w') as archive:
        entry = zipfile.ZipInfo('GlimmerCue.app/link')
        entry.create_system = 3
        entry.external_attr = 0o120777 << 16
        archive.writestr(entry, '/tmp/outside')
    run(runner, 'archive', bad, valid=False)
    bad = root / 'mismatch.zip'
    content = bytearray(good.read_bytes())
    content[30] = ord('X')
    bad.write_bytes(content)
    run(runner, 'archive', bad, valid=False)
    bad.write_bytes(b'PK\x03\x04')
    run(runner, 'archive', bad, valid=False)
    print('Sandbox extraction, ZIP path, symlink, filename mismatch and truncation tests passed', flush=True)

    def make_app(parent, version, fail=False):
        app = parent / 'GlimmerCue.app'
        (app / 'Contents/MacOS').mkdir(parents=True)
        info = {'CFBundleIdentifier': 'local.tofu.MacHelper', 'CFBundleExecutable': 'MacHelper',
                'CFBundleName': 'GlimmerCue', 'CFBundlePackageType': 'APPL',
                'CFBundleShortVersionString': version, 'CFBundleVersion': '1',
                'LSUIElement': True, 'LSMinimumSystemVersion': '14.0'}
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        source = parent / 'fixture.c'
        source.write_text('#include <unistd.h>\nint main(void){' + ('return 73;' if fail else 'sleep(45);return 0;') + '}')
        run('xcrun', 'clang', '-mmacosx-version-min=14.0', source, '-o', app / 'Contents/MacOS/MacHelper')
        run('codesign', '--force', '--sign', signer, '--timestamp=none', app)
        return app

    new = make_app(root / 'new', '2.4')
    run(runner, 'app', new, 'v2.4', pin)
    run(runner, 'app', new, '2.5', pin, valid=False)
    run(runner, 'app', new, '2.4', '0' * 64, valid=False)
    tampered = root / 'tampered/GlimmerCue.app'
    shutil.copytree(new, tampered)
    info_path = tampered / 'Contents/Info.plist'
    info = plistlib.loads(info_path.read_bytes())
    info['CFBundleName'] = 'Tampered'
    info_path.write_bytes(plistlib.dumps(info))
    run(runner, 'app', tampered, '2.4', pin, valid=False)
    print('App version, pinned certificate and signature tamper tests passed', flush=True)

    all_executables = []
    children = []
    try:
        for case in ['success', 'rollback']:
            target = make_app(root / case, '2.3')
            executable = target / 'Contents/MacOS/MacHelper'
            all_executables.append(executable)
            old_hash = hashlib.sha256((target / 'Contents/Info.plist').read_bytes()).hexdigest()
            candidate = new if case == 'success' else make_app(root / 'bad-launch', '2.4', fail=True)
            old = subprocess.Popen([executable], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            children.append(old)
            result_file = root / f'{case}-result.json'
            job_file = root / f'{case}.json'
            job_file.write_text(json.dumps({'source': str(candidate), 'target': str(target),
                'previousExecutable': str(executable), 'previousPID': old.pid,
                'version': 'v2.4', 'certificateHash': pin, 'resultFile': str(result_file)}))
            installer = subprocess.Popen([helper, job_file], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            children.append(installer)
            time.sleep(0.4)
            assert installer.poll() is None, 'Installer did not wait for old app to close'
            assert hashlib.sha256((target / 'Contents/Info.plist').read_bytes()).hexdigest() == old_hash
            old.terminate()
            old.wait(timeout=5)
            stdout, stderr = installer.communicate(timeout=25)
            result = json.loads(result_file.read_text())
            assert result['success'] == (case == 'success'), (case, result, stderr)
            assert (installer.returncode == 0) == (case == 'success')
            expected = '2.4' if case == 'success' else '2.3'
            run(runner, 'app', target, expected, pin)
            if case == 'rollback':
                assert hashlib.sha256((target / 'Contents/Info.plist').read_bytes()).hexdigest() == old_hash
            deadline = time.monotonic() + 5
            while not pids_at(executable) and time.monotonic() < deadline:
                time.sleep(0.1)
            assert pids_at(executable), (case, 'App was not reopened')
            assert not list(target.parent.glob('.GlimmerCue-update-*')), 'Staging backup not cleaned'
            print(f'Atomic install/relaunch {case} passed', flush=True)
            for pid in pids_at(executable):
                os.kill(pid, 15)
    finally:
        for process in children:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
        for executable in all_executables:
            for pid in pids_at(executable):
                os.kill(pid, 15)

    if len(sys.argv) > 4:
        run(runner, 'archive', sys.argv[4])
        print('Actual release ZIP validation passed', flush=True)
