#!/usr/bin/env bash
# tests/run_tests.sh - Comprehensive hermetic simulation & unit test suite for ssh-port.sh

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TARGET_SCRIPT="${SCRIPT_DIR}/ssh-port.sh"

PASS_COUNT=0
FAIL_COUNT=0
FAILED_TESTS=()

# ---------------------------------------------------------------------------
# Test Runner Helpers
# ---------------------------------------------------------------------------
assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="${3:-assertion failed}"
    if [[ "${expected}" != "${actual}" ]]; then
        printf '  [FAIL] %s\n    expected: %s\n    actual  : %s\n' "${msg}" "${expected}" "${actual}" >&2
        return 1
    fi
}

assert_file_exists() {
    local path="$1"
    local msg="${2:-expected file to exist: ${path}}"
    if [[ ! -e "${path}" ]]; then
        printf '  [FAIL] %s\n' "${msg}" >&2
        return 1
    fi
}

assert_file_not_exists() {
    local path="$1"
    local msg="${2:-expected file NOT to exist: ${path}}"
    if [[ -e "${path}" ]]; then
        printf '  [FAIL] %s\n' "${msg}" >&2
        return 1
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-expected output to contain ${needle}}"
    if [[ "${haystack}" != *"${needle}"* ]]; then
        printf '  [FAIL] %s\n    missing: %s\n' "${msg}" "${needle}" >&2
        return 1
    fi
}

assert_file_contains() {
    local file="$1"
    local pattern="$2"
    local msg="${3:-expected ${file} to match ${pattern}}"
    if ! grep -Eq -- "${pattern}" "${file}"; then
        printf '  [FAIL] %s\n    file content:\n' "${msg}" >&2
        cat "${file}" >&2
        return 1
    fi
}

assert_file_not_contains() {
    local file="$1"
    local pattern="$2"
    local msg="${3:-expected ${file} NOT to match ${pattern}}"
    if grep -Eq -- "${pattern}" "${file}"; then
        printf '  [FAIL] %s\n    file content:\n' "${msg}" >&2
        cat "${file}" >&2
        return 1
    fi
}

run_test() {
    local name="$1"
    local fn="$2"
    printf '==> Running: %s ... ' "${name}"
    local err_log
    err_log="$(mktemp "${TMPDIR:-/tmp}/ssh-port-test.XXXXXX")"
    if "${BASH}" "${SCRIPT_DIR}/tests/run_tests.sh" "${fn}" >"${err_log}" 2>&1; then
        printf 'PASS\n'
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'FAIL\n'
        sed 's/^/    | /' "${err_log}" >&2
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILED_TESTS+=("${name}")
    fi
    rm -f "${err_log}"
}

# ---------------------------------------------------------------------------
# Stateful Sandbox & Mock Binary Factory
# ---------------------------------------------------------------------------
setup_sandbox() {
    local sandbox="$1"
    mkdir -p \
        "${sandbox}/bin" \
        "${sandbox}/etc/ssh/sshd_config.d" \
        "${sandbox}/etc/systemd/system/ssh.socket.d" \
        "${sandbox}/etc/iptables" \
        "${sandbox}/run/systemd/system" \
        "${sandbox}/var/backups/ssh-port-setup" \
        "${sandbox}/var/log" \
        "${sandbox}/state"
    chmod 0700 "${sandbox}/var/backups/ssh-port-setup"

    cat > "${sandbox}/etc/os-release" <<'EOF'
ID=ubuntu
VERSION_ID="24.04"
PRETTY_NAME="Ubuntu 24.04 LTS"
EOF

    cat > "${sandbox}/etc/ssh/sshd_config" <<EOF
Include ${sandbox}/etc/ssh/sshd_config.d/*.conf
#Port 22
PermitRootLogin prohibit-password
EOF

    # Default state
    printf '22\n' > "${sandbox}/state/listening_ports"
    printf '22\n' > "${sandbox}/state/banner_ports"
    printf 'inactive\n' > "${sandbox}/state/ufw_status"
    printf 'IPV6=yes\n' > "${sandbox}/etc/ufw-default"
    : > "${sandbox}/state/ufw_rules"
    printf 'false\n' > "${sandbox}/state/socket_active"
    printf 'true\n' > "${sandbox}/state/service_active"
    printf '[Socket]\nListenStream=22\n' > "${sandbox}/state/base_ssh_socket"
    : > "${sandbox}/state/conflicts"
    : > "${sandbox}/state/unrelated_systemd_listeners"
    : > "${sandbox}/state/nft_ruleset"
    : > "${sandbox}/state/iptables_v4"
    : > "${sandbox}/state/iptables_v6"
    printf '0\n' > "${sandbox}/state/fail_sshd_t"
    printf '0\n' > "${sandbox}/state/fail_sshd_t_after_write"
    printf '0\n' > "${sandbox}/state/fail_reload"
    printf '0\n' > "${sandbox}/state/break_banner_on_new_ports"

    if ! command -v flock >/dev/null 2>&1; then
        cat > "${sandbox}/bin/flock" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    -n) mkdir "${TEST_SANDBOX}/state/test-lock" ;;
    -u) rmdir "${TEST_SANDBOX}/state/test-lock" ;;
    *) exit 2 ;;
esac
EOF
    fi

    # Mock: sshd (parses Include, rejects Port inside Match, emits effective ports for -T)
    cat > "${sandbox}/bin/sshd" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SANDBOX="${TEST_SANDBOX}"
mode=""
cfg="${SANDBOX}/etc/ssh/sshd_config"
while [[ $# -gt 0 ]]; do
    case "$1" in
        -t) mode="t"; shift ;;
        -T|-G) mode="${1#-}"; shift ;;
        -f) cfg="$2"; shift 2 ;;
        -C) shift 2 ;;
        *) shift ;;
    esac
done

parse_file() {
    local f="$1"
    local in_match=0
    local line key val inc_pattern inc_file
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ "${line}" =~ ^[[:space:]]*# || "${line}" =~ ^[[:space:]]*$ ]] && continue
        read -r key val <<< "${line}"
        local lkey="${key,,}"
        if [[ "${lkey}" == "match" ]]; then
            in_match=1
            continue
        fi
        if [[ "${lkey}" == "include" && "${in_match}" -eq 0 ]]; then
            inc_pattern="${val}"
            # shellcheck disable=SC2086
            for inc_file in ${inc_pattern}; do
                [[ -f "${inc_file}" ]] && parse_file "${inc_file}"
            done
            continue
        fi
        if [[ "${lkey}" == "port" ]]; then
            if [[ "${in_match}" -eq 1 ]]; then
                echo "Directive 'Port' is not allowed within a Match block" >&2
                return 1
            fi
            if [[ ! "${val}" =~ ^[1-9][0-9]*$ ]] || (( val < 1 || val > 65535 )); then
                echo "Bad port '${val}'" >&2
                return 1
            fi
            FOUND_PORTS+=("${val}")
        fi
    done < "${f}"
}

FOUND_PORTS=()
if ! parse_file "${cfg}"; then
    exit 1
fi

if [[ "${mode}" == t && "${MOCK_REPORT_MISSING_RUNTIME:-0}" == 1 ]] ||
   [[ "${mode}" != G && -e "${SANDBOX}/state/missing_runtime" && ! -d "${SANDBOX}/run/sshd" && "${MOCK_ALLOW_MISSING_RUNTIME:-0}" != 1 ]]; then
    printf 'Missing privilege separation directory: %s/run/sshd\r\n' "${SANDBOX}" >&2
    exit 255
fi

if [[ "${mode}" == "t" ]]; then
    if [[ "$(cat "${SANDBOX}/state/fail_sshd_t")" == "1" ]]; then
        echo "Simulated sshd -t syntax failure" >&2
        exit 1
    fi
    if [[ "$(cat "${SANDBOX}/state/fail_sshd_t_after_write")" == "1" ]] \
        && [[ -f "${SANDBOX}/etc/ssh/sshd_config.d/99-ssh-ports.conf" ]]; then
        echo "Simulated post-write sshd -t failure" >&2
        exit 1
    fi
    exit 0
fi

if [[ "${mode}" == T || "${mode}" == G ]]; then
    if [[ "${#FOUND_PORTS[@]}" -eq 0 ]]; then
        echo "port 22"
    else
        printf 'port %s\n' "${FOUND_PORTS[@]}" | sort -u
    fi
    exit 0
fi
EOF

    # Mock: systemctl (supports ssh.socket, ssh.service, firewalld, nftables)
    cat > "${sandbox}/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SANDBOX="${TEST_SANDBOX}"

sync_ports_from_config() {
    local mode="$1"
    local ports=""
    if [[ "${mode}" == "socket" ]]; then
        ports="$("${SANDBOX}/bin/systemctl" cat ssh.socket | awk '
            /^[[:space:]]*ListenStream[[:space:]]*=/ {
                v=$0; sub(/^[[:space:]]*ListenStream[[:space:]]*=[[:space:]]*/, "", v)
                if (v == "") { delete p; next }
                if (v ~ /:[0-9]+$/) sub(/^.*:/, "", v)
                if (v ~ /^[0-9]+$/) p[v]=1
            }
            END { for (k in p) print k }
        ' | sort -nu)"
    else
        ports="$("${SANDBOX}/bin/sshd" -T -f "${SANDBOX}/etc/ssh/sshd_config" | awk '{print $2}' | sort -nu)"
    fi
    printf '%s\n' "${ports}" > "${SANDBOX}/state/listening_ports"
    if [[ "$(cat "${SANDBOX}/state/break_banner_on_new_ports")" == "1" ]]; then
        # Only keep port 22 responding with SSH banner
        printf '22\n' > "${SANDBOX}/state/banner_ports"
    else
        printf '%s\n' "${ports}" > "${SANDBOX}/state/banner_ports"
    fi
}

