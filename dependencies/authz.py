#!/usr/bin/env python3
# Sashimono Docker AuthZ plugin (1-shot create/swarm locks + service update spec-diff validator).
# Usage: authz.py <socket_path> <docker_sock>
version=3.1

import base64
import datetime
import json
import os
import sys
import threading
from socket import socket, AF_UNIX, SOCK_STREAM
from socketserver import ThreadingMixIn, UnixStreamServer
from http.server import BaseHTTPRequestHandler
from http.client import HTTPConnection

if len(sys.argv) != 3 or not sys.argv[1] or not sys.argv[2]:
    print("Usage: authz.py <socket_path> <docker_sock>", file=sys.stderr)
    sys.exit(1)

SOCKET_PATH = sys.argv[1]
DOCKER_SOCK = sys.argv[2]
count_lock = threading.Lock()
container_create_count = 0
service_create_count = 0
swarm_init_count = 0
swarm_unlockkey_count = 0
swarm_read_count = 0
swarm_unlock_count = 0

if os.path.exists(SOCKET_PATH):
    os.remove(SOCKET_PATH)


class ThreadedUnixStreamServer(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True


class AuthZHandler(BaseHTTPRequestHandler):
    def address_string(self):
        return "local"

    def log_message(self, f, *a):
        pass

    @staticmethod
    def _docker_get(path):
        conn = None
        try:
            conn = HTTPConnection('localhost')
            conn.sock = socket(AF_UNIX, SOCK_STREAM)
            conn.sock.settimeout(5)
            conn.sock.connect(DOCKER_SOCK)
            conn.request('GET', path)
            resp = conn.getresponse()
            raw = resp.read().decode()
            return resp.status, json.loads(raw) if resp.status == 200 and raw else None
        except Exception as e:
            print(f"[conn failed] {path} {type(e).__name__}: {e}", flush=True)
            return 0, None
        finally:
            if conn:
                try:
                    conn.close()
                except Exception:
                    pass

    @staticmethod
    def _norm_image_repo(img):
        if not isinstance(img, str):
            return ''
        s = img.strip()
        if '@' in s:
            s = s.split('@', 1)[0]
        last_slash = s.rfind('/')
        last_colon = s.rfind(':')
        if last_colon > last_slash:
            s = s[:last_colon]
        for prefix in ('index.docker.io/', 'docker.io/', 'library/'):
            if s.startswith(prefix):
                s = s[len(prefix):]
        return s.lower()

    @staticmethod
    def _norm_spec_val(v):
        if v is None or v == [] or v == {}:
            return None
        return v

    @classmethod
    def validate_service_update(cls, svc_id, req_body_b64):
        # Fail closed if RequestBody is absent/invalid or live service cannot be inspected
        if not svc_id or not req_body_b64:
            return False, 'missing service id or RequestBody'
        try:
            raw_bytes = base64.b64decode(req_body_b64)
            new_spec = json.loads(raw_bytes.decode('utf-8'))
            if not isinstance(new_spec, dict):
                return False, 'RequestBody is not a JSON object'
        except Exception as e:
            return False, f'invalid RequestBody: {type(e).__name__}'

        status, cur_obj = cls._docker_get(f'/services/{svc_id}')
        if status != 200 or not isinstance(cur_obj, dict):
            return False, f'cannot inspect current service ({status})'
        cur_spec = cur_obj.get('Spec') or {}
        cur_tt = cur_spec.get('TaskTemplate') or {}
        new_tt = new_spec.get('TaskTemplate') or {}
        cur_cs = cur_tt.get('ContainerSpec') or {}
        new_cs = new_tt.get('ContainerSpec') or {}

        # Only allow image digest/tag updates within the exact same image repository
        cur_repo = cls._norm_image_repo(cur_cs.get('Image', ''))
        new_repo = cls._norm_image_repo(new_cs.get('Image', ''))
        if not cur_repo or cur_repo != new_repo:
            return False, f'image repo change blocked ({cur_repo} -> {new_repo})'

        # Restrict replica scaling strictly to 0 or 1 (for sagent start/stop; prevents spawning extra replicas)
        new_mode = new_spec.get('Mode') or {}
        if 'Global' in new_mode or 'GlobalJob' in new_mode or 'ReplicatedJob' in new_mode:
            return False, 'unsupported service mode change blocked'
        rep_cfg = new_mode.get('Replicated')
        if isinstance(rep_cfg, dict) and 'Replicas' in rep_cfg:
            replicas = rep_cfg.get('Replicas')
            if not isinstance(replicas, int) or isinstance(replicas, bool) or replicas < 0 or replicas > 1:
                return False, f'Mode.Replicated.Replicas out of bounds ({replicas})'

        # Block changing command/entrypoint/args/env/mounts/user/privileges/caps/hosts/configs/etc.
        immutable_cs_fields = (
            'Command', 'Args', 'Env', 'Dir', 'User', 'Groups', 'Privileges',
            'Mounts', 'Configs', 'Hosts', 'DNSConfig', 'Healthcheck',
            'CapabilityAdd', 'CapabilityDrop', 'Sysctls', 'Isolation', 'Ulimits'
        )
        for field in immutable_cs_fields:
            if cls._norm_spec_val(cur_cs.get(field)) != cls._norm_spec_val(new_cs.get(field)):
                return False, f'ContainerSpec.{field} modification blocked'

        for bool_field in ('TTY', 'OpenStdin', 'ReadOnly', 'Init'):
            if bool(cur_cs.get(bool_field, False)) != bool(new_cs.get(bool_field, False)):
                return False, f'ContainerSpec.{bool_field} modification blocked'

        # Validate secret target filenames (no path traversal)
        for sec in (new_cs.get('Secrets') or []):
            if not isinstance(sec, dict):
                return False, 'invalid secret entry'
            fname = ((sec.get('File') or {}).get('Name') or '')
            if not fname or '/' in fname or '..' in fname:
                return False, f'invalid secret target filename ({fname})'

        # Block TaskTemplate network/placement/logdriver tampering and port exposure changes
        for tt_field in ('Networks', 'Placement', 'LogDriver'):
            if cls._norm_spec_val(cur_tt.get(tt_field)) != cls._norm_spec_val(new_tt.get(tt_field)):
                return False, f'TaskTemplate.{tt_field} modification blocked'

        cur_ports = cls._norm_spec_val((cur_spec.get('EndpointSpec') or {}).get('Ports'))
        new_ports = cls._norm_spec_val((new_spec.get('EndpointSpec') or {}).get('Ports'))
        if cur_ports != new_ports:
            return False, 'EndpointSpec.Ports modification blocked'

        return True, 'allowed (secrets/image-digest/force-update/scale-0-1 only)'

    @classmethod
    def get_docker_state(cls):
        # Always called OUTSIDE count_lock (GET /info and GET /services loop back through AuthZReq)
        status, info = cls._docker_get('/info')
        if status != 200 or not isinstance(info, dict):
            return None
        containers = info.get('Containers', -1)
        swarm_state = (info.get('Swarm') or {}).get('LocalNodeState', '')
        if swarm_state == 'active':
            svc_status, svcs = cls._docker_get('/services')
            services = len(svcs) if svc_status == 200 and isinstance(svcs, list) else -1
        elif swarm_state == 'inactive':
            services = 0
        else:
            # 'locked' or transitional: fail closed so no new creates can slip in across restarts
            services = -1
        return {'containers': containers, 'swarm_state': swarm_state, 'services': services}

    def do_POST(self):
        global container_create_count, service_create_count, swarm_init_count, swarm_unlockkey_count, swarm_read_count, swarm_unlock_count
        ts = datetime.datetime.now().isoformat()
        if self.path == '/Plugin.Activate':
            print(f"🟢 [ALLOW] [{ts}] [PLUGIN] Active checkup", flush=True)
            return self._json(200, {"Implements": ["authz"]})
        if self.path == '/AuthZPlugin.AuthZRes':
            return self._json(200, {"Allow": True})
        if self.path != '/AuthZPlugin.AuthZReq':
            self.send_response(404)
            self.end_headers()
            return

        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length)) if length else {}
        m = body.get('RequestMethod', '')
        u = body.get('RequestUri', '')
        u_path = u.split('?', 1)[0]

        # 1. One-shot container creation lock (standalone mode only; restart-proof via Docker /info state)
        if m == 'POST' and '/containers/create' in u_path:
            state = self.get_docker_state()
            with count_lock:
                allow = (
                    container_create_count < 1
                    and state is not None
                    and state['containers'] == 0
                    and state['swarm_state'] == 'inactive'
                )
                if allow:
                    container_create_count += 1
                    cur = container_create_count
            if allow:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Container Create {cur} of 1] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Container Create Blocked: count={container_create_count}, state={state}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 2. One-shot service creation lock (1st-boot sagent service only; restart-proof via /services count)
        if m == 'POST' and '/services/create' in u_path:
            state = self.get_docker_state()
            with count_lock:
                allow = (
                    service_create_count < 1
                    and state is not None
                    and state['swarm_state'] == 'active'
                    and state['services'] == 0
                )
                if allow:
                    service_create_count += 1
                    cur = service_create_count
            if allow:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Service Create {cur} of 1] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Service Create Blocked: count={service_create_count}, state={state}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 2b. Service update guard: allow only secret rotation, same-repo image update, force-restart, and 0/1 scaling
        if m == 'POST' and '/services/' in u_path and u_path.endswith('/update'):
            svc_part = u_path.split('/services/', 1)[1]
            svc_id = svc_part[:-len('/update')].strip('/')
            ok, reason = self.validate_service_update(svc_id, body.get('RequestBody', ''))
            if ok:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Service Update Verified: {reason}] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Service Update Blocked: {reason}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 3. Swarm lifecycle controls (init & unlockkey strictly 1-shot during initial boot; unlock allowed on reboot)
        if '/swarm' in u_path:
            if m == 'POST' and u_path.endswith('/swarm/init'):
                state = self.get_docker_state()
                with count_lock:
                    allow = (swarm_init_count < 1 and state is not None and state['swarm_state'] == 'inactive')
                    if allow:
                        swarm_init_count += 1
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Init 1 of 1] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm Init Blocked: count={swarm_init_count}, state={state}] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'GET' and u_path.endswith('/swarm/unlockkey'):
                # Only allowed ONCE immediately after swarm init before the service exists (never after reboot)
                state = self.get_docker_state()
                with count_lock:
                    allow = (
                        swarm_init_count == 1
                        and swarm_unlockkey_count < 1
                        and state is not None
                        and state['swarm_state'] == 'active'
                        and state['services'] == 0
                    )
                    if allow:
                        swarm_unlockkey_count += 1
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm UnlockKey 1 of 1] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm UnlockKey Blocked: init={swarm_init_count}, reads={swarm_unlockkey_count}, state={state}] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'POST' and u_path.endswith('/swarm/unlock'):
                with count_lock:
                    allow = swarm_unlock_count < 5
                    if allow:
                        swarm_unlock_count += 1
                        cur = swarm_unlock_count
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Unlock {cur} of 5] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm Unlock Limit Reached] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'GET' and u_path.endswith('/swarm'):
                with count_lock:
                    allow = swarm_read_count < 3
                    if allow:
                        swarm_read_count += 1
                        cur = swarm_read_count
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Read {cur} of 3] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})

            print(f"❌ [DENY] [{ts}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 4. Block destructive service removal (prevents resetting service count to 0) + container inspection escapes
        deny = (
            (m == 'DELETE' and '/services/' in u_path)
            or any(x in u_path for x in ['/exec', '/attach', '/archive', '/commit', '/services/create', '/containers/create'])
        )

        print(f"{'❌ [DENY]' if deny else '🟢 [ALLOW]'} [{ts}] {m} {u}", flush=True)
        return self._json(200, {"Allow": not deny, "Msg": "permission denied" if deny else None})

    def _json(self, code, data):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())


if __name__ == '__main__':
    server = ThreadedUnixStreamServer(SOCKET_PATH, AuthZHandler)
    os.chmod(SOCKET_PATH, 0o666)
    print(f"✅ [{datetime.datetime.now().isoformat()}] AuthZ plugin v{version} running (listening on {SOCKET_PATH})", flush=True)
    server.serve_forever()
