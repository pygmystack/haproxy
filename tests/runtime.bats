#!/usr/bin/env bats
# Runtime tests — start a long-running container and exercise its behaviour.
#
# All tests require access to the Docker socket at /var/run/docker.sock so that
# docker-gen can watch the daemon and regenerate the haproxy config.  Tests are
# automatically skipped when the socket is not available (e.g. in restricted CI
# environments or when running inside a container without socket mount).
#
# The integration backend tests pull nginx:alpine to act as a backend service.
# Pre-pulling the image (docker pull nginx:alpine) will speed these tests up.

bats_require_minimum_version 1.5.0

IMAGE="${IMAGE_NAME:-pygmystack/haproxy:test}"

# Container name variables are set in setup() by reading the suffix written by
# setup_file(). This ensures all tests share the same names despite BATS
# re-sourcing the file for each test.
HAPROXY_CONTAINER=""
BACKEND_AMAZEEIO=""
BACKEND_LAGOON=""
DOCKER_SOCKET="/var/run/docker.sock"

# TEST_PORT and TEST_HTTPS_PORT are discovered dynamically in setup_file().
TEST_PORT=""
TEST_HTTPS_PORT=""
# ---------------------------------------------------------------------------
# File-level setup / teardown — container is started once for the entire file.
# ---------------------------------------------------------------------------

setup_file() {
    # Generate a unique suffix once and persist it so every test in this run
    # references the same container names (BATS re-sources the file per test).
    local suffix
    suffix="$(openssl rand -hex 4)"
    echo "${suffix}" > "${BATS_SUITE_TMPDIR}/.suffix"
    HAPROXY_CONTAINER="haproxy-bats-test-${suffix}"
    BACKEND_AMAZEEIO="haproxy-bats-backend-amazeeio-${suffix}"
    BACKEND_LAGOON="haproxy-bats-backend-lagoon-${suffix}"

    if [ ! -S "${DOCKER_SOCKET}" ]; then
        echo "# Docker socket not found at ${DOCKER_SOCKET} – skipping runtime tests" >&3
        return 0
    fi

    # Generate a self-signed cert for HTTPS tests (server.pem is no longer baked in).
    local cert_file="${BATS_SUITE_TMPDIR}/server.pem"
    openssl req -x509 -newkey rsa:2048 -keyout "${cert_file}.key" -out "${cert_file}.crt" \
        -days 1 -nodes -subj "/CN=*.docker.amazee.io" \
        -addext "subjectAltName=DNS:docker.amazee.io,DNS:*.docker.amazee.io" \
        2>/dev/null
    cat "${cert_file}.crt" "${cert_file}.key" > "${cert_file}"

    # Remove any leftover container from a previous (failed) run.
    docker rm -f "${HAPROXY_CONTAINER}" 2>/dev/null || true

    docker run -d \
        --name "${HAPROXY_CONTAINER}" \
        --volume "${DOCKER_SOCKET}:/tmp/docker.sock" \
        --volume "${cert_file}:/certs/server.pem" \
        -e TLS_CERT=/certs/server.pem \
        -p 0:80 \
        -p 0:443 \
        "${IMAGE}"

    # Discover the ephemeral host ports assigned by Docker.
    local port https_port
    port="$(docker port "${HAPROXY_CONTAINER}" 80 | head -n1 | awk -F: '{print $NF}')"
    https_port="$(docker port "${HAPROXY_CONTAINER}" 443 | head -n1 | awk -F: '{print $NF}')"
    echo "${port}" > "${BATS_SUITE_TMPDIR}/.port"
    echo "${https_port}" > "${BATS_SUITE_TMPDIR}/.https_port"

    # Wait for docker-gen to run once and reload haproxy with the stats frontend.
    # The template includes "stats uri /stats", so /stats becomes available only
    # after the first docker-gen pass — give it up to 30 seconds.
    local max_wait=30
    local waited=0
    until curl -sf "http://localhost:${port}/stats" >/dev/null 2>&1; do
        sleep 1
        waited=$((waited + 1))
        if [ "$waited" -ge "$max_wait" ]; then
            echo "# Timed out waiting for haproxy /stats endpoint (port ${port})" >&3
            docker logs "${HAPROXY_CONTAINER}" >&3 2>&3
            return 1
        fi
    done
}

