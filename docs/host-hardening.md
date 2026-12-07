# Sashimono Host Hardening & Verification

Sashimono ships an automatic host-level OS hardening helper ([`dependencies/host-hardening.sh`](../dependencies/host-hardening.sh)) installed to `/usr/bin/sashimono/host-hardening.sh` and applied automatically on fresh installations and upgrades by [`installer/sashimono-install.sh`](../installer/sashimono-install.sh).

It complements per-instance rootless Docker isolation, nftables firewalling (`user-firewall.sh`), the Docker AuthZ command firewall (`authz.py`), and client-side encrypted Docker Swarm secrets (`/run/secrets/*`) with kernel-enforced confinement on the host itself—and binds live hardening telemetry plus profile SHA-256 hashes into the host's RSA-PSS signed Integrity Checks.

Both **Ubuntu 24.04** (AppArmor 4.0 `abi <abi/4.0>`) and **Ubuntu 20.04** (legacy AppArmor 2.13) are supported automatically, with **no reboot required** to enforce.

---

## 1. Protection Layers

### 1.1 AppArmor API Confinement (`sashimono-evernode-api`)
- Installed at `/etc/apparmor.d/sashimono-evernode-api` and attached to `pm2-root.service` and `evernode-api.service` via systemd drop-ins (`/etc/systemd/system/<unit>.d/sashimono-apparmor.conf`).
- **Explicitly denies:**
  - Cross-process namespace/memory inspection (`@{PROC}/[0-9]*/root/**`, `@{PROC}/[0-9]*/mem`, `@{PROC}/[0-9]*/environ`)
  - Container secret paths and Swarm storage (`/run/secrets/**`, `/home/sashi*/.local/share/docker/swarm/raft/**`, `overlay2/**`, `fuse-overlayfs/**`, `vfs/**`)
  - `capability sys_ptrace` and `ptrace (read, trace)` against `docker-default` and `unconfined` peers
  - Namespace/debugging/AppArmor-tampering tools (`nsenter`, `gdb`, `gcore`, `strace`, `aa-teardown`, `aa-disable`, `aa-complain`, `apparmor_parser`)
  - Raw kernel memory and AppArmor policy writes (`/proc/kcore`, `/dev/mem`, `/dev/kmem`, `/sys/kernel/security/apparmor/**`, `/etc/apparmor.d/**`)
- **Why `flags=(attach_disconnected)` is used:** Rootless Docker runs `dockerd` inside a `rootlesskit` child mount namespace, so connecting to `/run/user/<uid>/docker.sock` resolves as a namespace-disconnected path (`run/.ro.../user/<uid>/docker.sock`). `attach_disconnected` keeps rootless Docker CLI operations (Docker logs, secret rotation, Swarm unlock) working while `/proc/<pid>/root/**`, `/run/secrets/**`, `sys_ptrace`, and `ptrace (read)` remain explicitly denied.

### 1.2 AppArmor SSH & Console Guard (`sashimono-ssh-guard`)
- Installed at `/etc/apparmor.d/sashimono-ssh-guard` and attached to **`/{usr/sbin/sshd,usr/bin/login,bin/login}`** — confining **both** SSH logins and local / hypervisor TTY consoles (such as Proxmox noVNC / xterm.js).
- Uses **`ix`** (inherit confinement) rather than `pix`, preventing child binaries from escaping into Ubuntu 24.04 `unconfined` profiles.
- Allows routine host administration (`apt`, `systemctl`, `evernode update`, `sashi logs`, `certbot`, uninstall) while denying casual/accidental root snooping of `/proc/<pid>/root/**`, `/proc/<pid>/mem`, `/proc/<pid>/environ`, `/run/secrets/**`, Swarm Raft WAL/snapshots, `nsenter`, `gdb`, `gcore`, `strace`, `/proc/kcore`, `/dev/mem`, and `/dev/kmem`.

