#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
source_dir=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
name=dt-v01-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}
image=$name:runtime
cleanup() {
  status=$?
  trap - EXIT
  if docker container inspect "$name" >/dev/null 2>&1; then
    docker rm -f "$name" >/dev/null || status=1
  fi
  if docker image inspect "$image" >/dev/null 2>&1; then
    docker image rm "$image" >/dev/null || status=1
  fi
  rm -rf -- "$work" || status=1
  if test ! -e "$work" && test -z "$(docker ps -aq --filter "name=^/${name}$")" && test -z "$(docker image ls -q "$image")"; then
    echo 'DT_RUNTIME_TEARDOWN PASS'
  else
    echo 'DT_RUNTIME_TEARDOWN FAIL'
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT
sha=a4334a234aeceea77d4087f5acc433e75506c6b1906111d72c2c4cfb94d5bd6f
test "$(stat -c %s "$1")" = 60210
printf '%s  %s\n' "$sha" "$1" | sha256sum -c -
printf '%s  %s\n' 9cce0596e14a023d76b1f28e46858c790eb9699bda797abd59a25ca2e3a381a7 "$source_dir/runtime.lock.v2.json" | sha256sum -c -
python3 "$source_dir/fetch_locked_v2.py" "$source_dir/runtime.lock.v2.json" "$work"
docker build --quiet --platform linux/amd64 --network none --tag "$image" "$work"
docker run -d --name "$name" --network none --ipc none --read-only --user 10001:10001 \
  --cap-drop ALL --security-opt no-new-privileges:true --memory 768m --memory-swap 768m \
  --cpus 1 --pids-limit 64 --log-driver none --ulimit core=0 \
  --tmpfs /work:rw,nosuid,nodev,noexec,size=384m,nr_inodes=16000,uid=10001,gid=10001,mode=0700 \
  --tmpfs /tmp:rw,nosuid,nodev,noexec,size=16m,nr_inodes=1000,uid=10001,gid=10001,mode=0700 \
  --tmpfs /run:rw,nosuid,nodev,noexec,size=8m,nr_inodes=1000,uid=10001,gid=10001,mode=0700 "$image" >/dev/null
docker inspect "$name" > "$work/inspect.json"
python3 - "$work/inspect.json" <<'PY'
import json,sys
c=json.load(open(sys.argv[1]))[0]
h=c['HostConfig']
assert h['NetworkMode']=='none' and h['IpcMode']=='none' and h['ReadonlyRootfs']
assert not h['Privileged'] and not h['Binds'] and not h['PortBindings'] and not h['PublishAllPorts']
assert h['CapDrop']==['ALL'] and 'no-new-privileges:true' in h['SecurityOpt']
assert h['Memory']==h['MemorySwap']==805306368 and h['NanoCpus']==1000000000 and h['PidsLimit']==64
assert c['Config']['User']=='10001:10001' and all(m['Type']=='tmpfs' for m in c['Mounts'])
print('DT_ISOLATION PASS')
PY
docker exec -i "$name" sh -c 'umask 077; cat >/work/input.zip' < "$1"
timeout --kill-after=5 240 docker exec -i "$name" sh -s <<'SH'
set -eu
umask 077
export PHP_INI_SCAN_DIR=/etc/php84/conf.d
cd /work
stage=archive-extraction
report_failure() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'DT_STARTUP %s FAIL exit=%s\n' "$stage" "$rc"
    for log in extract db-init db-server db-error readiness provisioning innodb php harness; do
      file="/work/$log.log"
      [ -s "$file" ] || continue
      printf 'DT_FAILURE_LOG %s bytes=%s\n' "$log" "$(wc -c < "$file" | tr -d ' ')"
      # Emit only fixed categories. MariaDB errors can embed SQL or credentials.
      grep -Eqi 'permission denied|operation not permitted|read-only file system' "$file" && printf 'DT_FAILURE_CATEGORY %s permissions\n' "$log"
      grep -Eqi 'unknown (option|variable)|unrecognized option' "$file" && printf 'DT_FAILURE_CATEGORY %s unsupported-option\n' "$log"
      grep -Eqi 'no such file|not found|cannot open|can.t open|doesn.t exist' "$file" && printf 'DT_FAILURE_CATEGORY %s missing-resource\n' "$log"
      grep -Eqi 'no space left|cannot allocate memory|out of memory' "$file" && printf 'DT_FAILURE_CATEGORY %s resource-limit\n' "$log"
      grep -Eqi 'innodb.*(error|fail)|plugin.*(error|fail)' "$file" && printf 'DT_FAILURE_CATEGORY %s engine-or-plugin\n' "$log"
      grep -Eqi 'can.t connect|connection refused|timed out' "$file" && printf 'DT_FAILURE_CATEGORY %s connection\n' "$log"
      grep -Eqi 'access denied|authentication failed' "$file" && printf 'DT_FAILURE_CATEGORY %s authentication\n' "$log"
      grep -Eqi 'script.mysql_install_db|installation of system tables failed' "$file" && printf 'DT_FAILURE_CATEGORY %s system-tables\n' "$log"
      true
    done
  fi
}
trap report_failure EXIT
begin() { stage=$1; printf 'DT_STARTUP %s START\n' "$stage"; }
passed() { printf 'DT_STARTUP %s PASS\n' "$stage"; }
begin archive-extraction
printf '%s  %s\n' a4334a234aeceea77d4087f5acc433e75506c6b1906111d72c2c4cfb94d5bd6f input.zip | sha256sum -c -
busybox unzip -q input.zip >extract.log 2>&1
test -f PeopleRun-Durable-Transaction-Offline-v0.1/tests/acceptance.php
passed
begin mariadb-initialization
mkdir db
mariadb-install-db --no-defaults --datadir=/work/db --auth-root-authentication-method=normal --skip-test-db >db-init.log 2>&1
passed
begin database-startup
mariadbd --no-defaults --datadir=/work/db --socket=/run/db.sock --pid-file=/run/db.pid --skip-networking --innodb-buffer-pool-size=32M --innodb-log-file-size=8M --log-error=/work/db-error.log >db-server.log 2>&1 &
db_pid=$!
kill -0 "$db_pid"
passed
begin readiness
i=0
until mariadb-admin --socket=/run/db.sock --user=root ping >readiness.log 2>&1; do
  kill -0 "$db_pid"
  i=$((i+1))
  test "$i" -lt 60
  sleep 1
