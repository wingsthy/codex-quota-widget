#!/usr/bin/env python3
"""Compare the shipped diagnostic sanitizer with the Swift fixture exporter."""
import argparse
import datetime
import importlib.util
import json
from pathlib import Path
import statistics
import subprocess
import tempfile
import time
import zipfile
from uuid import uuid4


POLICY_FIELDS = dict(states='STATES', events='EVENTS', numbers='NUMBERS', recoveryNumbers='RECOVERY_NUMBERS',
                     recoveryValues='RECOVERY_VALUES', maxRecords='MAX_RECORDS', maxScanned='MAX_SCANNED',
                     maxLine='MAX_LINE', eventLabels='EVENT_LABELS', stateLabels='STATE_LABELS', detailLabels='DETAIL_LABELS')

PYTHON_EXPORT = """import importlib.util,io,json,sys
spec=importlib.util.spec_from_file_location('export_diagnostics',sys.argv[1])
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
items,omitted,truncated=module.collect(sys.stdin,include_timing=sys.argv[2]=='text')
if sys.argv[2]=='text':
    module.write_text(sys.stdout,items,omitted,truncated,'1h',language=sys.argv[3])
else:
    print(json.dumps(dict(format='codex-quota-diagnostics-v1',events=items,omitted_records=omitted,truncated=truncated,
          note='Allowlisted status/timing events only. Instance numbers are local to this export. No quota values, reset times, paths, PIDs, window geometry, credentials or raw debug text.'),ensure_ascii=False))
"""


def policy_for(source, language):
    loader = importlib.util.spec_from_file_location('export_diagnostics', source)
    module = importlib.util.module_from_spec(loader)
    # Derive rules from the signed payload without writing Python bytecode into it.
    exec(compile(source.read_bytes(), str(source), 'exec'), vars(module))
    policy = {key: getattr(module, value) for key, value in POLICY_FIELDS.items()}
    policy['language'] = language
    if language == 'en':
        policy.update(eventLabels=module.ENGLISH_EVENTS, stateLabels=module.ENGLISH_STATES,
                      detailLabels=module.ENGLISH_DETAILS)
    return policy


def fixture(count, step=datetime.timedelta(milliseconds=2)):
    cases = [
        dict(event='placement-recovery', state='result', trigger='recovery', anchor='model-button',
             reason='superseded', outcome='aligned', queue_ms='1.2', attempt='2', sidebar='false'),
        dict(event='quota-status', state='rate-limited', backoff_ms=60000, remaining=99),
        dict(event='presentation', ordered='true', on_screen='false'),
        dict(event='timeout-source', source_hint='stdout-without-reply', stage='read', select_ms='0.123',
             server_running='true', messages=True, deadline_late_ms='NaN'),
        dict(event='placement-reason', state='PRIVATE-INVALID-STATE'),
        dict(event='presentation', ordered='false', on_screen='false'),
        dict(event='background', state='visible-screen-overlay-verified', elapsed_ms='2.125'),
    ]
    result = ['not JSON', json.dumps({'type': 'quota-overlay-event', 'event': 'quota-started', 'count': 'x' * 70_000})]
    start = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
    for index in range(count):
        moment = start + step * index
        timestamp = moment.strftime('%Y-%m-%d %H:%M:%S.%f%z')
        fields = dict(cases[index % len(cases)], type='quota-overlay-event', key='PRIVATE-KEY',
                      path='/PRIVATE-PATH', request_body='PRIVATE-RESPONSE')
        wrapper = dict(eventMessage=json.dumps(fields), timestamp=timestamp, processID=4001 + index % 3,
                       bootUUID='PRIVATE-BOOT', subsystem='com.wingsthy.codex.quotaoverlay')
        if index % 13 == 0:
            wrapper['subsystem'] = 'unrelated'
        result.append(json.dumps(wrapper))
    return ('\n'.join(result) + '\n').encode()


