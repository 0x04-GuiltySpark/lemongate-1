#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031,SC2032
# Cases intentionally isolate variables in subshells; sudo is a first-party mock.
# Isolated installer contract checks: no real sudo, package install or service calls.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

# A first-party CLI fixture represents release executables. Actual managed-secret
# handling and authentication are covered by Go and AuthCrunch integration tests.
cat >"$scratch/fixture-cli" <<'CLI'
#!/usr/bin/env bash
set -euo pipefail
operation=$1; shift
state= port=8443 listener=0 admin= password= origin= aliases=()
while (($#)); do
 case $1 in
  --state) state=$2; shift 2 ;;
  --admin-key-file) admin=$2; shift 2 ;;
  --password-file) password=$2; shift 2 ;;
  --port) port=$2; shift 2 ;;
  --listen-port) listener=$2; shift 2 ;;
  --clear-aliases) aliases=(); shift ;;
  --origin) origin=$2; shift 2 ;;
  --alias) aliases+=("$2"); shift 2 ;;
  --managed-secrets) shift ;;
  *) exit 2 ;;
 esac
done
case $operation in
 init)
  [[ ! -e $state/config.json ]]
  mkdir -p "$state/credentials"
  cp "$admin" "$state/credentials/admin"
  [[ -s $password ]]
  alias_json=$(printf '%s\n' "${aliases[@]}" | jq -R . | jq -s .)
  jq -n --arg origin "${origin:-https://fixture:$port}" --arg admin "$state/credentials/admin" --argjson aliases "$alias_json" \
   '{origin:$origin,aliases:$aliases,admin_key_file:$admin,password_hash:"fixture-hash",tls:"internal",upstream:"http://127.0.0.1:13305"}' > "$state/config.json" ;;
 configure)
  alias_json=$(printf '%s\n' "${aliases[@]}" | jq -R 'select(length>0)' | jq -s .)
  jq --arg origin "$origin" --argjson aliases "$alias_json" --argjson port "$listener" \
    '.origin=$origin | .aliases=$aliases | .listen_port=$port' "$state/config.json" >"$state/updated"
  mv "$state/updated" "$state/config.json"
  if [[ -n $admin ]]; then cp "$admin" "$state/credentials/admin"; fi
  if [[ -n $password ]]; then jq '.password_hash="replacement-hash"' "$state/config.json" >"$state/updated"; mv "$state/updated" "$state/config.json"; fi ;;
 origins) jq -r '[.origin]+(.aliases//[]) | join(",")' "$state/config.json" ;;
 export-ca) printf 'fixture-public-ca\n' ;;
 *) exit 3 ;;
esac
CLI
chmod +x "$scratch/fixture-cli"

fixture() {
    # shellcheck source=install.sh
    source "$root/install.sh"
    fixture_root=$(mktemp -d "$scratch/case.XXXXXXXX")
    HOME=$fixture_root/home
    mkdir -p "$HOME" "$fixture_root/native" "$fixture_root/mock-containers" "$fixture_root/mock-state"
    gateway_home=$HOME
    base=$HOME/.local/share/lemongate
    backup_root=$base/backups
    release_root=$base/releases
    bundle_link=$base/current
    config_home=$HOME/.config/lemongate
    unit_file=$HOME/.config/systemd/user/lemongate.service
    native_config=$fixture_root/native/config.json
    native_keys=$fixture_root/native/keys.env
    native_dropin=$fixture_root/native/unit/90-lemongate.conf
    work=$fixture_root/work
    mkdir -p "$work" "$base/backups" "$config_home"
    events=$fixture_root/events
    : >"$events"
    arch=amd64 package_manager=dnf method='' existing=false
    monitoring_action=none reconfigure=false setup_metrics=false state_changed=false
    success=false native_changed=false started_new=false gateway_stopped=false
    backup='' old_container='' stage=''
    mock_podman=true mock_package=true mock_unit=true mock_ready=true mock_bad_checksum=false mock_create_fail=false
    mock_manager_running=true mock_account_exists=true mock_export_failure=false
    mock_network=host mock_container_missing=false mock_volume_available=true
    setup=''
    as_account() {
        local account=$1 account_home=$2
        shift 2
        printf 'as %s %s\n' "$account" "$*" >>"$events"
        [[ $account == lemongate && $account_home == "$gateway_home" ]]
        "$@"
    }
    root_do() { sudo "$@"; }
    prepare_subids() { printf 'subids lemongate\n' >>"$events"; }
    version=v0.6.0 server_name=fixture port=9443
    api_key=regular-key-fixture-12345 admin_key=admin-key-fixture-12345 browser_password=browser-password-fixture-12345
    mock_state=$fixture_root/mock-state
    prepare_bundle
}

prepare_bundle() {
    local folder=$fixture_root/release/lemongate_0.6.0_linux_amd64
    mkdir -p "$folder/bin" "$folder/licenses"
    cp "$scratch/fixture-cli" "$folder/bin/lemongate"
    cp "$scratch/fixture-cli" "$folder/bin/lemongate-adapter"
    cp "$scratch/fixture-cli" "$folder/bin/authcrunch"
    printf 'fixture licence\n' >"$folder/licenses/LICENSE"
    tar -czf "$fixture_root/bundle.tar.gz" -C "$fixture_root/release" "$(basename "$folder")"
    mock_checksum=$(sha256sum "$fixture_root/bundle.tar.gz")
    mock_checksum=${mock_checksum%% *}
}

