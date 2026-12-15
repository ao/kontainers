#!/bin/sh
# Runs the test suites in containers. Nothing runs on the host and nothing is published:
# the Docker daemons under test are throwaway docker:dind containers on a private network.
#
#   scripts/test.sh            every suite below at once (as CI runs them), each with daemons of its
#                              own; a line per suite as it ends, its log in .scratch/test-logs/
#   scripts/test.sh unit       typecheck and unit tests: the inner loop (bun run test:fast)
#   scripts/test.sh api        the server process against dind, API_WORKERS test files at a time,
#                              each worker with a daemon of its own (API_FILES=tests/api/x.test.ts
#                              for one file)
#   scripts/test.sh image      build the image and smoke-test it behind the socket proxy
#   scripts/test.sh e2e        Playwright (Chromium) against the image
#   scripts/test.sh proxy      proxy rules and certificates against Pebble, all inside dind
#   scripts/test.sh renewal    Pebble issues 90-second certificates; Caddy must renew them on its own
#   scripts/test.sh compose    the README compose instructions, verbatim, inside dind
#   scripts/test.sh copies     the API tests of updates of compose and docker run containers, on
#                              Docker 29 with its containerd image store (api runs Docker 28's
#                              classic store)
#   scripts/test.sh screenshots  not a test: regenerates docs/screenshots/ and prints measured
#                              image size, startup time and idle memory (not part of "all")
#
# Env: BUN_IMAGE (default oven/bun:1.4.5, the image's Bun), CACHE_VOLUME (default kontainers-test-cache),
#      DIND_MIRROR (a registry mirror for the test daemons, e.g. https://mirror.gcr.io, against Docker Hub's pull limit),
#      API_WORKERS (default 4; 1 for API_FILES), SUITES and JOBS (for "all": which suites, how many at once; default all 8),
#      TEST_IMAGE (default kontainers:test, the tag of the image under test on the outer daemon)
set -eu

cd "$(dirname "$0")/.."
SUITE=${1:-all}
BUN_IMAGE=${BUN_IMAGE:-oven/bun:1.4.5}
CACHE=${CACHE_VOLUME:-kontainers-test-cache}
# The image under test on the outer daemon. Inside dind it is always kontainers:test. A tag per run lets
# several runs share one daemon.
IMG=${TEST_IMAGE:-kontainers:test}
PWIMG=mcr.microsoft.com/playwright:v1.65.1-noble
SOCKPROXY_IMAGE=tecnativa/docker-socket-proxy:0.3.0
PEBBLE=ghcr.io/letsencrypt/pebble:latest
CHALL=ghcr.io/letsencrypt/pebble-challtestsrv:latest
ID=$$
NET=kontainers-test-$ID
DIND=kontainers-dind-$ID
# Docker 29 starts with the containerd image store; 28 with the classic one.
if [ "$SUITE" = copies ]; then DIND_IMAGE=${DIND_IMAGE:-docker:29-dind}; else DIND_IMAGE=${DIND_IMAGE:-docker:28-dind}; fi
# The test containers mostly run `sleep 600`, which as PID 1 ignores SIGTERM: every docker stop,
# restart and recreate of one waited Docker's full 10 s before its SIGKILL. With --init the daemon
# starts containers under docker-init, which passes SIGTERM on, so they stop at once. Not where
# kontainers itself runs on the test daemon (proxy, renewal, compose, screenshots): there the
# image's own signal handling is part of what is tested.
case $SUITE in api|copies|image|e2e) DIND_INIT=--init ;; *) DIND_INIT= ;; esac
if [ -n "${API_FILES:-}" ]; then API_WORKERS=${API_WORKERS:-1}; else API_WORKERS=${API_WORKERS:-4}; fi

APP=kontainers-app-$ID
SOCKPROXY=kontainers-sockproxy-$ID
SOCKVOL=kontainers-dindsock-$ID
# Every daemon this run starts: $DIND (alias dind) and, for the api workers, $DIND-2 (dind-2), ...
DINDS=
BUILD_PID=
PULL_PIDS=

