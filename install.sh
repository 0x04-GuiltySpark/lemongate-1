#!/usr/bin/env bash
# Run with sudo bash (or as root). All prompts use the terminal, including curl | bash.
set -euo pipefail

REPOSITORY=Streaming-Tech/lemongate
IMAGE_NAME=ghcr.io/streaming-tech/lemongate
NATIVE_GUIDE=https://lemonade-server.ai/docs/guide/install/linux/

usage() {
    cat <<'HELP'
Usage: sudo bash install.sh [--configure] [--setup-metrics-forwarding]

No flags                  Install, or upgrade with saved settings.
--configure               Review addresses, aliases, listener and credentials.
                          Enter keeps each saved value; secrets stay hidden.
--setup-metrics-forwarding Set up or change optional vmagent forwarding.
--help                    Show this help without changing the host.
HELP
}

parse_options() {
    reconfigure=false setup_metrics=false
    while (($#)); do
        case $1 in
        --configure) reconfigure=true ;;
        --setup-metrics-forwarding) setup_metrics=true ;;
        --help | -h)
            usage
            return 1
            ;;
        *) fail "Unknown option: $1. Use --help for installer options." ;;
        esac
        shift
    done
}

emphasise() {
    local style=$1
    shift
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[%sm%s\033[0m' "$style" "$*"
    else
        printf '%s' "$*"
    fi
}
fail() {
    emphasise '1;31' "LemonGate: $*" >&2
    printf '\n' >&2
    exit 1
}
message() {
    printf '\n'
    emphasise '1' "$*"
    printf '\n'
}

# ---- Read-only discovery and prompts (before host changes) ----
# Root coordinates host setup; every gateway command drops to the service account.
as_account() {
    local account=$1 account_home=$2
    shift 2
    local account_uid
    account_uid=$(id -u "$account")
    # shellcheck disable=SC2016 # Expand HOME and argv only after dropping identity.
    runuser -u "$account" -- env -i HOME="$account_home" USER="$account" LOGNAME="$account" \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
        XDG_RUNTIME_DIR="/run/user/$account_uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$account_uid/bus" \
        sh -c 'cd "$HOME" && exec "$@"' sh "$@" 3>&- 9>&-
}
gateway_podman() { as_account lemongate "$gateway_home" podman "$@"; }
gateway_systemctl() { as_account lemongate "$gateway_home" systemctl --user "$@"; }
# Explicit privilege boundary, also used by the isolated installer fixtures.
root_do() { "$@"; }

preflight() {
    [[ $(uname -s) == Linux ]] || fail 'This installer requires native Linux with systemd.'
    [[ $(id -u) == 0 ]] || fail 'Run this installer with sudo bash, or as root. Gateway processes still run rootless as lemongate.'
    for tool in curl systemctl loginctl runuser getent useradd usermod tar sha256sum mktemp flock awk hostname grep install tr; do
        command -v "$tool" >/dev/null || fail "Required command missing: $tool"
    done
    native_package=false
    if command -v rpm >/dev/null && rpm -q lemonade-server >/dev/null 2>&1; then native_package=true; fi
    if command -v dpkg-query >/dev/null && [[ $(dpkg-query -W -f='${Status}' lemonade-server 2>/dev/null || true) == 'install ok installed' ]]; then native_package=true; fi
    if command -v pacman >/dev/null && pacman -Q lemonade-server >/dev/null 2>&1; then native_package=true; fi
    "$native_package" || fail "Install native lemonade-server first: $NATIVE_GUIDE (use the distro package, not Snap). Then rerun this installer."
    [[ $(systemctl show lemond.service -p LoadState --value) == loaded ]] || fail "The native lemond.service unit is missing. Follow $NATIVE_GUIDE; do not use Snap."
    [[ $(systemctl show lemond.service -p User --value) == lemonade && $(systemctl show lemond.service -p StateDirectory --value) == lemonade ]] || fail 'This service uses a custom user/state directory. Use docs/linux-server.md to configure that installation manually.'
    local command_line
    command_line=$(systemctl show lemond.service -p ExecStart --value)
    [[ $command_line != *--config-dir* && $command_line != *--host* && $command_line != *--port* ]] || fail 'Remove conflicting directory/host/port ExecStart overrides or use the manual guide; these override config.json.'
    gateway_home=/var/lib/lemongate
    if getent passwd lemongate >/dev/null; then
        [[ $(getent passwd lemongate | cut -d: -f6) == "$gateway_home" && $(id -u lemongate) != 0 ]] || fail 'Existing lemongate account has an unexpected home or UID. Resolve this before installing.'
    fi
    base=$gateway_home/.local/share/lemongate
    config_home=/etc/lemongate
    backup_root=/var/lib/private/lemongate-installer/backups
    release_root=/opt/lemongate/releases
    bundle_link=/opt/lemongate/current
    unit_file=$gateway_home/.config/systemd/user/lemongate.service
    native_config=/var/lib/lemonade/config.json
    native_keys=/etc/lemond.keys.env
    native_dropin=/etc/systemd/system/lemond.service.d/90-lemongate.conf
    discover_installed_gateway
    case $(uname -m) in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) fail 'Only Linux amd64 and arm64 bundles are available.' ;; esac
    if command -v dnf >/dev/null; then
        package_manager=dnf
    elif command -v apt-get >/dev/null; then
        package_manager=apt
    elif command -v pacman >/dev/null; then
        package_manager=pacman
    elif command -v zypper >/dev/null; then
        package_manager=zypper
    else package_manager=none; fi
}

discover_installed_gateway() {
    [[ ! -e $config_home/install-pending ]] || fail "A previous first-time setup did not complete. Recovery backup is recorded in $config_home/install-pending. Follow docs/linux-server.md to finish native configuration, then remove that marker and rerun."
    method='' existing=false
    if [[ -f $config_home/install-method ]]; then
        IFS= read -r method <"$config_home/install-method"
        [[ $method == podman || $method == binary ]] || fail 'Invalid saved installation method; inspect your private installer metadata.'
        existing=true
    fi
    if command -v podman >/dev/null; then
        # A stopped account manager is bootstrapped after confirmation. Metadata
        # still identifies existing installs when its runtime directory is absent.
        if getent passwd lemongate >/dev/null && [[ -d /run/user/$(id -u lemongate) ]]; then
            if gateway_podman container exists lemongate; then
                [[ $method != binary ]] || fail 'Both binary and Podman installations exist. Resolve the duplicate before upgrading.'
                method=podman existing=true
            else
                local code=$?
                [[ $code == 1 ]] || fail 'Podman could not inspect containers; fix rootless Podman before retrying.'
            fi
        fi
    elif [[ $method == podman ]]; then
        fail 'This is a Podman installation but Podman is missing. Restore Podman; upgrades never switch methods.'
    fi
    [[ ! -L $unit_file ]] || fail 'The user service is a symlink; preserve its custom setup using the manual guide.'
    if [[ -e $unit_file ]]; then
        grep -q '^# Managed by LemonGate install.sh$' "$unit_file" || fail 'An unmanaged lemongate.service already exists. Preserve its paths/options and use the manual upgrade guide.'
        if [[ -z $method ]]; then fail 'A service exists without installer metadata; resolve the incomplete installation before continuing.'; fi
    fi
    if [[ $method == binary ]]; then
        [[ -x $bundle_link/bin/lemongate && -f $base/state/config.json ]] || fail 'The binary installation is incomplete; restore its current bundle/state from backup.'
    fi
    if [[ -z $method && -e $base/state/config.json ]]; then fail 'Existing binary state found without metadata; use the manual guide to recover it.'; fi
}

prompt_secret() {
    local label=$1 result
    while true; do
        printf '%s: ' "$label" >&3
        IFS= read -rs -u 3 result || fail 'Input ended; nothing was installed.'
        printf '\n' >&3
        if [[ ${#result} -ge 16 && ${#result} -le 72 && $result != *[[:cntrl:]]* && $result != [[:space:]]* && $result != *[[:space:]] ]]; then
            printf -v "$2" '%s' "$result"
            return
        fi
        printf 'Use 16–72 bytes, with no control characters or leading/trailing whitespace.\n' >&3
    done
}

# ---- Dedicated account and rootless runtime ----
prepare_account() {
    if ! getent passwd lemongate >/dev/null; then
        [[ ! -e $gateway_home ]] || fail 'Unowned /var/lib/lemongate already exists; inspect it before creating the account.'
        root_do useradd --user-group --create-home --home-dir "$gateway_home" --shell /usr/sbin/nologin lemongate
    fi
    root_do chmod 700 "$gateway_home"
    root_do loginctl enable-linger lemongate
    root_do systemctl start "user@$(id -u lemongate).service"
    gateway_systemctl show-environment >/dev/null || fail 'The lemongate user manager could not be reached; inspect its user@ service.'
}

available_subid_range() {
    local start end
    start=$(awk -F: 'BEGIN {next_id=100000} NF==3 && $2+$3>next_id {next_id=$2+$3} END {printf "%.0f\n", next_id}' "$@")
    end=$((start + 65535))
    ((end < 4294967295)) || fail 'No subordinate ID range is available.'
    printf '%s-%s\n' "$start" "$end"
}

prepare_subids() {
    local file range account_uid
    account_uid=$(id -u lemongate)
    # Pick one unused range across both maps; never assume 100000 is free.
    for file in /etc/subuid /etc/subgid; do [[ -e $file ]] || root_do install -m 644 /dev/null "$file"; done
    range=$(available_subid_range /etc/subuid /etc/subgid)
    for file in subuid subgid; do
        if ! awk -F: -v uid="$account_uid" '$1=="lemongate" || $1==uid {if ($3>=65536) found=1} END {exit !found}' "/etc/$file"; then
            if [[ $file == subuid ]]; then
                root_do usermod --add-subuids "$range" lemongate
            else root_do usermod --add-subgids "$range" lemongate; fi
        fi
    done
    if ! command -v newuidmap >/dev/null || ! command -v newgidmap >/dev/null; then fail 'Install newuidmap/newgidmap (uidmap on Debian/Ubuntu, shadow-utils on Fedora, shadow on Arch/SUSE), then retry.'; fi
}

collect_settings() {
    if "$existing"; then
        message 'LemonGate upgrade'
        printf 'Existing %s installation. State and CA will be kept.\n' "$method"
        if [[ ${reconfigure:-false} == true ]]; then
            printf 'After backup, review current settings. Press Enter to keep each value.\n'
        else printf 'Credentials and settings will be kept.\n'; fi
    else
        message 'LemonGate setup'
        api_key='' admin_key='' browser_password='' confirmation=''
        server_name=$(hostname -s)
        printf 'Server hostname [%s]: ' "$server_name" >&3
        IFS= read -r -u 3 answer
        server_name=${answer:-$server_name}
        [[ $server_name =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail 'Use the short hostname (letters, digits and hyphens), without a domain.'
        printf 'HTTPS port [8443]: ' >&3
        IFS= read -r -u 3 answer
        port=${answer:-8443}
        if ! [[ $port =~ ^[0-9]{4,5}$ ]] || ! ((10#$port >= 1024 && 10#$port <= 65535)); then fail 'Choose an unprivileged port from 1024 to 65535.'; fi
        port=$((10#$port))
        printf 'Use the same chosen keys for Lemonade and your password manager.\n' >&3
        while true; do
            prompt_secret 'LEMONADE_API_KEY (regular harness key)' api_key
            prompt_secret 'LEMONADE_ADMIN_API_KEY (different administrator key)' admin_key
            if [[ $api_key =~ ^[A-Za-z0-9._~+/=-]+$ && $admin_key =~ ^[A-Za-z0-9._~+/=-]+$ && $api_key != "$admin_key" ]]; then break; fi
            printf 'Keys must differ and use only letters, digits or . _ ~ + / = - (no spaces).\n' >&3
        done
        while true; do
            prompt_secret 'LemonGate browser password (separate from both API keys)' browser_password
            prompt_secret 'Confirm browser password' confirmation
            if [[ $browser_password == "$confirmation" && $browser_password != "$api_key" && $browser_password != "$admin_key" ]]; then break; fi
            printf 'Passwords must match and must differ from the API keys.\n' >&3
        done
        unset confirmation
        printf 'Setup will configure native Lemonade and enable LemonGate at boot.\n'
    fi
    collect_monitoring_settings
    printf 'Continue? [y/N]: ' >&3
    IFS= read -r -u 3 answer || fail 'Input ended; nothing was installed.'
    [[ $answer == y || $answer == Y ]] || fail 'Cancelled; nothing was installed.'
}

# ---- Packages and verified release staging ----
install_packages() {
    case $package_manager in
    dnf) root_do dnf install -y "$@" ;;
    apt)
        root_do apt-get update
        root_do apt-get install -y "$@"
        ;;
    pacman) root_do pacman -S --needed --noconfirm "$@" ;;
    zypper) root_do zypper --non-interactive install "$@" ;;
    *) fail "Install these prerequisites with your distro package manager, then rerun: $*" ;;
    esac
}

choose_method() {
    command -v jq >/dev/null || install_packages jq
    if [[ -z $method ]]; then
        method=binary
        if [[ $arch == amd64 ]]; then
            if [[ $package_manager == apt ]] && ! command -v podman >/dev/null; then root_do apt-get update; fi
            if command -v podman >/dev/null; then
                method=podman
            else
                local available=false
                case $package_manager in
                dnf) if dnf -q list --available podman >/dev/null 2>&1; then available=true; fi ;;
                apt) if apt-cache show podman >/dev/null 2>&1; then available=true; fi ;;
                pacman) if pacman -Si podman >/dev/null 2>&1; then available=true; fi ;;
                zypper) if zypper --non-interactive info podman >/dev/null 2>&1; then available=true; fi ;;
                esac
                if "$available"; then
                    install_packages podman
                    method=podman
                fi
            fi
        fi
    fi
    if [[ $method == podman ]]; then
        if ! command -v newuidmap >/dev/null || ! command -v newgidmap >/dev/null; then
            case $package_manager in
            apt) install_packages uidmap ;;
            dnf) install_packages shadow-utils ;;
            pacman | zypper) install_packages shadow ;;
            *) fail 'Install newuidmap/newgidmap, then retry.' ;;
            esac
        fi
        [[ $arch == amd64 ]] || fail 'This Podman image supports amd64 only; do not change methods silently.'
        prepare_subids
        gateway_podman info >/dev/null || fail 'Rootless Podman is unavailable; fix its user namespace/runtime configuration, then rerun.'
    fi
    printf 'Installation method: %s\n' "$method"
}

