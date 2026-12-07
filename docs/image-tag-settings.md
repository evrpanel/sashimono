# Sashimono Image-Tag Settings Syntax

Sashimono allows tenants to pass per-instance deployment settings directly inside the Docker image reference string (so standard Evernode deploys via CLI, SDKs, or Xaman memos work without changing the lease-acquire protocol).

All settings are parsed once by [`dependencies/user-install.sh`](../dependencies/user-install.sh) and stored in the root-owned `/etc/sashimono/users/<user>/container.cfg` alongside the stripped image (`image`, `source_image`, `image_version`, and `image_switches`).

---

## 1. General Format

Append `--<key>--<value>` pairs after the image tag (or directly after a tagless image name, which defaults to `:latest`):

```text
<image>[:<tag>]--<key1>--<value1>--<key2>--<value2>...
```

Examples:

```text
evernode/sashimono:hp.latest--peer--22861--user--26201--env--NODE_ENV-production
nginx--gptcp1--80--subdomain--myapp--ssl--true
ghcr.io/org/app:v2.1--seclevel--mid--sec--db_password--vol--data
```

- Only the actual Docker `<tag>` portion (before the first `--`) is subject to Docker's 128-character tag limit (`^[A-Za-z0-9_.-]{1,128}$`); the trailing `--key--value` settings string can be arbitrarily long.
- If a tag begins immediately with `--` (e.g. `myorg/app:--gptcp1--8080`), the tag defaults to `latest`.

---

## 2. Value Escape Sequences

Because Docker image strings disallow spaces, slashes, `$`, and `--` inside tag tokens, the following escape sequences are decoded inside value fields (`--env`, `--contract`, `--securityapi`, `--dev`, `--sec`, `--vol`):

| Encoded Sequence | Decoded Character | Notes |
|---|---|---|
| `...` | `$` | Literal dollar sign |
| `..` | `-` | Literal hyphen/dash (applied after `...`) |
| `___` | `/` | Path slash |
| `__` | ` ` (space) | Space separator |

Example: `--env--APP_URL-https:___example.com___api..v1` decodes to `APP_URL=https:/example.com/api-v1` (use `______` for `//`).

---

## 3. Supported Settings

### Networking & Ports
| Switch | Format / Values | Description |
|---|---|---|
| `--peer--<port>` | `1`–`65535` | Container internal HotPocket peer port (TCP & UDP) |
| `--user--<port>` | `1`–`65535` | Container internal HotPocket user port (TCP) |
| `--gptcp1--<port>` | `1`–`65535` | Container internal GP TCP port 1 (also NPMplus proxy target) |
| `--gptcp2--<port>` | `1`–`65535` | Container internal GP TCP port 2 |
| `--gpudp1--<port>` | `1`–`65535` | Container internal GP UDP port 1 |
| `--gpudp2--<port>` | `1`–`65535` | Container internal GP UDP port 2 |

Duplicate internal TCP or UDP ports fail installation with `INVALID_IMAGE_SETTINGS`.

### Custom Domain & Reverse Proxy (NPMplus Hosts)
| Switch | Format / Values | Description |
|---|---|---|
| `--domain--<fqdn>` | Valid FQDN | Custom domain (requires `INSTANCE_PUBKEY` in DNS TXT record) |
| `--subdomain--<label>` | Valid DNS label | Subdomain under the host's base domain |
| `--ssl--false` | `false` (default `true`) | Disable TLS certificate provisioning on NPMplus |
| `--proxyssl--false` | `false` (default `true`) | Forward proxy traffic to instance over `http` instead of `https` |
| `--dns--<mode>` | `dns` (default) / other | Control ACME DNS-01 fallback behavior |
| `--crowdsec--false` | `false` (default `true`) | Disable CrowdSec / AppSec exploit blocking on the proxy host |

### Runtime, Security & Swarm
| Switch | Format / Values | Description |
|---|---|---|
| `--swarm--false` | `false` (default Swarm on) | Run as a standalone Docker container instead of a Swarm service |
| `--readonly--true` | `true` (default `false`) | Mount container root filesystem read-only (`--read-only`) |
| `--contract--false` | `false`, `true` (default), or custom command | HotPocket `run /contract` is enabled by default (even with other `--` switches); pass `false` to use the Docker image's own default `ENTRYPOINT`/`CMD`, or pass a custom decoded command |
| `--seclevel--<level>` | `none`, `low`, `mid`, `high` | Set AuthZ & Swarm `--autolock` security level (replaces legacy `--sec--<level>`; `--security--<level>` is also accepted). Default auto-detects `mid` on evrPanel hosts or `low` on stock hosts; explicit `mid` / `high` require a working unlock API (`NO_SECURITY_API` if absent) |
| `--securityapi--<url>` | Public HTTPS FQDN URL | Custom Swarm auto-unlock public-key API endpoint (must resolve strictly to globally routable IPs; validated with TLS cert verification and pinned via `--resolve`) |