cleanup() {
  [ -z "$BUILD_PID$PULL_PIDS" ] || kill $BUILD_PID $PULL_PIDS 2>/dev/null || true
  if [ -n "${KEEP:-}" ]; then echo "KEEP set: left$DINDS, $NET and $SOCKVOL running; remove them with docker rm -f / network rm / volume rm"; return; fi
  docker rm -f -v "$APP" "$SOCKPROXY" $DINDS >/dev/null 2>&1 || true
  docker volume rm "$SOCKVOL" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

# Runs "$@" quietly until it succeeds, every 0.2 s for at most $1 seconds; fails after that.
wait_until() {
  n=$(($1 * 5)); shift
  until "$@" >/dev/null 2>&1; do
    n=$((n - 1)); [ $n -gt 0 ] || return 1
    sleep 0.2
  done
}

# Starts a test daemon in the background (dind_wait waits until it answers).
#   $1  container name   $2  its alias on $NET   $3  a volume for its /var/run (the socket proxy reads it)
dind_start() {
  # TLS off is safe here: the daemon is reachable only on this private network and publishes no port.
  docker run -d --privileged --name "$1" --network "$NET" --network-alias "$2" ${3:+-v "$3":/var/run} \
    -e DOCKER_TLS_CERTDIR= "$DIND_IMAGE" ${DIND_MIRROR:+--registry-mirror=$DIND_MIRROR} $DIND_INIT \
    --host=tcp://0.0.0.0:2375 --host=unix:///var/run/docker.sock >/dev/null
  DINDS="$DINDS $1"
}
dind_wait() {
  wait_until 60 docker exec "$1" docker version || { docker logs "$1"; exit 1; }
}

# The image under test, built in the background while the daemons start (image_ready waits for it).
# KONTAINERS_TEST_PREBUILT=1: $IMG is already built (scripts/test.sh all builds it once for every suite).
image_build() {
  if [ -n "${KONTAINERS_TEST_PREBUILT:-}" ]; then return; fi
  docker build -q -t "$IMG" . >/dev/null &
  BUILD_PID=$!
}
image_ready() {
  if [ -n "$BUILD_PID" ]; then
    wait "$BUILD_PID" || { echo "the image did not build"; exit 1; }
    BUILD_PID=
  fi
  docker image inspect "$IMG" >/dev/null 2>&1 || docker build -q -t "$IMG" . >/dev/null
}
# Pulls an image in the background, unless it is here already (a :latest one always); pulls_done
# waits for them. A docker run of the image meanwhile joins the pull.
pull_bg() {
  case $1 in *:latest) ;; *) if docker image inspect "$1" >/dev/null 2>&1; then return; fi ;; esac
  docker pull -q "$1" >/dev/null 2>&1 &
  PULL_PIDS="$PULL_PIDS $!"
}
pulls_done() {
  [ -z "$PULL_PIDS" ] || wait $PULL_PIDS || true
  PULL_PIDS=
}

bun_run() {
  docker run --rm --network "$NET" \
    -v "$CACHE":/cache -e BUN_INSTALL_CACHE_DIR=/cache/bun \
    -v "$PWD":/app -w /app "$@"
}
# Install and typecheck, unless the caller has (scripts/test.sh all does them once for every suite).
prepare() {
  if [ -n "${KONTAINERS_TEST_PREPARED:-}" ]; then return; fi
  bun_run "$BUN_IMAGE" sh -c 'bun install --frozen-lockfile && ./node_modules/.bin/tsc --noEmit'
}

docker network create --internal=false "$NET" >/dev/null

