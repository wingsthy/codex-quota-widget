#!/usr/bin/env python3
"""Read only the current Codex account's rate limits via its app-server."""
import json
import math
import os
import re
import selectors
import signal
import shutil
import stat
import subprocess
import sys
import time
import threading
from pathlib import Path

if sys.platform == 'darwin':
    import ctypes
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
            if http[1] in ('408', '429', '500', '502', '503', '504'):
                return 'Codex 额度接口暂时不可用'
        elif re.match(r'error sending request for url \(https?://', detail):
            return 'Codex 额度接口暂时不可用'
    return 'Codex 未返回额度数据'


class _WatchStopped(Exception):
    pass


class _TimeoutEpisode:
    """Bound detailed evidence to one record/minute, starting at timeout #2."""
    def __init__(self):
        self.count = 0
        self.started = None
        self.last_detail = None
        self.details = 0

    def timeout(self, now):
        self.count += 1
        if self.started is None:
            self.started = now
        if self.count < 2 or (self.last_detail is not None and now - self.last_detail < 60):
            return False
        self.last_detail = now
        self.details += 1
        return True

    def recovered(self, now):
        fields = {'consecutive_timeouts': self.count, 'source_records': self.details,
                  'episode_ms': round(max(0, now - self.started) * 1000, 3)} if self.count >= 2 else None
        self.__init__()
        return fields


class _WatchControl:
    """Keep only the latest activity state and one pending refresh intent."""
    def __init__(self):
        self._lock = threading.Lock()
        self._ready = threading.Event()
        self._active = None
        self._refresh = False
        self._stop = False
        self._received = 0
        self._coalesced = 0

    def put(self, command):
        with self._lock:
            self._received += 1
            if self._refresh and command.get('refresh') is True:
                self._coalesced += 1
            if isinstance(command.get('active'), bool):
                self._active = command['active']
            self._refresh = self._refresh or command.get('refresh') is True
            self._stop = self._stop or command.get('stop') is True
            self._ready.set()

    def take(self):
        with self._lock:
            command = {'active': self._active, 'refresh': self._refresh, 'stop': self._stop}
            self._active = None
            self._refresh = False
            self._ready.clear()
            return command

    def wait(self, timeout):
        self._ready.wait(timeout)

    def diagnostic(self):
        with self._lock:
            return {'pending_refresh': self._refresh, 'controls_received': self._received,
                    'coalesced_refreshes': self._coalesced}

    def stopping(self):
        with self._lock:
            return self._stop


def _number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def normalize_limits(result, fetched_at):
    if not isinstance(result, dict):
        raise QuotaUnavailable('额度数据不可用')
    buckets = result.get('rateLimitsByLimitId')
    if not isinstance(buckets, dict) or not buckets:
        legacy = result.get('rateLimits')
        if not isinstance(legacy, dict):
            raise QuotaUnavailable('额度数据不可用')
        buckets = {legacy.get('limitId') or 'codex': legacy}
    windows = []
    for bucket_id in sorted(buckets, key=lambda key: (key != 'codex', str(key))):
        bucket = buckets[bucket_id]
        if not isinstance(bucket, dict):
            continue
        for field in ('primary', 'secondary'):
            window = bucket.get(field)
            if not isinstance(window, dict):
                continue
            used = window.get('usedPercent')
            duration = window.get('windowDurationMins')
            reset = window.get('resetsAt')
            remaining = math.floor(max(0.0, min(100.0, 100.0 - used))) if _number(used) else None
            label = bucket.get('limitName')
            windows.append({
                'bucket': str(bucket_id),
                'label': label if isinstance(label, str) and label else None,
                'window_minutes': int(duration) if _number(duration) and duration > 0 else None,
                'remaining_percent': remaining,
                'resets_at': int(reset) if _number(reset) and reset > 0 else None,
            })
    if not windows:
        raise QuotaUnavailable('额度数据不可用')
    return {'status': 'ok', 'fetched_at': fetched_at, 'windows': windows}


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


