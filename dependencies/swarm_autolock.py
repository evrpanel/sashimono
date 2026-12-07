#!/usr/bin/env python3
# Hardened Docker Swarm --autolock key capture & encryption (mlockall + PR_SET_DUMPABLE=0).
# Usage: swarm_autolock.py <instance_pub_hex> <api_enabled> <api_pubkey_pem> <api_url> <api_container> <cert_dir> <docker_bin> <user_dir>
version=3.1

import base64
import ctypes
import os
import re
import subprocess
import sys
from nacl.bindings import crypto_sign_ed25519_pk_to_curve25519, crypto_box_seal

if len(sys.argv) < 9:
    print("Usage: swarm_autolock.py <instance_pub_hex> <api_enabled> <api_pubkey_pem> <api_url> <api_container> <cert_dir> <docker_bin> <user_dir>", file=sys.stderr)
    sys.exit(1)

instance_pub_hex, api_enabled, api_pubkey_pem, api_url, api_container, cert_dir, docker_bin, user_dir = sys.argv[1:9]
log_path = f"{user_dir}/.local/lib/docker/plugins/authz/authz.log"


def log(msg):
    print(msg, file=sys.stderr)
    with open(log_path, "a") as lf:
        lf.write(msg + "\n")


def zero(ba):
    ctypes.memset((ctypes.c_char * len(ba)).from_buffer(ba), 0, len(ba))


def security_precheck(libc):
    try:
        with open("/proc/self/status") as sf:
            status = sf.read()
        tracer_pid = next((line.split(":")[1].strip() for line in status.splitlines() if line.startswith("TracerPid:")), "0")
        if tracer_pid != "0":
            log(f"❌ [SECURITY] process is being traced (TracerPid={tracer_pid}); aborting")
            return False
    except Exception as e:
        log(f"❌ [SECURITY] could not read /proc/self/status: {e}")
        return False

    if os.environ.get("LD_PRELOAD"):
        log(f"❌ [SECURITY] LD_PRELOAD is set ({os.environ['LD_PRELOAD']}); aborting")
        return False

    if os.path.exists("/etc/ld.so.preload") and os.path.getsize("/etc/ld.so.preload") > 0:
        log("❌ [SECURITY] /etc/ld.so.preload is non-empty; aborting")
        return False

    dumpable = libc.prctl(3, 0, 0, 0, 0)
    if dumpable != 0:
        log(f"❌ [SECURITY] process is still dumpable (prctl returned {dumpable}); aborting")
        return False

    return True


def main():
    libc = ctypes.CDLL("libc.so.6")
    libc.mlockall(3)
    if libc.prctl(4, 0, 0, 0, 0) != 0:
        log("❌ [SECURITY] failed to set PR_SET_DUMPABLE")
        sys.exit(1)
    if not security_precheck(libc):
        log("❌ [SECURITY] failed security pre-checks")
        sys.exit(1)

    try:
        docker_init = bytearray(subprocess.run([f"{docker_bin}/docker", "swarm", "init", "--autolock"], capture_output=True).stdout)
    except Exception:
        log("❌ [ERROR] failed to execute docker swarm init.")
        sys.exit(1)

    match = re.search(rb'(SWMKEY-1-\S+)', docker_init)
    if not match:
        log("❌ [ERROR] could not parse swarm key")
        sys.exit(1)

    swm_key = bytearray(match.group(1))
    zero(docker_init)
    del docker_init, match

    try:
        if len(instance_pub_hex) == 64:
            ct = crypto_box_seal(bytes(swm_key), crypto_sign_ed25519_pk_to_curve25519(bytes.fromhex(instance_pub_hex)))
            with open(f"{cert_dir}/swmkey_instanceKey.txt", "w") as kf:
                kf.write(base64.b64encode(ct).decode())
            log("✅ [INFO] swarm key encrypted with instance public key, ready for manual unlock.")
        else:
            log(f"❌ [ERROR] invalid instance_pub_hex length ({len(instance_pub_hex)})")
    except Exception:
        log("❌ [ERROR] instance key encryption failed.")

    if api_enabled == "true":
        try:
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import padding
            ct2 = serialization.load_pem_public_key(api_pubkey_pem.encode()).encrypt(
                bytes(swm_key),
                padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None),
            )
            with open(f"{cert_dir}/swmkey_apiKey.txt", "w") as f1:
                f1.write(base64.b64encode(ct2).decode())
            with open(f"{cert_dir}/swmkey_apiAddress.txt", "w") as f2:
                f2.write(api_url)
            with open(f"{cert_dir}/swmkey_apiContainer.txt", "w") as f3:
                f3.write(api_container)
            log(f"✅ [INFO] swarm key encrypted with API public key from {api_url}, ready to auto unlock.")
        except Exception:
            log("❌ [ERROR] API key encryption failed.")
    zero(swm_key)


if __name__ == "__main__":
    main()