# Every suite at once, each a run of this script of its own. Longest first, so the short ones fill
# in around them when JOBS is less than the number of suites.
if [ "$SUITE" = all ]; then
  LOGS=.scratch/test-logs
  rm -rf "$LOGS" && mkdir -p "$LOGS"
  SUITES=${SUITES:-api copies e2e renewal proxy image compose unit}
  prepare
  image_build
  image_ready
  echo "$(echo $SUITES | wc -w | tr -d ' ') suites, ${JOBS:-all} at a time; logs in $LOGS/"
  t0=$(date +%s)
  export KONTAINERS_TEST_PREPARED=1 KONTAINERS_TEST_PREBUILT=1 TEST_IMAGE="$IMG"
  # shellcheck disable=SC2016
  printf '%s\n' $SUITES | xargs -P "${JOBS:-0}" -I{} sh -c '
    s=$(date +%s); rc=0; scripts/test.sh "$1" > "$2/$1.log" 2>&1 || rc=$?
    echo "$rc" > "$2/$1.rc"
    if [ "$rc" = 0 ]; then r=passed; else r="FAILED (exit $rc)"; fi
    echo "  $1: $r in $(($(date +%s) - s)) s"' sh {} "$LOGS" || true
  failed=
  for s in $SUITES; do [ "$(cat "$LOGS/$s.rc" 2>/dev/null)" = 0 ] || failed="$failed $s"; done
  for s in $failed; do echo "--- $s: the end of $LOGS/$s.log"; tail -40 "$LOGS/$s.log"; done
  if [ -n "$failed" ]; then echo "failed:$failed ($(($(date +%s) - t0)) s)"; exit 1; fi
  echo "all suites passed in $(($(date +%s) - t0)) s"
  exit 0
fi

# The slow parts start first and run side by side: the daemons boot, the image builds and the
# images the suite needs are pulled while bun installs and typechecks.
if [ "$SUITE" != unit ]; then dind_start "$DIND" dind "$SOCKVOL"; fi
if [ "$SUITE" = api ]; then
  k=2; while [ $k -le "$API_WORKERS" ]; do dind_start "$DIND-$k" "dind-$k"; k=$((k + 1)); done
fi
case $SUITE in image|e2e|proxy|renewal|compose|screenshots) image_build ;; esac
case $SUITE in image|e2e) pull_bg "$SOCKPROXY_IMAGE" ;; esac
case $SUITE in e2e|screenshots) pull_bg "$PWIMG" ;; esac
case $SUITE in proxy|renewal|screenshots) pull_bg "$PEBBLE"; pull_bg "$CHALL" ;; esac
prepare

if [ "$SUITE" = unit ]; then
  # A worker per CPU, each file in a process of its own.
  bun_run "$BUN_IMAGE" bun test --parallel tests/unit
fi

for d in $DINDS; do dind_wait "$d"; done

if [ "$SUITE" = api ]; then
  # One daemon per worker; tests/api/helpers.ts picks the worker's own from the list.
  hosts=tcp://dind:2375
  k=2; while [ $k -le "$API_WORKERS" ]; do hosts="$hosts,tcp://dind-$k:2375"; k=$((k + 1)); done
  # The slowest files first, from tests/api/timings.json (API_UPDATE_TIMINGS=1 rewrites it from this run).
  parallel=; [ "$API_WORKERS" -le 1 ] || parallel="--parallel=$API_WORKERS --timings=tests/api/timings.json${API_UPDATE_TIMINGS:+ --update-timings}"
  bun_run -e KONTAINERS_TEST_DOCKER_HOST="$hosts" "$BUN_IMAGE" bun test --timeout 120000 $parallel ${API_FILES:-tests/api}
fi
if [ "$SUITE" = copies ]; then
  docker exec "$DIND" docker info --format '{{.DriverStatus}}' | grep -q containerd || { echo 'copies: the test daemon does not use the containerd image store'; exit 1; }
  bun_run -e KONTAINERS_TEST_DOCKER_HOST=tcp://dind:2375 "$BUN_IMAGE" bun test --timeout 120000 tests/api/copy.test.ts
fi