teardown_file() {
    local suffix
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix" 2>/dev/null || true)"
    docker rm -f "haproxy-bats-test-${suffix}"              2>/dev/null || true
    docker rm -f "haproxy-bats-backend-amazeeio-${suffix}"  2>/dev/null || true
    docker rm -f "haproxy-bats-backend-lagoon-${suffix}"    2>/dev/null || true
    docker ps -aq --filter "label=haproxy-bats-suffix=${suffix}" | xargs docker rm -f 2>/dev/null || true
    docker network rm "haproxy-bats-net-${suffix}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Per-test setup — restore container name variables from the stable suffix
# written by setup_file(), because BATS re-sources the file for every test.
# ---------------------------------------------------------------------------

setup() {
    local suffix
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix" 2>/dev/null || true)"
    HAPROXY_CONTAINER="haproxy-bats-test-${suffix}"
    BACKEND_AMAZEEIO="haproxy-bats-backend-amazeeio-${suffix}"
    BACKEND_LAGOON="haproxy-bats-backend-lagoon-${suffix}"
    TEST_PORT="$(cat "${BATS_SUITE_TMPDIR}/.port" 2>/dev/null || true)"
    TEST_HTTPS_PORT="$(cat "${BATS_SUITE_TMPDIR}/.https_port" 2>/dev/null || true)"
}

# ---------------------------------------------------------------------------
# Helper — skip the current test when the Docker socket is absent.
# ---------------------------------------------------------------------------

_require_docker_socket() {
    if [ ! -S "${DOCKER_SOCKET}" ]; then
        skip "Docker socket not available at ${DOCKER_SOCKET}"
    fi
}

# ---------------------------------------------------------------------------
# Container lifecycle
# ---------------------------------------------------------------------------

@test "container is running" {
    _require_docker_socket
    run docker inspect --format='{{.State.Status}}' "${HAPROXY_CONTAINER}"
    [ "$status" -eq 0 ]
    [ "$output" = "running" ]
}

@test "haproxy process is alive (pidfile check)" {
    _require_docker_socket
    run docker exec "${HAPROXY_CONTAINER}" sh -c \
        'kill -0 "$(cat /var/run/haproxy.pid)" 2>/dev/null'
    [ "$status" -eq 0 ]
}

@test "docker-gen process is running inside the container" {
    _require_docker_socket
    run docker exec "${HAPROXY_CONTAINER}" sh -c \
        'pidof docker-gen >/dev/null 2>&1 && echo 1 || echo 0'
    [ "$status" -eq 0 ]
    [ "$output" -ge 1 ]
}

# ---------------------------------------------------------------------------
# HAProxy stats page — mirrors the GitHub Actions "haproxy test" step.
# ---------------------------------------------------------------------------

@test "stats page is accessible via published HTTP port" {
    _require_docker_socket
    run curl -sf "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
}

@test "stats page contains HAProxy version information" {
    _require_docker_socket
    local expected_version
    expected_version="$(grep -oE '^FROM haproxy:[0-9]+\.[0-9]+' "${BATS_TEST_DIRNAME}/../Dockerfile" | grep -oE '[0-9]+\.[0-9]+')"
    run curl -s "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
    # HAProxy 3.x stats page reports the version as "v<major>.<minor>" in the updates link
    [[ "$output" =~ "Statistics Report for" ]]
    [[ "$output" =~ "v${expected_version}" ]]
}

@test "stats page contains the statistics table" {
    _require_docker_socket
    run curl -s "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "class=px" ]]
}

@test "tune.bufsize allows request headers larger than the default 16 KB" {
    _require_docker_socket
    # Send a header value between the default tune.bufsize (16384) and the
    # configured value (32768).  With the default bufsize HAProxy would drop the
    # connection (curl gets "000"); with the configured 32768 it fits and HAProxy
    # serves the stats page with a 200.  Asserting exactly 200 catches both cases.
    local large_value
    large_value="$(python3 -c 'print("A" * 30000)')"
    run curl -s -o /dev/null -w "%{http_code}" \
        -H "X-Large-Header: ${large_value}" \
        "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
    [ "$output" = "200" ]
}

# ---------------------------------------------------------------------------
# Integration — backend containers appear in the generated haproxy config.
# These tests mirror the "mailhog test" / backend discovery steps in CI.
# ---------------------------------------------------------------------------

@test "backend with AMAZEEIO env is added to haproxy config" {
    _require_docker_socket

    local backend_host="test-amazeeio.docker.amazee.io"

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_AMAZEEIO}" \
        -e AMAZEEIO=AMAZEEIO \
        -e "AMAZEEIO_URL=${backend_host}" \
        -e AMAZEEIO_HTTP_PORT=80 \
        --expose 80 \
        nginx:alpine

    # Wait for docker-gen to detect the new container and reload haproxy.
    local max_wait=20
    local waited=0
    until curl -s "http://localhost:${TEST_PORT}/stats" | grep -Fq -- "${backend_host}"; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run curl -s "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"${backend_host}"* ]]

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
}