download() {
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 15 --max-time 300 --max-filesize 524288000 "$1" -o "$2"
}

stage_release() {
    download "https://api.github.com/repos/$REPOSITORY/releases/latest" "$work/release.json"
    version=$(jq -er '.tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$work/release.json")
    image="$IMAGE_NAME:$version"
    if [[ $method == podman ]]; then
        printf 'Pulling LemonGate %s...\n' "$version"
        gateway_podman pull --quiet "$image" >/dev/null
        return
    fi
    local name="lemongate_${version#v}_linux_${arch}.tar.gz" checksum prefix entry
    download "https://github.com/$REPOSITORY/releases/download/$version/SHA256SUMS" "$work/SHA256SUMS"
    download "https://github.com/$REPOSITORY/releases/download/$version/$name" "$work/$name"
    checksum=$(awk -v file="$name" '$2 == file { print $1 }' "$work/SHA256SUMS")
    [[ $checksum =~ ^[a-f0-9]{64}$ ]] || fail 'Expected exactly one release checksum for the selected bundle.'
    (cd "$work" && printf '%s  %s\n' "$checksum" "$name" | sha256sum --check --status) || fail 'Bundle checksum mismatch; nothing was executed.'
    prefix="lemongate_${version#v}_linux_${arch}"
    tar -tzf "$work/$name" >"$work/archive-names"
    while IFS= read -r entry; do
        [[ $entry == "$prefix" || $entry == "$prefix/" || $entry == "$prefix/"* ]] || fail 'Unexpected archive root.'
        [[ /$entry/ != */../* && $entry != *\\* ]] || fail 'Unsafe archive path.'
    done <"$work/archive-names"
    # Reject links and special files, including any that could redirect extraction.
    tar -tvzf "$work/$name" | awk '{ total += $3; count++ } substr($0,1,1) != "-" && substr($0,1,1) != "d" { bad=1 } END { exit (bad || total > 536870912 || count > 10000) }' || fail 'Archive contains links/special files or exceeds extraction limits.'
    root_do install -d -m 755 "$release_root"
    stage=$(mktemp -d "$release_root/.stage.XXXXXXXX")
    tar -xzf "$work/$name" -C "$stage" --no-same-owner --no-same-permissions
    for entry in lemongate lemongate-adapter authcrunch; do
        [[ -f $stage/$prefix/bin/$entry && ! -L $stage/$prefix/bin/$entry ]] || fail "Bundle missing $entry"
        chmod 755 "$stage/$prefix/bin/$entry"
    done
    release_path="$release_root/${version}-$(basename "$stage")"
    mv "$stage/$prefix" "$release_path"
    rmdir "$stage"
    stage=
    chmod -R a+rX "$release_path"
}

# ---- Private backups, state setup and native service configuration ----
backup_installation() {
    backup=$(mktemp -d "$backup_root/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX")
    if [[ -f $unit_file ]]; then cp -p "$unit_file" "$backup/lemongate.service"; fi
    if "$existing"; then
        if [[ $method == podman ]]; then
            container_missing=false
            if gateway_podman container exists lemongate; then
                gateway_podman inspect lemongate >"$backup/container.json"
                old_running=$(jq -r '.[0].State.Running' "$backup/container.json")
            else
                local code=$?
                [[ $code == 1 ]] || fail 'Cannot inspect the gateway container; check rootless Podman.'
                container_missing=true old_running=false
                if [[ -f $config_home/container.json ]]; then
                    cp "$config_home/container.json" "$backup/container.json"
                else
                    # Recover only the known default; never invent custom mounts.
                    jq -n '[{HostConfig:{NetworkMode:"host"},Config:{Cmd:["run"]},State:{Running:false},Mounts:[{Type:"volume",Name:"lemongate-state",Destination:"/state",RW:true}]}]' >"$backup/container.json"
                fi
                printf 'Gateway container is missing; recover its saved state without reinitialising.\n'
            fi
            jq -r '.[0].Image // empty' "$backup/container.json" >"$backup/previous-image.txt"
            jq -r '.[0] | .ImageName // .Config.Image // .Image // empty' "$backup/container.json" >"$backup/previous-image-reference.txt"
            jq -e '.[0].HostConfig.NetworkMode == "host" and .[0].Config.Cmd == ["run"]' "$backup/container.json" >/dev/null || fail 'Custom container network/command; use the manual upgrade guide.'
            state_mount=$(jq -er '.[0].Mounts | map(select(.Destination == "/state")) | if length == 1 then .[0] else error("state mount missing/ambiguous") end' "$backup/container.json")
            if [[ -f $unit_file ]]; then gateway_systemctl stop lemongate.service; fi
            gateway_stopped=true
            gateway_podman stop --ignore lemongate >/dev/null
            if [[ $(jq -r .Type <<<"$state_mount") == volume ]]; then
                gateway_podman volume exists "$(jq -er .Name <<<"$state_mount")" || fail 'Saved state volume is missing or unavailable. Restore its private backup; setup will not reset credentials or CA.'
                gateway_podman volume export "$(jq -er .Name <<<"$state_mount")" >"$backup/state.tar"
            elif [[ $(jq -r .Type <<<"$state_mount") == bind ]]; then
                as_account lemongate "$gateway_home" podman unshare tar -C "$(jq -er .Source <<<"$state_mount")" -cpf - . >"$backup/state.tar"
            else fail 'Unsupported state mount type; use the manual guide.'; fi
            local config_member
            config_member=$(tar -tf "$backup/state.tar" | awk '$0 == "config.json" || $0 == "./config.json" {print}')
            [[ -n $config_member && $config_member != *$'\n'* ]] || fail 'Saved state must contain exactly one config.json. Restore its private backup; setup will not reset credentials or CA.'
            tar -xOf "$backup/state.tar" "$config_member" >"$work/gateway-config.json"
            jq -e '.tls == "internal"' "$work/gateway-config.json" >/dev/null || fail 'Custom TLS deployment: use the manual guide to preserve its certificate workflow.'
            if "$container_missing" && [[ ! -f $config_home/container.json ]]; then
                jq -e '(.admin_key_file | startswith("/state/credentials/")) and ((.password_file // "") == "") and .federation == null' "$work/gateway-config.json" >/dev/null || fail 'No saved container layout for external credentials/provider mounts. Restore the original mounts using the manual guide.'
            fi
        else
            jq -e '.tls == "internal"' "$base/state/config.json" >/dev/null || fail 'Custom TLS deployment: use the manual upgrade guide.'
            readlink -f "$bundle_link" >"$backup/previous-bundle.txt"
            if gateway_systemctl is-active --quiet lemongate.service; then old_running=true; else old_running=false; fi
            gateway_stopped=true
            if [[ -f $unit_file ]]; then gateway_systemctl stop lemongate.service; fi
            as_account lemongate "$gateway_home" flock -n "$base/state/.run.lock" tar -C "$base/state" -cpf - . >"$backup/state.tar"
        fi
        tar -tf "$backup/state.tar" >/dev/null
    fi
}

initialise_state() {
    setup=$(as_account lemongate "$gateway_home" mktemp -d "$gateway_home/.setup.XXXXXXXX")
    # shellcheck disable=SC2016 # Positional parameter belongs to the child shell.
    printf '%s' "$admin_key" | as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$setup/admin-key"
    # shellcheck disable=SC2016
    printf '%s' "$browser_password" | as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$setup/browser-password"
    local -a args=(init --managed-secrets --origin "https://${server_name}:${port}"
        --alias "https://${server_name}.local:${port}" --alias "https://${server_name}.home.arpa:${port}")
    local interface='' address=''
    if command -v ip >/dev/null; then
        interface=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)
        if [[ -n $interface ]]; then
            address=$(ip -4 addr show dev "$interface" | awk '/inet / {sub(/\/.*/, "", $2); print $2; exit}' || true)
            if [[ $address =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then args+=(--alias "https://${address}:${port}"); fi
        fi
    fi
    if [[ $method == podman ]]; then
        gateway_podman volume create lemongate-state >/dev/null
        gateway_podman run --rm --network host --hostname "$server_name" \
            -v lemongate-state:/state -v "$setup:/setup:ro,Z" "$image" \
            "${args[@]}" --admin-key-file /setup/admin-key --password-file /setup/browser-password >/dev/null
        gateway_podman create --name lemongate --network host -v lemongate-state:/state "$image" run >/dev/null
    else
        as_account lemongate "$gateway_home" "$release_path/bin/lemongate" "${args[@]}" --state "$base/state" \
            --admin-key-file "$setup/admin-key" --password-file "$setup/browser-password" >/dev/null
        # Retain a usable bundle reference if native configuration needs recovery.
        ln -s "$release_path" "$work/current"
        mv -Tf "$work/current" "$bundle_link"
    fi
    rm -f "$setup/admin-key" "$setup/browser-password"
    rmdir "$setup"
    setup=
    unset browser_password
}

# ---- Guided changes to a stopped, backed-up installation ----
prompt_default() {
    local label=$1 current=$2 reply
    printf '%s [%s]: ' "$label" "$current" >&3
    IFS= read -r -u 3 reply || fail 'Input ended; configuration was not saved.'
    printf -v "$3" '%s' "${reply:-$current}"
}

saved_native_key() {
    # EnvironmentFile is data, never shell code. This is the installer's format.
    if [[ -f $native_keys ]]; then
        awk -v key="$1" 'index($0,key "=")==1 {value=substr($0,length(key)+2)} END {print value}' "$native_keys"
    fi
}

prompt_existing_key() {
    local label=$1 current=$2 reply
    while true; do
        if [[ -n $current ]]; then
            printf '%s [configured; Enter to keep]: ' "$label" >&3
        else printf '%s: ' "$label" >&3; fi
        IFS= read -rs -u 3 reply || fail 'Input ended; configuration was not saved.'
        printf '\n' >&3
        reply=${reply:-$current}
        if [[ $reply =~ ^[A-Za-z0-9._~+/=-]{16,72}$ ]]; then
            printf -v "$3" '%s' "$reply"
            return
        fi
        printf 'Use 16–72 characters: letters, digits or . _ ~ + / = - (no spaces).\n' >&3
    done
}

reconfigure_state() {
    local saved=$work/gateway-config.json current_aliases alias value previous_admin
    if [[ $method == binary ]]; then cp "$base/state/config.json" "$saved"; fi
    [[ $(jq -r .upstream "$saved") == http://127.0.0.1:13305 ]] || fail 'Custom Lemonade upstream; use the manual configuration guide.'
    old_origins=$(jq -er '[.origin] + (.aliases // []) | join(",")' "$saved")
    message 'Review configuration'
    printf 'Enter keeps a saved value. Use - to remove all additional aliases.\n' >&3
    prompt_default 'Primary HTTPS URL (include its public port)' "$(jq -er .origin "$saved")" configured_origin
    current_aliases=$(jq -r '(.aliases // []) | join(",")' "$saved")
    prompt_default 'Additional HTTPS URLs (comma-separated)' "$current_aliases" configured_aliases
    while true; do
        prompt_default 'HTTPS listen port (0 uses each URL port)' "$(jq -r '.listen_port // 0' "$saved")" listen_port
        if [[ $listen_port == 0 ]] || { [[ $listen_port =~ ^[0-9]{4,5}$ ]] && ((10#$listen_port >= 1024 && 10#$listen_port <= 65535)); }; then break; fi
        printf 'Use 0, or an unprivileged port from 1024 to 65535.\n' >&3
    done
    listen_port=$((10#$listen_port))
    while true; do
        prompt_existing_key LEMONADE_API_KEY "$(saved_native_key LEMONADE_API_KEY)" api_key
        previous_admin=$(saved_native_key LEMONADE_ADMIN_API_KEY)
        prompt_existing_key LEMONADE_ADMIN_API_KEY "$previous_admin" admin_key
        [[ $api_key != "$admin_key" ]] && break
        printf 'The regular and administrator keys must differ.\n' >&3
    done
    browser_password=''
    while true; do
        printf 'Browser password [configured; Enter to keep]: ' >&3
        IFS= read -rs -u 3 browser_password || fail 'Input ended; configuration was not saved.'
        printf '\n' >&3
        [[ -z $browser_password ]] && break
        if [[ ${#browser_password} -ge 16 && ${#browser_password} -le 72 && $browser_password != *[[:cntrl:]]* && $browser_password != [[:space:]]* && $browser_password != *[[:space:]] && $browser_password != "$api_key" && $browser_password != "$admin_key" ]]; then
            printf 'Confirm browser password: ' >&3
            IFS= read -rs -u 3 confirmation || fail 'Input ended; configuration was not saved.'
            printf '\n' >&3
            [[ $browser_password == "$confirmation" ]] && break
        fi
        printf 'Use a separate 16–72 byte password and matching confirmation.\n' >&3
    done
    unset confirmation
    printf 'Save these settings in LemonGate and native Lemonade? [y/N]: ' >&3
    IFS= read -r -u 3 answer || fail 'Input ended; configuration was not saved.'
    [[ $answer == y || $answer == Y ]] || fail 'Cancelled; configuration was not saved.'

    local -a args=(configure --origin "$configured_origin" --listen-port "$listen_port") configure_mounts=()
    if [[ -n $configured_aliases && $configured_aliases != - ]]; then
        local -a aliases
        IFS=, read -r -a aliases <<<"$configured_aliases"
        for alias in "${aliases[@]}"; do
            # Trim surrounding whitespace without interpreting shell syntax.
            value=${alias#"${alias%%[![:space:]]*}"}
            value=${value%"${value##*[![:space:]]}"}
            [[ -n $value ]] || fail 'An alias is empty; use complete HTTPS URLs.'
            args+=(--alias "$value")
        done
    else args+=(--clear-aliases); fi
    if [[ $admin_key != "$previous_admin" || -n $browser_password ]]; then
        setup=$(as_account lemongate "$gateway_home" mktemp -d "$gateway_home/.setup.XXXXXXXX")
        if [[ $admin_key != "$previous_admin" ]]; then
            # shellcheck disable=SC2016
            printf '%s' "$admin_key" | as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$setup/admin-key"
            if [[ $method == podman ]]; then
                args+=(--admin-key-file /setup/admin-key)
            else args+=(--admin-key-file "$setup/admin-key"); fi
        fi
        if [[ -n $browser_password ]]; then
            # shellcheck disable=SC2016
            printf '%s' "$browser_password" | as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$setup/browser-password"
            if [[ $method == podman ]]; then
                args+=(--password-file /setup/browser-password)
            else args+=(--password-file "$setup/browser-password"); fi
        fi
    fi
    # A failed write may already have changed state. Do not restart the previous
    # gateway against it; the stopped-state snapshot is the recovery boundary.
    state_changed=true
    if [[ $method == podman ]]; then
        prepare_container_replacement
        configure_mounts=("${create_args[@]:5}")
        if [[ -n $setup ]]; then configure_mounts+=(-v "$setup:/setup:ro,Z"); fi
        gateway_podman run --rm --network host "${configure_mounts[@]}" "$image" "${args[@]}" >/dev/null
        # Read back the actual normalised configuration, including changed ports.
        gateway_podman run --rm --network host "${create_args[@]:5}" "$image" origins >"$work/updated-origins"
        origins=$(cat "$work/updated-origins")
        jq --arg origins "$origins" --argjson port "$listen_port" \
            '($origins | split(",")) as $urls | .origin=$urls[0] | .aliases=$urls[1:] | .listen_port=$port' "$saved" >"$work/updated-config.json"
        mv "$work/updated-config.json" "$saved"
    else
        as_account lemongate "$gateway_home" "$release_path/bin/lemongate" "${args[@]}" --state "$base/state" >/dev/null
    fi
    if [[ -n $setup ]]; then
        rm -rf -- "$setup"
        setup=''
    fi
    unset browser_password
}

read_origins() {
    listen_port=0
    if [[ $method == podman ]]; then
        if "$existing"; then
            # Read saved origins without starting the stopped container.
            origins=$(jq -er '[.origin] + (.aliases // []) | join(",")' "$work/gateway-config.json")
            listen_port=$(jq -r '.listen_port // 0' "$work/gateway-config.json")
        else
            origins=$(gateway_podman run --rm --network host -v lemongate-state:/state "$image" origins)
        fi
    else
        origins=$(as_account lemongate "$gateway_home" "$release_path/bin/lemongate" origins --state "$base/state")
        listen_port=$(jq -r '.listen_port // 0' "$base/state/config.json")
    fi
    [[ -n $origins && $origins != *$'\n'* ]] || fail 'No valid saved HTTPS origins.'
}

root_write() {
    local source=$1 target=$2 owner=$3 group=$4 mode=$5 temp
    [[ ! -L $target ]] || fail "Refusing to replace symlink: $target"
    temp=$(root_do mktemp "${target}.lemongate.XXXXXXXX")
    root_do install -m "$mode" -o "$owner" -g "$group" "$source" "$temp"
    root_do mv -f -- "$temp" "$target"
}

configure_native() {
    local path name
    root_do systemctl is-active --quiet lemond.service && native_was_running=true || native_was_running=false
    root_do systemctl is-enabled --quiet lemond.service && native_was_enabled=true || native_was_enabled=false
    for name in config keys dropin; do
        case $name in config) path=$native_config ;; keys) path=$native_keys ;; dropin) path=$native_dropin ;; esac
        root_do test ! -L "$path" || fail "Refusing native configuration symlink: $path"
        if root_do test -e "$path"; then
            root_do test -f "$path" || fail "Native configuration is not a regular file: $path"
            root_do cp -p -- "$path" "$backup/native-$name"
        else touch "$backup/no-native-$name"; fi
    done
    native_changed=true
    root_do systemctl stop lemond.service
    if root_do test -e "$native_config"; then root_do cat "$native_config" | jq . >"$work/native.json"; else printf '{}\n' >"$work/native.json"; fi
    jq -e 'type == "object" and ((.allowed_origins // "") | type == "string")' "$work/native.json" >/dev/null || fail 'Native config must be a JSON object with string allowed_origins.'
    jq --arg origins "$origins" --arg previous "${old_origins:-}" '
        ($previous | split(",")) as $old |
        . + {host:"127.0.0.1",port:13305,allowed_origins:([
            ((.allowed_origins // "") | split(",")[] | select(length > 0 and . != "*") | select(. as $url | $old | index($url) | not)),
            ($origins | split(",")[])] | unique | join(","))}' "$work/native.json" >"$work/native-updated.json"
    if root_do test -e "$native_keys"; then root_do cat "$native_keys" | awk '{print}' >"$work/old-keys"; else : >"$work/old-keys"; fi
    awk '!/^[[:space:]]*(LEMONADE_API_KEY|LEMONADE_ADMIN_API_KEY|LEMONADE_ALLOWED_ORIGINS)[[:space:]]*=/' "$work/old-keys" >"$work/native-keys"
    printf '\nLEMONADE_API_KEY=%s\nLEMONADE_ADMIN_API_KEY=%s\n' "$api_key" "$admin_key" >>"$work/native-keys"
    printf '[Service]\nEnvironmentFile=%s\nUnsetEnvironment=LEMONADE_ALLOWED_ORIGINS\n' "$native_keys" >"$work/native-dropin"
    root_do install -d -m 750 -o lemonade -g lemonade "$(dirname "$native_config")"
    root_do install -d -m 755 "$(dirname "$native_dropin")"
    root_write "$work/native-updated.json" "$native_config" lemonade lemonade 600
    root_write "$work/native-keys" "$native_keys" root root 600
    root_write "$work/native-dropin" "$native_dropin" root root 644
    root_do systemctl daemon-reload
    root_do systemctl enable --now lemond.service
    # A running process is not necessarily listening yet. Wait for key rejection.
    local status='' attempt
    for attempt in {1..30}; do
        status=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 http://127.0.0.1:13305/v1/models || true)
        [[ $status == 401 ]] && break
        sleep 1
    done
    [[ $status == 401 ]] || fail 'Native Lemonade did not become ready with anonymous API rejection; inspect journalctl -u lemond.'
    status=$(printf 'header = "Authorization: Bearer %s"\n' "$api_key" | curl --noproxy '*' --config - -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:13305/v1/models)
    [[ $status == 200 ]] || fail 'Native Lemonade did not accept the configured regular API key; check conflicting environment files.'
    status=$(printf 'header = "Authorization: Bearer %s"\n' "$admin_key" | curl --noproxy '*' --config - -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:13305/v1/models)
    [[ $status == 200 ]] || fail 'Native Lemonade did not accept the configured admin key; check conflicting environment files.'
    unset api_key admin_key
}

# ---- Service replacement, reboot persistence and verification ----
unit_quote() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//%/%%}
    value=${value//\$/\$\$}
    printf '"%s"' "$value"
}

prepare_container_replacement() {
    if [[ ${container_missing:-false} == true ]]; then
        cp "$backup/container.json" "$work/replacement.json"
    else
        gateway_podman inspect lemongate >"$work/replacement.json"
    fi
    jq -e '.[0] |
        .HostConfig.NetworkMode == "host" and .Config.Cmd == ["run"] and
        ((.Config.User // "") | . == "" or . == "0" or . == "0:0") and
        ((.Config.Env // []) | all(test("^(PATH|container|HOME|HOSTNAME|TERM)="))) and
        ((.Config.Entrypoint // ["/usr/local/bin/lemongate"]) == ["/usr/local/bin/lemongate"]) and
        ((.HostConfig.Privileged // false) == false) and
        ((.HostConfig.ReadonlyRootfs // false) == false) and
        ((.HostConfig.CapAdd // []) | length == 0) and
        ((.HostConfig.Devices // []) | length == 0)' "$work/replacement.json" >/dev/null || fail 'Custom container settings; use the manual upgrade guide to retain them.'
    create_args=(create --name lemongate --network host)
    local mount source destination mode option
    while IFS= read -r mount; do
        destination=$(jq -er .Destination <<<"$mount")
        case $(jq -r .Type <<<"$mount") in
        volume) source=$(jq -er .Name <<<"$mount") ;;
        bind) source=$(jq -er .Source <<<"$mount") ;;
        *) fail 'Unsupported container mount; use the manual upgrade guide.' ;;
        esac
        [[ $source != *:* && $source != *$'\n'* && $destination == /* && $destination != *:* && $destination != *$'\n'* ]] || fail 'Ambiguous mount path; use the manual upgrade guide.'
        mode=$(jq -r '((.Mode // "" | split(",")) + (.Options // []) + (if .RW == false then ["ro"] else [] end)) | map(select(length > 0)) | unique | if index("ro") then map(select(. != "rw")) else . end | join(",")' <<<"$mount")
        while IFS= read -r option; do
            case $option in
            ro | rw | z | Z | private | rprivate | shared | rshared | slave | rslave | bind | rbind | nocopy | nosuid | nodev | noexec | '') ;;
            *) fail "Unsupported mount option '$option' at '$destination'; use the manual upgrade guide." ;;
            esac
        done < <(printf '%s\n' "$mode" | tr ',' '\n')
        create_args+=(-v "$source:$destination${mode:+:$mode}")
    done < <(jq -c '.[0].Mounts[]' "$work/replacement.json")
}

start_gateway() {
    if [[ $method == podman ]]; then
        if "$existing"; then
            prepare_container_replacement
            local candidate
            candidate="lemongate-previous-$(date -u +%Y%m%dT%H%M%SZ)-$$"
            if [[ ${container_missing:-false} != true ]]; then
                gateway_podman rename lemongate "$candidate"
                old_container=$candidate
            fi
            gateway_podman "${create_args[@]}" "$image" run >/dev/null
        fi
        [[ $(gateway_podman inspect --format '{{.HostConfig.NetworkMode}}' lemongate) == host ]] || fail 'Replacement container must use host networking; refusing to start it.'
        cat >"$work/unit" <<EOF
# Managed by LemonGate install.sh
[Unit]
Description=LemonGate secure Lemonade portal
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
ExecStart=$(unit_quote "$(command -v podman)") start --attach lemongate
ExecStop=$(unit_quote "$(command -v podman)") stop --ignore --time 10 lemongate
Restart=always
RestartSec=5
TimeoutStopSec=30
[Install]
WantedBy=default.target
EOF
        gateway_podman update --restart=no lemongate >/dev/null
    else
        started_new=true
        ln -s "$release_path" "$work/current"
        mv -Tf "$work/current" "$bundle_link"
        cat >"$work/unit" <<EOF
# Managed by LemonGate install.sh
[Unit]
Description=LemonGate secure Lemonade portal
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
ExecStart=$(unit_quote "$bundle_link/bin/lemongate") run --state $(unit_quote "$base/state")
Restart=always
RestartSec=5
TimeoutStopSec=30
[Install]
WantedBy=default.target
EOF
    fi
    mkdir -p "$(dirname "$unit_file")"
    # shellcheck disable=SC2016 # Positional parameter belongs to the child shell.
    as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$unit_file" <"$work/unit"
    gateway_systemctl daemon-reload
    started_new=true
    gateway_systemctl enable --now lemongate.service
    local ready=false attempt failure='Public CA export failed.'
    for ((attempt = 0; attempt < 30; attempt++)); do
        ready=false
        if [[ $method == podman ]]; then
            if gateway_podman exec lemongate /usr/local/bin/lemongate export-ca >"$work/root.crt" 2>"$work/readiness-error"; then ready=true; fi
        elif as_account lemongate "$gateway_home" "$bundle_link/bin/lemongate" export-ca --state "$base/state" >"$work/root.crt" 2>"$work/readiness-error"; then ready=true; fi
        failure='Public CA export failed.'
        if "$ready"; then
            local first authority connect host destination_port destination=127.0.0.1
            first=${origins%%,*}
            authority=${first#https://}
            # Loopback connect preserves the configured URL authority and certificate name.
            if [[ $authority == \[*\] ]]; then
                host=$authority
                connect=443
            elif [[ $authority == *:* ]]; then
                host=${authority%:*}
                connect=${authority##*:}
            else
                host=$authority
                connect=443
            fi
            destination_port=$connect
            if [[ ${listen_port:-0} != 0 ]]; then destination_port=$listen_port; fi
            if [[ $host == '[::1]' ]]; then destination='[::1]'; fi
            if curl --noproxy '*' --fail --silent --show-error --cacert "$work/root.crt" --connect-to "$host:$connect:$destination:$destination_port" \
                --connect-timeout 2 --max-time 5 "$first/ping/" >"$work/ping.json" 2>"$work/readiness-error"; then
                if jq -e '.status == "ok"' "$work/ping.json" >/dev/null 2>"$work/readiness-error"; then return; fi
                failure='HTTPS responded but /ping/ did not return the expected JSON.'
            else failure='CA-verified HTTPS request failed.'; fi
        fi
        sleep 1
    done
    printf 'Readiness check for %s/ping/: %s\n' "${origins%%,*}" "$failure" >&2
    cat "$work/readiness-error" >&2
    cp -p "$work/readiness-error" "$backup/readiness-error.txt"
    fail 'Gateway HTTPS readiness failed. Inspect the lemongate account user service and journal; your private backup is retained.'
}

# ---- Optional Prometheus forwarding ----
collect_monitoring_settings() {
    monitoring_action=none
    monitoring_dir=$base/monitoring
    if [[ -f $monitoring_dir/settings.json ]]; then monitoring_action=keep; fi
    [[ ${setup_metrics:-false} == true ]] || return 0
    monitoring_action=configure
    local current_url='' current_user='' current_cluster=default current_password=''
    if [[ -f $monitoring_dir/settings.json ]]; then
        current_url=$(jq -er .url "$monitoring_dir/settings.json")
        current_user=$(jq -r .user "$monitoring_dir/settings.json")
        current_cluster=$(jq -r .cluster "$monitoring_dir/settings.json")
        current_password=$(cat "$monitoring_dir/remote-password")
    fi
    while true; do
        prompt_default 'METRICS_REMOTE_WRITE_URL (https://...)' "$current_url" metrics_url
        if [[ $metrics_url =~ ^https://[^/@[:space:]]+(/[^[:space:]]*)?$ && $metrics_url != *[[:cntrl:]]* && $metrics_url != *,* && $metrics_url != *\#* ]]; then break; fi
        printf 'Use an HTTPS URL without embedded credentials, commas or fragments.\n' >&3
    done
    prompt_default 'METRICS_REMOTE_WRITE_BASIC_AUTH_USER (- for no basic auth)' "$current_user" metrics_user
    [[ $metrics_user != - ]] || metrics_user=''
    [[ $metrics_user != *[[:cntrl:]]* && $metrics_user != *,* ]] || fail 'Invalid remote-write username.'
    metrics_password=''
    if [[ -n $metrics_user ]]; then
        printf 'METRICS_REMOTE_WRITE_BASIC_AUTH_PASS (Enter keeps saved password for same user): ' >&3
        IFS= read -rs -u 3 metrics_password || fail 'Input ended.'
        printf '\n' >&3
        if [[ -z $metrics_password && $metrics_user == "$current_user" ]]; then metrics_password=$current_password; fi
        [[ -n $metrics_password && $metrics_password != *[[:cntrl:]]* && $metrics_password != [[:space:]]* && $metrics_password != *[[:space:]] ]] || fail 'Use a non-empty password on one line, without surrounding whitespace.'
    fi
    prompt_default NODE_CLUSTER "$current_cluster" metrics_cluster
    [[ $metrics_cluster != *[[:cntrl:]]* ]] || fail 'Invalid cluster label.'
    # Read only the installer's literal key format; never execute EnvironmentFile.
    metrics_key=${api_key:-}
    if [[ -z $metrics_key && -f $native_keys ]]; then
        metrics_key=$(awk '/^LEMONADE_API_KEY=/ {sub(/^[^=]*=/, ""); value=$0} END {print value}' "$native_keys")
    fi
    if [[ ! $metrics_key =~ ^[A-Za-z0-9._~+/=-]{16,}$ ]]; then
        prompt_secret 'LEMONADE_API_KEY (regular scrape key)' metrics_key
    fi
}

write_monitoring_config() {
    local destination=$1 target=${metrics_upstream:?Native loopback URL is required} instance node timezone
    [[ $target =~ ^http://(localhost|127\.([0-9]{1,3}\.){2}[0-9]{1,3}|\[[0:]+1\])(:[0-9]{1,5})?$ ]] || fail 'Local metrics must use the configured HTTP loopback upstream.'
    instance=$(printf '%s' "$origins" | jq -Rr 'split(",") | (map(select(test("^https://[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+:")))[0] // .[0])')
    node=$(hostname -s)
    timezone=$(timedatectl show -p Timezone --value 2>/dev/null || true)
    if [[ -z $timezone ]]; then
        timezone=$(readlink -f /etc/localtime 2>/dev/null || true)
        timezone=${timezone#*/zoneinfo/}
        [[ $timezone != /* ]] || timezone=Etc/UTC
    fi
    timezone=${timezone:-Etc/UTC}
    [[ $timezone != *[[:cntrl:]]* ]] || fail 'Invalid host timezone.'
    jq -n --arg node "$node" --arg cluster "$metrics_cluster" --arg target "${target#http://}" --arg instance "${instance#https://}" \
        '{global:{scrape_interval:"10s",external_labels:{node_id:$node,node_name:$node,node_cluster:$cluster}},scrape_configs:[{job_name:"lemonade",scheme:"http",metrics_path:"/metrics",scrape_timeout:"8s",follow_redirects:false,authorization:{type:"Bearer",credentials_file:"/config/api-key"},static_configs:[{targets:[$target]}],relabel_configs:[{target_label:"instance",replacement:$instance}]},{job_name:"vmagent",static_configs:[{targets:["127.0.0.1:18429"]}]}]}' >"$destination/prometheus.yml"
    jq -n --arg url "$metrics_url" --arg user "$metrics_user" --arg cluster "$metrics_cluster" \
        '{url:$url,user:$user,cluster:$cluster}' >"$destination/settings.json"
    printf '%s\n' '-promscrape.config=/config/prometheus.yml' "-remoteWrite.url=$metrics_url" \
        '-remoteWrite.forcePromProto=true' '-remoteWrite.maxDiskUsagePerURL=1GB' \
        '-remoteWrite.tmpDataPath=/queue' '-httpListenAddr=127.0.0.1:18429' \
        '-enableMultitenancyViaHeaders=false' "-loggerTimezone=$timezone" >"$destination/args"
    if [[ -n $metrics_user ]]; then
        # vmagent's array flag parser treats a quoted string as one value.
        printf '%s\n' "-remoteWrite.basicAuth.username=$(jq -nr --arg user "$metrics_user" '$user|tojson')" \
            '-remoteWrite.basicAuth.passwordFile=/config/remote-password' >>"$destination/args"
    fi
    printf '%s' "$metrics_key" >"$destination/api-key"
    printf '%s' "$metrics_password" >"$destination/remote-password"
    cat >"$destination/start.sh" <<'START'
#!/bin/sh
set -eu
set --
while IFS= read -r arg || [ -n "$arg" ]; do
    set -- "$@" "$arg"
done < /config/args
exec /vmagent-prod "$@"
START
}

monitoring_port_available() {
    if command -v ss >/dev/null; then
        [[ -z $(ss -H -ltn 'sport = :18429') ]]
    else
        if curl --noproxy '*' --silent --connect-timeout 1 --max-time 2 http://127.0.0.1:18429/ >/dev/null 2>&1; then return 1; fi
        return 0
    fi
}

on_monitoring_exit() {
    local code=$?
    trap - EXIT
    if [[ $monitoring_success != true ]]; then
        if [[ $monitoring_switched == true ]]; then
            gateway_systemctl stop lemongate-metrics.service || true
            gateway_podman rm lemongate-metrics >/dev/null || true
            if [[ -n $monitoring_previous ]]; then gateway_podman rename "$monitoring_previous" lemongate-metrics || true; fi
            if [[ -d $monitoring_dir ]]; then
                as_account lemongate "$gateway_home" tar -C "$monitoring_dir" -cpf - . >"$backup/failed-monitoring.tar" || true
                as_account lemongate "$gateway_home" rm -rf -- "$monitoring_dir"
            fi
            if [[ -f $backup/monitoring.tar ]]; then
                as_account lemongate "$gateway_home" mkdir -m 700 "$monitoring_dir"
                as_account lemongate "$gateway_home" tar -C "$monitoring_dir" --no-same-owner -xpf - <"$backup/monitoring.tar"
            fi
            if [[ -f $backup/metrics.service ]]; then
                # shellcheck disable=SC2016
                as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$metrics_unit" <"$backup/metrics.service"
            else
                gateway_systemctl disable lemongate-metrics.service || true
                as_account lemongate "$gateway_home" rm -f "$metrics_unit"
            fi
            gateway_systemctl daemon-reload || true
            if [[ $monitoring_was_running == true ]]; then gateway_systemctl start lemongate-metrics.service || true; fi
        fi
        if [[ $monitoring_switched != true && $monitoring_stopped == true && $monitoring_was_running == true ]]; then
            gateway_systemctl start lemongate-metrics.service || true
        fi
        gateway_podman rm --ignore "$monitoring_candidate" >/dev/null || true
        emphasise '1;33' 'Metrics setup failed. LemonGate remains running.' >&2
        printf '\nInspect the metrics service, then rerun the installer:\n  sudo -u lemongate env XDG_RUNTIME_DIR=/run/user/%s systemctl --user status lemongate-metrics\n' "$(id -u lemongate)" >&2
    fi
    [[ -z $monitoring_stage ]] || as_account lemongate "$gateway_home" rm -rf -- "$monitoring_stage"
    unset metrics_key metrics_password
    exit "$code"
}

# The collector transaction intentionally isolates its credentials and exit trap.
# shellcheck disable=SC2030
setup_monitoring() (
    [[ ${monitoring_action:-none} != none ]] || return 0
    message 'Metrics forwarding'
    printf 'Preparing vmagent and retaining its queue...\n'
    local monitoring_success=false monitoring_switched=false monitoring_was_running=false monitoring_stopped=false
    local monitoring_previous='' monitoring_stage='' monitoring_candidate="lemongate-metrics-new-$$"
    local metrics_unit metrics_key=${metrics_key:-} metrics_password=${metrics_password:-}
    metrics_unit="$(dirname "$unit_file")/lemongate-metrics.service"
    trap on_monitoring_exit EXIT
    # Rootless Podman may also host the collector alongside a binary gateway.
    if ! command -v podman >/dev/null; then install_packages podman; fi
    prepare_subids
    gateway_podman info >/dev/null || fail 'Metrics requires working rootless Podman.'
    local monitoring_image=docker.io/victoriametrics/vmagent:latest
    local prepared
    prepared=$(mktemp -d "$work/monitoring.XXXXXXXX")
    if [[ $monitoring_action == keep ]]; then
        metrics_url=$(as_account lemongate "$gateway_home" cat "$monitoring_dir/settings.json" | jq -er .url)
        metrics_user=$(as_account lemongate "$gateway_home" cat "$monitoring_dir/settings.json" | jq -r .user)
        metrics_cluster=$(as_account lemongate "$gateway_home" cat "$monitoring_dir/settings.json" | jq -r .cluster)
        metrics_key=$(as_account lemongate "$gateway_home" cat "$monitoring_dir/api-key")
        metrics_password=$(as_account lemongate "$gateway_home" cat "$monitoring_dir/remote-password")
    fi
    if [[ ${reconfigure:-false} == true ]]; then metrics_key=$(saved_native_key LEMONADE_API_KEY); fi
    # The collector is on this host: avoid the LAN gateway and its anonymous probes.
    if [[ $method == podman ]]; then
        gateway_podman cp lemongate:/state/config.json - | tar -xO >"$work/monitoring-gateway.json"
    else
        as_account lemongate "$gateway_home" cat "$base/state/config.json" >"$work/monitoring-gateway.json"
    fi
    metrics_upstream=$(jq -er .upstream "$work/monitoring-gateway.json")
    write_monitoring_config "$prepared"
    if [[ -d $monitoring_dir ]]; then
        as_account lemongate "$gateway_home" tar -C "$monitoring_dir" -cpf - . >"$backup/monitoring.tar"
    fi
    if [[ -e $metrics_unit ]]; then
        as_account lemongate "$gateway_home" cat "$metrics_unit" >"$backup/metrics.service"
        grep -q '^# Managed by LemonGate install.sh$' "$backup/metrics.service" || fail 'The metrics service is customised; use the manual guide.'
    fi
    if gateway_podman container exists lemongate-metrics; then
        [[ -f $backup/metrics.service && -f $monitoring_dir/settings.json ]] || fail 'Unmanaged metrics container; use the manual guide.'
    else
        monitoring_port_available || fail 'Port 18429 is occupied. Stop the other collector or use the Compose guide; LemonGate is running.'
    fi
    gateway_podman pull --quiet "$monitoring_image" >/dev/null
    monitoring_stage=$(as_account lemongate "$gateway_home" mktemp -d "$base/.monitoring.XXXXXXXX")
    local file
    for file in settings.json prometheus.yml args start.sh api-key remote-password; do
        # shellcheck disable=SC2016 # Destination is interpreted after dropping identity.
        as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$monitoring_stage/$file" <"$prepared/$file"
    done
    # Check the generated scrape file before touching a working collector.
    if ! gateway_podman run --rm --network none -v "$monitoring_stage:/config:ro,Z" "$monitoring_image" \
        -promscrape.config=/config/prometheus.yml -promscrape.config.dryRun >"$work/metrics-validation.log" 2>&1; then
        cat "$work/metrics-validation.log" >&2
        fail 'Metrics configuration validation failed.'
    fi
    gateway_podman volume create --ignore lemongate-metrics-queue >/dev/null
    if gateway_podman container exists lemongate-metrics; then
        if gateway_systemctl is-active --quiet lemongate-metrics.service; then monitoring_was_running=true; fi
        monitoring_stopped=true
        gateway_systemctl stop lemongate-metrics.service
        local previous_name="lemongate-metrics-previous-$$"
        gateway_podman rename lemongate-metrics "$previous_name"
        monitoring_previous=$previous_name
    fi
    monitoring_switched=true
    as_account lemongate "$gateway_home" rm -rf -- "$monitoring_dir"
    as_account lemongate "$gateway_home" mv -T "$monitoring_stage" "$monitoring_dir"
    monitoring_stage=''
    gateway_podman create --name "$monitoring_candidate" --network host --user 0:0 --read-only \
        --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,size=16m \
        --entrypoint /bin/sh -v "$monitoring_dir:/config:ro,Z" \
        -v lemongate-metrics-queue:/queue "$monitoring_image" /config/start.sh >/dev/null
    gateway_podman rename "$monitoring_candidate" lemongate-metrics
    cat >"$work/metrics-unit" <<EOF
# Managed by LemonGate install.sh
[Unit]
Description=LemonGate Prometheus forwarding
After=lemongate.service
[Service]
ExecStart=$(unit_quote "$(command -v podman)") start --attach lemongate-metrics
ExecStop=$(unit_quote "$(command -v podman)") stop --ignore --time 10 lemongate-metrics
Restart=always
RestartSec=5
TimeoutStopSec=30
[Install]
WantedBy=default.target
EOF
    # shellcheck disable=SC2016
    as_account lemongate "$gateway_home" sh -c 'umask 077; cat > "$1"' sh "$metrics_unit" <"$work/metrics-unit"
    gateway_systemctl daemon-reload
    gateway_systemctl enable --now lemongate-metrics.service >/dev/null
    local ready=false attempt
    for attempt in {1..20}; do
        if curl --noproxy '*' --fail --silent --show-error --max-time 2 http://127.0.0.1:18429/health >/dev/null 2>&1 &&
            [[ $(gateway_podman inspect --format '{{.State.Running}}' lemongate-metrics) == true ]] &&
            gateway_systemctl is-active --quiet lemongate-metrics.service; then
            ready=true
            break
        fi
        sleep 1
    done
    "$ready" || fail 'The metrics listener did not become ready.'
    monitoring_success=true
    if [[ -n $monitoring_previous ]]; then gateway_podman rm "$monitoring_previous" >/dev/null; fi
    printf 'Metrics forwarding is ready.\n'
)

# Remove only stopped installer snapshots and unused images from this project.
postinstall_cleanup() {
    [[ $method == podman ]] || return 0
    printf 'Removing unused LemonGate images...\n'
    local current container candidate
    current=$(gateway_podman inspect --format '{{.Image}}' lemongate) || return 0
    current=${current#sha256:}
    while IFS= read -r container; do
        [[ -n $container ]] || continue
        # No force: a container started by another process is retained.
        gateway_podman rm --ignore "$container" >/dev/null || printf 'Retained gateway snapshot still in use: %s\n' "$container" >&2
    done < <(gateway_podman ps -a --filter status=exited --filter 'name=^lemongate-previous-' --format '{{.ID}}')
    while IFS= read -r candidate; do
        [[ -n $candidate && ${candidate#sha256:} != "$current" ]] || continue
        gateway_podman image rm "$candidate" >/dev/null 2>&1 || printf 'Retained LemonGate image still referenced: %s\n' "$candidate" >&2
    done < <(gateway_podman images --no-trunc --filter 'label=org.opencontainers.image.source=https://github.com/Streaming-Tech/lemongate' --format '{{.ID}}' | sort -u)
    old_container=''
}

finish_install() {
    mkdir -p "$config_home"
    if [[ $method == podman ]]; then
        gateway_podman inspect lemongate >"$config_home/container.json.new"
        mv "$config_home/container.json.new" "$config_home/container.json"
    fi
    printf '%s\n' "$version" >"$config_home/version.new"
    printf '%s\n' "$method" >"$config_home/install-method.new"
    mv "$config_home/version.new" "$config_home/version"
    mv "$config_home/install-method.new" "$config_home/install-method"
    success=true
    rm -f "$config_home/install-pending"
    printf 'Gateway is ready.\n'
}

print_summary() {
    printf '\n'
    emphasise '1;32' "LemonGate $version is running ($method)."
    printf '\n\n'
    emphasise '1' 'Open in your browser'
    printf '\n'
    local address
    local -a addresses
    IFS=, read -r -a addresses <<<"$origins"
    for address in "${addresses[@]}"; do
        printf '  '
        emphasise '1;36' "$address"
        printf '\n'
    done
    if [[ ${monitoring_action:-none} != none ]]; then
        printf '\nMetrics: forwarding enabled; local targets at http://127.0.0.1:18429/targets\n'
    fi
    message 'Manage the service'
    printf '  '
    emphasise '1;36' "sudo -u lemongate env XDG_RUNTIME_DIR=/run/user/$(id -u lemongate) systemctl --user status lemongate"
    printf '\nBackup: %s\n' "$backup"
    message 'Connection help'
    printf '  CA trust: https://github.com/%s/blob/master/docs/trust.md\n' "$REPOSITORY"
    printf '  DNS and firewall: https://github.com/%s/blob/master/docs/troubleshooting.md\n' "$REPOSITORY"
    printf '\nRerun this installer to upgrade or reinstall.\n'
}

on_exit() {
    local code=$?
    trap - EXIT
    unset api_key admin_key browser_password metrics_key metrics_password
    if [[ ${success:-false} != true && -n ${backup:-} ]]; then
        printf '\nInstallation did not complete. Private recovery backup: %s\n' "$backup" >&2
        if [[ ${native_changed:-false} == true ]]; then
            local name path
            root_do systemctl stop lemond.service || true
            for name in config keys dropin; do
                case $name in config) path=$native_config ;; keys) path=$native_keys ;; dropin) path=$native_dropin ;; esac
                if [[ -f $backup/no-native-$name ]]; then
                    root_do rm -f -- "$path"
                elif [[ -f $backup/native-$name ]]; then root_do cp -p --remove-destination -- "$backup/native-$name" "$path"; fi
            done
            root_do systemctl daemon-reload || true
            if ! "$native_was_enabled"; then root_do systemctl disable lemond.service || true; fi
            if "$native_was_running"; then root_do systemctl start lemond.service || true; fi
        fi
        # Do not run an old binary against possibly changed state. Preserve both
        # containers/bundles and the stopped-state snapshot for explicit recovery.
        if [[ ${started_new:-false} == true || ${state_changed:-false} == true ]]; then
            gateway_systemctl disable --now lemongate.service || true
            printf 'New gateway stopped. Use docs/upgrades.md to recover from the snapshot; state was not deleted.\n' >&2
        elif [[ ${gateway_stopped:-false} == true ]]; then
            if [[ $method == podman ]]; then
                if [[ -n ${old_container:-} ]]; then
                    gateway_podman rm --force --ignore lemongate >/dev/null || true
                    gateway_podman rename "$old_container" lemongate || true
                fi
                if [[ ${old_running:-false} == true ]]; then
                    if [[ -f $unit_file ]]; then
                        gateway_systemctl start lemongate.service || true
                    else gateway_podman start lemongate >/dev/null || true; fi
                fi
            else
                if [[ ${old_running:-false} == true ]]; then gateway_systemctl start lemongate.service || true; fi
            fi
        fi
    fi
    [[ -z ${work:-} ]] || rm -rf -- "$work"
    [[ -z ${stage:-} ]] || rm -rf -- "$stage"
    [[ -z ${setup:-} ]] || rm -rf -- "$setup"
    exit "$code"
}

main() {
    parse_options "$@" || return 0
    export LC_ALL=C
    set +x
    set +a
    # shellcheck disable=SC2031 # Clear export flags in the parent before collecting credentials.
    export -n api_key admin_key browser_password confirmation metrics_key metrics_password
    umask 077
    preflight
    exec 3<>/dev/tty || fail 'An interactive terminal is required.'
    collect_settings
    root_do install -d -m 700 "$backup_root"
    exec 9>"${backup_root%/backups}/install.lock"
    flock -n 9 || fail 'Another installer is running.'
    work=$(mktemp -d "${backup_root%/backups}/.install.XXXXXXXX")
    success=false native_changed=false started_new=false state_changed=false gateway_stopped=false old_origins='' backup='' old_container='' stage='' setup=''
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    prepare_account
    as_account lemongate "$gateway_home" mkdir -p "$base" "$(dirname "$unit_file")"
    root_do install -d -m 700 "$config_home"
    root_do install -d -m 755 "$release_root"
    choose_method
    stage_release
    backup_installation
    if ! "$existing"; then
        printf '%s\n' "$backup" >"$config_home/install-pending"
        initialise_state
        # The pending marker blocks upgrades until first-time native setup passes.
        printf '%s\n' "$method" >"$config_home/install-method"
    elif "$reconfigure"; then
        reconfigure_state
    fi
    read_origins
    if ! "$existing" || "$reconfigure"; then configure_native; fi
    start_gateway
    finish_install
    postinstall_cleanup
    setup_monitoring
    print_summary
}

if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main "$@"; fi