# A fresh app container from the image, Docker API through the socket proxy as in compose.yaml.
# No -p: test containers join the app's network namespace and use 127.0.0.1. Sets TOKEN.
# $1: more docker run options for the app container.
app_token() { docker logs "$APP" 2>&1 | grep -q 'setup token'; }
start_app() {
  image_ready
  if ! docker inspect "$SOCKPROXY" >/dev/null 2>&1; then
    # The proxy reads dind's socket from the shared volume.
    docker run -d --name "$SOCKPROXY" --network "$NET" --network-alias docker-proxy \
      -v "$SOCKVOL":/var/run -e CONTAINERS=1 -e IMAGES=1 -e NETWORKS=1 -e VOLUMES=1 -e POST=1 \
      -e ALLOW_START=1 -e ALLOW_STOP=1 -e ALLOW_RESTARTS=1 -e DISTRIBUTION=1 "$SOCKPROXY_IMAGE" >/dev/null
  fi
  docker rm -f "$APP" >/dev/null 2>&1 || true
  docker run -d --name "$APP" --network "$NET" -e DOCKER_HOST=tcp://docker-proxy:2375 ${1:-} "$IMG" >/dev/null
  wait_until 30 app_token || { docker logs "$APP"; exit 1; }
  TOKEN=$(docker logs "$APP" 2>&1 | sed -n 's/.*setup token: \([^ ]*\).*/\1/p' | head -1)
}

if [ "$SUITE" = image ]; then
  start_app
  [ "$(docker exec "$APP" id -u)" != 0 ] || { echo "image runs as root"; exit 1; }
  docker run --rm --network "container:$APP" -v "$CACHE":/cache -v "$PWD":/app -w /app \
    -e KONTAINERS_TEST_URL=http://127.0.0.1:8080 -e KONTAINERS_TEST_SETUP_TOKEN="$TOKEN" \
    -e KONTAINERS_TEST_SOCKET_PROXY=tcp://docker-proxy:2375 \
    "$BUN_IMAGE" bun test --timeout 120000 tests/image
  # The same image with a data volume that fills up: 1 MB of tmpfs, owned by the image's user.
  # History off: its small writes can fit where an activity entry does not, and let SQLite reuse
  # its log, so whether the volume is full at a given step would depend on timing.
  start_app "--tmpfs /data:rw,size=1m,mode=0700,uid=$(docker run --rm --entrypoint id "$IMG" -u) -e KONTAINERS_HISTORY_DAYS=0"
  docker run --rm --network "container:$APP" -v "$CACHE":/cache -v "$PWD":/app -w /app \
    -e KONTAINERS_TEST_URL=http://127.0.0.1:8080 -e KONTAINERS_TEST_SETUP_TOKEN="$TOKEN" \
    "$BUN_IMAGE" bun test --timeout 180000 tests/diskfull
fi

if [ "$SUITE" = e2e ]; then
  start_app
  pulls_done
  docker run --rm --network "container:$APP" --shm-size=1g -v "$PWD":/app -w /app \
    -e KONTAINERS_TEST_URL=http://127.0.0.1:8080 -e KONTAINERS_TEST_SETUP_TOKEN="$TOKEN" \
    "$PWIMG" ./node_modules/.bin/playwright test
fi

# Pebble (a test ACME server) and the kontainers it issues certificates for, inside dind. Everything
# below runs inside dind, so kontainers manages the same daemon its targets run on, as on a real
# host. D runs a docker command against the dind daemon.
D() { docker exec -i "$DIND" docker "$@"; }