> **Host `NET_ADMIN` policy:** Docker Swarm containers do **not** receive `NET_ADMIN` by default. Hosts that wish to grant `NET_ADMIN` to Swarm instances must opt in via `docker.allow_net_admin: true` in `/etc/sashimono/sa.cfg` (or `evernode config instance netadmin true` — takes effect immediately for new instances without a reboot).

### Access & Lease Extension Delegation
| Switch | Format / Values | Description |
|---|---|---|
| `--access--<rAddress>` | Repeatable XRPL classic address | Grant an additional wallet panel/management access in `evernode_api` (does **not** grant lease-extension permission on its own) |
| `--extend--all` | `all` | Allow any wallet to pay EVR to extend this instance's lease (`terminateLease` always remains owner-only) |
| `--extend--<rAddress>` | Repeatable XRPL classic address | Allow the specified wallet(s), in addition to the URIToken owner, to extend this instance's lease |
| `--extend--access` | `access` | Link all wallets listed via `--access--<rAddress>` into the lease-extension allowlist (may be combined with `--extend--<rAddress>`) |

> By default (no `--extend--` switch), only the URIToken owner can extend the lease. Lease termination (`terminateLease`) always requires URIToken ownership.

### Repeatable Settings (Numbers Optional)
All four repeatable switches accept either the bare name (recommended) or an optional numeric suffix for backwards compatibility:

| Switch | Legacy Form | Value Format | Description |
|---|---|---|---|
| `--env--<KEY>-<VALUE>` | `--env1--...`, `--env2--...` | `KEY` matching `^[A-Za-z_][A-Za-z0-9_]*$`, `-`, encoded value | Add an environment variable to `/etc/sashimono/users/<user>/env.vars` |
| `--sec--<name>` | `--sec1--...`, `--sec2--...` | `^[a-zA-Z0-9._-]{1,64}$` | Create and mount a placeholder Docker Swarm secret (default secrets: `user`, `pass`, `url`, `key`) |
| `--vol--<path>` | `--vol1--...`, `--vol2--...` | Relative path (`^[a-zA-Z0-9._/-]{1,64}$`, no `..`, not `home`/`contract`) | Mount a named Docker volume at `/<path>` |
| `--dev--<device>` | `--dev1--...`, `--dev2--...` | Device name under `/dev/` | Pass device into standalone container (`--swarm--false` only) |

> **Deprecation note for `--sec`:** Bare `--sec--none`, `--sec--low`, `--sec--mid`, and `--sec--high` are still recognized as legacy security levels during transition, with a deprecation log pointing to `--seclevel--<level>`. Any other `--sec--<name>` value is treated as a Docker Swarm secret name.

---

## 4. Reserved Environment Variables

The following environment variables are managed exclusively by the host and written into `env.vars`. Any tenant `--env` / `--envN` setting that attempts to define or override a reserved key (or uses an invalid key name) is **rejected before user creation** with `INVALID_ENV_SETTING` (`invalid_env_setting`):

- `IMAGE_DIGEST`
- `HOST_DOMAIN_ADDRESS`
- `XAHAU_NODE`
- `CUSTOM_DOMAIN_ADDRESS`
- `INSTANCE_PUBKEY`
- `RAM_QUOTA`, `RAM_QUOTA_BYTES`
- `DISK_QUOTA`, `DISK_QUOTA_BYTES`, `DISK_USED`, `DISK_USED_BYTES`, `DISK_FREE`, `DISK_FREE_BYTES`
- `EXTERNAL_PEER_PORT`, `INTERNAL_PEER_PORT`
- `EXTERNAL_USER_PORT`, `INTERNAL_USER_PORT`
- `EXTERNAL_GPTCP1_PORT`, `INTERNAL_GPTCP1_PORT`
- `EXTERNAL_GPUDP1_PORT`, `INTERNAL_GPUDP1_PORT`
- `EXTERNAL_GPTCP2_PORT`, `INTERNAL_GPTCP2_PORT`
- `EXTERNAL_GPUDP2_PORT`, `INTERNAL_GPUDP2_PORT`
- `PROXY_BLOCK_EXPLOITS`
- `INTERNAL_SECURITY_LEVEL`
- `INTERNAL_SWARMUNLOCK_API`

As defense in depth, tenant environment variables are also written *before* the host-managed block in `env.vars` so Docker's `--env-file` always gives host values final precedence.

---

See also [`docs/host-hardening.md`](host-hardening.md) for host-level AppArmor confinement, Yama `ptrace` locking, session enforcement, and Integrity Check profile verification.
