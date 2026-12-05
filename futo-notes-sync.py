#!/usr/bin/env python3
"""
Futo Notes sync + decrypt + write helper for the Omarchy plugin.

Reads a JSON request from stdin (one line only):
    {"serverUrl": "https://notes.example.com", "password": "..."}              # sync (read)
    {"serverUrl": "...", "password": "...", "action": "test"}                  # read-only probe (no session persisted)
    {"serverUrl": "...", "password": "...", "action": "create", "path": "...", "content": "..."}
    {"serverUrl": "...", "password": "...", "action": "update", "id": "...", "version": "3", "path": "...", "content": "..."}
    {"serverUrl": "...", "password": "...", "action": "delete", "id": "...", "version": "4"}
    {"serverUrl": "...", "action": "keyring-check"}                            # is a password stored?
    {"action": "logout"}                                                       # bump generation + drop session

Writes a JSON response to stdout:
    {"ok": true, "notes": [...]}
    {"ok": true, "object": {...}}
    {"ok": false, "error": "..."}

Uses the Futo Notes E2EE format documented at
https://notes.futo.tech/docs/encryption/
and the sync server API at
https://notes.futo.tech/docs/sync-api/
"""

import hashlib
import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time
import uuid
import urllib.error
import urllib.parse
import urllib.request

try:
    from cryptography.exceptions import InvalidTag
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:
    print(json.dumps({
        "ok": False,
        "error": "Python 'cryptography' package is required. "
                 "Install it with your system package manager (python-cryptography)."
    }))
    sys.exit(0)


# --------------------------------------------------------------------------
# Keyring (libsecret via secret-tool)
# --------------------------------------------------------------------------

KEYRING_SERVICE = "futo-notes"


def keyring_store(server_url, password):
    try:
        subprocess.run(
            ["secret-tool", "store", "--label", "Futo Notes sync password",
             "service", KEYRING_SERVICE, "account", server_url],
            input=password, text=True, check=True,
            timeout=10,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        return True
    except Exception:
        return False


def keyring_lookup(server_url):
    try:
        r = subprocess.run(
            ["secret-tool", "lookup", "service", KEYRING_SERVICE, "account", server_url],
            capture_output=True, text=True,
        )
        if r.returncode == 0:
            return r.stdout.rstrip("\n")
    except Exception:
        pass
    return ""


def keyring_clear():
    """Remove every stored password for this service and confirm it is gone.

    `secret-tool clear` only removes unlocked items, so a locked matching item
    can leave the password behind without surfacing an error. After clearing,
    search for any remaining item and treat a non-empty result as failure.
    """
    try:
        subprocess.run(
            ["secret-tool", "clear", "service", KEYRING_SERVICE],
            timeout=10, capture_output=True, text=True,
        )
    except Exception:
        return False
    try:
        s = subprocess.run(
            ["secret-tool", "search", "service", KEYRING_SERVICE],
            timeout=10, capture_output=True, text=True,
        )
    except Exception:
        return False
    # A remaining item (even a locked one, whose attributes are still listed)
    # means the password is not gone.
    if (s.stdout or "").strip() != "":
        return False
    # If the search itself errored we cannot confirm absence; fail closed.
    if s.returncode != 0 and (s.stderr or "").strip() != "":
        return False
    return True


# --------------------------------------------------------------------------
# Session cache
#
# Signing in is rate limited (10 attempts per minute), and the panel runs the
# helper once per action, so caching the session token keeps normal use — a
# refresh plus a few checkbox toggles — well below the limit.
# --------------------------------------------------------------------------

STATE_DIR = os.path.join(os.path.expanduser("~"), ".local", "state",
                         "omarchy", "settings")
SESSION_FILE = os.path.join(STATE_DIR, "futo-notes-session.json")
# A persisted generation counter. Logout bumps it; the helper only persists a
# session if the generation it saw at startup is still current, so an in-flight
# login cannot write a token after logout.
SESSION_EPOCH_FILE = os.path.join(STATE_DIR, "futo-notes-epoch")

# Captured once per helper run, before any session write could happen.
_START_EPOCH = 0

# How long a helper may wait for the interprocess session lock before giving
# up. A stuck peer must not block logout indefinitely.
SESSION_LOCK_TIMEOUT = 10.0


def read_epoch():
    # The epoch file is a small local integer. Refuse to read anything that is
    # not a regular, reasonably sized file, so a malformed state path (a FIFO,
    # a directory, a giant file) cannot block or over-read the helper.
    try:
        if not os.path.isfile(SESSION_EPOCH_FILE):
            return 0
        if os.path.getsize(SESSION_EPOCH_FILE) > 32:
            return 0
        with open(SESSION_EPOCH_FILE, "r", encoding="utf-8") as f:
            return int(f.read(32).strip())
    except Exception:
        return 0


def _session_lock(timeout=SESSION_LOCK_TIMEOUT):
    """Acquire an exclusive interprocess lock guarding session state.

    Both a login's token write and logout's generation bump + token removal
    run under this lock, so the epoch check and token replacement cannot be
    split by a logout in between. Waits at most `timeout` seconds and raises
    TimeoutError so a stuck peer cannot block logout forever.
    """
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    lock_path = os.path.join(STATE_DIR, "futo-notes-session.lock")
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except OSError:
            if time.monotonic() >= deadline:
                os.close(fd)
                raise TimeoutError("session lock timeout")
            time.sleep(0.05)


def _session_unlock(fd):
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def bump_epoch():
    """Atomically increment the persisted generation and return the new value.

    Raises on failure so the caller can report a failed logout.
    """
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    new = read_epoch() + 1
    fd, tmp = tempfile.mkstemp(
        dir=STATE_DIR, prefix=".futo-notes-epoch-", suffix=".tmp"
    )
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            fd = -1
            f.write(str(new))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, SESSION_EPOCH_FILE)
    finally:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp)
        except OSError:
            pass
    return new


