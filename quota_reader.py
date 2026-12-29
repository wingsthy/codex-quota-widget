#!/usr/bin/env python3
"""Read only the current Codex account's rate limits via its app-server."""
import errno
import json
import hmac
import math
import os
import re
import select
import selectors
import signal
import shutil
import stat
import subprocess
import sys
import time
import threading
from pathlib import Path

FOREGROUND_INTERVAL = 30
BACKGROUND_INTERVAL = 60
FIRST_READ_TIMEOUT = 10
COLD_RETRIES = (10, 20, 30)
MAX_BACKOFF = 300
FOREGROUND_TIMEOUT_CAP = 60
BACKGROUND_TIMEOUT_CAP = 180
INVALID_EXECUTABLE_ERRORS = {errno.ENOENT, errno.ENOEXEC, errno.EACCES, errno.EPERM}

if sys.platform == 'darwin':
    import ctypes
    INVALID_EXECUTABLE_ERRORS.update((errno.EBADEXEC, errno.EBADARCH, errno.ESHLIBVERS, errno.EBADMACHO))
    _system_clock = ctypes.CDLL('/usr/lib/libSystem.B.dylib').clock_gettime_nsec_np
    _system_clock.argtypes = [ctypes.c_int]
    _system_clock.restype = ctypes.c_uint64


def _diagnostic_ms():
    # Darwin CLOCK_UPTIME_RAW=8 matches the helper's systemUptime time base.
    if sys.platform == 'darwin':
        return _system_clock(8) / 1_000_000
    return time.monotonic() * 1000


class QuotaUnavailable(Exception):
    pass


def _rate_limit_rpc_failure(error):
    """Classify the app-server's usage error without forwarding its text."""
    message = error.get('message') if isinstance(error, dict) else None
    if not isinstance(message, str):
        return 'Codex 未返回额度数据'
    if message in ('codex account authentication required to read rate limits',
                   'chatgpt authentication required to read rate limits'):
        return 'Codex 登录不可用'

    # The installed app-server wraps the backend failure in an internal error.
    # Read only the status from its HTTP prefix, never the body or the URL.
    prefix = 'failed to fetch codex rate limits: '
    if error.get('code') == -32603 and message.startswith(prefix):
        detail = message[len(prefix):]
        http = re.match(r'GET https?://[^\s]+ failed: ([1-5][0-9]{2})(?: |;)', detail)
        if http:
            if http[1] in ('401', '403'):
                return 'Codex 登录不可用'
            if http[1] == '429':
                return 'Codex 额度接口限流'
            if http[1] in ('408', '500', '502', '503', '504'):
                return 'Codex 额度接口暂时不可用'
        elif re.match(r'error sending request for url \(https?://', detail):
            return 'Codex 额度接口暂时不可用'
    return 'Codex 未返回额度数据'


class _WatchStopped(Exception):
    pass


class _TimeoutEpisode:
    """Log the first startup timeout or the second routine one, then at most once a minute."""
    def __init__(self):
        self.count = 0
        self.started = None
        self.last_detail = None
        self.details = 0

    def timeout(self, now, *, awaiting_first_live=False):
        self.count += 1
        if self.started is None:
            self.started = now
        if self.count == 1 and not awaiting_first_live:
            return False
        if self.last_detail is not None and now - self.last_detail < 60:
            return False
        self.last_detail = now
        self.details += 1
        return True

    def recovered(self, now):
        fields = {'consecutive_timeouts': self.count, 'source_records': self.details,
                  'episode_ms': round(max(0, now - self.started) * 1000, 3)} if self.details else None
        self.__init__()
        return fields


class _WatchControl:
    """Keep only the latest activity state and one pending refresh intent."""
    def __init__(self):
        self._lock = threading.Lock()
        self._wake_read, self._wake_write = os.pipe()
        os.set_blocking(self._wake_read, False)
        os.set_blocking(self._wake_write, False)
        self._wake_pending = False
        self._active = None
        self._path_recovered = None
        self._refresh = False
        self._manual = False
        self._manual_id = None
        self._credit_details = False
        self._usage_salt = None
        self._stop = False
        self._termination_requested = False
        self._received = 0
        self._coalesced = 0

    def put(self, command):
        with self._lock:
            if self._wake_write is None:
                return
            self._received += 1
            refresh = command.get('refresh') is True
            if self._refresh and refresh:
                self._coalesced += 1
            if isinstance(command.get('active'), bool):
                self._active = command['active']
            recovered = command.get('path_recovered')
            if type(recovered) is int and recovered > 0:
                self._path_recovered = recovered
            if 'usage_salt' in command:
                value = command['usage_salt']
                self._usage_salt = value if isinstance(value, str) and re.fullmatch('[a-f0-9]{64}', value) else None
            self._refresh = self._refresh or refresh
            manual = refresh and command.get('manual') is not False
            self._manual = self._manual or manual
            if manual and isinstance(command.get('manual_id'), str) and len(command['manual_id']) == 36:
                self._manual_id = command['manual_id']
                self._credit_details = command.get('credit_details') is True
            self._stop = self._stop or command.get('stop') is True
            if not self._wake_pending:
                os.write(self._wake_write, b'\0')
                self._wake_pending = True

    def take(self):
        with self._lock:
            command = {'active': self._active, 'refresh': self._refresh, 'manual': self._manual,
                       'path_recovered': self._path_recovered,
                       'manual_id': self._manual_id, 'credit_details': self._credit_details,
                       'stop': self._stop or self._termination_requested}
            self._active = None
            self._path_recovered = None
            self._refresh = False
            self._manual = False
            self._manual_id = None
            self._credit_details = False
            self._drain_wake()
            return command

    def fileno(self):
        return self._wake_read

    def acknowledge_wake(self):
        # An in-flight RPC only consumes readiness. The scheduler still owns
        # the coalesced intents, and a later stop can signal the pipe again.
        with self._lock:
            self._drain_wake()

    def _drain_wake(self):
        if self._wake_pending:
            os.read(self._wake_read, 1)
            self._wake_pending = False

    def close(self):
        with self._lock:
            os.close(self._wake_read)
            os.close(self._wake_write)
            self._wake_write = None

    def usage_salt(self):
        with self._lock:
            return self._usage_salt

    def diagnostic(self):
        with self._lock:
            return {'pending_refresh': self._refresh, 'controls_received': self._received,
                    'coalesced_refreshes': self._coalesced}

    def stopping(self):
        with self._lock:
            return self._stop or self._termination_requested

    def terminate(self, _signal, _frame):
        # A signal can arrive while the main thread holds _lock or is already
        # reaping the CLI. Wake the reader without throwing or taking the lock.
        self._termination_requested = True
        wake_write = self._wake_write
        if wake_write is not None:
            try:
                os.write(wake_write, b'\0')
            except OSError:
                pass


def _number(value):
    # Keep values representable by the native decoder without converting an
    # unbounded JSON integer to a float. The bounds also exclude NaN and infinity.
    return type(value) in (int, float) and -sys.maxsize - 1 <= value <= sys.maxsize


