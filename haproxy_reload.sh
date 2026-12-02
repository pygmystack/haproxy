#!/bin/bash
# Validate before reloading so a bad config never replaces the running one, and
# print the [ALERT] lines so they reach `docker logs` (docker-gen -notify-output).
cfg="${HAPROXY_CFG:-/app/haproxy.cfg}"
if ! check_output="$(haproxy -c -f "${cfg}" 2>&1)"; then
    echo "${check_output}" | grep -E '^\[ALERT\]' >&2
    echo "haproxy_reload: ${cfg} is invalid, keeping the running configuration" >&2
    exit 1
fi
haproxy -f "${cfg}" -sf $(</var/run/haproxy.pid)
