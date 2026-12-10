#!/usr/bin/env bash
# ssh-port.sh - Unattended, transactional SSH multi-port opener for Ubuntu/Debian.
#
# Set the raw script URL to an immutable GitHub commit before use.
# (set -o pipefail; curl -fsSL "$url" | sudo -n bash)
# (set -o pipefail; curl -fsSL "$url" | sudo -n bash -s -- --dry-run)

set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Version & Defaults (not read from environment to prevent sudo -E tampering)
# ---------------------------------------------------------------------------
SCRIPT_VERSION="1.1.0"
SCRIPT_NAME="ssh-port-setup"
DEFAULT_PORTS="2222,8022"

OS_RELEASE_FILE="/etc/os-release"
SSHD_CONFIG_FILE="/etc/ssh/sshd_config"
SSHD_CONFIG_D_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN_NAME="99-ssh-ports.conf"
SYSTEMD_SOCKET_DROPIN_DIR="/etc/systemd/system/ssh.socket.d"
SYSTEMD_SOCKET_DROPIN_NAME="99-ssh-ports.conf"
SYSTEMD_RUN_DIR="/run/systemd/system"
SYSTEMD_GENERATOR_DIRS=(/run/systemd/system-generators /etc/systemd/system-generators /usr/local/lib/systemd/system-generators /usr/lib/systemd/system-generators /lib/systemd/system-generators)
INIT_D_SSH="/etc/init.d/ssh"
SSH_PID_FILE="/run/sshd.pid"
SSHD_RUNTIME_DIR="/run/sshd"
NFT_CONF_FILE="/etc/nftables.conf"
UFW_DEFAULT_FILE="/etc/default/ufw"
IPTABLES_RULES_V4="/etc/iptables/rules.v4"
IPTABLES_RULES_V6="/etc/iptables/rules.v6"
IPV6_DISABLE_FILE="/proc/sys/net/ipv6/conf/all/disable_ipv6"
BACKUP_BASE_DIR="/var/backups/ssh-port-setup"
LOG_FILE="/var/log/ssh-port-setup.log"
LOCK_FILE="/run/ssh-port-setup.lock"

MANAGED_BEGIN="# BEGIN ssh-port-setup managed block"
MANAGED_END="# END ssh-port-setup managed block"

# Tunables
VERIFY_RETRY_COUNT=10
VERIFY_RETRY_DELAY=0.5
BANNER_TIMEOUT=3
FORCE_ROOT_CHECK=1

# ---------------------------------------------------------------------------
# Runtime State (reset inside reset_state() for clean invocation/testing)
# ---------------------------------------------------------------------------
MODE="apply" # apply | rollback
DRY_RUN=0
RAW_PORTS=""
PORTS_EXPLICIT=0
ROLLBACK_TARGET=""

LOG_ENABLED=0
LOCK_FD=""
TEMP_FILES=()

TRANSACTION_ACTIVE=0
CURRENT_BACKUP_DIR=""

OS_ID=""
OS_VERSION_ID=""
OS_PRETTY_NAME=""
SSHD_BIN=""
SSH_MODE="" # socket | service | sysv
SSH_SERVICE_UNIT="ssh.service"
SSH_SOCKET_UNIT="ssh.socket"
SSH_SOCKET_WAS_ACTIVE="false"
SSH_SERVICE_WAS_ACTIVE="false"
SSHD_STRATEGY="" # dropin | main_file

FIREWALL_BACKEND="none" # ufw | firewalld | nftables | iptables | none
IPTABLES_V4_ACTIVE=0
IPTABLES_V6_ACTIVE=0

TARGET_PORTS=()
ORIGINAL_PORTS=()
DESIRED_PORTS=()
FW_PORTS_TO_ADD=()
FW_ADDED_PORTS=()
CREATED_FILES=()
MODIFIED_FILES=()

reset_state() {
    MODE="apply"
    DRY_RUN=0
    RAW_PORTS="${DEFAULT_PORTS}"
    PORTS_EXPLICIT=0
    ROLLBACK_TARGET=""

    LOG_ENABLED=0
    LOCK_FD=""
    TEMP_FILES=()

    TRANSACTION_ACTIVE=0
    RECOVERY_ACTIVE=0
    RECOVERY_SETTLED=0
        CURRENT_BACKUP_DIR=""
    PREVIOUS_LATEST=""
    MANIFEST_VERSION=""
    SSH_RELOAD_STARTED=0
    SSH_MANAGER_CHANGED=0
    SSH_SOCKET_GENERATOR=0
    SSH_ORIGINAL_BINDINGS=()
    SOCKET_ORIGINAL_BINDINGS=()
    FILE_INTENTS=()
    RULE_INTENTS=()

    OS_ID=""
    OS_VERSION_ID=""
    OS_PRETTY_NAME=""
    SSHD_BIN=""
    SSH_MODE=""
    SSH_SERVICE_UNIT="ssh.service"
    SSH_SOCKET_UNIT="ssh.socket"
    SSH_SOCKET_WAS_ACTIVE="false"
    SSH_SERVICE_WAS_ACTIVE="false"
    SSHD_STRATEGY=""

    FIREWALL_BACKEND="none"
    IPTABLES_V4_ACTIVE=0
    IPTABLES_V6_ACTIVE=0

    TARGET_PORTS=()
    ORIGINAL_PORTS=()
    DESIRED_PORTS=()
    FW_PORTS_TO_ADD=()
    FW_PLANNED_RULES=()
    FW_PERSIST_RULES=()
    FW_ADDED_PORTS=()
    CREATED_FILES=()
    MODIFIED_FILES=()
}

# ---------------------------------------------------------------------------
# Logging & Output
# ---------------------------------------------------------------------------
_use_color() {
    [[ -t 1 && -z "${NO_COLOR:-}" ]]
}

_log_emit() {
    local level="$1"
    local color="$2"
    shift 2
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"

    if _use_color; then
        printf '%b[%s] [%-7s]%b %s\n' "${color}" "${ts}" "${level}" '\033[0m' "${msg}" >&2
    else
        printf '[%s] [%-7s] %s\n' "${ts}" "${level}" "${msg}" >&2
    fi

    if [[ "${LOG_ENABLED}" -eq 1 && -n "${LOG_FILE}" ]]; then
        printf '[%s] [%-7s] %s\n' "${ts}" "${level}" "${msg}" >> "${LOG_FILE}" 2>/dev/null || true
    fi
}

log_info()    { _log_emit "INFO"    '\033[0;32m' "$*"; }
log_warn()    { _log_emit "WARN"    '\033[0;33m' "$*"; }
log_error()   { _log_emit "ERROR"   '\033[0;31m' "$*"; }
log_dry_run() { _log_emit "DRY-RUN" '\033[0;36m' "$*"; }

die() {
    log_error "$*"
    exit 1
}

init_logging() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        LOG_ENABLED=0
        return 0
    fi
    local log_dir
    log_dir="$(dirname "${LOG_FILE}")"
    if [[ -d "${log_dir}" && -w "${log_dir}" ]]; then
        if touch "${LOG_FILE}" 2>/dev/null; then
            chmod 0640 "${LOG_FILE}" 2>/dev/null || true
            LOG_ENABLED=1
        fi
    fi
}

# ---------------------------------------------------------------------------
# Usage & Argument Parsing
# ---------------------------------------------------------------------------
print_usage() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} - Unattended SSH multi-port opener for Ubuntu/Debian

Usage:
  (set -o pipefail; curl -fsSL "\$url" | sudo -n bash)
  (set -o pipefail; curl -fsSL "\$url" | sudo -n bash -s -- [OPTIONS])

Options:
  --ports <list>       Comma- or space-separated TCP ports to open (default: ${DEFAULT_PORTS})
                       Existing SSH listeners are preserved.
  --dry-run            Show planned changes without modifying any files, services, or firewall.
  --rollback [dir]     Roll back the pending or latest transaction (optionally name its directory).
  -v, --version        Print script version and exit.
  -h, --help           Show this help message and exit.

Examples:
  sudo bash ssh-port.sh
  sudo bash ssh-port.sh --ports 2222,8022
  sudo bash ssh-port.sh --dry-run --ports 2222,8022
  sudo bash ssh-port.sh --rollback
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ports)
                [[ $# -ge 2 ]] || { log_error "--ports requires a value"; exit 2; }
                RAW_PORTS="$2"
                PORTS_EXPLICIT=1
                shift 2
                ;;
            --ports=*)
                RAW_PORTS="${1#*=}"
                PORTS_EXPLICIT=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            --rollback)
                MODE="rollback"
                if [[ $# -ge 2 && "$2" != -* ]]; then
                    ROLLBACK_TARGET="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            --rollback=*)
                MODE="rollback"
                ROLLBACK_TARGET="${1#*=}"
                shift
                ;;
            -v|--version)
                printf '%s %s\n' "${SCRIPT_NAME}" "${SCRIPT_VERSION}"
                exit 0
                ;;
            -h|--help)
                print_usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            *)
                log_error "Unknown option: $1 (use --help for usage)"
                exit 2
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Helper Utilities
# ---------------------------------------------------------------------------
array_contains() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        if [[ "${item}" == "${needle}" ]]; then
            return 0
        fi
    done
    return 1
}

join_by() {
    local sep="$1"
    shift || true
    local out=""
    local item
    for item in "$@"; do
        if [[ -z "${out}" ]]; then
            out="${item}"
        else
            out="${out}${sep}${item}"
        fi
    done
    printf '%s' "${out}"
}

make_temp_file() {
    local destination="$1" directory="${2:-${TMPDIR:-/tmp}}" temporary
    temporary="$(mktemp "${directory}/.ssh-port-setup.XXXXXX")" || return 1
    TEMP_FILES+=("${temporary}")
    printf -v "${destination}" '%s' "${temporary}"
}

cleanup_temp_files() {
    local f
    for f in "${TEMP_FILES[@]+"${TEMP_FILES[@]}"}"; do
        if [[ -n "${f}" && -e "${f}" ]]; then
            rm -f -- "${f}" 2>/dev/null || true
        fi
    done
    TEMP_FILES=()
}

acquire_lock() {
    [[ "${DRY_RUN}" -eq 0 ]] || return 0
    command -v flock >/dev/null 2>&1 || die "flock is required to modify SSH configuration."
    [[ -d "${LOCK_FILE%/*}" && ! -L "${LOCK_FILE}" ]] || die "Unsafe lock path: ${LOCK_FILE}"
    exec {LOCK_FD}>>"${LOCK_FILE}" || die "Cannot open the lock: ${LOCK_FILE}"
    if ! flock -n "${LOCK_FD}"; then
        exec {LOCK_FD}>&-
        LOCK_FD=""
        die "Another instance holds ${LOCK_FILE}."
    fi
}

release_lock() {
    if [[ -n "${LOCK_FD}" ]]; then
        flock -u "${LOCK_FD}" 2>/dev/null || true
        exec {LOCK_FD}>&- 2>/dev/null || true
        LOCK_FD=""
    fi
}

on_exit_cleanup() {
    local status=$?
    trap - EXIT
    trap '' INT TERM
    if (( RECOVERY_ACTIVE )); then
        log_error "Recovery remains pending."
        status=3
    elif (( TRANSACTION_ACTIVE )); then
        if [[ "$(latest_target)" == "${CURRENT_BACKUP_DIR}" ]]; then
            clear_pending || status=3
        elif perform_rollback "${CURRENT_BACKUP_DIR}" "apply interrupted or failed (exit ${status})"; then
            clear_pending || status=3
        else
            log_error "Recovery incomplete; retry --rollback using ${CURRENT_BACKUP_DIR}."
            status=3
        fi
    fi
    cleanup_temp_files
    release_lock
    exit "${status}"
}

# ---------------------------------------------------------------------------
# Port Validation & Normalization
# ---------------------------------------------------------------------------
parse_and_validate_ports() {
    local input="$1"
    local normalized fields=()
    normalized="${input//,/ }"
    normalized="${normalized//$'\n'/ }"
    IFS=$' \t\r' read -r -a fields <<< "${normalized}"

    local raw_list=()
    local token
    for token in "${fields[@]}"; do
        if [[ ! "${token}" =~ ^[1-9][0-9]{0,4}$ ]]; then
            log_error "Invalid port '${token}': must be an integer between 1 and 65535."
            exit 2
        fi
        if (( token < 1 || token > 65535 )); then
            log_error "Invalid port '${token}': TCP port must be between 1 and 65535 (got ${token})."
            exit 2
        fi
        raw_list+=("${token}")
    done

    if [[ "${#raw_list[@]}" -eq 0 ]]; then
        log_error "No valid target ports provided."
        exit 2
    fi

    TARGET_PORTS=()
    local p
    while IFS= read -r p; do
        [[ -n "${p}" ]] && TARGET_PORTS+=("${p}")
    done < <(printf '%s\n' "${raw_list[@]}" | sort -nu)
}