cmd="${1:-}"
shift || true
case "${cmd}" in
    list-unit-files)
        echo "ssh.service enabled"
        ;;
    is-active)
        [[ "${1:-}" == "--quiet" ]] && shift
        unit="${1:-}"
        case "${unit}" in
            ssh.socket) [[ "$(cat "${SANDBOX}/state/socket_active")" == "true" ]] ;;
            ssh.service) [[ "$(cat "${SANDBOX}/state/service_active")" == "true" ]] ;;
            nftables) [[ -s "${SANDBOX}/state/nft_ruleset" ]] ;;
            *) exit 3 ;;
        esac
        ;;
    is-enabled)
        [[ "${1:-}" == "--quiet" ]] && shift
        unit="${1:-}"
        case "${unit}" in
            ssh.socket) [[ "$(cat "${SANDBOX}/state/socket_active")" == "true" ]] ;;
            *) exit 1 ;;
        esac
        ;;
    cat)
        unit="${1:-}"
        if [[ "${unit}" == "ssh.socket" ]]; then
            echo "# /usr/lib/systemd/system/ssh.socket"
            cat "${SANDBOX}/state/base_ssh_socket"
            for f in "${SANDBOX}/etc/systemd/system/ssh.socket.d"/*.conf; do
                [[ -f "${f}" ]] || continue
                echo "# ${f}"
                cat "${f}"
            done
            if [[ -f "${SANDBOX}/state/generated_socket" ]]; then
                echo '# /run/systemd/generator/ssh.socket.d/addresses.conf'
                cat "${SANDBOX}/state/generated_socket"
            fi
        fi
        ;;
    show)
        # systemctl show -p Listen ssh.socket
        if [[ "$*" == *KillMode* ]]; then
            echo process
            exit 0
        fi
        if [[ "$*" == *MainPID* ]]; then
            echo 100
            exit 0
        fi
        if [[ "$*" == *"Listen"* ]]; then
            "${SANDBOX}/bin/systemctl" cat ssh.socket | awk '
                /^ListenStream=$/ { delete streams; next }
                /^ListenStream=/ { sub(/^ListenStream=/, ""); streams[$0] = 1 }
                END {
                    printf "Listen="
                    for (item in streams) printf "%s (Stream) ", item
                    print ""
                }'
        fi
        ;;
    daemon-reload)
        if [[ -x "${SANDBOX}/generator/sshd-socket-generator" ]]; then
            {
                printf '[Socket]\nListenStream=\n'
                MOCK_ALLOW_MISSING_RUNTIME=1 "${SANDBOX}/bin/sshd" -T | awk '{ print "ListenStream=" $2 }'
            } > "${SANDBOX}/state/generated_socket"
        fi
        exit 0
        ;;
    stop)
        unit="${1:-}"
        [[ "${unit}" == "ssh.service" ]] && printf 'false\n' > "${SANDBOX}/state/service_active"
        ;;
    start)
        unit="${1:-}"
        [[ "${unit}" == "ssh.service" ]] && printf 'true\n' > "${SANDBOX}/state/service_active"
        if [[ "${unit}" == "ssh.service" && "$(cat "${SANDBOX}/state/socket_active")" != "true" ]]; then
            sync_ports_from_config "service"
        fi
        ;;
    reload|restart)
        unit="${1:-}"
        if [[ "${cmd}" == reload && -e "${SANDBOX}/state/term_on_reload" ]]; then
            rm "${SANDBOX}/state/term_on_reload"
            kill -TERM "${PPID}"
            exit 0
        fi
        fail_count="$(cat "${SANDBOX}/state/fail_reload")"
        if (( fail_count > 0 )); then
            printf '%d\n' "$((fail_count - 1))" > "${SANDBOX}/state/fail_reload"
            echo "Simulated systemctl ${cmd} ${unit} failure" >&2
            exit 1
        fi
        if [[ "${unit}" == "ssh.socket" ]]; then
            sync_ports_from_config "socket"
        else
            printf 'true\n' > "${SANDBOX}/state/service_active"
            sync_ports_from_config "service"
        fi
        ;;
    *)
        exit 0
        ;;
esac
EOF

    # Mock: ss
    cat > "${sandbox}/bin/ss" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SANDBOX="${TEST_SANDBOX}"
proc="sshd"
if [[ "$(cat "${SANDBOX}/state/socket_active")" == "true" ]]; then
    proc="systemd"
fi
while IFS= read -r p; do
    [[ -n "${p}" ]] || continue
    printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:* users:(("%s",pid=100,fd=3))\n' "${p}" "${proc}"
done < "${SANDBOX}/state/listening_ports"
cat "${SANDBOX}/state/conflicts"
cat "${SANDBOX}/state/unrelated_systemd_listeners"
EOF

    # Mock: ufw
    cat > "${sandbox}/bin/ufw" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SANDBOX="${TEST_SANDBOX}"
sub="${1:-}"
shift || true
if [[ "${sub}" == --force ]]; then
    sub="$1"
    shift
fi
case "${sub}" in
    status)
        st="$(cat "${SANDBOX}/state/ufw_status")"
        echo "Status: ${st}"
        if [[ "${st}" == "active" ]]; then
            echo ""
            echo "To                         Action      From"
            echo "--                         ------      ----"
            if [[ "${1:-}" == numbered ]]; then
                awk '{printf "[%2d] %s\n", NR, $0}' "${SANDBOX}/state/ufw_rules"
            else
                cat "${SANDBOX}/state/ufw_rules"
            fi
        fi
        ;;
    allow)
        suffix=""
        if [[ "${1:-}" == proto ]]; then
            spec="$8/tcp"
            [[ "$4" != ::/0 ]] || suffix=' (v6)'
            tag="${10}"
        else
            spec="$1"
            tag="${3:-}"
        fi
        printf '%-26s ALLOW    Anywhere%s # %s\n' "${spec}${suffix}" "${suffix}" "${tag}" >> "${SANDBOX}/state/ufw_rules"
        ;;
    delete)
        if [[ "$1" =~ ^[0-9]+$ ]]; then
            awk -v n="$1" 'NR != n' "${SANDBOX}/state/ufw_rules" > "${SANDBOX}/state/ufw_rules.tmp"
            mv "${SANDBOX}/state/ufw_rules.tmp" "${SANDBOX}/state/ufw_rules"
            exit 0
        fi
        [[ "${1:-}" == "allow" ]] && shift
        if [[ "${1:-}" == proto ]]; then
            awk -v port="$8/tcp" -v src="$4" '
                $1!=port || (index($0, "(v6)")>0)!=(src=="::/0") { print }
            ' "${SANDBOX}/state/ufw_rules" > "${SANDBOX}/state/ufw_rules.tmp"
            mv "${SANDBOX}/state/ufw_rules.tmp" "${SANDBOX}/state/ufw_rules"
            exit 0
        fi
        spec="${1:-}"
        grep -Fv "${spec}" "${SANDBOX}/state/ufw_rules" > "${SANDBOX}/state/ufw_rules.tmp" || true
        mv "${SANDBOX}/state/ufw_rules.tmp" "${SANDBOX}/state/ufw_rules"
        ;;
    enable)
        echo "ERROR: test suite should never enable an inactive UFW!" >&2
        exit 99
        ;;
esac
EOF

    # Mock nft with runtime batch validation and handle-based deletion.
    cat > "${sandbox}/bin/nft" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="${TEST_SANDBOX}/state/nft_ruleset"
while [[ "${1:-}" == -n || "${1:-}" == -a ]]; do shift; done
case "$1" in
    list) cat "${state}" ;;
    -c) [[ "$2" == -f && -s "$3" ]] ;;
    -f)
        [[ "$2" == - ]]
        batch="$(cat)"
        if [[ "${batch}" == delete* && -e "${TEST_SANDBOX}/state/nft_fail_delete" ]]; then exit 1; fi
        cp "${state}" "${state}.candidate"
        while read -r action rule family table chain rest; do
            [[ -n "${action}" ]] || continue
            case "${action}" in
                add|insert)
                    handle="$(awk '/# handle / && $NF>max {max=$NF} END {print max+100}' "${state}.candidate")"
                    rest="${rest#*tcp dport }"
                    awk -v line="        tcp dport ${rest} # handle ${handle}" '
                        /^[[:space:]]+}[[:space:]]*$/ && !added++ { print line }
                        { print }
                    ' "${state}.candidate" > "${state}.updated"
                    ;;
                delete)
                    awk -v handle="${rest#handle }" '!($0 ~ ("# handle " handle "$"))' "${state}.candidate" > "${state}.updated"
                    ;;
                *) exit 1 ;;
            esac
            mv "${state}.updated" "${state}.candidate"
        done <<< "${batch}"
        mv "${state}.candidate" "${state}"
        ;;
    *) exit 1 ;;
esac
EOF

    # Mock: iptables, iptables-restore, and netfilter-persistent
    cat > "${sandbox}/bin/iptables" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SANDBOX="${TEST_SANDBOX}"
if [[ "${1:-}" == -w ]]; then shift; fi
if [[ "${1:-}" =~ ^[0-9]+$ ]]; then shift; fi
state="${SANDBOX}/state/iptables_v4"
if [[ "${0##*/}" == ip6tables ]]; then state="${SANDBOX}/state/iptables_v6"; fi
if [[ "${1:-}" == "-S" ]]; then
    cat "${state}"
    exit 0