# Mocks are functions visible to sourced installer functions. Calls remain bounded
# to the private fixture tree; sudo never elevates or invokes the real sudo tool.
command() {
    if [[ ${1:-} == -v && ${2:-} == podman && $mock_podman == false ]]; then return 1; fi
    if [[ ${1:-} == -v ]]; then
        type -t "$2" >/dev/null || return 1
        printf "/fixture/bin/%s\n" "$2"
    else "$@"; fi
}
id() { if [[ $1 == -u ]]; then
    if [[ ${2:-} == lemongate ]]; then printf '1001\n'; elif [[ -n ${2:-} ]]; then printf '1000\n'; else printf '0\n'; fi
else printf 'fixture\n'; fi; }
getent() {
    if [[ ${2:-} == lemongate ]]; then
        "$mock_account_exists" || return 2
        printf 'lemongate:x:1001:1001::%s:/usr/sbin/nologin\n' "$gateway_home"
    else return 2; fi
}
uname() { if [[ $1 == -s ]]; then printf 'Linux\n'; else printf 'x86_64\n'; fi; }
rpm() { "$mock_package"; }
dnf() {
    printf 'package %s\n' "$*" >>"$events"
    if [[ ${1:-} == install ]]; then mock_podman=true; fi
}
systemctl() {
    printf 'service %s\n' "$*" >>"$events"
    case "$*" in
    *show-environment*)
        if ! "$mock_manager_running"; then
            printf 'fixture: user manager unavailable\n' >&2
            return 1
        fi
        return 0
        ;;
    *'-p LoadState'*) if "$mock_unit"; then printf 'loaded\n'; else printf 'not-found\n'; fi ;;
    *'-p User'*) printf 'lemonade\n' ;;
    *'-p StateDirectory'*) printf 'lemonade\n' ;;
    *'-p ExecStart'*) printf '{ path=/usr/bin/lemond ; argv[]=/usr/bin/lemond ; }\n' ;;
    *'-p Environment'*) printf '\n' ;;
    *'enable --now lemongate.service'*)
        if [[ $method == podman ]]; then printf 'running\n' >"$fixture_root/running"; fi
        return 0
        ;;
    esac
}
loginctl() {
    printf 'linger %s\n' "$*" >>"$events"
}
sudo() {
    printf 'sudo %s\n' "$*" >>"$events"
    case $1 in
    -v) return 0 ;;
    dnf)
        shift
        dnf "$@"
        ;;
    systemctl)
        shift
        systemctl "$@"
        ;;
    loginctl)
        shift
        loginctl "$@"
        ;;
    install)
        shift
        local -a args=()
        while (($#)); do
            if [[ $1 == -o || $1 == -g ]]; then shift 2; else
                args+=("$1")
                shift
            fi
        done
        install "${args[@]}"
        ;;
    useradd) mock_account_exists=true ;;
    chown | chmod | usermod) return 0 ;;
    mktemp | test | cat | cp | mv | rm)
        local cmd=$1
        shift
        "$cmd" "$@"
        ;;
    *)
        printf 'Unexpected sudo operation\n' >&2
        return 99
        ;;
    esac
}
curl() {
    printf 'curl %s\n' "$*" >>"$events"
    local url='' output='' config=false arg
    while (($#)); do
        arg=$1
        shift
        case $arg in
        -o)
            output=$1
            shift
            ;;
        --config)
            [[ $1 == - ]]
            config=true
            shift
            ;;
        https://* | http://*) url=$arg ;;
        esac
    done
    if [[ $url == https://api.github.com/* ]]; then
        printf '{"tag_name":"v0.6.0"}\n' >"$output"
    elif [[ $url == */SHA256SUMS ]]; then
        if "$mock_bad_checksum"; then
            printf '%064d  lemongate_0.6.0_linux_amd64.tar.gz\n' 0 >"$output"
        else printf '%s  lemongate_0.6.0_linux_amd64.tar.gz\n' "$mock_checksum" >"$output"; fi
    elif [[ $url == *.tar.gz ]]; then
        cp "$fixture_root/bundle.tar.gz" "$output"
    elif [[ $url == http://127.0.0.1:13305/* ]]; then
        if ! "$mock_ready"; then
            printf '503'
            return
        fi
        if "$config"; then
            local secret
            secret=$(cat)
            [[ $secret == *'header = "Authorization: Bearer '* ]] || return 98
            printf '200'
        else printf '401'; fi
    elif [[ $url == */ping/ ]]; then
        if ! "$mock_ready"; then
            printf 'fixture: HTTPS connection refused\n' >&2
            return 7
        fi
        printf '{"status":"ok"}\n'
    else
        printf 'Unexpected mock URL: %s\n' "$url" >&2
        return 97
    fi
}
sleep() { :; }
podman() {
    printf 'podman %s\n' "$*" >>"$events"
    local operation=$1
    shift
    case $operation in
    info | pull | update | start | stop | volume)
        if [[ $operation == volume ]]; then
            case ${1:-} in
            export) tar -cpf - -C "$mock_state" . ;;
            import) tar -xpf - -C "$mock_state" ;;
            exists) "$mock_volume_available" ;;
            esac
        fi
        ;;
    container)
        case $1 in
        exists) [[ -f $fixture_root/mock-containers/$2 ]] ;;
        clone)
            [[ ${2:-} == --help ]] && return 0
            "$mock_create_fail" && return 42
            mock_network=pasta
            cp "$fixture_root/mock-containers/$2" "$fixture_root/mock-containers/$3"
            printf '%s\n' "$4" >"$fixture_root/image"
            ;;
        esac
        ;;
    inspect)
        "$mock_container_missing" && return 125
        if [[ ${1:-} == --format ]]; then
            printf '%s\n' "$mock_network"
        else cat "$fixture_root/inspect.json"; fi
        ;;
    run)
        local -a argv=("$@") cli_args=()
        local i state_flag=false
        for ((i = 0; i < ${#argv[@]}; i++)); do
            if [[ ${argv[i]} == init || ${argv[i]} == origins || ${argv[i]} == configure ]]; then
                cli_args=("${argv[@]:i}")
                state_flag=true
                break
            fi
        done
        "$state_flag" || return 92
        for ((i = 0; i < ${#cli_args[@]}; i++)); do
            case ${cli_args[i]} in /setup/admin-key) cli_args[i]=$setup/admin-key ;; /setup/browser-password) cli_args[i]=$setup/browser-password ;; esac
        done
        "$scratch/fixture-cli" "${cli_args[@]}" --state "$mock_state"
        ;;
    create)
        "$mock_create_fail" && return 42
        [[ " $* " == *' --network host '* ]] || return 94
        printf '%s\n' "$@" >"$fixture_root/create-args"
        mock_network=host mock_container_missing=false
        local mounts='[]' value source destination mode
        local -a args=("$@")
        for ((i = 0; i < ${#args[@]}; i++)); do
            if [[ ${args[i]} == -v ]]; then
                value=${args[i + 1]}
                IFS=: read -r source destination mode <<<"$value"
                mounts=$(jq -nc --argjson mounts "$mounts" --arg source "$source" --arg dest "$destination" --arg mode "$mode" '$mounts + [{Type:(if $source|startswith("/") then "bind" else "volume" end),Name:$source,Source:$source,Destination:$dest,Mode:$mode}]')
            fi
        done
        jq -n --argjson mounts "$mounts" '[{Image:"sha256:fixture-current",HostConfig:{NetworkMode:"host"},Config:{Cmd:["run"]},State:{Running:true},Mounts:$mounts}]' >"$fixture_root/inspect.json"
        touch "$fixture_root/mock-containers/lemongate"
        ;;
    cp)
        local source=${1#*:}
        source=${source#/state/}
        if [[ $2 == - ]]; then tar -C "$mock_state" -cpf - "$source"; else cp "$mock_state/$source" "$2"; fi
        ;;
    exec)
        if "$mock_export_failure"; then
            printf 'fixture: CA export unavailable\n' >&2
            return 1
        fi
        printf 'fixture-public-ca\n'
        ;;
    rename) mv "$fixture_root/mock-containers/$1" "$fixture_root/mock-containers/$2" ;;
    rm) rm -f "$fixture_root/mock-containers/lemongate" ;;
    *)
        printf 'Unexpected podman operation: %s\n' "$operation" >&2
        return 91
        ;;
    esac
}

assert_no_secrets_in_events() {
    if grep -qE 'regular-key-fixture|admin-key-fixture|browser-password-fixture' "$events"; then return 1; fi
}

case_binary() (
    fixture
    method=binary
    stage_release
    backup_installation
    initialise_state
    read_origins
    printf '{"custom":"preserved","allowed_origins":"https://old.test:8443,*"}\n' >"$native_config"
    printf 'HF_TOKEN=keep-fixture\nLEMONADE_ALLOWED_ORIGINS=*\n' >"$native_keys"
    configure_native
    start_gateway
    finish_install
    [[ $(cat "$config_home/install-method") == binary ]]
    [[ $(readlink -f "$base/current") == "$release_path" ]]
    jq -e '.custom == "preserved" and .host == "127.0.0.1" and .port == 13305 and (.allowed_origins | contains("https://fixture:9443")) and (.allowed_origins | contains("*") | not)' "$native_config" >/dev/null
    grep -q HF_TOKEN=keep-fixture "$native_keys"
    if grep -q LEMONADE_ALLOWED_ORIGINS "$native_keys"; then exit 1; fi
    grep -q 'run --state' "$unit_file"
    grep -q 'as lemongate systemctl --user enable --now lemongate.service' "$events"
    assert_no_secrets_in_events
    # Same-version reinstall takes a new bundle but retains the exact state.
    cp "$base/state/config.json" "$fixture_root/original-config"
    old_release=$release_path
    existing=true
    native_changed=false
    started_new=false
    stage_release
    backup_installation
    read_origins
    start_gateway
    finish_install
    [[ $old_release != "$release_path" ]]
    cmp "$base/state/config.json" "$fixture_root/original-config"
    tar -tf "$backup/state.tar" >/dev/null
    printf 'PASS binary install and same-version reinstall\n'
)

case_podman() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    configure_native
    start_gateway
    finish_install
    assert_no_secrets_in_events
    # Adopt an existing named container, including extra external-secret mounts.
    jq -n '[{Image:"sha256:fixture-previous",HostConfig:{NetworkMode:"host"},Config:{Cmd:["run"]},State:{Running:true},Mounts:[{Destination:"/state",Type:"volume",Name:"custom-state"},{Destination:"/secrets",Type:"bind",Source:"/fixture/secrets",Mode:"Z",Options:["rbind"],RW:false}]}]' >"$fixture_root/inspect.json"
    existing=true
    native_changed=false
    started_new=false
    cp "$mock_state/config.json" "$fixture_root/original-config"
    stage_release
    backup_installation
    read_origins
    start_gateway
    finish_install
    [[ -n $old_container && -f $fixture_root/mock-containers/$old_container ]]
    cmp "$mock_state/config.json" "$fixture_root/original-config"
    jq -e '.[0].Mounts | length == 2' "$backup/container.json" >/dev/null
    [[ $(awk '/^--network$/ {getline; print}' "$fixture_root/create-args") == host ]]
    grep -qx 'custom-state:/state' "$fixture_root/create-args"
    grep -qx '/fixture/secrets:/secrets:Z,rbind,ro' "$fixture_root/create-args"
    if grep -q 'container clone' "$events"; then exit 1; fi
    printf 'PASS Podman install and existing container upgrade\n'
)

case_selection() (
    fixture
    mock_podman=false
    choose_method
    [[ $method == podman ]]
    grep -q 'package install -y podman' "$events"
    method='' arch=arm64
    choose_method
    [[ $method == binary ]]
    method=binary existing=true arch=amd64
    choose_method
    [[ $method == binary ]]
    printf 'PASS method selection and retention\n'
)

case_missing_native() (
    fixture
    mock_package=false
    if (preflight) >"$work/output" 2>&1; then exit 1; fi
    grep -q 'not Snap' "$work/output"
    if grep -q '^sudo ' "$events"; then exit 1; fi
    printf 'PASS missing native package fails before host changes\n'
)

case_checksum() (
    fixture
    method=binary mock_bad_checksum=true
    if (stage_release) >"$work/output" 2>&1; then exit 1; fi
    [[ ! -e $base/current && ! -e $base/state/config.json ]]
    grep -q 'checksum mismatch' "$work/output"
    printf 'PASS checksum failure before execution\n'
)

case_native_rollback() (
    fixture
    method=binary
    stage_release
    backup_installation
    printf '{"custom":"original"}\n' >"$native_config"
    printf 'ORIGINAL=fixture\n' >"$native_keys"
    cp "$native_config" "$fixture_root/expected-config"
    cp "$native_keys" "$fixture_root/expected-keys"
    origins=https://fixture:9443 mock_ready=false
    if (
        trap on_exit EXIT
        configure_native
    ) >"$fixture_root/failure" 2>&1; then exit 1; fi
    cmp "$native_config" "$fixture_root/expected-config"
    cmp "$native_keys" "$fixture_root/expected-keys"
    [[ ! -e $native_dropin ]]
    printf 'PASS native failure restores prior files\n'
)

case_prompts() (
    fixture
    reconfigure=true # A fresh install uses normal setup even with this flag.
    local_index=0
    answers=("" 9443 short regular-key-fixture-12345 admin-key-fixture-12345 browser-password-fixture-12345 browser-password-fixture-12345 y)
    # A read fixture keeps prompt I/O separate from a piped installer body.
    # shellcheck disable=SC2317
    read() {
        local read_target=${!#}
        ((local_index < ${#answers[@]})) || return 1
        printf -v "$read_target" '%s' "${answers[local_index]}"
        local_index=$((local_index + 1))
    }
    exec 3>/dev/null
    collect_settings
    [[ $port == 9443 && $api_key == regular-key-fixture-12345 && $local_index == 8 ]]
    if grep -q '^sudo ' "$events"; then exit 1; fi
    printf 'PASS prompts validate secrets before host changes\n'
)

case_missing_unit() (
    fixture
    mock_unit=false
    if (preflight) >"$work/output" 2>&1; then exit 1; fi
    grep -q 'unit is missing' "$work/output"
    if grep -q '^sudo ' "$events"; then exit 1; fi
    printf 'PASS missing native unit fails before host changes\n'
)

case_replacement_failure() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    jq -n '[{Image:"sha256:fixture-previous",HostConfig:{NetworkMode:"host"},Config:{Cmd:["run"]},State:{Running:true},Mounts:[{Destination:"/state",Type:"volume",Name:"custom-state"}]}]' >"$fixture_root/inspect.json"
    existing=true mock_create_fail=true
    backup_installation
    cp "$mock_state/config.json" "$fixture_root/original-config"
    set +e
    (
        set -e
        trap on_exit EXIT
        start_gateway
    ) >"$fixture_root/failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 && -f $fixture_root/mock-containers/lemongate ]]
    cmp "$mock_state/config.json" "$fixture_root/original-config"
    grep -q 'podman start lemongate' "$events"
    printf 'PASS replacement creation failure restores the original container\n'
)

case_account_runtime() (
    fixture
    unset XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
    prepare_account
    grep -q 'linger enable-linger lemongate' "$events"
    grep -q 'service start user@1001.service' "$events"
    grep -q 'as lemongate systemctl --user show-environment' "$events"
    printf 'PASS service-account manager starts without a caller session environment\n'
)

case_unavailable_user_manager() (
    fixture
    mock_manager_running=false
    if (prepare_account) >"$work/output" 2>&1; then exit 1; fi
    grep -q 'fixture: user manager unavailable' "$work/output"
    grep -q 'lemongate user manager could not be reached' "$work/output"
    printf 'PASS service-account manager errors remain visible\n'
)

case_account_command_boundary() (
    fixture
    # Exercise the production wrapper, rather than the account fixture.
    source "$root/install.sh"
    runuser() { printf '%s\n' "$@" >"$work/account-args"; }
    unset XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
    as_account lemongate "$gateway_home" podman info
    grep -qx lemongate "$work/account-args"
    grep -qx 'env' "$work/account-args"
    grep -qx -- '-i' "$work/account-args"
    grep -qx 'XDG_RUNTIME_DIR=/run/user/1001' "$work/account-args"
    grep -qx 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1001/bus' "$work/account-args"
    grep -qx "HOME=$gateway_home" "$work/account-args"
    printf 'PASS gateway commands drop identity with explicit account environment\n'
)

case_new_account() (
    fixture
    mock_account_exists=false
    gateway_home=$fixture_root/new-service-home
    prepare_account
    grep -q "sudo useradd --user-group --create-home --home-dir $gateway_home --shell /usr/sbin/nologin lemongate" "$events"
    printf 'PASS fresh setup creates a dedicated non-login account\n'
)

case_subid_allocation() (
    fixture
    printf 'other:100000:65536\n' >"$work/subuid"
    printf 'another:300000:100000\n' >"$work/subgid"
    [[ $(available_subid_range "$work/subuid" "$work/subgid") == 400000-465535 ]]
    printf 'PASS subordinate ID allocation avoids both existing maps\n'
)

case_readiness_diagnostics() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    mock_ready=false
    if (start_gateway) >"$work/failed-ping" 2>&1; then exit 1; fi
    grep -q 'fixture: HTTPS connection refused' "$work/failed-ping"
    mock_export_failure=true
    if (start_gateway) >"$work/failed-export" 2>&1; then exit 1; fi
    grep -q 'fixture: CA export unavailable' "$work/failed-export"
    printf 'PASS readiness failure exposes HTTPS and CA-export errors\n'
)

case_wrong_network_refused() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    mock_network=pasta
    if (start_gateway) >"$work/wrong-network" 2>&1; then exit 1; fi
    grep -q 'must use host networking' "$work/wrong-network"
    if grep -q 'enable --now lemongate.service' "$events"; then exit 1; fi
    printf 'PASS isolated container networking is rejected before service startup\n'
)

case_default_mount_options() (
    fixture
    jq -n '[{HostConfig:{NetworkMode:"host"},Config:{Cmd:["run"]},Mounts:[{Type:"volume",Name:"lemongate-state",Destination:"/state",Options:["nodev","nosuid","noexec","rbind"],RW:true}]}]' >"$fixture_root/inspect.json"
    prepare_container_replacement
    printf '%s\n' "${create_args[@]}" >"$work/args"
    grep -qx 'lemongate-state:/state:nodev,noexec,nosuid,rbind' "$work/args"
    printf 'PASS standard volume security options survive replacement\n'
)

case_binary
case_podman
case_selection
case_missing_native
case_checksum
case_native_rollback
case_prompts
case_missing_unit
case_replacement_failure
case_account_runtime
case_unavailable_user_manager
case_account_command_boundary
case_new_account
case_subid_allocation
case_readiness_diagnostics
case_wrong_network_refused
case_default_mount_options
case_monitoring_prompts() (
    fixture
    umask 077
    exec 3>/dev/null
    local_index=0
    setup_metrics=true
    # shellcheck disable=SC2016 # Literal password character.
    answers=(http://insecure.invalid https://receiver.test/api/v1/write 'metrics user' 'synthetic pass$word' '')
    # shellcheck disable=SC2317 # Invoked indirectly by installer prompts.
    read() {
        local read_target=${!#}
        ((local_index < ${#answers[@]})) || return 1
        printf -v "$read_target" '%s' "${answers[local_index]}"
        local_index=$((local_index + 1))
    }
    collect_monitoring_settings
    [[ $monitoring_action == configure && $metrics_cluster == default && $metrics_key == "$api_key" ]]
    [[ $metrics_url == https://receiver.test/api/v1/write && $local_index == 5 ]]
    mkdir -p "$work/generated"
    origins='https://fixture:9443,https://192.0.2.10:9443'
    metrics_upstream='http://[::1]:13305'
    write_monitoring_config "$work/generated"
    jq -e '.global.scrape_interval == "10s" and .global.external_labels.node_cluster == "default" and .scrape_configs[0].scheme == "http" and .scrape_configs[0].static_configs[0].targets == ["[::1]:13305"] and .scrape_configs[0].relabel_configs[0].replacement == "192.0.2.10:9443" and (.scrape_configs[0] | has("tls_config") | not) and .scrape_configs[0].follow_redirects == false' "$work/generated/prometheus.yml" >/dev/null
    if grep -qF "$metrics_password" "$work/generated/args"; then exit 1; fi
    if (
        metrics_upstream='http://192.0.2.10:13305'
        write_monitoring_config "$work/generated"
    ) >"$work/remote-target" 2>&1; then exit 1; fi
    grep -q 'loopback upstream' "$work/remote-target"
    grep -qx -- '-remoteWrite.maxDiskUsagePerURL=1GB' "$work/generated/args"
    [[ $(stat -c %a "$work/generated/remote-password") == 600 ]]
    printf 'PASS metrics prompts validate HTTPS and generate private credentials, labels and limits\n'
)

monitoring_fixture() {
    fixture
    method=podman monitoring_action=configure
    monitoring_dir=$base/monitoring
    metrics_url=https://receiver.test/write metrics_user=fixture-user metrics_password=fixture-secret
    metrics_key=regular-metrics-key-fixture metrics_cluster=fixture-cluster
    origins=https://fixture:9443
    backup=$(mktemp -d "$backup_root/metrics.XXXXXXXX")
    mkdir -p "$(dirname "$unit_file")"
    mock_metrics_dry_run=true mock_metrics_health=true mock_metrics_rename=true mock_metrics_process=true
    mock_metrics_port_free=true mock_metrics_volume_failure=false mock_metrics_pull_failure=false
    monitoring_port_available() { "$mock_metrics_port_free"; }
    gateway_podman() {
        printf 'metrics podman %s\n' "$*" >>"$events"
        case $1 in
        info) : ;;
        pull)
            if "$mock_metrics_pull_failure"; then
                printf 'fixture registry error\n' >&2
                return 125
            fi
            if [[ $2 != --quiet ]]; then printf 'fixture pull progress\n' >&2; fi
            printf 'fixture image digest\n'
            ;;
        volume)
            [[ $2 == create ]] || return 92
            if "$mock_metrics_volume_failure"; then
                printf 'fixture volume storage error\n' >&2
                return 125
            fi
            if [[ -f $fixture_root/metrics-queue ]]; then
                [[ $3 == --ignore ]] || {
                    printf 'volume already exists\n' >&2
                    return 125
                }
            else
                printf 'retained queue data\n' >"$fixture_root/metrics-queue"
            fi
            ;;
        cp)
            printf '{"upstream":"http://127.0.0.1:13305"}\n' >"$work/native-url.json"
            tar -C "$work" -cpf - native-url.json
            ;;
        inspect) printf '%s\n' "$mock_metrics_process" ;;
        run)
            printf 'fixture validator detail\n' >&2
            "$mock_metrics_dry_run"
            ;;
        container) [[ -e $fixture_root/mock-containers/lemongate-metrics ]] ;;
        create) touch "$fixture_root/mock-containers/$3" ;;
        rename)
            "$mock_metrics_rename" || return 42
            mv "$fixture_root/mock-containers/$2" "$fixture_root/mock-containers/$3"
            ;;
        rm) rm -f "$fixture_root/mock-containers/${!#}" ;;
        *) return 92 ;;
        esac
    }
    gateway_systemctl() {
        printf 'metrics service %s\n' "$*" >>"$events"
        case $1 in
        is-active) [[ -e $fixture_root/metrics-running ]] ;;
        stop) rm -f "$fixture_root/metrics-running" ;;
        enable | start) touch "$fixture_root/metrics-running" ;;
        esac
    }
    curl() { "$mock_metrics_health"; }
}