### 1.3 Irreversible Yama `ptrace` Lock (Persisted & Self-Healing Before Unlock)
- Persists `kernel.yama.ptrace_scope = 3` in `/etc/sysctl.d/99-sashimono-hardening.conf` and applies it immediately via `sysctl`.
- Once set to `3`, the Linux kernel blocks `ptrace` attachment across **all** processes (including `root`) — **not even `root` can lower it while the host is running**; only a full system reboot resets the kernel setting.
- On a **normal reboot**, `/etc/sysctl.d/99-sashimono-hardening.conf` and `/etc/apparmor.d/sashimono-*` automatically re-apply at boot.
- Before unlocking any Swarm `--autolock` container (`--seclevel--mid` / `--seclevel--high`), Docker's inline `ExecStartPost` unlock check and `/api-swarmunlock` verify confinement (`AppArmor` + `ptrace_scope = 3` + enforced profiles) and attempt an inline repair (`host-hardening.sh ensure`) if anything drifted or was deleted. If the host remains unconfined (e.g. booted with `apparmor=0`), **Docker Swarm stays locked** (containers stopped, RAM cleared, `/run/secrets/*` encrypted on disk) and both `--seclevel--mid` auto-unlock and `--seclevel--high` HashCheck refuse to unlock it.

### 1.4 API File Permissions
- Locks `/home/evrpanel/evernode_api.js` and legacy `/home/evrpanel/evernode_api.db` (if present) to `0600 root:root` so unprivileged `sashi*` users cannot read them.

### 1.5 Optional Hardware TEE Detection & Attestation
- When `evernode_api` runs on Confidential Compute hardware (AMD SEV-SNP or Intel TDX), it passively detects Linux `configfs-tsm` (`/sys/kernel/config/tsm/report`) and guest devices (`/dev/sev-guest`, `/dev/tdx_guest`), reporting `tee.type` and attaching a hardware-signed attestation quote (`teeAttestation.quote` binding `SHA-512` of the integrity payload into `REPORT_DATA`) to every Integrity Check.
- On standard VPS/dedicated servers without Confidential Compute silicon, `teeType` is `"none"`, which is normal.

---

## 2. CLI Commands & Session Management

Run as `root` via the `evernode hosthardening` CLI (or directly via `/usr/bin/sashimono/host-hardening.sh`):

| Command | Behavior |
|---|---|
| `evernode hosthardening status` | Reports AppArmor status, loaded profiles, API unit confinement, Yama `ptrace_scope`, current shell context, exact open unconfined SSH/TTY counts (`X open ssh, Y open tty` with PIDs & devices), profile SHA-256 hashes, API file perms, and a clear `Overall Status: OK` or `ATTENTION REQUIRED` verdict. |
| `evernode hosthardening apply` | Applies Yama sysctl, API file perms, and both AppArmor profiles; confines `pm2-root`/`evernode-api` and `sshd`; auto-closes any **other** stale/background unconfined SSH or TTY sessions while leaving the caller's own active shell alive (safe during `evernode update`). |
| `evernode hosthardening ensure` | Fast idempotent repair check (also triggered inline before `--seclevel--mid` Swarm unlock if drift is detected): no-ops when already enforced, or automatically regenerates and re-enforces any deleted/altered AppArmor profile, drop-in, or sysctl. |
| `evernode hosthardening close-sessions` | Force-closes **all** open unconfined SSH and TTY sessions, including the caller's own unconfined shell (after a clean 2-second grace delay so output prints before dropping back to the `login:` prompt). |
| `evernode hosthardening apply --close-sessions` | Runs `apply` and then force-closes all open unconfined sessions including the caller's current shell (alias: `-f`). |
| `evernode hosthardening remove` | Prompts for confirmation, then unloads and deletes the Sashimono AppArmor profiles, removes systemd drop-ins and `/etc/sysctl.d/99-sashimono-hardening.conf`, and restarts affected services (`ptrace_scope` resets on next reboot). |

### Important Note About Already-Open SSH / Proxmox Console Shells
- Shells opened **before** `host-hardening.sh apply` inherit the `unconfined` context they started with.
- Simply closing a Proxmox noVNC/xterm.js browser tab does **not** log out the underlying `tty1` shell—you must type **`exit`** at the shell prompt (or run `host-hardening.sh close-sessions`) and log back in so `/bin/login` transitions into `sashimono-ssh-guard (enforce)`.
- While any pre-hardening unconfined SSH or TTY login shell remains open, both `host-hardening.sh status` and the live `/api` endpoint truthfully report it (`unconfinedAdminSessions > 0`, `sshDaemonConfined: false`) rather than claiming full enforcement.

---

## 3. Cryptographic Integrity Telemetry & Verified Profile Hashes