fi
case "${1:-}" in
    -I|-A|-C|-D)
        action="$1"
        shift 2
        position=0 port="" tag=""
        if [[ "${1:-}" =~ ^[0-9]+$ ]]; then position="$1"; shift; fi
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --dport) port="$2"; shift 2 ;;
                --comment) tag="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        line="-A INPUT -p tcp -m tcp --dport ${port} -m comment --comment "${tag}" -j ACCEPT"
        case "${action}" in
            -A) printf '%s\n' "${line}" >> "${state}" ;;
            -I)
                awk -v n="${position}" -v line="${line}" '
                    /^-A INPUT / && ++i==n { print line }
                    { print }
                ' "${state}" > "${state}.tmp"
                mv "${state}.tmp" "${state}"
                ;;
            -C) grep -Fxq -- "${line}" "${state}" ;;
            -D)
                awk -v line="${line}" '$0 != line' "${state}" > "${state}.tmp"
                mv "${state}.tmp" "${state}"
                ;;
        esac
        ;;
esac
EOF
    cp "${sandbox}/bin/iptables" "${sandbox}/bin/ip6tables"

    cat > "${sandbox}/bin/iptables-restore" <<'EOF'
#!/usr/bin/env bash
set -e
[[ "$1" == --test && ! -e "${TEST_SANDBOX}/state/iptables_fail_persist" ]]
grep -Fxq COMMIT
EOF
    cp "${sandbox}/bin/iptables-restore" "${sandbox}/bin/ip6tables-restore"

    cat > "${sandbox}/bin/netfilter-persistent" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "save" ]]; then
    cp "${TEST_SANDBOX}/state/iptables_v4" "${TEST_SANDBOX}/etc/iptables/rules.v4"
fi
EOF

    chmod +x "${sandbox}/bin/"*
}

fixture_move() {
    if [[ "$1" == -fT && "$(uname -s)" == Darwin ]]; then
        shift
        command mv -fh "$@"
    else
        command mv "$@"
    fi
}

load_script_in_sandbox() {
    local sandbox="$1"
    export TEST_SANDBOX="${sandbox}"
    export PATH="${sandbox}/bin:${PATH}"

    # shellcheck source=ssh-port.sh
    source "${TARGET_SCRIPT}"

    OS_RELEASE_FILE="${sandbox}/etc/os-release"
    SSHD_CONFIG_FILE="${sandbox}/etc/ssh/sshd_config"
    SSHD_RUNTIME_DIR="${sandbox}/run/sshd"
    SSHD_CONFIG_D_DIR="${sandbox}/etc/ssh/sshd_config.d"
    SYSTEMD_SOCKET_DROPIN_DIR="${sandbox}/etc/systemd/system/ssh.socket.d"
    SYSTEMD_RUN_DIR="${sandbox}/run/systemd/system"
    SYSTEMD_GENERATOR_DIRS=("${sandbox}/generator")
    NFT_CONF_FILE="${sandbox}/etc/nftables.conf"
    UFW_DEFAULT_FILE="${sandbox}/etc/ufw-default"
    IPTABLES_RULES_V4="${sandbox}/etc/iptables/rules.v4"
    IPTABLES_RULES_V6="${sandbox}/etc/iptables/rules.v6"
    IPV6_DISABLE_FILE="${sandbox}/state/disable_ipv6"
    printf '1\n' > "${IPV6_DISABLE_FILE}"
    BACKUP_BASE_DIR="${sandbox}/var/backups/ssh-port-setup"
    LOG_FILE="${sandbox}/var/log/ssh-port-setup.log"
    LOCK_FILE="${sandbox}/run/ssh-port-setup.lock"
    FORCE_ROOT_CHECK=0
    VERIFY_RETRY_COUNT=2
    VERIFY_RETRY_DELAY=0.05

    if [[ "$(uname -s)" == Darwin ]]; then
        stat() {
            case "$2" in
                '%a:%u:%g') command stat -f '%Lp:%u:%g' "${@:4}" ;;
                '%u:%g') command stat -f '%u:%g' "${@:4}" ;;
                *) command stat "$@" ;;
            esac
        }
        chmod() {
            if [[ "$1" == --reference=* ]]; then
                command chmod "$(command stat -f '%Lp' "${1#*=}")" "$2"
            else
                command chmod "$@"
            fi
        }
        mv() {
            fixture_move "$@"
        }
    fi

    # Override banner probe for fast deterministic scenario tests
    # shellcheck disable=SC2329
    probe_ssh_banner() {
        local port="$1"
        printf '%s\n' "${port}" >> "${TEST_SANDBOX}/state/banner_probes"
        if grep -qx "${port}" "${TEST_SANDBOX}/state/banner_ports" 2>/dev/null; then
            mkdir -p "${TEST_SANDBOX}/run/sshd"
            printf 'SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13'
            return 0
        fi
        return 1
    }
}