case_monitoring_reinstall() (
    monitoring_fixture
    setup_monitoring >"$work/setup-output" 2>&1
    if grep -q 'fixture validator detail\|fixture image digest\|fixture pull progress' "$work/setup-output"; then exit 1; fi
    [[ -e $fixture_root/mock-containers/lemongate-metrics && -e $fixture_root/metrics-running ]]
    cmp "$monitoring_dir/remote-password" <(printf '%s' "$metrics_password")
    grep -q -- '--network none' "$events"
    grep -q -- '--read-only --cap-drop ALL' "$events"
    [[ $(stat -c %a "$monitoring_dir/api-key") == 600 ]]
    if grep -q 'fixture-secret\|regular-metrics-key-fixture' "$events"; then exit 1; fi
    cp "$fixture_root/metrics-queue" "$fixture_root/queue-before"
    # New installer invocation, same queue and saved credentials.
    work=$(mktemp -d "$fixture_root/next.XXXXXXXX")
    monitoring_action=keep
    metrics_key=ignored metrics_password=ignored
    setup_monitoring >"$work/reinstall-output" 2>&1
    if grep -q 'fixture validator detail\|fixture image digest\|fixture pull progress' "$work/reinstall-output"; then exit 1; fi
    [[ $(cat "$monitoring_dir/remote-password") == fixture-secret && $(cat "$monitoring_dir/api-key") == regular-metrics-key-fixture ]]
    [[ -e $fixture_root/mock-containers/lemongate-metrics && -e $fixture_root/metrics-running ]]
    cmp "$fixture_root/metrics-queue" "$fixture_root/queue-before"
    reconfigure=true
    printf 'LEMONADE_API_KEY=rotated-metrics-key-fixture\n' >"$native_keys"
    setup_monitoring >"$work/rotation-output" 2>&1
    [[ $(cat "$monitoring_dir/api-key") == rotated-metrics-key-fixture ]]
    cmp "$fixture_root/metrics-queue" "$fixture_root/queue-before"
    if grep -q 'volume rm\|--force' "$events"; then exit 1; fi
    printf 'PASS metrics setup and reinstall retain credentials and persistent queue\n'
)

