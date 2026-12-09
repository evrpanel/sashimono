#!/bin/bash
# Sashimono contract instance user installation script.
# This is intended to be called by Sashimono agent.
version=3.1

cpu=$1
memory=$2
swapmem=$3
disk=$4
contract_dir=$5
contract_uid=$6
contract_gid=$7
peer_port=$8
user_port=$9
gp_tcp_port_start=${10}
gp_udp_port_start=${11}
docker_image=${12}
docker_registry=${13}
outbound_ipv6=${14}
outbound_net_interface=${15}
owner_pubkey=${16:-}

if [ -z "$cpu" ] || [ -z "$memory" ] || [ -z "$swapmem" ] || [ -z "$disk" ] || [ -z "$contract_dir" ] ||
    [ -z "$contract_uid" ] || [ -z "$contract_gid" ] || [ -z "$peer_port" ] || [ -z "$user_port" ] || [ -z "$gp_udp_port_start" ] || [ -z "$gp_tcp_port_start" ] ||
    [ -z "$docker_image" ] || [ -z "$docker_registry" ] || [ -z "$outbound_ipv6" ] || [ -z "$outbound_net_interface" ]; then
    echo "INVALID_PARAMS,INST_ERR" && exit 1
fi

prefix="sashi"
suffix=$(date +%s%N) # Epoch nanoseconds
user="$prefix$suffix"
contract_user="$user-secuser"
group="sashiuser"
cgroupsuffix="-cg"
user_dir=/home/$user
sashi_meta_dir="/etc/sashimono/users/$user"
script_dir=$(dirname "$(realpath "$0")")
docker_bin=$script_dir/dockerbin
docker_img_dir=$docker_bin/images
docker_service="docker.service"
cleanup_dir="/etc/sashimono/cleanup"
cleanup_script="$cleanup_dir/$user.sh"
gp_udp_port_count=2
gp_tcp_port_count=2
osversion=$(grep -ioP '^VERSION_ID=\K.+' /etc/os-release | tr -d '"')

SA_CONFIG="/etc/sashimono/sa.cfg"
MBXRPL_CONFIG="/etc/sashimono/mb-xrpl/mb-xrpl.cfg"
docker_pull_timeout_secs=$(jq -r ".timeouts.docker_pull_secs // empty" "$SA_CONFIG" 2>/dev/null || true)
if [[ ! "$docker_pull_timeout_secs" =~ ^[0-9]+$ ]] || (( docker_pull_timeout_secs < 10 || docker_pull_timeout_secs > 3600 )); then
    docker_pull_timeout_secs=480 # Default 8 minutes for large Docker image pulls & loads (configurable in sa.cfg)