# ---------------------------------------------------------------------------
# Pre-flight Environment & OS Checks
# ---------------------------------------------------------------------------
check_root() {
    if [[ "${FORCE_ROOT_CHECK}" -eq 1 && "${EUID}" -ne 0 ]]; then
        die "This script must be run as root (e.g. via sudo)."
    fi
}

detect_os() {
    if [[ ! -r "${OS_RELEASE_FILE}" ]]; then
        die "Cannot read ${OS_RELEASE_FILE}; unable to verify operating system."
    fi

    local id_like=""
    local line key val
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ "${line}" =~ ^[[:space:]]*# || "${line}" != *=* ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        val="${val%\"}"
        val="${val#\"}"
        val="${val%\'}"
        val="${val#\'}"
        case "${key}" in
            ID)          OS_ID="${val,,}" ;;
            ID_LIKE)     id_like="${val,,}" ;;
            VERSION_ID)  OS_VERSION_ID="${val}" ;;
            PRETTY_NAME) OS_PRETTY_NAME="${val}" ;;
        esac
    done < "${OS_RELEASE_FILE}"

    case "${OS_ID}" in
        ubuntu|debian)
            log_info "Detected OS: ${OS_PRETTY_NAME:-${OS_ID} ${OS_VERSION_ID}}"
            ;;
        *)
            if [[ " ${id_like} " == *" debian "* || " ${id_like} " == *" ubuntu "* ]]; then
                log_warn "Detected Debian/Ubuntu derivative (${OS_PRETTY_NAME:-${OS_ID}}); proceeding with caution."
            else
                die "Unsupported OS '${OS_ID:-unknown}'. This script only supports Ubuntu and Debian."
            fi
            ;;
    esac
}

detect_sshd_binary() {
    if command -v sshd >/dev/null 2>&1; then
        SSHD_BIN="$(command -v sshd)"
    elif [[ -x "/usr/sbin/sshd" ]]; then
        SSHD_BIN="/usr/sbin/sshd"
    elif [[ -x "/sbin/sshd" ]]; then
        SSHD_BIN="/sbin/sshd"
    else
        log_error "OpenSSH server (sshd) not found. Please install openssh-server first."
        return 1
    fi

    if [[ ! -f "${SSHD_CONFIG_FILE}" ]]; then
        log_error "SSH config file not found: ${SSHD_CONFIG_FILE}"
        return 1
    fi
}

sshd_socket_runtime_missing() {
    # Command substitution removes LF, but OpenSSH can log a trailing CRLF.
    local diagnostic="${1%$'\r'}"
    [[ "${SSH_MODE}" == socket ]] || return 1
    [[ "${diagnostic}" == "Missing privilege separation directory: ${SSHD_RUNTIME_DIR}" ||
       ( "${SSHD_RUNTIME_DIR}" == /run/sshd && "${diagnostic}" == "Missing privilege separation directory: /var/run/sshd" ) ]]
}

validate_sshd_config() {
    local cfg_file="${1:-${SSHD_CONFIG_FILE}}"
    local err_out
    if ! err_out="$("${SSHD_BIN}" -t -f "${cfg_file}" </dev/null 2>&1)"; then
        # OpenSSH checks configuration and host keys before this diagnostic.
        # The socket-activated service creates its own RuntimeDirectory.
        if [[ "${2:-}" != strict ]] && sshd_socket_runtime_missing "${err_out}"; then
            return 0
        fi
        log_error "sshd config validation failed for ${cfg_file}: ${err_out}"
        return 1
    fi
    return 0
}

detect_ssh_mode() {
    if [[ -d "${SYSTEMD_RUN_DIR}" ]] && command -v systemctl >/dev/null 2>&1; then
        # Determine service unit name (Ubuntu/Debian normally use ssh.service)
        local unit_files=""
        unit_files="$(systemctl list-unit-files ssh.service sshd.service </dev/null 2>/dev/null || true)"
        if grep -q '^ssh\.service' <<< "${unit_files}"; then
            SSH_SERVICE_UNIT="ssh.service"
        elif grep -q '^sshd\.service' <<< "${unit_files}"; then
            SSH_SERVICE_UNIT="sshd.service"
        else
            SSH_SERVICE_UNIT="ssh.service"
        fi

        local socket_active="false"
        local socket_enabled="false"
        local service_active="false"

        if systemctl is-active --quiet "${SSH_SOCKET_UNIT}" </dev/null 2>/dev/null; then
            socket_active="true"
        fi
        if systemctl is-enabled --quiet "${SSH_SOCKET_UNIT}" </dev/null 2>/dev/null; then
            socket_enabled="true"
        fi
        if systemctl is-active --quiet "${SSH_SERVICE_UNIT}" </dev/null 2>/dev/null; then
            service_active="true"
        fi

        SSH_SOCKET_WAS_ACTIVE="${socket_active}"
        SSH_SERVICE_WAS_ACTIVE="${service_active}"

        if [[ "${socket_active}" == true ]]; then
            SSH_MODE="socket"
            local generator_dir generator
            for generator_dir in "${SYSTEMD_GENERATOR_DIRS[@]}"; do
                generator="${generator_dir}/sshd-socket-generator"
                if [[ -e "${generator}" || -L "${generator}" ]]; then
                    [[ "${generator}" -ef /dev/null || ! -x "${generator}" ]] || SSH_SOCKET_GENERATOR=1
                    break
                fi
            done
            if [[ "${SSH_SERVICE_WAS_ACTIVE}" == true ]]; then
                ssh_service_stoppable || return 1
            fi
            log_info "Detected SSH activation mode: systemd socket (${SSH_SOCKET_UNIT}, service active=${SSH_SERVICE_WAS_ACTIVE})"
        elif [[ "${socket_enabled}" == true || "${service_active}" != true ]]; then
            log_error "SSH is configured for an inactive unit; start the intended SSH listener first."
            return 1
        else
            SSH_MODE="service"
            log_info "Detected SSH activation mode: systemd service (${SSH_SERVICE_UNIT}, active=${SSH_SERVICE_WAS_ACTIVE})"
        fi
    else
        SSH_MODE="sysv"
        log_info "Detected SSH activation mode: sysv/non-systemd"
    fi
}

detect_sshd_config_strategy() {
    # Check whether sshd_config actively includes sshd_config.d/*.conf
    if awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { exit 1 }
        /^[[:space:]]*[Ii][Nn][Cc][Ll][Uu][Dd][Ee][[:space:]]+/ {
            if ($0 ~ /sshd_config\.d\/\*\.conf/) { found=1; exit 0 }
        }
        END { exit(found ? 0 : 1) }
    ' "${SSHD_CONFIG_FILE}"; then
        SSHD_STRATEGY="dropin"
        log_info "SSH config strategy: drop-in (${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME})"
    else
        SSHD_STRATEGY="main_file"
        log_info "SSH config strategy: managed block in ${SSHD_CONFIG_FILE} (before first Match block)"
    fi
}

validate_listen_address_configuration() {
    local files=("${SSHD_CONFIG_FILE}")
    if [[ -d "${SSHD_CONFIG_D_DIR}" ]]; then
        local f
        for f in "${SSHD_CONFIG_D_DIR}"/*.conf; do
            [[ -f "${f}" ]] && files+=("${f}")
        done
    fi
    if grep -E -i -q '^[[:space:]]*ListenAddress[[:space:]]+([^[:space:]:]+|\[[^]]+\]):[0-9]+([[:space:]]|$)' "${files[@]}" 2>/dev/null; then
        log_error "A ListenAddress directive fixes the port; cannot safely extend these listeners."
        return 1
    fi
}

# ---------------------------------------------------------------------------
# SSH Port Inspection (Effective & External Declared Ports)
# ---------------------------------------------------------------------------
get_sshd_effective_ports() {
    local out=""
    if ! out="$("${SSHD_BIN}" -T -f "${SSHD_CONFIG_FILE}" </dev/null 2>&1)"; then
        if sshd_socket_runtime_missing "${out}"; then
            if ! out="$("${SSHD_BIN}" -G -f "${SSHD_CONFIG_FILE}" </dev/null 2>/dev/null)"; then
                get_external_declared_sshd_ports
                return
            fi
        else
            out="$("${SSHD_BIN}" -T -f "${SSHD_CONFIG_FILE}" -C user=root,host=localhost,addr=127.0.0.1 </dev/null)" || return 1
        fi
    fi
    printf '%s\n' "${out}" | awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2 }' | sort -nu
}

get_socket_bindings() {
    systemctl show -p Listen "${SSH_SOCKET_UNIT}" </dev/null | awk '
        {
            sub(/^Listen=/, "")
            for (i = 1; i < NF; i++) {
                if ($(i+1) != "(Stream)") continue
                value = $i
                if (value ~ /^[0-9]+$/) value = "*:" value
                if (value ~ /:[0-9]+$/) print value
            }
        }
    ' | sort -u
}

get_socket_external_ports() {
    # Extract ports declared in ssh.socket unit and drop-ins EXCEPT our managed drop-in
    local dropin_path="${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}"
    local cat_out=""
    cat_out="$(systemctl cat "${SSH_SOCKET_UNIT}" </dev/null 2>/dev/null || true)"
    if [[ -z "${cat_out}" ]]; then
        get_socket_bindings | awk -F: '{print $NF}'
        return 0
    fi

    printf '%s\n' "${cat_out}" | awk -v skip="# ${dropin_path}" '
        /^# \// {
            if ($0 == skip) { skipping = 1 } else { skipping = 0 }
            next
        }
        skipping { next }
        /^[[:space:]]*ListenStream[[:space:]]*=/ {
            val = $0
            sub(/^[[:space:]]*ListenStream[[:space:]]*=[[:space:]]*/, "", val)
            sub(/[[:space:]]*$/, "", val)
            if (val == "") {
                delete ports
                next
            }
            if (val ~ /:[0-9]+$/) {
                sub(/^.*:/, "", val)
            }
            if (val ~ /^[0-9]+$/) {
                ports[val] = 1
            }
        }
        END {
            for (p in ports) print p
        }
    ' | sort -nu
}