def do_logout():
    """Clear keyring and session state as one generation-locked operation.

    Returns (ok, error). Credential stores use this same lock and check the
    generation they observed at startup, so an in-flight Connect cannot write
    a password after a successful logout.
    """
    try:
        fd = _session_lock()
    except TimeoutError:
        return False, "Timed out waiting for the session lock — try logging out again."
    except Exception as e:
        return False, "Could not lock session state: %s" % e
    try:
        bump_epoch()
        clear_session()
        if not keyring_clear():
            return False, "Could not clear the stored password."
        return True, ""
    except Exception as e:
        return False, "Could not complete logout: %s" % e
    finally:
        _session_unlock(fd)


def load_session(server_url):
    try:
        with open(SESSION_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
        # A session is only usable if it was written for the current
        # generation. If logout bumped the generation but failed to delete the
        # file, the retained token must still be treated as ineligible.
        # A stale file is left in place (not unlinked) here: removing it
        # without the session lock could race a concurrent login that has just
        # published a fresh session. The next save or logout replaces/removes it.
        if (data.get("serverUrl") == server_url and data.get("token")
                and data.get("generation") == read_epoch()):
            return data
    except Exception:
        pass
    return {}


def save_session(server_url, token, collection_id):
    try:
        fd = _session_lock()
    except Exception:
        # A missing cache only costs one extra login.
        return
    try:
        # A logout during this run bumped the generation; do not persist a
        # token that a later logout has already invalidated. The check runs
        # under the same lock logout uses, so it cannot be split from the
        # replace below.
        if read_epoch() != _START_EPOCH:
            return
        # mkstemp gives a random name, O_EXCL and mode 0600, so a pre-created
        # symlink or a leftover file with looser permissions cannot redirect
        # or expose the token.
        fd2, tmp = tempfile.mkstemp(
            dir=STATE_DIR, prefix=".futo-notes-session-", suffix=".tmp"
        )
        try:
            os.fchmod(fd2, 0o600)
            with os.fdopen(fd2, "w", encoding="utf-8") as f:
                fd2 = -1  # the file object owns the descriptor now
                json.dump({
                    "serverUrl": server_url,
                    "token": token,
                    "collectionId": collection_id,
                    "generation": _START_EPOCH,
                }, f)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, SESSION_FILE)
            os.chmod(SESSION_FILE, 0o600)
        finally:
            if fd2 >= 0:
                os.close(fd2)
            try:
                os.unlink(tmp)
            except OSError:
                pass
    except Exception:
        # A missing cache only costs one extra login.
        pass
    finally:
        _session_unlock(fd)