# Starts Pebble, a DNS stub that points every name at kontainers, and kontainers with the proxy on.
# Sets KIP (kontainers' address on the test network) and TOKEN.
#   ACME_VALIDITY  lifetime in seconds of Pebble's default-profile certificates (default: its own, 90 days)
#   ACME_ENV       extra "-e NAME=value" options for kontainers
kontainers_token() { D logs kontainers 2>&1 | grep -q 'setup token'; }
acme_stack() {
  image_ready
  pulls_done
  docker image inspect "$PEBBLE" >/dev/null 2>&1 || docker pull -q "$PEBBLE" >/dev/null
  docker image inspect "$CHALL" >/dev/null 2>&1 || docker pull -q "$CHALL" >/dev/null
  docker save "$IMG" "$PEBBLE" "$CHALL" | D load -q >/dev/null
  [ "$IMG" = kontainers:test ] || D tag "$IMG" kontainers:test
  [ -z "${KIMG:-}" ] || D tag kontainers:test "$KIMG"

  D network create kt >/dev/null
  docker exec "$DIND" mkdir -p /work
  t=$(D create "$PEBBLE")
  D cp "$t:/test/certs/pebble.minica.pem" - | docker exec -i "$DIND" tar -x -C /tmp
  D cp "$t:/test/config/pebble-config.json" - | docker exec -i "$DIND" tar -x -C /work
  D rm "$t" >/dev/null
  if [ -n "${ACME_VALIDITY:-}" ]; then
    # Every profile, not only "default": Pebble issued the "shortlived" profile's lifetime when an
    # order named no profile, so setting one profile is not enough.
    docker exec "$DIND" sed -i "s/\"validityPeriod\": [0-9]*/\"validityPeriod\": $ACME_VALIDITY/g" /work/pebble-config.json
    [ "$(docker exec "$DIND" grep -c "\"validityPeriod\": $ACME_VALIDITY\$" /work/pebble-config.json)" = "$(docker exec "$DIND" grep -c validityPeriod /work/pebble-config.json)" ] \
      || { echo "could not set Pebble validity"; exit 1; }
  fi
  GID=$(docker exec "$DIND" stat -c %g /var/run/docker.sock)
  D create --name kontainers --network kt --group-add "$GID" \
    -v /var/run/docker.sock:/var/run/docker.sock -v kdata:/data \
    -e DOCKER_HOST=unix:///var/run/docker.sock -e KONTAINERS_PROXY=1 \
    -e KONTAINERS_HTTP_PORT=5002 -e KONTAINERS_HTTPS_PORT=5001 \
    -e KONTAINERS_ACME_CA=https://pebble:14000/dir -e KONTAINERS_ACME_CA_ROOT=/etc/pebble-ca.pem \
    -e KONTAINERS_ACME_EMAIL=ci@kontainers-ci.dev -e KONTAINERS_PROXY_RECONCILE_MS=2000 ${ACME_ENV:-} "${KIMG:-kontainers:test}" >/dev/null
  docker exec "$DIND" chmod 644 /tmp/pebble.minica.pem
  D cp /tmp/pebble.minica.pem kontainers:/etc/pebble-ca.pem
  D start kontainers >/dev/null
  KIP=$(D inspect -f '{{(index .NetworkSettings.Networks "kt").IPAddress}}' kontainers)
  # Every DNS name resolves to kontainers, so Pebble's HTTP-01 / TLS-ALPN checks reach Caddy.
  D run -d --name challtestsrv --network kt "$CHALL" -defaultIPv4 "$KIP" -defaultIPv6 "" \
    -http01 "" -https01 "" -tlsalpn01 "" -doh "" -dnsserver :8053 -management :8055 >/dev/null
  D run -d --name pebble --network kt -e PEBBLE_VA_NOSLEEP=1 \
    -v /work/pebble-config.json:/test/config/pebble-config.json:ro "$PEBBLE" \
    -config test/config/pebble-config.json -dnsserver challtestsrv:8053 >/dev/null
  wait_until 30 kontainers_token || { D logs kontainers; exit 1; }
  TOKEN=$(D logs kontainers 2>&1 | sed -n 's/.*setup token: \([^ ]*\).*/\1/p' | head -1)

  docker cp tests "$DIND:/work/tests"
  docker exec "$DIND" cp /tmp/pebble.minica.pem /work/pebble-ca.pem
}