fi
IMAGE_CACHE_MAX_GB=$(jq -r ".system.image_cache_max_gb // empty" "$SA_CONFIG" 2>/dev/null || true)
if [[ "$IMAGE_CACHE_MAX_GB" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    IMAGE_CACHE_CAP_KB=$(awk -v g="$IMAGE_CACHE_MAX_GB" 'BEGIN { v = int(g * 1048576); print (v < 1048576 ? 1048576 : v) }')
else
    if [[ -n "$IMAGE_CACHE_MAX_GB" ]]; then
        echo "Ignoring invalid sa.cfg .system.image_cache_max_gb value '$IMAGE_CACHE_MAX_GB', using automatic cache cap."
    fi
    IMAGE_CACHE_CAP_KB=$(( disk * 2 ))
    if (( IMAGE_CACHE_CAP_KB < 10485760 )); then IMAGE_CACHE_CAP_KB=10485760; fi
fi
# cgroup v2 (unified hierarchy) is mounted as cgroup2fs; hybrid/legacy setups are treated as cgroup v1.
IS_CGROUP_V2=false
[ "$(stat -fc %T /sys/fs/cgroup/ 2>/dev/null || true)" == "cgroup2fs" ] && IS_CGROUP_V2=true
EVERNODE_HOSTNAME=$(jq -r ".hp.host_address // empty" "$SA_CONFIG" 2>/dev/null || true)
XAHAU_URL=$(jq -r ".xrpl.rippledServer // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
XAHAU_NODE=$(sed -E 's#^[a-z]+://##; s#[/:].*##' <<< "$XAHAU_URL")
EVRPANEL_JSON=$(jq -c ".evrpanel // {}" "$MBXRPL_CONFIG" 2>/dev/null || echo "{}")
TLS_TYPE=$(jq -r ".proxy.tls_type // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
BLOCK_REP_PULL=$(jq -r '(.host.blockRepPull // false) | tostring | ascii_downcase' "$MBXRPL_CONFIG" 2>/dev/null || echo "false")
BLOCK_ALL_PULL=$(jq -r '(.host.blockAllPull // false) | tostring | ascii_downcase' "$MBXRPL_CONFIG" 2>/dev/null || echo "false")
REPUTATION_IMAGE=$(grep -o 'INSTANCE_IMAGE:"[^"]*"' /usr/bin/sashimono/reputationd/index.js 2>/dev/null | cut -d'"' -f2 || true)

DNS_RESOLVER=$(jq -r ".proxy.dns_resolver | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null || true)
if [[ -n "$DNS_RESOLVER" ]] && [[ ! "$DNS_RESOLVER" =~ ^[A-Za-z0-9.:-]+$ ]]; then
    echo "Ignoring invalid proxy.dns_resolver value '$DNS_RESOLVER', using the default."
    DNS_RESOLVER=""
fi
NAMESERVER_OVERRIDE=${DNS_RESOLVER:-8.8.8.8}

# Configured URLs (fallback only if pre-installed binaries in $script_dir are missing; ALL primary & fallback downloads are SHA-256 verified)
DOCKER_AUTH_URL="https://auth.docker.io/token?service=registry.docker.io&scope=repository:"
DOCKER_REGISTRY_URL="https://registry-1.docker.io/v2/"
CRANE_TAR_URL="https://evrpanel.net/go-containerregistry_Linux_x86_64.tar.gz"
CRANE_TAR_FALLBACK_URL="https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_x86_64.tar.gz"
CRANE_TAR_SHA256="0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0"
ACME_SH_URL="https://evrpanel.net/acme.sh"
ACME_SH_SHA256="9024570bec8766dba2d9994683d2c4e687ca8bd6e7ad90f39d11d49584e7c49f"
ACME_SH_FALLBACK_URL="https://raw.githubusercontent.com/acmesh-official/acme.sh/3.1.6/acme.sh"
ACME_SH_FALLBACK_SHA256="c7d68b021cfd6380ea83a82962abde5b484779fee0b97d38681dfa1396bbc8d7"
ACME_DNS_PLUGIN_URL="https://evrpanel.net/dns_evernode.sh"
ACME_DNS_PLUGIN_SHA256="f81be52e6bd23743bc1204801b1701a4c91412c73de6cebe540785ed244e9d3f"
ACME_DNS_PLUGIN_FALLBACK_URL="https://raw.githubusercontent.com/evrpanel/sashimono/pr442-best-of-both-v1/dependencies/dns_evernode.sh"
ACME_DNS_PLUGIN_FALLBACK_SHA256="f81be52e6bd23743bc1204801b1701a4c91412c73de6cebe540785ed244e9d3f"

# Check if user already exists and nftables is available.
[ "$(id -u "$user" 2>/dev/null || echo -1)" -ge 0 ] && echo "HAS_USER,INST_ERR" && exit 1
! command -v nft &>/dev/null && echo "NO_NFTABLES,INST_ERR" && exit 1

# ---------------------------------------------------------------------------
# Helper: cleanup_failed_install
# Shared teardown executed by both error_handler() and rollback() so partial
# users, firewall tables, cron/systemd files, and temp tarballs are cleaned up.
# ---------------------------------------------------------------------------
function cleanup_failed_install() {
    [[ -n "${img_pull_tmp:-}" ]] && rm -f "$img_pull_tmp" 2>/dev/null || true
    "$script_dir"/user-uninstall.sh "$user" "$peer_port" "$user_port" "$gp_tcp_port_start" "$gp_udp_port_start" && echo "Rolled back the installation." || echo "failed to rollback $user"
    [[ -n "${user_id:-}" ]] && nft delete table inet "docker_filter_${user_id}" 2>/dev/null || true
    rm -f "/etc/cron.d/sashi-$user" "/etc/systemd/system/sashi-setup-$user.service" "$cleanup_script" 2>/dev/null || true
    [[ -n "$user" ]] && rm -rf "$sashi_meta_dir" 2>/dev/null || true
}

# Catch errors
set -Eeu
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap EXIT
function error_handler() {
    local exit_code="$?"
    local line_number="$1"
    local command="$2"
    echo "Rolling back user installation (exit_code=$exit_code)."
    cleanup_failed_install
    local error_message="ERROR SETTING UP DOCKER while executing command \"$command\" at line number $line_number, CAUGHT_ERR"
    echo -e "\n$error_message\n" | jq -Rs . && exit 1
}

function rollback() {
    echo "Rolling back user installation. $1"
    cleanup_failed_install
    echo "$1,INST_ERR" && exit 1
}

# Waits until a service becomes ready up to 3 seconds.
function service_ready() {
    local svcstat=""
    for ((i = 0; i < 30; i++)); do
        sleep 0.1
        svcstat=$(sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user is-active "$1" 2>/dev/null || true)
        if [ "$svcstat" == "active" ]; then
            return 0 # Success
        fi
    done
    return 1 # Error
}

# Wait until daemon ready
function wait_for_dockerd() {
    local i=0
    while true; do
        DOCKER_HOST=$dockerd_socket "$docker_bin"/docker version >/dev/null 2>&1 && return 0 # Success
        i=$((i + 1))
        echo "Docker daemon isn't available. Retrying $i..."
        [[ $i -ge 10 ]] && return 1 # Error
        sleep 1
    done
}

function v1_cgroup_limited() {
    local cg_name="$user$cgroupsuffix"
    local cpu_quota_file="/sys/fs/cgroup/cpu/$cg_name/cpu.cfs_quota_us"
    local mem_limit_file="/sys/fs/cgroup/memory/$cg_name/memory.limit_in_bytes"
    [ -r "$cpu_quota_file" ] && [ -r "$mem_limit_file" ] || return 1

    local cur_quota cur_mem expected_mem_bytes
    cur_quota=$(cat "$cpu_quota_file" 2>/dev/null || true)
    cur_mem=$(cat "$mem_limit_file" 2>/dev/null || true)
    expected_mem_bytes=$((memory * 1024))

    [[ "$cur_quota" =~ ^[0-9]+$ ]] && [ "$cur_quota" -gt 0 ] || return 1
    [[ "$cur_mem" =~ ^[0-9]+$ ]] && [ "$cur_mem" -gt 0 ] && [ "$cur_mem" -le "$expected_mem_bytes" ] || return 1
    return 0
}

function dockerd_in_user_slice() {
    local pid
    pid=$(pgrep -u "$user" -x dockerd | head -1 || true)
    [ -z "$pid" ] && echo "Could not find the dockerd process of $user." && return 1
    local cgroups
    cgroups=$(cat "/proc/$pid/cgroup") || return 1

    local slice_path="/user.slice/user-$user_id.slice"
    local v1_cg_path="/$user$cgroupsuffix"

    local controller path
    for controller in cpu memory; do
        path=$(awk -F: -v c="$controller" '{ n = split($2, ctrls, ","); for (i = 1; i <= n; i++) if (ctrls[i] == c) { print $3; exit } }' <<<"$cgroups")
        [ -z "$path" ] && path=$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' <<<"$cgroups")
        if [[ "$path" == "$slice_path" || "$path" == "$slice_path/"* ]]; then
            continue
        fi
        if [[ "$IS_CGROUP_V2" == "false" && ( "$path" == "$v1_cg_path" || "$path" == "$v1_cg_path/"* ) ]]; then
            if v1_cgroup_limited; then
                continue
            fi
            echo "dockerd of $user is in cgroup v1 '$path', but $v1_cg_path does not have active CPU/memory limits."
            return 1
        fi
        echo "dockerd of $user is in the $controller cgroup '$path', which is outside $slice_path."
        return 1
    done
    return 0
}

# Stops installation because of an invalid setting before creating any user or host state.
function image_settings_error() {
    echo "Invalid image settings in '$docker_image'. $1"
    echo "INVALID_IMAGE_SETTINGS,INST_ERR" && exit 1
}

# Stops installation when a tenant --env key is malformed or attempts to override a host-reserved variable.
function env_setting_error() {
    echo "Invalid env setting in '$docker_image'. $1"
    echo "INVALID_ENV_SETTING,INST_ERR" && exit 1
}

# ---------------------------------------------------------------------------
# Helper: decode_tag_value RAW_VALUE
# Decodes Sashimono image-tag escape sequences used to pass special characters
# inside Docker image tags:
#   "..." -> "$"   ".." -> "-"   "___" -> "/"   "__" -> " "
# ---------------------------------------------------------------------------
function decode_tag_value() {
    printf '%s' "$1" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;'
}

# ---------------------------------------------------------------------------
# Helper: parse_port LABEL RAW_VALUE TARGET_VAR
# Validates a decimal TCP/UDP port in [1, 65535] and stores it into TARGET_VAR.
# ---------------------------------------------------------------------------
function parse_port() {
    local label="$1"
    local raw_val="$2"
    local target_var="$3"
    if [[ "$raw_val" =~ $PORT_REGEX ]] && ((10#$raw_val >= 1 && 10#$raw_val <= 65535)); then
        printf -v "$target_var" '%d' "$((10#$raw_val))"
    else
        echo "Ignoring invalid $label port: $raw_val"
    fi
}

# ---------------------------------------------------------------------------
# Helper: is_reserved_env_key KEY
# Returns 0 if KEY is a host-managed environment variable written by Sashimono
# into env.vars (tenants must never be allowed to spoof or override these).
# ---------------------------------------------------------------------------
RESERVED_ENV_KEYS=(
    "IMAGE_DIGEST" "HOST_DOMAIN_ADDRESS" "XAHAU_NODE" "CUSTOM_DOMAIN_ADDRESS"
    "INSTANCE_PUBKEY" "RAM_QUOTA" "RAM_QUOTA_BYTES" "DISK_QUOTA" "DISK_QUOTA_BYTES"
    "DISK_USED" "DISK_USED_BYTES" "DISK_FREE" "DISK_FREE_BYTES"
    "EXTERNAL_PEER_PORT" "INTERNAL_PEER_PORT" "EXTERNAL_USER_PORT" "INTERNAL_USER_PORT"
    "EXTERNAL_GPTCP1_PORT" "INTERNAL_GPTCP1_PORT" "EXTERNAL_GPUDP1_PORT" "INTERNAL_GPUDP1_PORT"
    "EXTERNAL_GPTCP2_PORT" "INTERNAL_GPTCP2_PORT" "EXTERNAL_GPUDP2_PORT" "INTERNAL_GPUDP2_PORT"
    "PROXY_BLOCK_EXPLOITS" "INTERNAL_SECURITY_LEVEL" "INTERNAL_SWARMUNLOCK_API"
)
function is_reserved_env_key() {
    local candidate="$1"
    local reserved
    for reserved in "${RESERVED_ENV_KEYS[@]}"; do
        [[ "$candidate" == "$reserved" ]] && return 0
    done
    return 1
}

# ---------------------------------------------------------------------------
# Helper: is_public_routable_ip IP
# Pure-bash check returning 0 only if IP (canonical IPv4 or IPv6 from getent)
# is strictly globally routable unicast (rejects RFC1918, loopback, link-local,
# cloud metadata, CGNAT, multicast, reserved, ULA, and IPv4-mapped ::ffff:).
# ---------------------------------------------------------------------------
function is_public_routable_ip() {
    local ip="${1,,}"
    ip="${ip%%%*}"

    if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local a=$((10#${BASH_REMATCH[1]}))
        local b=$((10#${BASH_REMATCH[2]}))
        local c=$((10#${BASH_REMATCH[3]}))
        local d=$((10#${BASH_REMATCH[4]}))
        (( a > 255 || b > 255 || c > 255 || d > 255 )) && return 1
        if (( a == 0 || a == 10 || a == 127 || a >= 224 || \
              (a == 100 && b >= 64 && b <= 127) || \
              (a == 169 && b == 254) || \
              (a == 172 && b >= 16 && b <= 31) || \
              (a == 192 && b == 168) || \
              (a == 192 && b == 0 && (c == 0 || c == 2)) || \
              (a == 198 && (b == 18 || b == 19)) || \
              (a == 198 && b == 51 && c == 100) || \
              (a == 203 && b == 0 && c == 113) )); then
            return 1
        fi
        return 0
    fi

    # IPv6: allow-list IANA Global Unicast (2000::/3), excluding doc/benchmark ranges.
    # Automatically rejects ::, ::1, ::ffff:*, fc00::/7, fe80::/10, ff00::/8, 64:ff9b::.
    if [[ "$ip" =~ ^[23][0-9a-f]{3}:[0-9a-f:]+$ ]]; then
        [[ "$ip" == 2001:db8:* || "$ip" == 2001:0db8:* || "$ip" == 2001:2:* || "$ip" == 2001:0002:* || "$ip" == 2001:10:* || "$ip" == 2001:0010:* ]] && return 1
        return 0
    fi

    return 1
}

# ---------------------------------------------------------------------------
# Helper: resolve_public_https_security_api URL
# Pure-bash SSRF guard for tenant-supplied --securityapi-- URLs:
#   - Requires https:// with a valid public FQDN (no IP literals, credentials,
#     non-443 ports, localhost, or private/local TLDs).
#   - Resolves DNS once via getent ahosts and rejects if ANY returned IP is
#     non-global.
#   - Prints "<host> <curl_resolve_ip>" so curl pins the validated IP via
#     --resolve (eliminating DNS rebinding).
# ---------------------------------------------------------------------------
function resolve_public_https_security_api() {
    local url="$1"
    [[ -z "$url" ]] && return 1
    [[ "$url" =~ [[:space:][:cntrl:]] ]] && return 1
    [[ "$url" == https://* ]] || return 1

    local rest="${url#https://}"
    local authority="${rest%%[/?#]*}"
    [[ -z "$authority" ]] && return 1

    local host="${authority,,}"
    host="${host%:443}"
    host="${host%.}"
    (( ${#host} > 253 )) && return 1

    local fqdn_re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
    [[ "$host" =~ $fqdn_re ]] || return 1
    if [[ "$host" == "localhost" || "$host" == *.localhost || "$host" == *.local || \
          "$host" == *.internal || "$host" == *.lan || "$host" == *.home.arpa || "$host" == *.arpa ]]; then
        return 1
    fi

    local -a resolved_ips=()
    local ip=""
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && resolved_ips+=("$ip")
    done < <(getent ahosts "$host" 2>/dev/null | awk '$2 == "STREAM" { print $1 }')

    (( ${#resolved_ips[@]} == 0 )) && return 1

    for ip in "${resolved_ips[@]}"; do
        is_public_routable_ip "$ip" || return 1
    done

    local chosen_ip="${resolved_ips[0]}"
    local curl_ip="$chosen_ip"
    [[ "$chosen_ip" == *:* ]] && curl_ip="[${chosen_ip}]"
    printf '%s %s\n' "$host" "$curl_ip"
}

# ---------------------------------------------------------------------------
# Helper: fetch_security_api_pubkey
# Fetches and caches the Swarm auto-unlock RSA public key (PEM) once per install.
# - Host default (custom_security_api == "false"): calls host-local default URL.
# - Tenant-supplied --securityapi--: strictly SSRF-validated & IP-pinned with
#   --proto =https, --max-redirs 0, and verified TLS certificates (no -k).
# ---------------------------------------------------------------------------
function fetch_security_api_pubkey() {
    if [[ "$security_api_checked" == "true" ]]; then
        [[ "$security_api_ok" == "true" ]]
        return $?
    fi

    security_api_checked="true"
    security_api_ok="false"
    cached_security_api_pubkey=""

    if [[ -z "$internal_security_api" ]]; then
        return 1
    fi

    local raw_resp=""
    if [[ "$custom_security_api" == "true" ]]; then
        local resolved_pair="" pinned_host="" pinned_ip=""
        if ! resolved_pair=$(resolve_public_https_security_api "$internal_security_api" 2>/dev/null); then
            echo "SECURITY: rejecting unsafe or non-public --securityapi-- URL: $internal_security_api" >&2
            internal_security_api=""
            return 1
        fi
        read -r pinned_host pinned_ip <<<"$resolved_pair"
        raw_resp=$(curl --proto =https --max-redirs 0 --resolve "${pinned_host}:443:${pinned_ip}" -f -s -m 10 "$internal_security_api" 2>/dev/null || true)
    else
        # Host-controlled local default (http://127.0.0.1:3000/api-swarmunlock)
        raw_resp=$(curl --max-redirs 0 -f -s -m 10 "$internal_security_api" 2>/dev/null || true)
    fi

    local extracted_key=""
    if [[ -n "$raw_resp" ]]; then
        extracted_key=$(printf '%s' "$raw_resp" | jq -r '.' 2>/dev/null || true)
    fi
    if [[ -n "$extracted_key" ]] && printf '%s\n' "$extracted_key" | openssl pkey -pubin -noout >/dev/null 2>&1; then
        cached_security_api_pubkey="$extracted_key"
        security_api_ok="true"
        return 0
    fi
    return 1
}

function check_local_host_api() {
    local raw_resp="" extracted_key=""
    raw_resp=$(curl --max-redirs 0 -f -s -m 10 "http://127.0.0.1:3000/api-swarmunlock" 2>/dev/null || true)
    if [[ -n "$raw_resp" ]]; then
        extracted_key=$(printf '%s' "$raw_resp" | jq -r '.' 2>/dev/null || true)
    fi
    [[ -n "$extracted_key" ]] && printf '%s\n' "$extracted_key" | openssl pkey -pubin -noout >/dev/null 2>&1
}

# Check if image is within host's blocklist (before creating user).
mapfile -t IMAGE_BLOCK_LIST < <(jq -r '.host.imageBlockList // [] | .[] | select(length > 0)' "$MBXRPL_CONFIG" 2>/dev/null || true)
for pattern in ${IMAGE_BLOCK_LIST[@]+"${IMAGE_BLOCK_LIST[@]}"}; do
    [[ -z "$pattern" ]] && continue
    if [[ "$docker_image" == "$pattern"* ]]; then
        echo "Image is blocklisted: $pattern"
        echo "IMAGE_IS_BLOCKLISTED,INST_ERR" && exit 1
    fi
done

# Parse image reference & custom "--" settings cleanly BEFORE user creation.
# Supports arbitrarily long settings (>128 chars) on both tagged ("repo:v1--...") and tagless ("repo--...") images,
# matching strip_image_settings() in hp_manager.cpp while only enforcing Docker's 128-char limit on the actual tag.
docker_pull_image="$docker_image"
docker_image_version="latest"
settings_part=""
last_component="${docker_image##*/}"
if [[ "$last_component" == *:* ]]; then
    raw_tag="${docker_image##*:}"
    repo_base="${docker_image%:*}"
    if [[ "$raw_tag" == *--* ]]; then
        docker_image_version="${raw_tag%%--*}"
        docker_image_version="${docker_image_version:-latest}"
        settings_part="${raw_tag#*--}"
    else
        docker_image_version="$raw_tag"
    fi
    docker_pull_image="${repo_base}:${docker_image_version}"
else
    if [[ "$last_component" == *--* ]]; then
        clean_name="${last_component%%--*}"
        settings_part="${last_component#*--}"
        if [[ "$docker_image" == */* ]]; then
            docker_pull_image="${docker_image%/*}/${clean_name}:latest"
        else
            docker_pull_image="${clean_name}:latest"
        fi
    else
        docker_pull_image="${docker_image}:latest"
    fi
fi

OCI_IMAGE_REGEX='^[a-zA-Z0-9][a-zA-Z0-9._/:@-]{0,255}$'
TAG_REGEX='^[A-Za-z0-9_.-]{1,128}$'
if [[ ! "$docker_image_version" =~ $TAG_REGEX ]]; then
    image_settings_error "Docker tag '$docker_image_version' must match $TAG_REGEX."
fi
if [[ ! "$docker_pull_image" =~ $OCI_IMAGE_REGEX || "$docker_pull_image" == *..* || "$docker_pull_image" == -* ]]; then
    image_settings_error "Invalid Docker image reference: '$docker_pull_image'."
fi
# Preserve the clean stripped upstream image before any rootless /dev/console repo.local rewrite.
source_docker_image="$docker_pull_image"

image_array=()
if [[ -n "$settings_part" ]]; then
    readarray -t image_array <<<"${settings_part//--/$'\n'}"
fi
echo "Parsed image settings: pull_image=$docker_pull_image, tag=$docker_image_version, settings_tokens=${#image_array[@]}"

swarm_disabled="false"
custom_docker_domain=""
custom_docker_subdomain=""
custom_docker_domain_ssl="true"
custom_docker_domain_scheme="https"
custom_docker_domain_dns="dns"
internal_peer_port="$peer_port"
internal_user_port="$user_port"
internal_gptcp1_port="$gp_tcp_port_start"
internal_gpudp1_port="$gp_udp_port_start"
internal_gptcp2_port=$((gp_tcp_port_start + 1))
internal_gpudp2_port=$((gp_udp_port_start + 1))
internal_run_contract=""
internal_env_count=0
internal_dev_count=0
internal_dev_values=()
internal_sec_count=4
internal_sec_values=("user" "pass" "url" "key")
internal_vol_count=0
internal_vol_values=()
internal_readonly="false"
internal_block_exploits="1"
internal_security="low"
explicit_security="false"
internal_security_api="http://127.0.0.1:3000/api-swarmunlock"
custom_security_api="false"
security_api_checked="false"
security_api_ok="false"
cached_security_api_pubkey=""
PORT_REGEX='^[0-9]{1,5}$'
DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$'
SUBDOMAIN_REGEX='^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'
ENV_KEY_REGEX='^[A-Za-z_][A-Za-z0-9_]*$'
SEC_NAME_REGEX='^[a-zA-Z0-9._-]{1,64}$'
VOL_PATH_REGEX='^[a-zA-Z0-9._/-]{1,64}$'

# Parse key/value setting pairs from image_array (see docs/image-tag-settings.md)
for ((i = 0; i < ${#image_array[@]}; i += 2)); do
    image_array_name="${image_array[i]}"
    [[ $((i + 1)) -lt ${#image_array[@]} ]] && image_array_value="${image_array[i + 1]}" || image_array_value=""
    echo "found additional setting, name: \"$image_array_name\"    value: \"$image_array_value\""
    [[ -z "$image_array_name" ]] && continue

    if [[ "$image_array_name" == "domain" ]]; then
        if [[ "$image_array_value" =~ $DOMAIN_REGEX ]]; then
            custom_docker_domain="$image_array_value"
        else
            echo "Ignoring invalid custom domain: $image_array_value"
        fi
    elif [[ "$image_array_name" == "subdomain" ]]; then
        if [[ "$image_array_value" =~ $SUBDOMAIN_REGEX ]]; then
            custom_docker_subdomain="$image_array_value"
        else
            echo "Ignoring invalid custom subdomain: $image_array_value"
        fi
    elif [[ "$image_array_name" == "ssl" ]]; then
        [[ "$image_array_value" == "false" ]] && custom_docker_domain_ssl="false"
    elif [[ "$image_array_name" == "proxyssl" ]]; then
        [[ "$image_array_value" == "false" ]] && custom_docker_domain_scheme="http"
    elif [[ "$image_array_name" == "dns" ]]; then
        custom_docker_domain_dns="$image_array_value"
    elif [[ "$image_array_name" == "peer" ]]; then
        parse_port "peer" "$image_array_value" internal_peer_port
    elif [[ "$image_array_name" == "user" ]]; then
        parse_port "user" "$image_array_value" internal_user_port
    elif [[ "$image_array_name" == "gptcp1" ]]; then
        parse_port "gptcp1" "$image_array_value" internal_gptcp1_port
    elif [[ "$image_array_name" == "gpudp1" ]]; then
        parse_port "gpudp1" "$image_array_value" internal_gpudp1_port
    elif [[ "$image_array_name" == "gptcp2" ]]; then
        parse_port "gptcp2" "$image_array_value" internal_gptcp2_port
    elif [[ "$image_array_name" == "gpudp2" ]]; then
        parse_port "gpudp2" "$image_array_value" internal_gpudp2_port
    elif [[ "$image_array_name" == "contract" ]]; then
        if [[ "$image_array_value" == "true" ]]; then
            internal_run_contract="run /contract"
            echo "found contract command, enabling \"run /contract\""
        else
            internal_run_contract=$(decode_tag_value "${image_array_value#*-}")
            echo "found contract command, setting run command as ${internal_run_contract}"
        fi
    elif [[ "$image_array_name" == "swarm" ]]; then
        if [[ "$image_array_value" == "false" ]]; then
            swarm_disabled="true"
            echo "found swarm setting, disabling docker swarm mode."
        fi
    elif [[ "$image_array_name" == "readonly" ]]; then
        if [[ "$image_array_value" == "true" ]]; then
            internal_readonly="true"
            echo "found read only setting, setting docker image to read only"
        fi
    elif [[ "$image_array_name" == "crowdsec" ]]; then
        if [[ "$image_array_value" == "false" ]]; then
            internal_block_exploits="0"
            echo "found block_exploits setting, switching off proxy host block-exploits(mod-security)"
        fi
    elif [[ "$image_array_name" == "seclevel" || "$image_array_name" == "security" ]]; then
        explicit_security="true"
        if [[ "$image_array_value" =~ ^(none|low|mid|high)$ ]]; then
            internal_security="$image_array_value"
        else
            internal_security="mid"
        fi
    elif [[ "$image_array_name" == "sec" && "$image_array_value" =~ ^(none|low|mid|high)$ ]]; then
        # Legacy compatibility: --sec--none|low|mid|high sets security level (use --seclevel--... going forward).
        echo "Note: --sec--$image_array_value is deprecated for security level; please use --seclevel--$image_array_value."
        explicit_security="true"
        internal_security="$image_array_value"
    elif [[ "$image_array_name" == "securityapi" ]]; then
        processed_api_value=$(decode_tag_value "${image_array_value#*-}")
        if [[ -n "$processed_api_value" ]]; then
            if [[ "$processed_api_value" != *"://"* ]]; then
                processed_api_value="https://$processed_api_value"
            fi
            internal_security_api="$processed_api_value"
            custom_security_api="true"
            security_api_checked="false"
            security_api_ok="false"
            cached_security_api_pubkey=""
            if [[ "$explicit_security" != "true" ]]; then
                internal_security="mid"
                explicit_security="true"
            fi
        fi
    elif [[ "$image_array_name" == "extend" || "$image_array_name" == "access" ]]; then
        # Handled by mb-xrpl (lease extension authorization) and evrPanel API (wallet access).
        echo "Recorded ${image_array_name} policy entry: ${image_array_value}"
    elif [[ "$image_array_name" =~ ^env[0-9]*$ ]]; then
        raw_env_key="${image_array_value%%-*}"
        if [[ ! "$raw_env_key" =~ $ENV_KEY_REGEX ]]; then
            env_setting_error "Invalid environment variable name: '$raw_env_key'."
        fi
        if is_reserved_env_key "$raw_env_key"; then
            env_setting_error "Environment variable '$raw_env_key' is reserved by the host and cannot be overridden."
        fi
        if [[ "$image_array_value" == *-* ]]; then
            raw_env_val="${image_array_value#*-}"
        else
            raw_env_val=""
        fi
        internal_env_count=$((internal_env_count + 1))
        env_key_name_set="internal_env${internal_env_count}_key"
        printf -v "$env_key_name_set" '%s' "$raw_env_key"
        env_value_name_set="internal_env${internal_env_count}_value"
        processed_env_value=$(decode_tag_value "$raw_env_val")
        printf -v "$env_value_name_set" '%s' "$processed_env_value"
        echo "found environment entry, number $internal_env_count, key>${!env_key_name_set}"
    elif [[ "$image_array_name" =~ ^dev[0-9]*$ ]]; then
        internal_dev_count=$((internal_dev_count + 1))
        processed_dev_value=$(decode_tag_value "$image_array_value")
        internal_dev_values+=("$processed_dev_value")
        echo "found device entry, number $internal_dev_count, value>${processed_dev_value}"
    elif [[ "$image_array_name" =~ ^sec[0-9]*$ ]]; then
        processed_sec_value=$(decode_tag_value "$image_array_value")
        if [[ "$processed_sec_value" =~ $SEC_NAME_REGEX ]]; then
            internal_sec_count=$((internal_sec_count + 1))
            internal_sec_values+=("$processed_sec_value")
            echo "found secret entry, number $internal_sec_count, value>${processed_sec_value}"
        else
            echo "Ignoring invalid secret name: $processed_sec_value"
        fi
    elif [[ "$image_array_name" =~ ^vol[0-9]*$ ]]; then
        processed_vol_value=$(decode_tag_value "$image_array_value")
        if [[ "$processed_vol_value" =~ $VOL_PATH_REGEX && "$processed_vol_value" != *..* && "$processed_vol_value" != /* ]]; then
            internal_vol_count=$((internal_vol_count + 1))
            internal_vol_values+=("$processed_vol_value")
            echo "found volume entry, number $internal_vol_count, value>${processed_vol_value}"
        else
            echo "Ignoring invalid volume target: $processed_vol_value"
        fi
    fi
done

# Validate no duplicate internal container ports (peer is published for both TCP & UDP).
duplicate_port=$(printf '%s\n' "$internal_peer_port" "$internal_user_port" "$internal_gptcp1_port" "$internal_gptcp2_port" | sort | uniq -d | head -1)
[[ -z "$duplicate_port" ]] || image_settings_error "Container TCP port $duplicate_port is duplicated."
duplicate_port=$(printf '%s\n' "$internal_peer_port" "$internal_gpudp1_port" "$internal_gpudp2_port" | sort | uniq -d | head -1)
[[ -z "$duplicate_port" ]] || image_settings_error "Container UDP port $duplicate_port is duplicated."

is_reputation_image="false"
if [[ -n "$REPUTATION_IMAGE" ]]; then
    _rep_norm="${REPUTATION_IMAGE,,}"
    [[ "${_rep_norm##*/}" != *:* ]] && _rep_norm="${_rep_norm}:latest"
    _new_norm="${docker_pull_image,,}"
    [[ "${_new_norm##*/}" != *:* ]] && _new_norm="${_new_norm}:latest"
    [[ "$_new_norm" == "$_rep_norm" ]] && is_reputation_image="true"
fi
if [[ "$is_reputation_image" == "true" || "$swarm_disabled" == "true" ]]; then
    custom_docker_settings="false"
    echo "Docker swarm mode disabled (reputation=$is_reputation_image, swarm_disabled=$swarm_disabled)."
else
    custom_docker_settings="true"
fi

# Guard explicit --seclevel--mid / --seclevel--high (and legacy --sec--mid/high) against stock hosts with no working unlock API.
if [[ "$explicit_security" == "true" && "$custom_docker_settings" == "true" ]]; then
    if [[ "$internal_security" == "mid" ]]; then
        if ! fetch_security_api_pubkey; then
            echo "❌ [ERROR] --seclevel--mid requires a working unlock API at ${internal_security_api:-none}." >&2
            echo "NO_SECURITY_API,INST_ERR" && exit 1
        fi
    elif [[ "$internal_security" == "high" ]]; then
        if ! check_local_host_api; then
            echo "❌ [ERROR] --seclevel--high requires an active host API at http://127.0.0.1:3000/api-swarmunlock for tenant manual unlock." >&2
            echo "NO_SECURITY_API,INST_ERR" && exit 1
        fi
    fi
fi

# Determine run_contract boolean for container.cfg (read by hp_manager.cpp).
# Defaults to true even when other -- switches are present; pass --contract--false
# (or a custom --contract--<cmd>) to disable default HotPocket "run /contract".
run_contract_bool="true"
if [[ "$internal_run_contract" == "run /contract" ]]; then
    run_contract_bool="true"
elif [[ -n "$internal_run_contract" ]]; then
    run_contract_bool="false"
fi

nofile_soft_limit=$(ulimit -n -S)
if [ "$nofile_soft_limit" -lt 250000 ]; then
    ulimit -n 250000
    nofile_soft_limit=250000
fi
max_instance_count=$(jq -r ".system.max_instance_count | select( . != null )" "$SA_CONFIG" 2>/dev/null || true)
if [ -n "$max_instance_count" ] && [ "$max_instance_count" -gt 0 ]; then
    nofile_soft_limit=$((nofile_soft_limit / (max_instance_count + 1)))
    echo "setting ulimit -n to $nofile_soft_limit"
else
    echo "Error: max_instance_count is not valid or not found in $SA_CONFIG, defaulting ulimit to 55000"
    nofile_soft_limit=55000
fi

# If evrpanel.reserveEmptyRepSlot is enabled, ensure at least 1 slot remains free for $REPUTATION_IMAGE
RESERVE_EMPTY_REP_SLOT=$(jq -r '(.evrpanel.reserveEmptyRepSlot // false) | tostring | ascii_downcase' "$MBXRPL_CONFIG" 2>/dev/null || echo "false")
if [[ "$RESERVE_EMPTY_REP_SLOT" == "true" ]]; then
    if [[ -n "$REPUTATION_IMAGE" ]] && [[ -n "${max_instance_count:-}" ]] && [[ "$max_instance_count" =~ ^[0-9]+$ ]] && [ "$max_instance_count" -gt 0 ]; then
        if [[ "$is_reputation_image" == "true" ]]; then
            echo "reserveEmptyRepSlot check: decision=ALLOW reason=incoming_is_reputation active=0 max=$max_instance_count rep_image=$REPUTATION_IMAGE"
        elif (( max_instance_count <= 1 )); then
            # Single-slot hosts cannot reserve a slot without blocking all normal tenant leases.
            echo "reserveEmptyRepSlot check: decision=ALLOW reason=single_slot_host active=0 max=$max_instance_count rep_image=$REPUTATION_IMAGE"
        else
            SA_DB_PATH="$(dirname "$SA_CONFIG")/sa.sqlite"
            rep_active=0
            rep_running="false"
            if [[ -f "$SA_DB_PATH" ]]; then
                # sqlite3 CLI is not installed by prereq.sh; python3 stdlib sqlite3 reads WAL/ro safely.
                IFS='|' read -r rep_active rep_running <<< "$(python3 - "$SA_DB_PATH" "$_rep_norm" <<'PYEOF'
import sqlite3, sys
db_path, rep_norm = sys.argv[1], sys.argv[2]
active, running = 0, False
conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=3.0)
try:
    if conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='instances'").fetchone():
        for (img,) in conn.execute("SELECT image_name FROM instances WHERE LOWER(COALESCE(status, '')) != 'destroyed'"):
            active += 1
            s = (img or '').strip().split('--', 1)[0].strip().lower()
            if s and ':' not in s.rsplit('/', 1)[-1]:
                s += ':latest'
            if s == rep_norm:
                running = True
finally:
    conn.close()
print(f"{active}|{'true' if running else 'false'}")
PYEOF
                )"
            fi
            if [[ "$rep_running" == "true" ]]; then
                rep_decision="ALLOW"; rep_reason="reputation_already_running"
            elif (( rep_active + 1 < max_instance_count )); then
                rep_decision="ALLOW"; rep_reason="slot_available_after_deploy"
            else
                rep_decision="REJECT"; rep_reason="reserved_for_reputation"
            fi
            echo "reserveEmptyRepSlot check: decision=$rep_decision reason=$rep_reason active=$rep_active max=$max_instance_count rep_image=$REPUTATION_IMAGE"
            if [[ "$rep_decision" == "REJECT" ]]; then
                echo "Rejecting instance creation: last remaining slot ($rep_active/$max_instance_count active) is reserved for reputation image ($REPUTATION_IMAGE)."
                echo "REP_SLOT_RESERVED,INST_ERR" && exit 1
            fi
        fi
    else
        echo "Warning: reserveEmptyRepSlot is enabled, but REPUTATION_IMAGE ('$REPUTATION_IMAGE') or max_instance_count ('${max_instance_count:-}') could not be determined; skipping check."
    fi
fi

nproc_soft_limit=$(ulimit -u -S)

# Adding process and file descriptor limitations for the user before user creation
echo "$user hard nofile $nofile_soft_limit" | tee -a /etc/security/limits.conf
echo "$user soft nofile $nofile_soft_limit" | tee -a /etc/security/limits.conf
echo "$user hard nproc $nproc_soft_limit" | tee -a /etc/security/limits.conf

# Setup user and root-owned per-instance metadata directory
useradd --shell /usr/sbin/nologin -m "$user"
usermod --lock "$user"
usermod -a -G "$group" "$user"
user_id=$(id -u "$user")
user_runtime_dir="/run/user/$user_id"
dockerd_socket="unix://$user_runtime_dir/docker.sock"
mkdir -p "$sashi_meta_dir/docker" "$cleanup_dir"
chmod 0755 /etc/sashimono/users "$sashi_meta_dir"
chmod 0700 "$sashi_meta_dir/docker" "$cleanup_dir"

# Record owner_pubkey passed directly from sagent (no fragile hp.cfg scraping needed)
if [[ -n "$owner_pubkey" && "$owner_pubkey" != "-" ]]; then
    printf '%s\n' "$owner_pubkey" > "$sashi_meta_dir/instance_publickey"
    chmod 0644 "$sashi_meta_dir/instance_publickey"
fi

# NOTE: user-uninstall.sh cleans up npm_resources BEFORE running cleanup_script and removes sashi_meta_dir AFTER.
cat > "$cleanup_script" <<EOF_CLEAN_HDR
#!/bin/bash
EOF_CLEAN_HDR
chmod 0700 "$cleanup_script"

# Resource limiting for the unprivileged user, supporting both cgroup v1 and cgroup v2.
echo "Setting up user slice resources."
cores=$(grep -c ^processor /proc/cpuinfo)
cpu_period=1000000
cpu_quota=$((cores * cpu * 100 / cpu_period))
[ "$cpu_quota" -lt 1 ] && cpu_quota=1

swap_only_mem=$((swapmem - memory))
[ "$swap_only_mem" -lt 0 ] && swap_only_mem=0

mkdir -p "/etc/systemd/system/user-$user_id.slice.d"
cat > "/etc/systemd/system/user-$user_id.slice.d/override.conf" <<EOF_SLICE
[Slice]
MemoryAccounting=true
CPUAccounting=true
MemoryMax=${memory}K
CPUQuota=${cpu_quota}%
MemorySwapMax=${swap_only_mem}K
EOF_SLICE
systemctl daemon-reload || rollback "SLICE_ERR"

# cgroup v1 legacy/hybrid per-user hierarchy (skipped on cgroup v2 unified hierarchy)
if [[ "$IS_CGROUP_V2" == "false" ]]; then
    v1_cpu_quota=$((cores * cpu / 10))
    [ "$v1_cpu_quota" -lt 1000 ] && v1_cpu_quota=1000
    v1_memsw=$swapmem
    [ "$v1_memsw" -lt "$memory" ] && v1_memsw=$memory
    if [ -d /sys/fs/cgroup/cpu ] && [ -d /sys/fs/cgroup/memory ]; then
        if command -v cgcreate &>/dev/null; then
            cgcreate -g "cpu:$user$cgroupsuffix" || rollback "CGROUP_CPU_CREAT"
            cgcreate -g "memory:$user$cgroupsuffix" || rollback "CGROUP_MEM_CREAT"
        else
            mkdir -p "/sys/fs/cgroup/cpu/$user$cgroupsuffix" || rollback "CGROUP_CPU_CREAT"
            mkdir -p "/sys/fs/cgroup/memory/$user$cgroupsuffix" || rollback "CGROUP_MEM_CREAT"
        fi
        echo "100000" >"/sys/fs/cgroup/cpu/$user$cgroupsuffix/cpu.cfs_period_us" &&
            echo "$v1_cpu_quota" >"/sys/fs/cgroup/cpu/$user$cgroupsuffix/cpu.cfs_quota_us" || rollback "CGROUP_CPU_CREAT"
        echo "${memory}K" >"/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.limit_in_bytes" || rollback "CGROUP_MEM_CREAT"
        if [ -f "/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.memsw.limit_in_bytes" ]; then
            echo "${v1_memsw}K" >"/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.memsw.limit_in_bytes" || rollback "CGROUP_MEM_CREAT"
        fi
    fi
fi

loginctl enable-linger "$user" # Enable lingering to support rootless dockerd service installation.
chmod o-rwx "$user_dir"
echo "Created '$user' user."

# Creating a secondary user for the contract.
uoffset=$(grep "^$user:[0-9]\+:[0-9]\+$" /etc/subuid | cut -d: -f2)
[ -z "$uoffset" ] && rollback "SUBUID_ERR"
contract_host_uid=$((uoffset + contract_uid - 1))

if [ ! "$contract_gid" -eq 0 ]; then
    goffset=$(grep "^$user:[0-9]\+:[0-9]\+$" /etc/subgid | cut -d: -f2)
    [ -z "$goffset" ] && rollback "SUBGID_ERR"
    contract_host_gid=$((goffset + contract_gid - 1))
    groupadd -g "$contract_host_gid" "$contract_user"
    useradd --shell /usr/sbin/nologin -M -g "$contract_host_gid" -G "$user" -u "$contract_host_uid" "$contract_user"
else
    contract_host_gid=$(id -g "$user")
    useradd --shell /usr/sbin/nologin -M -g "$contract_host_gid" -u "$contract_host_uid" "$contract_user"
fi

usermod --lock "$contract_user"
echo "Created '$contract_user' contract user."

# Configure disk quota safely (supports both upstream grpquota and legacy usrquota without mutating /etc/fstab).
echo "Configuring disk quota of $disk KB for $user."
if quotaon -pg / 2>/dev/null | grep -q "is on"; then
    setquota -g -F vfsv0 "$user" "$disk" "$disk" 0 0 / && echo "Configured group disk quota of $disk for $user" || echo "Warning: Configuring group disk quota failed"
elif quotaon -pu / 2>/dev/null | grep -q "is on"; then
    setquota -u "$user" "$disk" "$disk" 0 0 / && echo "Configured user disk quota of $disk for $user" || echo "Warning: Configuring user disk quota failed"
else
    echo "Warning: Disk quota is not enabled on /; skipping setquota."
fi

# Configure root-owned Docker AuthZ plugin ($script_dir/authz.py) for this instance.
[[ -x "$script_dir/authz.py" ]] || rollback "NO_AUTHZ_PLUGIN"
sudo -u "$user" mkdir -p "$user_dir/.local/lib/docker/plugins/authz"
echo "unix://$user_dir/.local/lib/docker/plugins/authz.sock" | sudo -u "$user" tee "$user_dir/.local/lib/docker/plugins/authz.spec" >/dev/null
sudo -u "$user" touch "$user_dir/.local/lib/docker/plugins/authz/authz.log"

if [[ "$internal_security" = "low" ]]; then
    if [[ "$explicit_security" == "true" ]]; then
        echo "✅ [INFO] explicit security level setting is on low (--autolock disabled)." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
    elif fetch_security_api_pubkey; then
        internal_security="mid"
        echo "✅ [INFO] auto security level setting is on $internal_security as default API endpoint test passed, endpoint $internal_security_api" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
    else
        echo "✅ [INFO] auto security level setting is on $internal_security, due to no working API at ${internal_security_api:-none}" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
    fi
fi

# Setup env variables for the user.
echo "
export XDG_RUNTIME_DIR=$user_runtime_dir
export PATH=$docker_bin:\$PATH
export DOCKER_HOST=$dockerd_socket
[ -f \"/contract/env.vars\" ] && source /contract/env.vars
[ -f \"$user_dir/$contract_dir/env.vars\" ] && source $user_dir/$contract_dir/env.vars" >>"$user_dir"/.bashrc
cat > "$sashi_meta_dir/docker.env" <<EOF
export XDG_RUNTIME_DIR=$user_runtime_dir
export PATH=$docker_bin:\$PATH
export DOCKER_HOST=$dockerd_socket
EOF
chmod 0644 "$sashi_meta_dir/docker.env"
echo "Updated user .bashrc and saved $sashi_meta_dir/docker.env."

# Wait until user systemd is functioning.
user_systemd=""
for ((i = 0; i < 30; i++)); do
    sleep 0.1
    user_systemd=$(sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user is-system-running 2>/dev/null) || true
    [ "$user_systemd" == "running" ] && break
done
[ "$user_systemd" != "running" ] && rollback "NO_SYSTEMD"

# Allow user, peer, and general-purpose ports in UFW firewall.
echo "Allowing user and peer ports in ufw firewall"
rule_list=$(sudo ufw status 2>/dev/null || true)
comment=$prefix-$contract_dir

sudo ufw allow "${user_port}" comment "${comment}-user" || echo "WARNING: failed to add firewall rule for port ${user_port}"
sudo ufw allow "${peer_port}" comment "${comment}-peer" || echo "WARNING: failed to add firewall rule for port ${peer_port}"

for ((i = 0; i < gp_udp_port_count; i++)); do
    gp_udp_port=$((gp_udp_port_start + i))
    if grep -qE "^${gp_udp_port}/udp[[:space:]]+ALLOW" <<< "$rule_list"; then
        echo "General purpose UDP port ${gp_udp_port} rule already exists. Skipping."
    else
        gp_udp_port_comment="${comment}-gp-udp-${i}"
        echo "Adding new rule to allow general purpose UDP port ${gp_udp_port} from firewall."
        sudo ufw allow "${gp_udp_port}/udp" comment "${gp_udp_port_comment}" || echo "WARNING: failed to add firewall rule for port ${gp_udp_port}"
    fi
done

for ((i = 0; i < gp_tcp_port_count; i++)); do
    gp_tcp_port=$((gp_tcp_port_start + i))
    if grep -qE "^${gp_tcp_port}/tcp[[:space:]]+ALLOW" <<< "$rule_list"; then
        echo "General purpose TCP port ${gp_tcp_port} rule already exists. Skipping."
    else
        gp_tcp_port_comment="${comment}-gp-tcp-${i}"
        echo "Adding new rule to allow general purpose TCP port ${gp_tcp_port} from firewall."
        sudo ufw allow "${gp_tcp_port}/tcp" comment "${gp_tcp_port_comment}" || echo "WARNING: failed to add firewall rule for port ${gp_tcp_port}"
    fi
done

# Ensure root-owned AppArmor profile allows unprivileged userns for Sashimono's rootlesskit on Ubuntu 24.04.
if [ "$osversion" == "24.04" ]; then
    rk_profile="/etc/apparmor.d/usr.bin.sashimono.dockerbin.rootlesskit"
    if [ ! -f "$rk_profile" ]; then
        cat <<EOF_AA > "$rk_profile"
abi <abi/4.0>,
include <tunables/global>

"${docker_bin}/rootlesskit" flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.sashimono.dockerbin.rootlesskit>
}
EOF_AA
        chmod 0644 "$rk_profile"
        apparmor_parser -r "$rk_profile" 2>/dev/null || systemctl reload apparmor.service 2>/dev/null || true
    fi
fi

# Install rootless docker
echo "Installing rootless dockerd for user."
sudo -H -u "$user" PATH="$docker_bin":"$PATH" XDG_RUNTIME_DIR="$user_runtime_dir" "$docker_bin"/dockerd-rootless-setuptool.sh install

# Add environment variables as an override to docker service unit file.
echo "Applying $docker_service env overrides."
docker_service_override_conf="$user_dir/.config/systemd/user/$docker_service.d/override.conf"
sudo -H -u "$user" mkdir -p "$user_dir/.config/systemd/user/$docker_service.d"
sudo -H -u "$user" touch "$docker_service_override_conf"
echo "[Service]
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns
" >"$docker_service_override_conf"

# Resolve proxy_ip (used for xahau.local / xrpl.local extra_hosts mappings)
proxy_ip=$(jq -r ".proxy.ip | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null || true)
if [ -z "$proxy_ip" ]; then
    proxy_ip=$(jq -r ".proxy.npm_url | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null | awk -F[/:] '{print $4}' || true)
fi

# Enable ipv6 configurations if outbound ipv6 address is specified.
if [ "$outbound_ipv6" != "-" ] && [ "$outbound_net_interface" != "-" ]; then
    echo "ipv6 detected, adding dedicated settings to environment..."
    echo "
    Environment=\"DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--ipv6 --outbound-addr6=$outbound_ipv6\"
    ExecStartPost=/bin/bash -c 'nsenter -U --preserve-credentials -n -t $""(pgrep -u $user dockerd) /bin/bash -c \"ip addr add fd00::100/64 dev tap0 && ip route add default via fd00::2 dev tap0\"'
    " >>"$docker_service_override_conf"

    mkdir -p "$user_dir/.config/docker"
    echo "{
        \"experimental\": true,
        \"ipv6\": true,
        \"fixed-cidr-v6\": \"2001:db8:1::/64\",
        \"ip6tables\": true,
        \"mtu\": 65520
    }" >"$user_dir/.config/docker/daemon.json"

    ip addr add "$outbound_ipv6" dev "$outbound_net_interface"
    echo "ip addr del $outbound_ipv6 dev $outbound_net_interface" >>"$cleanup_script"
fi

# Apply the nftables firewall rules of the instance via shared user-firewall.sh
# (installed alongside user-install.sh and persisted across reboots by sashimono-firewall.service).
echo "Applying nftables firewall rules."
"$script_dir"/user-firewall.sh "$(dirname "$SA_CONFIG")" "$user" || rollback "NFT_ERR"
"$script_dir"/user-firewall.sh "$(dirname "$SA_CONFIG")" || echo "Warning: Refreshing the nftables firewall rules of other instances failed."

# Overwrite docker-rootless cli args on the docker service unit file (ExecStart is not supported by override.conf).
docker_service_file="$user_dir/.config/systemd/user/$docker_service"
if [[ "$internal_security" == "mid" ]] || [[ "$internal_security" == "high" ]]; then
    post_script='ExecStartPost=/bin/bash -c '\'' \
        log_file="'"${user_dir}"'/.local/lib/docker/plugins/authz/authz.log"; api_address=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiAddress.txt" 2>/dev/null); api_encrypted_key=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiKey.txt" 2>/dev/null); api_container=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiContainer.txt" 2>/dev/null); json_data=$(printf "{\134\134\042encrypted_key\134\134\042:\134\134\042%%s\134\134\042,\134\134\042container_name\134\134\042:\134\134\042%%s\134\134\042}" "$api_encrypted_key" "$api_container"); \
        [[ ! -f "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_instanceKey.txt" ]] && { echo -e "\\U0001F7E2 [INFO] swarm unlock not needed on 1st setup/boot" | tee -a "$log_file" >&2; exit 0; }; \
        aa=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null); pt=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null); \
        [[ "$aa" != "Y" || "$pt" != "3" ]] && { curl -sf --retry 10 --retry-delay 3 --retry-connrefused -m 15 -X POST "http://127.0.0.1:3000/api-swarmunlock?repair=1" >/dev/null 2>&1; sleep 5; aa=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null); pt=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null); }; \
        [[ "$aa" != "Y" || "$pt" != "3" ]] && { echo -e "\\U0000274C [SECURITY] unconfined (aa=${aa:-N} pt=${pt:-?}) — unlock blocked" | tee -a "$log_file" >&2; exit 0; }; \
        [[ -z "$api_address" ]] && [[ -z "$api_encrypted_key" ]] && { echo -e "\\U0000274C [ERROR] no API settings to unlock swarm. manual unlock needed." | tee -a "$log_file" >&2; exit 0; }; \
        sleep 5; decrypted_key=$(curl -sf --retry 10 --retry-delay 3 --retry-connrefused -m 15 -X POST -H "Content-Type: application/json" -d "$json_data" "$api_address" 2>>"$log_file") || { echo -e "\\U0000274C [ERROR] API call to $api_address failed (host may be unconfined or API offline)" | tee -a "$log_file" >&2; exit 0; }; \
        [[ -z "$decrypted_key" || ! "$decrypted_key" =~ ^SWMKEY-1 ]] && { echo -e "\\U0000274C [ERROR] Invalid key ( $decrypted_key ) ( $json_data )" | tee -a "$log_file" >&2; exit 0; }; \
        for _ in 1 2 3 4 5 6; do [[ -S "'"${user_runtime_dir}"'/docker.sock" ]] && break; sleep 2; done; \
        export DOCKER_HOST="unix://'"${user_runtime_dir}"'/docker.sock"; echo "$decrypted_key" | '"$docker_bin"'/docker swarm unlock 2>>"$log_file" || { echo -e "\\U0000274C [ERROR] Unlock failed using key ( key=${decrypted_key:0:12}*** )" | tee -a "$log_file" >&2; exit 0; }; \
        echo -e "\\U00002705 [INFO] Docker Unlock Success via API route $api_address" | tee -a "$log_file" >&2; exit 0; '\'' '
    awk -v post="$post_script" '/^ExecStart=/ {print; print post; next} 1' "$docker_service_file" > "${docker_service_file}.tmp" && mv "${docker_service_file}.tmp" "${docker_service_file}"
fi
auth_flag="" && [[ "${internal_security:-low}" != "none" ]] && auth_flag="--authorization-plugin=authz"
private_dock_flag=""
authz_sock="${user_dir}/.local/lib/docker/plugins/authz.sock"
authz_docker_sock="${user_runtime_dir}/docker.sock"
new_exec='ExecStart=/bin/bash -c '\''python3 -u '"$script_dir"'/authz.py '"$authz_sock"' '"$authz_docker_sock"' >> '"$user_dir"'/.local/lib/docker/plugins/authz/authz.log 2>&1 & sleep 5 && exec '"$docker_bin"'/dockerd-rootless.sh --max-concurrent-downloads 1 --experimental '"$private_dock_flag"' '"$auth_flag"' '\'' '
awk -v exec="$new_exec" '/^ExecStart=/ {print exec; next} {print}' "${docker_service_file}" > "${docker_service_file}.tmp" && mv "${docker_service_file}.tmp" "${docker_service_file}"
chmod a-w "${docker_service_file}"

# Reload the docker daemon and service.
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user daemon-reload
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user restart "$docker_service"
service_ready "$docker_service" || rollback "NO_DOCKERSVC"
! wait_for_dockerd && rollback "NO_DOCKERD"
dockerd_in_user_slice || rollback "CGROUP_ERR"
echo "Finished installing rootless dockerd."
echo
echo "_______________________________________"

registry_filter() {
    local full_image="$1"
    local first_segment="${full_image%%/*}"

    if [[ "$first_segment" == *"."* ]] || [[ "$first_segment" == *":"* ]]; then
        echo "repo.local/${full_image#*/}"
    else
        echo "repo.local/$full_image"
    fi
}

image_layer_filter() {
    local IMAGE_TAR="$1"
    local WORKDIR
    WORKDIR=$(mktemp -d)
    local CLEAN_TAR="${IMAGE_TAR%.tar}-clean.tar"
    local filtered=false

    echo "extracting image tar for filtering..."
    tar -xf "$IMAGE_TAR" -C "$WORKDIR"
    local CONFIG_FILE
    CONFIG_FILE=$(jq -r '.[0].Config' "$WORKDIR/manifest.json") || { echo "failed to find layer config file!"; true; }
    echo "found config file: $CONFIG_FILE"

    mapfile -t LAYERS < <(find "$WORKDIR" -name "*.tar.gz")
    echo "found ${#LAYERS[@]} layer(s) to process"

    for layer in "${LAYERS[@]}"; do
        if file "$layer" | grep -q "gzip"; then
            IS_GZIP=true
            LIST_CMD="tar -tzf"
            EXTRACT_CMD="tar -xzf"
            REPACK_CMD="tar -czf"
        else
            IS_GZIP=false
            LIST_CMD="tar -tf"
            EXTRACT_CMD="tar -xf"
            REPACK_CMD="tar -cf"
        fi

        DEV_ENTRIES=$($LIST_CMD "$layer" 2>/dev/null | grep "^./dev/.\|^dev/." || true)
        if [ -n "$DEV_ENTRIES" ]; then
            echo "  found device entries in layer $(basename "$layer") (compressed=$IS_GZIP)"
            filtered=true
            local OLD_FILENAME OLD_HASH CONFIG_PATH LAYER_INDEX OLD_DIFFID LAYER_DIR NEW_HASH NEW_FILENAME NEW_DIFFID
            OLD_FILENAME=$(basename "$layer")
            OLD_HASH=$(basename "$layer" .tar.gz)
            CONFIG_PATH="$WORKDIR/$CONFIG_FILE"

            LAYER_INDEX=$(jq -r --arg filename "$OLD_FILENAME" \
                '[.[0].Layers | to_entries[] | select(.value == $filename) | .key] | first' \
                "$WORKDIR/manifest.json")
            OLD_DIFFID=$(jq -r --argjson idx "$LAYER_INDEX" \
                '.rootfs.diff_ids[$idx]' "$CONFIG_PATH" | sed 's/sha256://')
            echo "   Old DiffID (config pos $LAYER_INDEX): ${OLD_DIFFID:0:12}..."

            LAYER_DIR=$(mktemp -d)
            $EXTRACT_CMD "$layer" -C "$LAYER_DIR" \
                --exclude="./dev/*" \
                --exclude="dev/*" \
                --no-same-owner \
                2>/dev/null || true

            mkdir -p "$LAYER_DIR/dev"
            $REPACK_CMD "$layer" -C "$LAYER_DIR" .
            rm -rf "$LAYER_DIR"

            NEW_HASH=$(sha256sum "$layer" | cut -d' ' -f1)
            NEW_FILENAME="${NEW_HASH}.tar.gz"

            if [ "$IS_GZIP" = true ]; then
                NEW_DIFFID=$(gunzip -c "$layer" | sha256sum | cut -d' ' -f1)
            else
                NEW_DIFFID=$(sha256sum < "$layer" | cut -d' ' -f1)
            fi

            echo "   Compressed: ${OLD_HASH:0:12}... -> ${NEW_HASH:0:12}..."
            echo "   DiffID:     ${OLD_DIFFID:0:12}... -> ${NEW_DIFFID:0:12}..."

            mv "$layer" "$(dirname "$layer")/$NEW_FILENAME"

            jq --arg old "$OLD_FILENAME" --arg new "$NEW_FILENAME" '(.[0].Layers) |= map(if . == $old then $new else . end)' "$WORKDIR/manifest.json" > "$WORKDIR/manifest.json.tmp" && mv "$WORKDIR/manifest.json.tmp" "$WORKDIR/manifest.json"

            if [[ "$CONFIG_FILE" != /* && "$CONFIG_FILE" != *..* && -f "$CONFIG_PATH" ]]; then
                jq --arg old "sha256:$OLD_DIFFID" --arg new "sha256:$NEW_DIFFID" '.rootfs.diff_ids |= map(if . == $old then $new else . end)' "$CONFIG_PATH" > "$CONFIG_PATH.tmp" && mv "$CONFIG_PATH.tmp" "$CONFIG_PATH"
                echo "   Config updated: $CONFIG_FILE"
            else
                echo "   WARNING: Config file not found or invalid: $CONFIG_FILE"
            fi
        else
            echo " No /dev/console entries in $(basename "$layer"), skipping"
        fi
    done

    if [[ "$filtered" == true ]]; then
        echo "repacking filtered image..."
        sed -i "s/^/layerfiltered/" "${img_local_tar_path}.image_digest"
        tar -cf "$CLEAN_TAR" -C "$WORKDIR" . \
            && rm -f "$img_local_tar_path" \
            && mv "$CLEAN_TAR" "$img_local_tar_path" \
            && echo "Image successfully filtered and replaced." \
            || { echo "image filtering/packing failed"; rm -rf "$WORKDIR"; return 1; }
    else
        echo "no /dev/console layers found."
    fi
    rm -rf "$WORKDIR"
    echo "Finished filtering layers."
}

# Housekeeping for $docker_img_dir: evicts least-recently-used cached .tar images before pulling
# so repeated unique pulls cannot fill the host disk. Cap is configurable via sa.cfg
# (.system.image_cache_max_gb); defaults to max(2 * instance_disk, 10GB) + disk free-space floor.
function prune_image_cache() {
    local target_tar="$1" incoming_kb="${2:-0}"
    mkdir -p "$docker_img_dir"
    (
        flock -w 60 9 || true
        find "$docker_img_dir" -type f -name '*.tar.tmp.*' -delete 2>/dev/null || true

        local fs_total_kb fs_avail_kb min_free_kb used_kb
        read -r fs_total_kb fs_avail_kb < <(df -Pk "$docker_img_dir" | awk 'NR==2 {print $2, $4}')
        min_free_kb=$(( fs_total_kb / 10 ))
        if (( min_free_kb > 5242880 )); then min_free_kb=5242880; fi
        used_kb=$(du -sk "$docker_img_dir" 2>/dev/null | awk '{print $1}')

        if (( used_kb + incoming_kb > IMAGE_CACHE_CAP_KB || fs_avail_kb - incoming_kb < min_free_kb )); then
            echo "Image cache housekeeping: used=${used_kb}KB incoming=${incoming_kb}KB cap=${IMAGE_CACHE_CAP_KB}KB free=${fs_avail_kb}KB (floor=${min_free_kb}KB)"
            local mtime sz_kb tar_path
            while IFS=$'\t' read -r mtime sz_kb tar_path; do
                if (( used_kb + incoming_kb <= IMAGE_CACHE_CAP_KB && fs_avail_kb - incoming_kb >= min_free_kb )); then break; fi
                if [[ "$tar_path" == "$target_tar" ]]; then continue; fi
                rm -f "$tar_path" "${tar_path}.image_digest" "${tar_path}-clean.tar"
                rmdir "${tar_path%.tar}" 2>/dev/null || true
                used_kb=$(( used_kb > sz_kb ? used_kb - sz_kb : 0 ))
                fs_avail_kb=$(( fs_avail_kb + sz_kb ))
                echo "Image cache housekeeping: evicted ${tar_path#"$docker_img_dir/"} (${sz_kb}KB)"
            done < <(find "$docker_img_dir" -type f -name '*.tar' ! -name '*-clean.tar' -printf '%T@\t%k\t%p\n' 2>/dev/null | sort -n)
        fi

        fs_avail_kb=$(df -Pk "$docker_img_dir" | awk 'NR==2 {print $4}')
        if (( fs_avail_kb < incoming_kb + min_free_kb )); then
            echo "ERROR: Insufficient disk space in $docker_img_dir after evicting all old cached images (need $((incoming_kb + min_free_kb))KB, free ${fs_avail_kb}KB)." >&2
            exit 1
        fi
    ) 9>"$docker_img_dir/.cache.lock"
}

# Setup paths for working with image cache
img_local_path="$docker_img_dir/$(echo "$docker_pull_image" | tr : -)"
mkdir -p "$(dirname "$img_local_path")" "$img_local_path"
img_local_tar_path="${img_local_path}.tar"
img_pull_tmp=""

# Ensure crane is available (for size check, multi-registry digest checks, and rootless /dev/console layer filtering).
if [[ ! -f "$docker_bin/crane" ]]; then
    crane_tmp=$(mktemp)
    if curl -fsSL -m 60 "$CRANE_TAR_URL" -o "$crane_tmp" && echo "$CRANE_TAR_SHA256  $crane_tmp" | sha256sum -c - >/dev/null 2>&1; then
        tar xzf "$crane_tmp" -C "$docker_bin" crane && echo "downloaded & verified crane binary from evrpanel.net"
    else
        echo "WARNING: evrpanel.net crane download/SHA256 check failed, falling back to pinned upstream v0.22.1..."
        if curl -fsSL -m 60 "$CRANE_TAR_FALLBACK_URL" -o "$crane_tmp" && echo "$CRANE_TAR_SHA256  $crane_tmp" | sha256sum -c - >/dev/null 2>&1; then
            tar xzf "$crane_tmp" -C "$docker_bin" crane && echo "downloaded & verified crane v0.22.1 binary from fallback URL"
        else
            echo "WARNING: failed to obtain verified crane binary; will fall back to docker pull"
        fi
    fi
    rm -f "$crane_tmp"
fi

# Check for presence of registry auth login
echo "checking for docker auth against pull image, $docker_pull_image"
if [[ -f "${img_local_tar_path}.auth" ]]; then
    if [[ "$(cat "${img_local_tar_path}.auth")" == "true" ]]; then
        echo "image requires authenticating"
        rollback "IMAGE_AUTH_NEEDED"
    else
        mv "${img_local_tar_path}.auth" "$sashi_meta_dir/docker/config.json"
        chmod 0600 "$sashi_meta_dir/docker/config.json"
        echo "true" > "${img_local_tar_path}.auth"
        echo "docker auth found and moved into place for repo \"${docker_pull_image%%/*}\""
    fi
else
    echo "no auth found or needed."
    echo "{}" > "$sashi_meta_dir/docker/config.json"
    chmod 0600 "$sashi_meta_dir/docker/config.json"
fi

# Pull / load image using timeout configured in sa.cfg (.timeouts.docker_pull_secs, default 480s / 8 mins)
if [[ ! -x "$docker_bin/crane" ]]; then
    if [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
        echo "Image pull has been blocked by host settings" && rollback "IMAGE_PULL_BLOCKED"
    fi
    echo "Pulling $docker_pull_image via docker pull (timeout=${docker_pull_timeout_secs}s)..."
    DOCKER_CONFIG="$sashi_meta_dir/docker" DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker pull "$docker_pull_image" || rollback "DOCKER_PULL"
elif [[ ! -f "$img_local_tar_path" ]] || [[ ! -f "${img_local_tar_path}.image_digest" ]]; then
    echo "Image $docker_pull_image or image digest hash not found locally..."
    if [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
        echo "Image pull has been blocked by host settings" && rollback "IMAGE_PULL_BLOCKED"
    fi

    echo "querying image size and digest hash..."
    if IMAGE_MANIFEST=$(DOCKER_CONFIG="$sashi_meta_dir/docker" timeout -s SIGINT 60s "$docker_bin/crane" manifest --platform linux/amd64 "$docker_pull_image") \
        && IMAGE_SIZE=$(echo "$IMAGE_MANIFEST" | jq -c '([.config.size // 0] + [(.layers // [])[].size // 0]) | add'); then
        if (( IMAGE_SIZE / 1024 < disk )); then
            incoming_kb=$(( (IMAGE_SIZE + 1023) / 1024 ))
            prune_image_cache "$img_local_tar_path" "$incoming_kb" || rollback "DOCKER_DISK_FULL"
            image_gb=$(awk -v s="$IMAGE_SIZE" 'BEGIN { printf "%.2f", s / 1073741824 }')
            echo "pulling image (${image_gb}GB, timeout=${docker_pull_timeout_secs}s)..."
            img_pull_tmp="${img_local_tar_path}.tmp.$$"
            DOCKER_CONFIG="$sashi_meta_dir/docker" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin/crane" pull --platform linux/amd64 "$docker_pull_image" "$img_pull_tmp" || { rm -f "$img_pull_tmp"; echo "Failed to pull ${docker_pull_image}, aborting"; rollback "DOCKER_PULL"; }
            mv -f "$img_pull_tmp" "$img_local_tar_path"
            img_pull_tmp=""
            echo -n "$IMAGE_MANIFEST" | sha256sum | awk '{print "@sha256:" $1}' > "${img_local_tar_path}.image_digest"
        else
            image_gb=$(awk -v s="$IMAGE_SIZE" 'BEGIN { printf "%.2f", s / 1073741824 }')
            disk_gb=$(awk -v d="$disk" 'BEGIN { printf "%.2f", d / 1048576 }')
            echo "requested docker image of ${image_gb}GB exceeds allowed instance disk ${disk_gb}GB, exiting."
            rollback "DOCKER_SIZE"
        fi
    else
        echo "Failed to get image manifest/digest/size; does $docker_pull_image exist on remote registry or need auth?"
        rollback "DOCKER_MANIFEST"
    fi

    echo "checking image for /dev/console layers..."
    image_layer_filter "$img_local_tar_path" || rollback "DOCKER_STRIP_DEV"
    touch -c "$img_local_tar_path" 2>/dev/null || true

    echo "loading image tarball into docker (timeout=${docker_pull_timeout_secs}s)..."
    DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"

elif [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
    echo "**** Image pull has been blocked by host settings ****"
    echo "Loading existing cached docker image $img_local_tar_path."
    touch -c "$img_local_tar_path" 2>/dev/null || true
    DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
    echo "Docker image $img_local_tar_path load complete."

else
    echo "Image $docker_pull_image already exists locally, checking if remote hash matches..."
    IMAGE_DIGEST=""
    RATE_LIMIT_REMAINING=0
    docker_pull_image_first_segment="${docker_pull_image%%/*}"
    if [[ "$docker_pull_image_first_segment" == *"."* ]] || [[ "$docker_pull_image_first_segment" == *":"* ]]; then
        echo "image detected as from an external registry..."
        IMAGE_DIGEST=$(DOCKER_CONFIG="$sashi_meta_dir/docker" timeout -s SIGINT 30s "$docker_bin/crane" digest --platform linux/amd64 "$docker_pull_image") \
            && RATE_LIMIT_REMAINING=100 \
            || { echo "warning: could not fetch remote digest (rate limited or auth error)"; RATE_LIMIT_REMAINING=0; }
    else
        docker_hub_repo_path="${docker_pull_image%:*}"
        [[ "$docker_hub_repo_path" != */* ]] && docker_hub_repo_path="library/${docker_hub_repo_path}"
        TOKEN=$(curl -s -m 15 "${DOCKER_AUTH_URL}${docker_hub_repo_path}:pull" | jq -r '.token // empty' || echo "") \
            && IMAGE_DIGEST=$(curl -s -m 15 --head -H "Authorization: Bearer $TOKEN" "${DOCKER_REGISTRY_URL}${docker_hub_repo_path}/manifests/${docker_image_version}" | sed -n 's/.*[Dd]ocker-[Cc]ontent-[Dd]igest: \(sha256:[a-f0-9]*\).*/\1/p' || echo "") \
            && RATE_LIMIT_REMAINING=$(curl -s -m 15 --head -H "Authorization: Bearer $TOKEN" "${DOCKER_REGISTRY_URL}ratelimitpreview/test/manifests/latest" | sed -n 's/.*[Rr]atelimit-remaining: \([0-9]*\).*/\1/p' | tr -d '\r' | tail -1 || echo 0) \
            || { echo "warning: failed fetching Docker Hub token/digest/rate limit"; RATE_LIMIT_REMAINING=0; }
    fi

    local_digest=$(cut -d'@' -f2 "${img_local_tar_path}.image_digest" 2>/dev/null || true)
    if [[ -n "$IMAGE_DIGEST" && "$IMAGE_DIGEST" != "$local_digest" ]]; then
        echo "local hash ($local_digest) differs from remote hash ($IMAGE_DIGEST)"
        if [[ "${RATE_LIMIT_REMAINING:-0}" =~ ^[0-9]+$ ]] && [[ "${RATE_LIMIT_REMAINING:-0}" -gt 40 ]]; then
            echo "rate limit remaining = ${RATE_LIMIT_REMAINING}; checking refreshed image size and re-pulling (timeout=${docker_pull_timeout_secs}s)..."
            refresh_incoming_kb=0
            if REFRESH_MANIFEST=$(DOCKER_CONFIG="$sashi_meta_dir/docker" timeout -s SIGINT 60s "$docker_bin/crane" manifest --platform linux/amd64 "$docker_pull_image") \
                && REFRESH_SIZE=$(echo "$REFRESH_MANIFEST" | jq -c '([.config.size // 0] + [(.layers // [])[].size // 0]) | add'); then
                if (( REFRESH_SIZE / 1024 >= disk )); then
                    image_gb=$(awk -v s="$REFRESH_SIZE" 'BEGIN { printf "%.2f", s / 1073741824 }')
                    disk_gb=$(awk -v d="$disk" 'BEGIN { printf "%.2f", d / 1048576 }')
                    echo "refreshed docker image of ${image_gb}GB exceeds allowed instance disk ${disk_gb}GB, exiting."
                    rollback "DOCKER_SIZE"
                fi
                refresh_incoming_kb=$(( (REFRESH_SIZE + 1023) / 1024 ))
            fi
            prune_image_cache "$img_local_tar_path" "$refresh_incoming_kb" || rollback "DOCKER_DISK_FULL"
            img_pull_tmp="${img_local_tar_path}.tmp.$$"
            DOCKER_CONFIG="$sashi_meta_dir/docker" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin/crane" pull --platform linux/amd64 "$docker_pull_image" "$img_pull_tmp" || { rm -f "$img_pull_tmp"; rollback "DOCKER_PULL"; }
            mv -f "$img_pull_tmp" "$img_local_tar_path"
            img_pull_tmp=""
            echo "@$IMAGE_DIGEST" > "${img_local_tar_path}.image_digest"
            echo "checking image for /dev/console layers..."
            image_layer_filter "$img_local_tar_path" || rollback "DOCKER_LAYER_FILTER"
            touch -c "$img_local_tar_path" 2>/dev/null || true
            echo "loading refreshed image into docker..."
            DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        else
            echo "rate limited (remaining=${RATE_LIMIT_REMAINING:-0}); loading existing cached image $img_local_tar_path..."
            touch -c "$img_local_tar_path" 2>/dev/null || true
            DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        fi
    else
        echo "Using cached image $img_local_tar_path (local=${local_digest}, remote=${IMAGE_DIGEST:-skipped})."
        touch -c "$img_local_tar_path" 2>/dev/null || true
        DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        echo "Docker image $img_local_tar_path load complete."
    fi
fi

# NOTE: We intentionally DO NOT run "docker tag $docker_pull_image $docker_image", because tenant settings
# in $docker_image frequently exceed Docker's 128-character tag limit. Instead, hp_manager.cpp strips settings
# and reads the effective image reference from root-owned /etc/sashimono/users/<user>/container.cfg.
saved_digest_raw=$(cat "${img_local_tar_path}.image_digest" 2>/dev/null || true)
echo "$saved_digest_raw" > "$sashi_meta_dir/image_digest"
chmod 0644 "$sashi_meta_dir/image_digest"
if [[ "$saved_digest_raw" == "layerfiltered"* ]]; then
    filtered_ref=$(registry_filter "$docker_pull_image")
    DOCKER_HOST="$dockerd_socket" "$docker_bin"/docker tag "$docker_pull_image" "$filtered_ref" || rollback "DOCKER_TAG"
    docker_pull_image="$filtered_ref"
    echo "Image was layer-filtered; effective container image set to $docker_pull_image"
else
    echo "Effective container image set to $docker_pull_image (full tenant image: $docker_image)"
fi

echo
echo "Adding hpfs mounts..."

echo "[Unit]
Description=Running and monitoring contract fs.
StartLimitIntervalSec=0
[Service]
Type=simple
ExecStartPre=/bin/bash -c '( ! /bin/grep -qs $user_dir/$contract_dir/contract_fs/mnt /proc/mounts ) || /bin/fusermount -u $user_dir/$contract_dir/contract_fs/mnt'
EnvironmentFile=-$user_dir/.serviceconf
ExecStart=/bin/bash -c '$script_dir/hpfs fs -f $user_dir/$contract_dir/contract_fs -m $user_dir/$contract_dir/contract_fs/mnt -u $contract_host_uid:$contract_host_gid -t \${HPFS_TRACE}\$([ \$HPFS_MERGE = \"true\" ] && echo \" -g\")'
Restart=on-failure
RestartSec=5
[Install]
WantedBy=default.target" >"$user_dir"/.config/systemd/user/contract_fs.service

echo "[Unit]
Description=Running and monitoring ledger fs.
StartLimitIntervalSec=0
[Service]
Type=simple
ExecStartPre=/bin/bash -c '( ! /bin/grep -qs $user_dir/$contract_dir/ledger_fs/mnt /proc/mounts ) || /bin/fusermount -u $user_dir/$contract_dir/ledger_fs/mnt'
EnvironmentFile=-$user_dir/.serviceconf
ExecStart=$script_dir/hpfs fs -f $user_dir/$contract_dir/ledger_fs -m $user_dir/$contract_dir/ledger_fs/mnt -t \${HPFS_TRACE} -g
Restart=on-failure
RestartSec=5
[Install]
WantedBy=default.target" >"$user_dir"/.config/systemd/user/ledger_fs.service

# Setup NPMplus root-owned domain & SSL management if host has NPMplus configured
if [[ "$TLS_TYPE" == "NPMplus" ]]; then
    echo "NPMplus install detected"

    if [[ -n "$custom_docker_domain" ]]; then
        if [[ ! -f "$script_dir/acme.sh" ]]; then
            echo "base acme.sh missing, installing..."
            acme_tmp=$(mktemp)
            if curl -fsSL -m 60 "$ACME_SH_URL" -o "$acme_tmp" && echo "$ACME_SH_SHA256  $acme_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$acme_tmp" "$script_dir/acme.sh" && echo "downloaded & verified acme.sh"
            elif curl -fsSL -m 60 "$ACME_SH_FALLBACK_URL" -o "$acme_tmp" && echo "$ACME_SH_FALLBACK_SHA256  $acme_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$acme_tmp" "$script_dir/acme.sh" && echo "downloaded & verified acme.sh from pinned upstream fallback"
            else
                echo "WARNING: acme.sh download/SHA256 verification failed from both primary and fallback URLs."
            fi
            rm -f "$acme_tmp"
        fi
        if [[ ! -f "$script_dir/dns_evernode.sh" ]]; then
            echo "base evernode dns plugin for acme.sh missing, installing..."
            dns_tmp=$(mktemp)
            if curl -fsSL -m 60 "$ACME_DNS_PLUGIN_URL" -o "$dns_tmp" && echo "$ACME_DNS_PLUGIN_SHA256  $dns_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$dns_tmp" "$script_dir/dns_evernode.sh" && echo "downloaded & verified dns_evernode.sh"
            elif curl -fsSL -m 60 "$ACME_DNS_PLUGIN_FALLBACK_URL" -o "$dns_tmp" && echo "$ACME_DNS_PLUGIN_FALLBACK_SHA256  $dns_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$dns_tmp" "$script_dir/dns_evernode.sh" && echo "downloaded & verified dns_evernode.sh from GitHub fallback"
            else
                echo "WARNING: dns_evernode.sh download/SHA256 verification failed from both primary and fallback URLs."
            fi
            rm -f "$dns_tmp"
        fi
        mkdir -p /root/.acme.sh/dnsapi
        if [[ -f "$script_dir/dns_evernode.sh" ]]; then
            cp "$script_dir/dns_evernode.sh" /root/.acme.sh/dns_evernode.sh
            cp "$script_dir/dns_evernode.sh" /root/.acme.sh/dnsapi/dns_evernode.sh
        fi
    fi

    # Write per-instance root-only ssl.env (no NPM_TOKEN or host SSL private key exposed to tenant user)
    cat > "$sashi_meta_dir/ssl.env" <<EOF_SSL_ENV
user=$(printf '%q' "$user")
user_dir=$(printf '%q' "$user_dir")
contract_dir=$(printf '%q' "$contract_dir")
script_dir=$(printf '%q' "$script_dir")
MBXRPL_CONFIG=$(printf '%q' "$MBXRPL_CONFIG")
NAMESERVER_OVERRIDE=$(printf '%q' "$NAMESERVER_OVERRIDE")
custom_docker_domain_ssl=$(printf '%q' "$custom_docker_domain_ssl")
custom_docker_domain_dns=$(printf '%q' "$custom_docker_domain_dns")
custom_docker_domain_scheme=$(printf '%q' "$custom_docker_domain_scheme")
custom_docker_domain=$(printf '%q' "$custom_docker_domain")
custom_docker_subdomain=$(printf '%q' "$custom_docker_subdomain")
internal_block_exploits=$(printf '%q' "${internal_block_exploits:-1}")
tls_type=$(printf '%q' "$TLS_TYPE")
instance_slot=$(printf '%q' "${user_port: -1}")
web_port=$(printf '%q' "$gp_tcp_port_start")
EVERNODE_HOSTNAME=$(printf '%q' "$EVERNODE_HOSTNAME")
cleanup_script=$(printf '%q' "$cleanup_script")
npm_resources=$(printf '%q' "$sashi_meta_dir/npm_resources")
EOF_SSL_ENV
    chmod 0600 "$sashi_meta_dir/ssl.env"

    # Root-owned domain_ssl_update.sh is installed alongside user-install.sh in $script_dir.
    [[ -x "$script_dir/domain_ssl_update.sh" ]] || echo "Warning: missing $script_dir/domain_ssl_update.sh"

    if [[ -n "$custom_docker_subdomain" ]]; then
        custom_docker_domain="$custom_docker_subdomain.${EVERNODE_HOSTNAME#*.}"
        echo "subdomain request detected, assigning domain as $custom_docker_domain"
    fi
    if [[ -z "$custom_docker_domain" ]]; then
        instance_slot=${user_port: -1}
        custom_docker_domain="${EVERNODE_HOSTNAME%%.*}-${instance_slot}.${EVERNODE_HOSTNAME#*.}"
        custom_docker_subdomain="${custom_docker_domain%%.*}"
        echo "no custom domain settings found, setting up a default route of, $custom_docker_domain"
    fi
else
    echo "this evernode does not have NPMplus/proxy functions."
    custom_docker_domain="not.available.on.this.node"
fi

# Write root-owned env.vars (passed to docker --env-file by hp_manager.cpp).
# Tenant --env entries are written FIRST and host-managed built-in vars are appended LAST
# (defense in depth alongside reserved-key rejection, so host vars can never be overridden).
# Note: docker --env-file reads literal KEY=VALUE without shell quote stripping or expansion.
: > "$sashi_meta_dir/env.vars"
if [[ "$internal_env_count" -ge 1 ]]; then
    for ((env_count = 1; env_count <= internal_env_count; env_count++)); do
        env_key_name="internal_env${env_count}_key"
        if [ -n "${!env_key_name:-}" ]; then
            env_value_name="internal_env${env_count}_value"
            echo "${!env_key_name}=${!env_value_name}" >> "$sashi_meta_dir/env.vars"
        fi
    done
fi
cat >> "$sashi_meta_dir/env.vars" <<EOF
IMAGE_DIGEST=$(cut -d'@' -f2 "${img_local_tar_path}.image_digest" 2>/dev/null || true)
HOST_DOMAIN_ADDRESS=$EVERNODE_HOSTNAME
XAHAU_NODE=https://xahau.local
CUSTOM_DOMAIN_ADDRESS=$custom_docker_domain
INSTANCE_PUBKEY=$owner_pubkey
RAM_QUOTA=$((memory / 1024 / 1024))GB
RAM_QUOTA_BYTES=$((memory * 1024))
DISK_QUOTA=$((disk / 1024 / 1024))GB
DISK_QUOTA_BYTES=$((disk * 1024))
EXTERNAL_PEER_PORT=$peer_port
INTERNAL_PEER_PORT=$internal_peer_port
EXTERNAL_USER_PORT=$user_port
INTERNAL_USER_PORT=$internal_user_port
EXTERNAL_GPTCP1_PORT=$gp_tcp_port_start
INTERNAL_GPTCP1_PORT=$internal_gptcp1_port
EXTERNAL_GPUDP1_PORT=$gp_udp_port_start
INTERNAL_GPUDP1_PORT=$internal_gpudp1_port
EXTERNAL_GPTCP2_PORT=$((gp_tcp_port_start + 1))
INTERNAL_GPTCP2_PORT=$internal_gptcp2_port
EXTERNAL_GPUDP2_PORT=$((gp_udp_port_start + 1))
INTERNAL_GPUDP2_PORT=$internal_gpudp2_port
PROXY_BLOCK_EXPLOITS=$internal_block_exploits
INTERNAL_SECURITY_LEVEL=$internal_security
INTERNAL_SWARMUNLOCK_API=$internal_security_api
EOF
chmod 0644 "$sashi_meta_dir/env.vars"

# Root-owned atomic quota updater for /contract/env.vars (writes as $user to eliminate root TOCTOU races).
cat > "$sashi_meta_dir/env_vars_update.sh" <<EOF_ENV_UPD
#!/bin/bash
disk_used_kb=\$(quota -g -w "$user" 2>/dev/null | awk 'NR == 3 {sub(/\*\$/, "", \$2); print \$2}')
if [[ ! "\$disk_used_kb" =~ ^[0-9]+\$ ]] || [ "\$disk_used_kb" -eq 0 ]; then
    u_kb=\$(quota -u -w "$user" 2>/dev/null | awk 'NR == 3 {sub(/\*\$/, "", \$2); print \$2}')
    [[ "\$u_kb" =~ ^[0-9]+\$ ]] && disk_used_kb="\$u_kb"
fi
[[ "\$disk_used_kb" =~ ^[0-9]+\$ ]] || disk_used_kb=0
sudo -H -u "$user" test -d "$user_dir/$contract_dir" || exit 0
{
    cat "$sashi_meta_dir/env.vars" &&
        echo "DISK_USED_BYTES=\$((disk_used_kb * 1024))" &&
        echo "DISK_FREE_BYTES=\$((($disk - disk_used_kb) * 1024))"
} | sudo -H -u "$user" sh -c 'umask 022; tmp=\$(mktemp "\$1/.env.vars.XXXXXX") || exit 1; if cat > "\$tmp" && chmod 0644 "\$tmp"; then mv -fT "\$tmp" "\$1/env.vars"; else rm -f "\$tmp"; exit 1; fi' _ "$user_dir/$contract_dir"
EOF_ENV_UPD
chmod 0700 "$sashi_meta_dir/env_vars_update.sh"

# Initialize Docker Swarm, seal --autolock unlock key, and create placeholder secrets BEFORE sagent creates the service
# (direct 1st-boot Swarm creation via container.cfg — eliminates throwaway container & docker_recreate.sh!).
container_mode="container"
cap_add_arr=()
secrets_arr=()
volumes_arr=()
devices_arr=()
extra_hosts_arr=()
cmd_args_arr=()

# Host mappings (shared local nodes + blocking direct access to host's Xahau node)
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '(.shareXahauNode // false) | tostring | ascii_downcase' 2>/dev/null)" == "true" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("xahau.local:${proxy_ip#*//}")
fi
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '(.shareXRPLNode // false) | tostring | ascii_downcase' 2>/dev/null)" == "true" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("xrpl.local:${proxy_ip#*//}")
fi
custom_host_dom=$(echo "$EVRPANEL_JSON" | jq -r '.customHostDomain // empty' 2>/dev/null || true)
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '(.shareCustomHost // false) | tostring | ascii_downcase' 2>/dev/null)" == "true" && -n "$custom_host_dom" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("${custom_host_dom}:${proxy_ip#*//}")
fi
if [[ -n "$XAHAU_NODE" && ! "$XAHAU_NODE" =~ ^([0-9]+\.){3}[0-9]+$ ]]; then
    extra_hosts_arr+=("${XAHAU_NODE}:0.0.0.0")
fi

# Custom command array (when --contract--<custom> was passed, other than "true"/"false")
if [[ -n "$internal_run_contract" && "$internal_run_contract" != "run /contract" && "$internal_run_contract" != "false" ]]; then
    read -r -a cmd_args_arr <<< "$internal_run_contract"
fi

allow_net_admin=$(jq -r '(.docker.allow_net_admin // false) | tostring | ascii_downcase' "$SA_CONFIG" 2>/dev/null || echo "false")

if [[ "$custom_docker_settings" == "true" ]]; then
    container_mode="swarm"
    if [[ "$allow_net_admin" == "true" ]]; then
        cap_add_arr+=("NET_ADMIN")
    fi
    volumes_arr+=("home:/home")
    if [[ "$internal_vol_count" -ge 1 ]]; then
        vol_idx=1
        for vol in ${internal_vol_values[@]+"${internal_vol_values[@]}"}; do
            if [[ "$vol" != "home" && "$vol" != "contract" ]]; then
                volumes_arr+=("vol${vol_idx}:/${vol}")
            fi
            vol_idx=$((vol_idx + 1))
        done
    fi

    echo "Docker Swarm mode enabled: initializing Swarm and secrets for direct 1st-boot service creation..."

    if [[ "$internal_security" == "mid" || "$internal_security" == "high" ]]; then
        if ! python3 -c "import nacl" 2>/dev/null; then
            echo "missing dependency python3-nacl, installing..."
            DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall python3-nacl && echo "python3 nacl dependency installed" || echo "failed to install nacl dependency"
        fi
        if ! python3 -c "import cryptography" 2>/dev/null; then
            echo "missing dependency python3-cryptography, installing..."
            DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall python3-cryptography && echo "python3 cryptography dependency installed" || echo "failed to install cryptography dependency"
        fi

        _api_enabled="false"
        _api_pubkey=""
        _api_url=""
        _api_container=""
        if [[ "$internal_security" == "mid" ]]; then
            if fetch_security_api_pubkey && [[ "$cached_security_api_pubkey" == *"BEGIN PUBLIC KEY"* ]]; then
                _api_pubkey="$cached_security_api_pubkey"
                _api_enabled="true"
                _api_url="$internal_security_api"
                _api_container="$contract_dir"
                echo "✅ [INFO] fetched API public key from $_api_url" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
            else
                echo "❌ [ERROR] could not fetch valid public key from ${internal_security_api:-none}" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
                rollback "NO_SECURITY_API"
            fi
        else
            echo "❌ [INFO] not setting up API unlocking, as security set to $internal_security." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        fi

        # Capture swarm --autolock key via root-owned hardened helper (mlockall + PR_SET_DUMPABLE=0) as $user
        [[ -x "$script_dir/swarm_autolock.py" ]] || rollback "SWARM_INIT_ERR"
        sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" \
            python3 "$script_dir/swarm_autolock.py" \
            "${owner_pubkey:2}" \
            "$_api_enabled" \
            "$_api_pubkey" \
            "$_api_url" \
            "$_api_container" \
            "${user_dir}/.local/share/docker/swarm/certificates" \
            "$docker_bin" \
            "$user_dir" || rollback "SWARM_INIT_ERR"
        if [[ ! -f "${user_dir}/.local/share/docker/swarm/certificates/swmkey_instanceKey.txt" ]]; then
            echo "❌ [ERROR] swarm key encryption failed, instance key file missing." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        fi
    else
        echo "❌ [INFO] starting docker swarm (enables secrets), --autolock disabled on low security." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" "$docker_bin/docker" swarm init || rollback "SWARM_INIT_ERR"
    fi

    # Create placeholder Swarm secrets before sagent creates the service
    for sec_name in ${internal_sec_values[@]+"${internal_sec_values[@]}"}; do
        if [[ -n "$sec_name" ]]; then
            secrets_arr+=("$sec_name")
            printf "%s" "placeholder-only" | sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" "$docker_bin/docker" secret create "$sec_name" - || true
            echo "secret ${sec_name} created and placeholder added."
        fi
    done
else
    # Standalone container mode (--swarm--false or reputation image)
    if [[ "$internal_dev_count" -ge 1 ]]; then
        for dev in ${internal_dev_values[@]+"${internal_dev_values[@]}"}; do
            [[ -n "$dev" ]] && devices_arr+=("/dev/${dev#/dev/}")
        done
    fi
    if [[ "$internal_vol_count" -ge 1 ]]; then
        vol_idx=1
        for vol in ${internal_vol_values[@]+"${internal_vol_values[@]}"}; do
            if [[ "$vol" != "home" && "$vol" != "contract" ]]; then
                volumes_arr+=("vol${vol_idx}:/${vol}")
            fi
            vol_idx=$((vol_idx + 1))
        done
    fi
fi

# Build JSON arrays safely for root-owned /etc/sashimono/users/<user>/container.cfg
to_json_array() {
    if [ "$#" -eq 0 ]; then
        echo "[]"
    else
        printf '%s\n' "$@" | jq -R . | jq -s .
    fi
}

cap_add_json=$(to_json_array ${cap_add_arr[@]+"${cap_add_arr[@]}"})
extra_hosts_json=$(to_json_array ${extra_hosts_arr[@]+"${extra_hosts_arr[@]}"})
devices_json=$(to_json_array ${devices_arr[@]+"${devices_arr[@]}"})
secrets_json=$(to_json_array ${secrets_arr[@]+"${secrets_arr[@]}"})
volumes_json=$(to_json_array ${volumes_arr[@]+"${volumes_arr[@]}"})
command_json=$(to_json_array ${cmd_args_arr[@]+"${cmd_args_arr[@]}"})

# Write complete root-owned container.cfg so hp_manager.cpp boots the final container/Swarm service on the 1st try
# and all downstream consumers have one unified source for the parsed image, version, and switches.
jq -n \
    --arg mode "$container_mode" \
    --arg image "$docker_pull_image" \
    --arg source_image "$source_docker_image" \
    --arg image_version "$docker_image_version" \
    --arg image_switches "$settings_part" \
    --argjson peer_port "$internal_peer_port" \
    --argjson user_port "$internal_user_port" \
    --argjson gp_tcp_port_1 "$internal_gptcp1_port" \
    --argjson gp_tcp_port_2 "$internal_gptcp2_port" \
    --argjson gp_udp_port_1 "$internal_gpudp1_port" \
    --argjson gp_udp_port_2 "$internal_gpudp2_port" \
    --argjson run_contract "$run_contract_bool" \
    --argjson read_only "$internal_readonly" \
    --argjson cap_add "$cap_add_json" \
    --argjson extra_hosts "$extra_hosts_json" \
    --argjson devices "$devices_json" \
    --argjson secrets "$secrets_json" \
    --argjson volumes "$volumes_json" \
    --argjson command "$command_json" \
    '{mode:$mode,image:$image,source_image:$source_image,image_version:$image_version,image_switches:$image_switches,peer_port:$peer_port,user_port:$user_port,gp_tcp_port_1:$gp_tcp_port_1,gp_tcp_port_2:$gp_tcp_port_2,gp_udp_port_1:$gp_udp_port_1,gp_udp_port_2:$gp_udp_port_2,run_contract:$run_contract,read_only:$read_only,cap_add:$cap_add,extra_hosts:$extra_hosts,devices:$devices,secrets:$secrets,volumes:$volumes,entrypoint:"",command:$command}' \
    > "$sashi_meta_dir/container.cfg"
chmod 0644 "$sashi_meta_dir/container.cfg"
echo "Wrote complete 1st-boot container.cfg (mode=$container_mode, image=$docker_pull_image, source=$source_docker_image, version=$docker_image_version)."

# Root-owned instance setup script started once by hp_manager.cpp (start_instance_setup) after create_container succeeds.
# Only writes /contract/env.vars, installs /etc/cron.d/sashi-<user>, and runs domain_ssl_update.sh (zero container recreate!).
cat > "$sashi_meta_dir/setup_on_create.sh" <<EOF_SETUP
#!/bin/bash
# Fallback only if owner_pubkey was not passed on CLI
if [[ ! -s "${sashi_meta_dir}/instance_publickey" ]]; then
    jq -r '.contract.bin_args | select( . != null )' "${user_dir}/${contract_dir}/cfg/hp.cfg" > "${sashi_meta_dir}/instance_publickey" 2>/dev/null || true
    chmod 0644 "${sashi_meta_dir}/instance_publickey"
fi
/bin/bash "${sashi_meta_dir}/env_vars_update.sh" || true

# Install root-owned /etc/cron.d/sashi-${user} (15-min quota updater + 4-day root SSL renewal).
cat > "/etc/cron.d/sashi-${user}" <<'EOF_CRON'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
*/15 * * * * root /bin/bash ${sashi_meta_dir}/env_vars_update.sh >/dev/null 2>&1
EOF_CRON
if [[ "${TLS_TYPE}" == "NPMplus" ]] && [[ "${is_reputation_image}" != "true" ]]; then
    echo '0 0 */4 * * root sleep \$((RANDOM \% 3600)); ${script_dir}/domain_ssl_update.sh ${user} >> ${sashi_meta_dir}/domain_ssl_update.log 2>&1' >> "/etc/cron.d/sashi-${user}"
fi
chmod 0644 "/etc/cron.d/sashi-${user}"

# Configure custom domain / SSL via root-owned domain_ssl_update.sh (if NPMplus enabled and not reputation).
if [[ "${TLS_TYPE}" == "NPMplus" ]] && [[ "${is_reputation_image}" != "true" ]]; then
    "${script_dir}/domain_ssl_update.sh" "${user}" >> "${sashi_meta_dir}/domain_ssl_update.log" 2>&1 || true
fi
EOF_SETUP
chmod 0700 "$sashi_meta_dir/setup_on_create.sh"

# Install root-owned oneshot unit; started by hp_manager.cpp (start_instance_setup) after create_container succeeds.
# Not enabled, so it does not re-run at boot.
cat > "/etc/systemd/system/sashi-setup-${user}.service" <<EOF_UNIT
[Unit]
Description=Sashimono Root Instance Setup for ${user}

[Service]
Type=oneshot
ExecStart=/bin/bash ${sashi_meta_dir}/setup_on_create.sh
SuccessExitStatus=0 143
EOF_UNIT
systemctl daemon-reload

cat >> "$cleanup_script" <<EOF_CLEANUP_TAIL
systemctl stop "sashi-setup-${user}.service" 2>/dev/null || true
rm -f "/etc/systemd/system/sashi-setup-${user}.service"
systemctl daemon-reload
rm -f "/etc/cron.d/sashi-${user}"
crontab -u "${user}" -r 2>/dev/null || true
nft delete table inet "docker_filter_${user_id}" 2>/dev/null || true
nft delete table ip "docker_filter_${user_id}" 2>/dev/null || true
nft delete table ip6 "docker_filter_${user_id}" 2>/dev/null || true
cat "${sashi_meta_dir}/domain_ssl_update.log" >> /root/domain_ssl_update.log 2>/dev/null || true
sed -i "/^${user} /d" /etc/security/limits.conf
EOF_CLEANUP_TAIL
chmod 0700 "$cleanup_script"

echo "$user_id,$user,$dockerd_socket,INST_SUC"
exit 0