get_external_declared_sshd_ports() {
    # Ports explicitly declared in sshd_config or sshd_config.d/*.conf OUTSIDE our managed file/block
    local ports_raw=""
    local p

    p="$(awk -v begin="${MANAGED_BEGIN}" -v end="${MANAGED_END}" '
        $0 == begin { in_block = 1; next }
        $0 == end   { in_block = 0; next }
        in_block    { next }
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { exit 0 }
        /^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+[0-9]+/ { print $2 }
    ' "${SSHD_CONFIG_FILE}")"
    ports_raw="${p}"

    if [[ "${SSHD_STRATEGY}" == "dropin" && -d "${SSHD_CONFIG_D_DIR}" ]]; then
        local dropin_path="${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
        local f
        for f in "${SSHD_CONFIG_D_DIR}"/*.conf; do
            [[ -f "${f}" ]] || continue
            [[ "${f}" == "${dropin_path}" ]] && continue
            p="$(awk '
                /^[[:space:]]*#/ { next }
                /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ { exit 0 }
                /^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+[0-9]+/ { print $2 }
            ' "${f}")"
            if [[ -n "${p}" ]]; then
                ports_raw="${ports_raw}"$'\n'"${p}"
            fi
        done
    fi

    printf '%s\n' "${ports_raw}" | awk '/^[0-9]+$/ { print $1 }' | sort -nu
}

get_managed_block_ports() {
    awk -v begin="${MANAGED_BEGIN}" -v end="${MANAGED_END}" '
        $0 == begin { if (started++) bad=1; inside=1; next }
        $0 == end { if (!inside) bad=1; inside=0; next }
        inside && $0 !~ /^Port [0-9]+$/ { bad=1; next }
        inside { print $2 }
        END { exit(bad || inside) }
    ' "${SSHD_CONFIG_FILE}"
}

use_managed_port_subset() {
    local declared="$1" managed port has_target=0
    local retained_ports=()
    if [[ "${SSHD_STRATEGY}" == dropin ]]; then
        local path="${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
        is_managed_dropin "${path}" Port || return 1
        managed="$(awk '$1 == "Port" { print $2 }' "${path}")" || return 1
    else
        managed="$(get_managed_block_ports)" || return 1
    fi

    # Port 22 can be recorded by an earlier run to preserve the OpenSSH default.
    while IFS= read -r port; do
        [[ -n "${port}" ]] || continue
        array_contains "${port}" "${ORIGINAL_PORTS[@]}" || return 1
        if array_contains "${port}" "${TARGET_PORTS[@]}"; then
            has_target=1
        elif [[ "${port}" != 22 ]]; then
            return 1
        fi
    done <<< "${managed}"
    (( has_target )) || return 1

    for port in "${TARGET_PORTS[@]}"; do
        if array_contains "${port}" "${ORIGINAL_PORTS[@]}" || grep -Fxq -- "${port}" <<< "${declared}"; then
            retained_ports+=("${port}")
        fi
    done
    (( ${#retained_ports[@]} < ${#TARGET_PORTS[@]} )) || return 1
    TARGET_PORTS=("${retained_ports[@]}")
}

compute_ports_plan() {
    local p binding output declared
    output="$(ssh_listening_endpoints)" || return 1
    [[ -n "${output}" ]] || { log_error "No active SSH listener found."; return 1; }
    mapfile -t SSH_ORIGINAL_BINDINGS <<< "${output}"
    output="$(printf '%s\n' "${SSH_ORIGINAL_BINDINGS[@]}" | awk -F: '{print $NF}' | sort -nu)" || return 1
    mapfile -t ORIGINAL_PORTS <<< "${output}"

    if [[ "${SSH_MODE}" == socket ]]; then
        output="$(get_socket_bindings)" || return 1
        [[ -n "${output}" ]] || { log_error "Cannot determine SSH socket listen addresses."; return 1; }
        mapfile -t SOCKET_ORIGINAL_BINDINGS <<< "${output}"
        for binding in "${SOCKET_ORIGINAL_BINDINGS[@]}"; do
            array_contains "${binding##*:}" "${ORIGINAL_PORTS[@]}" || {
                log_error "SSH socket has a configured port without an active listener: ${binding}"
                return 1
            }
        done
    fi
    declared="$(get_sshd_effective_ports)" || return 1
    if (( ! PORTS_EXPLICIT )) && use_managed_port_subset "${declared}"; then
        log_info "Using existing managed SSH port subset."
    fi
    output="$(printf '%s\n' "${ORIGINAL_PORTS[@]}" "${TARGET_PORTS[@]}" "${declared}" |
        awk '/^[0-9]+$/' | sort -nu)" || return 1
    mapfile -t DESIRED_PORTS <<< "${output}"
    log_info "Current SSH ports: $(join_by ', ' "${ORIGINAL_PORTS[@]}")"
    log_info "Desired SSH ports: $(join_by ', ' "${DESIRED_PORTS[@]}")"
}

# ---------------------------------------------------------------------------
# Port Conflict Detection & Listening Socket Helpers
# ---------------------------------------------------------------------------
get_listening_tcp_sockets() {
    if command -v ss >/dev/null 2>&1; then
        ss -H -tlnp </dev/null
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tlnp </dev/null | awk 'NR > 2 { print }'
    else
        log_error "ss or netstat is required to inspect SSH listeners."
        return 1
    fi
}

ssh_listening_endpoints() {
    local socket_bindings="" service_pid=""
    case "${SSH_MODE}" in
        socket|service)
            service_pid="$(systemctl show -p MainPID --value "${SSH_SERVICE_UNIT}" </dev/null)" || return 1
            if [[ "${SSH_MODE}" == socket ]]; then socket_bindings="$(get_socket_bindings)" || return 1; fi
            ;;
        sysv)
            if [[ -r "${SSH_PID_FILE}" ]]; then IFS= read -r service_pid < "${SSH_PID_FILE}"; fi
            ;;
    esac
    get_listening_tcp_sockets |
        SSH_PORT_SOCKET_BINDINGS="${socket_bindings}" awk -v pid="${service_pid}" '
            BEGIN {
                n=split(ENVIRON["SSH_PORT_SOCKET_BINDINGS"], endpoints, "\n")
                for (i=1; i<=n; i++) sockets[endpoints[i]]=1
            }
            $4 ~ /:[0-9]+$/ {
                address=$4
                port=address
                sub(/^.*:/, "", port)
                sshd=$0 ~ /"sshd(-session)?"|\/sshd(-session)?([[:space:]]|$)/
                systemd=$0 ~ /"systemd"|\/systemd([[:space:]]|$)/
                if (sshd && (pid=="" || (pid>0 && $0 ~ ("pid=" pid ",|[[:space:]]" pid "/")))) print address
                else if (systemd && ((address in sockets) || (("*:" port) in sockets) ||
                    (address=="*:" port && ((("[::]:" port) in sockets) || (("0.0.0.0:" port) in sockets))))) print address
            }
        ' | sort -u
}

is_port_listening() {
    local port="$1"
    local sockets
    sockets="$(get_listening_tcp_sockets)" || return 1

    # ss format: LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* ...
    # netstat format: tcp 0 0 0.0.0.0:2222 0.0.0.0:* LISTEN ...
    printf '%s\n' "${sockets}" | awk -v port="${port}" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ (":" port "$") && $i !~ /^\*:\*$/ && $i !~ /^0\.0\.0\.0:\*$/) {
                    # Local address is column 4 in both ss -H -tln and netstat -tln
                    if (i == 4) { found = 1; exit 0 }
                }
            }
        }
        END { exit(found ? 0 : 1) }
    '
}

check_port_conflicts() {
    local sockets port conflict_line
    sockets="$(get_listening_tcp_sockets)" || return 1
    for port in "${TARGET_PORTS[@]}"; do
        conflict_line="$(SSH_PORT_EXISTING="$(printf '%s\n' "${SSH_ORIGINAL_BINDINGS[@]}")" awk -v port="${port}" '
            BEGIN {
                n=split(ENVIRON["SSH_PORT_EXISTING"], known, "\n")
                for (i=1; i<=n; i++) original[known[i]]=1
            }
            $4 ~ (":" port "$") && !($4 in original) { print; exit }
        ' <<< "${sockets}")" || return 1
        if [[ -n "${conflict_line}" ]]; then
            log_error "Port ${port} is already in use by another listener: ${conflict_line}"
            return 1
        fi
    done
}

probe_ssh_banner_once() {
    local host="$1"
    local port="$2"
    local bash_bin="${BASH:-bash}"
    local banner=""

    if command -v timeout >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        banner="$(timeout "${BANNER_TIMEOUT}" "${bash_bin}" -c '
            exec 3<>"/dev/tcp/$1/$2" || exit 1
            IFS= read -r -t "$3" line <&3 || exit 1
            exec 3<&- 3>&-
            printf "%s\n" "$line"
        ' _ "${host}" "${port}" "${BANNER_TIMEOUT}" </dev/null 2>/dev/null || true)"
    else
        # shellcheck disable=SC2016
        banner="$("${bash_bin}" -c '
            exec 3<>"/dev/tcp/$1/$2" || exit 1
            IFS= read -r -t "$3" line <&3 || exit 1
            exec 3<&- 3>&-
            printf "%s\n" "$line"
        ' _ "${host}" "${port}" "${BANNER_TIMEOUT}" </dev/null 2>/dev/null || true)"
    fi

    banner="${banner%$'\r'}"
    if [[ "${banner}" == SSH-* ]]; then
        printf '%s' "${banner}"
        return 0
    fi
    return 1
}

probe_ssh_banner() {
    local port="$1"
    local banner=""
    if [[ -n "${2:-}" ]]; then
        probe_ssh_banner_once "$2" "${port}"
        # A bare return can reuse the failed command's status in an EXIT trap.
        return "$?"
    fi

    if banner="$(probe_ssh_banner_once "127.0.0.1" "${port}")"; then
        printf '%s' "${banner}"
        return 0
    fi
    if banner="$(probe_ssh_banner_once "::1" "${port}")"; then
        printf '%s' "${banner}"
        return 0
    fi
    return 1
}

verify_ssh_ports() {
    local port binding original host probe_host attempt output ok
    local required_bindings=()
    for port in "$@"; do
        for original in "${SSH_ORIGINAL_BINDINGS[@]}"; do
            if array_contains "${port}" "${ORIGINAL_PORTS[@]}" && [[ "${original##*:}" != "${port}" ]]; then
                continue
            fi
            binding="${original%:*}:${port}"
            array_contains "${binding}" "${required_bindings[@]}" || required_bindings+=("${binding}")
        done
    done
    [[ "${#required_bindings[@]}" -gt 0 ]] || return 1
    for binding in "${required_bindings[@]}"; do
        port="${binding##*:}"
        host="${binding%:*}"
        case "${host}" in
            0.0.0.0) probe_host=127.0.0.1 ;;
            '::'|'[::]') probe_host=::1 ;;
            '*') probe_host=127.0.0.1 ;;
            *) probe_host="${host#[}"; probe_host="${probe_host%]}" ;;
        esac
        ok=0
        for (( attempt=0; attempt<VERIFY_RETRY_COUNT; attempt++ )); do
            if output="$(ssh_listening_endpoints)" &&
               grep -Fxq -- "${binding}" <<< "${output}" &&
               probe_ssh_banner "${port}" "${probe_host}" >/dev/null &&
               { [[ "${host}" != '*' ]] || ! is_ipv6_enabled || probe_ssh_banner "${port}" ::1 >/dev/null; }; then
                ok=1
                break
            fi
            sleep "${VERIFY_RETRY_DELAY}"
        done
        if (( ! ok )); then
            log_error "SSH verification failed for listener ${binding}."
            return 1
        fi
        log_info "Verified SSH listener ${binding}."
    done
    output="$(ssh_listening_endpoints)" || return 1
    if [[ "${output}" != "$(printf '%s\n' "${required_bindings[@]}" | sort -u)" ]]; then
        log_error "Effective SSH listen addresses differ from the planned addresses."
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Firewall Detection, Planning, Apply, Verify, Rollback
# ---------------------------------------------------------------------------
is_ipv6_enabled() {
    if [[ -r "${IPV6_DISABLE_FILE}" ]]; then
        [[ "$(cat "${IPV6_DISABLE_FILE}" 2>/dev/null || echo 1)" == "0" ]]
    else
        return 1
    fi
}

nft_input_chains() {
    awk '
        /^[[:space:]]*table[[:space:]]/ { family=$2; table_name=$3 }
        /^[[:space:]]*chain[[:space:]]/ { chain_name=$2 }
        /hook[[:space:]]+(input|ingress)([[:space:]]|$)/ {
            print family, table_name, chain_name
        }
    '
}

iptables_cmd_has_filtering() {
    local rules
    rules="$("$1" -w 5 -S INPUT </dev/null)" || return 2
    grep -Eq -- '^-P INPUT DROP$|^-A INPUT ' <<< "${rules}"
}

detect_firewall_backend() {
    local ufw_status="" nft_rules="" family table chain code=0
    FIREWALL_BACKEND=none
    IPTABLES_V4_ACTIVE=0
    IPTABLES_V6_ACTIVE=0
    if command -v ufw >/dev/null 2>&1; then
        ufw_status="$(ufw status </dev/null)" || return 1
    fi
    if grep -qx 'Status: active' <<< "${ufw_status}"; then
        FIREWALL_BACKEND=ufw
    elif command -v firewall-cmd >/dev/null 2>&1 &&
         [[ "$(firewall-cmd --state </dev/null 2>/dev/null)" == running ]]; then
        FIREWALL_BACKEND=firewalld
    else
        if command -v iptables >/dev/null 2>&1; then
            if iptables_cmd_has_filtering iptables; then IPTABLES_V4_ACTIVE=1; else code=$?; fi
        fi
        [[ "${code}" -lt 2 ]] || return 1
        code=0
        if command -v ip6tables >/dev/null 2>&1 && is_ipv6_enabled; then
            if iptables_cmd_has_filtering ip6tables; then IPTABLES_V6_ACTIVE=1; else code=$?; fi
        fi
        [[ "${code}" -lt 2 ]] || return 1
        if (( IPTABLES_V4_ACTIVE || IPTABLES_V6_ACTIVE )); then FIREWALL_BACKEND=iptables; fi
    fi
    if command -v nft >/dev/null 2>&1; then
        nft_rules="$(nft -n list ruleset </dev/null)" || return 1
        while read -r family table chain; do
            [[ -n "${family}" ]] || continue
            if [[ "${FIREWALL_BACKEND}" == none || "${FIREWALL_BACKEND}" == nftables ]]; then
                FIREWALL_BACKEND=nftables
                continue
            fi
            case "${FIREWALL_BACKEND}:${family}:${table}:${chain}" in
                ufw:ip:filter:INPUT|ufw:ip6:filter:INPUT|                iptables:ip:filter:INPUT|iptables:ip6:filter:INPUT|firewalld:inet:firewalld:*) ;;
                *) log_error "Unrecognized additional ingress chain: ${family} ${table} ${chain}"; return 1 ;;
            esac
        done < <(nft_input_chains <<< "${nft_rules}")
    fi
    log_info "Detected firewall: ${FIREWALL_BACKEND}"
}

ufw_inventory() {
    local port="$1" family="$2" output
    output="$(ufw status numbered </dev/null)" || return 1
    grep -qx 'Status: active' <<< "${output}" || return 1
    awk -v p="${port}" -v family="${family}" '
        function matches_port(spec, parts, bounds, n, i) {
            if (spec ~ /\/udp$/) return 0
            sub(/\/tcp$/, "", spec)
            n = split(spec, parts, ",")
            for (i=1; i<=n; i++) {
                if (parts[i] ~ /^[0-9]+$/ && parts[i] + 0 == p) return 1
                if (split(parts[i], bounds, ":") == 2 &&
                    bounds[1] ~ /^[0-9]+$/ && bounds[2] ~ /^[0-9]+$/ &&
                    p >= bounds[1] + 0 && p <= bounds[2] + 0) return 1
            }
            return 0
        }
        /^\[[[:space:]]*[0-9]+\]/ {
            id = $0
            sub(/\].*/, "", id)
            gsub(/[^0-9]/, "", id)
            sub(/^\[[^]]+\][[:space:]]*/, "")
            tag = ""
            if (match($0, /[[:space:]]+#[[:space:]]*/)) {
                tag = substr($0, RSTART + RLENGTH)
                $0 = substr($0, 1, RSTART-1)
            }
            v6 = index($0, "(v6)") != 0
            if ((family == 6) != v6) next
            port_column = 0
            action_column = 0
            for (i=1; i<=NF; i++) {
                if (port_column == 0 && matches_port($i)) port_column = i
                if ($i ~ /^(ALLOW|DENY|REJECT|LIMIT)$/) { action_column = i; break }
            }
            if (!port_column || !action_column || $(action_column+1) ~ /^(OUT|FWD)$/) next
            destination_columns = v6 ? 2 : 1
            source_column = action_column+1
            if ($(source_column) == "IN") source_column++
            if (port_column == 1 && action_column == destination_columns+1 &&
                $action_column == "ALLOW" && $(source_column) == "Anywhere" &&
                (NF == source_column || (v6 && NF == source_column+1 && $NF == "(v6)"))) {
                printf "allow\t%s\t%s\n", id, tag
            } else {
                print "restricted"
            }
        }
    ' <<< "${output}"
}

