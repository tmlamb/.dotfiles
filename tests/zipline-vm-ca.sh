#!/bin/bash
# Inside the disposable --docker VM. Neither Dockerfile asks for a CA.
set -euo pipefail
compose() { docker compose -p fixture "$@"; }
url=https://example.com/
if [[ $1 == blocked ]]; then
    if compose exec -T web wget -T 8 -O /dev/null "$url" >denied 2>&1; then exit 1; fi
    # A policy denial, not a broken TLS connection or stale CA after reboot.
    grep -q 403 denied
    exit
fi
compose exec -T web wget -T 8 -O /dev/null "$url"
docker run --rm zipline-test:local wget -T 8 -O /dev/null "$url"
# Prove success depends on the injected trust and not disabled verification.
if docker run --rm -e ZIPLINE_DOCKER_CA=off zipline-test:local wget -T 8 -O /dev/null "$url" >untrusted 2>&1; then exit 1; fi
grep -qi 'certificate verify failed' untrusted
docker run --rm -e SSL_CERT_FILE=/custom zipline-test:local sh -ec 'test "$SSL_CERT_FILE" = /custom'
docker buildx build --load -t zipline-debian:local - <<'DOCKERFILE'
FROM python:3.12-slim-bookworm
RUN python -c 'import urllib.request; assert urllib.request.urlopen("https://example.com/",timeout=10).status == 200'
DOCKERFILE
docker build -t zipline-node:local - <<'DOCKERFILE'
FROM node:22-alpine
RUN npm view --fetch-retries=1 is-odd@3.0.1 version && node -e 'fetch("https://example.com/").then(r=>{if(!r.ok)process.exit(1)})'
RUN sha256sum /etc/ssl/certs/ca-certificates.crt >/original
ENV NEXT_PUBLIC_TEST=fixture
RUN unset SSL_CERT_FILE; wget -T 8 -O /dev/null https://example.com/
USER node
DOCKERFILE
docker run --rm zipline-node:local sha256sum -c /original
docker run --user root --rm zipline-node:local node -e '
    const fs = require("node:fs"), assert = require("node:assert/strict");
    const path = process.env.NODE_EXTRA_CA_CERTS;
    assert.ok(fs.statSync(path).isFile());
    assert.throws(()=>fs.openSync(path, "a"), {code:"EROFS"});
    fetch("https://example.com/").then(r=>assert.ok(r.ok))'
# Inspect exported image metadata and actual layer contents, not the view
# through a running container (which has an extra mount under /dev).
docker save -o image.tar zipline-test:local
python3 -ISB - <<'PY'
import json, pathlib, re, tarfile

def certificates(path):
    return set(re.findall(b'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', pathlib.Path(path).read_bytes(), re.S))

extra = certificates('/etc/gondolin/mitm/ca.crt')
assert extra and extra <= certificates('/run/gondolin/ca-certificates.crt')
with tarfile.open('image.tar') as archive:
    manifest, = json.load(archive.extractfile('manifest.json'))
    assert b'zipline-ca.crt' not in archive.extractfile(manifest['Config']).read()
    for layer in manifest['Layers']:
        with tarfile.open(fileobj=archive.extractfile(layer), mode='r|*') as files:
            for item in files:
                assert 'zipline-ca.crt' not in item.name
                if item.isfile():
                    data = files.extractfile(item).read()
                    assert all(cert not in data for cert in extra), item.name
PY
rm image.tar
echo 'Docker and Compose HTTPS, verification, opt-out, read-only CA and exported layers passed.'