def _credential_file_version():
    # Only compare filesystem metadata. Never read or export credentials.
    # If the login's file cannot be verified, do not offer the old reading.
    try:
        home = Path(os.environ['CODEX_HOME']).expanduser() if os.environ.get('CODEX_HOME') else Path.home() / '.codex'
        info = (home / 'auth.json').stat()
    except (OSError, RuntimeError, ValueError):
        return None
    if not stat.S_ISREG(info.st_mode):
        return None
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


class _RPCReader:
    def __init__(self, process, deadline, cancelled=None):
        self.process = process
        self.deadline = deadline
        self.buffer = b''
        self.selector = selectors.DefaultSelector()
        self.selector.register(process.stdout, selectors.EVENT_READ)
        self.notifications = []
        self.account_updated = False
        self.cancelled = cancelled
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

    def message(self, timeout=None):
        deadline = self.deadline if timeout is None else time.monotonic() + timeout
        while True:
            if self.cancelled is not None and self.cancelled():
                raise _WatchStopped()
            if time.monotonic() >= deadline:
                if timeout is not None:
                    return None
                raise QuotaUnavailable('读取额度超时')
            while b'\n' in self.buffer:
                line, self.buffer = self.buffer.split(b'\n', 1)
                try:
                    msg = json.loads(line)
                except (json.JSONDecodeError, UnicodeDecodeError):
                    continue
                if not isinstance(msg, dict):
                    continue
                if self._diagnostic is not None:
                    self._diagnostic['messages'] += 1
                if msg.get('method') == 'account/updated':
                    self.account_updated = True
                return msg
            remaining = deadline - time.monotonic()
            wait = min(0.2, remaining) if self.cancelled is not None else remaining
            if remaining > 0 and self._select(wait):
                pass
            elif self.cancelled is not None and remaining > 0:
                continue
            else:
                if timeout is not None:
                    return None
                raise QuotaUnavailable('读取额度超时')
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
            if msg.get('id') != request_id:
                if self._diagnostic is not None and 'id' in msg:
                    self._diagnostic['unmatched_replies'] += 1
                if msg.get('method') in ('account/rateLimits/updated', 'account/updated'):
                    self.notifications = (self.notifications + [msg])[-100:]
                continue
            if rate_limits and 'error' in msg:
                raise QuotaUnavailable(_rate_limit_rpc_failure(msg['error']))
            if 'error' in msg or not isinstance(msg.get('result'), dict):
                raise QuotaUnavailable('Codex 未返回额度数据')
            return msg['result']

    def close(self):
        self.selector.close()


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
        rpc.send({'method': 'account/rateLimits/read', 'id': 1,
                  'params': {'excludeResetCreditDetails': True}})
        return normalize_limits(rpc.response(1, rate_limits=True), int(time.time()))
    finally:
        _shutdown(process, rpc)


def limits_changed(message, previous):
    """Rolling notifications are sparse hints; never publish them as full snapshots."""
    if message.get('method') == 'account/updated':
        return True
    if message.get('method') != 'account/rateLimits/updated':
        return False
    params = message.get('params')
    update = params.get('rateLimits') if isinstance(params, dict) else None
    if not isinstance(update, dict):
        return False
    buckets = previous.get('rateLimitsByLimitId') or {}
    old = buckets.get(update.get('limitId') or 'codex') if isinstance(buckets, dict) else None
    old = old or previous.get('rateLimits') or {}
    for field in ('primary', 'secondary'):
        incoming = update.get(field)
        if not isinstance(incoming, dict):
            continue
        known = old.get(field) or {}
        for key in ('usedPercent', 'windowDurationMins', 'resetsAt'):
            value = incoming.get(key)
            if value is not None and value != known.get(key):
                return True
    return False