done
passed
begin provisioning
pass=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
mariadb --socket=/run/db.sock --user=root >provisioning.log 2>&1 <<SQL
CREATE DATABASE prtest_dt;
CREATE USER 'prtest_dt'@'localhost' IDENTIFIED BY '$pass';
GRANT ALL PRIVILEGES ON prtest_dt.* TO 'prtest_dt'@'localhost';
SQL
passed
begin innodb
mariadb --socket=/run/db.sock --user=root --batch --skip-column-names -e "SELECT SUPPORT FROM information_schema.ENGINES WHERE ENGINE='InnoDB'" >innodb.log 2>&1
grep -qx DEFAULT innodb.log
passed
begin php
cat >/work/php.ini <<'INI'
memory_limit=128M
disable_functions=mail,exec,shell_exec,system,passthru,popen
sendmail_path=/bin/false
INI
export PHPRC=/work/php.ini PR_TEST_ADMITTED=DISPOSABLE_SYNTHETIC_ONLY
export PR_TEST_DB=prtest_dt PR_TEST_USER=prtest_dt PR_TEST_SOCKET=/run/db.sock PR_TEST_PASSWORD="$pass"
php84 -r 'exit(in_array("mysql", PDO::getAvailableDrivers(), true) && function_exists("proc_open") ? 0 : 1);' >php.log 2>&1
passed
begin harness-entry
harness_status=0
php84 PeopleRun-Durable-Transaction-Offline-v0.1/tests/acceptance.php --run-disposable-15 >harness.log 2>&1 || harness_status=$?
# Retain only exact case identifiers and outcome tokens. Discard exception text.
awk '
  /^DT(0[1-9]|1[0-5]) PASS$/ { print; next }
  /^DT(0[1-9]|1[0-5]) FAIL / { print $1, $2; next }
  /^DT(0[1-9]|1[0-5]) CLEANUP (PASS|FAIL)$/ { print; next }
  /^([0-9]|1[0-5])\/15 PASS; CLEANUP (PASS|FAIL)$/ { print }
' harness.log
test "$harness_status" -eq 0 || exit "$harness_status"
passed
SH