ufw_rule_state() {
    local result
    result="$(ufw_inventory "$1" "$2")" || return 1
    if grep -qx restricted <<< "${result}"; then
        printf restricted
    elif grep -q $'^allow\t' <<< "${result}"; then
        printf present
    else
        printf absent
    fi
}

ufw_policy_check() {
    local port="$1" family="$2" command=iptables rules
    if [[ "${family}" == 6 ]]; then command=ip6tables; fi
    rules="$("${command}" -w -S </dev/null)" || return 1
    # UFW status omits before/after policy and only describes the user rules.
    if awk -v p="${port}" '
        function covers(spec, parts, range, n, j) {
            if (spec == "") return 1
            n=split(spec, parts, ",")
            for (j=1; j<=n; j++) {
                if (parts[j] == p) return 1
                if (split(parts[j], range, ":")==2 && p>=range[1]+0 && p<=range[2]+0) return 1
            }
            return 0
        }
        $1=="-A" && ($2=="INPUT" || $2 ~ /^ufw6?-(before|after|user|reject|skip-to-policy)-input$/) {
            proto=""; ports=""; action=""; states=""; negated=0; scoped=0; routing_header=0
            for (i=3; i<NF; i++) {
                if ($i=="-p") proto=$(i+1)
                if ($i=="--dport" || $i=="--dports") ports=$(i+1)
                if ($i=="--ctstate" || $i=="--state") states=$(i+1)
                if ($i=="-s" || $i=="-d" || $i=="-i") scoped=1
                if ($i=="--rt-type" && $(i+1)=="0") routing_header=1
                if ($i=="!") negated=1
                if ($i=="-j") action=$(i+1)
            }
            if (!negated && proto!="" && proto !~ /^(tcp|all)$/) next
            if (!negated && states!="" && states !~ /(^|,)NEW(,|$)/) next
            if (!negated && !covers(ports)) next
            if (routing_header && !negated) next
            if ($2 ~ /^ufw6?-(reject|skip-to-policy)-input$/ && $3=="-j" && !negated) next
            if (action~/^(DROP|REJECT|ufw6?-user-limit)$/ ||
                (action=="ACCEPT" && ports!="" && (scoped || negated))) found=1
        }
        END { exit !found }
    ' <<< "${rules}"; then
        log_error "Kernel firewall policy restricts TCP port ${port} (IPv${family})."
        return 1
    fi

}

firewalld_zone() {
    local default zones rich zone layer help policies policy
    local args
    default="$(firewall-cmd --get-default-zone </dev/null)" || return 1
    zones="$(firewall-cmd --get-active-zones </dev/null)" || return 1
    zones="$(awk '/^[^[:space:]]/ { print $1 }' <<< "${zones}")" || return 1
    if [[ -n "${zones}" && "${zones}" != "${default}" ]]; then
        log_error "Multiple or non-default firewalld ingress zones require review."
        return 1
    fi
    zone="${default}"
    [[ "${zone}" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    for layer in runtime permanent; do
        args=("--zone=${zone}")
        [[ "${layer}" != permanent ]] || args+=(--permanent)
        rich="$(firewall-cmd "${args[@]}" --list-rich-rules </dev/null)" || return 1
        if [[ -n "${rich}" ]]; then
            log_error "Cannot infer access through firewalld rich rules in ${zone} (${layer})."
            return 1
        fi
    done
    help="$(firewall-cmd --help </dev/null)" || return 1
    if grep -Fq -- --get-active-policies <<< "${help}"; then
        policies="$(firewall-cmd --get-active-policies </dev/null)" || return 1
        while read -r policy _; do
            if [[ -n "${policy}" && "${policy}" != allow-host-ipv6 && "${policy}" != 'ingress-zones:' && "${policy}" != 'egress-zones:' ]]; then
                log_error "Cannot infer access with active firewalld policy ${policy}."
                return 1
            fi
        done <<< "${policies}"
    fi
    printf '%s' "${zone}"
}

firewalld_port_state() {
    local zone="$1" layer="$2" port="$3" output code=0
    local args=("--zone=${zone}")
    [[ "${layer}" != permanent ]] || args+=(--permanent)
    output="$(firewall-cmd "${args[@]}" "--query-port=${port}/tcp" </dev/null)" || code=$?
    case "${code}:${output}" in
        0:yes) printf present ;;
        1:no) printf absent ;;
        *) return 1 ;;
    esac
}

plan_managed_firewall_rules() {
    local port family zone layer state
    local families=(4)
    case "${FIREWALL_BACKEND}" in
        ufw)
            if is_ipv6_enabled && grep -Eiq '^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*yes([[:space:]]|$)' "${UFW_DEFAULT_FILE}"; then
                families+=(6)
            fi
            for port in "${TARGET_PORTS[@]}"; do
                for family in "${families[@]}"; do
                    ufw_policy_check "${port}" "${family}" || return 1
                    state="$(ufw_rule_state "${port}" "${family}")" || return 1
                    case "${state}" in
                        absent) FW_PLANNED_RULES+=("ufw|${family}|${port}"); FW_PORTS_TO_ADD+=("${port}") ;;
                        present) ;;
                        *) log_error "UFW limits TCP port ${port} (IPv${family})."; return 1 ;;
                    esac
                done
            done
            ;;
        firewalld)
            zone="$(firewalld_zone)" || return 1
            for port in "${TARGET_PORTS[@]}"; do
                for layer in runtime permanent; do
                    state="$(firewalld_port_state "${zone}" "${layer}" "${port}")" || return 1
                    if [[ "${state}" == absent ]]; then
                        FW_PLANNED_RULES+=("firewalld|${zone}|${layer}|${port}")
                        FW_PORTS_TO_ADD+=("${port}")
                    fi
                done
            done
            ;;
    esac
}

apply_managed_firewall_rules() {
    local action kind item layer port state source tag response code
    local args
    for action in "${FW_PLANNED_RULES[@]}"; do
        IFS='|' read -r kind item layer port <<< "${action}"
        if [[ "${kind}" == ufw ]]; then
            port="${layer}"
            state="$(ufw_rule_state "${port}" "${item}")" || return 1
            [[ "${state}" == absent ]] || return 1
            source=0.0.0.0/0
            [[ "${item}" != 6 ]] || source=::/0
            tag="$(rule_tag "ufw-${item}-${port}")"
            record_intent rule "${action}" absent "${tag}" || return 1
            ufw allow proto tcp from "${source}" to any port "${port}" comment "${tag}" </dev/null || return 1
            state="$(ufw_inventory "${port}" "${item}")" || return 1
            awk -F '\t' -v tag="${tag}" '$1=="allow" && $3==tag { n++ } END {exit(n != 1)}' <<< "${state}" || return 1
        else
            state="$(firewalld_port_state "${item}" "${layer}" "${port}")" || return 1
            [[ "${state}" == absent ]] || return 1
            args=("--zone=${item}")
            [[ "${layer}" != permanent ]] || args+=(--permanent)
            record_intent rule "${action}" absent present || return 1
            code=0
            response="$(firewall-cmd "${args[@]}" "--add-port=${port}/tcp" </dev/null 2>&1)" || code=$?
            if [[ "${response}" == *ALREADY_ENABLED* ]]; then
                # firewalld can treat a concurrent administrator's addition as our success.
                printf -v 'RULE_INTENTS[-1]' '%s\tabsent\tambiguous' "${action}"
                write_manifest || return 1
                log_error "Concurrent addition of TCP port ${port} in firewalld."
                return 1
            fi
            if (( code )); then log_error "${response}"; return 1; fi
            [[ "$(firewalld_port_state "${item}" "${layer}" "${port}")" == present ]] || return 1
        fi
        array_contains "${port}" "${FW_ADDED_PORTS[@]}" || FW_ADDED_PORTS+=("${port}")
    done
}

restore_managed_firewall_rule() {
    local resource="$1" after="$2" kind item layer port state number source
    local args
    IFS='|' read -r kind item layer port <<< "${resource}"
    case "${kind}" in
        ufw)
            port="${layer}"
            [[ "${item}" =~ ^[46]$ && "${port}" =~ ^[0-9]{1,5}$ && "${after}" == "${SCRIPT_NAME}-"* ]] || return 1
            state="$(ufw_inventory "${port}" "${item}")" || return 1
            number="$(awk -F '\t' -v tag="${after}" '$1=="allow" && $3==tag {print $2}' <<< "${state}")" || return 1
            if [[ -z "${number}" ]]; then
                state="$(ufw status numbered </dev/null)" || return 1
                if grep -Fq -- "# ${after}" <<< "${state}"; then return 1; fi
                return 0
            fi
            [[ "${number}" =~ ^[0-9]+$ ]] || return 1
            source=0.0.0.0/0
            [[ "${item}" != 6 ]] || source=::/0
            ufw --force delete allow proto tcp from "${source}" to any port "${port}" </dev/null || return 1
            state="$(ufw status numbered </dev/null)" || return 1
            ! grep -Fq -- "# ${after}" <<< "${state}"
            ;;
        firewalld)
            [[ "${after}" == present ]] || return 1
            [[ "${item}" =~ ^[a-zA-Z0-9_-]+$ && "${layer}" =~ ^(runtime|permanent)$ && "${port}" =~ ^[0-9]{1,5}$ ]] || return 1
            state="$(firewalld_port_state "${item}" "${layer}" "${port}")" || return 1
            [[ "${state}" == present ]] || return 0
            args=("--zone=${item}")
            [[ "${layer}" != permanent ]] || args+=(--permanent)
            firewall-cmd "${args[@]}" "--remove-port=${port}/tcp" </dev/null || return 1
            [[ "$(firewalld_port_state "${item}" "${layer}" "${port}")" == absent ]]
            ;;
        *) return 1 ;;
    esac
}

