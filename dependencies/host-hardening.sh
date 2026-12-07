#!/bin/bash
# Sashimono host-level hardening helper (AppArmor confinement, Yama ptrace lock, API file perms).
# Must be executed with root privileges.
version=3.1

set -u

ACTION="${1:-apply}"
SUBFLAG="${2:-}"
SYSCTL_CONF="/etc/sysctl.d/99-sashimono-hardening.conf"
AA_DIR="/etc/apparmor.d"
API_PROFILE_NAME="sashimono-evernode-api"
SSH_PROFILE_NAME="sashimono-ssh-guard"
API_PROFILE_PATH="${AA_DIR}/${API_PROFILE_NAME}"
SSH_PROFILE_PATH="${AA_DIR}/${SSH_PROFILE_NAME}"

# Check whether AppArmor kernel LSM and parser tooling are available on this host.
apparmor_available() {
    [ -r /sys/module/apparmor/parameters/enabled ] &&
        [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = "Y" ] &&
        command -v apparmor_parser >/dev/null 2>&1
}

# Detect AppArmor 4.0 ABI support (Ubuntu 24.04+) so profiles compile cleanly across 20.04/22.04/24.04.
has_apparmor_abi4() {
    [ -f /etc/apparmor.d/abi/4.0 ]
}

# Write the sashimono-evernode-api AppArmor profile to a target path.
# Blocks cross-process /proc/<pid>/root, /proc/<pid>/mem, /proc/<pid>/environ,
# Docker Swarm secrets/Raft/layers, debugging tools, and AppArmor self-tampering.
# Uses flags=(attach_disconnected) so rootless Docker's rootlesskit-mounted
# /run/user/<uid>/docker.sock remains connectable; container secret snooping via
# /proc/<pid>/root is still blocked by deny ptrace (read), deny capability sys_ptrace,
# deny @{PROC}/[0-9]*/root/**, and deny /run/secrets/**.
write_api_profile() {
    local dest="$1"
    if has_apparmor_abi4; then
        cat <<'EOF_API_HEADER' > "$dest"
abi <abi/4.0>,
include <tunables/global>
EOF_API_HEADER
    else
        cat <<'EOF_API_HEADER_LEGACY' > "$dest"
#include <tunables/global>
EOF_API_HEADER_LEGACY
    fi

    cat <<'EOF_API_BODY' >> "$dest"

profile sashimono-evernode-api flags=(attach_disconnected) {
  # Allow normal evernode_api / pm2 / node / docker CLI / bash operations on the host
  / r,
  /** rwkmlix,
  capability,
  network,
  signal,
  unix,
  dbus,

  # Allow ptrace read only within self/children and to verify sshd confinement
  ptrace (read, readby, tracedby) peer=@{profile_name},
  ptrace (read) peer=sashimono-ssh-guard,

  # Block cross-process inspection, container secret snooping, and AppArmor tampering
  deny capability sys_ptrace,
  deny ptrace (read, trace) peer=docker-default,
  deny ptrace (read, trace) peer=unconfined,
  deny @{PROC}/[0-9]*/root/** rwklx,
  deny @{PROC}/[0-9]*/mem rw,
  deny @{PROC}/[0-9]*/environ r,
  deny /run/secrets/** rwklx,
  deny /home/sashi*/.local/share/docker/swarm/raft/** rw,
  deny /home/sashi*/.local/share/docker/overlay2/** rw,
  deny /home/sashi*/.local/share/docker/fuse-overlayfs/** rw,
  deny /home/sashi*/.local/share/docker/vfs/** rw,
  deny /{usr/,}bin/nsenter x,
  deny /{usr/,}bin/gdb x,
  deny /{usr/,}bin/gcore x,
  deny /{usr/,}bin/strace x,
  deny /{usr/,}sbin/aa-teardown x,
  deny /{usr/,}sbin/aa-disable x,
  deny /{usr/,}sbin/aa-complain x,
  deny /{usr/,}sbin/apparmor_parser x,
  deny /proc/kcore r,
  deny /dev/mem rw,
  deny /dev/kmem rw,
  deny /sys/kernel/security/apparmor/** w,
  deny /etc/apparmor.d/** w,
}
EOF_API_BODY
}

# Write the sashimono-ssh-guard AppArmor profile attached to /usr/sbin/sshd and /{usr/,}bin/login.
# Confines both SSH sessions and local/Proxmox TTY console logins while allowing normal admin work
# (apt, systemctl, evernode update, sashi logs, snap/certbot, uninstall), blocking casual/accidental
# root snooping of container secrets, /proc/<pid>/root, /proc/<pid>/mem, /proc/<pid>/environ,
# nsenter, debuggers, and Swarm Raft files.
# Uses ix (not pix) so child tools cannot escape into an unconfined Ubuntu 24.04 profile, and
# flags=(attach_disconnected) so rootless Docker sockets (/run/user/<uid>/docker.sock) stay usable.
write_ssh_profile() {
    local dest="$1"
    if has_apparmor_abi4; then
        cat <<'EOF_SSH_HEADER' > "$dest"
abi <abi/4.0>,
include <tunables/global>
EOF_SSH_HEADER
    else
        cat <<'EOF_SSH_HEADER_LEGACY' > "$dest"
#include <tunables/global>
EOF_SSH_HEADER_LEGACY
    fi

    cat <<'EOF_SSH_BODY_1' >> "$dest"

profile sashimono-ssh-guard /{usr/sbin/sshd,usr/bin/login,bin/login} flags=(attach_disconnected) {
  # Broad allow so SSH/console logins and normal admin tasks (apt, systemctl, evernode, snap) never break
  / r,
  /** rwkmlix,
  capability,
  network,
  mount,
  umount,
  pivot_root,
  signal,
  unix,
  dbus,
EOF_SSH_BODY_1

    if has_apparmor_abi4; then
        echo "  userns," >> "$dest"
    fi

    cat <<'EOF_SSH_BODY_2' >> "$dest"

  # Allow ptrace read only within the SSH session itself and allow evernode_api to verify confinement
  ptrace (read, readby, tracedby) peer=@{profile_name},
  ptrace (readby) peer=sashimono-evernode-api,

  # Block casual/accidental root snooping of container secrets, process memory, and Swarm Raft data
  deny capability sys_ptrace,
  deny ptrace (read, trace) peer=docker-default,
  deny ptrace (read, trace) peer=unconfined,
  deny @{PROC}/[0-9]*/root/** rwklx,
  deny @{PROC}/[0-9]*/mem rw,
  deny @{PROC}/[0-9]*/environ r,
  deny /run/secrets/** rwklx,
  deny /home/sashi*/.local/share/docker/swarm/raft/{wal-*,snap-*}/* r,
  deny /{usr/,}bin/nsenter x,
  deny /{usr/,}bin/gdb x,
  deny /{usr/,}bin/gcore x,
  deny /{usr/,}bin/strace x,
  deny /proc/kcore r,
  deny /dev/mem rw,
  deny /dev/kmem rw,
}
EOF_SSH_BODY_2
}

# Validate a candidate AppArmor profile with apparmor_parser before installing and loading it.
install_and_load_profile() {
    local generator_fn="$1"
    local target_path="$2"
    local tmp_profile
    tmp_profile=$(mktemp)

    "$generator_fn" "$tmp_profile"
    if ! apparmor_parser -Q "$tmp_profile" >/dev/null 2>&1; then
        echo "WARNING: AppArmor syntax validation failed for $target_path; skipping load." >&2
        rm -f "$tmp_profile"
        return 1
    fi

    install -o root -g root -m 0644 "$tmp_profile" "$target_path"
    rm -f "$tmp_profile"

    if ! apparmor_parser -r "$target_path"; then
        echo "WARNING: Failed to load AppArmor profile $target_path." >&2
        return 1
    fi
    return 0
}

# Return 0 if a systemd service unit exists on disk.
systemd_unit_exists() {
    local unit="$1"
    [ -f "/etc/systemd/system/${unit}" ] || [ -f "/lib/systemd/system/${unit}" ] || [ -f "/usr/lib/systemd/system/${unit}" ]
}

# Attach AppArmorProfile=sashimono-evernode-api via systemd drop-in for a service if installed.
configure_api_unit_dropin() {
    local unit="$1"
    if ! systemd_unit_exists "$unit"; then
        return 0
    fi

    local dropin_dir="/etc/systemd/system/${unit}.d"
    local dropin_file="${dropin_dir}/sashimono-apparmor.conf"
    mkdir -p "$dropin_dir"
    cat <<EOF_DROPIN > "$dropin_file"
[Unit]
After=apparmor.service

[Service]
AppArmorProfile=${API_PROFILE_NAME}
EOF_DROPIN
    chmod 0644 "$dropin_file"
    return 0
}

# Restart an active API service only if it is not yet running under sashimono-evernode-api (enforce).
ensure_api_unit_confined() {
    local unit="$1"
    if ! systemctl is-active --quiet "$unit" 2>/dev/null; then
        return 0
    fi

    local main_pid current_ctx
    main_pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)
    if [ -n "$main_pid" ] && [ "$main_pid" != "0" ] && [ -r "/proc/${main_pid}/attr/current" ]; then
        current_ctx=$(tr -d '\0\r\n' < "/proc/${main_pid}/attr/current" 2>/dev/null || true)
        if [ "$current_ctx" = "${API_PROFILE_NAME} (enforce)" ]; then
            return 0
        fi
    fi

    echo "Restarting ${unit} to enforce ${API_PROFILE_NAME} AppArmor profile..."
    systemctl restart "$unit" || echo "WARNING: Failed to restart ${unit}." >&2
}

# Safely restart ssh/sshd listener only if config is valid and a live sshd is still unconfined.
ensure_sshd_confined() {
    local ssh_unit=""
    if systemctl is-active --quiet ssh.service 2>/dev/null; then
        ssh_unit="ssh.service"
    elif systemctl is-active --quiet sshd.service 2>/dev/null; then
        ssh_unit="sshd.service"
    else
        # Socket-activated ssh.socket or ssh stopped: new connections will automatically enter the profile.
        return 0
    fi

    local main_pid current_ctx
    main_pid=$(systemctl show -p MainPID --value "$ssh_unit" 2>/dev/null || true)
    if [ -n "$main_pid" ] && [ "$main_pid" != "0" ] && [ -r "/proc/${main_pid}/attr/current" ]; then
        current_ctx=$(tr -d '\0\r\n' < "/proc/${main_pid}/attr/current" 2>/dev/null || true)
        if [ "$current_ctx" = "${SSH_PROFILE_NAME} (enforce)" ]; then
            return 0
        fi
    fi

    if command -v sshd >/dev/null 2>&1 && sshd -t 2>/dev/null; then
        echo "Restarting ${ssh_unit} to enforce ${SSH_PROFILE_NAME} AppArmor profile (active SSH sessions remain connected)..."
        systemctl restart "$ssh_unit" || echo "WARNING: Failed to restart ${ssh_unit}." >&2
    else
        echo "WARNING: sshd -t validation failed or sshd not found; skipping ${ssh_unit} restart." >&2
    fi
}

# Lock Yama ptrace_scope=3 (blocks ptrace/process_vm_readv//proc/<pid>/mem until reboot).
apply_ptrace_sysctl() {
    cat <<'EOF_SYSCTL' > "$SYSCTL_CONF"
# Managed by Sashimono host hardening.
# Disables ptrace attachment across all processes (including root) until reboot.
kernel.yama.ptrace_scope = 3
EOF_SYSCTL
    chmod 0644 "$SYSCTL_CONF"

    if [ -w /proc/sys/kernel/yama/ptrace_scope ]; then
        sysctl -q -p "$SYSCTL_CONF" 2>/dev/null || echo 3 > /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || true
    fi
}

# Restrict evernode_api.js and legacy evernode_api.db to root-only access so sashi* users cannot read them.
tighten_api_file_perms() {
    local api_file
    for api_file in /home/evrpanel/evernode_api.js /home/evrpanel/evernode_api.db; do
        if [ -f "$api_file" ] && [ ! -L "$api_file" ]; then
            chown root:root "$api_file"
            chmod 0600 "$api_file"
        fi
    done
}

# Walk /proc/<pid>/stat from current script PID up to PID 1 so we can identify the caller's own session.
collect_self_ancestors() {
    SELF_ANCESTOR_PIDS=" $$ "
    local cur="$$"
    local depth=0
    while [ "$depth" -lt 32 ] && [ -n "$cur" ] && [ "$cur" -gt 1 ] 2>/dev/null; do
        [ -r "/proc/${cur}/stat" ] || break
        local stat_line tail ppid
        stat_line=$(cat "/proc/${cur}/stat" 2>/dev/null || true)
        tail="${stat_line##*) }"
        ppid="${tail#* }"
        ppid="${ppid%% *}"
        [ -n "$ppid" ] && [ "$ppid" -gt 1 ] 2>/dev/null || break
        SELF_ANCESTOR_PIDS="${SELF_ANCESTOR_PIDS}${ppid} "
        cur="$ppid"
        depth=$((depth + 1))
    done
}

# Scan /proc for active unconfined SSH daemons/sessions and local/Proxmox TTY console login shells.
# Populates UNCONFINED_SSH_COUNT, UNCONFINED_TTY_COUNT, UNCONFINED_SSHD_MASTER,
# UNCONFINED_KILL_PIDS, UNCONFINED_SELF_PIDS, and UNCONFINED_DETAIL_LINES.
scan_unconfined_admin_sessions() {
    collect_self_ancestors
    UNCONFINED_SSH_COUNT=0
    UNCONFINED_TTY_COUNT=0
    UNCONFINED_SSHD_MASTER=0
    UNCONFINED_KILL_PIDS=()
    UNCONFINED_SELF_PIDS=()
    UNCONFINED_DETAIL_LINES=()

    local seen_ssh_keys=" "
    local seen_tty_keys=" "
    local proc_dir pid comm stat_line tail ppid rest tty_nr cmd_first cgroup_txt attr_ctx fd0_link
    local kind session_key is_self self_tag

    for proc_dir in /proc/[0-9]*; do
        [ -d "$proc_dir" ] || continue
        pid="${proc_dir#/proc/}"
        [ -r "${proc_dir}/comm" ] || continue
        comm=$(tr -d '\0\r\n' < "${proc_dir}/comm" 2>/dev/null || true)
        [ -n "$comm" ] || continue

        stat_line=$(cat "${proc_dir}/stat" 2>/dev/null || true)
        [ -n "$stat_line" ] || continue
        tail="${stat_line##*) }"
        # Fields after ') ': 0=state 1=ppid 2=pgrp 3=session 4=tty_nr
        read -r _ ppid _ _ tty_nr _ <<< "$tail"

        kind=""
        fd0_link=""
        if [ "$comm" = "sshd" ] || [ "$comm" = "sshd-session" ]; then
            kind="ssh"
        elif [ "$comm" = "login" ]; then
            kind="tty"
        else
            cmd_first=$(tr '\0' '\n' < "${proc_dir}/cmdline" 2>/dev/null | head -n 1 || true)
            if [[ "$cmd_first" =~ ^-(ba|z|da|k)?sh$ ]] && [ -n "${tty_nr:-}" ] && [ "$tty_nr" -gt 0 ] 2>/dev/null; then
                cgroup_txt=$(cat "${proc_dir}/cgroup" 2>/dev/null || true)
                if [[ ! "$cgroup_txt" =~ (sashi[0-9]+|docker|containerd) ]]; then
                    fd0_link=$(readlink "${proc_dir}/fd/0" 2>/dev/null || true)
                    if [[ "$fd0_link" == /dev/pts/* ]]; then
                        kind="ssh"
                    else
                        kind="tty"
                    fi
                fi
            fi
        fi

        [ -n "$kind" ] || continue

        attr_ctx="unreadable"
        if [ -r "${proc_dir}/attr/current" ]; then
            attr_ctx=$(tr -d '\0\r\n' < "${proc_dir}/attr/current" 2>/dev/null || echo "unreadable")
        fi
        [ "$attr_ctx" = "${SSH_PROFILE_NAME} (enforce)" ] && continue

        is_self=0
        self_tag=""
        if [[ "$SELF_ANCESTOR_PIDS" == *" ${pid} "* ]]; then
            is_self=1
            self_tag=" [current shell]"
        fi

        if [ "$kind" = "ssh" ] && [ "$comm" = "sshd" ] && [ "${ppid:-0}" = "1" ]; then
            UNCONFINED_SSHD_MASTER=1
            UNCONFINED_DETAIL_LINES+=("  - SSH daemon PID ${pid} (${comm}, context=${attr_ctx})")
            continue
        fi

        if [ "$kind" = "ssh" ]; then
            [ -n "$fd0_link" ] || fd0_link=$(readlink "${proc_dir}/fd/0" 2>/dev/null || true)
            if [[ "$fd0_link" == /dev/pts/* ]]; then
                session_key="$fd0_link"
            else
                session_key="pid:${pid}"
            fi
            if [[ "$seen_ssh_keys" != *" ${session_key} "* ]]; then
                seen_ssh_keys="${seen_ssh_keys}${session_key} "
                UNCONFINED_SSH_COUNT=$((UNCONFINED_SSH_COUNT + 1))
            fi
            UNCONFINED_DETAIL_LINES+=("  - SSH PID ${pid} (${comm}${fd0_link:+ on ${fd0_link}}, context=${attr_ctx})${self_tag}")
        else
            [ -n "$fd0_link" ] || fd0_link=$(readlink "${proc_dir}/fd/0" 2>/dev/null || true)
            if [ -n "$fd0_link" ] && [[ "$fd0_link" == /dev/* ]]; then
                session_key="$fd0_link"
            else
                session_key="tty:${tty_nr:-$pid}"
            fi
            if [[ "$seen_tty_keys" != *" ${session_key} "* ]]; then
                seen_tty_keys="${seen_tty_keys}${session_key} "
                UNCONFINED_TTY_COUNT=$((UNCONFINED_TTY_COUNT + 1))
            fi
            UNCONFINED_DETAIL_LINES+=("  - TTY PID ${pid} (${comm}${fd0_link:+ on ${fd0_link}}, context=${attr_ctx})${self_tag}")
        fi

        if [ "$is_self" -eq 1 ]; then
            UNCONFINED_SELF_PIDS+=("$pid")
        else
            UNCONFINED_KILL_PIDS+=("$pid")
        fi
    done
}

# Join arguments with ", " in pure bash.
join_comma_space() {
    local out=""
    local item
    for item in "$@"; do
        if [ -z "$out" ]; then
            out="$item"
        else
            out="${out}, ${item}"
        fi
    done
    echo "$out"
}

# Format a concise human summary like "1 open tty, 2 open ssh" (empty if zero).
format_unconfined_summary() {
    local parts=()
    [ "$UNCONFINED_SSH_COUNT" -gt 0 ] && parts+=("${UNCONFINED_SSH_COUNT} open ssh")
    [ "$UNCONFINED_TTY_COUNT" -gt 0 ] && parts+=("${UNCONFINED_TTY_COUNT} open tty")
    [ "$UNCONFINED_SSHD_MASTER" -eq 1 ] && parts+=("sshd daemon unconfined")
    [ "${#parts[@]}" -gt 0 ] && join_comma_space "${parts[@]}" || true
}

# Force-close open unconfined SSH/TTY sessions.
# Pass include_self=1 to also schedule a clean 2s delayed logout of the caller's own unconfined shell.
close_unconfined_sessions() {
    local include_self="${1:-0}"
    scan_unconfined_admin_sessions

    if [ "$UNCONFINED_SSHD_MASTER" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
        ensure_sshd_confined
    fi

    if [ "${#UNCONFINED_KILL_PIDS[@]}" -gt 0 ]; then
        echo "Closing ${#UNCONFINED_KILL_PIDS[@]} background unconfined SSH/TTY process(es): ${UNCONFINED_KILL_PIDS[*]}"
        kill -HUP "${UNCONFINED_KILL_PIDS[@]}" 2>/dev/null || true
        sleep 1
        local alive=()
        local p
        for p in "${UNCONFINED_KILL_PIDS[@]}"; do
            kill -0 "$p" 2>/dev/null && alive+=("$p")
        done
        if [ "${#alive[@]}" -gt 0 ]; then
            kill -TERM "${alive[@]}" 2>/dev/null || true
            sleep 1
            for p in "${alive[@]}"; do
                kill -0 "$p" 2>/dev/null && kill -KILL "$p" 2>/dev/null || true
            done
        fi
    fi

    if [ "${#UNCONFINED_SELF_PIDS[@]}" -gt 0 ]; then
        if [ "$include_self" -eq 1 ]; then
            echo "Closing current unconfined shell (PID ${UNCONFINED_SELF_PIDS[*]}) in 2 seconds..."
            echo "Log back in afterwards to enter ${SSH_PROFILE_NAME} (enforce)."
            nohup bash -c "sleep 2; kill -HUP ${UNCONFINED_SELF_PIDS[*]} 2>/dev/null || true; sleep 1; kill -TERM ${UNCONFINED_SELF_PIDS[*]} 2>/dev/null || true; sleep 1; kill -KILL ${UNCONFINED_SELF_PIDS[*]} 2>/dev/null || true" >/dev/null 2>&1 </dev/null &
        else
            local summary
            summary=$(format_unconfined_summary)
            echo "NOTE: Current shell (${summary:-unconfined}) was opened before hardening and remains unconfined until you log out ('exit'), reboot, or run '$0 close-sessions'."
        fi
    elif [ "${#UNCONFINED_KILL_PIDS[@]}" -eq 0 ] && [ "$include_self" -eq 1 ]; then
        echo "No open unconfined SSH/TTY sessions found — all admin sessions are already confined."
    fi
}

apply_hardening() {
    local close_self="${1:-0}"
    echo "Applying Sashimono host hardening..."
    apply_ptrace_sysctl
    tighten_api_file_perms

    if ! apparmor_available; then
        echo "WARNING: AppArmor LSM is not enabled or apparmor_parser is missing; skipping AppArmor profiles." >&2
        return 0
    fi

    local api_loaded=0
    local ssh_loaded=0

    if install_and_load_profile write_api_profile "$API_PROFILE_PATH"; then
        api_loaded=1
    fi

    if install_and_load_profile write_ssh_profile "$SSH_PROFILE_PATH"; then
        ssh_loaded=1
    fi

    if [ "$api_loaded" -eq 1 ]; then
        configure_api_unit_dropin "pm2-root.service"
        configure_api_unit_dropin "evernode-api.service"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl daemon-reload 2>/dev/null || true
            ensure_api_unit_confined "pm2-root.service"
            ensure_api_unit_confined "evernode-api.service"
        fi
    fi

    if [ "$ssh_loaded" -eq 1 ] && command -v systemctl >/dev/null 2>&1; then
        ensure_sshd_confined
    fi

    # Auto-close stale background unconfined sessions; only close the caller's own shell if --close-sessions was passed.
    if [ "$ssh_loaded" -eq 1 ]; then
        close_unconfined_sessions "$close_self"
    fi

    echo "Sashimono host hardening applied."
}

# Fast idempotent check: if any AppArmor profile, drop-in, Yama sysctl, or API file permission
# was deleted, unloaded, or altered, automatically re-applies hardening to restore confinement.
ensure_hardening() {
    local drift=()
    local ptrace_scope="unavailable"
    [ -r /proc/sys/kernel/yama/ptrace_scope ] && ptrace_scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo "unavailable")
    [ -f "$SYSCTL_CONF" ] || drift+=("missing ${SYSCTL_CONF}")
    [ "$ptrace_scope" = "3" ] || drift+=("ptrace_scope=${ptrace_scope}")

    if apparmor_available; then
        local tmp_api tmp_ssh
        tmp_api=$(mktemp)
        tmp_ssh=$(mktemp)
        write_api_profile "$tmp_api"
        write_ssh_profile "$tmp_ssh"

        if [ ! -f "$API_PROFILE_PATH" ] || ! cmp -s "$tmp_api" "$API_PROFILE_PATH"; then
            drift+=("api profile missing/modified")
        fi
        if [ ! -f "$SSH_PROFILE_PATH" ] || ! cmp -s "$tmp_ssh" "$SSH_PROFILE_PATH"; then
            drift+=("ssh profile missing/modified")
        fi
        rm -f "$tmp_api" "$tmp_ssh"

        if [ -r /sys/kernel/security/apparmor/profiles ]; then
            grep -qx "${API_PROFILE_NAME} (enforce)" /sys/kernel/security/apparmor/profiles 2>/dev/null || drift+=("${API_PROFILE_NAME} not enforced")
            grep -qx "${SSH_PROFILE_NAME} (enforce)" /sys/kernel/security/apparmor/profiles 2>/dev/null || drift+=("${SSH_PROFILE_NAME} not enforced")
        else
            drift+=("apparmor profiles unreadable")
        fi

        if command -v systemctl >/dev/null 2>&1; then
            local unit main_pid unit_ctx
            for unit in pm2-root.service evernode-api.service; do
                if systemctl is-active --quiet "$unit" 2>/dev/null; then
                    [ -f "/etc/systemd/system/${unit}.d/sashimono-apparmor.conf" ] || drift+=("${unit} drop-in missing")
                    main_pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)
                    if [ -n "$main_pid" ] && [ "$main_pid" != "0" ] && [ -r "/proc/${main_pid}/attr/current" ]; then
                        unit_ctx=$(tr -d '\0\r\n' < "/proc/${main_pid}/attr/current" 2>/dev/null || echo "unknown")
                        [ "$unit_ctx" = "${API_PROFILE_NAME} (enforce)" ] || drift+=("${unit} unconfined")
                    fi
                fi
            done
        fi
    fi

    local api_file perm_str
    for api_file in /home/evrpanel/evernode_api.js /home/evrpanel/evernode_api.db; do
        if [ -f "$api_file" ]; then
            perm_str=$(stat -c '%a %U:%G' "$api_file" 2>/dev/null || echo unknown)
            [ "$perm_str" = "600 root:root" ] || drift+=("${api_file} perms ${perm_str}")
        fi
    done

    if [ "${#drift[@]}" -eq 0 ]; then
        echo "Sashimono host hardening already enforced (OK)."
        return 0
    fi

    echo "Sashimono host hardening drift detected ($(join_comma_space "${drift[@]}")); re-applying..."
    apply_hardening 0
}

remove_hardening() {
    echo "Removing Sashimono host hardening..."

    rm -f "$SYSCTL_CONF"

    local unit dropin_dir dropin_file
    for unit in pm2-root.service evernode-api.service; do
        dropin_dir="/etc/systemd/system/${unit}.d"
        dropin_file="${dropin_dir}/sashimono-apparmor.conf"
        if [ -f "$dropin_file" ]; then
            rm -f "$dropin_file"
            rmdir --ignore-fail-on-non-empty "$dropin_dir" 2>/dev/null || true
        fi
    done

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null || true
    fi

    if command -v apparmor_parser >/dev/null 2>&1; then
        [ -f "$API_PROFILE_PATH" ] && apparmor_parser -R "$API_PROFILE_PATH" 2>/dev/null || true
        [ -f "$SSH_PROFILE_PATH" ] && apparmor_parser -R "$SSH_PROFILE_PATH" 2>/dev/null || true
    fi
    rm -f "$API_PROFILE_PATH" "$SSH_PROFILE_PATH"

    if command -v systemctl >/dev/null 2>&1; then
        for unit in pm2-root.service evernode-api.service; do
            if systemctl is-active --quiet "$unit" 2>/dev/null; then
                systemctl restart "$unit" 2>/dev/null || true
            fi
        done
        if command -v sshd >/dev/null 2>&1 && sshd -t 2>/dev/null; then
            if systemctl is-active --quiet ssh.service 2>/dev/null; then
                systemctl restart ssh.service 2>/dev/null || true
            elif systemctl is-active --quiet sshd.service 2>/dev/null; then
                systemctl restart sshd.service 2>/dev/null || true
            fi
        fi
    fi

    echo "Sashimono host hardening removed (kernel.yama.ptrace_scope resets on next reboot)."
}

show_status() {
    local issues=()
    local aa_enabled="N"
    [ -r /sys/module/apparmor/parameters/enabled ] && aa_enabled=$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null || echo "N")
    [ "$aa_enabled" = "Y" ] || issues+=("AppArmor disabled")

    local ptrace_scope="unavailable"
    [ -r /proc/sys/kernel/yama/ptrace_scope ] && ptrace_scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo "unavailable")
    [ "$ptrace_scope" = "3" ] || issues+=("Yama ptrace_scope=${ptrace_scope} (expected 3)")

    local api_profile_loaded=0
    local ssh_profile_loaded=0
    if [ -r /sys/kernel/security/apparmor/profiles ]; then
        grep -qx "${API_PROFILE_NAME} (enforce)" /sys/kernel/security/apparmor/profiles 2>/dev/null && api_profile_loaded=1
        grep -qx "${SSH_PROFILE_NAME} (enforce)" /sys/kernel/security/apparmor/profiles 2>/dev/null && ssh_profile_loaded=1
    fi
    [ "$api_profile_loaded" -eq 1 ] || issues+=("${API_PROFILE_NAME} profile not enforced")
    [ "$ssh_profile_loaded" -eq 1 ] || issues+=("${SSH_PROFILE_NAME} profile not enforced")

    echo "AppArmor enabled: ${aa_enabled}"
    echo "Yama ptrace_scope: ${ptrace_scope}"
    if [ -r /sys/kernel/security/apparmor/profiles ]; then
        echo "Loaded Sashimono profiles:"
        grep -E "^(${API_PROFILE_NAME}|${SSH_PROFILE_NAME}) " /sys/kernel/security/apparmor/profiles 2>/dev/null || echo "  (none)"
    fi

    # Check active API systemd units (pm2-root.service / evernode-api.service) are confined.
    if command -v systemctl >/dev/null 2>&1; then
        local unit main_pid unit_ctx
        for unit in pm2-root.service evernode-api.service; do
            if systemctl is-active --quiet "$unit" 2>/dev/null; then
                main_pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)
                unit_ctx="unknown"
                if [ -n "$main_pid" ] && [ "$main_pid" != "0" ] && [ -r "/proc/${main_pid}/attr/current" ]; then
                    unit_ctx=$(tr -d '\0\r\n' < "/proc/${main_pid}/attr/current" 2>/dev/null || echo "unknown")
                fi
                echo "API service (${unit}, PID ${main_pid:-?}): ${unit_ctx}"
                if [ "$unit_ctx" != "${API_PROFILE_NAME} (enforce)" ]; then
                    issues+=("${unit} unconfined")
                fi
            fi
        done
    fi

    if [ -r /proc/self/attr/current ]; then
        echo "Current shell context: $(tr -d '\0\r\n' < /proc/self/attr/current 2>/dev/null || echo unknown)"
    fi

    # Scan for open unconfined SSH / TTY console sessions.
    scan_unconfined_admin_sessions
    local session_summary
    session_summary=$(format_unconfined_summary)
    if [ -n "$session_summary" ]; then
        echo "Unconfined admin sessions: ${session_summary}"
        local detail_line
        for detail_line in "${UNCONFINED_DETAIL_LINES[@]}"; do
            echo "$detail_line"
        done
        issues+=("$session_summary")
    else
        echo "Unconfined admin sessions: none (0 open ssh, 0 open tty)"
    fi

    local prof_file
    for prof_file in "$API_PROFILE_PATH" "$SSH_PROFILE_PATH"; do
        if [ -f "$prof_file" ]; then
            echo "Profile SHA-256 (${prof_file}): $(sha256sum "$prof_file" | awk '{print $1}')"
        fi
    done
    local api_file perm_str
    for api_file in /home/evrpanel/evernode_api.js /home/evrpanel/evernode_api.db; do
        if [ -f "$api_file" ]; then
            perm_str=$(stat -c '%a %U:%G' "$api_file" 2>/dev/null || echo unknown)
            echo "File perms (${api_file}): ${perm_str}"
            if [ "$perm_str" != "600 root:root" ]; then
                issues+=("${api_file} perms ${perm_str}")
            fi
        fi
    done

    echo ""
    if [ "${#issues[@]}" -eq 0 ]; then
        echo "Overall Status: OK (fully enforced — AppArmor API + SSH/Console Guard + Yama ptrace=3, 0 open unconfined sessions)"
    else
        echo "Overall Status: ATTENTION REQUIRED ($(join_comma_space "${issues[@]}"))"
        if [ -n "$session_summary" ]; then
            echo "  Fix open sessions: run 'evernode hosthardening close-sessions' (or '$0 close-sessions') or type 'exit' and log back in."
        fi
    fi
}

if [ "$ACTION" = "apply" ]; then
    if [ "$SUBFLAG" = "--close-sessions" ] || [ "$SUBFLAG" = "-f" ]; then
        apply_hardening 1
    else
        apply_hardening 0
    fi
elif [ "$ACTION" = "ensure" ]; then
    ensure_hardening
elif [ "$ACTION" = "close-sessions" ]; then
    close_unconfined_sessions 1
elif [ "$ACTION" = "remove" ]; then
    remove_hardening
elif [ "$ACTION" = "status" ]; then
    show_status
else
    echo "Usage: $0 [apply [--close-sessions]|ensure|close-sessions|status|remove]" >&2
    exit 1
fi