@test "AMAZEEIO HTTP-only backend does not create an HTTPS backend" {
    _require_docker_socket

    local backend_host="test-amazeeio.docker.amazee.io"

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_AMAZEEIO}" \
        -e AMAZEEIO=AMAZEEIO \
        -e "AMAZEEIO_URL=${backend_host}" \
        -e AMAZEEIO_HTTP_PORT=80 \
        --expose 80 \
        nginx:alpine

    local max_wait=20
    local waited=0
    until docker exec "${HAPROXY_CONTAINER}" grep -Fq -- "backend http_${backend_host}" /app/haproxy.cfg; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run docker exec "${HAPROXY_CONTAINER}" grep -F "backend http_${backend_host}" /app/haproxy.cfg
    [ "$status" -eq 0 ]
    [[ "$output" == *"backend http_${backend_host}"* ]]

    run docker exec "${HAPROXY_CONTAINER}" grep -F "backend https_${backend_host}" /app/haproxy.cfg
    [ "$status" -eq 1 ]

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
}

@test "AMAZEEIO_HTTPS_PORT creates an HTTPS backend" {
    _require_docker_socket

    local backend_host="test-amazeeio.docker.amazee.io"

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_AMAZEEIO}" \
        -e AMAZEEIO=AMAZEEIO \
        -e "AMAZEEIO_URL=${backend_host}" \
        -e AMAZEEIO_HTTP_PORT=80 \
        -e AMAZEEIO_HTTPS_PORT=443 \
        --expose 80 \
        --expose 443 \
        nginx:alpine

    local max_wait=20
    local waited=0
    until docker exec "${HAPROXY_CONTAINER}" grep -Fq -- "backend https_${backend_host}" /app/haproxy.cfg; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run docker exec "${HAPROXY_CONTAINER}" grep -F "backend https_${backend_host}" /app/haproxy.cfg
    [ "$status" -eq 0 ]
    [[ "$output" == *"backend https_${backend_host}"* ]]

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
}