# Inspect only rules that can govern new inbound TCP traffic. The two
# outputs are the state and the position of a terminal default reject, if any.
iptables_input_policy() {
    local port="$1"
    awk -v p="${port}" '
        function matches_port(spec, values, bounds, i, count) {
            count=split(spec, values, ",")
            for (i=1; i<=count; i++) {
                if (values[i] == p) return 1
                if (split(values[i], bounds, ":") == 2 && p>=bounds[1]+0 && p<=bounds[2]+0) return 1
            }
            return 0
        }
        $1 == "-P" && $2 == "INPUT" { policy=$3 }
        $1 == "-A" && $2 == "INPUT" {
            pos++
            proto=""; portspec=""; verdict=""; qualifier=0; state=""; negated=0
            for (i=3; i<=NF; i++) {
                if ($i=="-p") proto=$(++i)
                else if ($i=="--dport" || $i=="--dports") portspec=$(++i)
                else if ($i=="-j") verdict=$(++i)
                else if ($i=="--state" || $i=="--ctstate") state=$(++i)
                else if ($i=="-m" && $(i+1) ~ /^(tcp|multiport|state|conntrack|comment)$/) i++
                else if ($i=="--comment") {
                    i++
                    if ($i ~ /^"/ && $i !~ /"$/) while (i<NF && $i !~ /"$/) i++
                }
                else if ($i=="--reject-with") i++
                else if ($i=="!") negated=1
                else qualifier=1
            }
            if (negated) { restricted=1; exit }
            if (proto != "" && proto !~ /^(tcp|all)$/) next
            if (state != "" && state !~ /(^|,)NEW(,|$)/) next
            if (portspec != "" && !matches_port(portspec)) next
            if (verdict=="LOG" || verdict=="NFLOG") next
            if (verdict=="ACCEPT" && !qualifier) { allowed=1; exit }
            if (verdict ~ /^(DROP|REJECT)$/ && !qualifier && state=="" && portspec=="" && proto=="") { terminal=pos; exit }
            if (verdict=="ACCEPT" && qualifier && portspec=="") next
            restricted=1; exit
        }
        END {
            if (restricted || (policy !~ /^(ACCEPT|DROP)$/)) print "restricted"
            else if (allowed || (policy=="ACCEPT" && !terminal)) print "present"
            else if (terminal) print "insert " terminal
            else print "append"
        }
    '
}

iptables_persistent_policy() {
    local port="$1" path="$2"
    awk '
        /^\*filter$/ { inside=1 }
        inside && /^:INPUT / { print "-P INPUT " $2 }
        inside && /^-A INPUT / { print }
        inside && /^COMMIT$/ { exit }
    ' "${path}" | iptables_input_policy "${port}"
}

nft_chain_policy() {
    local port="$1"
    awk -v p="${port}" '
        function matches_port(expr, values, bounds, i, count) {
            gsub(/[{}[:space:]]/, "", expr)
            count=split(expr, values, ",")
            for (i=1; i<=count; i++) {
                if (values[i]==p) return 1
                if (split(values[i], bounds, "-")==2 && p>=bounds[1]+0 && p<=bounds[2]+0) return 1
            }
            return 0
        }
        {
            raw=$0
            handle=""
            if (match(raw, /# handle [0-9]+$/)) handle=substr(raw, RSTART+9)
            sub(/[[:space:]]*#.*/, "", raw)
            sub(/[[:space:]]+comment[[:space:]].*$/, "", raw)
            sub(/^[[:space:]]+/, "", raw)
            sub(/[[:space:]]+$/, "", raw)
            if (raw ~ /^type .* hook input / || raw ~ /^type .* hook ingress /) {
                policy = raw ~ /policy drop/ ? "drop" : "accept"
                if (raw !~ /^type filter .* hook input / && raw !~ /^type filter hook input /) restricted=1
                next
            }
            if (raw ~ /^(table |chain |[{}]$|$)/) next
            if (raw ~ /(^|[[:space:]])(jump|goto|vmap|return|queue)([[:space:]]|$)/ || raw ~ / != /) { restricted=1; exit }
            if (raw ~ /^ct state (invalid|established|related|established,related|established, related) (accept|drop|reject)$/) next
            if (raw ~ / (drop|reject)( |$)/ || raw ~ /^(drop|reject)( |$)/ || raw ~ / accept$/) {
                if (raw ~ /^(drop|reject)( |$)/) {
                    if (handle != "") terminal=handle; else restricted=1
                    exit
                }
                if (raw=="accept") { allowed=1; exit }
                if (raw ~ /tcp dport /) {
                    expr=raw
                    sub(/^.*tcp dport /, "", expr)
                    sub(/[[:space:]]+(accept|drop|reject).*$/, "", expr)
                    if (expr !~ /^[0-9{},[:space:]-]+$/) { restricted=1; exit }
                    if (!matches_port(expr)) next
                    if (raw ~ /^tcp dport / && raw ~ / accept$/) { allowed=1; exit }
                    restricted=1
                    exit
                }
                if (raw ~ / (drop|reject)( |$)/ && raw !~ /^(ip6? (protocol|nexthdr) (icmp|ipv6-icmp)|icmp6? type) /) {
                    restricted=1
                    exit
                }
            }
        }
        END {
            if (restricted || !policy) print "restricted"
            else if (allowed || (policy=="accept" && !terminal)) print "present"
            else if (terminal) print "insert " terminal
            else print "append"
        }
    '
}

nft_chain_status() {
    local port="$1"
    shift
    nft -n -a list chain "$@" </dev/null | nft_chain_policy "${port}"
}

nft_static_chain() {
    local wanted_family="$1" wanted_table="$2" wanted_chain="$3"
    awk -v f="${wanted_family}" -v t="${wanted_table}" -v c="${wanted_chain}" '
        /^[[:space:]]*include[[:space:]]/ { unsupported=1 }
        /^[[:space:]]*table[[:space:]]/ { table_ok=($2==f && $3==t) }
        /^[[:space:]]*chain[[:space:]]/ {
            in_chain=table_ok && $2==c
            if (in_chain) found++
        }
        in_chain && /^[[:space:]]*}/ { in_chain=0 }
        in_chain { print }
        END { if (unsupported || found != 1) exit 1 }
    ' "${NFT_CONF_FILE}"
}

plan_native_firewall_rules() {
    local rules chains family table chain port status persistent path bin static
    if [[ "${FIREWALL_BACKEND}" == nftables ]]; then
        rules="$(nft -n list ruleset </dev/null)" || return 1
        chains="$(nft_input_chains <<< "${rules}")" || return 1
        [[ -n "${chains}" ]] || return 1
        while read -r family table chain; do
            if [[ ! "${family}" =~ ^(inet|ip|ip6)$ || ! "${table}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ||
                  ! "${chain}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
                log_error "Unsupported nftables input chain: ${family} ${table} ${chain}"
                return 1
            fi
            for port in "${TARGET_PORTS[@]}"; do
                status="$(nft_chain_status "${port}" "${family}" "${table}" "${chain}")" || return 1
                case "${status}" in
                    present) ;;
                    append|'insert '*)
                        FW_PLANNED_RULES+=("nftables|${family}|${table}|${chain}|${port}")
                        FW_PORTS_TO_ADD+=("${port}") ;;
                    *) log_error "Cannot safely verify TCP port ${port} in nftables chain ${chain}."; return 1 ;;
                esac
                if [[ -f "${NFT_CONF_FILE}" ]]; then
                    static="$(nft_static_chain "${family}" "${table}" "${chain}")" || {
                        log_error "Cannot verify the persisted nftables chain ${chain} in ${NFT_CONF_FILE}."
                        return 1
                    }
                    persistent="$(nft_chain_policy "${port}" <<< "${static}")" || return 1
                    case "${persistent}" in
                        present) ;;
                        append)
                            FW_PERSIST_RULES+=("nftables|${family}|${table}|${chain}|${port}")
                            FW_PORTS_TO_ADD+=("${port}") ;;
                        *) log_error "Cannot safely persist TCP port ${port} in nftables chain ${chain}."; return 1 ;;
                    esac
                fi
            done
        done <<< "${chains}"
        return 0
    fi
    for family in 4 6; do
        if [[ "${family}" == 4 ]]; then
            (( IPTABLES_V4_ACTIVE )) || continue
            path="${IPTABLES_RULES_V4}"
            bin=iptables
        else
            (( IPTABLES_V6_ACTIVE )) || continue
            path="${IPTABLES_RULES_V6}"
            bin=ip6tables
        fi
        rules="$("${bin}" -w 5 -S INPUT </dev/null)" || return 1
        for port in "${TARGET_PORTS[@]}"; do
            status="$(iptables_input_policy "${port}" <<< "${rules}")" || return 1
            case "${status}" in
                present) ;;
                append|'insert '*)
                    FW_PLANNED_RULES+=("iptables|${family}|${port}")
                    FW_PORTS_TO_ADD+=("${port}") ;;
                *) log_error "Cannot safely verify TCP port ${port} in IPv${family} INPUT."; return 1 ;;
            esac
            if [[ -f "${path}" ]]; then
                persistent="$(iptables_persistent_policy "${port}" "${path}")" || return 1
                case "${persistent}" in
                    present) ;;
                    append|'insert '*)
                        FW_PERSIST_RULES+=("iptables|${family}|${port}")
                        FW_PORTS_TO_ADD+=("${port}") ;;
                    *) log_error "Cannot safely persist TCP port ${port} in ${path}."; return 1 ;;
                esac
            fi
        done
    done
}

rule_tag() {
    printf '%s-%s-%s' "${SCRIPT_NAME}" "${CURRENT_BACKUP_DIR##*/}" "$1"
}

nft_owned_handle() {
    local tag="$1" port="$2"
    shift 2
    nft -n -a list chain "$@" </dev/null | awk -v tag="${tag}" -v port="${port}" '
        index($0, sprintf("comment %c%s%c", 34, tag, 34)) {
            if ($1=="tcp" && $2=="dport" && $3==port && $4=="accept" && $(NF-1)=="handle" && $NF~/^[0-9]+$/) {
                found++
                handle=$NF
            } else conflict=1
        }
        END {
            if (conflict || found>1) exit 1
            if (found) print handle
        }
    '
}

apply_native_runtime_rules() {
    local entry kind family table chain port tag code state add position bin batch=""
    local rule
    for entry in "${FW_PLANNED_RULES[@]}"; do
        if [[ "${FIREWALL_BACKEND}" == nftables ]]; then
            IFS='|' read -r kind family table chain port <<< "${entry}"
            tag="$(rule_tag "${port}")"
            state="$(nft_chain_status "${port}" "${family}" "${table}" "${chain}")" || return 1
            case "${state}" in
                append) add=add; position="" ;;
                'insert '*) add=insert; position=" handle ${state#* }" ;;
                *) return 1 ;;
            esac
            record_intent rule "${entry}" absent "${tag}" || return 1
            printf -v rule '%s rule %s %s %s%s tcp dport %s accept comment "%s"\n'                 "${add}" "${family}" "${table}" "${chain}" "${position}" "${port}" "${tag}"
            batch+="${rule}"
        else
            IFS='|' read -r kind family port <<< "${entry}"
            bin=iptables
            [[ "${family}" == 4 ]] || bin=ip6tables
            tag="$(rule_tag "${family}-${port}")"
            state="$("${bin}" -w 5 -S INPUT </dev/null | iptables_input_policy "${port}")" || return 1
            local args
            case "${state}" in
                append) args=(-A INPUT) ;;
                'insert '*) args=(-I INPUT "${state#* }") ;;
                *) return 1 ;;
            esac
            record_intent rule "${entry}" absent "${tag}" || return 1
            "${bin}" -w 5 "${args[@]}" -p tcp --dport "${port}" -m comment --comment "${tag}" -j ACCEPT </dev/null || return 1
            code=0
            "${bin}" -w 5 -C INPUT -p tcp --dport "${port}" -m comment --comment "${tag}" -j ACCEPT </dev/null || code=$?
            [[ "${code}" -eq 0 ]] || return 1
        fi
        array_contains "${port}" "${FW_ADDED_PORTS[@]}" || FW_ADDED_PORTS+=("${port}")
    done
    if [[ -n "${batch}" ]]; then
        nft -f - <<< "${batch}" || return 1
    fi
}

render_iptables_persistence() {
    local path="$1" rules="$2"
    SSH_PORT_RULES="${rules}" awk '
        /^\*filter$/ { filter=1 }
        filter && !written && (/^-A INPUT -j (DROP|REJECT)([[:space:]]|$)/ || /^COMMIT$/) {
            printf "%s", ENVIRON["SSH_PORT_RULES"]
            written=1
        }
        /^COMMIT$/ { filter=0 }
        { print }
        END { if (!written) exit 1 }
    ' "${path}"
}

render_nft_persistence() {
    local additions="$1"
    SSH_PORT_RULES="${additions}" awk '
        BEGIN {
            count=split(ENVIRON["SSH_PORT_RULES"], rules, "\n")
            for (i=1; i<=count; i++) {
                if (rules[i]=="") continue
                split(rules[i], parts, "|")
                key=parts[1] "|" parts[2] "|" parts[3]
                ruleset[key]=ruleset[key] "        tcp dport " parts[4] " accept comment \"" parts[5] "\"\n"
            }
        }
        {
            text=$0
            sub(/^[[:space:]]+/, "", text)
            split(text, words, /[[:space:]]+/)
            if (words[1]=="table") { family=words[2]; table_name=words[3] }
            if (words[1]=="chain") key=family "|" table_name "|" words[2]
            if (text ~ /^}[[:space:]]*$/ && key!="") {
                if (key in ruleset) { printf "%s", ruleset[key]; delete ruleset[key] }
                key=""
            }
            print
        }
        END { for (key in ruleset) exit 1 }
    ' "${NFT_CONF_FILE}"
}