def save_keyring_password(server_url, password):
    """Persist credentials only if this helper still belongs to this epoch."""
    try:
        fd = _session_lock()
    except Exception as e:
        return False, "Could not lock credential state: %s" % e
    try:
        if read_epoch() != _START_EPOCH:
            return False, "Connect was cancelled because logout is in progress."
        if not keyring_store(server_url, password):
            return False, "Could not save the password to the keyring (secret-tool)."
        return True, ""
    finally:
        _session_unlock(fd)


def clear_session():
    # FileNotFoundError means the token is already gone, which is success.
    # Other errors (permissions, read-only media, …) must propagate so the
    # caller can report a failed logout.
    try:
        os.unlink(SESSION_FILE)
    except FileNotFoundError:
        pass


def evict_session(server_url, token):
    """Remove the session only if it still holds the rejected token.

    Runs under the session lock so a concurrent login that has already
    published a fresh session is never deleted.
    """
    try:
        fd = _session_lock()
    except Exception:
        return
    try:
        current = load_session(server_url)
        if current.get("token") == token:
            clear_session()
    except OSError:
        pass
    finally:
        _session_unlock(fd)


# --------------------------------------------------------------------------
# HTTP helpers
# --------------------------------------------------------------------------

class HttpError(Exception):
    pass


# A single response is capped well above the API's 32 MiB blob-batch limit, so
# a malicious or broken server cannot exhaust memory in the shell process.
MAX_RESPONSE_BYTES = 64 * 1024 * 1024
MAX_REDIRECTS = 5
MAX_SYNC_OBJECTS = 5000
MAX_SYNC_BLOB_BYTES = 64 * 1024 * 1024
MAX_SYNC_BATCH_BYTES = 64 * 1024 * 1024
MAX_SYNC_DECODED_BYTES = 64 * 1024 * 1024
MAX_SYNC_OUTPUT_BYTES = 64 * 1024 * 1024
# The Futo Notes apps use 100000; anything far above that is a denial-of-service
# attempt by a server, so refuse it before PBKDF2 runs.
MAX_KDF_ITERATIONS = 1_000_000

LOOPBACK_HOSTS = ("localhost", "127.0.0.1", "::1")


