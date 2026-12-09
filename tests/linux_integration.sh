#!/usr/bin/env bash
set -Eeuo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/ssh-port.sh"
mode="${1:-}"
if [[ "${SSH_PORT_INTEGRATION:-}" != 1 || "${EUID}" -ne 0 || "$(uname -s)" != Linux ||
      ! "${mode}" =~ ^(service|socket|firewall|nftables)$ ]]; then
    printf '%s\n' 'Use SSH_PORT_INTEGRATION=1 as root in a disposable Linux test environment.' >&2
    exit 2
fi

tmp="$(mktemp -d)"
namespace=""
user_created=0
nft_fixture=0
failure_status=0
cleanup() {
    local status=$?
    if (( status )); then
        ss -H -tlnp >&2 || true
        if [[ "${mode}" == socket ]]; then
            journalctl --no-pager -n 30 -u ssh.service -u ssh.socket >&2 || true
        fi
        cat /var/log/ssh-port-setup.log >&2 2>/dev/null || true
    fi
    if [[ -e "${tmp}/nft-config" ]]; then cp -a "${tmp}/nft-config" /etc/nftables.conf; fi
    if (( nft_fixture )); then nft delete table inet sshport_ci 2>/dev/null || true; fi
    if [[ -n "${namespace}" ]]; then
        ip netns del "${namespace}" 2>/dev/null || true
        ip link del sshport-ci 2>/dev/null || true
    fi
    if (( user_created )); then
        ssh -S "${tmp}/control" -O exit sshport-ci@127.0.0.1 2>/dev/null || true
        userdel -r sshport-ci 2>/dev/null || true
    fi
    rm -rf -- "${tmp}"
}
trap cleanup EXIT

banner() {
    local host="$1" port="$2"
    shift 2
    local line
    # shellcheck disable=SC2016
    line="$("$@" timeout 3 bash -c '
        exec 3<>"/dev/tcp/$1/$2"
        IFS= read -rt 2 line <&3
        printf "%s\n" "$line"
    ' _ "${host}" "${port}" 2>/dev/null)" || return 1
    [[ "${line}" == SSH-* ]]
}

assert_closed() {
    if banner "$@"; then
        printf 'Unexpected SSH listener at %s:%s\n' "$1" "$2" >&2
        return 1
    fi
}

run_piped() {
    # Exercise the same stdin pipe used by the unattended installer.
    # shellcheck disable=SC2002
    cat "${script}" | bash -s -- "$@"
}

check_apply() {
    local selected mode_output
    bash "${script}" --dry-run
    [[ ! -e /var/backups/ssh-port-setup/latest ]]
    run_piped
    for selected in 22 2222 8022; do banner 127.0.0.1 "${selected}"; done
    mode_output="$(run_piped 2>&1)"
    [[ "${mode_output}" == *"Already converged"* ]]
}

check_rollback() {
    run_piped --rollback
    banner 127.0.0.1 22
    assert_closed 127.0.0.1 2222
    assert_closed 127.0.0.1 8022
    [[ ! -e /var/backups/ssh-port-setup/latest ]]
}

check_apply_failure() {
    local manager="$1"
    mkdir "${tmp}/shim"
    if [[ "${manager}" == socket ]]; then
        cat > "${tmp}/shim/systemctl" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "restart ssh.socket" && ! -e "${SSH_PORT_CI_FAILURE}" ]]; then
    touch "${SSH_PORT_CI_FAILURE}"
    exit 1
fi
exec /usr/bin/systemctl "$@"
EOF
        chmod +x "${tmp}/shim/systemctl"
    else
        cat > "${tmp}/shim/service" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "ssh reload" && ! -e "${SSH_PORT_CI_FAILURE}" ]]; then
    touch "${SSH_PORT_CI_FAILURE}"
    exit 1
fi
if [[ "$*" == "ssh restart" && ! -e "${SSH_PORT_CI_FAILURE}.restart" ]]; then
    touch "${SSH_PORT_CI_FAILURE}.restart"
    exit 1
fi
exec /usr/sbin/service "$@"
EOF
        chmod +x "${tmp}/shim/service"
    fi
    cat > "${tmp}/shim/timeout" <<'EOF'