def normalize_limits(result, fetched_at):
    if not isinstance(result, dict):
        raise QuotaUnavailable('额度数据不可用')
    legacy = result.get('rateLimits')
    buckets = result.get('rateLimitsByLimitId')
    if not isinstance(buckets, dict) or not buckets:
        if not isinstance(legacy, dict):
            raise QuotaUnavailable('额度数据不可用')
        legacy_id = legacy.get('limitId')
        buckets = {legacy_id if isinstance(legacy_id, str) and legacy_id else 'codex': legacy}
    elif isinstance(legacy, dict) and legacy.get('limitId') == 'codex' and 'codex' not in buckets:
        buckets = dict(buckets, codex=legacy)
    windows = []
    for bucket_id in sorted(buckets, key=lambda key: (key != 'codex', str(key))):
        bucket = buckets[bucket_id]
        if not isinstance(bucket, dict):
            continue
        reported = [w for w in (bucket.get('primary'), bucket.get('secondary')) if isinstance(w, dict)]
        # The same read can contain a partial named bucket and a fuller default
        # snapshot. Only borrow its missing 5h period when both describe Codex.
        if (bucket_id == 'codex' and bucket is not legacy and isinstance(legacy, dict)
                and legacy.get('limitId') in (None, 'codex') and bucket.get('limitId') in (None, 'codex')
                and not any(w.get('windowDurationMins') == 300 for w in reported)):
            for field in ('primary', 'secondary'):
                extra = legacy.get(field)
                if isinstance(extra, dict) and extra.get('windowDurationMins') == 300:
                    reported.append(extra)
                    break
        for window in reported:
            used = window.get('usedPercent')
            duration = window.get('windowDurationMins')
            reset = window.get('resetsAt')
            remaining = math.floor(max(0.0, min(100.0, 100.0 - used))) if _number(used) else None
            label = bucket.get('limitName')
            windows.append({
                'bucket': str(bucket_id),
                'label': label if isinstance(label, str) and label else None,
                'window_minutes': int(duration) if _number(duration) and duration >= 1 else None,
                'remaining_percent': remaining,
                'resets_at': int(reset) if _number(reset) and reset >= 1 else None,
            })
    if not windows:
        raise QuotaUnavailable('额度数据不可用')
    snapshot = {'status': 'ok', 'fetched_at': fetched_at, 'windows': windows}
    for bucket in (buckets.get('codex'), legacy):
        plan = bucket.get('planType') if isinstance(bucket, dict) else None
        if isinstance(plan, str) and re.fullmatch(r'[a-zA-Z0-9_-]{1,32}', plan):
            snapshot['plan_type'] = plan
            break
    resets = result.get('rateLimitResetCredits')
    count = resets.get('availableCount') if isinstance(resets, dict) else None
    if type(count) is int and 0 <= count <= sys.maxsize:
        snapshot['reset_credits_available'] = count
    return snapshot


def available_credit_details(result, now):
    summary = result.get('rateLimitResetCredits')
    credits = summary.get('credits') if isinstance(summary, dict) else None
    if not isinstance(credits, list):
        return None
    rows = []
    for credit in credits:
        if not isinstance(credit, dict) or credit.get('status') != 'available' or 'expiresAt' not in credit:
            continue
        expires = credit['expiresAt']
        if expires is not None and not (type(expires) is int and now < expires <= 253402300799):
            continue
        row = {'expiresAt': expires}
        granted = credit.get('grantedAt')
        if type(granted) is int and 0 < granted <= now:
            row['grantedAt'] = granted
        rows.append(row)
    return sorted(rows, key=lambda row: (row['expiresAt'] is None, row['expiresAt']))



def find_codex():
    explicit = os.environ.get('CODEX_QUOTA_CODEX')
    if explicit:
        candidate = Path(explicit)
        if candidate.is_absolute() and candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
        raise QuotaUnavailable('找不到 Codex CLI')
    candidates = [Path.home() / '.local/bin/codex', Path('/opt/homebrew/bin/codex'), Path('/usr/local/bin/codex')]
    on_path = shutil.which('codex')
    if on_path:
        candidates.append(Path(on_path))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    raise QuotaUnavailable('找不到 Codex CLI')


def _credential_file():
    home = Path(os.environ['CODEX_HOME']).expanduser() if os.environ.get('CODEX_HOME') else Path.home() / '.codex'
    return home / 'auth.json'


def _file_version(path):
    # Metadata only. Treat a missing or non-regular file as unverified.
    try:
        info = os.stat(path)
    except (OSError, RuntimeError, ValueError):
        return None
    if not stat.S_ISREG(info.st_mode):
        return None
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _credential_file_version():
    try:
        return _file_version(_credential_file())
    except (OSError, RuntimeError, ValueError):
        return None


def usage_account_key(result, salt):
    """Keep only a local pseudonym for a verified user AND selected workspace."""
    account = result.get('account')
    routing = result.get('workspaceRouting')
    if not isinstance(account, dict) or account.get('type') != 'chatgpt' or not isinstance(routing, dict):
        return None
    user_id, workspace = result.get('userId'), routing.get('chatgptAccountId')
    if any(not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9._:-]{1,128}', value)
           for value in (user_id, workspace)):
        return None
    message = b'codex-quota-usage-v1\0' + user_id.encode('ascii') + b'\0' + workspace.encode('ascii')
    return hmac.digest(bytes.fromhex(salt), message, 'sha256').hex()


class _RestartCache:
    """One small, best-effort snapshot. Never store credentials or raw account identifiers."""
    def __init__(self, directory, cli):
        self.directory = Path(directory)
        self.file = self.directory / 'last-quota.json'
        self.source = (str(cli), os.environ.get('CODEX_QUOTA_SOURCE'), str(_credential_file()))
        self.binding = None

    def _private_directory(self):
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = self.directory.lstat()
        return stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077

    def clear(self):
        self.binding = None
        try:
            if self._private_directory():
                self.file.unlink(missing_ok=True)
        except OSError:
            pass

    @staticmethod
    def _payload(snapshot, now):
        fetched = snapshot.get('fetched_at')
        if type(fetched) != int or not 0 <= now - fetched < 600:
            return None
        windows = []
        for row in snapshot['windows']:
            minutes, reset, percent = row['window_minutes'], row['resets_at'], row['remaining_percent']
            if row['bucket'] != 'codex' or type(minutes) != int or minutes not in (300, 10080):
                continue
            if type(reset) != int or reset <= now or type(percent) != int or not 0 <= percent <= 100:
                percent = None
            windows.append(dict(bucket='codex', label=None, window_minutes=minutes,
                                resets_at=reset if type(reset) == int else None, remaining_percent=percent))
        if not any(w['remaining_percent'] is not None for w in windows):
            return None
        return dict(status='ok', fetched_at=fetched, windows=windows)

    @staticmethod
    def valid_until(payload):
        # Only unexpired windows with known resets survive _payload().
        return min(payload['fetched_at'] + 600, max(
            w['resets_at'] for w in payload['windows'] if w['remaining_percent'] is not None))

    def _tag(self, payload):
        login, _, key = self.binding
        data = json.dumps([self.source, login, payload], sort_keys=True).encode()
        return hmac.digest(bytes.fromhex(key), data, 'sha256').hex()

    def verify(self, identity, login, now):
        self.binding = None
        try:
            if not self._private_directory():
                return None
            record = {}
            try:
                info = self.file.lstat()
                if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                        or info.st_mode & 0o077 or info.st_size > 8192):
                    raise ValueError()
                with os.fdopen(os.open(self.file, os.O_RDONLY | os.O_NOFOLLOW), 'rb') as stream:
                    record = json.loads(stream.read(8193))
                salt = record['salt']
                if not isinstance(salt, str) or not re.fullmatch('[0-9a-f]{64}', salt):
                    raise ValueError()
            except (OSError, KeyError, TypeError, ValueError, RecursionError):
                record, salt = {}, os.urandom(32).hex()
            key = usage_account_key(identity, salt) if login is not None else None
            if not key:
                self.clear()
                return None
            self.binding = login, salt, key
            if record and hmac.compare_digest(self._tag(record['payload']), record['tag']):
                snapshot = self._payload(record['payload'], now)
                if snapshot:
                    return snapshot
        except (OSError, KeyError, TypeError, ValueError, AttributeError, RecursionError):
            pass
        try:
            if self.binding is not None:
                self.file.unlink(missing_ok=True)
        except OSError:
            pass
        return None

    def save(self, snapshot, login):
        if self.binding is None or login != self.binding[0]:
            return
        payload = self._payload(snapshot, snapshot['fetched_at'])
        try:
            if not self._private_directory():
                return
            if not payload:
                self.file.unlink(missing_ok=True)
                return
            temp = self.directory / ('.quota-' + os.urandom(12).hex())
            fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                with os.fdopen(fd, 'w') as out:
                    json.dump(dict(salt=self.binding[1], payload=payload, tag=self._tag(payload)), out)
                os.replace(temp, self.file)
            finally:
                temp.unlink(missing_ok=True)
        except OSError:
            pass