case_monitoring_recovery() (
    monitoring_fixture
    mock_metrics_port_free=false
    set +e
    (
        set -e
        setup_monitoring
    ) >"$work/port-failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 && ! -e $monitoring_dir ]]
    if grep -q 'metrics service stop\|metrics podman create' "$events"; then exit 1; fi
    mock_metrics_port_free=true
    setup_monitoring
    work=$(mktemp -d "$fixture_root/next.XXXXXXXX")
    cp "$monitoring_dir/settings.json" "$fixture_root/prior-settings"
    cp "$(dirname "$unit_file")/lemongate-metrics.service" "$fixture_root/prior-unit"
    metrics_cluster=changed mock_metrics_dry_run=false
    : >"$events"
    set +e
    (
        set -e
        setup_monitoring
    ) >"$work/failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 && -e $fixture_root/metrics-running ]]
    cmp "$monitoring_dir/settings.json" "$fixture_root/prior-settings"
    if grep -q 'metrics service stop' "$events"; then exit 1; fi
    grep -q 'fixture validator detail' "$work/failure"
    mock_metrics_dry_run=true
    local failure
    for failure in volume pull; do
        mock_metrics_volume_failure=false mock_metrics_pull_failure=false
        if [[ $failure == volume ]]; then mock_metrics_volume_failure=true; else mock_metrics_pull_failure=true; fi
        : >"$events"
        set +e
        (
            set -e
            setup_monitoring
        ) >"$work/$failure-failure" 2>&1
        code=$?
        set -e
        [[ $code != 0 && -e $fixture_root/metrics-running && -e $fixture_root/mock-containers/lemongate-metrics ]]
        cmp "$monitoring_dir/settings.json" "$fixture_root/prior-settings"
        cmp "$fixture_root/metrics-queue" <(printf 'retained queue data\n')
        grep -q "fixture .* error" "$work/$failure-failure"
        if grep -q 'metrics service stop\|volume rm' "$events"; then exit 1; fi
    done
    mock_metrics_volume_failure=false mock_metrics_pull_failure=false mock_metrics_rename=false
    set +e
    (
        set -e
        setup_monitoring
    ) >"$work/rename-failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 && -e $fixture_root/metrics-running && -e $fixture_root/mock-containers/lemongate-metrics ]]
    cmp "$monitoring_dir/settings.json" "$fixture_root/prior-settings"
    grep -q 'metrics service stop lemongate-metrics.service' "$events"
    mock_metrics_rename=true mock_metrics_health=true mock_metrics_process=false
    : >"$events"
    set +e
    (
        set -e
        setup_monitoring
    ) >"$work/failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 && -e $fixture_root/metrics-running && -e $fixture_root/mock-containers/lemongate-metrics ]]
    cmp "$monitoring_dir/settings.json" "$fixture_root/prior-settings"
    cmp "$(dirname "$unit_file")/lemongate-metrics.service" "$fixture_root/prior-unit"
    grep -q 'LemonGate remains running' "$work/failure"
    grep -q 'metrics service enable --now lemongate-metrics.service' "$events"
    grep -q 'metrics podman rename lemongate-metrics-previous-' "$events"
    if grep -q 'stop lemongate.service' "$events"; then exit 1; fi
    printf 'PASS collector validation/startup failures preserve gateway and restore prior collector\n'
)