# Runs one suite's tests against the stack from acme_stack.
#   $1  test directory   $2  --add-host options for the names the suite uses
acme_driver() {
  # The driver runs as root with the dind socket so it can restart kontainers mid-test.
  set +e
  D run --rm --name driver --network kt --user root -v /var/run/docker.sock:/var/run/docker.sock -v /work:/app -w /app \
    $2 \
    -e KONTAINERS_TEST_URL="http://$KIP:8080" -e KONTAINERS_TEST_SETUP_TOKEN="$TOKEN" \
    -e KONTAINERS_TEST_PEBBLE_MGMT=https://pebble:15000 -e KONTAINERS_TEST_PEBBLE_CA=/app/pebble-ca.pem \
    -e KONTAINERS_TEST_CERT_VALIDITY="${ACME_VALIDITY:-7776000}" \
    --entrypoint bun kontainers:test test --timeout 180000 "$1"
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    echo "--- certificates in kontainers storage"
    D exec kontainers sh -c 'for f in $(find /data/caddy -name "*.crt"); do echo "$f: $(grep -c BEGIN "$f") certificate(s)"; done' || true
    echo "--- pebble roots"
    D run --rm --network kt -v /work:/w --entrypoint bun kontainers:test -e '
      const { X509Certificate } = require("crypto"); const ca = require("fs").readFileSync("/w/pebble-ca.pem", "utf8");
      for (const p of ["roots/0", "intermediates/0"]) { const t = await (await fetch("https://pebble:15000/" + p, { tls: { ca } })).text(); const c = new X509Certificate(t); console.log(p, "subject:", c.subject.replace(/\n/g, ", "), "| issuer:", c.issuer.replace(/\n/g, ", ")); }' || true
    echo "--- kontainers log"; D logs kontainers 2>&1 | tail -60 | cut -c1-400; echo "--- pebble log"; D logs pebble 2>&1 | tail -20 | cut -c1-300; exit $rc; fi
}

if [ "$SUITE" = proxy ]; then
  acme_stack
  acme_driver tests/proxy "--add-host app.test:$KIP --add-host plain.test:$KIP --add-host nothing.test:$KIP"
fi

# Certificates last 90 seconds and Caddy checks every 10 seconds. Caddy renews when a third of the
# lifetime is left, so a renewal is due about every 60 seconds.
if [ "$SUITE" = renewal ]; then
  ACME_VALIDITY=90 ACME_ENV="-e KONTAINERS_ACME_RENEW_CHECK=10" acme_stack
  acme_driver tests/renewal "--add-host renew.test:$KIP"
fi