persist_native_firewall_rules() {
    local entry kind family table chain port path candidate bin rule tag
    local nft_rules="" ipv4_rules="" ipv6_rules=""
    for entry in "${FW_PERSIST_RULES[@]}"; do
        if [[ "${FIREWALL_BACKEND}" == nftables ]]; then
            IFS='|' read -r kind family table chain port <<< "${entry}"
            tag="$(rule_tag "${port}")"
            printf -v rule '%s|%s|%s|%s|%s\n' "${family}" "${table}" "${chain}" "${port}" "${tag}"
            nft_rules+="${rule}"
        else
            IFS='|' read -r kind family port <<< "${entry}"
            tag="$(rule_tag "${family}-${port}")"
            printf -v rule -- '-A INPUT -p tcp -m tcp --dport %s -m comment --comment "%s" -j ACCEPT\n' "${port}" "${tag}"
            if [[ "${family}" == 4 ]]; then ipv4_rules+="${rule}"; else ipv6_rules+="${rule}"; fi
        fi
    done
    if [[ -n "${nft_rules}" ]]; then
        path="${NFT_CONF_FILE}"
        make_temp_file candidate "${path%/*}" || return 1
        render_nft_persistence "${nft_rules}" > "${candidate}" || return 1
        nft -c -f "${candidate}" </dev/null || return 1
        replace_managed_file "${path}" "${candidate}" || return 1
    fi
    for family in 4 6; do
        if [[ "${family}" == 4 ]]; then
            path="${IPTABLES_RULES_V4}"; bin=iptables-restore; rule="${ipv4_rules}"
        else
            path="${IPTABLES_RULES_V6}"; bin=ip6tables-restore; rule="${ipv6_rules}"
        fi
        [[ -n "${rule}" ]] || continue
        make_temp_file candidate "${path%/*}" || return 1
        render_iptables_persistence "${path}" "${rule}" > "${candidate}" || return 1
        "${bin}" --test < "${candidate}" || return 1
        replace_managed_file "${path}" "${candidate}" || return 1
    done
}

plan_firewall_changes() {
    FW_PORTS_TO_ADD=()
    FW_PLANNED_RULES=()
    FW_PERSIST_RULES=()
    case "${FIREWALL_BACKEND}" in
        ufw|firewalld) plan_managed_firewall_rules ;;
        nftables|iptables) plan_native_firewall_rules ;;
        none) return 0 ;;
    esac
}

apply_firewall_rules() {
    case "${FIREWALL_BACKEND}" in
        ufw|firewalld) apply_managed_firewall_rules ;;
        nftables|iptables)
            persist_native_firewall_rules && apply_native_runtime_rules
            ;;
        none) return 0 ;;
    esac
}

verify_firewall_rules() {
    plan_firewall_changes || return 1
    if [[ "${#FW_PORTS_TO_ADD[@]}" -ne 0 ]]; then
        log_error "Firewall rules are incomplete: $(join_by ', ' "${FW_PORTS_TO_ADD[@]}")."
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Snapshot & Manifest Management
# ---------------------------------------------------------------------------
create_snapshot() {
    local ts
    ts="$(date '+%Y%m%d-%H%M%S')" || return 1
    [[ ! -L "${BACKUP_BASE_DIR}" ]] || return 1
    (umask 077; mkdir -p "${BACKUP_BASE_DIR}") || return 1
    [[ -O "${BACKUP_BASE_DIR}" && "$(stat -c '%a:%u:%g' -- "${BACKUP_BASE_DIR}")" == 700:* ]] || return 1
    PREVIOUS_LATEST="$(latest_target)"
    CURRENT_BACKUP_DIR="$(mktemp -d "${BACKUP_BASE_DIR}/${ts}-XXXXXX")" || return 1
    mkdir -m 0700 "${CURRENT_BACKUP_DIR}/files" "${CURRENT_BACKUP_DIR}/firewall" || return 1
    write_manifest || return 1
    log_info "Created backup snapshot: ${CURRENT_BACKUP_DIR}"
}

latest_target() {
    readlink "${BACKUP_BASE_DIR}/latest" 2>/dev/null || true
}

publish_latest() {
    local target="$1" stage
    if [[ -z "${target}" ]]; then
        rm -f -- "${BACKUP_BASE_DIR}/latest"
        return
    fi
    stage="$(mktemp -d "${BACKUP_BASE_DIR}/.publish.XXXXXX")" || return 1
    if ! ln -s -- "${target}" "${stage}/latest"; then
        rmdir "${stage}"
        return 1
    fi
    local result=0
    mv -fT -- "${stage}/latest" "${BACKUP_BASE_DIR}/latest" || result=1
    [[ ! -L "${stage}/latest" ]] || rm -f -- "${stage}/latest"
    rmdir "${stage}" || true
    return "${result}"
}

write_pending() {
    local action="$1" directory="$2" pending_stage before after
    before="$(latest_target)"
    after="${directory}"
    if [[ "${action}" == rollback ]]; then after="${PREVIOUS_LATEST}"; fi
    make_temp_file pending_stage "${BACKUP_BASE_DIR}" || return 1
    printf '%s\n%s\n%s\n%s\n' "${action}" "${directory}" "${before}" "${after}" > "${pending_stage}" || return 1
    mv -f -- "${pending_stage}" "${BACKUP_BASE_DIR}/pending"
}

clear_pending() {
    rm -f -- "${BACKUP_BASE_DIR}/pending"
}

trusted_snapshot() {
    local directory="$1"
    [[ "${directory%/*}" == "${BACKUP_BASE_DIR}" && "${directory##*/}" =~ ^[0-9]{8}-[0-9]{6}-[a-zA-Z0-9]+$ &&
       -d "${directory}" && ! -L "${directory}" && -O "${directory}" &&
       -f "${directory}/manifest.env" && ! -L "${directory}/manifest.env" && -O "${directory}/manifest.env" ]]
}

file_state() {
    local path="$1" digest mode
    if [[ ! -e "${path}" && ! -L "${path}" ]]; then
        printf 'absent'
        return
    fi
    [[ -f "${path}" && ! -L "${path}" ]] || return 1
    digest="$(sha256sum < "${path}")" || return 1
    mode="$(stat -c '%a:%u:%g' -- "${path}")" || return 1
    printf '%s:%s' "${digest%% *}" "${mode}"
}

allowed_managed_file() {
    case "$1" in
        "${SSHD_CONFIG_FILE}"|"${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"|        "${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}"|        "${NFT_CONF_FILE}"|"${IPTABLES_RULES_V4}"|"${IPTABLES_RULES_V6}") return 0 ;;
        *) return 1 ;;
    esac
}

record_intent() {
    local kind="$1" target="$2" before="$3" after="$4" entry
    printf -v entry '%s\t%s\t%s' "${target}" "${before}" "${after}"
    case "${kind}" in
        file) FILE_INTENTS+=("${entry}") ;;
        rule) RULE_INTENTS+=("${entry}") ;;
        *) return 1 ;;
    esac
    write_manifest
}

replace_managed_file() {
    local target="$1" candidate="$2" before after saved owner
    allowed_managed_file "${target}" || return 1
    before="$(file_state "${target}")" || return 1
    if [[ "${candidate}" == "-" ]]; then
        after=absent
    else
        if [[ "${before}" != absent ]]; then
            chmod --reference="${target}" "${candidate}" || return 1
            owner="$(stat -c '%u:%g' -- "${target}")" || return 1
            if [[ "$(stat -c '%u:%g' -- "${candidate}")" != "${owner}" ]]; then
                chown "${owner}" "${candidate}" || return 1
            fi
        fi
        after="$(file_state "${candidate}")" || return 1
    fi
    [[ "${before}" != "${after}" ]] || return 0
    if [[ "${before}" != absent ]]; then
        saved="${CURRENT_BACKUP_DIR}/files${target}"
        mkdir -p -- "${saved%/*}" && cp -a -- "${target}" "${saved}" || return 1
        [[ "$(file_state "${saved}")" == "${before}" ]] || return 1
    fi
    record_intent file "${target}" "${before}" "${after}" || return 1
    [[ "$(file_state "${target}")" == "${before}" ]] || return 1
    if [[ "${after}" == absent ]]; then
        rm -- "${target}" || return 1
    else
        mv -fT -- "${candidate}" "${target}" || return 1
    fi
    [[ "$(file_state "${target}")" == "${after}" ]]
}

restore_managed_file() {
    local directory="$1" target="$2" before="$3" after="$4" current saved replacement
    allowed_managed_file "${target}" || return 1
    current="$(file_state "${target}")" || return 1
    [[ "${current}" != "${before}" ]] || return 0
    if [[ "${current}" != "${after}" ]]; then
        log_error "File changed since apply; leaving it in place: ${target}"
        return 1
    fi
    if [[ "${before}" == absent ]]; then
        [[ "$(file_state "${target}")" == "${current}" ]] || return 1
        rm -- "${target}" || return 1
    else
        saved="${directory}/files${target}"
        [[ "$(file_state "${saved}")" == "${before}" ]] || return 1
        make_temp_file replacement "${target%/*}" || return 1
        cp -a -- "${saved}" "${replacement}" || return 1
        [[ "$(file_state "${target}")" == "${current}" ]] || return 1
        mv -fT -- "${replacement}" "${target}" || return 1
    fi
    [[ "$(file_state "${target}")" == "${before}" ]]
}

write_manifest() {
    [[ -n "${CURRENT_BACKUP_DIR}" && -d "${CURRENT_BACKUP_DIR}" ]] || return 0
    local manifest="${CURRENT_BACKUP_DIR}/manifest.env"
    local tmp="${manifest}.tmp"
    {
        printf 'MANIFEST_VERSION=2\n'
        printf 'PREVIOUS_LATEST=%s\n' "${PREVIOUS_LATEST}"
        printf 'SSH_RELOAD_STARTED=%s\nSSH_MANAGER_CHANGED=%s\n' "${SSH_RELOAD_STARTED}" "${SSH_MANAGER_CHANGED}"
        local binding
        for binding in "${SSH_ORIGINAL_BINDINGS[@]}"; do printf 'SSH_ORIGINAL_BINDING=%s\n' "${binding}"; done
        printf 'SSH_MODE=%s\n' "${SSH_MODE}"
        printf 'SSH_SERVICE_UNIT=%s\n' "${SSH_SERVICE_UNIT}"
        printf 'SSH_SOCKET_UNIT=%s\n' "${SSH_SOCKET_UNIT}"
        printf 'SSH_SOCKET_WAS_ACTIVE=%s\n' "${SSH_SOCKET_WAS_ACTIVE}"
        printf 'SSH_SERVICE_WAS_ACTIVE=%s\n' "${SSH_SERVICE_WAS_ACTIVE}"
        printf 'SSHD_STRATEGY=%s\n' "${SSHD_STRATEGY}"
        printf 'FIREWALL_BACKEND=%s\n' "${FIREWALL_BACKEND}"
        printf 'IPTABLES_V4_ACTIVE=%s\n' "${IPTABLES_V4_ACTIVE}"
        printf 'IPTABLES_V6_ACTIVE=%s\n' "${IPTABLES_V6_ACTIVE}"
        printf 'ORIGINAL_PORTS=%s\n' "$(join_by ',' "${ORIGINAL_PORTS[@]+"${ORIGINAL_PORTS[@]}"}")"
        printf 'DESIRED_PORTS=%s\n' "$(join_by ',' "${DESIRED_PORTS[@]+"${DESIRED_PORTS[@]}"}")"
        printf 'FW_ADDED_PORTS=%s\n' "$(join_by ',' "${FW_ADDED_PORTS[@]+"${FW_ADDED_PORTS[@]}"}")"
        local f
        for f in "${FILE_INTENTS[@]}"; do printf 'FILE_INTENT=%s\n' "${f}"; done
        for f in "${RULE_INTENTS[@]}"; do printf 'RULE_INTENT=%s\n' "${f}"; done
        for f in "${CREATED_FILES[@]+"${CREATED_FILES[@]}"}"; do
            printf 'CREATED_FILE=%s\n' "${f}"
        done
        for f in "${MODIFIED_FILES[@]+"${MODIFIED_FILES[@]}"}"; do
            printf 'MODIFIED_FILE=%s\n' "${f}"
        done
    } > "${tmp}" || return 1
    chmod 0600 "${tmp}" || return 1
    mv -f -- "${tmp}" "${manifest}"
}

load_manifest() {
    local backup_dir="$1"
    local manifest="${backup_dir}/manifest.env"
    [[ -r "${manifest}" ]] || die "Manifest file not found or unreadable: ${manifest}"

    FILE_INTENTS=()
    RULE_INTENTS=()
    SSH_ORIGINAL_BINDINGS=()
    CREATED_FILES=()
    MODIFIED_FILES=()
    FW_ADDED_PORTS=()
    ORIGINAL_PORTS=()
    DESIRED_PORTS=()

    local key val item
    while IFS='=' read -r key val || [[ -n "${key}" ]]; do
        [[ -z "${key}" || "${key}" == \#* ]] && continue
        case "${key}" in
            SSH_MODE)               SSH_MODE="${val}" ;;
            SSH_SERVICE_UNIT)       SSH_SERVICE_UNIT="${val}" ;;
            SSH_SOCKET_UNIT)        SSH_SOCKET_UNIT="${val}" ;;
            SSH_SOCKET_WAS_ACTIVE)  SSH_SOCKET_WAS_ACTIVE="${val}" ;;
            SSH_SERVICE_WAS_ACTIVE) SSH_SERVICE_WAS_ACTIVE="${val}" ;;
            SSHD_STRATEGY)          SSHD_STRATEGY="${val}" ;;
            FIREWALL_BACKEND)       FIREWALL_BACKEND="${val}" ;;
            IPTABLES_V4_ACTIVE)     IPTABLES_V4_ACTIVE="${val}" ;;
            IPTABLES_V6_ACTIVE)     IPTABLES_V6_ACTIVE="${val}" ;;
            ORIGINAL_PORTS)
                for item in ${val//,/ }; do
                    [[ -n "${item}" ]] && ORIGINAL_PORTS+=("${item}")
                done
                ;;
            DESIRED_PORTS)
                for item in ${val//,/ }; do
                    [[ -n "${item}" ]] && DESIRED_PORTS+=("${item}")
                done
                ;;
            FW_ADDED_PORTS)
                for item in ${val//,/ }; do
                    [[ -n "${item}" ]] && FW_ADDED_PORTS+=("${item}")
                done
                ;;
            CREATED_FILE)
                [[ -n "${val}" ]] && CREATED_FILES+=("${val}")
                ;;
            MODIFIED_FILE)
                [[ -n "${val}" ]] && MODIFIED_FILES+=("${val}")
                ;;
            MANIFEST_VERSION) MANIFEST_VERSION="${val}" ;;
            PREVIOUS_LATEST) PREVIOUS_LATEST="${val}" ;;
            SSH_RELOAD_STARTED) SSH_RELOAD_STARTED="${val}" ;;
            SSH_MANAGER_CHANGED) SSH_MANAGER_CHANGED="${val}" ;;
            SSH_ORIGINAL_BINDING) SSH_ORIGINAL_BINDINGS+=("${val}") ;;
            FILE_INTENT) FILE_INTENTS+=("${val}") ;;
            RULE_INTENT) RULE_INTENTS+=("${val}") ;;
            *) ;;
        esac
    done < "${manifest}"
}

