"""Fetch only pinned bytes and write an offline-only build context."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import sys
from urllib.request import urlopen

lock_path, destination = map(Path, sys.argv[1:])
lock = json.loads(lock_path.read_text())
if lock['schema'] != 'peoplerun.dt.runtime-lock.v2' or lock['architecture'] != 'x86_64':
    raise ValueError('Unexpected dependency lock schema or architecture')
cache_root = os.environ.get('DT_VERIFIED_PACKAGE_CACHE')
packages = destination / 'apks'
packages.mkdir(parents=True, exist_ok=True)

def fetch(record, directory):
    filename = record['filename']
    if Path(filename).name != filename:
        raise ValueError('Invalid package name')
    if cache_root:
        cache = Path(cache_root)
        if directory == packages:
            cache /= 'packages'
        content = (cache / filename).read_bytes()
    else:
        with urlopen(record['url'], timeout=40) as response:
            content = response.read()
    if hashlib.sha256(content).hexdigest() != record['sha256']:
        raise ValueError(f'Digest mismatch: {filename}')
    (directory / filename).write_bytes(content)

fetch(lock['base'], destination)
with ThreadPoolExecutor(max_workers=8) as pool:
    list(pool.map(lambda package: fetch(package, packages), lock['packages']))

(destination / 'inventory.txt').write_text('\n'.join(sorted(lock['installed_packages'])) + '\n')
(destination / 'Dockerfile').write_text(f'''FROM scratch
ADD {lock['base']['filename']} /
COPY inventory.txt /opt/dt-inventory.txt
RUN --network=none --mount=type=bind,source=apks,target=/vendor,ro apk verify /vendor/*.apk && apk --no-network --repositories-file /dev/null add /vendor/*.apk && apk info -v | sort > /tmp/dt-installed.txt && cmp /tmp/dt-installed.txt /opt/dt-inventory.txt && rm /tmp/dt-installed.txt && adduser -D -u 10001 runtime
RUN --network=none php84 -r 'exit(in_array("mysql", PDO::getAvailableDrivers(), true) && function_exists("proc_open") ? 0 : 1);'
USER 10001:10001
CMD ["sleep","1800"]
''')
print(f"DT_DEPENDENCY_DIGESTS PASS {len(lock['packages'])} APKs")
