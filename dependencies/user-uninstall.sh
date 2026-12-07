#!/bin/bash
# Sashimono contract instance user uninstall script.
# This is intended to be called by Sashimono agent or via the user-install script for rollback.

user=$1
peer_port=$2
user_port=$3
gp_tcp_port_start=$4
gp_udp_port_start=$5
instance_name=$6
prefix="sashi"
max_kill_attempts=5

# Check whether this is a valid sashimono username.
[ ${#user} -lt 24 ] || [ ${#user} -gt 32 ] || [[ ! "$user" =~ ^$prefix[0-9]+$ ]] && echo "ARGS,UNINST_ERR" && exit 1

# Check if users exists.
if [[ $(id -u "$user" 2>/dev/null || echo -1) -ge 0 ]]; then
    :
else
    echo "NO_USER,UNINST_ERR"
    exit 1
fi

contract_user="$user-secuser"
cgroupsuffix="-cg"
user_dir=/home/$user
sashi_meta_dir="/etc/sashimono/users/$user"
user_id=$(id -u "$user")
user_runtime_dir="/run/user/$user_id"
script_dir=$(dirname "$(realpath "$0")")
docker_bin=$script_dir/dockerbin
cleanup_script=/etc/sashimono/cleanup/$user.sh
npm_resources_meta="$sashi_meta_dir/npm_resources"
npm_resources_legacy="$user_dir/.docker/npm_resources"
MBXRPL_CONFIG="/etc/sashimono/mb-xrpl/mb-xrpl.cfg"
gp_udp_port_count=2
gp_tcp_port_count=2
osversion=$(grep -ioP '^VERSION_ID=\K.+' /etc/os-release | tr -d '"')

function is_cgroup_v2() {
    # cgroup v2 (unified hierarchy) is mounted as cgroup2fs. Hybrid setups are treated as cgroup v1.
    [ "$(stat -fc %T /sys/fs/cgroup/)" == "cgroup2fs" ]
}

function cgrulesengd_servicename() {
    # Find the cgroups rules engine service.
    local cgrulesengd_filepath=$(grep "ExecStart.*=.*/cgrulesengd$" /etc/systemd/system/*.service | head -1 | awk -F : ' { print $1 } ')
    if [ -n "$cgrulesengd_filepath" ]; then
        local cgrulesengd_filename=$(basename $cgrulesengd_filepath)
        echo "${cgrulesengd_filename%.*}"
    fi
}

echo "Uninstalling user '$user'."

echo "Stopping and cleaning hpfs systemd services."
contract_fs_service="contract_fs"
ledger_fs_service="ledger_fs"
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user stop "$contract_fs_service"
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user stop "$ledger_fs_service"
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user disable "$contract_fs_service"
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user disable "$ledger_fs_service"

if [ -f "/etc/systemd/system/sashi-setup-$user.service" ]; then
    echo "Stopping and removing root instance setup service."
    systemctl stop "sashi-setup-$user.service" 2>/dev/null
    rm -f "/etc/systemd/system/sashi-setup-$user.service"
fi

if [ -f "$user_dir/.config/systemd/user/instance_setup.service" ]; then
    echo "Stopping the legacy instance setup service."
    sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user stop instance_setup.service
fi

echo "Removing the cron jobs of the user."
rm -f "/etc/cron.d/sashi-$user"
crontab -u "$user" -r 2>/dev/null

# Uninstall rootless dockerd.
echo "Uninstalling rootless dockerd."
sudo -H -u "$user" PATH="$docker_bin":"$PATH" XDG_RUNTIME_DIR="$user_runtime_dir" "$docker_bin"/dockerd-rootless-setuptool.sh uninstall

# Gracefully terminate user processes.
echo "Terminating user processes."
loginctl disable-linger $user
pkill -SIGINT -u $user
sleep 0.5
echo "Unmounting user filesystems."
fsmounts=$(cat /proc/mounts | cut -d ' ' -f 2 | grep "/home/$user")
readarray -t mntarr <<<"$fsmounts"
for mnt in "${mntarr[@]}"; do
    [ -z "$mnt" ] || umount "$mnt"
done

# Force kill user processes.
i=0
while true; do
    sleep 1
    procs=$(ps -U $user 2>/dev/null | wc -l)
    [ "$procs" == "1" ] && echo "All user processes terminated." && break
    [[ $i -ge $max_kill_attempts ]] && echo "Max force user process kill attempts $max_kill_attempts reached. Abondaning." && break
    ((i++))
    echo "Force killing user processes. Retrying $i..."
    pkill -SIGKILL -u "$user"
done

echo "Removing cgroups"
# Delete config values.
if ! is_cgroup_v2; then
    cgdelete -g cpu:$user$cgroupsuffix
    cgdelete -g memory:$user$cgroupsuffix
fi
# Remove the user slice resource limits.
rm -rf "/etc/systemd/system/user-$user_id.slice.d"
systemctl daemon-reload

# Removing applied disk quota of the user before deleting (handles both group and user quota setups).
setquota -g -F vfsv0 "$user" 0 0 0 0 / 2>/dev/null || true
setquota -u "$user" 0 0 0 0 / 2>/dev/null || true

echo "Removing firewall rule allowing hp ports"
rule_list=$(sudo ufw status)
comment=$prefix-$instance_name

# Remove rules for user port.
user_port_comment=$comment-user
sed -n -r -e "/${user_port_comment}/{q100}" <<<"$rule_list"
res=$?
if [ $res -eq 100 ]; then
    echo "Deleting user port rule for instance from firewall."
    sudo ufw delete allow "$user_port"/tcp
else
    echo "User port rule not added by Sashimono. Skipping.."
fi

# Remove rules for peer port.
peer_port_comment=$comment-peer
sed -n -r -e "/${peer_port_comment}/{q100}" <<<"$rule_list"
res=$?
if [ $res -eq 100 ]; then
    echo "Deleting peer port rule for instance from firewall."
    sudo ufw delete allow "$peer_port"
else
    echo "Peer port rule not added by Sashimono. Skipping.."
fi

# Remove rules for general purpose udp port.
for ((i = 0; i < $gp_udp_port_count; i++)); do
    gp_udp_port=$(expr $gp_udp_port_start + $i)
    gp_udp_port_comment=$comment-gp-udp-$i
    sed -n -r -e "/${gp_udp_port_comment}/{q100}" <<<"$rule_list"
    res=$?
    if [ $res -eq 100 ]; then
        echo "Deleting general purpose udp port rule for instance from firewall."
        sudo ufw delete allow "$gp_udp_port"
    else
        echo "General purpose tcp port rule not added by Sashimono. Skipping.."
    fi
done

# Remove rules for general purpose tcp port.
for ((i = 0; i < $gp_tcp_port_count; i++)); do
    gp_tcp_port=$(expr $gp_tcp_port_start + $i)
    gp_tcp_port_comment=$comment-gp-tcp-$i
    sed -n -r -e "/${gp_tcp_port_comment}/{q100}" <<<"$rule_list"
    res=$?
    if [ $res -eq 100 ]; then
        echo "Deleting general purpose tcp port rule for instance from firewall."
        sudo ufw delete allow "$gp_tcp_port"
    else
        echo "General purpose tcp port rule not added by Sashimono. Skipping.."
    fi
done

echo "Removing nftables firewall rules of the instance."
nft delete table inet docker_filter_$user_id 2>/dev/null || true
nft delete table ip docker_filter_$user_id 2>/dev/null || true
nft delete table ip6 docker_filter_$user_id 2>/dev/null || true

echo "Deleting contract user '$contract_user'"
userdel "$contract_user"

# Remove NPMplus proxy hosts recorded as data BEFORE running cleanup_script / deleting sashi_meta_dir (never follows symlinks).
# Always verify each proxy host's forward_host:forward_port still points to THIS Evernode host and
# THIS instance's gp_tcp_port_start before deleting, preventing cross-host clashes on shared NPMplus.
# Certificates are intentionally never deleted on uninstall (may be shared/wildcard or Let's Encrypt rate-limited).
expected_port=""
if [[ "${gp_tcp_port_start:-}" =~ ^[0-9]+$ ]]; then
    expected_port="$gp_tcp_port_start"
elif [ -f "$sashi_meta_dir/env.vars" ] && [ ! -L "$sashi_meta_dir/env.vars" ]; then
    expected_port=$(grep -m1 '^EXTERNAL_GPTCP1_PORT=' "$sashi_meta_dir/env.vars" 2>/dev/null | cut -d'=' -f2 | tr -dc '0-9' || true)
elif [ -f "$sashi_meta_dir/ssl.env" ] && [ ! -L "$sashi_meta_dir/ssl.env" ]; then
    expected_port=$(grep -m1 '^web_port=' "$sashi_meta_dir/ssl.env" 2>/dev/null | cut -d'=' -f2 | tr -dc '0-9' || true)
fi
local_ips=$(hostname -I 2>/dev/null | xargs || true)
local_primary_ip=$(cut -d' ' -f1 <<< "$local_ips")

for npm_res_file in "$npm_resources_meta" "$npm_resources_legacy"; do
    if [ -f "$npm_res_file" ] && [ ! -L "$npm_res_file" ]; then
        npm_url=$(jq -r ".proxy.npm_url | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null)
        npm_token_path=$(jq -r ".proxy.npm_tokenPath | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null)
        [ -n "$npm_token_path" ] && npm_token=$(jq -r ".npm.token | select( . != null )" "$npm_token_path" 2>/dev/null)
        if [ -n "$npm_url" ] && [ -n "$npm_token" ]; then
            echo "Removing verified NPMplus proxy hosts of the instance ($npm_res_file)."
            while read -r _ npm_id; do
                if [[ ! "$expected_port" =~ ^[0-9]+$ ]] || [ -z "$local_ips" ]; then
                    echo "Warning: Cannot verify local IP/port (${local_primary_ip:-?}:${expected_port:-?}); skipping NPMplus DELETE proxy-hosts/$npm_id."
                    continue
                fi
                ph_resp=$(curl -k -s -m 15 -w $'\n%{http_code}' -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $npm_token" -H "cookie: __Host-Http-token=$npm_token" "$npm_url/api/nginx/proxy-hosts/$npm_id" 2>/dev/null || printf '\nerr')
                ph_code="${ph_resp##*$'\n'}"
                ph_body="${ph_resp%$'\n'*}"
                if [ "$ph_code" == "404" ]; then
                    echo "NPMplus proxy-hosts/$npm_id already absent (HTTP 404); skipping."
                    continue
                elif [ "$ph_code" != "200" ]; then
                    echo "Warning: Could not verify NPMplus proxy-hosts/$npm_id (HTTP $ph_code); skipping DELETE to protect potential cross-host proxy."
                    continue
                fi
                ph_host=$(jq -r '.forward_host // empty' <<< "$ph_body" 2>/dev/null || true)
                ph_port=$(jq -r '.forward_port // empty' <<< "$ph_body" 2>/dev/null || true)
                if [ -n "$ph_host" ] && [[ " $local_ips " == *" $ph_host "* ]] && [ "$ph_port" == "$expected_port" ]; then
                    http_code=$(curl -k -s -m 15 -o /dev/null -w "%{http_code}" -X DELETE -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $npm_token" -H "cookie: __Host-Http-token=$npm_token" "$npm_url/api/nginx/proxy-hosts/$npm_id" 2>/dev/null || echo "err")
                    echo "NPMplus DELETE proxy-hosts/$npm_id (verified ${ph_host}:${ph_port}) -> HTTP $http_code"
                else
                    echo "Skipping NPMplus DELETE proxy-hosts/$npm_id: forward target ${ph_host:-?}:${ph_port:-?} does not match this instance (${local_primary_ip:-?}:${expected_port})."
                fi
            done < <(head -c 65536 "$npm_res_file" | grep -xE 'proxy-hosts [0-9]{1,10}' | sort -ur | head -n 100)
        else
            echo "Warning: NPMplus url or token missing; could not remove entries from $npm_res_file."
        fi
    fi
done

if [ -f "$cleanup_script" ]; then
    echo "Executing cleanup script..."
    chmod +x "$cleanup_script"
    /bin/bash "$cleanup_script"
    rm -f "$cleanup_script"
fi

# Removing root-owned per-instance metadata directory.
[ -n "$user" ] && rm -rf "$sashi_meta_dir"

# Removing Ubuntu 24.04 per-user AppArmor profile if present.
if [ "$osversion" == "24.04" ] && [ -f "/etc/apparmor.d/home.${user}.bin.rootlesskit" ]; then
    echo "Removing AppArmor profile for '$user'."
    rm -f "/etc/apparmor.d/home.${user}.bin.rootlesskit"
fi

echo "Deleting user '$user'"
userdel "$user"
rm -r /home/"${user:?}"
# Even though we are creating a group specifically,
# It'll be automatically deleted when we delete the user.

cgrulesengd_service=$(cgrulesengd_servicename)
if ! is_cgroup_v2 && [ ! -z "$cgrulesengd_service" ]; then
    echo "Restarting the '$cgrulesengd_service' service..."
    systemctl restart $cgrulesengd_service
fi

# Removing process and file desctiptor limitations for the user after user deletion.
sudo sed -i "/^$user/d" /etc/security/limits.conf

[ -d /home/"$user" ] && echo "NOT_CLEAN,UNINST_ERR" && exit 1

echo "UNINST_SUC"
exit 0