# ---------------------------------------------------------------------------
# Test Cases (16 tests: 15 scenarios + live /dev/tcp banner probe)
# ---------------------------------------------------------------------------

run_ssh_port() (
    main "$@"
)

test_01_port_validation() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb01.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"

    # Reject 80022 (> 65535)
    local rc=0
    ( run_ssh_port --ports 2222,80022 ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "${rc}" "80022 must be rejected with exit code 2"

    # Reject 0
    rc=0
    ( run_ssh_port --ports 0 ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "${rc}" "port 0 must be rejected"

    # Reject non-numeric
    rc=0
    ( run_ssh_port --ports abc ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "${rc}" "non-numeric port must be rejected"

    # Reject leading zero
    rc=0
    ( run_ssh_port --ports 02222 ) >/dev/null 2>&1 || rc=$?
    assert_eq "2" "${rc}" "leading zero port must be rejected"

    # Valid deduplication & sorting
    parse_and_validate_ports "8022, 2222, 8022"
    assert_eq "2222 8022" "${TARGET_PORTS[*]}" "ports must be sorted and deduplicated"
}

test_02_pipe_safety() {
    # Full pipe --help works
    local out
    # shellcheck disable=SC2002
    out="$(cat "${TARGET_SCRIPT}" | "${BASH}" -s -- --help)"
    assert_contains "${out}" "ssh-port-setup" "piped --help must execute cleanly"

    # Truncated pipe must NOT execute main()
    local trunc_out
    trunc_out="$(head -n 80 "${TARGET_SCRIPT}" | "${BASH}" -s -- --version 2>/dev/null || true)"
    assert_eq "" "${trunc_out}" "truncated download must never invoke main()"
}

test_03_ubuntu24_socket_and_ufw() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb03.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'true\n' > "${sb}/state/socket_active"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '22/tcp                     ALLOW IN    Anywhere\n' > "${sb}/state/ufw_rules"
    load_script_in_sandbox "${sb}"

    run_ssh_port

    # Check sshd drop-in preserves 22 + adds 2222 & 8022
    local sshd_dropin="${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_exists "${sshd_dropin}"
    assert_file_contains "${sshd_dropin}" '^Port 22$'
    assert_file_contains "${sshd_dropin}" '^Port 2222$'
    assert_file_contains "${sshd_dropin}" '^Port 8022$'

    # Check systemd socket drop-in appends 2222 & 8022 (preserving base 22)
    local sock_dropin="${sb}/etc/systemd/system/ssh.socket.d/99-ssh-ports.conf"
    assert_file_exists "${sock_dropin}"
    assert_file_contains "${sock_dropin}" '^ListenStream=2222$'
    assert_file_contains "${sock_dropin}" '^ListenStream=8022$'
    assert_file_not_contains "${sock_dropin}" '^ListenStream=22$'

    # Check UFW opened 2222 & 8022
    assert_file_contains "${sb}/state/ufw_rules" '^2222/tcp'
    assert_file_contains "${sb}/state/ufw_rules" '^8022/tcp'

    # Check latest backup symlink created
    assert_file_exists "${sb}/var/backups/ssh-port-setup/latest/manifest.env"
}

test_04_ubuntu22_service_inactive_ufw() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb04.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'false\n' > "${sb}/state/socket_active"
    printf 'inactive\n' > "${sb}/state/ufw_status"
    load_script_in_sandbox "${sb}"

    run_ssh_port

    # UFW must stay inactive (mock ufw enable exits 99 if ever called)
    assert_eq "inactive" "$(cat "${sb}/state/ufw_status")" "inactive UFW must NOT be enabled"
    assert_file_not_exists "${sb}/etc/systemd/system/ssh.socket.d/99-ssh-ports.conf"
    assert_file_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_contains "${sb}/state/listening_ports" '^22$'
    assert_file_contains "${sb}/state/listening_ports" '^2222$'
    assert_file_contains "${sb}/state/listening_ports" '^8022$'
}

test_05_debian12_nftables_policy_drop() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb05.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    cat > "${sb}/etc/os-release" <<'EOF'
ID=debian
VERSION_ID="12"
PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"
EOF
    cat > "${sb}/state/nft_ruleset" <<'EOF'
table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;
        tcp dport 22 accept
    }
}
EOF
    cp "${sb}/state/nft_ruleset" "${sb}/etc/nftables.conf"
    load_script_in_sandbox "${sb}"

    run_ssh_port

    assert_file_contains "${sb}/state/nft_ruleset" 'tcp dport 2222 accept'
    assert_file_contains "${sb}/state/nft_ruleset" 'tcp dport 8022 accept'
    assert_file_contains "${sb}/etc/nftables.conf" 'tcp dport 2222 accept'
    assert_file_contains "${sb}/etc/nftables.conf" 'tcp dport 8022 accept'
}

test_06_oracle_ubuntu_iptables_reject() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb06.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    cat > "${sb}/state/iptables_v4" <<'EOF'
-P INPUT ACCEPT
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
EOF
    {
        printf '*filter\n:INPUT ACCEPT [0:0]\n'
        sed -n '/^-A /p' "${sb}/state/iptables_v4"
        printf 'COMMIT\n'
    } > "${sb}/etc/iptables/rules.v4"
    load_script_in_sandbox "${sb}"

    run_ssh_port

    assert_file_contains "${sb}/state/iptables_v4" '--dport 2222.*-j ACCEPT'
    assert_file_contains "${sb}/state/iptables_v4" '--dport 8022.*-j ACCEPT'
    assert_file_contains "${sb}/etc/iptables/rules.v4" '--dport 2222.*-j ACCEPT'
    assert_file_contains "${sb}/etc/iptables/rules.v4" '--dport 8022.*-j ACCEPT'
}

test_07_legacy_no_include_match_block_safe() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb07.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    cat > "${sb}/etc/ssh/sshd_config" <<'EOF'
# Legacy Debian 10 / Ubuntu 18.04 sshd_config without Include
#Port 22
PermitRootLogin no

Match User sftpuser
    ForceCommand internal-sftp
    PasswordAuthentication yes
EOF
    load_script_in_sandbox "${sb}"

    run_ssh_port

    # Must validate cleanly (Port inserted BEFORE Match User!)
    local port_line match_line
    port_line="$(grep -n '^Port 2222$' "${sb}/etc/ssh/sshd_config" | cut -d: -f1)"
    match_line="$(grep -n '^Match User sftpuser$' "${sb}/etc/ssh/sshd_config" | cut -d: -f1)"
    (( port_line < match_line )) || {
        echo "Port line (${port_line}) must appear before Match line (${match_line})" >&2
        return 1
    }
    assert_file_contains "${sb}/etc/ssh/sshd_config" '^Port 22$'
    assert_file_contains "${sb}/etc/ssh/sshd_config" '^Port 2222$'
    assert_file_contains "${sb}/etc/ssh/sshd_config" '^Port 8022$'
}