class _CredentialWake:
    """Watch the selected login file and the links that can redirect that path."""
    def __init__(self):
        self.path = _credential_file()
        self.queue = select.kqueue()
        self.watched = []
        self.rearm()

    def _watch(self, path, expected, notes, open_flags=0):
        # Darwin O_EVTONLY requests notifications without reading bytes.
        try:
            fd = os.open(path, getattr(os, 'O_EVTONLY', 0x8000) | os.O_NONBLOCK | open_flags)
        except OSError:
            return False
        try:
            if not expected(os.fstat(fd).st_mode):
                return False
            self.queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                               flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR, fflags=notes)], 0, 0)
            self.watched.append(fd)
            fd = None
            return True
        except OSError:
            return False
        finally:
            if fd is not None:
                os.close(fd)

    def rearm(self):
        previous, self.watched = self.watched, []
        identity_notes = select.KQ_NOTE_DELETE | select.KQ_NOTE_RENAME | select.KQ_NOTE_REVOKE
        file_notes = identity_notes | select.KQ_NOTE_WRITE | select.KQ_NOTE_ATTRIB
        try:
            # Observe the links themselves as well as the file they resolve to.
            # Replacing a link leaves the old target vnode untouched.
            for path in (*reversed(self.path.parents), self.path):
                self._watch(path, stat.S_ISLNK, identity_notes, getattr(os, 'O_SYMLINK', 0x200000))
            watching_file = self._watch(self.path, stat.S_ISREG, file_notes)
            # Writes elsewhere in the login directory need not wake a reader
            # with an existing auth file. Directory identity changes still do.
            directory_notes = identity_notes if watching_file else file_notes
            self._watch(self.path.parent, stat.S_ISDIR, directory_notes)
        finally:
            for fd in previous:
                os.close(fd)

    def fileno(self):
        return self.queue.fileno()

    def close(self):
        self.queue.close()
        for fd in self.watched:
            os.close(fd)