def watch_limits(codex_path=None, timeout=4, interval=5, background_interval=60,
                 control=None, emit=None, diagnostic=None):
    """Use one in-flight read and retry on the same bounded polling cadence."""
    control = sys.stdin if control is None else control
    emit = emit or (lambda data: print(json.dumps(data, ensure_ascii=False, allow_nan=False), flush=True))
    commands = _WatchControl()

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
    path = codex_path or find_codex()
    process, rpc = None, None
    active, next_read, next_connect, request_id, previous = True, 0, 0, 1, {}
    last_attempt, last_connect, failed = None, None, False
    last_success_login, request_login = None, None
    in_flight, current_id, sequence = 0, 0, 0
    next_reason = 'startup'
    timeout_episode = _TimeoutEpisode()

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

    trace('reader-start')
    try:
        while True:
            command = commands.take()
            if command['stop']:
                return
            refresh = command['refresh']
            changed_activity = False
            if isinstance(command['active'], bool) and command['active'] != active:
                active = command['active']
                changed_activity = True
                refresh = refresh or active
                if last_attempt is not None:
                    next_read = last_attempt + (interval if active else background_interval)
                if rpc is None and last_connect is not None:
                    next_connect = min(next_connect, last_connect + (interval if active else background_interval))
            # Failure cooldown also covers a burst of manual/layout refreshes.
            if refresh and not failed:
                next_read = 0
                next_reason = 'foreground' if changed_activity and active else 'refresh'
            if command['active'] is not None:
                trace('activity-applied', changed=changed_activity)
            if command['refresh']:
                trace('refresh-applied', deferred=failed)
            stage = 'idle'
            try:
                if rpc is None:
                    if time.monotonic() < next_connect:
                        commands.wait(max(0, next_connect - time.monotonic()))
                        continue
                    stage = 'initialize'
                    last_connect = time.monotonic()
                    trace('connection-start')
                    try:
                        process = subprocess.Popen([path, 'app-server'], stdin=subprocess.PIPE,
                                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                    except OSError as exc:
                        raise QuotaUnavailable('无法启动 Codex CLI') from exc
                    rpc = _RPCReader(process, last_connect + timeout, cancelled=commands.stopping)
                    if diagnostic is not None:
                        rpc.begin_diagnostic()
                    rpc.send({'method': 'initialize', 'id': 0, 'params': {'clientInfo': {'name': 'codex_quota_widget', 'title': 'Codex Quota Widget', 'version': '1.1.0'}}})
                    rpc.response(0)
                    rpc.send({'method': 'initialized', 'params': {}})
                    trace('connection-ready', server_pid=process.pid,
                          duration_ms=round((time.monotonic() - last_connect) * 1000, 3))
                    # Reconnection can finish during the existing retry wait.
                    # Quota reads still wait for their scheduled cadence.
                    continue
                if time.monotonic() >= next_read:
                    stage = 'read'
                    request_login = _credential_file_version()
                    rpc.deadline = time.monotonic() + timeout
                    current_id = request_id
                    request_id += 1
                    request_started = time.monotonic()
                    last_attempt = request_started
                    next_read = request_started + (interval if active else background_interval)
                    in_flight += 1
                    trace('request-start', reason=next_reason, server_pid=process.pid,
                          reset_details_excluded=True)
                    next_reason = 'periodic'
                    if diagnostic is not None:
                        rpc.begin_diagnostic()
                    # Reset-credit details are a separate network lookup with a
                    # five-second timeout. Usage windows already contain the
                    # percentages and reset timestamps displayed by the widget.
                    rpc.send({'method': 'account/rateLimits/read', 'id': current_id,
                              'params': {'excludeResetCreditDetails': True}})
                    result = rpc.response(current_id, rate_limits=True)
                    snapshot = normalize_limits(result, int(time.time()))
                    last_success_login = (request_login if request_login == _credential_file_version()
                                          and not rpc.account_updated else None)
                    rpc.account_updated = False
                    previous, failed = result, False
                    in_flight -= 1
                    trace('request-end', outcome='ok',
                          duration_ms=round((time.monotonic() - request_started) * 1000, 3))
                    recovery = timeout_episode.recovered(time.monotonic())
                    if recovery is not None:
                        trace('timeout-recovered', **recovery)
                    emit(snapshot)
                    notifications, rpc.notifications = rpc.notifications, []
                    if any(limits_changed(msg, previous) for msg in notifications):
                        next_read = min(next_read, time.monotonic() + 0.2)
                        next_reason = 'notification'
                        trace('refresh-applied', reason='notification', deferred=False)
                else:
                    msg = rpc.message(timeout=min(0.2, max(0, next_read - time.monotonic())))
                    if msg is not None and not failed and limits_changed(msg, previous):
                        next_read = min(next_read, time.monotonic() + 0.2)
                        next_reason = 'notification'
                        trace('refresh-applied', reason='notification', deferred=False)
            except QuotaUnavailable as exc:
                response_ended = time.monotonic()
                if str(exc) == '读取额度超时':
                    detail_due = timeout_episode.timeout(response_ended)
                    if diagnostic is not None and detail_due and rpc is not None:
                        trace('timeout-source', stage=stage,
                              consecutive_timeouts=timeout_episode.count,
                              source_records=timeout_episode.details, **rpc.timeout_diagnostic())
                else:
                    timeout_episode = _TimeoutEpisode()
                retain_previous = (stage == 'read' and str(exc) in (
                                       '读取额度超时', 'Codex 额度接口暂时不可用')
                                   and rpc is not None and not rpc.account_updated
                                   and last_success_login is not None
                                   and request_login == last_success_login == _credential_file_version())
                if not retain_previous:
                    last_success_login = None
                # Reap the old server before the next attempt so its delayed
                # response cannot race a new request or accumulate work.
                if process is not None:
                    old_pid = process.pid
                    _shutdown(process, rpc)
                    trace('connection-closed', server_pid=old_pid,
                          cleanup_ms=round((time.monotonic() - response_ended) * 1000, 3))
                process, rpc = None, None
                previous, failed = {}, True
                if stage == 'read':
                    next_connect = time.monotonic()
                else:
                    next_connect = max(time.monotonic(), (last_connect or 0) +
                                       (interval if active else background_interval))
                next_reason = 'retry'
                outcome = {'读取额度超时': 'timeout', 'Codex 连接失败': 'connection-failed',
                           'Codex 已停止响应': 'connection-closed', 'Codex 未返回额度数据': 'rpc-error',
                           'Codex 额度接口暂时不可用': 'transient-rpc-error', 'Codex 登录不可用': 'auth-unavailable',
                           '额度数据不可用': 'missing-windows', '额度响应格式异常': 'invalid-response',
                           '无法启动 Codex CLI': 'launch-failed'}.get(str(exc), 'invalid-response')
                if in_flight:
                    in_flight -= 1
                    trace('request-end', outcome=outcome,
                          retain_previous=retain_previous,
                          duration_ms=round((time.monotonic() - request_started) * 1000, 3),
                          response_ms=round((response_ended - request_started) * 1000, 3),
                          cleanup_ms=round((time.monotonic() - response_ended) * 1000, 3))
                trace('retry-scheduled', stage=stage, outcome=outcome)
                emit({'status': 'unavailable', 'message': str(exc), 'stage': stage,
                      'retain_previous': retain_previous,
                      'retry_in_seconds': round(max(0, max(next_read, next_connect) - time.monotonic()), 3)})
    except _WatchStopped:
        return
    finally:
        if process is not None:
            _shutdown(process, rpc)
        if in_flight:
            in_flight -= 1
            trace('request-end', outcome='stopped',
                  duration_ms=round((time.monotonic() - request_started) * 1000, 3))
        trace('reader-stop')


def main():
    try:
        if '--watch' in sys.argv[1:]:
            def terminate(_signal, _frame):
                raise SystemExit(0)
            signal.signal(signal.SIGTERM, terminate)
            watch_limits(diagnostic=lambda record: print(json.dumps(record, ensure_ascii=False, allow_nan=False), flush=True))
        else:
            print(json.dumps(read_limits(), ensure_ascii=False, allow_nan=False))
    except QuotaUnavailable as exc:
        print(json.dumps({'status': 'unavailable', 'message': str(exc)}, ensure_ascii=False))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