def recovery_fixture():
    rows = []
    for index, timestamp in enumerate([
            '2026-01-01 00:00:00.123450+0000', '2026-01-01 08:00:00.124930+08:00',
            '2025-12-31 18:00:00.126Z', '2026-01-01 00:00:00.128Z',
            '2026-01-01 00:00:00.1+00:00', '2026-02-30 00:00:00.100+0000',
            '2026-01-01 00:00:00.131+0000', '2026-01-01 00:00:00.123950+0000',
            '2026-01-01 00:00:00.124950+0000', '2026-01-01 00:00:00.124950+2460',
            '2028-02-29 00:00:00.124950+0000', '2100-02-29 00:00:00.125+0000',
            '2026-01-01 24:00:00.125+0000']):
        fields = dict(type='quota-overlay-event', event='placement-recovery', state='result',
                      trigger='anchor-watch', periodic='true', editor='true', fresh_anchor='true',
                      attempt=str(index + 1), outcome='aligned', anchor='native-ring',
                      reason='PRIVATE-REJECTION', process='PRIVATE-PID', remaining=99)
        if index == 1:
            fields.update(periodic='false', trigger='ax', reason='menu-covered', outcome='obstructed',
                          menu_probe='retained', menu_opened='true', menu_closed='false', gap_points=4, gap_hits=3)
        if index == 2:
            fields.update(event='presentation', ordered='true', on_screen='false')
        if index == 3:
            fields.update(periodic='PRIVATE-FLAG')
        if index == 6:
            fields.update(periodic=True)
        rows.append(dict(eventMessage=json.dumps(fields), subsystem='com.wingsthy.codex.quotaoverlay',
                         processID=1024, bootUUID='PRIVATE-BOOT', timestamp=timestamp))
    return ('\n'.join(map(json.dumps, rows)) + '\n').encode()


def compare(data, mode, language, commands, runs, validate=None):
    elapsed = {implementation: [] for implementation in commands}
    for _ in range(runs):
        output = {}
        for implementation, command in commands.items():
            start = time.monotonic()
            result = subprocess.run(command, input=data, check=True, capture_output=True, timeout=20)
            elapsed[implementation].append((time.monotonic() - start) * 1000)
            assert b'PRIVATE-' not in result.stdout
            output[implementation] = json.loads(result.stdout) if mode == 'json' else result.stdout
        if output['python'] != output['swift']:
            line_count = data.count(b'\n')
            raise AssertionError(f'{language} {mode} export mismatch for {line_count} input records')
        if validate is not None:
            validate(output['python'])
    return {key: round(statistics.median(values), 3) for key, values in elapsed.items()}


def unified_log_fixture(workspace):
    source = Path(__file__).resolve().parent
    binary = workspace / 'QuotaUnifiedLogFixture'
    subprocess.run(['swiftc', source.parent / 'DiagnosticLog.swift', source / 'UnifiedLogFixture.swift', '-o', binary],
                   check=True, timeout=30)
    category = 'quota-fixture-' + uuid4().hex
    pids = set()
    for _ in range(2):
        with subprocess.Popen([binary, category]) as process:
            pids.add(process.pid)
            try:
                status = process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                raise
            if status != 0:
                raise RuntimeError('Could not emit the scoped Unified Logging fixtures')
    subsystem = 'com.wingsthy.codex.quotaoverlay'
    predicate = f'subsystem == "{subsystem}" AND category == "{category}"'
    for _ in range(4):
        capture = subprocess.run(['/usr/bin/log', 'show', '--last', '1m', '--style', 'ndjson', '--info',
                                  '--predicate', predicate], check=True, capture_output=True, timeout=12)
        rows = [json.loads(line) for line in capture.stdout.splitlines() if line]
        scoped = [row for row in rows if row.get('category') == category and row.get('subsystem') == subsystem]
        if len(scoped) == 10 and {row.get('processID') for row in scoped} == pids:
            assert all(isinstance(row.get('bootUUID'), str) and isinstance(row.get('timestamp'), str) for row in scoped)
            return capture.stdout
        time.sleep(0.25)
    raise AssertionError('Unified Logging did not return all ten scoped fixture entries')


def validate_unified_export(mode, language, report):
    if mode == 'text':
        assert b'+0.000s' in report
        if language == 'en':
            assert b'Instance 2' in report and b'Missing anchor recheck' in report
            assert b'Includes scheduled fallback Yes' in report and b'Time unknown' not in report
        else:
            assert '实例 2'.encode() in report and '缺失锚点复查'.encode() in report
            assert '包含定时兜底 是'.encode() in report and '时间未知' not in report.decode()
        return
    assert report['truncated'] is False
    assert len(report['events']) == 8
    for instance in (1, 2):
        events = {row['event']: row for row in report['events'] if row['instance'] == instance}
        assert set(events) == {'placement-recovery', 'timeout-source', 'presentation', 'quota-started'}
        recovery = events['placement-recovery']
        assert recovery['trigger'] == 'anchor-watch' and recovery['periodic'] is True
        assert events['quota-started'] == {'event': 'quota-started', 'instance': instance}
        assert events['timeout-source']['source_hint'] == 'no-stdout-reply'
        assert events['presentation']['on_screen'] is True