def validate_server_url(server_url):
    """Return the base URL without a trailing slash, or raise ValueError.

    The sync password also unwraps the vault key, so HTTPS is required;
    plain HTTP is only accepted for loopback self-hosting.
    """
    parsed = urllib.parse.urlsplit(server_url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError("The sync server URL must be an http:// or https:// URL.")
    if parsed.scheme == "http" and parsed.hostname not in LOOPBACK_HOSTS:
        raise ValueError(
            "Use https:// for the sync server. The sync password unlocks your "
            "vault, so it must not travel over plain HTTP."
        )
    return server_url.rstrip("/")


class NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    # Redirects are handled explicitly in request() so every hop's body is
    # drained with a strict byte limit before another request is made.
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(
    # Never route requests through the environment's HTTP proxy. The sync
    # password is also the vault-key password, and a loopback URL sent through
    # a proxy would hand that password to the proxy.
    urllib.request.ProxyHandler({}),
    NoRedirectHandler,
)


def request(method, url, token=None, body=None, raw=False, timeout=20,
            extra_headers=None):
    data = None
    headers = {
        "Accept": "application/json",
        # Some reverse proxies (e.g. Cloudflare) reject urllib's default
        # signature, so present a normal app UA.
        "User-Agent": "FutoNotes/1.9.2 (Linux; omarchy-plugin)",
    }
    if extra_headers:
        headers.update(extra_headers)
    if body is not None:
        if isinstance(body, (bytes, bytearray)):
            data = body
            headers["Content-Type"] = "application/octet-stream"
        else:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token

    current_url = url
    current_method, current_data = method, data
    original = urllib.parse.urlsplit(url)
    response_bytes = 0
    for redirect_count in range(MAX_REDIRECTS + 1):
        req = urllib.request.Request(current_url, data=current_data,
                                     headers=headers, method=current_method)
        try:
            resp = _OPENER.open(req, timeout=timeout)
        except urllib.error.HTTPError as e:
            resp = e
        except urllib.error.URLError as e:
            raise HttpError("connection failed: %s" % (e.reason,))

        with resp:
            status = resp.getcode()
            if status in (301, 302, 303, 307, 308):
                location = resp.headers.get("Location")
                # Read at most the remaining response budget and reject an
                # oversized body before following another hop.
                remaining = MAX_RESPONSE_BYTES - response_bytes
                payload = resp.read(remaining + 1)
                response_bytes += len(payload)
                if len(payload) > remaining:
                    raise HttpError("Redirect responses exceed the %d byte limit." %
                                    MAX_RESPONSE_BYTES)
                if not location:
                    raise HttpError("HTTP %s: redirect has no Location." % status)
                if redirect_count >= MAX_REDIRECTS:
                    raise HttpError("Too many redirects.")
                next_url = urllib.parse.urljoin(current_url, location)
                target = urllib.parse.urlsplit(next_url)
                if (original.scheme, original.hostname, original.port) != (
                        target.scheme, target.hostname, target.port):
                    raise HttpError("Refusing cross-origin redirect.")
                if target.scheme != original.scheme:
                    raise HttpError("Refusing redirect that changes URL scheme.")
                if status == 303 or (status in (301, 302) and current_method == "POST"):
                    current_method, current_data = "GET", None
                current_url = next_url
                continue
            remaining = MAX_RESPONSE_BYTES - response_bytes
            payload = resp.read(remaining + 1)
            response_bytes += len(payload)
            if len(payload) > remaining:
                raise HttpError("Response exceeds the %d byte limit." %
                                MAX_RESPONSE_BYTES)
            if status >= 400:
                detail = payload[:65536].decode("utf-8", "replace")
                raise HttpError("HTTP %s: %s" % (status, detail or resp.reason))
            if raw:
                return payload
            if not payload:
                return {}
            return json.loads(payload.decode("utf-8"))
    raise HttpError("Too many redirects.")


# --------------------------------------------------------------------------
# Crypto
# --------------------------------------------------------------------------

def derive_password_key(password, salt, iterations):
    return hashlib.pbkdf2_hmac(
        "sha256", password.encode("utf-8"), salt, int(iterations), dklen=32
    )


def unwrap_vault_key(key_material, password):
    salt = bytes.fromhex(key_material["key_salt"])
    kdf = key_material.get("key_kdf") or {}
    iterations = int(kdf.get("iterations", 100000))
    if iterations < 1 or iterations > MAX_KDF_ITERATIONS:
        raise ValueError(
            "Server reported an unreasonable KDF iteration count (%d)." % iterations)
    wrapped = bytes.fromhex(key_material["encrypted_vault_key"])

    password_key = derive_password_key(password, salt, iterations)

    # wrapped = [12-byte nonce][ciphertext][16-byte tag]
    nonce = wrapped[:12]
    ciphertext_and_tag = wrapped[12:]
    return AESGCM(password_key).decrypt(nonce, ciphertext_and_tag, None)


def decrypt_blob(vault_key, blob):
    # blob = [12-byte nonce][ciphertext][16-byte tag]
    nonce = blob[:12]
    ciphertext_and_tag = blob[12:]
    return AESGCM(vault_key).decrypt(nonce, ciphertext_and_tag, None)


def encrypt_note(vault_key, path, content):
    # frame = [0x02][4-byte BE path length][path][content]
    path_bytes = path.encode("utf-8")
    content_bytes = content.encode("utf-8")
    frame = bytes([0x02]) + len(path_bytes).to_bytes(4, "big") + path_bytes + content_bytes

    # blob = [12-byte nonce][AES-GCM(vault_key, nonce, frame)]
    nonce = os.urandom(12)
    return nonce + AESGCM(vault_key).encrypt(nonce, frame, None)


def parse_frame(plaintext):
    if len(plaintext) < 5:
        raise ValueError("frame too small")
    version = plaintext[0]
    if version != 0x02:
        raise ValueError("unsupported frame version 0x%02x" % version)
    path_len = int.from_bytes(plaintext[1:5], "big")
    if len(plaintext) < 5 + path_len:
        raise ValueError("frame path length out of range")
    path = plaintext[5:5 + path_len].decode("utf-8", "replace")
    content = plaintext[5 + path_len:]
    return path, content


IMAGE_EXTS = ("jpg", "jpeg", "png", "gif", "webp", "svg", "bmp", "ico", "avif", "heic")


def title_from_path(path):
    name = path.rsplit("/", 1)[-1]
    if "." in name:
        name = name.rsplit(".", 1)[0]
    return name or "Untitled"


# --------------------------------------------------------------------------
# Blob batch parsing
# --------------------------------------------------------------------------

def parse_blob_batch(data, keys):
    blobs = {}
    offset = 0
    total = len(data)
    for _ in range(len(keys)):
        if offset + 2 > total:
            break
        key_len = (data[offset] << 8) | data[offset + 1]
        offset += 2
        if offset + key_len > total:
            break
        key = data[offset:offset + key_len].decode("utf-8", "replace")
        offset += key_len
        if offset >= total:
            break
        status = data[offset]
        offset += 1
        if offset + 4 > total:
            break
        blob_len = int.from_bytes(data[offset:offset + 4], "big")
        offset += 4
        if status == 0 and offset + blob_len <= total:
            blobs[key] = data[offset:offset + blob_len]
        offset += blob_len
    return blobs


def fetch_blobs(base, token, keys):
    blobs = {}
    total_bytes = 0
    batch_bytes = 0
    pending = list(keys)
    while pending:
        progress = False
        missing = []
        for i in range(0, len(pending), 200):
            chunk = pending[i:i + 200]
            raw = request("POST", base + "/api/blobs/batch", token=token,
                          body={"keys": chunk}, raw=True)
            batch_bytes += len(raw)
            if batch_bytes > MAX_SYNC_BATCH_BYTES:
                raise HttpError("Blob downloads exceed the %d MiB cumulative response limit." %
                                (MAX_SYNC_BATCH_BYTES // (1024 * 1024)))
            found = parse_blob_batch(raw, chunk)
            total_bytes += sum(len(blob) for key, blob in found.items()
                               if key not in blobs)
            if total_bytes > MAX_SYNC_BLOB_BYTES:
                raise HttpError("Sync exceeds the %d MiB total blob limit." %
                                (MAX_SYNC_BLOB_BYTES // (1024 * 1024)))
            blobs.update(found)
            for key in chunk:
                if key in found:
                    progress = True
                else:
                    missing.append(key)
        if not progress:
            # The rest is missing or not ours; retrying would loop forever.
            break
        pending = missing
    return blobs


# --------------------------------------------------------------------------
# Session: login + unwrap vault key + pick vault
# --------------------------------------------------------------------------

def connect(server_url, password, persist=True):
    """Log in, open the vault, unwrap the vault key.

    Returns (token, vault_key, collection_id) or raises HttpError/ValueError.
    With persist=False the session token is never written, for read-only probes.
    """
    base = validate_server_url(server_url)

    session = load_session(base)
    if session.get("token") and session.get("collectionId"):
        try:
            return open_vault(base, session["token"], session["collectionId"],
                              password)
        except HttpError as e:
            # Only an expired token warrants a fresh login; a 5xx should not
            # silently clear the cache. Evict only when this helper may persist
            # (the read-only test probe must not mutate the cache), and only
            # when the file still holds the exact rejected token.
            if not str(e).startswith("HTTP 401"):
                raise
            if persist:
                evict_session(base, session["token"])

    # 1. Learn auth mode (also validates the URL).
    root = request("GET", base + "/")
    if root.get("name") != "futo-notes":
        raise ValueError("That URL does not look like a Futo Notes server.")

    # 2. Sign in.
    login = request("POST", base + "/api/auth/password/login",
                    body={"password": password})
    token = login.get("token")
    if not token:
        raise ValueError("Login returned no token.")

    # 3. Pick the vault (oldest collection).
    coll = request("POST", base + "/api/collections", token=token, body={})
    collection = coll.get("collection") or {}
    collection_id = collection.get("id")
    if not collection_id:
        raise ValueError("Server returned no collection.")

    if persist:
        save_session(base, token, collection_id)
    return open_vault(base, token, collection_id, password)


def open_vault(base, token, collection_id, password):
    # 4. Read + unwrap the vault key.
    key_resp = request("GET", base + "/api/collections/%s/key" % collection_id,
                       token=token)
    key_material = key_resp.get("key")
    if not key_material:
        raise ValueError(
            "This vault has no key yet. Connect the Futo Notes app on a "
            "device first so it creates the vault key."
        )

    try:
        vault_key = unwrap_vault_key(key_material, password)
    except InvalidTag:
        raise ValueError("Wrong password — could not unwrap the vault key.")
    return token, vault_key, collection_id


# --------------------------------------------------------------------------
# Read: full sync
# --------------------------------------------------------------------------

def sync(server_url, password, persist=True):
    token, vault_key, collection_id = connect(server_url, password, persist=persist)
    base = server_url.rstrip("/")

    # 5. Pull every object.
    objects_resp = request(
        "GET",
        base + "/api/collections/%s/objects?sinceVersion=0" % collection_id,
        token=token,
    )
    objects = objects_resp.get("objects") or []

    if len(objects) > MAX_SYNC_OBJECTS:
        raise HttpError("Sync contains more than %d objects; refusing to load it." %
                        MAX_SYNC_OBJECTS)
    live = [o for o in objects if not o.get("deleted") and o.get("blob_key")]
    keys = [o["blob_key"] for o in live]

    # 6. Download blobs (batched, 200 at a time). A batch can leave blobs out
    # to stay under the 32 MiB response cap, so keep asking for the missing
    # ones until a round stops making progress.
    blobs = fetch_blobs(base, token, keys)

    # 7. Decrypt each unique blob once and build the note list. Several object
    # rows can point at the same blob, so decode it a single time and share the
    # result — otherwise a server could reference one large blob from many
    # objects and multiply the memory for every note it emits.
    decoded = {}
    decoded_bytes = 0
    emitted_bytes = 0
    notes = []

    def add_note(note):
        nonlocal emitted_bytes
        # Account for what json.dumps will actually emit per reference. Sharing
        # a decoded string keeps memory flat while building the list, but
        # serialization still writes the text once per note, so bound the total
        # here — before json.dumps allocates the full result.
        emitted_bytes += len(json.dumps(note, ensure_ascii=False).encode("utf-8"))
        if emitted_bytes > MAX_SYNC_OUTPUT_BYTES:
            raise HttpError(
                "Sync result exceeds the %d MiB UI handoff limit." %
                (MAX_SYNC_OUTPUT_BYTES // (1024 * 1024)))
        notes.append(note)

    for obj in live:
        key = obj["blob_key"]
        if key not in decoded:
            blob = blobs.get(key)
            if not blob:
                decoded[key] = None
            else:
                try:
                    plaintext = decrypt_blob(vault_key, blob)
                    path, content = parse_frame(plaintext)
                except Exception as e:
                    decoded[key] = {"error": str(e)}
                else:
                    decoded_bytes += len(content) + len(path.encode("utf-8"))
                    if decoded_bytes > MAX_SYNC_DECODED_BYTES:
                        raise HttpError(
                            "Sync exceeds the %d MiB decoded-content limit." %
                            (MAX_SYNC_DECODED_BYTES // (1024 * 1024)))
                    ext = path.rsplit(".", 1)[-1].lower() if "." in path else ""
                    is_image = ext in IMAGE_EXTS
                    decoded[key] = {
                        "path": path,
                        "content": "" if is_image else content.decode("utf-8", "replace"),
                        "isImage": is_image,
                    }

        item = decoded.get(key)
        if item is None:
            continue
        if "error" in item:
            add_note({
                "id": obj.get("id"),
                "path": "",
                "title": "[Could not decrypt]",
                "content": item["error"],
                "isImage": False,
                "updatedAt": obj.get("updated_at"),
            })
            continue

        add_note({
            "id": obj.get("id"),
            "path": item["path"],
            "title": title_from_path(item["path"]),
            "content": item["content"],
            "isImage": item["isImage"],
            "version": obj.get("version"),
            "updatedAt": obj.get("updated_at"),
        })

    notes.sort(key=lambda n: str(n.get("updatedAt") or ""), reverse=True)
    return {"ok": True, "notes": notes}


# --------------------------------------------------------------------------
# Write: create / update / delete a note
# --------------------------------------------------------------------------

def write_note(server_url, password, action, object_id=None, version=None,
               path="", content=""):
    """Create, update, or delete an encrypted note.

    action: "create", "update", or "delete"
    Returns {"ok": True, ...} or raises.
    """
    token, vault_key, collection_id = connect(server_url, password)
    base = server_url.rstrip("/")

    if action == "delete":
        url = base + "/api/collections/%s/objects/%s" % (collection_id, object_id)
        if version is not None:
            url += "?version=" + str(version)
        request("DELETE", url, token=token)
        return {"ok": True}

    # create / update: encrypt then write via blob-objects
    blob = encrypt_note(vault_key, path, content)

    mutation_id = str(uuid.uuid4())
    extra = {
        "Content-Type": "application/octet-stream",
        "Mutation-Id": mutation_id,
    }

    if action == "create":
        url = base + "/api/collections/%s/blob-objects" % collection_id
        resp = request("POST", url, token=token, body=blob,
                       extra_headers=extra)
    else:  # update
        url = base + "/api/collections/%s/blob-objects/%s" % (collection_id, object_id)
        if version is not None:
            url += "?version=" + str(version)
        resp = request("PUT", url, token=token, body=blob,
                       extra_headers=extra)

    return {"ok": True, "object": resp.get("object", {})}


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def main():
    global _START_EPOCH
    _START_EPOCH = read_epoch()

    # Read a single line: QML's Process has no way to close stdin, so we must
    # not wait for EOF. The caller writes one JSON object followed by "\n".
    try:
        line = sys.stdin.readline()
        payload = json.loads(line or "{}")
    except Exception as e:
        print(json.dumps({"ok": False, "error": "bad request: %s" % e}))
        return

    server_url = (payload.get("serverUrl") or "").strip().rstrip("/")
    password = payload.get("password") or ""
    save_password = payload.get("savePassword") is True
    action = payload.get("action") or "sync"

    # Logout needs no server or password: it clears the keyring and, under the
    # same lock login uses, bumps the persisted generation and removes the
    # session. A failure in either is reported so the panel can surface it.
    if action == "logout":
        ok, err = do_logout()
        if ok:
            print(json.dumps({"ok": True}))
        else:
            print(json.dumps({
                "ok": False,
                "error": err or "Could not clear the stored password.",
            }))
        return

    if not server_url:
        print(json.dumps({"ok": False, "error": "No server URL configured."}))
        return

    try:
        server_url = validate_server_url(server_url)
    except ValueError as e:
        print(json.dumps({"ok": False, "error": str(e)}))
        return

    # The panel only asks whether a password is stored; never sync for that.
    if action == "keyring-check":
        print(json.dumps({"ok": bool(keyring_lookup(server_url))}))
        return

    # Store a freshly entered password in the keyring.
    if save_password and password:
        ok, err = save_keyring_password(server_url, password)
        if not ok:
            print(json.dumps({
                "ok": False,
                "error": err,
            }))
            return

    # Fall back to the keyring when no password was sent (normal refresh).
    if not password:
        password = keyring_lookup(server_url)

    if not password:
        print(json.dumps({
            "ok": False,
            "error": "No password saved. Open settings and enter your sync password."
        }))
        return

    try:
        if action == "sync":
            result = sync(server_url, password)
        elif action == "test":
            # A read-only probe: never persists a session token.
            result = sync(server_url, password, persist=False)
        elif action in ("create", "update", "delete"):
            result = write_note(
                server_url, password, action,
                object_id=payload.get("id"),
                version=payload.get("version"),
                path=payload.get("path") or "",
                content=payload.get("content") or "",
            )
        else:
            result = {"ok": False, "error": "unknown action: %s" % action}
    except HttpError as e:
        result = {"ok": False, "error": str(e)}
    except ValueError as e:
        result = {"ok": False, "error": str(e)}
    except Exception as e:
        result = {"ok": False, "error": "unexpected error: %s" % e}

    output = json.dumps(result, ensure_ascii=False)
    if len(output.encode("utf-8")) > MAX_SYNC_OUTPUT_BYTES:
        output = json.dumps({
            "ok": False,
            "error": "Sync result exceeds the %d MiB UI handoff limit." %
                     (MAX_SYNC_OUTPUT_BYTES // (1024 * 1024)),
        })
    print(output)


if __name__ == "__main__":
    main()