`evernode_api` binds live `hostHardening` telemetry directly inside its RSA-PSS signed Integrity Check payload (verified automatically by `evernode.app` and host landing pages before sending encrypted secrets or unlocking Docker Swarm):

```json
"hostHardening": {
  "apparmorEnabled": true,
  "apiProfile": "sashimono-evernode-api (enforce)",
  "apiConfined": true,
  "sshGuardLoaded": true,
  "sshDaemonConfined": true,
  "unconfinedAdminSessions": 0,
  "ptraceScope": 3,
  "ptraceLocked": true,
  "apiProfileHash": "1d27f157e9c4392d01b7be53d2cebb0284ee150713c35c9da6a2de09cce98abd",
  "sshProfileHash": "18f86ef8bb923cb2d5fdf2d1ab474fcd39cdece960d5cb9c635708199753d0a2",
  "teeType": "none"
}
```

### Known-Good Profile SHA-256 Hashes (`version=3.1`)

Clients compare `apiProfileHash` and `sshProfileHash` against verified hashes so editing either AppArmor profile fails the Integrity Check immediately:

| Profile | Target OS / AppArmor ABI | SHA-256 |
|---|---|---|
| `sashimono-evernode-api` | Ubuntu 24.04 (`abi <abi/4.0>`) | `1d27f157e9c4392d01b7be53d2cebb0284ee150713c35c9da6a2de09cce98abd` |
| `sashimono-evernode-api` | Ubuntu 20.04 (legacy 2.13) | `5927e72241850528194827689f159e05e6f6ef581dd6553a95677dce48b21365` |
| `sashimono-ssh-guard` | Ubuntu 24.04 (`abi <abi/4.0>`) | `18f86ef8bb923cb2d5fdf2d1ab474fcd39cdece960d5cb9c635708199753d0a2` |
| `sashimono-ssh-guard` | Ubuntu 20.04 (legacy 2.13) | `491b67f087b3e51a1fc5db39be4ccd606eb49070dfbddc6a665ad496454c6c29` |

---

## 4. Threat Model & Honest Security Boundaries

| Layer | Protects Against | Limitation |
|---|---|---|
| **Software Hardening (`AppArmor + Yama` + AuthZ + Swarm `--seclevel--mid`/`high`)** | Compromised `evernode_api` or `sshd` processes, accidental operator leaks, casual SSH/console snooping of `/proc/<pid>/root`, `/run/secrets/*`, process memory, and offline disk/backup theft. Any tampering with AppArmor profiles, `authz.py`, `user-install.sh`, or `evernode_api.js` breaks signed Integrity Checks. | On non-TEE servers (`teeType: "none"`), a determined bare-metal/hypervisor owner with physical or console root access can still unload AppArmor or reboot with `apparmor=0` (though doing so is immediately detectable via Integrity Checks before any new secret submission or `--seclevel--high` unlock). |
| **Hardware TEE (`AMD SEV-SNP` / `Intel TDX`) + `--seclevel--high`** | All of the above **plus** adversarial bare-metal / hypervisor / cloud host owners attempting live RAM or kernel inspection, backed by hardware-signed `configfs-tsm` attestation quotes. | Requires Confidential Compute CPU/VM hardware support (`teeType != "none"`). |

See also [`docs/image-tag-settings.md`](image-tag-settings.md) for `--seclevel--<none|low|mid|high>`, `--sec--<name>`, and `--securityapi--<url>` deployment flags.

---

## 5. Quick Verification & Troubleshooting

```bash
# 1. Inspect full hardening status & open unconfined sessions
/usr/bin/sashimono/host-hardening.sh status

# 2. Force-close any lingering unconfined SSH/Proxmox console shells (2s grace delay)
/usr/bin/sashimono/host-hardening.sh close-sessions

# 3. After logging back in, confirm your shell is confined
cat /proc/self/attr/current
# Expected: sashimono-ssh-guard (enforce)

# 4. Confirm direct container secret snooping is blocked by the kernel
cat /proc/<container_pid>/root/run/secrets/user
# Expected: cat: /proc/<container_pid>/root/run/secrets/user: Permission denied

# 5. Inspect recent kernel AppArmor denials if debugging a service
dmesg | grep -i 'apparmor="DENIED"' | tail -n 10
```