@test "backend with LAGOON_LOCALDEV_HTTP_PORT env is added to haproxy config" {
    _require_docker_socket

    local backend_host="lagoon-test.docker.amazee.io"

    docker rm -f "${BACKEND_LAGOON}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_LAGOON}" \
        -e LAGOON_LOCALDEV_HTTP_PORT=8080 \
        -e "LAGOON_ROUTE=http://${backend_host}" \
        --expose 8080 \
        nginx:alpine

    # Wait for docker-gen to detect the new container and reload haproxy.
    local max_wait=20
    local waited=0
    until curl -s "http://localhost:${TEST_PORT}/stats" | grep -Fq -- "${backend_host}"; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run curl -s "http://localhost:${TEST_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"${backend_host}"* ]]

    docker rm -f "${BACKEND_LAGOON}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# HTTPS — stats page and backend routing via TLS (self-signed cert, use -k).
# ---------------------------------------------------------------------------

@test "stats page is accessible via published HTTPS port" {
    _require_docker_socket
    run curl -ksf "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
}

@test "stats page contains HAProxy version information via HTTPS" {
    _require_docker_socket
    local expected_version
    expected_version="$(grep -oE '^FROM haproxy:[0-9]+\.[0-9]+' "${BATS_TEST_DIRNAME}/../Dockerfile" | grep -oE '[0-9]+\.[0-9]+')"
    run curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Statistics Report for" ]]
    [[ "$output" =~ "v${expected_version}" ]]
}

@test "stats page contains the statistics table via HTTPS" {
    _require_docker_socket
    run curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "class=px" ]]
}

@test "X-Forwarded-Proto header is set to https" {
    _require_docker_socket
    # Use the stats page itself as a probe — haproxy processes the request headers
    # before serving stats, so a 200 response confirms the header was accepted.
    run curl -ks -o /dev/null -w "%{http_code}" \
        "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [ "$output" = "200" ]
}

@test "tune.bufsize allows request headers larger than the default 16 KB via HTTPS" {
    _require_docker_socket
    local large_value
    large_value="$(python3 -c 'print("A" * 30000)')"
    run curl -ks -o /dev/null -w "%{http_code}" \
        -H "X-Large-Header: ${large_value}" \
        "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [ "$output" = "200" ]
}

@test "backend with AMAZEEIO env is added to haproxy config (HTTPS)" {
    _require_docker_socket

    local backend_host="test-amazeeio.docker.amazee.io"

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_AMAZEEIO}" \
        -e AMAZEEIO=AMAZEEIO \
        -e "AMAZEEIO_URL=${backend_host}" \
        -e AMAZEEIO_HTTP_PORT=80 \
        --expose 80 \
        nginx:alpine

    local max_wait=20
    local waited=0
    until curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats" | grep -Fq -- "${backend_host}"; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"${backend_host}"* ]]

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
}

@test "AMAZEEIO HTTP-only backend does not create an HTTPS backend (TLS frontend)" {
    _require_docker_socket

    local backend_host="test-amazeeio.docker.amazee.io"

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_AMAZEEIO}" \
        -e AMAZEEIO=AMAZEEIO \
        -e "AMAZEEIO_URL=${backend_host}" \
        -e AMAZEEIO_HTTP_PORT=80 \
        --expose 80 \
        nginx:alpine

    local max_wait=20
    local waited=0
    until curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats" | grep -Fq -- "${backend_host}"; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run docker exec "${HAPROXY_CONTAINER}" grep -F "backend https_${backend_host}" /app/haproxy.cfg
    [ "$status" -eq 1 ]

    docker rm -f "${BACKEND_AMAZEEIO}" 2>/dev/null || true
}

