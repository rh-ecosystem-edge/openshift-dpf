import hashlib
import json
import re
import pathlib
import struct
import subprocess
import tarfile
import tempfile

import argparse
import sys

parser = argparse.ArgumentParser()
parser.add_argument('--run-dir', required=True)
parser.add_argument('--worktree', required=True)
parser.add_argument('--registry', default='quay.io/itsoiref')
parser.add_argument('--tag', required=True)
parser.add_argument('--source-commit', default='')
parser.add_argument('--preflight', action='store_true')
args = parser.parse_args()
A = pathlib.Path(args.run_dir)
S = pathlib.Path(args.worktree)
TAG = args.tag

_inv = json.loads((A / 'local-image-inventory.json').read_text())
for _record in _inv:
    _want = f'{args.registry}/{_record["name"]}:{TAG}'
    if _record.get('ref') != _want:
        print(f'wrong tag for {_record.get("target")}: {_record.get("ref")} != {_want}', file=sys.stderr)
        raise SystemExit(1)
if args.preflight:
    print(f'PASS {len(_inv)} inventory refs use {TAG}')
    raise SystemExit(0)
COMMIT = args.source_commit or json.loads((A / 'run.json').read_text())['source_commit']
_m = re.search(r'^toolchain go(\d+\.\d+\.\d+)$', (S / 'go.mod').read_text(), re.M)
TOOLCHAIN = 'go' + _m.group(1) if _m else 'go'
NAMES = {'hostdriver': 'hostdriver', 'dpf-system': 'dpf-system', 'storage-system': 'storage-system', 'storage-host': 'storage-host', 'bfb-registry': 'bfb-registry', 'keepalived': 'dpf-keepalived', 'cni-installer': 'dpf-cni-installer'}
BINARIES = {
    'hostdriver': ['/hostagent', '/dpuagent'],
    'dpf-system': ['/operator', '/provisioning', '/sfc-controller', '/sriovdp-config-init'],
    'storage-system': ['/snap-csi-plugin', '/snap-node-driver'],
    'storage-host': ['/snap-csi-plugin', '/fs-storage-vendor-dpu-plugin'],
    'bfb-registry': ['/usr/local/bin/pldmunpackserver', '/usr/local/bin/certreloader'],
    'keepalived': ['/usr/sbin/keepalived'],
    'cni-installer': ['/cni-installer', '/opt/cnis/ovs', '/opt/cnis/rdma'],
}


def run(*args):
    return subprocess.check_output(args, text=True, timeout=180)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def blob(tar, descriptor):
    raw = tar.extractfile('blobs/' + descriptor['digest'].replace(':', '/')).read()
    assert len(raw) == descriptor['size']
    assert 'sha256:' + hashlib.sha256(raw).hexdigest() == descriptor['digest']
    return json.loads(raw)


def smoke(name, arch, ref, entrypoint, args, expected=''):
    command = ['docker', 'run', '--rm', '--platform', 'linux/' + arch, '--network=none', '--read-only', '--cap-drop=ALL', '--security-opt=no-new-privileges', '--pids-limit=128', '--memory=512m', '--tmpfs', '/tmp:rw,exec,nosuid,nodev,size=128m', '--entrypoint', entrypoint, ref, *args]
    result = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
    (A / f'smoke-{name}-{arch}.log').write_text(result.stdout)
    assert result.returncode == 0 and expected in result.stdout, (name, result.returncode, result.stdout)