test_08_preserve_custom_existing_port() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb08.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    cat > "${sb}/etc/ssh/sshd_config" <<EOF
Include ${sb}/etc/ssh/sshd_config.d/*.conf
Port 2200
PermitRootLogin prohibit-password
EOF
    printf '2200\n' > "${sb}/state/listening_ports"
    printf '2200\n' > "${sb}/state/banner_ports"
    load_script_in_sandbox "${sb}"

    run_ssh_port

    # Drop-in adds 2222 & 8022 without duplicating 2200; listening ports have 2200, 2222, 8022
    assert_file_not_contains "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf" '^Port 2200$'
    assert_file_contains "${sb}/state/listening_ports" '^2200$'
    assert_file_contains "${sb}/state/listening_ports" '^2222$'
    assert_file_contains "${sb}/state/listening_ports" '^8022$'
}

test_09_idempotent_rerun() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb09.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'active\n' > "${sb}/state/ufw_status"
    load_script_in_sandbox "${sb}"

    run_ssh_port
    local first_backup
    first_backup="$(readlink "${sb}/var/backups/ssh-port-setup/latest")"
    local ufw_count_before
    ufw_count_before="$(wc -l < "${sb}/state/ufw_rules")"

    # Second run must be a clean no-op
    local out
    out="$(run_ssh_port 2>&1)"
    assert_contains "${out}" "Already converged"
    local second_backup
    second_backup="$(readlink "${sb}/var/backups/ssh-port-setup/latest")"
    assert_eq "${first_backup}" "${second_backup}" "idempotent rerun should not create a new backup"
    local ufw_count_after
    ufw_count_after="$(wc -l < "${sb}/state/ufw_rules")"
    assert_eq "${ufw_count_before}" "${ufw_count_after}" "idempotent rerun should not duplicate UFW rules"
}

test_default_preserves_managed_port_subset() {
    local sb backup
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-subset.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    printf 'active\n' > "${sb}/state/ufw_status"
    run_ssh_port --ports 2222 > "${sb}/result" 2>&1
    backup="$(readlink "${BACKUP_BASE_DIR}/latest")"
    printf 'LISTEN 0 128 0.0.0.0:8022 0.0.0.0:* users:(("nginx",pid=999,fd=6))\n' > "${sb}/state/conflicts"

    run_ssh_port --dry-run > "${sb}/result" 2>&1 || { cat "${sb}/result" >&2; return 1; }
    assert_file_contains "${sb}/result" 'Resulting SSH ports +: 22, 2222$'
    run_ssh_port > "${sb}/result" 2>&1 || { cat "${sb}/result" >&2; return 1; }
    assert_file_contains "${sb}/result" 'Already converged.*Current SSH ports: 22, 2222$'
    assert_eq "${backup}" "$(readlink "${BACKUP_BASE_DIR}/latest")"
    assert_file_not_contains "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}" '^Port 8022$'
    assert_file_not_contains "${sb}/state/ufw_rules" '8022/tcp'

    : > "${sb}/state/conflicts"
    run_ssh_port --ports=2222,8022 > "${sb}/result" 2>&1
    assert_file_contains "${sb}/state/listening_ports" '^8022$'
}

test_default_preserves_legacy_port_subset() {
    local sb backup
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-legacy-subset.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    printf 'Port 22\n' > "${SSHD_CONFIG_FILE}"
    run_ssh_port --ports 8022 > "${sb}/result" 2>&1
    backup="$(readlink "${BACKUP_BASE_DIR}/latest")"

    run_ssh_port > "${sb}/result" 2>&1
    assert_file_contains "${sb}/result" 'Already converged.*Current SSH ports: 22, 8022$'
    assert_eq "${backup}" "$(readlink "${BACKUP_BASE_DIR}/latest")"
    assert_file_not_contains "${SSHD_CONFIG_FILE}" '^Port 2222$'
}

test_10_port_conflict_preflight_abort() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb10.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'LISTEN 0 128 0.0.0.0:8022 0.0.0.0:* users:(("nginx",pid=999,fd=6))\n' > "${sb}/state/conflicts"
    load_script_in_sandbox "${sb}"

    local rc=0
    ( run_ssh_port ) || rc=$?
    [[ "${rc}" -ne 0 ]] || { echo "Expected non-zero exit on port conflict" >&2; return 1; }
    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_exists "${sb}/var/backups/ssh-port-setup/latest"
}

test_11_dry_run_zero_mutation() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb11.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'active\n' > "${sb}/state/ufw_status"
    load_script_in_sandbox "${sb}"

    local out
    out="$(run_ssh_port --dry-run --ports 2222,8022 2>&1)"
    assert_contains "${out}" "DRY-RUN MODE"
    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_exists "${sb}/var/backups/ssh-port-setup/latest"
    assert_file_not_exists "${sb}/var/log/ssh-port-setup.log"
    assert_eq "" "$(cat "${sb}/state/ufw_rules")" "dry-run must not touch UFW"
}

test_12_autorollback_on_sshd_validation_failure() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb12.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '1\n' > "${sb}/state/fail_sshd_t_after_write"
    load_script_in_sandbox "${sb}"

    local rc=0
    ( run_ssh_port ) || rc=$?
    [[ "${rc}" -ne 0 ]] || { echo "Expected failure on sshd -t" >&2; return 1; }

    # Auto-rollback must remove newly created drop-in and UFW rules
    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_contains "${sb}/state/ufw_rules" '2222/tcp'
    assert_file_not_contains "${sb}/state/ufw_rules" '8022/tcp'
    assert_file_not_exists "${sb}/var/backups/ssh-port-setup/latest"
}

test_13_autorollback_on_reload_failure() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb13.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '2\n' > "${sb}/state/fail_reload"
    load_script_in_sandbox "${sb}"

    local rc=0
    ( run_ssh_port ) || rc=$?
    [[ "${rc}" -ne 0 ]] || { echo "Expected failure on systemctl reload" >&2; return 1; }

    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_contains "${sb}/state/ufw_rules" '2222/tcp'
    assert_file_contains "${sb}/state/listening_ports" '^22$'
    assert_file_not_contains "${sb}/state/listening_ports" '^2222$'
}

test_14_autorollback_on_banner_verification_failure() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb14.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'true\n' > "${sb}/state/socket_active"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '1\n' > "${sb}/state/break_banner_on_new_ports"
    load_script_in_sandbox "${sb}"

    local rc=0
    ( run_ssh_port ) || rc=$?
    [[ "${rc}" -ne 0 ]] || { echo "Expected failure when banner probe fails" >&2; return 1; }

    # Both drop-ins & UFW rules rolled back, original port 22 listening
    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_exists "${sb}/etc/systemd/system/ssh.socket.d/99-ssh-ports.conf"
    assert_file_not_contains "${sb}/state/ufw_rules" '2222/tcp'
    assert_file_contains "${sb}/state/listening_ports" '^22$'
    assert_file_not_contains "${sb}/state/listening_ports" '^2222$'
}

test_15_manual_rollback_restores_exact_state() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb15.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    printf 'true\n' > "${sb}/state/socket_active"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '22/tcp                     ALLOW IN    Anywhere\n' > "${sb}/state/ufw_rules"
    load_script_in_sandbox "${sb}"

    # Apply first
    run_ssh_port
    assert_file_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_exists "${sb}/etc/systemd/system/ssh.socket.d/99-ssh-ports.conf"
    assert_file_contains "${sb}/state/ufw_rules" '2222/tcp'

    # Now manual rollback
    run_ssh_port --rollback

    assert_file_not_exists "${sb}/etc/ssh/sshd_config.d/99-ssh-ports.conf"
    assert_file_not_exists "${sb}/etc/systemd/system/ssh.socket.d/99-ssh-ports.conf"
    assert_file_not_contains "${sb}/state/ufw_rules" '2222/tcp'
    assert_file_not_contains "${sb}/state/ufw_rules" '8022/tcp'
    assert_file_contains "${sb}/state/ufw_rules" '22/tcp'
    assert_file_contains "${sb}/state/listening_ports" '^22$'
    assert_file_not_contains "${sb}/state/listening_ports" '^2222$'
    assert_file_not_exists "${sb}/var/backups/ssh-port-setup/latest"
}

test_16_live_tcp_ssh_banner_probe() {
    if ! command -v python3 >/dev/null 2>&1; then
        echo "Skipping live TCP banner test (python3 not available)"
        return 0
    fi

    # shellcheck source=ssh-port.sh
    source "${TARGET_SCRIPT}"

    local port_file
    port_file="$(mktemp "${TMPDIR:-/tmp}/port.XXXXXX")"
    local bad_port_file
    bad_port_file="$(mktemp "${TMPDIR:-/tmp}/badport.XXXXXX")"

    # Start ephemeral local TCP server sending valid SSH banner
    python3 -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
with open(sys.argv[1], "w") as f:
    f.write(str(s.getsockname()[1]))
s.settimeout(5)
conn, _ = s.accept()
conn.sendall(b"SSH-2.0-OpenSSH_9.6p1 Test\r\n")
conn.close()
s.close()
' "${port_file}" &
    local pid_good=$!

    # Start ephemeral local TCP server sending NON-SSH banner
    python3 -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(2)
with open(sys.argv[1], "w") as f:
    f.write(str(s.getsockname()[1]))
s.settimeout(5)
conn, _ = s.accept()
conn.sendall(b"HTTP/1.1 200 OK\r\n")
conn.close()
s.close()
' "${bad_port_file}" &
    local pid_bad=$!

    trap 'kill "${pid_good}" "${pid_bad}" 2>/dev/null || true; rm -f "${port_file}" "${bad_port_file}"' RETURN

    # Wait up to 2s for ports to be written
    local i
    for (( i = 0; i < 40; i++ )); do
        [[ -s "${port_file}" && -s "${bad_port_file}" ]] && break
        sleep 0.05
    done

    local good_port bad_port
    good_port="$(cat "${port_file}")"
    bad_port="$(cat "${bad_port_file}")"

    local banner
    banner="$(probe_ssh_banner "${good_port}")"
    assert_eq "SSH-2.0-OpenSSH_9.6p1 Test" "${banner}" "real /dev/tcp probe must capture SSH banner"

    local bad_rc=0
    probe_ssh_banner "${bad_port}" >/dev/null 2>&1 || bad_rc=$?
    [[ "${bad_rc}" -ne 0 ]] || { echo "Non-SSH banner must be rejected" >&2; return 1; }

    wait "${pid_good}" "${pid_bad}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Main Suite Runner
# ---------------------------------------------------------------------------
test_fixture_early_failure() {
    assert_eq expected wrong "intentional intermediate failure"
    assert_eq expected expected
}

test_runner_early_failure() {
    local output rc=0
    output="$(run_test "intentional failure" test_fixture_early_failure 2>/dev/null)"
    assert_contains "${output}" FAIL
    "${BASH}" "${SCRIPT_DIR}/tests/run_tests.sh" test_case_does_not_exist >/dev/null 2>&1 || rc=$?
    assert_eq 2 "${rc}" "unknown test case"
}

test_transaction_failure_paths() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-tx.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    printf 'true\n' > "${sb}/state/socket_active"
    printf '1\n' > "${sb}/state/fail_reload"
    run_ssh_port > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "socket restart failure should trigger a verified rollback"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
    printf 'false\n' > "${sb}/state/socket_active"
    run_ssh_port > "${sb}/result" 2>&1
    local original_backup managed_file fail_target
    original_backup="$(readlink "${BACKUP_BASE_DIR}/latest")"
    managed_file="${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    command cp "${managed_file}" "${sb}/expected"
    rc=0
    (
        cp() {
            if [[ "${*: -1}" == "${BACKUP_BASE_DIR}/"*"/files${managed_file}" ]]; then return 1; fi
            command cp "$@"
        }
        run_ssh_port --ports 2300
    ) > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "a backup-copy failure must stop the write"
    cmp "${sb}/expected" "${managed_file}"
    assert_eq "${original_backup}" "$(readlink "${BACKUP_BASE_DIR}/latest")"
    for fail_target in "${managed_file}" "${BACKUP_BASE_DIR}/latest"; do
        rc=0
        (
            mv() {
                if [[ "${*: -1}" == "${fail_target}" && ! -e "${sb}/fail-move" ]]; then
                    touch "${sb}/fail-move"
                    return 1
                fi
                fixture_move "$@"
            }
            run_ssh_port --ports 2300
        ) > "${sb}/result" 2>&1 || rc=$?
        assert_eq 1 "${rc}" "atomic replacement failure must trigger recovery"
        assert_file_exists "${sb}/fail-move"
        rm "${sb}/fail-move"
        cmp "${sb}/expected" "${managed_file}"
        assert_eq "${original_backup}" "$(readlink "${BACKUP_BASE_DIR}/latest")"
        assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
    done
    printf '# independent edit\n' >> "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    rc=0
    run_ssh_port --rollback > "${sb}/result" 2>&1 || rc=$?
    assert_eq 3 "${rc}" "rollback must signal a conflict"
    assert_file_contains "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}" '^# independent edit$'
    assert_file_exists "${BACKUP_BASE_DIR}/pending"
}

test_transaction_reentry() {
    local sb rc=0 first
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-pending.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    run_ssh_port > "${sb}/result" 2>&1
    first="$(readlink "${BACKUP_BASE_DIR}/latest")"
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1
    run_ssh_port --rollback > "${sb}/result" 2>&1
    assert_eq "${first}" "$(readlink "${BACKUP_BASE_DIR}/latest")" "restore previous latest"
    (
        write_pending apply "${first}"
    )
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 0 "${rc}" "cleanup of an already committed operation should allow a new installation"
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
}

test_transaction_lock_and_interruption() {
    local sb rc=0 fd latest
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-lock.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"

    exec {fd}>>"${LOCK_FILE}"
    flock -n "${fd}"
    run_ssh_port > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}"
    assert_file_not_exists "${BACKUP_BASE_DIR}/latest"
    rc=0
    run_ssh_port > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "a rejected caller must not unlock another process"
    flock -u "${fd}"
    exec {fd}>&-

    run_ssh_port > "${sb}/result" 2>&1
    latest="$(readlink "${BACKUP_BASE_DIR}/latest")"
    rm -- "${BACKUP_BASE_DIR}/latest"
    write_pending apply "${latest}"
    printf '1\n' > "${sb}/state/fail_sshd_t_after_write"
    rc=0
    run_ssh_port > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}"
    assert_file_contains "${sb}/result" "Recovered pending transaction"
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
}

test_signal_status_during_recovery() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-term.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    touch "${sb}/state/term_on_reload"
    run_ssh_port > "${sb}/result" 2>&1 || rc=$?
    assert_eq 143 "${rc}" "apply interrupted by TERM must finish verified recovery"
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    run_ssh_port > "${sb}/result" 2>&1
    touch "${sb}/state/term_on_reload"
    rc=0
    run_ssh_port --rollback > "${sb}/result" 2>&1 || rc=$?
    assert_eq 3 "${rc}" "interrupted manual rollback must retain a recoverable transaction"
    assert_file_exists "${BACKUP_BASE_DIR}/pending"
    run_ssh_port --rollback > "${sb}/result" 2>&1
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
    assert_eq 22 "$(cat "${sb}/state/listening_ports")"
}

test_socket_merge_and_dry_run() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-generator.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    mkdir "${sb}/generator"
    touch "${sb}/generator/sshd-socket-generator"
    chmod +x "${sb}/generator/sshd-socket-generator"
    printf 'true\n' > "${sb}/state/socket_active"
    printf 'false\n' > "${sb}/state/service_active"
    touch "${sb}/state/missing_runtime"
    printf 'LISTEN 0 128 0.0.0.0:9090 0.0.0.0:* users:(("systemd",pid=1,fd=12))\n' \
        > "${sb}/state/unrelated_systemd_listeners"
    run_ssh_port --dry-run > "${sb}/result" 2>&1
    assert_file_not_exists "${SSHD_RUNTIME_DIR}"
    assert_file_not_exists "${sb}/state/banner_probes"
    mkdir "${SSHD_RUNTIME_DIR}"
    MOCK_REPORT_MISSING_RUNTIME=1 run_ssh_port --dry-run > "${sb}/result" 2>&1 || {
        cat "${sb}/result" >&2
        return 1
    }
    assert_file_not_exists "${sb}/state/banner_probes"
    rmdir "${SSHD_RUNTIME_DIR}"
    run_ssh_port > "${sb}/result" 2>&1
    assert_file_not_exists "${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}"
    assert_file_contains "${sb}/state/generated_socket" '^ListenStream=22$'
    assert_file_contains "${sb}/state/generated_socket" '^ListenStream=2222$'
    assert_file_contains "${sb}/state/generated_socket" '^ListenStream=8022$'
    assert_file_not_contains "${sb}/state/generated_socket" '9090'
    rm -f "${sb}/state/banner_probes"
    run_ssh_port --dry-run > "${sb}/result" 2>&1
    assert_file_not_exists "${sb}/state/banner_probes"
}

test_sysv_preserves_untouched_listener_on_rollback() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-sysv-rollback.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    rmdir "${SYSTEMD_RUN_DIR}"
    SSH_PID_FILE="${sb}/run/sshd.pid"
    printf '100\n' > "${SSH_PID_FILE}"
    cat > "${sb}/bin/service" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == 'ssh reload' ]] || exit 1
if [[ ! -e "${TEST_SANDBOX}/failed-reload" ]]; then
    touch "${TEST_SANDBOX}/failed-reload"
    exit 1
fi
# Model a redundant reload that reports success but loses the listener.
: > "${TEST_SANDBOX}/state/listening_ports"
EOF
    chmod +x "${sb}/bin/service"
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "failed apply must return its original status"
    assert_file_exists "${sb}/failed-reload"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    assert_eq 22 "$(cat "${sb}/state/listening_ports")" "the original listener must remain online"
    assert_file_not_exists "${BACKUP_BASE_DIR}/pending"
}

test_ufw_existing_rule_ownership() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-ufw-owned.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    printf '0\n' > "${IPV6_DISABLE_FILE}"
    printf 'active\n' > "${sb}/state/ufw_status"
    printf '2222/tcp   ALLOW    Anywhere # keep this\n' > "${sb}/state/ufw_rules"
    run_ssh_port --ports 2222 > "${sb}/result" 2>&1
    assert_eq 2 "$(awk 'END {print NR}' "${sb}/state/ufw_rules")"
    assert_file_contains "${sb}/state/ufw_rules" '2222/tcp \(v6\).*ssh-port-setup'
    run_ssh_port --rollback > "${sb}/result" 2>&1
    assert_eq '2222/tcp   ALLOW    Anywhere # keep this' "$(cat "${sb}/state/ufw_rules")"
    printf '%s\n' '-A ufw-before-input -s 198.18.0.0/24 -j DROP' > "${sb}/state/iptables_v4"
    local rc=0
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "an earlier source-scoped denial must fail preflight"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
}

test_firewalld_runtime_and_permanent() {
    local sb
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-firewalld.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    cat > "${sb}/bin/firewall-cmd" <<'EOF'
#!/usr/bin/env bash
set -e
directory="${TEST_SANDBOX}/state"
store=runtime
for argument; do
    case "${argument}" in
        --permanent) store=permanent ;;
        --state) echo running; exit ;;
        --get-default-zone|--get-active-zones) echo public; exit ;;
        --query-port=*)
            if grep -Fxq "${argument#*=}" "${directory}/${store}"; then echo yes; exit 0; fi
            echo no; exit 1 ;;
        --add-port=*) printf '%s\n' "${argument#*=}" >> "${directory}/${store}"; exit ;;
        --remove-port=*)
            grep -Fxv "${argument#*=}" "${directory}/${store}" > "${directory}/${store}.tmp" || true
            mv "${directory}/${store}.tmp" "${directory}/${store}"; exit ;;
        --reload) touch "${directory}/reload-called"; exit 1 ;;
    esac
done
EOF
    chmod +x "${sb}/bin/firewall-cmd"
    printf '2222/tcp\n8080/tcp\n' > "${sb}/state/runtime"
    : > "${sb}/state/permanent"
    load_script_in_sandbox "${sb}"
    run_ssh_port --ports 2222 > "${sb}/result" 2>&1
    assert_file_contains "${sb}/state/permanent" '^2222/tcp$'
    run_ssh_port --rollback > "${sb}/result" 2>&1
    assert_eq "" "$(cat "${sb}/state/permanent")"
    assert_eq $'2222/tcp\n8080/tcp' "$(cat "${sb}/state/runtime")"
    assert_file_not_exists "${sb}/state/reload-called"
}

test_nft_atomic_rollback() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-nft-tx.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    cat > "${sb}/state/nft_ruleset" <<'EOF'
table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        tcp dport 22 accept
    }
}
EOF
    run_ssh_port > "${sb}/result" 2>&1
    sed 's/tcp dport 22 accept/tcp dport 22 accept comment "admin"/' "${sb}/state/nft_ruleset" > "${sb}/state/rules.tmp"
    mv "${sb}/state/rules.tmp" "${sb}/state/nft_ruleset"
    cp "${sb}/state/nft_ruleset" "${sb}/expected"
    touch "${sb}/state/nft_fail_delete"
    run_ssh_port --rollback > "${sb}/result" 2>&1 || rc=$?
    assert_eq 3 "${rc}" "a rejected batch must surface as a recovery failure"
    cmp "${sb}/expected" "${sb}/state/nft_ruleset"
    rm "${sb}/state/nft_fail_delete"
    run_ssh_port --rollback > "${sb}/result" 2>&1
    assert_file_contains "${sb}/state/nft_ruleset" 'comment "admin"'
    assert_file_not_contains "${sb}/state/nft_ruleset" 'ssh-port-setup-'
}

test_iptables_family_and_persistence() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-ipt-tx.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    cat > "${sb}/state/iptables_v4" <<'EOF'
-P INPUT ACCEPT
-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
EOF
    printf '*filter\n:INPUT ACCEPT [0:0]\n-A INPUT -j REJECT --reject-with icmp-host-prohibited\nCOMMIT\n' > "${IPTABLES_RULES_V4}"
    cp "${IPTABLES_RULES_V4}" "${sb}/expected"
    touch "${sb}/state/iptables_fail_persist"
    run_ssh_port --ports 2222 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "validation failure should stop the transaction"
    cmp "${sb}/expected" "${IPTABLES_RULES_V4}"
    assert_file_not_contains "${sb}/state/iptables_v4" '2222'
    rm "${sb}/state/iptables_fail_persist"
    run_ssh_port --ports 2222 > "${sb}/result" 2>&1
    assert_file_contains "${IPTABLES_RULES_V4}" '^\*filter$'
    assert_file_contains "${IPTABLES_RULES_V4}" '2222.*ssh-port-setup-'
    printf '# admin edit\n' >> "${IPTABLES_RULES_V4}"
    rc=0
    run_ssh_port --rollback > "${sb}/result" 2>&1 || rc=$?
    assert_eq 3 "${rc}"
    assert_file_contains "${IPTABLES_RULES_V4}" '^# admin edit$'
    assert_eq 22 "$(cat "${sb}/state/listening_ports")"
}

test_opaque_firewall_and_legacy_config() {
    local sb rc=0
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-opaque.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    setup_sandbox "${sb}"
    load_script_in_sandbox "${sb}"
    cat > "${sb}/state/nft_ruleset" <<'EOF'
table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        meta l4proto vmap @dispatch
    }
}
EOF
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}" "unknown terminal verdicts must fail before writing"
    assert_file_not_exists "${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    : > "${sb}/state/nft_ruleset"
    cat > "${SSHD_CONFIG_FILE}" <<'EOF'
# BEGIN ssh-port-setup managed block
Port 22
PasswordAuthentication no
# END ssh-port-setup managed block
EOF
    rc=0
    run_ssh_port --ports 2300 > "${sb}/result" 2>&1 || rc=$?
    assert_eq 1 "${rc}"
    assert_file_contains "${SSHD_CONFIG_FILE}" '^PasswordAuthentication no$'
}

test_download_failure_status() {
    local sb rc=0 output source
    sb="$(mktemp -d "${TMPDIR:-/tmp}/sb-download.XXXXXX")"
    trap 'rm -rf "${sb}"' RETURN
    head -n 80 "${TARGET_SCRIPT}" > "${sb}/truncated.sh"
    : > "${sb}/empty.sh"
    # shellcheck disable=SC2016
    output="$("${BASH}" -o pipefail -c '
        curl -fsSL "$1" | bash -s -- --version
    ' _ "file://${sb}/missing.sh" 2>/dev/null)" || rc=$?
    [[ "${rc}" -ne 0 ]]
    assert_eq "" "${output}"
    for source in empty truncated; do
        # shellcheck disable=SC2016
        output="$("${BASH}" -o pipefail -c 'curl -fsSL "$1" | bash -s -- --version' \
            _ "file://${sb}/${source}.sh" 2>/dev/null || true)"
        assert_eq "" "${output}" "incomplete input must never reach the application entrypoint"
        rc=0
        (
            curl -fsSL --output "${sb}/staged.sh" "file://${sb}/${source}.sh" &&
                [[ "$(tail -n 1 "${sb}/staged.sh")" == '# End of ssh-port-setup' ]] &&
                bash "${sb}/staged.sh" --version
        ) >/dev/null 2>&1 || rc=$?
        assert_eq 1 "${rc}" "staged execution must reject an incomplete payload"
    done
    # shellcheck disable=SC2016
    output="$("${BASH}" -o pipefail -c 'curl -fsSL "$1" | bash -s -- --version' _ "file://${TARGET_SCRIPT}")"
    assert_contains "${output}" "ssh-port-setup"
    assert_eq '# End of ssh-port-setup' "$(tail -n 1 "${TARGET_SCRIPT}")"
}

test_sudo_noninteractive_status() {
    local status=0 output
    # shellcheck disable=SC2016
    output="$("${BASH}" -o pipefail -c '
        sudo() {
            [[ "$1" == -n ]] || return 99
            printf "no unattended credentials\n" >&2
            return 1
        }
        curl -fsSL "$1" | sudo -n bash -s -- --version
    ' _ "file://${TARGET_SCRIPT}" 2>&1)" || status=$?
    assert_eq 1 "${status}"
    assert_contains "${output}" "no unattended credentials"
}

main() {
    printf 'Running ssh-port.sh automated test suite...\n\n'

    run_test "Runner detects intermediate failure" test_runner_early_failure
    run_test "Transaction failures and restore conflicts" test_transaction_failure_paths
    run_test "Transaction reentry and backup chain" test_transaction_reentry
    run_test "Transaction lock and interruption before ordinary preflight" test_transaction_lock_and_interruption
    run_test "TERM during apply and manual rollback" test_signal_status_during_recovery
    run_test "Socket generator and passive dry-run" test_socket_merge_and_dry_run
    run_test "SysV rollback preserves the untouched listener" test_sysv_preserves_untouched_listener_on_rollback
    run_test "UFW preserves preexisting address-family rules" test_ufw_existing_rule_ownership
    run_test "firewalld applies and restores each configuration layer" test_firewalld_runtime_and_permanent
    run_test "nftables recovery preserves unrelated rules atomically" test_nft_atomic_rollback
    run_test "iptables persistence and rollback conflicts" test_iptables_family_and_persistence
    run_test "Unfamiliar firewall and SSH configuration fail closed" test_opaque_firewall_and_legacy_config
    run_test "Piped download failure and truncation" test_download_failure_status
    run_test "Noninteractive sudo error status" test_sudo_noninteractive_status
    run_test "01. Port validation & deduplication (rejects 80022/0/abc)" test_01_port_validation
    run_test "02. Pipe safety (curl | bash & truncated download)" test_02_pipe_safety
    run_test "03. Ubuntu 24.04 (ssh.socket + active UFW)" test_03_ubuntu24_socket_and_ufw
    run_test "04. Ubuntu 22.04 (ssh.service + inactive UFW untouched)" test_04_ubuntu22_service_inactive_ufw
    run_test "05. Debian 12 (nftables policy drop + persistence)" test_05_debian12_nftables_policy_drop
    run_test "06. Oracle Cloud Ubuntu (iptables REJECT + netfilter-persistent)" test_06_oracle_ubuntu_iptables_reject
    run_test "07. Debian 10 / Ubuntu 18.04 (no Include, Match-block safe)" test_07_legacy_no_include_match_block_safe
    run_test "08. Preserve custom existing port (2200 + 2222 + 8022)" test_08_preserve_custom_existing_port
    run_test "09. Idempotent re-run (clean no-op)" test_09_idempotent_rerun
    run_test "Default run accepts an existing managed port subset" test_default_preserves_managed_port_subset
    run_test "Default run accepts a legacy managed port subset" test_default_preserves_legacy_port_subset
    run_test "10. Port conflict pre-flight abort (nginx on 8022)" test_10_port_conflict_preflight_abort
    run_test "11. --dry-run mode (zero filesystem/firewall mutation)" test_11_dry_run_zero_mutation
    run_test "12. Auto-rollback on sshd -t failure" test_12_autorollback_on_sshd_validation_failure
    run_test "13. Auto-rollback on systemctl reload failure" test_13_autorollback_on_reload_failure
    run_test "14. Auto-rollback on SSH banner verification failure" test_14_autorollback_on_banner_verification_failure
    run_test "15. Manual --rollback restores exact pre-change state" test_15_manual_rollback_restores_exact_state
    run_test "16. Live /dev/tcp SSH banner probe (valid vs HTTP rejection)" test_16_live_tcp_ssh_banner_probe

    printf '\n========================================\n'
    printf 'Passed: %d | Failed: %d\n' "${PASS_COUNT}" "${FAIL_COUNT}"
    if [[ "${FAIL_COUNT}" -gt 0 ]]; then
        printf 'Failed tests:\n'
        printf '  - %s\n' "${FAILED_TESTS[@]}"
        exit 1
    fi
}

if [[ $# -eq 0 ]]; then
    main
elif [[ $# -eq 1 && "$1" == test_* ]] && declare -F "$1" >/dev/null; then
    "$1"
else
    printf 'Unknown test case: %s\n' "$*" >&2
    exit 2
fi