# ---------------------------------------------------------------------------
# SSH Configuration Application & Daemon Reload
# ---------------------------------------------------------------------------
apply_sshd_config() {
    local external_ports=()
    local p
    while IFS= read -r p; do
        [[ -n "${p}" ]] && external_ports+=("${p}")
    done < <(get_external_declared_sshd_ports)

    local ports_to_write=()
    for p in "${DESIRED_PORTS[@]}"; do
        if ! array_contains "${p}" "${external_ports[@]+"${external_ports[@]}"}"; then
            ports_to_write+=("${p}")
        fi
    done

    if [[ "${SSHD_STRATEGY}" == "dropin" ]]; then
        mkdir -p "${SSHD_CONFIG_D_DIR}" || return 1
        local dropin_path="${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
        if [[ -e "${dropin_path}" || -L "${dropin_path}" ]] && ! is_managed_dropin "${dropin_path}" Port; then
            log_error "Unrecognized SSH drop-in: ${dropin_path}"
            return 1
        fi
        local tmp_dropin
        make_temp_file tmp_dropin "${dropin_path%/*}" || return 1
        {
            printf '# Managed by %s v%s\n' "${SCRIPT_NAME}" "${SCRIPT_VERSION}"
            printf '# Do not edit manually; re-run script or use --rollback.\n'
            for p in "${ports_to_write[@]+"${ports_to_write[@]}"}"; do
                printf 'Port %s\n' "${p}"
            done
        } > "${tmp_dropin}" || return 1
        chmod 0644 "${tmp_dropin}" || return 1
        replace_managed_file "${dropin_path}" "${tmp_dropin}" || return 1
        log_info "Wrote SSH drop-in config: ${dropin_path}"
    else
        if ! get_managed_block_ports >/dev/null; then
            log_error "The managed SSH config block has unfamiliar contents or markers."
            return 1
        fi
        local tmp_cfg
        make_temp_file tmp_cfg "${SSHD_CONFIG_FILE%/*}" || return 1

        local block_file
        make_temp_file block_file || return 1
        {
            printf '%s\n' "${MANAGED_BEGIN}"
            for p in "${ports_to_write[@]+"${ports_to_write[@]}"}"; do
                printf 'Port %s\n' "${p}"
            done
            printf '%s\n' "${MANAGED_END}"
        } > "${block_file}" || return 1

        # Strip any prior managed block and insert new block strictly BEFORE first Match directive
        awk -v begin="${MANAGED_BEGIN}" -v end="${MANAGED_END}" -v bfile="${block_file}" '
            function emit_block(   line) {
                while ((getline line < bfile) > 0) {
                    print line
                }
                close(bfile)
                emitted = 1
            }
            $0 == begin { in_block = 1; next }
            $0 == end   { in_block = 0; next }
            in_block    { next }
            !emitted && /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ {
                emit_block()
                print ""
            }
            { print }
            END {
                if (!emitted) {
                    print ""
                    emit_block()
                }
            }
        ' "${SSHD_CONFIG_FILE}" > "${tmp_cfg}" || return 1

        if ! validate_sshd_config "${tmp_cfg}"; then
            return 1
        fi

        replace_managed_file "${SSHD_CONFIG_FILE}" "${tmp_cfg}" || return 1
        log_info "Updated managed port block in ${SSHD_CONFIG_FILE}"
    fi

    # Final validation on actual config tree
    validate_sshd_config "${SSHD_CONFIG_FILE}"
}

is_managed_dropin() {
    local path="$1" directive="$2"
    [[ -f "${path}" && ! -L "${path}" ]] || return 1
    awk -v directive="${directive}" '
        NR == 1 && $0 !~ /^# Managed by ssh-port-setup v[0-9.]+$/ { exit 1 }
        /^#|^[[:space:]]*$/ { next }
        directive == "ListenStream" && $0 == "[Socket]" { next }
        directive == "Port" && $0 !~ /^Port [0-9]+$/ { exit 1 }
        directive == "ListenStream" && $0 !~ /^ListenStream=([0-9]+|[0-9a-fA-F.:\[\]]+:[0-9]+)$/ { exit 1 }
        NR == 1 { exit 1 }
    ' "${path}"
}

apply_systemd_socket_override() {
    [[ "${SSH_MODE}" == socket ]] || return 0
    local dropin_path="${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}"
    local output binding port host tmp_sock
    local external_ports=() planned=()
    if [[ -e "${dropin_path}" || -L "${dropin_path}" ]]; then
        if ! is_managed_dropin "${dropin_path}" ListenStream; then
            log_error "Refusing to replace an unrecognized SSH socket override: ${dropin_path}"
            return 1
        fi
    fi
    if (( SSH_SOCKET_GENERATOR )); then
        replace_managed_file "${dropin_path}" - || return 1
    else
        output="$(get_socket_external_ports)" || return 1
        if [[ -n "${output}" ]]; then mapfile -t external_ports <<< "${output}"; fi
        for port in "${DESIRED_PORTS[@]}"; do
            if array_contains "${port}" "${external_ports[@]}"; then continue; fi
            for binding in "${SOCKET_ORIGINAL_BINDINGS[@]}"; do
                host="${binding%:*}"
                binding="${host}:${port}"
                array_contains "${binding}" "${planned[@]}" || planned+=("${binding}")
            done
        done
        mkdir -p "${dropin_path%/*}" || return 1
        make_temp_file tmp_sock "${dropin_path%/*}" || return 1
        {
            printf '# Managed by %s v%s\n[Socket]\n' "${SCRIPT_NAME}" "${SCRIPT_VERSION}"
            for binding in "${planned[@]}"; do
                if [[ "${binding}" == \*:* ]]; then binding="${binding##*:}"; fi
                printf 'ListenStream=%s\n' "${binding}"
            done
        } > "${tmp_sock}" || return 1
        chmod 0644 "${tmp_sock}" || return 1
        replace_managed_file "${dropin_path}" "${tmp_sock}" || return 1
    fi

    SSH_MANAGER_CHANGED=1
    write_manifest || return 1
    systemctl daemon-reload </dev/null || return 1
    output="$(get_socket_bindings)" || return 1
    local expected=() original_port
    for port in "${DESIRED_PORTS[@]}"; do
        for binding in "${SOCKET_ORIGINAL_BINDINGS[@]}"; do
            original_port="${binding##*:}"
            if array_contains "${port}" "${ORIGINAL_PORTS[@]}" && [[ "${original_port}" != "${port}" ]]; then
                continue
            fi
            expected+=("${binding%:*}:${port}")
        done
    done
    if [[ "${output}" != "$(printf '%s\n' "${expected[@]}" | sort -u)" ]]; then
        log_error "Effective SSH socket configuration differs from the planned addresses."
        return 1
    fi

}

ssh_service_stoppable() {
    local kill_mode
    kill_mode="$(systemctl show -p KillMode --value "${SSH_SERVICE_UNIT}" </dev/null)" || return 1
    if [[ "${kill_mode}" != process ]]; then
        log_error "Cannot safely stop ${SSH_SERVICE_UNIT} with KillMode=${kill_mode}."
        return 1
    fi
}

reload_ssh_daemon() {
    case "${SSH_MODE}" in
        socket)
            # Stop ssh.service listener (KillMode=process keeps existing SSH sessions alive)
            # so ssh.socket cleanly rebinds all ListenStream ports without fd conflict.
            if systemctl is-active --quiet "${SSH_SERVICE_UNIT}" </dev/null 2>/dev/null; then
                ssh_service_stoppable || return 1
                systemctl stop "${SSH_SERVICE_UNIT}" </dev/null || return 1
            fi
            systemctl restart "${SSH_SOCKET_UNIT}" </dev/null || return 1
            if [[ "${SSH_SERVICE_WAS_ACTIVE}" == "true" ]]; then
                systemctl start "${SSH_SERVICE_UNIT}" </dev/null || return 1
            fi
            log_info "Reloaded systemd socket unit: ${SSH_SOCKET_UNIT}"
            ;;
        service)
            systemctl daemon-reload </dev/null || return 1
            if systemctl is-active --quiet "${SSH_SERVICE_UNIT}" </dev/null 2>/dev/null; then
                if ! systemctl reload "${SSH_SERVICE_UNIT}" </dev/null 2>/dev/null; then
                    ssh_service_stoppable || return 1
                    log_warn "systemctl reload ${SSH_SERVICE_UNIT} failed; falling back to restart"
                    systemctl restart "${SSH_SERVICE_UNIT}" </dev/null || return 1
                fi
            else
                systemctl start "${SSH_SERVICE_UNIT}" </dev/null || return 1
            fi
            log_info "Reloaded systemd service unit: ${SSH_SERVICE_UNIT}"
            ;;
        sysv)
            if command -v service >/dev/null 2>&1; then
                service ssh reload </dev/null 2>/dev/null || service ssh restart </dev/null || return 1
            elif [[ -x "${INIT_D_SSH}" ]]; then
                "${INIT_D_SSH}" reload </dev/null 2>/dev/null || "${INIT_D_SSH}" restart </dev/null || return 1
            else
                log_error "No service manager found to reload SSH daemon."
                return 1
            fi
            log_info "Reloaded SSH daemon via sysv"
            ;;
        *)
            log_error "Unknown SSH mode: ${SSH_MODE}"
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Transactional Rollback Engine (Auto & Manual)
# ---------------------------------------------------------------------------
restore_iptables_rule() {
    local family="$1" port="$2" tag="$3" bin=iptables rules
    [[ "${family}" =~ ^[46]$ && "${port}" =~ ^[0-9]{1,5}$ ]] || return 1
    [[ "${family}" == 4 ]] || bin=ip6tables
    rules="$("${bin}" -w 5 -S INPUT </dev/null)" || return 1
    if ! grep -Fq -- "${tag}" <<< "${rules}"; then return 0; fi
    "${bin}" -w 5 -C INPUT -p tcp --dport "${port}" -m comment --comment "${tag}" -j ACCEPT </dev/null || return 1
    "${bin}" -w 5 -D INPUT -p tcp --dport "${port}" -m comment --comment "${tag}" -j ACCEPT </dev/null || return 1
    rules="$("${bin}" -w 5 -S INPUT </dev/null)" || return 1
    ! grep -Fq -- "${tag}" <<< "${rules}"
}