case_scoped_image_cleanup() (
    fixture
    method=podman
    old_container=lemongate-previous-fixture
    gateway_podman() {
        printf 'cleanup %s\n' "$*" >>"$events"
        case $1 in
        inspect) printf 'sha256:current\n' ;;
        ps)
            [[ $* == *'status=exited'* && $* == *'name=^lemongate-previous-'* ]]
            printf 'stopped-snapshot\n'
            ;;
        images)
            [[ $* == *'label=org.opencontainers.image.source=https://github.com/Streaming-Tech/lemongate'* ]]
            printf 'sha256:current\nsha256:unused\nsha256:busy\n'
            ;;
        rm) [[ ${!#} == stopped-snapshot ]] ;;
        image) [[ $* == 'image rm sha256:unused' ]] ;;
        esac
    }
    postinstall_cleanup >"$work/cleanup" 2>&1
    grep -q '^cleanup image rm sha256:unused$' "$events"
    if grep -q 'image rm sha256:current\|--force\|volume rm' "$events"; then exit 1; fi
    grep -q 'Retained LemonGate image still referenced: sha256:busy' "$work/cleanup"
    [[ -z $old_container ]]
    printf 'PASS cleanup removes only stopped gateway snapshots and unused project images\n'
)

case_monitoring_prompts
case_monitoring_reinstall
case_monitoring_recovery
case_scoped_image_cleanup

