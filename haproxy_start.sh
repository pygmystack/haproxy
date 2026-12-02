#!/bin/bash

# If TLS_CERT points to an existing file, copy it into place before docker-gen starts.
if [ -n "${TLS_CERT}" ]; then
    if [ -f "${TLS_CERT}" ]; then
        cp "${TLS_CERT}" /app/server.pem
        echo "TLS certificate loaded from ${TLS_CERT}"
    else
        echo "Warning: TLS_CERT is set but file '${TLS_CERT}' does not exist — HTTPS frontend will be disabled"
        rm -f /app/server.pem
    fi
fi

# /app/haproxy.cfg is the last generated config when the container restarts.
# If it is invalid, start on the fallback config so port 80 still answers.
if ! check_output="$(haproxy -c -f /app/haproxy.cfg 2>&1)"; then
    echo "${check_output}" | grep -E '^\[ALERT\]' >&2
    echo "haproxy_start: /app/haproxy.cfg is invalid, starting with /app/haproxy.fallback.cfg" >&2
    haproxy -f /app/haproxy.fallback.cfg
else
    haproxy -f /app/haproxy.cfg
fi

docker-gen -watch -only-exposed -notify-output -notify "/app/haproxy_reload.sh" /app/haproxy.tmpl /app/haproxy.cfg