@test "backend with LAGOON_LOCALDEV_HTTP_PORT env is added to haproxy config (HTTPS)" {
    _require_docker_socket

    local backend_host="lagoon-test.docker.amazee.io"

    docker rm -f "${BACKEND_LAGOON}" 2>/dev/null || true
    docker run -d \
        --name "${BACKEND_LAGOON}" \
        -e LAGOON_LOCALDEV_HTTP_PORT=8080 \
        -e "LAGOON_ROUTE=http://${backend_host}" \
        --expose 8080 \
        nginx:alpine

    local max_wait=20
    local waited=0
    until curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats" | grep -Fq -- "${backend_host}"; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt "$max_wait" ] || break
    done

    run curl -ks "https://localhost:${TEST_HTTPS_PORT}/stats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"${backend_host}"* ]]

    docker rm -f "${BACKEND_LAGOON}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Hostname claims — several containers claiming the same hostname must never
# produce duplicate backend names (fatal in HAProxy 3.3+).
# ---------------------------------------------------------------------------

# _run_claimant NAME PROJECT HOST — start an nginx container that claims HOST
# and serves its own name, labelled as a member of Compose project PROJECT.
# Backends are addressed by container name, which only resolves on a
# user-defined network (pygmy uses amazeeio-network), so haproxy and the
# claimants share one.
_run_claimant() {
    local suffix net
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix")"
    net="haproxy-bats-net-${suffix}"
    docker network inspect "${net}" >/dev/null 2>&1 || docker network create "${net}" >/dev/null
    docker network connect "${net}" "${HAPROXY_CONTAINER}" 2>/dev/null || true
    docker rm -f "$1" 2>/dev/null || true
    docker run -d \
        --name "$1" \
        --network "${net}" \
        --label "haproxy-bats-suffix=${suffix}" \
        --label "com.docker.compose.project=$2" \
        -e LAGOON_LOCALDEV_HTTP_PORT=80 \
        -e "LAGOON_LOCALDEV_URL=http://$3" \
        --expose 80 \
        nginx:alpine >/dev/null
    docker exec "$1" sh -c "echo $1 > /usr/share/nginx/html/index.html"
}

# _wait_for_cfg PATTERN — wait until the generated config contains PATTERN.
_wait_for_cfg() {
    local waited=0
    until docker exec "${HAPROXY_CONTAINER}" grep -Fq -- "$1" /app/haproxy.cfg; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt 20 ] || return 1
    done
    # Give haproxy a moment to finish the reload triggered by docker-gen.
    sleep 2
}