case_removed_active_container() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    start_gateway
    finish_install
    jq '.admin_key_file="/state/credentials/admin"' "$mock_state/config.json" >"$work/container-config"
    mv "$work/container-config" "$mock_state/config.json"
    cp "$mock_state/config.json" "$fixture_root/identity-before"
    printf 'fixture-private-ca' >"$mock_state/ca-key"
    # Retained state from an installation that predates saved container layouts.
    rm -f "$config_home/container.json" "$fixture_root/mock-containers/lemongate"
    mock_container_missing=true existing=true
    : >"$events"
    backup_installation
    read_origins
    start_gateway
    finish_install
    cmp "$mock_state/config.json" "$fixture_root/identity-before"
    [[ $(cat "$mock_state/ca-key") == fixture-private-ca ]]
    [[ -f $fixture_root/mock-containers/lemongate && -z $old_container ]]
    if grep -q ' rename lemongate \| init \|stop lemond' "$events"; then exit 1; fi
    tar -tf "$backup/state.tar" | grep -q config.json
    printf 'PASS removed gateway is recreated from retained state without resetting identity/CA\n'
    # Retained layout also recovers non-default volumes and read-only secrets.
    jq '.[0].Mounts[0].Name="custom-state" | .[0].Mounts += [{Destination:"/secrets",Type:"bind",Source:"/fixture/secrets",Mode:"Z",Options:["rbind"],RW:false}]' "$fixture_root/inspect.json" >"$work/custom-layout"
    mv "$work/custom-layout" "$fixture_root/inspect.json"
    finish_install
    rm "$fixture_root/mock-containers/lemongate"
    mock_container_missing=true
    backup_installation
    read_origins
    start_gateway
    finish_install
    grep -qx 'custom-state:/state' "$fixture_root/create-args"
    grep -qx '/fixture/secrets:/secrets:Z,rbind,ro' "$fixture_root/create-args"
    cmp "$mock_state/config.json" "$fixture_root/identity-before"
    printf 'PASS saved layout restores custom state/secret mounts after container deletion\n'
    # A stopped active container and deleted previous snapshot remain upgradeable.
    jq '.[0].State.Running=false' "$fixture_root/inspect.json" >"$work/stopped-layout"
    mv "$work/stopped-layout" "$fixture_root/inspect.json"
    backup_installation
    [[ $old_running == false ]]
    read_origins
    start_gateway
    finish_install
    rm "$fixture_root/mock-containers/$old_container"
    backup_installation
    read_origins
    start_gateway
    finish_install
    cmp "$mock_state/config.json" "$fixture_root/identity-before"
    printf 'PASS stopped gateway and absent previous snapshots tolerate repeat upgrades\n'
)
case_removed_active_container