#!/usr/bin/env bash
/usr/bin/timeout "$@" 2>>"${SSH_PORT_CI_FAILURE}.probe-errors"
EOF
    chmod +x "${tmp}/shim/timeout"
    failure_status=0
    SSH_PORT_CI_FAILURE="${tmp}/failure" PATH="${tmp}/shim:${PATH}" BASH_XTRACEFD=3 \
        bash -x "${script}" --ports 2300 3>"${tmp}/apply-trace" || failure_status=$?
    if [[ "${failure_status}" -ne 1 || ! -e "${tmp}/failure" || -e /var/backups/ssh-port-setup/pending ]]; then
        printf 'Failure injection (%s) exited with status %s\n' "${manager}" "${failure_status}" >&2
        if [[ -s "${tmp}/failure.probe-errors" ]]; then cat "${tmp}/failure.probe-errors" >&2; fi
        tail -n 225 "${tmp}/apply-trace" >&2
        return 1
    fi
    banner 127.0.0.1 22
    assert_closed 127.0.0.1 2300
}

setup_firewall_network() {
    systemctl disable --now ssh.socket
    systemctl start ssh.service
    namespace=sshport-ci
    ip netns add "${namespace}"
    ip link add sshport-ci type veth peer name sshport-peer
    ip link set sshport-peer netns "${namespace}"
    ip address add 198.18.0.1/30 dev sshport-ci
    ip link set sshport-ci up
    ip -n "${namespace}" address add 198.18.0.2/30 dev sshport-peer
    ip -n "${namespace}" link set sshport-peer up
    peer=(ip netns exec "${namespace}")
}

case "${mode}" in
    service)
        install -d /run/sshd
        service ssh start
        check_apply
        check_rollback
        check_apply_failure service
        printf 'Port 2200\n' > /etc/ssh/sshd_config.d/10-integration-port.conf
        service ssh reload
        banner 127.0.0.1 2200
        bash "${script}" --ports 2300
        banner 127.0.0.1 2200
        banner 127.0.0.1 2300
        bash "${script}" --rollback
        banner 127.0.0.1 2200
        assert_closed 127.0.0.1 2300
        ;;
    socket)
        systemctl stop ssh.service ssh.socket
        systemctl start ssh.socket
        bash "${script}" --dry-run --ports 22
        if systemctl is-active --quiet ssh.service; then
            printf 'Dry-run started the idle ssh.service\n' >&2
            exit 1
        fi
        ssh-keygen -q -t ed25519 -N '' -f "${tmp}/identity"
        useradd -m -s /bin/bash -p "$(openssl rand -hex 32 | openssl passwd -6 -stdin)" sshport-ci
        user_created=1
        install -d -m700 -o sshport-ci -g sshport-ci /home/sshport-ci/.ssh
        install -m600 -o sshport-ci -g sshport-ci "${tmp}/identity.pub" /home/sshport-ci/.ssh/authorized_keys
        ssh -i "${tmp}/identity" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            -o "UserKnownHostsFile=${tmp}/known_hosts" -o ControlMaster=yes \
            -S "${tmp}/control" -fN sshport-ci@127.0.0.1
        check_apply
        [[ ! -e /etc/systemd/system/ssh.socket.d/99-ssh-ports.conf ]]
        ssh -S "${tmp}/control" -O check sshport-ci@127.0.0.1
        ssh -S "${tmp}/control" sshport-ci@127.0.0.1 true
        check_rollback
        ssh -S "${tmp}/control" -O check sshport-ci@127.0.0.1
        ssh -S "${tmp}/control" sshport-ci@127.0.0.1 true
        check_apply_failure socket
        ssh -S "${tmp}/control" -O check sshport-ci@127.0.0.1
        ;;
    firewall)
        setup_firewall_network
        ufw allow 22/tcp comment 'ci baseline'
        ufw --force enable
        check_apply
        banner 198.18.0.1 2222 "${peer[@]}"
        check_rollback
        ufw status | grep -F 'ci baseline'
        iptables -I ufw-before-input -p tcp --dport 2301 -j DROP
        failure_status=0
        bash "${script}" --ports 2301 || failure_status=$?
        [[ "${failure_status}" -eq 1 && ! -e /var/backups/ssh-port-setup/pending ]]
        assert_closed 198.18.0.1 2301 "${peer[@]}"
        iptables -D ufw-before-input -p tcp --dport 2301 -j DROP
        ufw --force disable
        ;;
    nftables)
        setup_firewall_network
        cp -a /etc/nftables.conf "${tmp}/nft-config"
        cat > /etc/nftables.conf <<'EOF'
table inet sshport_ci {
    chain input {
        type filter hook input priority 0; policy drop;
        iifname "lo" accept
        ct state established,related accept
        tcp dport 22 accept
    }
}
EOF
        nft -f /etc/nftables.conf
        nft_fixture=1
        check_apply
        banner 198.18.0.1 2222 "${peer[@]}"
        check_rollback
        nft list chain inet sshport_ci input | grep -F 'tcp dport 22 accept'
        ;;
esac
printf 'Real Linux integration passed (%s)\n' "${mode}"
