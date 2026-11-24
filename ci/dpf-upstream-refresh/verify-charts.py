import hashlib
import io
import json
import pathlib
import subprocess
import tarfile

import argparse
import sys

parser = argparse.ArgumentParser()
parser.add_argument('--run-dir', required=True)
parser.add_argument('--worktree', required=True)
parser.add_argument('--openshift-dpf', required=True)
parser.add_argument('--tag', required=True)
parser.add_argument('--preflight', action='store_true')
args = parser.parse_args()
A = pathlib.Path(args.run_dir)
S = pathlib.Path(args.worktree)
P = pathlib.Path(args.openshift_dpf)
TAG = args.tag

_inv = json.loads((A / 'local-chart-inventory.json').read_text())
for _chart in _inv:
    if _chart.get('version') != TAG:
        print(f'wrong tag for chart {_chart.get("name")}: {_chart.get("version")} != {TAG}', file=sys.stderr)
        raise SystemExit(1)
if args.preflight:
    print(f'PASS {len(_inv)} chart inventory entries use {TAG}')
    raise SystemExit(0)
def _tool(prefix):
    paths = sorted(S.glob(f'hack/tools/bin/**/{prefix}-*'), key=lambda p: p.stat().st_mtime)
    return str(paths[-1]) if paths else str(S / 'hack/tools/bin' / prefix)


YQ = _tool('yq')
HELM = _tool('helm')
records = []
charts = []


def yaml(data):
    return json.loads(subprocess.check_output([YQ, '-o=json', '.', '-'], input=data))


def walk(value, filename, path=''):
    if isinstance(value, dict):
        repo = value.get('repository')
        if isinstance(repo, str) and ('example.com/' in repo or repo.startswith('quay.io/itsoiref/')):
            assert repo.startswith('quay.io/itsoiref/'), (filename, path, repo)
            assert value.get('tag') == TAG, (filename, path, value)
            records.append({'file': filename, 'path': path, 'repository': repo, 'tag': value['tag']})
        for key, item in value.items():
            walk(item, filename, path + '.' + key)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            walk(item, filename, path + f'[{index}]')


def inspect_tar(data, prefix):
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as tar:
        for member in tar.getmembers():
            if not member.isfile():
                continue
            raw = tar.extractfile(member).read()
            if member.name.endswith('.tgz'):
                inspect_tar(raw, prefix + member.name + ':')
            elif member.name.endswith('/values.yaml'):
                walk(yaml(raw), prefix + member.name)


for name, flags in [
    ('dpf-operator', ['--namespace', 'dpf-operator-system', '-f', str(P / 'manifests/helm-charts-values/dpf-operator-values.yaml')]),
    ('dpu-networking', ['--set', 'sfc-controller.enabled=true']),
    ('dpf-storage', ['--set', 'host.snapHostController.enabled=true', '--set', 'host.snapHostController.config.targetNamespace=dpf-operator-system']),
]:
    archive = A / 'charts' / f'{name}-{TAG}.tgz'
    with tarfile.open(archive) as tar:
        meta = yaml(tar.extractfile(f'{name}/Chart.yaml').read())
        assert meta['version'] == TAG and meta['appVersion'] == TAG
    inspect_tar(archive.read_bytes(), archive.name + ':')
    lint = subprocess.run([HELM, 'lint', str(archive), *flags], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
    (A / f'lint-chart-{name}.log').write_text(lint.stdout)
    assert lint.returncode == 0, lint.stdout
    result = subprocess.run([HELM, 'template', name, str(archive), *flags], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
    (A / f'render-{name}.yaml').write_text(result.stdout)
    assert result.returncode == 0, result.stdout
    charts.append({'name': name, 'version': TAG, 'archive_sha256': hashlib.sha256(archive.read_bytes()).hexdigest(), 'published': False})
assert len(records) >= 10, len(records)
(A / 'chart-image-defaults.json').write_text(json.dumps(records, indent=2) + '\n')
(A / 'local-chart-inventory.json').write_text(json.dumps(charts, indent=2) + '\n')
# Parse the offline operator render and assert chart default selects matching system.
rendered = json.loads(subprocess.check_output([YQ, 'eval-all', '-o=json', '-I=0', '. as $item ireduce ([]; . + [$item])', str(A / 'render-dpf-operator.yaml')]))
deployment = next(obj for obj in rendered if obj and obj.get('kind') == 'Deployment' and obj['metadata']['name'] == 'dpf-operator-controller-manager')
manager = next(c for c in deployment['spec']['template']['spec']['containers'] if c['name'] == 'manager')
assert manager['image'] == 'quay.io/itsoiref/dpf-system:' + TAG
assert not any(m.get('mountPath') == '/etc/dpf-defaults.yaml' for m in manager.get('volumeMounts', []))
assert deployment['spec']['template']['spec']['imagePullSecrets'] == [{'name': 'dpf-pull-secret'}]
crds = {obj['metadata']['name']: obj for obj in rendered if obj and obj.get('kind') == 'CustomResourceDefinition'}
dpu = crds['dpus.provisioning.dpu.nvidia.com']
for version in dpu['spec']['versions']:
    status = version['schema']['openAPIV3Schema']['properties']['status']['properties']
# Structural/template checks, not an API-server admission/CEL test.
schema = next(v for v in crds['dpfoperatorconfigs.operator.dpu.nvidia.com']['spec']['versions'] if v['storage'])['schema']['openAPIV3Schema']


def structural(value, spec, path=''):
    if isinstance(value, dict):
        if spec.get('x-kubernetes-preserve-unknown-fields'):
            return
        properties = spec.get('properties', {})
        for key, item in value.items():
            assert key in properties or spec.get('additionalProperties'), (path, key)
            child = properties.get(key, spec.get('additionalProperties', {}))
            if isinstance(child, dict):
                structural(item, child, path + '.' + key)
        for key in spec.get('required', []):
            assert key in value, (path, 'missing', key)
    elif isinstance(value, list):
        for item in value:
            structural(item, spec['items'], path + '[]')
    if 'enum' in spec:
        assert value in spec['enum'], (path, value)


for mode, relative in [('host-trusted', 'manifests/dpf-installation/dpfoperatorconfig.yaml'), ('zero-trust', 'manifests/dpf-installation/zero-trust/dpfoperatorconfig.yaml')]:
    raw = (P / relative).read_text()
    for old, new in {'<CLUSTER_NAME>': 'test', '<BASE_DOMAIN>': 'example.com', '<HOST_CLUSTER_API>': 'api.test.example.com', '<NODES_MTU>': '1500', '<SRIOV_DP_RESOURCE_PREFIX>': 'openshift.io', '<FLANNEL_CONFIG>': 'flannel:\n    podCIDR: 10.132.0.0/14'}.items():
        raw = raw.replace(old, new)
    config = yaml(raw.encode())
    assert config['spec']['deploymentMode'] == mode
    structural(config['spec'], schema['properties']['spec'], '.spec')
    (A / f'render-dpfoperatorconfig-{mode}.yaml').write_text(raw)
print(f'PASS three chart lint/renders; {len(records)} first-party image defaults; chart-selected system image, stock defaults/no custom mount, updated BF4 schema presence, both trust-mode config structural checks (not admission/CEL)')