def module_archive(destination, entries):
    raw_bytes = 0
    with zipfile.ZipFile(destination, 'w', compresslevel=9, compression=zipfile.ZIP_DEFLATED) as archive:
        for namespace, source in entries:
            members = list(source.rglob('*')) if source.is_dir() else [source]
            for path in members:
                name = f'{namespace}/{path.relative_to(source)}' if source.is_dir() else namespace
                if path.is_symlink():
                    content = str(path.readlink()).encode()
                    info = zipfile.ZipInfo(name)
                    info.create_system = 3
                    info.external_attr = 0o120777 << 16
                    archive.writestr(info, content)
                    raw_bytes += len(content)
                elif path.is_file():
                    archive.write(path, name)
                    raw_bytes += path.stat().st_size
    return {'bytes': raw_bytes, 'compressed_bytes': destination.stat().st_size}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path, required=True)
    parser.add_argument('--candidate-swift', type=Path, required=True)
    parser.add_argument('--unified-log', action='store_true', help='Also verify events from a scoped system log fixture')
    args = parser.parse_args()
    installed_resources = args.baseline.resolve() / 'Contents/Resources'
    swift = args.candidate_swift.resolve()
    runtime = installed_resources / 'Python'
    python = runtime / 'bin/python3'
    exporter = installed_resources / 'export_diagnostics.py'
    with tempfile.TemporaryDirectory(prefix='quota-export-comparison-') as workspace:
        root = Path(workspace)
        rules = {lang: root / f'export-policy-{lang}.json' for lang in ('zh-CN', 'en')}
        for lang, path in rules.items():
            path.write_text(json.dumps(policy_for(exporter, lang), default=sorted, ensure_ascii=False), encoding='utf-8')

        def commands(mode, lang):
            return dict(python=[python, '-I', '-S', '-B', '-c', PYTHON_EXPORT, exporter, mode, lang],
                        swift=[swift, '--export-fixture', rules[lang], mode, '1h'])

        modes = [('json', 'zh-CN'), ('text', 'zh-CN'), ('text', 'en')]
        edge_cases = recovery_fixture()
        for mode, lang in modes:
            compare(edge_cases, mode, lang, commands(mode, lang), runs=1)
        print(json.dumps(dict(recovery_export_contract='pass', formats=['json', 'zh-CN text', 'en text'])), flush=True)
        def validate_latest(report):
            assert report['truncated'] and len(report['events']) == limit
            assert report['omitted_records'] == 2
            assert report['events'][-1] == {'event': 'placement-reason', 'state': 'menu-covered'}

        limit = json.loads(rules['zh-CN'].read_text(encoding='utf-8'))['maxRecords']
        old = b'{"type":"quota-overlay-event","event":"placement","state":"aligned"}\n'
        latest = b'{"type":"quota-overlay-event","event":"placement-reason","state":"menu-covered"}\n'
        deep = '[' * 1500 + '0' + ']' * 1500
        wrapped = json.dumps({'subsystem': 'com.wingsthy.codex.quotaoverlay', 'eventMessage': deep})
        input_rows = (deep + '\n' + wrapped + '\n').encode() + old * limit + latest
        compare(input_rows, 'json', 'zh-CN', commands('json', 'zh-CN'), runs=1, validate=validate_latest)
        print(json.dumps(dict(recent_export_contract='pass', exported=limit, skipped_malformed=2)), flush=True)
        if args.unified_log:
            data = unified_log_fixture(root)
            for mode, lang in modes:
                compare(data, mode, lang, commands(mode, lang), runs=1,
                        validate=lambda report: validate_unified_export(mode, lang, report))
            print(json.dumps(dict(unified_log_fixture='pass', fixture_processes=2, exported=8)), flush=True)
        for count in (64, 15_000):
            data = fixture(count)
            for mode, lang in modes:
                medians = compare(data, mode, lang, commands(mode, lang), runs=3)
                print(json.dumps(dict(rows=count, format=mode, language=lang, matched=True, median_ms=medians)), flush=True)
        sparse = fixture(15_000, step=datetime.timedelta(seconds=2))
        medians = compare(sparse, 'text', 'zh-CN', commands('text', 'zh-CN'), runs=3)
        print(json.dumps(dict(rows=15_000, format='text', language='zh-CN', spacing_seconds=2,
                              matched=True, median_ms=medians)), flush=True)
        python_size = module_archive(root / 'python.zip', [('Python', runtime),
            ('quota_reader.py', installed_resources / 'quota_reader.py'), ('export_diagnostics.py', exporter)])
        swift_size = module_archive(root / 'swift.zip', [('swift-quota-reader', swift)] + [(path.name, path) for path in rules.values()])
        print(json.dumps(dict(python_modules=python_size, swift_prototype_modules=swift_size)), flush=True)


if __name__ == '__main__':
    main()