class _RPCReader:
    def __init__(self, process, deadline, commands=None, account_changed=None, usage_enabled=False,
                 selector=None, credential_changed=None):
        self.process = process
        self.deadline = deadline
        self.buffer = b''
        self.owns_selector = selector is None
        self.selector = selectors.DefaultSelector() if selector is None else selector
        self.selector.register(process.stdout, selectors.EVENT_READ, 'server')
        if commands is not None and self.owns_selector:
            self.selector.register(commands, selectors.EVENT_READ, 'control')
        self.notifications = []
        self.account_generation = 0
        self.routing_generation = 0
        self.logged_out = False
        self.api_key_mode = False
        self.usage_enabled = usage_enabled
        self.usage_proof = None
        self.proof_request = None
        self.proof_response = None
        self.verified_scope = None
        self.routing_check = None
        self.account_changed = account_changed
        self.credential_changed = credential_changed
        self.commands = commands
        self._diagnostic = None

    def begin_diagnostic(self):
        # Counters only; never inspect payload contents or perform extra I/O.
        self._diagnostic = {'started': time.monotonic(), 'cpu_started': time.thread_time(),
                            'select_ms': 0, 'select_calls': 0, 'send_ms': 0,
                            'stdout_bytes': 0, 'messages': 0, 'unmatched_replies': 0}

    def timeout_diagnostic(self):
        d = self._diagnostic
        if d is None:
            return {}
        hint = ('unmatched-reply' if d['unmatched_replies'] else
                'stdout-without-reply' if d['stdout_bytes'] else 'no-stdout-reply')
        return {'source_hint': hint, 'server_running': self.process.poll() is None,
                'select_ms': round(d['select_ms'], 3), 'select_calls': d['select_calls'],
                'send_ms': round(d['send_ms'], 3), 'stdout_bytes': d['stdout_bytes'],
                'messages': d['messages'], 'unmatched_replies': d['unmatched_replies'],
                'thread_cpu_ms': round(max(0, time.thread_time() - d['cpu_started']) * 1000, 3),
                'deadline_late_ms': round(max(0, time.monotonic() - self.deadline) * 1000, 3)}

    def _select(self, timeout):
        started = time.monotonic() if self._diagnostic is not None else None
        ready = self.selector.select(timeout)
        if started is not None:
            self._diagnostic['select_ms'] += (time.monotonic() - started) * 1000
            self._diagnostic['select_calls'] += 1
        return ready

    def send(self, payload):
        started = time.monotonic() if self._diagnostic is not None else None
        try:
            self.process.stdin.write((json.dumps(payload, separators=(',', ':')) + '\n').encode())
            self.process.stdin.flush()
        except (OSError, BrokenPipeError) as exc:
            raise QuotaUnavailable('Codex 连接失败') from exc
        finally:
            if started is not None:
                self._diagnostic['send_ms'] += (time.monotonic() - started) * 1000

    def _buffered_message(self, deadline):
        while b'\n' in self.buffer and time.monotonic() < deadline:
            line, self.buffer = self.buffer.split(b'\n', 1)
            try:
                msg = json.loads(line)
            except (ValueError, RecursionError):
                continue
            if not isinstance(msg, dict):
                continue
            if self._diagnostic is not None:
                self._diagnostic['messages'] += 1
            if self.proof_request and msg.get('id') == self.proof_request[0]:
                self.proof_response = msg
                continue
            if msg.get('method') == 'account/updated':
                params = msg.get('params')
                if isinstance(params, dict) and 'authMode' in params:
                    mode = params['authMode']
                    if mode is None or isinstance(mode, str):
                        if (isinstance(mode, str) and mode.lower() != 'apikey'
                                and params.get('reason') == 'workspaceRoutingReady'):
                            self.routing_generation += 1
                        else:
                            self.routing_check = None
                            self.account_generation += 1
                            self.api_key_mode = isinstance(mode, str) and mode.lower() == "apikey"
                            self.logged_out = mode is None
                            if self.account_changed is not None:
                                self.account_changed(self.logged_out)
            return msg
        return None

    def request_proof(self, proof_id, callback):
        if self.proof_request is not None:
            return
        self.proof_request = (proof_id, callback)
        self.send({'method': 'account/read', 'id': proof_id, 'params': {'refreshToken': False}})

    def finish_proof(self, can_restore):
        # First drain already buffered account notifications. A proof can arrive
        # before, alongside or after the quota response. Never wait for it.
        if self.proof_response is None:
            # A ready notification can arrive in a later pipe read. Coalesce
            # bursts and run the same one-shot check after draining the batch.
            if self.routing_check and self.routing_check[0] != self.routing_generation:
                _, check = self.routing_check
                self.routing_check = None
                check()
            return
        _, callback = self.proof_request
        reply = self.proof_response
        self.proof_request = self.proof_response = None
        identity = reply.get('result')
        callback(identity if isinstance(identity, dict) and 'error' not in reply else {}, can_restore)

    def message(self, timeout=None):
        deadline = self.deadline if timeout is None else time.monotonic() + timeout
        while True:
            if self.commands is not None and self.commands.stopping():
                raise _WatchStopped()
            if time.monotonic() >= deadline:
                if timeout is not None:
                    return None
                raise QuotaUnavailable('读取额度超时')
            msg = self._buffered_message(deadline)
            if msg is not None:
                return msg
            self.finish_proof(can_restore=True)
            remaining = deadline - time.monotonic()
            ready = {key.data for key, _ in self._select(remaining)} if remaining > 0 else set()
            if not ready:
                if timeout is not None:
                    return None
                raise QuotaUnavailable('读取额度超时')
            if 'credentials' in ready:
                self.credential_changed()
            if 'control' in ready:
                if self.commands.stopping():
                    raise _WatchStopped()
                if timeout is None:
                    self.commands.acknowledge_wake()
            if 'server' not in ready:
                if timeout is not None:
                    return None
                continue
            try:
                data = os.read(self.process.stdout.fileno(), 65536)
            except OSError as exc:
                raise QuotaUnavailable('Codex 连接失败') from exc
            if not data:
                raise QuotaUnavailable('Codex 已停止响应')
            if self._diagnostic is not None:
                self._diagnostic['stdout_bytes'] += len(data)
            self.buffer += data
            if len(self.buffer) > 2_000_000:
                raise QuotaUnavailable('额度响应格式异常')

    def response(self, request_id, *, rate_limits=False):
        while True:
            msg = self.message()
            if msg.get('id') == request_id:
                break
            self._remember_notification(msg)
        # RPCs are sequential. Drain complete lines already received so a
        # queued account change can invalidate this reply before publication.
        # Do not wait for another read or extend the request's deadline.
        while (pending := self._buffered_message(self.deadline)) is not None:
            self._remember_notification(pending)
        if time.monotonic() >= self.deadline:
            raise QuotaUnavailable('读取额度超时')
        self.finish_proof(can_restore=False)
        if rate_limits and 'error' in msg:
            raise QuotaUnavailable(_rate_limit_rpc_failure(msg['error']))
        if 'error' in msg or not isinstance(msg.get('result'), dict):
            raise QuotaUnavailable('Codex 未返回额度数据')
        return msg['result']

    def read_quota(self, request_id, include_details=False, proof=None):
        def is_api_key():
            generation = self.account_generation
            self.send({'method': 'account/read', 'id': 'quota-auth-mode', 'params': {'refreshToken': False}})
            account = self.response('quota-auth-mode').get('account')
            return (generation == self.account_generation and isinstance(account, dict)
                    and account.get('type') == 'apiKey')

        if self.api_key_mode:
            self.api_key_mode = is_api_key()
            if self.api_key_mode:
                raise QuotaUnavailable('API Key 模式')
        self.send({'method': 'account/rateLimits/read', 'id': request_id,
                   'params': {'excludeResetCreditDetails': not include_details}})
        if proof is not None and self.proof_request is None:
            # Queue local identity metadata behind the quota RPC, never ahead
            # of it. There is still only one rateLimits/read in flight.
            self.request_proof('restart-' + str(request_id), proof)
        try:
            return self.response(request_id, rate_limits=True)
        except QuotaUnavailable as exc:
            if str(exc) != 'Codex 登录不可用':
                raise
            # An auth rejection alone cannot distinguish a signed-out client from an API key.
            try:
                self.api_key_mode = is_api_key()
            except QuotaUnavailable:
                raise exc
            if self.api_key_mode:
                raise QuotaUnavailable('API Key 模式') from None
            raise

    def _remember_notification(self, msg):
        if self._diagnostic is not None and 'id' in msg:
            self._diagnostic['unmatched_replies'] += 1
        if msg.get('method') == 'account/rateLimits/updated':
            self.notifications = (self.notifications + [msg])[-100:]

    def close(self):
        self.proof_request = self.proof_response = self.routing_check = None
        if self.owns_selector:
            self.selector.close()
        else:
            self.selector.unregister(self.process.stdout)

    def usage_scope(self, salt, login_version):
        return salt, self.account_generation, self.routing_generation, login_version

    def cached_usage_key(self, scope):
        if self.usage_proof is not None and self.usage_proof[0] == scope:
            return self.usage_proof[1]

    def establish_usage_key(self, scope, request_id):
        if self.usage_proof is not None and self.usage_proof[0] == scope:
            return
        salt, generation, _, login_version = scope
        self.usage_proof = (scope, None)
        self.deadline = time.monotonic() + 0.5
        try:
            self.send({'method': 'account/read', 'id': request_id, 'params': {'refreshToken': False}})
            identity = usage_account_key(self.response(request_id), salt)
        except QuotaUnavailable:
            return
        if self.logged_out or generation != self.account_generation or login_version != _credential_file_version():
            return
        self.usage_proof = (self.usage_scope(salt, login_version), identity)