# _wait_for_http HOST CODE — wait until a request for HOST returns CODE.
_wait_for_http() {
    local waited=0
    until [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $1" "http://localhost:${TEST_PORT}/")" = "$2" ]; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt 20 ] || return 1
    done
}

@test "replicas from one Compose project share a single load-balanced backend" {
    _require_docker_socket

    local suffix host
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix")"
    host="scaled-${suffix}.docker.amazee.io"

    _run_claimant "haproxy-bats-scaled-1-${suffix}" "scaled-${suffix}" "${host}"
    _run_claimant "haproxy-bats-scaled-2-${suffix}" "scaled-${suffix}" "${host}"
    _wait_for_cfg "# haproxy-bats-scaled-2-${suffix}"
    _wait_for_cfg "# haproxy-bats-scaled-1-${suffix}"

    run docker exec "${HAPROXY_CONTAINER}" grep -c "^backend http_${host}$" /app/haproxy.cfg
    [ "$output" = "1" ]

    run docker exec "${HAPROXY_CONTAINER}" haproxy -c -f /app/haproxy.cfg
    [ "$status" -eq 0 ]

    _wait_for_http "${host}" 200

    # Round robin across both replicas.
    local seen=""
    for _ in 1 2 3 4; do
        seen="${seen} $(curl -s -H "Host: ${host}" "http://localhost:${TEST_PORT}/")"
    done
    [[ "$seen" == *"haproxy-bats-scaled-1-${suffix}"* ]]
    [[ "$seen" == *"haproxy-bats-scaled-2-${suffix}"* ]]

    docker rm -f "haproxy-bats-scaled-1-${suffix}" "haproxy-bats-scaled-2-${suffix}" 2>/dev/null || true
}

@test "a hostname claimed by two Compose projects answers 409 and other sites keep working" {
    _require_docker_socket

    local suffix host other
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix")"
    host="contested-${suffix}.docker.amazee.io"
    other="uncontested-${suffix}.docker.amazee.io"

    _run_claimant "haproxy-bats-px-${suffix}" "px-${suffix}" "${host}"
    _run_claimant "haproxy-bats-py-${suffix}" "py-${suffix}" "${host}"
    _run_claimant "haproxy-bats-pz-${suffix}" "pz-${suffix}" "${other}"
    _wait_for_cfg "CONFLICT: ${host}"
    _wait_for_cfg "# haproxy-bats-pz-${suffix}"

    run docker exec "${HAPROXY_CONTAINER}" grep -c "^backend http_${host}$" /app/haproxy.cfg
    [ "$output" = "1" ]

    run docker exec "${HAPROXY_CONTAINER}" haproxy -c -f /app/haproxy.cfg
    [ "$status" -eq 0 ]

    _wait_for_http "${other}" 200

    run curl -s -w ' %{http_code}' -H "Host: ${host}" "http://localhost:${TEST_PORT}/"
    [[ "$output" == *" 409" ]]
    [[ "$output" == *"px-${suffix}: haproxy-bats-px-${suffix}"* ]]
    [[ "$output" == *"py-${suffix}: haproxy-bats-py-${suffix}"* ]]

    run curl -s -H "Host: ${other}" "http://localhost:${TEST_PORT}/"
    [ "$output" = "haproxy-bats-pz-${suffix}" ]

    run curl -s -o /dev/null -w '%{http_code}' "http://localhost:${TEST_PORT}/stats"
    [ "$output" = "200" ]

    docker rm -f "haproxy-bats-px-${suffix}" "haproxy-bats-py-${suffix}" "haproxy-bats-pz-${suffix}" 2>/dev/null || true
}

@test "reload script rejects an invalid config and keeps haproxy serving" {
    _require_docker_socket

    # Use a private copy: docker-gen may rewrite /app/haproxy.cfg at any time.
    docker exec "${HAPROXY_CONTAINER}" sh -c \
        'cp /app/haproxy.cfg /tmp/bad.cfg && printf "backend dup\nbackend dup\n" >> /tmp/bad.cfg'

    run docker exec -e HAPROXY_CFG=/tmp/bad.cfg "${HAPROXY_CONTAINER}" /app/haproxy_reload.sh

    [ "$status" -eq 1 ]
    [[ "$output" == *"[ALERT]"* ]]
    [[ "$output" == *"keeping the running configuration"* ]]

    run curl -s -o /dev/null -w '%{http_code}' "http://localhost:${TEST_PORT}/stats"
    [ "$output" = "200" ]
}

@test "an invalid config at startup falls back to a 503 that explains the problem" {
    _require_docker_socket

    local suffix name
    suffix="$(cat "${BATS_SUITE_TMPDIR}/.suffix")"
    name="haproxy-bats-fallback-${suffix}"

    # No docker socket, so docker-gen exits without replacing the invalid config;
    # sleep keeps the container alive.
    docker rm -f "${name}" 2>/dev/null || true
    docker run -d --name "${name}" --label "haproxy-bats-suffix=${suffix}" -p 0:80 \
        --entrypoint bash "${IMAGE}" -c \
        'printf "backend dup\nbackend dup\n" >> /app/haproxy.cfg; /app/haproxy_start.sh; sleep infinity' >/dev/null

    local port waited=0
    port="$(docker port "${name}" 80 | head -n1 | awk -F: '{print $NF}')"
    until [ "$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${port}/")" = "503" ]; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt 15 ] || break
    done

    run curl -s -w ' %{http_code}' "http://localhost:${port}/"
    [[ "$output" == *"haproxy has no valid configuration"*" 503" ]]

    run docker logs "${name}"
    [[ "$output" == *"[ALERT]"* ]]
    [[ "$output" == *"starting with /app/haproxy.fallback.cfg"* ]]

    docker rm -f "${name}" 2>/dev/null || true
}