tracked = [p for p in run('git', '-C', str(S), 'ls-files', '*.go').splitlines() if p.startswith(('api/', 'cmd/', 'internal/', 'pkg/', 'test/', 'third_party/'))]
assert len(tracked) > 1000, len(tracked)
inventory = []
for target, name in NAMES.items():
    archive = A / 'images' / f'{target}.oci.tar'
    metadata = json.loads((A / f'{target}-build-metadata.json').read_text())
    ref = f'quay.io/itsoiref/{name}:{TAG}'
    record = {'target': target, 'name': name, 'ref': ref, 'digest': metadata['containerimage.digest'], 'archive_sha256': sha(archive), 'source_commit': COMMIT, 'published': False, 'deployed': False, 'platforms': []}
    with tarfile.open(archive) as tar:
        outer = json.load(tar.extractfile('index.json'))['manifests']
        assert len(outer) == 1 and outer[0]['digest'] == record['digest']
        root = blob(tar, outer[0])
        descriptors = root.get('manifests', outer)
        for descriptor in descriptors:
            manifest = blob(tar, descriptor)
            config = blob(tar, manifest['config'])
            arch = config['architecture']
            assert config['os'] == 'linux'
            labels = config['config']['Labels']
            assert labels['org.opencontainers.image.revision'] == COMMIT
            assert labels['org.opencontainers.image.version'] == TAG
            record['platforms'].append({'platform': 'linux/' + arch, 'digest': descriptor['digest'], 'config_digest': manifest['config']['digest']})
    want = ['linux/amd64'] if target == 'hostdriver' else ['linux/arm64'] if target == 'cni-installer' else ['linux/amd64', 'linux/arm64']
    assert sorted(p['platform'] for p in record['platforms']) == want
    (A / f'load-{target}.log').write_text(run('docker', 'load', '--input', str(archive)))
    for platform in record['platforms']:
        arch = platform['platform'].split('/')[1]
        config = json.loads(run('docker', 'image', 'inspect', '--platform', platform['platform'], ref))[0]
        assert config['Architecture'] == arch
        (A / f'config-{target}-{arch}.json').write_text(json.dumps(config, indent=2) + '\n')
        cid = run('docker', 'create', '--platform', platform['platform'], '--entrypoint', '/__verification_only__', ref).strip()
        checks = []
        try:
            with tempfile.TemporaryDirectory(prefix='dpf-release-verify-') as directory:
                tmp = pathlib.Path(directory)
                for index, binary in enumerate(BINARIES[target]):
                    dest = tmp / f'binary-{index}'
                    run('docker', 'cp', f'{cid}:{binary}', str(dest))
                    header = dest.read_bytes()[:20]
                    assert header[:4] == b'\x7fELF', binary
                    want_machine = 183 if arch == 'arm64' or binary == '/dpuagent' else 62
                    machine = struct.unpack('<H' if header[5] == 1 else '>H', header[18:20])[0]
                    assert machine == want_machine, (target, arch, binary, machine)
                    checks.append({'binary': binary, 'sha256': sha(dest), 'elf_machine': machine})
                    if target != 'keepalived' and binary != '/opt/cnis/rdma':
                        info = run('go', 'version', '-m', str(dest))
                        assert TOOLCHAIN in info
                        (A / f'buildinfo-{target}-{arch}-{index}.txt').write_text(info)
                if target != 'keepalived':
                    source_path = '/workspace/source-code.tar.gz' if target == 'hostdriver' else '/dpuagent-source-code.tar.gz' if target == 'bfb-registry' else '/source-code.tar.gz'
                    source = tmp / 'source.tar.gz'
                    run('docker', 'cp', f'{cid}:{source_path}', str(source))
                    with tarfile.open(source) as sources:
                        prefix = 'src/dpf/' if target == 'cni-installer' else 'src/'
                        members = {m.name.removeprefix(prefix): m for m in sources.getmembers() if m.isfile()}
                        for path in tracked:
                            assert path in members, (target, path)
                            assert sources.extractfile(members[path]).read() == (S / path).read_bytes(), (target, path)
                    platform['packaged_go_files_verified'] = len(tracked)
                if target == 'dpf-system':
                    defaults = tmp / 'defaults.yaml'
                    run('docker', 'cp', f'{cid}:/etc/dpf-defaults.yaml', str(defaults))
                    assert defaults.read_bytes() == (S / 'build/defaults.yaml').read_bytes()
                    assert f'dmsImage: quay.io/itsoiref/hostdriver:{TAG}' in defaults.read_text()
                    (A / f'defaults-{arch}.yaml').write_bytes(defaults.read_bytes())
                if target == 'hostdriver':
                    for path, expected in [('/usr/bin/doca-installer', '16200f28d105b0409be59fb6d2ad91718bbf2380ee919abaac817f290144ef4d'), ('/usr/share/doca-installer/dpu-deployment-tool', 'bbb3d184b647cf619551dd2056bc39ba71d1c10c916c51c889d754f7c74da56d')]:
                        dest = tmp / pathlib.Path(path).name
                        run('docker', 'cp', f'{cid}:{path}', str(dest))
                        assert sha(dest) == expected and dest.stat().st_mode & 0o777 == 0o755
                        checks.append({'file': path, 'sha256': expected, 'mode': '0755'})
                    backup = tmp / 'installer-backup'
                    run('docker', 'cp', f'{cid}:/usr/bin/doca-installer.before-jsonfix', str(backup))
                    assert backup.stat().st_mode & 0o111
                    for sidecar in (S / 'hostdriver-jsonfix').iterdir():
                        if sidecar.name in ('doca-installer', 'dpu-deployment-tool'):
                            continue
                        dest = tmp / ('sidecar-' + sidecar.name)
                        run('docker', 'cp', f'{cid}:/usr/local/share/doca-installer-jsonfix/{sidecar.name}', str(dest))
                        assert dest.read_bytes() == sidecar.read_bytes()
        finally:
            run('docker', 'rm', cid)
        platform['checks'] = checks
        if target == 'dpf-system':
            smoke('provisioning-help', arch, ref, '/provisioning', ['--help'], 'Usage')
        if target == 'hostdriver':
            smoke('hostagent-help', arch, ref, '/hostagent', ['--help'], 'Usage:')
            smoke('installer-version', arch, ref, '/usr/bin/doca-installer', ['--version'], '2.2.3')
            smoke('helper-syntax', arch, ref, '/bin/bash', ['-n', '/usr/share/doca-installer/dpu-deployment-tool'])
            smoke('helper-help', arch, ref, '/bin/bash', ['/usr/share/doca-installer/dpu-deployment-tool', '--help'], 'Usage:')
            smoke('hostdriver-packages', arch, ref, '/bin/bash', ['-ec', 'test -x /opt/mellanox/doca/services/dms/dmsd; dpkg-query -W doca-dms doca-installer rshim mft; if test -x /usr/share/doca-installer/bfb-tool; then echo BFB_TOOL_PRESENT; else echo BFB_TOOL_MISSING; fi'], 'doca-dms')
    inventory.append(record)
    (A / 'local-image-inventory.partial.json').write_text(json.dumps(inventory, indent=2) + '\n')
    print(f'PASS {name}: {[p["platform"] for p in record["platforms"]]} {record["digest"]}', flush=True)
(A / 'local-image-inventory.json').write_text(json.dumps(inventory, indent=2) + '\n')
print('PASS all seven local OCI images: platforms, source/version labels, exact Go sources, binary ELF/toolchain, embedded release defaults, exact JSON inputs and offline smokes; NOT published or deployed')