def _shutdown(process, rpc):
    if rpc is not None:
        rpc.close()
    for stream in (process.stdin, process.stdout):
        try:
            stream.close()
        except OSError:
            pass
    if process.poll() is None:
        try:
            process.terminate()
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def read_limits(codex_path=None, timeout=20):
    path = codex_path or find_codex()
    try:
        process = subprocess.Popen([path, 'app-server'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError as exc:
        raise QuotaUnavailable('无法启动 Codex CLI') from exc
    rpc = _RPCReader(process, time.monotonic() + timeout)
    try:
        rpc.send({'method': 'initialize', 'id': 0, 'params': {'clientInfo': {'name': 'codex_quota_widget', 'title': 'Codex Quota Widget', 'version': '1.0.0'}}})
        rpc.response(0)
        rpc.send({'method': 'initialized', 'params': {}})
        login = rpc.account_generation, _credential_file_version()
        try:
            result = rpc.read_quota(1)
        except QuotaUnavailable:
            if login != (rpc.account_generation, _credential_file_version()):
                raise QuotaUnavailable('Codex 账号已变更')
            raise
        if rpc.logged_out or login != (rpc.account_generation, _credential_file_version()):
            raise QuotaUnavailable('Codex 账号已变更')
        return normalize_limits(result, int(time.time()))
    finally:
        _shutdown(process, rpc)


def limits_changed(message, previous):
    """Rolling notifications are sparse hints; never publish them as full snapshots."""
    if message.get('method') != 'account/rateLimits/updated':
        return False
    params = message.get('params')
    update = params.get('rateLimits') if isinstance(params, dict) else None
    if not isinstance(update, dict):
        return False
    limit_id = update.get('limitId')
    if limit_id is not None and not isinstance(limit_id, str):
        return False
    buckets = previous.get('rateLimitsByLimitId')
    old = buckets.get(limit_id or 'codex') if isinstance(buckets, dict) else None
    if not isinstance(old, dict) or not old:
        old = previous.get('rateLimits')
    if not isinstance(old, dict):
        old = {}
    for field in ('primary', 'secondary'):
        incoming = update.get(field)
        if not isinstance(incoming, dict):
            continue
        prior_window = old.get(field)
        known = prior_window if isinstance(prior_window, dict) else {}
        for key in ('usedPercent', 'windowDurationMins', 'resetsAt'):
            value = incoming.get(key)
            if _number(value) and value != known.get(key):
                return True
    return False


def retry_interval(cadence, background_interval, timeouts, rate_limits, *, cold=False):
    if cold and not rate_limits and 1 <= timeouts <= len(COLD_RETRIES):
        return min(cadence, COLD_RETRIES[timeouts - 1])
    timeout_steps = min(max(0, timeouts - 1), 4)
    timeout_delay = min(MAX_BACKOFF, cadence * 2 ** timeout_steps)
    if not rate_limits:
        cap = BACKGROUND_TIMEOUT_CAP if cadence == background_interval else FOREGROUND_TIMEOUT_CAP
        return max(cadence, min(cap, timeout_delay))
    rate_limit_base = max(cadence, background_interval)
    rate_limit_delay = min(MAX_BACKOFF, rate_limit_base * 2 ** min(rate_limits - 1, 4))
    return max(rate_limit_base, rate_limit_delay, timeout_delay)


def watch_limits(codex_path=None, timeout=None, interval=FOREGROUND_INTERVAL, background_interval=BACKGROUND_INTERVAL,
                 control=None, emit=None, diagnostic=None, manual_interval=5, handle_sigterm=False, cache_dir=None):
    """Use one in-flight read and keep scheduled backoff across activity changes."""
    control = sys.stdin if control is None else control
    emit = emit or (lambda data: print(json.dumps(data, ensure_ascii=False, allow_nan=False), flush=True))
    path = codex_path or find_codex()
    cache = _RestartCache(cache_dir, path) if cache_dir else None
    first_timeout = FIRST_READ_TIMEOUT if timeout is None else timeout
    timeout = 6 if timeout is None else timeout
    desktop_source = os.environ.get('CODEX_QUOTA_SOURCE') == 'desktop'
    verified_fingerprint = os.environ.get('CODEX_QUOTA_DESKTOP_STAMP') if desktop_source else None
    commands = _WatchControl()
    selector = selectors.DefaultSelector()
    selector.register(commands, selectors.EVENT_READ, 'control')
    credential_wake = None
    if sys.platform == 'darwin':
        try:
            credential_wake = _CredentialWake()
            selector.register(credential_wake, selectors.EVENT_READ, 'credentials')
        except (OSError, RuntimeError):
            if credential_wake is not None:
                credential_wake.close()
                credential_wake = None

    def read_commands():
        try:
            for line in control:
                try:
                    command = json.loads(line)
                    if isinstance(command, dict):
                        commands.put(command)
                except (json.JSONDecodeError, UnicodeDecodeError):
                    pass
        except (OSError, ValueError):
            pass
        finally:
            commands.put({'stop': True})

    threading.Thread(target=read_commands, daemon=True).start()
    process, rpc = None, None
    active, next_read, next_connect, request_id, previous = True, 0, 0, 1, {}
    last_attempt, last_connect, failed = None, None, False
    waiting_for_sign_in = False
    last_success_at = None
    restored_until = None
    cold_retry = False
    last_success_login, request_login = None, None
    connection_login = connection_cli = None
    reconnect_guard = None
    observed_login = _credential_file_version()
    if cache and observed_login is None:
        cache.clear()
    account_read_at, account_state = None, None
    in_flight, current_id, sequence = 0, 0, 0
    next_reason = 'startup'
    manual_id = None
    detail_id = None
    timeout_episode = _TimeoutEpisode()
    rate_limit_count = 0
    path_retry_id, path_changed = None, False

    def trace(event, **fields):
        nonlocal sequence
        if diagnostic is None:
            return
        sequence += 1
        stamp, mono = _diagnostic_ms(), time.monotonic()
        record = {'type': 'quota_diagnostic', 'event': event, 'sequence': sequence,
                  'at_ms': round(stamp, 3), 'active': active, 'in_flight': in_flight,
                  'request_id': current_id, 'reader_pid': os.getpid(),
                  'clock': 'uptime-raw-ms' if sys.platform == 'darwin' else 'process-monotonic-ms',
                  'next_read_ms': round(stamp + (next_read - mono) * 1000, 3) if next_read else None,
                  'next_connect_ms': round(stamp + (next_connect - mono) * 1000, 3) if next_connect else None}
        record.update(commands.diagnostic())
        record.update(fields)
        try:
            diagnostic(record)
        except (OSError, ValueError):
            pass

    def apply_notifications(messages):
        nonlocal next_reason
        if failed:
            return
        if any(limits_changed(message, previous) for message in messages):
            # Quota-only hints share the next scheduled query.
            next_reason = 'notification'
            trace('refresh-applied', reason='notification', deferred=False)

    def invalidate_account(logged_out, *, clear_disk=True):
        nonlocal previous, last_success_at, last_success_login, account_state, restored_until, reconnect_guard
        nonlocal path_retry_id, path_changed
        path_retry_id, path_changed = None, False
        reconnect_guard = None
        restored_until = None
        if cache and clear_disk:
            cache.clear()
        previous, last_success_at, last_success_login = {}, None, None
        if account_state != logged_out:
            account_state = logged_out
            emit({'type': 'quota_account_changed', 'logged_out': logged_out})

    def account_changed(logged_out):
        nonlocal account_read_at, manual_id, detail_id
        invalidate_account(logged_out)
        if detail_id is not None and detail_id == manual_id:
            emit({'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': 'deferred'})
            manual_id = detail_id = None
        # Collect consecutive notifications and let any current request finish
        # before querying the new account. A logout has no immediate read.
        account_read_at = (None if logged_out else
                           max(time.monotonic() + 0.2, (last_attempt or 0) + manual_interval))

    def observe_credentials(version):
        nonlocal observed_login
        if version != observed_login:
            observed_login = version
            # File events can establish a change, but only the CLI can say
            # whether it is now signed out, for example with keyring storage.
            if version is not None or account_state is not True:
                account_changed(False)

    def verify_restart(server, scope, read_id):
        _, generation, routing, login = scope
        nonce = os.urandom(32).hex()
        initial_key = None

        def same_login():
            return (server is rpc and not server.logged_out and not server.api_key_mode
                    and generation == server.account_generation and login == _credential_file_version())

        def recheck():
            if not same_login() or current_id != read_id:
                return
            # Only metadata is re-read, on the same connection and deadline.
            # A second routing change cannot recursively schedule more reads.
            current = server.usage_scope(None, login)
            server.request_proof('restart-ready-' + str(read_id),
                                 lambda identity, restore: accept(identity, restore, current))

        def verified(identity, can_restore):
            nonlocal initial_key
            if not same_login():
                return
            initial_key = usage_account_key(identity, nonce)
            if routing != server.routing_generation:
                recheck()
                return
            server.routing_check = (routing, recheck)
            accept(identity, can_restore, scope)

        def accept(identity, can_restore, confirmed_scope):
            nonlocal restored_until, last_success_login
            if not same_login() or confirmed_scope != server.usage_scope(None, login):
                return
            confirmed_key = usage_account_key(identity, nonce)
            if initial_key and confirmed_key != initial_key:
                if confirmed_key is None and 'account' not in identity:
                    # A failed metadata call is not an account switch. Do not
                    # replace a live reading or trigger an extra quota read.
                    if restored_until is not None:
                        invalidate_account(False)
                    return
                # Do not associate a late quota reply with a different workspace.
                server.account_generation += 1
                account_changed(False)
                return
            before = cache.binding
            saved = cache.verify(identity, login, time.time())
            checked = _credential_file_version()
            if login != checked:
                observe_credentials(checked)
                return
            server.verified_scope = confirmed_scope
            salt = commands.usage_salt()
            if salt is not None:
                server.usage_proof = (server.usage_scope(salt, login), usage_account_key(identity, salt))
            # A missing/expired file gets a new random salt. Compare the
            # identity under the original salt, not two unrelated digests.
            if before and in_flight and (before[0] != login or usage_account_key(identity, before[1]) != before[2]):
                # Reconnection with a different user/workspace, even if the
                # login file stamp did not change. Drop any in-memory fallback.
                invalidate_account(False, clear_disk=False)
                return
            if current_id != read_id:
                return
            if not in_flight:
                # Both requests were sent in the same generation. The live
                # response won the race. Do not emit a second UI update.
                if last_success_at is not None and last_success_login == login:
                    cache.save(snapshot, login)
                return
            if saved and can_restore and last_success_at is None and restored_until is None:
                restored_until = cache.valid_until(saved)
                last_success_login = login
                emit(dict(saved, type='quota_restored'))
        return verified

    def credential_changed():
        credential_wake.rearm()
        observe_credentials(_credential_file_version())

    previous_sigterm = signal.signal(signal.SIGTERM, commands.terminate) if handle_sigterm else None
    try:
        trace('reader-start')
        while True:
            command = commands.take()
            if command['stop']:
                return
            now = time.monotonic()
            stale = last_success_at is None or now - last_success_at >= interval
            changed_activity = isinstance(command['active'], bool) and command['active'] != active
            if changed_activity:
                active = command['active']
            # Consume at most one local path signal for this failed read. Only
            # remove the excess timeout penalty, never issue a refresh intent.
            old_deadline = next_read
            path_signal = path_retry_id is not None and command['path_recovered'] == path_retry_id
            if path_signal:
                path_retry_id, path_changed = None, True
            if path_changed and (path_signal or changed_activity):
                next_read = next_connect = last_attempt + (interval if active else background_interval)
                if path_signal:
                    trace('refresh-applied', reason='path-change', deferred=next_read > now)
            elif changed_activity:
                # Cold retry deadlines do not change when focus changes.
                if failed and not cold_retry and active and timeout_episode.count and not rate_limit_count:
                    # Returning to Codex caps a pending background timeout from
                    # the original attempt, never from the latest focus change.
                    latest_attempt = max(last_attempt or 0, last_connect or 0)
                    next_read = next_connect = min(next_read, latest_attempt + max(interval, FOREGROUND_TIMEOUT_CAP))
                elif failed and not cold_retry and not active:
                    latest_attempt = max(last_attempt or 0, last_connect or 0)
                    next_read = next_connect = max(next_read, latest_attempt + background_interval)
                elif not failed and last_attempt is not None:
                    next_read = last_attempt + (interval if active else background_interval)
                    if active and not stale:
                        next_read = max(next_read, last_success_at + interval)
            if (path_changed or path_retry_id is not None) and old_deadline != next_read:
                emit({'type': 'quota_retry_delay', 'retry_in_seconds': round(max(0, next_read - now), 3)})
            foreground_refresh = changed_activity and active and stale
            manual_refresh = command['manual']
            earliest_refresh = last_attempt + manual_interval if last_attempt is not None else 0
            cooling_down = manual_refresh and now < earliest_refresh
            layout_refresh = command['refresh'] and not manual_refresh and active and stale
            # A disclosure click can wait for the normal minimum interval.
            accepted_manual = manual_refresh and not failed and (not cooling_down or command['credit_details'])
            refresh = not failed and (foreground_refresh or accepted_manual or layout_refresh)
            if refresh:
                # Invalidating a reading can make it stale just after a query.
                next_read = earliest_refresh
                next_reason = 'foreground' if foreground_refresh else 'refresh'
            if command['active'] is not None:
                trace('activity-applied', changed=changed_activity)
            if command['refresh']:
                trace('refresh-applied', deferred=not refresh or next_read > now)
            if command['manual_id'] is not None:
                if accepted_manual:
                    manual_id = command['manual_id']
                    detail_id = manual_id if command['credit_details'] else None
                else:
                    feedback = {'type': 'quota_refresh_feedback', 'id': command['manual_id'], 'outcome': 'cooldown'}
                    if failed:
                        feedback.update(outcome='retry-scheduled',
                                        retry_in_seconds=max(0, max(next_read, next_connect) - now))
                    emit(feedback)
            if detail_id is not None and manual_id == detail_id and not failed:
                next_read = min(next_read, earliest_refresh)
            # A new saved login resolves an authentication failure. Keep the
            # normal per-request cooldown and never shorten a rate-limit retry.
            if waiting_for_sign_in and account_read_at is not None and observed_login is not None:
                next_connect = account_read_at
                waiting_for_sign_in = failed = False
            if account_read_at is not None and not failed:
                next_read = account_read_at
                next_reason = 'notification'
            stage = 'idle'
            try:
                if rpc is None:
                    if time.monotonic() < next_connect:
                        ready = selector.select(max(0, next_connect - time.monotonic()))
                        if any(key.data == 'credentials' for key, _ in ready):
                            credential_changed()
                        continue
                    path_retry_id, path_changed = None, False
                    stage = 'initialize'
                    waiting_for_sign_in = False
                    last_connect = time.monotonic()
                    trace('connection-start')
                    connection_login = _credential_file_version()
                    connection_cli = _file_version(path) if cache else None
                    observe_credentials(connection_login)
                    executable = None
                    if desktop_source:
                        try:
                            executable = os.stat(path)
                        except OSError:
                            pass
                    fingerprint = None
                    if executable is not None:
                        seconds, nanoseconds = divmod(executable.st_ctime_ns, 1_000_000_000)
                        fingerprint = f'{executable.st_dev}:{executable.st_ino}:{seconds}:{nanoseconds}'
                    changed_executable = verified_fingerprint is not None and fingerprint != verified_fingerprint
                    try:
                        if changed_executable:
                            raise FileNotFoundError(errno.ENOENT, 'Desktop CLI needs verification')
                        process = subprocess.Popen([path, 'app-server'], stdin=subprocess.PIPE,
                                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                    except OSError as exc:
                        if changed_executable or not Path(path).is_file() or not os.access(path, os.X_OK):
                            # The native supervisor owns source discovery. Its
                            # existing retry schedule can resolve a moved,
                            # signed desktop CLI after this reader exits.
                            unavailable = {'status': 'unavailable', 'message': '找不到 Codex CLI',
                                           'stage': 'initialize', 'retain_previous': False}
                            # With a prior successful query and no failure backoff,
                            # the supervisor can check a replacement after the same cooldown.
                            if desktop_source and active and not failed and last_attempt is not None:
                                unavailable['desktop_retry_in_seconds'] = max(
                                    0.0, last_attempt + manual_interval - time.monotonic())
                            emit(unavailable)
                            return
                        if executable is not None and exc.errno in INVALID_EXECUTABLE_ERRORS:
                            # Identify the failed file for the native supervisor only.
                            # This record is separate from diagnostics and contains no path.
                            seconds, nanoseconds = divmod(executable.st_ctime_ns, 1_000_000_000)
                            emit({'status': 'unavailable', 'message': '无法启动 Codex CLI', 'stage': 'initialize',
                                  'retain_previous': False, 'failed_executable': {
                                      'device': executable.st_dev, 'inode': executable.st_ino,
                                      'change_seconds': seconds, 'change_nanoseconds': nanoseconds}})
                            return
                        raise QuotaUnavailable('无法启动 Codex CLI') from exc
                    experimental = commands.usage_salt() is not None or (cache is not None and connection_login is not None)
                    rpc = _RPCReader(process, last_connect + timeout, commands=commands,
                                     account_changed=account_changed, usage_enabled=experimental,
                                     selector=selector, credential_changed=credential_changed)
                    if diagnostic is not None:
                        rpc.begin_diagnostic()
                    params = {'clientInfo': {'name': 'codex_quota_widget', 'title': 'Codex Quota Widget', 'version': '1.1.0'}}
                    if experimental:
                        params['capabilities'] = {'experimentalApi': True}
                    rpc.send({'method': 'initialize', 'id': 0, 'params': params})
                    rpc.response(0)
                    rpc.send({'method': 'initialized', 'params': {}})
                    trace('connection-ready', server_pid=process.pid,
                          duration_ms=round((time.monotonic() - last_connect) * 1000, 3))
                    continue
                if time.monotonic() >= next_read:
                    salt = commands.usage_salt()
                    if salt is not None and not rpc.usage_enabled:
                        # Reconnect at a scheduled read when opting into workspace metadata.
                        _shutdown(process, rpc)
                        process, rpc = None, None
                        next_connect = 0
                        continue
                    request_login = _credential_file_version()
                    observe_credentials(request_login)
                    if request_login != connection_login:
                        # A different process may have changed the saved login
                        # without notifying this app-server. Do not reuse it.
                        _shutdown(process, rpc)
                        process, rpc = None, None
                        next_connect = 0
                        continue
                    stage = 'read'
                    account_read_at = None
                    request_generation = rpc.account_generation
                    usage_scope = rpc.usage_scope(salt, request_login) if salt is not None else None
                    usage_key = rpc.cached_usage_key(usage_scope) if usage_scope is not None else None
                    include_details = manual_id is not None and manual_id == detail_id
                    # The CLI may spend five extra seconds fetching optional credit rows.
                    read_timeout = first_timeout if last_success_at is None else timeout
                    rpc.deadline = time.monotonic() + read_timeout + (5 if include_details else 0)
                    current_id = request_id
                    request_id += 1
                    request_started = time.monotonic()
                    last_attempt = request_started
                    cadence = interval if active else background_interval
                    next_read = request_started + cadence
                    in_flight += 1
                    trace('request-start', reason=next_reason, server_pid=process.pid,
                          reset_details_excluded=not include_details)
                    next_reason = 'periodic'
                    if diagnostic is not None:
                        rpc.begin_diagnostic()
                    # Reset-credit details are a separate network lookup with a
                    # five-second timeout. Usage windows already contain the
                    # percentages and reset timestamps displayed by the widget.
                    scope = rpc.usage_scope(None, request_login)
                    proof = None
                    if cache and request_login is not None and rpc.verified_scope != scope and not rpc.api_key_mode:
                        proof = verify_restart(rpc, scope, current_id)
                    result = rpc.read_quota(current_id, include_details, proof)
                    current_login = _credential_file_version()
                    observe_credentials(current_login)
                    if request_generation != rpc.account_generation or request_login != current_login:
                        if rate_limit_count:
                            delay = retry_interval(cadence, background_interval, timeout_episode.count, rate_limit_count)
                            next_read = request_started + delay
                            next_reason = 'retry'
                        in_flight -= 1
                        trace('request-end', outcome='account-changed',
                              duration_ms=round((time.monotonic() - request_started) * 1000, 3))
                        rpc.notifications = []
                        if manual_id is not None and account_read_at is None:
                            outcome = 'auth-unavailable' if account_state is True else 'deferred'
                            emit({'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': outcome})
                            manual_id = None
                        continue
                    if rpc.logged_out:
                        raise QuotaUnavailable('Codex 登录不可用')
                    snapshot = normalize_limits(result, int(time.time()))
                    reconnect_guard = None
                    last_success_login = current_login
                    account_state = None
                    previous = {k: result[k] for k in ('rateLimits', 'rateLimitsByLimitId') if k in result}
                    failed = False
                    last_success_at = time.monotonic()
                    rate_limit_count = 0
                    in_flight -= 1
                    trace('request-end', outcome='ok',
                          duration_ms=round((time.monotonic() - request_started) * 1000, 3))
                    recovery = timeout_episode.recovered(time.monotonic())
                    if recovery is not None:
                        trace('timeout-recovered', **recovery)
                    usage_requested = salt is not None and salt == commands.usage_salt()
                    if usage_requested:
                        snapshot['usage_request_id'] = current_id
                        # This proof qualified the request when it started.
                        # Only reuse it for the same scope at publication.
                        confirmed_scope = rpc.usage_scope(salt, current_login)
                        if confirmed_scope != usage_scope:
                            usage_key = None
                        if usage_key is not None:
                            snapshot['usage_account_key'] = usage_key
                    restored_until = None
                    emit(snapshot)
                    if cache and rpc.verified_scope == rpc.usage_scope(None, current_login):
                        cache.save(snapshot, current_login)
                    if manual_id is not None:
                        feedback = {'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': 'ok'}
                        if include_details:
                            feedback.update(outcome='credit-details',
                                            credits=available_credit_details(result, time.time()))
                        emit(feedback)
                        manual_id = detail_id = None
                    if usage_requested and salt == commands.usage_salt():
                        # A later identity response could belong to a different
                        # account. It only qualifies future reads in its scope.
                        if usage_key is None and rpc.proof_request is None:
                            rpc.establish_usage_key(confirmed_scope, request_id)
                            request_id += 1
                        if (request_generation == rpc.account_generation and salt == commands.usage_salt()
                                and current_login == _credential_file_version()):
                            emit({'type': 'quota_usage_identity', 'request_id': current_id, 'account_key': usage_key})
                    notifications, rpc.notifications = rpc.notifications, []
                    apply_notifications(notifications)
                else:
                    msg = rpc.message(timeout=max(0, next_read - time.monotonic()))
                    if msg is not None:
                        apply_notifications([msg])
            except QuotaUnavailable as exc:
                response_ended = time.monotonic()
                current_login = _credential_file_version()
                observe_credentials(current_login)
                obsolete = (stage == 'read' and rpc is not None and
                            (request_generation != rpc.account_generation or request_login != current_login))
                if str(exc) == 'API Key 模式' and stage == 'read':
                    in_flight -= 1
                    trace('request-end', outcome='account-changed' if obsolete else 'api-key',
                          duration_ms=round((response_ended - request_started) * 1000, 3))
                    if not obsolete:
                        if cache:
                            cache.clear()
                        restored_until = None
                        previous, last_success_at, last_success_login = {}, None, None
                        failed, rate_limit_count = False, 0
                        emit({'status': 'unavailable', 'message': str(exc), 'retain_previous': False})
                    if manual_id is not None:
                        emit({'type': 'quota_refresh_feedback', 'id': manual_id,
                              'outcome': 'deferred' if obsolete else 'api-key'})
                        manual_id = detail_id = None
                    continue
                outcome = {'读取额度超时': 'timeout', 'Codex 连接失败': 'connection-failed',
                           'Codex 已停止响应': 'connection-closed', 'Codex 未返回额度数据': 'rpc-error',
                           'Codex 额度接口暂时不可用': 'transient-rpc-error', 'Codex 登录不可用': 'auth-unavailable',
                           'Codex 额度接口限流': 'rate-limited', '额度数据不可用': 'missing-windows',
                           '额度响应格式异常': 'invalid-response', '无法启动 Codex CLI': 'launch-failed'
                           }.get(str(exc), 'invalid-response')
                optional_failure = (stage == 'read' and include_details and
                                    outcome not in ('auth-unavailable', 'rate-limited'))
                if outcome == 'timeout' and not optional_failure:
                    detail_due = timeout_episode.timeout(response_ended, awaiting_first_live=last_success_at is None)
                    if diagnostic is not None and detail_due and rpc is not None:
                        trace('timeout-source', stage=stage,
                              consecutive_timeouts=timeout_episode.count,
                              source_records=timeout_episode.details, **rpc.timeout_diagnostic())
                elif not optional_failure:
                    timeout_episode = _TimeoutEpisode()
                # A different failure does not confirm the rate limit has cleared.
                if outcome == 'rate-limited':
                    rate_limit_count += 1
                # Reap the old server before the next attempt so its delayed
                # response cannot race a new request or accumulate work.
                if process is not None:
                    old_pid = process.pid
                    _shutdown(process, rpc)
                    trace('connection-closed', server_pid=old_pid,
                          cleanup_ms=round((time.monotonic() - response_ended) * 1000, 3))
                    # Login may change while waiting for the old process to
                    # exit. Invalidate it before publishing any cache decision.
                    login_after_cleanup = _credential_file_version()
                    if login_after_cleanup != current_login:
                        observe_credentials(login_after_cleanup)
                        obsolete = True
                # Carry forward only the original, verified reading. An initialize
                # timeout cannot prove identity or extend a snapshot's lifetime.
                if stage == 'read':
                    reconnect_guard = None
                    if (not obsolete and cache and cache.binding and connection_cli and rpc
                            and rpc.verified_scope == rpc.usage_scope(None, current_login)
                            and current_login == last_success_login == cache.binding[0]):
                        expiry = restored_until
                        if last_success_at is not None and last_success_at >= last_connect:
                            saved = cache._payload(snapshot, time.time())
                            expiry = cache.valid_until(saved) if saved else None
                        if expiry is not None:
                            reconnect_guard = (connection_cli, cache.binding, expiry)
                if optional_failure and not obsolete:
                    # A failed optional lookup cannot invalidate a healthy quota reading.
                    # Reap the old server above, then verify quota via a lightweight read.
                    process, rpc = None, None
                    next_read = next_connect = max(time.monotonic(), request_started + manual_interval)
                    next_reason = 'retry'
                    in_flight -= 1
                    trace('request-end', outcome=outcome, duration_ms=round((response_ended - request_started) * 1000, 3))
                    if manual_id is not None:
                        emit({'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': outcome})
                    manual_id = detail_id = None
                    continue
                retain_previous = (stage == 'read' and outcome in ('timeout', 'transient-rpc-error', 'rate-limited')
                                   and not obsolete
                                   and last_success_login is not None
                                   and request_login == last_success_login == current_login)
                if stage == 'initialize' and outcome == 'timeout' and reconnect_guard and not obsolete:
                    cli, binding, expiry = reconnect_guard
                    retain_previous = (time.time() < expiry and rpc is not None and not rpc.routing_generation
                                       and not rpc.account_generation and not rpc.logged_out and not rpc.api_key_mode
                                       and cli == connection_cli == _file_version(path)
                                       and binding == cache.binding and binding[0] == current_login == connection_login
                                       and current_login == last_success_login)
                if not retain_previous:
                    reconnect_guard = None
                    last_success_login = restored_until = None
                    if cache and outcome in ('auth-unavailable', 'invalid-response', 'missing-windows'):
                        cache.clear()
                process, rpc = None, None
                previous, failed = {}, True
                waiting_for_sign_in = outcome == 'auth-unavailable' and not rate_limit_count
                cadence = interval if active else background_interval
                if restored_until is not None and time.time() >= restored_until:
                    restored_until = None
                # A verified restart snapshot can be shown, but the new reader
                # has not reached the quota service until its first live read.
                cold_retry = (last_success_at is None and not rate_limit_count
                              and outcome == 'timeout' and timeout_episode.count <= len(COLD_RETRIES))
                delay = retry_interval(cadence, background_interval, timeout_episode.count, rate_limit_count,
                                       cold=cold_retry)
                attempt_at = last_attempt if stage == 'read' else last_connect
                next_read = next_connect = max(time.monotonic(), attempt_at + delay)
                next_reason = 'retry'
                if in_flight:
                    in_flight -= 1
                    trace('request-end', outcome=outcome,
                          retain_previous=retain_previous,
                          duration_ms=round((time.monotonic() - request_started) * 1000, 3),
                          response_ms=round((response_ended - request_started) * 1000, 3),
                          cleanup_ms=round((time.monotonic() - response_ended) * 1000, 3))
                backoff = cold_retry or rate_limit_count > 0 or timeout_episode.count >= 2
                trace('retry-scheduled', stage=stage, outcome=outcome, backoff_ms=delay * 1000 if backoff else None)
                if not obsolete:
                    failure = {'status': 'unavailable', 'message': str(exc), 'stage': stage,
                               'retain_previous': retain_previous,
                               'retry_in_seconds': round(max(0, max(next_read, next_connect) - time.monotonic()), 3)}
                    if (outcome == 'timeout' and stage == 'read' and last_success_at is not None
                            and not rate_limit_count and delay > cadence):
                        path_retry_id = current_id
                        failure['path_retry_id'] = path_retry_id
                    emit(failure)
                if manual_id is not None:
                    if obsolete:
                        outcome = 'auth-unavailable' if account_state is True else 'deferred'
                    emit({'type': 'quota_refresh_feedback', 'id': manual_id, 'outcome': outcome})
                    manual_id = None
    except _WatchStopped:
        return
    finally:
        try:
            if process is not None:
                _shutdown(process, rpc)
            selector.close()
            if credential_wake is not None:
                credential_wake.close()
            commands.close()
            if in_flight:
                in_flight -= 1
                trace('request-end', outcome='stopped',
                      duration_ms=round((time.monotonic() - request_started) * 1000, 3))
            trace('reader-stop')
        finally:
            if previous_sigterm is not None:
                signal.signal(signal.SIGTERM, previous_sigterm)


def main():
    try:
        if '--check-quota' in sys.argv[1:]:
            snapshot = read_limits(timeout=7)
            now = time.time()
            if not any(window['remaining_percent'] is not None and
                       (window['resets_at'] is None or now < window['resets_at'])
                       for window in snapshot['windows']):
                raise QuotaUnavailable('额度数据不可用')
            print('ok')
        elif '--watch' in sys.argv[1:]:
            watch_limits(diagnostic=lambda record: print(json.dumps(record, ensure_ascii=False, allow_nan=False), flush=True),
                         handle_sigterm=True, cache_dir=(
                             Path.home() / 'Library/Caches/com.wingsthy.codex.quotaoverlay'
                             if '--resume-quota' in sys.argv[1:] else None))
        else:
            print(json.dumps(read_limits(), ensure_ascii=False, allow_nan=False))
    except QuotaUnavailable as exc:
        if '--check-quota' in sys.argv[1:] and str(exc) == 'API Key 模式':
            print('api-key')
            return 0
        print(json.dumps({'status': 'unavailable', 'message': str(exc)}, ensure_ascii=False))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
