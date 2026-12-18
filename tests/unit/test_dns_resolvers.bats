#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Tests for the DoH resolver selection in network.sh.
#
# Regression guard: measure_dns_detailed() reports one column per resolver
# (8.8.8.8, 1.1.1.1). Each column must come from the resolver it is named
# after. Before the resolver argument existed, both columns came from
# dns.google, because measure_dns_doh() always tried it first.

load '../helpers'

setup() {
    setup_test_env

    # PATH stub rather than a bash function: measure_dns_doh() runs
    # `timeout curl`, and timeout execs the binary, bypassing functions.
    export STUB_BIN="${TMPROOT}/stub-bin"
    mkdir -p "$STUB_BIN"
    export PATH="${STUB_BIN}:${PATH}"
    export CURL_CALLS="${TMPROOT}/curl-calls"
    : > "$CURL_CALLS"

    # Records the DoH host of every call. dns.google answers in 10 ms,
    # cloudflare-dns.com in 30 ms; STUB_CURL_FAIL_HOST makes one host fail.
    cat > "${STUB_BIN}/curl" << 'STUB'
#!/bin/bash
url="${*: -1}"
host="${url#https://}"
host="${host%%/*}"
echo "$host" >> "$CURL_CALLS"
[[ "$host" == "${STUB_CURL_FAIL_HOST:-}" ]] && exit 22
case "$host" in
    dns.google)         t=0.010 ;;
    cloudflare-dns.com) t=0.030 ;;
    *)                  exit 6 ;;
esac
printf '{"Status":0,"Answer":[{"data":"192.0.2.1"}]}\nTIME_TOTAL=%s\n' "$t"
STUB
    chmod +x "${STUB_BIN}/curl"

    # shellcheck source=/dev/null
    source "${SRC_DIR}/lib/common.sh"
    # shellcheck source=/dev/null
    source "${SRC_DIR}/lib/network.sh"

    get_interface_ip() { echo "192.0.2.10"; }
}

teardown() {
    teardown_test_env
}

@test "measure_dns_doh without resolver keeps the dns.google first order" {
    run measure_dns_doh eth0 example.org
    [ "$status" -eq 0 ]
    [ "$output" = "10" ]
    [ "$(cat "$CURL_CALLS")" = "dns.google" ]
}

@test "measure_dns_doh without resolver falls back to cloudflare" {
    export STUB_CURL_FAIL_HOST=dns.google
    run measure_dns_doh eth0 example.org
    [ "$status" -eq 0 ]
    [ "$output" = "30" ]
}

@test "measure_dns_doh 1.1.1.1 queries only cloudflare-dns.com" {
    run measure_dns_doh eth0 example.org 1.1.1.1
    [ "$status" -eq 0 ]
    [ "$output" = "30" ]
    [ "$(cat "$CURL_CALLS")" = "cloudflare-dns.com" ]
}

@test "measure_dns_doh 8.8.8.8 does not fall back when dns.google fails" {
    export STUB_CURL_FAIL_HOST=dns.google
    run measure_dns_doh eth0 example.org 8.8.8.8
    [ "$status" -eq 1 ]
    [ "$output" = "999" ]
    [ "$(cat "$CURL_CALLS")" = "dns.google" ]
}

@test "measure_dns_doh rejects an unknown resolver" {
    run measure_dns_doh eth0 example.org 9.9.9.9
    [ "$status" -eq 1 ]
    # run captures stderr too: the ERROR line comes first, the result last.
    [ "${lines[-1]}" = "999" ]
    [[ "$output" == *"Unknown DoH resolver '9.9.9.9'"* ]]
    [ ! -s "$CURL_CALLS" ]
}

@test "measure_dns_detailed reports each resolver from its own endpoint" {
    run measure_dns_detailed eth0 example.org
    [ "$status" -eq 0 ]
    google=$(printf '%s' "$output" | jq -r '.resolvers[] | select(.resolver == "8.8.8.8") | .avg_time_ms')
    cloudflare=$(printf '%s' "$output" | jq -r '.resolvers[] | select(.resolver == "1.1.1.1") | .avg_time_ms')
    [ "$google" = "10" ]
    [ "$cloudflare" = "30" ]
    [ "$(grep -c '^dns.google$' "$CURL_CALLS")" -eq 2 ]
    [ "$(grep -c '^cloudflare-dns.com$' "$CURL_CALLS")" -eq 2 ]
}
