#!/usr/bin/python3 -ISB
"""Guest-only adapter for Docker's local BuildKit and containerd OCI bundles.

Only dockerd's PATH sees this file. Leave Dockerfiles, image filesystems and
Docker's stored image/container configuration alone. All paths are in the VM.
"""
import json
import os
from pathlib import Path
import sys

CA = '/run/gondolin/ca-certificates.crt'
TARGET = '/dev/zipline-ca.crt'
SYSTEM = '/etc/ssl/certs/ca-certificates.crt'
DEFAULTS = dict.fromkeys(('SSL_CERT_FILE', 'NODE_EXTRA_CA_CERTS', 'GIT_SSL_CAINFO',
                          'CURL_CA_BUNDLE', 'REQUESTS_CA_BUNDLE'), TARGET)
DEFAULTS['NEXT_TURBOPACK_EXPERIMENTAL_USE_SYSTEM_TLS_CERTS'] = '1'


def configure(process):
    env = process.setdefault('env', [])
    names = {item.partition('=')[0] for item in env}
    env.extend(f'{key}={value}' for key, value in DEFAULTS.items() if key not in names)


def prepare(args):
    if '--bundle' in args and ('create' in args or 'run' in args):
        file = Path(args[args.index('--bundle') + 1]) / 'config.json'
        spec = json.loads(file.read_bytes())
        mounts = spec.get('mounts', [])
        if 'ZIPLINE_DOCKER_CA=off' in spec['process'].get('env', []):
            return
        # Mount under the container's tmpfs so even the empty mount point
        # cannot enter a RUN layer.
        if not any(m['destination'] == '/dev' and m['type'] == 'tmpfs' for m in mounts):
            return
        if any(m['destination'] == TARGET for m in mounts):
            return
        mount = dict(destination=TARGET, type='bind', source=CA,
                     options=['bind', 'ro', 'nosuid', 'nodev', 'noexec'])
        mounts.append(mount)
        # Strict Turbo passes NEXT_* but strips SSL_CERT_FILE. Turbopack's
        # native font downloader then needs the standard system bundle. Only
        # cover an existing file for Next build steps, not package upgrades.
        env = spec['process'].get('env', [])
        if ('run' in args and any(v.startswith('NEXT_') for v in env)
                and not any(v.startswith('SSL_CERT_FILE=') for v in env)
                and not any(m['destination'] == SYSTEM for m in mounts)
                and (Path(spec['root']['path']) / SYSTEM[1:]).is_file()):
            mounts.append(dict(mount, destination=SYSTEM))
        configure(spec['process'])
        file.write_text(json.dumps(spec))
    elif 'exec' in args and '--process' in args and Path('config.json').is_file():
        # docker exec gets its own process spec. Only set defaults if this
        # running container received our mount at creation time.
        spec = json.loads(Path('config.json').read_bytes())
        if not any(m.get('destination') == TARGET and m.get('source') == CA for m in spec['mounts']):
            return
        file = Path(args[args.index('--process') + 1])
        process = json.loads(file.read_bytes())
        configure(process)
        file.write_text(json.dumps(process))


if __name__ == '__main__':
    prepare(sys.argv[1:])
    os.execv('/usr/bin/runc', ['/usr/bin/runc', *sys.argv[1:]])