rollback_firewall() {
    local i resource before tag status=0 family table chain port handle rule batch=""
    for (( i=${#RULE_INTENTS[@]}-1; i>=0; i-- )); do
        IFS=$'\t' read -r resource before tag <<< "${RULE_INTENTS[i]}"
        if [[ "${before}" != absent ]]; then status=3; continue; fi
        case "${resource}" in
            nftables\|*)
                IFS='|' read -r _ family table chain port <<< "${resource}"
                if [[ ! "${family}" =~ ^(inet|ip|ip6)$ || ! "${table}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ||
                      ! "${chain}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ || ! "${port}" =~ ^[0-9]{1,5}$ ]] ||
                   ! handle="$(nft_owned_handle "${tag}" "${port}" "${family}" "${table}" "${chain}")"; then
                    status=3
                elif [[ -n "${handle}" ]]; then
                    printf -v rule 'delete rule %s %s %s handle %s\n' "${family}" "${table}" "${chain}" "${handle}"
                    batch+="${rule}"
                fi
                ;;
            iptables\|*)
                IFS='|' read -r _ family port <<< "${resource}"
                restore_iptables_rule "${family}" "${port}" "${tag}" || status=3
                ;;
            *) restore_managed_firewall_rule "${resource}" "${tag}" || status=3 ;;
        esac
        if (( status )); then log_error "Could not fully restore firewall rule ${resource}."; fi
    done
    if [[ -n "${batch}" ]]; then
        if (( status )) || ! nft -f - <<< "${batch}"; then return 3; fi
        for resource in "${RULE_INTENTS[@]}"; do
            IFS=$'\t' read -r rule before tag <<< "${resource}"
            IFS='|' read -r _ family table chain port <<< "${rule}"
            handle="$(nft_owned_handle "${tag}" "${port}" "${family}" "${table}" "${chain}")" || return 3
            [[ -z "${handle}" ]] || return 3
        done
    fi
    return "${status}"
}

restore_ssh_service() {
    if [[ "${SSH_MODE}" == socket ]]; then systemctl daemon-reload </dev/null || return 1; fi
    reload_ssh_daemon
}

perform_rollback() {
    local backup_dir="$1" reason="$2"
    local status=0 ssh_files_ok=1 ssh_verified=0 index target before after endpoints binding original_endpoints
    original_endpoints="$(printf '%s\n' "${SSH_ORIGINAL_BINDINGS[@]}" | sort -u)"
    log_warn "Rolling back (${reason}) from ${backup_dir}"
    for (( index=${#FILE_INTENTS[@]}-1; index>=0; index-- )); do
        IFS=$'\t' read -r target before after <<< "${FILE_INTENTS[index]}"
        if ! restore_managed_file "${backup_dir}" "${target}" "${before}" "${after}"; then
            log_error "Could not restore ${target}"
            case "${target}" in
                "${SSHD_CONFIG_FILE}"|"${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"|\
                "${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}") ssh_files_ok=0 ;;
            esac
            status=3
        fi
    done
    rollback_firewall || status=3
    if (( ssh_files_ok && SSH_RELOAD_STARTED )); then
        if ! detect_sshd_binary || ! validate_sshd_config; then
            log_error "Could not restore the SSH service"
            status=3
        elif [[ "${SSH_MODE}" == sysv ]] && endpoints="$(ssh_listening_endpoints)" &&
             [[ "${endpoints}" == "${original_endpoints}" ]] &&
             verify_ssh_ports "${ORIGINAL_PORTS[@]}"; then
            # Reload and restart can both fail before signalling the running daemon.
            ssh_verified=1
        elif ! restore_ssh_service; then
            log_error "Could not restore the SSH service"
            status=3
        fi
    fi
    if (( ssh_files_ok && SSH_MANAGER_CHANGED && ! SSH_RELOAD_STARTED )); then
        systemctl daemon-reload </dev/null || status=3
    fi
    if (( ! ssh_verified )) && [[ "${SSH_SERVICE_WAS_ACTIVE}" == true || "${SSH_MODE}" == sysv ]]; then
        verify_ssh_ports "${ORIGINAL_PORTS[@]}" || status=3
    fi
    endpoints="$(ssh_listening_endpoints)" || status=3
    for binding in "${SSH_ORIGINAL_BINDINGS[@]}"; do
        grep -Fxq -- "${binding}" <<< "${endpoints}" || status=3
    done
    if [[ "${endpoints}" != "${original_endpoints}" ]]; then
        log_error "SSH listeners differ from the saved state."
        status=3
    fi
    return "${status}"
}

recover_pending() {
    local request="$1" action directory before after current
    [[ -f "${BACKUP_BASE_DIR}/pending" && ! -L "${BACKUP_BASE_DIR}/pending" && -O "${BACKUP_BASE_DIR}/pending" ]] || return 3
    {
        IFS= read -r action && IFS= read -r directory && IFS= read -r before && IFS= read -r after
    } < "${BACKUP_BASE_DIR}/pending" || return 3
    trusted_snapshot "${directory}" || return 3
    current="$(latest_target)"
    if [[ "${current}" != "${before}" && "${current}" != "${after}" ]]; then
        log_error "The latest backup pointer changed while a transaction was pending."
        return 3
    fi
    if [[ -n "${ROLLBACK_TARGET}" && "${ROLLBACK_TARGET}" != "${directory}" ]]; then
        log_error "A different transaction is pending: ${directory}"
        return 3
    fi
    case "${action}" in
        apply)
            [[ "${after}" == "${directory}" ]] || return 3
            if [[ "${current}" == "${after}" ]]; then
                clear_pending
                return
            fi
            ;;
        rollback) [[ "${before}" == "${directory}" ]] || return 3 ;;
        *) return 3 ;;
    esac
    load_manifest "${directory}"
    [[ "${MANIFEST_VERSION}" == 2 ]] || return 3
    if [[ "${action}" == rollback ]]; then
        [[ "${after}" == "${PREVIOUS_LATEST}" ]] || return 3
        if [[ "${current}" == "${after}" ]]; then
            [[ -f "${directory}/rollback-verified" ]] || return 3
            clear_pending || return 3
            RECOVERY_SETTLED=1
            return
        fi
    else
        [[ "${before}" == "${PREVIOUS_LATEST}" ]] || return 3
    fi
    RECOVERY_ACTIVE=1
    perform_rollback "${directory}" "pending ${action}" || return 3
    if [[ "${action}" == rollback ]]; then
        finish_manual_rollback "${directory}" || return 3
    else
        clear_pending || return 3
    fi
    RECOVERY_ACTIVE=0
    RECOVERY_SETTLED=1
    log_info "Recovered pending transaction: ${directory}"
    [[ "${request}" == rollback ]]
}

finish_manual_rollback() {
    local directory="$1"
    [[ -z "${PREVIOUS_LATEST}" ]] || trusted_snapshot "${PREVIOUS_LATEST}" || return 1
    touch "${directory}/rollback-verified" || return 1
    publish_latest "${PREVIOUS_LATEST}" || return 1
    clear_pending
}

# ---------------------------------------------------------------------------
# Idempotency Check & Dry-Run Report
# ---------------------------------------------------------------------------
check_already_converged() {
    # All desired ports must already be in ORIGINAL_PORTS, actively listening with SSH banner,
    # and allowed by active firewall (FW_PORTS_TO_ADD empty).
    if [[ "${#FW_PORTS_TO_ADD[@]}" -gt 0 ]]; then
        return 1
    fi
    if (( SSH_SOCKET_GENERATOR )) &&
        is_managed_dropin "${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}" ListenStream; then
        return 1
    fi

    local p
    for p in "${DESIRED_PORTS[@]}"; do
        if ! array_contains "${p}" "${ORIGINAL_PORTS[@]}"; then
            return 1
        fi
    done

    verify_ssh_ports "${DESIRED_PORTS[@]}"

}

print_dry_run_plan() {
    log_dry_run "========================================================"
    log_dry_run "DRY-RUN MODE: No files, services, or firewall rules changed."
    log_dry_run "  OS                  : ${OS_PRETTY_NAME:-${OS_ID} ${OS_VERSION_ID}}"
    log_dry_run "  SSH mode            : ${SSH_MODE}"
    log_dry_run "  SSH config strategy : ${SSHD_STRATEGY}"
    log_dry_run "  Current SSH ports   : $(join_by ', ' "${ORIGINAL_PORTS[@]}")"
    log_dry_run "  Target SSH ports    : $(join_by ', ' "${TARGET_PORTS[@]}")"
    log_dry_run "  Resulting SSH ports : $(join_by ', ' "${DESIRED_PORTS[@]}")"
    log_dry_run "  Firewall backend    : ${FIREWALL_BACKEND}"
    if [[ "${#FW_PORTS_TO_ADD[@]}" -gt 0 ]]; then
        log_dry_run "  Firewall rules +    : TCP $(join_by ', ' "${FW_PORTS_TO_ADD[@]}")"
    else
        log_dry_run "  Firewall rules +    : (none needed)"
    fi
    if [[ "${SSHD_STRATEGY}" == "dropin" ]]; then
        log_dry_run "  Config file         : ${SSHD_CONFIG_D_DIR}/${SSHD_DROPIN_NAME}"
    else
        log_dry_run "  Config file         : ${SSHD_CONFIG_FILE} (managed block before Match)"
    fi
    if [[ "${SSH_MODE}" == "socket" ]]; then
        log_dry_run "  Socket drop-in      : ${SYSTEMD_SOCKET_DROPIN_DIR}/${SYSTEMD_SOCKET_DROPIN_NAME}"
    fi
    log_dry_run "  Backup directory    : ${BACKUP_BASE_DIR}/<timestamp>-<pid>"
    log_dry_run "========================================================"
}

print_success_summary() {
    log_info "========================================================"
    log_info "SUCCESS: SSH ports configured and verified!"
    log_info "  Active SSH ports  : $(join_by ', ' "${DESIRED_PORTS[@]}")"
    log_info "  Firewall backend  : ${FIREWALL_BACKEND}"
    if [[ "${#FW_ADDED_PORTS[@]}" -gt 0 ]]; then
        log_info "  Firewall opened   : TCP $(join_by ', ' "${FW_ADDED_PORTS[@]}")"
    fi
    if [[ -n "${CURRENT_BACKUP_DIR}" ]]; then
        log_info "  Backup snapshot   : ${CURRENT_BACKUP_DIR}"
        if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
            log_info "  Rollback command  : sudo bash ${BASH_SOURCE[0]} --rollback"
        else
            log_info "  Rollback command  : (set -o pipefail; curl -fsSL \"\$url\" | sudo -n bash -s -- --rollback)"
        fi
    fi
    log_info "  Log file          : ${LOG_FILE}"
    log_warn "Reminder: Ensure your external cloud security group / VPC firewall"
    log_warn "also allows inbound TCP port(s): $(join_by ', ' "${TARGET_PORTS[@]}")"
    log_info "========================================================"
}

# ---------------------------------------------------------------------------
# Modes: Rollback & Apply
# ---------------------------------------------------------------------------
run_rollback_mode() {
    local target_dir="${ROLLBACK_TARGET:-$(latest_target)}"
    trusted_snapshot "${target_dir}" || die "No trusted backup found: ${target_dir:-${BACKUP_BASE_DIR}/latest}"
    load_manifest "${target_dir}"
    if (( DRY_RUN )); then
        log_dry_run "Would roll back ${target_dir} (manifest version ${MANIFEST_VERSION})."
        return 0
    fi
    if [[ "${MANIFEST_VERSION}" != 2 || "$(latest_target)" != "${target_dir}" ]]; then
        log_error "The backup cannot be safely rolled back automatically: ${target_dir}"
        return 3
    fi
    write_pending rollback "${target_dir}" || return 1
    RECOVERY_ACTIVE=1
    perform_rollback "${target_dir}" "manual rollback" || return 3
    finish_manual_rollback "${target_dir}" || return 3
    RECOVERY_ACTIVE=0
    log_info "Manual rollback completed."
}

run_apply_mode() {
    detect_os
    detect_sshd_binary || return 1
    detect_ssh_mode || return 1
    validate_sshd_config || return 1
    detect_sshd_config_strategy
    validate_listen_address_configuration || return 1
    compute_ports_plan || return 1
    check_port_conflicts || return 1
    detect_firewall_backend || return 1
    plan_firewall_changes || return 1

    if (( DRY_RUN )); then
        print_dry_run_plan
        return
    fi
    if check_already_converged; then
        log_info "Already converged. Current SSH ports: $(join_by ', ' "${ORIGINAL_PORTS[@]}")"
        return 0
    fi

    create_snapshot || return 1
    write_pending apply "${CURRENT_BACKUP_DIR}" || return 1
    TRANSACTION_ACTIVE=1

    apply_sshd_config || return 1
    apply_systemd_socket_override || return 1
    apply_firewall_rules || return 1
    SSH_RELOAD_STARTED=1
    write_manifest || return 1
    reload_ssh_daemon || return 1
    verify_ssh_ports "${DESIRED_PORTS[@]}" || return 1
    validate_sshd_config "${SSHD_CONFIG_FILE}" strict || return 1
    verify_firewall_rules || return 1

    publish_latest "${CURRENT_BACKUP_DIR}" || return 1
    TRANSACTION_ACTIVE=0
    clear_pending || return 3
    print_success_summary
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
main() {
    export LC_ALL=C
    export DEBIAN_FRONTEND=noninteractive
    export PATH="${PATH:-}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    umask 022

    reset_state
    trap on_exit_cleanup EXIT

    parse_args "$@"
    if [[ "${MODE}" == apply ]]; then parse_and_validate_ports "${RAW_PORTS}"; fi
    check_root
    acquire_lock
    init_logging
    if (( ! DRY_RUN )); then
        trap '' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        if [[ -e "${BACKUP_BASE_DIR}/pending" ]]; then
            recover_pending "${MODE}" || return "$?"
            if [[ "${MODE}" == rollback && "${RECOVERY_SETTLED}" -eq 1 ]]; then return 0; fi
        fi
    fi

    case "${MODE}" in
        apply)    run_apply_mode ;;
        rollback) run_rollback_mode ;;
        *)        die "Invalid mode: ${MODE}" ;;
    esac
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
# End of ssh-port-setup
