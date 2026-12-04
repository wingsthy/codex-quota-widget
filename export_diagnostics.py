#!/usr/bin/env python3
"""Export allowlisted public events, never raw OSLog/debug messages."""
import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import sys

STATES = {
    'permission': {'true', 'false'},
    'activity': {'true', 'false'},
    'quota-status': {'available', 'timeout', 'connection-failed', 'connection-closed', 'rpc-error',
                     'transient-rpc-error', 'auth-unavailable', 'missing-windows', 'invalid-response',
                     'launch-failed', 'cli-missing'},
    'placement': {'aligned', 'obstructed', 'indicatorUnavailable', 'mainIndicatorUnavailable', 'waitingForPermission', 'windowUnavailable', 'permissionRequired', 'notRunning'},
    'placement-reason': {'ax-interrupted', 'editor-missing', 'anchor-missing', 'pair-mismatch',
                         'model-hit-unavailable', 'model-hit-mismatch', 'model-hit-unconfirmed', 'no-free-gap',
                         'sidebar-covered'},
    'attachment': {'native-ring', 'model-button', 'question-card'},
    'background': {'visible', 'visible-screen-overlay-verified', 'covered', 'screen-overlay-unconfirmed',
                   'fallback-layout-or-space-change', 'fallback-exposure-budget', 'fallback-query-budget',
                   'fallback-anchor-unconfirmed', 'fallback-no-foreground-lease', 'fallback-stale-check',
                   'fallback-ordering-unconfirmed', 'fallback-screen-overlay-occluded', 'fallback-offscreen',
                   'fallback-windowMissing', 'fallback-geometryChanged', 'fallback-unavailable',
                   'fallback-app-unavailable', 'fallback-state-changed', 'fallback-ambiguous', 'fallback-ordering'},
}
EVENTS = set(STATES) | {'quota-started', 'presentation', 'routine-summary', 'timeout-source', 'timeout-recovered',
                       'lookup-slow', 'presentation-slow', 'anchor-slow', 'draw-slow', 'diagnostics-dropped',
                       'appearance-updated', 'operation-error'}
NUMBERS = {'count', 'elapsed_ms', 'gap_min_ms', 'gap_max_ms', 'duration_max_ms', 'in_flight_max', 'repeated',
           'consecutive_timeouts', 'source_records', 'select_ms', 'select_calls', 'send_ms', 'stdout_bytes',
           'messages', 'unmatched_replies', 'thread_cpu_ms', 'deadline_late_ms', 'episode_ms', 'max_call_ms',
           'wall_ms', 'cpu_ms', 'read_wall_ms', 'non_read_wall_ms', 'capacity'}
MAX_RECORDS = 10000
MAX_SCANNED = 100000
MAX_LINE = 65536


def sanitize(record):
    if not isinstance(record, dict):
        return None
    # Accept log records or public events only; no fallback to raw text.
    if 'eventMessage' in record:
        if record.get('subsystem') != 'com.wingsthy.codex.quotaoverlay':
            return None
        try:
            record = json.loads(record['eventMessage'])
        except (ValueError, TypeError):
            return None
    if not isinstance(record, dict) or record.get('type') != 'quota-overlay-event':
        return None
    event = record.get('event')
    if event not in EVENTS:
        return None
    result = {'event': event}
    if event in STATES:
        state = record.get('state')
        if state not in STATES[event]:
            return None
        result['state'] = state
    for key in NUMBERS:
        value = record.get(key)
        try:
            number = float(value) if isinstance(value, (str, float, int)) and not isinstance(value, bool) else None
        except ValueError:
            number = None
        if number is not None and math.isfinite(number) and 0 <= number <= 1e12:
            result[key] = number
    for key in ('ordered', 'on_screen', 'server_running'):
        if record.get(key) in ('true', 'false'):
            result[key] = record[key] == 'true'
    if record.get('source_hint') in ('no-stdout-reply', 'stdout-without-reply', 'unmatched-reply'):
        result['source_hint'] = record['source_hint']
    if record.get('stage') in ('read', 'initialize', 'idle'):
        result['stage'] = record['stage']
    if record.get('kind') in ('quotaStart', 'quotaEnd', 'quotaUnchanged', 'placementAligned', 'placementWork', 'placementIdentity'):
        result['kind'] = record['kind']
    return result


def collect(lines):
    events, omitted = [], 0
    for index, line in enumerate(lines):
        if len(events) >= MAX_RECORDS or index >= MAX_SCANNED:
            return events, omitted, True
        if len(line) > MAX_LINE:
            omitted += 1
            continue
        try:
            event = sanitize(json.loads(line))
        except (ValueError, TypeError):
            event = None
        if event is None:
            omitted += 1
        else:
            events.append(event)
    return events, omitted, False


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--last', choices=['15m', '1h', '6h', '24h'], default='1h')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args(argv)
    if args.output.exists():
        parser.error('Output already exists; choose a new filename.')
    if sys.platform != 'darwin':
        parser.error('Live log export requires macOS.')
    process = subprocess.Popen(['/usr/bin/log', 'show', '--last', args.last, '--style', 'ndjson',
                                '--info', '--predicate', 'subsystem == "com.wingsthy.codex.quotaoverlay"'],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        events, omitted, truncated = collect(process.stdout)
    finally:
        process.stdout.close()
        if process.poll() is None:
            process.terminate()
        process.wait()
    if process.returncode not in (0, -15) and not truncated:
        parser.error('Unable to read local logs; no raw diagnostic data was exported.')
    payload = {'format': 'codex-quota-diagnostics-v1', 'events': events,
               'omitted_records': omitted, 'truncated': truncated,
               'note': 'Allowlisted status/timing events only. No quota values, reset times, paths, PIDs, window geometry, credentials or raw debug text.'}
    descriptor = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, 'w') as stream:
        json.dump(payload, stream, ensure_ascii=False, indent=2, allow_nan=False)
        stream.write('\n')
    print('Sanitized diagnostics exported. Review the file before sharing.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