case_missing_saved_state() (
    fixture
    method=podman
    stage_release
    backup_installation
    initialise_state
    read_origins
    start_gateway
    finish_install
    cp "$mock_state/config.json" "$fixture_root/identity-before"
    rm "$fixture_root/mock-containers/lemongate"
    mock_container_missing=true mock_volume_available=false existing=true
    : >"$events"
    if (backup_installation) >"$work/missing-volume" 2>&1; then exit 1; fi
    grep -q 'Saved state volume is missing' "$work/missing-volume"
    cmp "$mock_state/config.json" "$fixture_root/identity-before"
    mock_volume_available=true
    rm "$mock_state/config.json"
    if (backup_installation) >"$work/missing-config" 2>&1; then exit 1; fi
    grep -q 'exactly one config.json' "$work/missing-config"
    if grep -q ' init \|volume create\|stop lemond' "$events"; then exit 1; fi
    printf 'PASS missing state/config fails clearly without creating credentials or CA\n'
)
case_missing_saved_state

case_proxy_listener_upgrade() (
    local selected_method config_path
    for selected_method in binary podman; do
        fixture
        method=$selected_method
        stage_release
        backup_installation
        initialise_state
        config_path=$base/state/config.json
        if [[ $method == podman ]]; then config_path=$mock_state/config.json; fi
        jq '.origin="https://gateway.example.test" | .listen_port=9443' "$config_path" >"$work/listener-config"
        mv "$work/listener-config" "$config_path"
        existing=true
        backup_installation
        read_origins
        start_gateway
        grep -q -- '--connect-to gateway.example.test:443:127.0.0.1:9443' "$events"
    done
    printf 'PASS binary/Podman upgrade readiness preserves public authority on a separate listener\n'
)
case_proxy_listener_upgrade

case_installer_options() (
    fixture
    parse_options --configure --setup-metrics-forwarding
    [[ $reconfigure == true && $setup_metrics == true ]]
    parse_options
    [[ $reconfigure == false && $setup_metrics == false ]]
    if (parse_options --confgiure) >"$work/bad-option" 2>&1; then exit 1; fi
    grep -q 'Unknown option' "$work/bad-option"
    bash "$root/install.sh" --help >"$work/help"
    grep -q -- '--setup-metrics-forwarding' "$work/help"
    printf 'PASS installer flags compose, reject typos and offer read-only help\n'
)
case_installer_options