C() { docker exec -w /compose "$DIND" docker compose "$@"; }
compose_token() { C logs kontainers 2>&1 | grep -q 'setup token'; }
compose_ready() { docker exec "$DIND" wget -qO- http://127.0.0.1:8080/readyz 2>/dev/null | grep -q ready; }
if [ "$SUITE" = compose ]; then
  # The README's compose instructions, verbatim, inside dind (so "127.0.0.1" is dind's loopback).
  image_ready
  docker save "$IMG" | docker exec -i "$DIND" docker load -q >/dev/null
  # Under the tag compose.yaml names, so compose runs this build instead of pulling.
  docker exec "$DIND" docker tag "$IMG" "$(sed -n 's/^ *image: *\(ataiva\/kontainers:[^ ]*\).*/\1/p' compose.yaml | head -1)"
  docker exec "$DIND" mkdir -p /compose
  docker cp compose.yaml "$DIND:/compose/compose.yaml"
  C up -d --quiet-pull 2>&1 | tail -3
  wait_until 30 compose_token || { C logs; exit 1; }
  wait_until 30 compose_ready || { echo "readyz never passed"; C logs; exit 1; }
  [ "$(C port kontainers 8080)" = 127.0.0.1:8080 ] || { echo "compose publishes $(C port kontainers 8080), expected 127.0.0.1:8080"; exit 1; }
  docker exec "$DIND" wget -qO- http://127.0.0.1:8080/setup | grep -q 'First-run setup' || { echo "setup page missing"; exit 1; }
  # The socket proxy is on an internal network with no published port.
  [ -z "$(C port docker-proxy 2375 2>/dev/null || true)" ] || { echo "docker-proxy port is published"; exit 1; }
  echo "compose: setup token printed, /readyz ok through docker-socket-proxy, only 127.0.0.1:8080 published"
  C down -v >/dev/null 2>&1
fi

# Not part of "all": regenerates docs/screenshots/*.png from a realistic host (a compose stack, a
# container created in kontainers, proxy rules with Pebble certificates) and measures the image.
if [ "$SUITE" = screenshots ]; then
  # Under its release name, as a reader would see it on their own host.
  KIMG="ataiva/kontainers:$(sed -n 's/.*"version": "\(.*\)".*/\1/p' package.json)" acme_stack
  docker image inspect "$PWIMG" >/dev/null 2>&1 || docker pull -q "$PWIMG" >/dev/null
  docker exec "$DIND" mkdir -p /work/shots-src
  docker cp scripts/screenshots/. "$DIND:/work/shots-src/"
  # An older build under the current tag, as on a host that pulled nginx:1.27-alpine when 1.27.0
  # was the newest: the update check then has something real to find.
  D pull -q nginx:1.27.0-alpine >/dev/null && D tag nginx:1.27.0-alpine nginx:1.27-alpine
  docker exec -w /work/shots-src "$DIND" docker compose -f demo-compose.yaml up -d --quiet-pull 2>&1 | tail -1
  # The browser runs on the outer Docker in dind's network namespace, so it is not one of the
  # containers on the host it photographs. Its npm install lives in .scratch.
  mkdir -p .scratch/shots-run docs/screenshots
  cp scripts/screenshots/shots.mjs .scratch/shots-run/
  browse() {
    docker run --rm --network "container:$DIND" -v "$PWD/.scratch/shots-run":/run -v "$PWD/docs/screenshots":/out -w /run \
      -e URL="http://$KIP:8080" -e TOKEN="$TOKEN" -e OUT=/out -e PHASE="$1" "$PWIMG" \
      sh -c '[ -d node_modules/playwright ] || npm i --silent --no-audit --no-fund playwright@1.65.1 >/dev/null; node shots.mjs'
  }
  browse setup
  # The test ACME server and its DNS stub are only needed to issue the certificates.
  D rm -f pebble challtestsrv >/dev/null
  browse shots
  ls -l docs/screenshots

  echo "--- measurements ($(uname -m) host, Docker $(docker version -f '{{.Server.Version}}'), $(docker info -f '{{.NCPU}} CPUs, {{.MemTotal}} bytes'))"
  echo "image size (uncompressed, docker image inspect): $(docker image inspect "$IMG" -f '{{.Size}}') bytes"
  sleep 30
  echo "idle memory with Caddy and 2 HTTPS rules, $(docker exec "$DIND" docker ps -q | wc -l | tr -d ' ') containers on the host (docker stats, after 30 s idle):"
  docker exec "$DIND" docker stats --no-stream --format '  {{.Name}} {{.MemUsage}} CPU {{.CPUPerc}}'
  # Startup: from docker start to the first 200 from /healthz, proxy off, five runs, timed inside
  # dind with /proc/uptime (10 ms resolution) so host round trips are not counted.
  D create --name kstart --network kt kontainers:test >/dev/null
  docker exec "$DIND" sh -c '
    up() { cut -d" " -f1 /proc/uptime; }
    for n in 1 2 3 4 5; do
      t0=$(up); docker start kstart >/dev/null
      ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"kt\").IPAddress}}" kstart)
      until wget -qO- "http://$ip:8080/healthz" >/dev/null 2>&1; do :; done
      echo "  start $n: $(awk -v a="$t0" -v b="$(up)" "BEGIN { printf \"%d\", (b - a) * 1000 }") ms"
      docker stop -t 2 kstart >/dev/null
    done'
  D rm -f kstart >/dev/null
  docker exec -w /work/shots-src "$DIND" docker compose -f demo-compose.yaml down -v >/dev/null 2>&1
fi