# Responses come from the same terminal descriptor as a curl-piped installer.
# Keep output separate so prompt text cannot overwrite unread fixture responses.
scripted_answers() {
    local_index=0
    # shellcheck disable=SC2317 # Called by sourced prompt functions.
    read() {
        if [[ ${2:-} != -u || ${3:-} != 3 ]]; then
            builtin read -r "$@"
            return
        fi
        local read_target=${!#}
        ((local_index < ${#answers[@]})) || return 1
        printf -v "$read_target" '%s' "${answers[local_index]}"
        local_index=$((local_index + 1))
    }
    exec 3>"$work/prompts"
}

case_monitoring_opt_in() (
    fixture
    exec 3<>"$work/prompts"
    collect_monitoring_settings
    [[ $monitoring_action == none && ! -s $work/prompts ]]
    mkdir -p "$monitoring_dir"
    printf '{"url":"https://receiver.test/write","user":"receiver-user","cluster":"homelab"}\n' >"$monitoring_dir/settings.json"
    printf 'retained-password' >"$monitoring_dir/remote-password"
    collect_monitoring_settings
    [[ $monitoring_action == keep && ! -s $work/prompts ]]
    setup_metrics=true
    answers=('' '' '' '')
    scripted_answers
    collect_monitoring_settings
    [[ $monitoring_action == configure && $metrics_url == https://receiver.test/write && $metrics_user == receiver-user && $metrics_password == retained-password && $metrics_cluster == homelab ]]
    printf 'PASS metrics wizard is explicit; normal upgrades keep settings without reading input\n'
)
case_monitoring_opt_in

case_reconfigure_installation() (
    local selected_method config_path
    for selected_method in binary podman; do
        fixture
        method=$selected_method
        stage_release
        backup_installation
        initialise_state
        read_origins
        configure_native
        start_gateway
        config_path=$base/state/config.json
        if [[ $method == podman ]]; then config_path=$mock_state/config.json; fi
        printf 'retained-private-ca' >"$(dirname "$config_path")/ca-key"
        cp "$config_path" "$work/identity-before"
        existing=true reconfigure=true
        backup_installation
        answers=('' '' '' '' '' '' y)
        scripted_answers
        reconfigure_state
        read_origins
        configure_native
        jq -S 'del(.listen_port)' "$config_path" >"$work/identity-after"
        jq -S 'del(.listen_port)' "$work/identity-before" >"$work/identity-expected"
        cmp "$work/identity-expected" "$work/identity-after"
        [[ $(cat "$(dirname "$config_path")/ca-key") == retained-private-ca ]]
        [[ $(saved_native_key LEMONADE_API_KEY) == regular-key-fixture-12345 && $(saved_native_key LEMONADE_ADMIN_API_KEY) == admin-key-fixture-12345 ]]
        # The native config retains unrelated settings/origins and drops removed
        # gateway aliases, including when the public and listener ports differ.
        jq '.allowed_origins += ",https://other.test:9443" | .max_loaded_models=1' "$native_config" >"$work/extra-native"
        mv "$work/extra-native" "$native_config"
        backup_installation
        answers=('https://public.example.test' 'https://192.0.2.22:9555' 9555 '' '' '' y)
        scripted_answers
        reconfigure_state
        read_origins
        configure_native
        [[ $origins == https://public.example.test,https://192.0.2.22:9555 && $listen_port == 9555 ]]
        jq -e '.allowed_origins | split(",") | sort == ["https://192.0.2.22:9555","https://other.test:9443","https://public.example.test"]' "$native_config" >/dev/null
        jq -e '.max_loaded_models == 1 and .host == "127.0.0.1"' "$native_config" >/dev/null
        start_gateway
        grep -q -- '--connect-to public.example.test:443:127.0.0.1:9555' "$events"
        # Rotate all three secrets without resetting the CA or leaking their values.
        backup_installation
        answers=('' '-' '' replacement-regular-key-12345 replacement-admin-key-12345 replacement-browser-password replacement-browser-password y)
        scripted_answers
        reconfigure_state
        read_origins
        configure_native
        [[ $origins == https://public.example.test ]]
        [[ $(saved_native_key LEMONADE_API_KEY) == replacement-regular-key-12345 && $(saved_native_key LEMONADE_ADMIN_API_KEY) == replacement-admin-key-12345 ]]
        [[ $(cat "$(dirname "$config_path")/credentials/admin") == replacement-admin-key-12345 ]]
        [[ $(cat "$(dirname "$config_path")/ca-key") == retained-private-ca ]]
        if grep -q 'replacement-regular-key\|replacement-admin-key\|replacement-browser-password' "$work/prompts" "$events"; then exit 1; fi
        unset -f read
    done
    printf 'PASS binary/Podman reconfiguration keeps defaults/CA, synchronises aliases and rotates secrets privately\n'
)
case_reconfigure_installation

case_reconfigure_cancel_and_failure() (
    fixture
    method=binary
    stage_release
    backup_installation
    initialise_state
    read_origins
    configure_native
    start_gateway
    existing=true reconfigure=true
    native_changed=false started_new=false state_changed=false
    backup_installation
    cp "$base/state/config.json" "$fixture_root/identity-before"
    cp "$native_config" "$fixture_root/native-before"
    answers=('https://new.test:9443' '' '' '' '' '' n)
    scripted_answers
    # A declined final confirmation must resume the unchanged installation.
    if (
        trap on_exit EXIT
        reconfigure_state
    ) >"$fixture_root/cancel" 2>&1; then exit 1; fi
    cmp "$base/state/config.json" "$fixture_root/identity-before"
    cmp "$native_config" "$fixture_root/native-before"
    grep -q 'service --user start lemongate.service' "$events"
    mkdir -p "$work"
    answers=('https://new.test:9443' '' '' '' '' '' y)
    scripted_answers
    # Native failure restores native files; the changed gateway stays stopped
    # with its pre-change state snapshot retained for explicit recovery.
    mock_ready=false
    set +e
    (
        set -e
        trap on_exit EXIT
        reconfigure_state
        read_origins
        configure_native
    ) >"$fixture_root/failure" 2>&1
    code=$?
    set -e
    [[ $code != 0 ]]
    cmp "$native_config" "$fixture_root/native-before"
    grep -q 'New gateway stopped' "$fixture_root/failure"
    tar -tf "$backup/state.tar" | grep -q config.json
    printf 'PASS cancelled configuration resumes unchanged state; failed native update retains safe recovery\n'
)
case_reconfigure_cancel_and_failure
