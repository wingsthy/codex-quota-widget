#!/usr/bin/env python3
"""Export allowlisted public events, never raw OSLog/debug messages."""
import argparse
from collections import deque
from datetime import datetime
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys

STATES = {
    'permission': {'true', 'false'},
    'overlay-instance': {'duplicate-blocked', 'lock-unavailable'},
    'activity': {'true', 'false'},
    'quota-status': {'restored', 'available', 'timeout', 'connection-failed', 'connection-closed', 'rpc-error',
                     'transient-rpc-error', 'rate-limited', 'auth-unavailable', 'missing-windows', 'invalid-response',
                     'launch-failed', 'cli-missing'},
    'quota-backoff': {'timeout', 'rate-limited'},
    'placement': {'aligned', 'obstructed', 'indicatorUnavailable', 'mainIndicatorUnavailable', 'waitingForPermission', 'windowUnavailable', 'permissionRequired', 'notRunning'},
    'placement-reason': {'ax-interrupted', 'editor-missing', 'anchor-missing', 'pair-mismatch',
                         'model-hit-unavailable', 'model-hit-mismatch', 'model-hit-unconfirmed', 'no-free-gap',
                         'sidebar-covered', 'menu-covered'},
    'placement-recovery': {'scheduled', 'fired', 'cancelled', 'skipped', 'stopped', 'result'},
    'placement-gap': {'missing', 'realigned'},
    'attachment': {'native-ring', 'model-button', 'question-card', 'question-card-without-footer'},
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
           'foreground_interval_s', 'background_interval_s', 'request_timeout_s', 'first_read_timeout_s', 'backoff_ms',
           'consecutive_timeouts', 'source_records', 'select_ms', 'select_calls', 'send_ms', 'stdout_bytes',
           'messages', 'unmatched_replies', 'thread_cpu_ms', 'deadline_late_ms', 'episode_ms', 'max_call_ms',
           'wall_ms', 'cpu_ms', 'read_wall_ms', 'non_read_wall_ms', 'capacity'}
RECOVERY_NUMBERS = {'episode', 'attempt', 'delay_ms', 'late_ms', 'queue_ms', 'read_ms', 'handoff_ms', 'gap_points', 'gap_hits',
                    'menu_candidates', 'menu_bounds'}
RECOVERY_VALUES = {
    'trigger': {'request', 'ax', 'periodic', 'recovery', 'position-watch', 'reflow-watch', 'probe32', 'anchor-watch', 'manual-placement'},
    'menu_probe': {'toolbar', 'content', 'retained', 'event'},
    'anchor': {'native-ring', 'model-button', 'none'},
    'question': {'controls-missing', 'hit-missing', 'hit-mismatch', 'sidebar', 'clearance',
                 'confirmed-live', 'confirmed-discovered', 'confirmed-system'},
    'outcome': STATES['placement'] | {'retained', 'modelVisibilityUnconfirmed'},
    'reason': {'new-request', 'not-frontmost', 'permission', 'in-flight', 'different-pid',
               'result-invalidated', 'superseded', 'deadline', 'display-mode'} | STATES['placement-reason'],
}
MAX_RECORDS = 10000
MAX_SCANNED = 100000
MAX_LINE = 65536

EVENT_LABELS = {
    'permission': '辅助功能授权', 'overlay-instance': '圆环进程', 'activity': 'Codex 前后台',
    'quota-started': '额度读取已启动', 'quota-status': '额度状态', 'quota-backoff': '额度查询退避', 'timeout-source': '超时诊断',
    'timeout-recovered': '额度读取已恢复', 'placement': '定位状态', 'placement-reason': '定位原因',
    'placement-recovery': '定位补查', 'attachment': '定位锚点', 'presentation': '圆环显示',
    'placement-gap': '前台定位超过 2 秒',
    'background': '后台可见性', 'routine-summary': '常规统计', 'lookup-slow': '定位读取耗时',
    'presentation-slow': '界面更新耗时', 'anchor-slow': '锚点读取耗时', 'draw-slow': '绘制耗时',
    'diagnostics-dropped': '诊断记录达到上限', 'appearance-updated': '样式已更新', 'operation-error': '操作失败',
}
STATE_LABELS = {
    'placement-gap': {'missing': '尚未对齐', 'realigned': '重新对齐'},
    'permission': {'true': '已授权', 'false': '未授权'},
    'overlay-instance': {'duplicate-blocked': '已阻止重复启动', 'lock-unavailable': '无法取得实例锁'},
    'activity': {'true': '前台', 'false': '后台'},
    'quota-status': {'restored': '已恢复上次额度', 'available': '已读到额度', 'timeout': '读取超时', 'auth-unavailable': '登录不可用',
                     'transient-rpc-error': '接口暂时不可用', 'rate-limited': '接口限流', 'cli-missing': '找不到 CLI', 'launch-failed': '无法启动 CLI',
                     'connection-failed': '连接失败', 'connection-closed': '连接已关闭', 'rpc-error': '接口调用失败',
                     'missing-windows': '响应中缺少额度周期', 'invalid-response': '响应格式异常'},
    'quota-backoff': {'timeout': '连续超时', 'rate-limited': '接口限流'},
    'placement': {'aligned': '已对齐', 'obstructed': '被遮挡',
                  'indicatorUnavailable': '暂未找到定位锚点', 'mainIndicatorUnavailable': '暂未找到主输入框锚点',
                  'windowUnavailable': '窗口不可用', 'notRunning': 'Codex 未运行',
                  'waitingForPermission': '等待授权', 'permissionRequired': '需要辅助功能权限'},
    'placement-reason': {'sidebar-covered': '侧栏覆盖主输入框', 'menu-covered': '菜单覆盖横条', 'ax-interrupted': '辅助功能读取中断',
                         'editor-missing': '找不到主输入框', 'anchor-missing': '找不到定位锚点',
                         'pair-mismatch': '锚点未通过输入框归属校验', 'no-free-gap': '显示空间不足',
                         'model-hit-unavailable': '无法读取模型按钮位置',
                         'model-hit-mismatch': '模型按钮位置命中其他控件',
                         'model-hit-unconfirmed': '模型按钮位置未通过校验'},
    'placement-recovery': {'scheduled': '已安排', 'fired': '开始', 'cancelled': '已取消',
                           'skipped': '已跳过', 'stopped': '已停止', 'result': '结果'},
    'attachment': {'native-ring': '原生圆环', 'model-button': '模型按钮', 'question-card': '问答卡片',
                   'question-card-without-footer': '无原生锚点的问答卡片'},
    'question': {'controls-missing': '未找到卡片操作按钮', 'hit-missing': '无法确认按钮可见',
                 'hit-mismatch': '按钮位置命中其他控件', 'sidebar': '侧栏遮挡',
                 'clearance': '没有确认空白区域', 'confirmed-live': '复核当前卡片通过',
                 'confirmed-discovered': '找到并确认卡片', 'confirmed-system': '系统复核卡片通过'},
    'trigger': {'anchor-watch': '缺失锚点复查'},
    'background': {
        'visible': '后台仍可见', 'visible-screen-overlay-verified': '已确认圆环区域仍露出',
        'covered': '圆环区域被遮挡', 'screen-overlay-unconfirmed': '未能确认圆环区域露出',
        'fallback-layout-or-space-change': '窗口布局或桌面变化，暂时隐藏',
        'fallback-exposure-budget': '遮挡检查超出耗时上限，暂时隐藏',
        'fallback-query-budget': '窗口查询超出耗时上限，暂时隐藏',
        'fallback-anchor-unconfirmed': '无法确认原定位锚点，暂时隐藏',
        'fallback-no-foreground-lease': '暂无可用的前台定位结果，暂时隐藏',
        'fallback-stale-check': '可见性校验结果已过期，暂时隐藏',
        'fallback-ordering-unconfirmed': '无法确认窗口顺序，暂时隐藏',
        'fallback-screen-overlay-occluded': '系统判定圆环不可见',
        'fallback-offscreen': '圆环区域位于屏幕之外',
        'fallback-windowMissing': '找不到原窗口', 'fallback-geometryChanged': '窗口位置或大小已改变',
        'fallback-unavailable': '无法检查可见性', 'fallback-app-unavailable': 'Codex 客户端不可用',
        'fallback-state-changed': '检查期间窗口状态改变', 'fallback-ambiguous': '无法确定遮挡情况',
        'fallback-ordering': '无法将圆环放到原窗口上方',
    },
}
DETAIL_LABELS = {
    'attempt': '轮次', 'episode': '补查编号', 'episode_ms': '累计耗时', 'delay_ms': '计划延迟',
    'late_ms': '触发延迟', 'queue_ms': '排队耗时', 'read_ms': '读取耗时', 'handoff_ms': '主线程交接',
    'ordered': '窗口已放置', 'on_screen': '屏幕可见', 'outcome': '结果', 'reason': '原因', 'anchor': '锚点',
    'trigger': '触发来源', 'sidebar': '侧栏覆盖', 'kind': '统计项', 'count': '次数', 'in_flight_max': '最大在途数',
    'periodic': '包含定时兜底', 'question': '问答卡片', 'menu_opened': '收到菜单打开通知',
    'menu_closed': '收到菜单关闭通知', 'gap_points': '遮挡检查点数', 'gap_hits': '命中控件点数', 'menu_probe': '菜单命中位置',
    'menu_candidates': '菜单通知控件数', 'menu_bounds': '已确认菜单范围数',
    'gap_min_ms': '最短间隔', 'gap_max_ms': '最长间隔', 'duration_max_ms': '单次最长耗时', 'repeated': '合并次数',
    'foreground_interval_s': '前台查询间隔', 'background_interval_s': '后台查询间隔', 'request_timeout_s': '常规请求超时上限', 'first_read_timeout_s': '首次查询超时上限',
    'backoff_ms': '重试间隔',
}

ENGLISH_EVENTS = {
    'permission': 'Accessibility', 'overlay-instance': 'Indicator process', 'activity': 'Codex activity',
    'quota-started': 'Quota reader started', 'quota-status': 'Quota status', 'quota-backoff': 'Quota retry delay',
    'timeout-source': 'Timeout diagnostics', 'timeout-recovered': 'Quota read recovered',
    'placement': 'Placement status', 'placement-reason': 'Placement reason',
    'placement-recovery': 'Placement retry', 'attachment': 'Placement anchor', 'presentation': 'Visibility',
    'placement-gap': 'Foreground placement over 2 seconds',
    'background': 'Background visibility', 'routine-summary': 'Routine summary', 'lookup-slow': 'Slow placement read',
    'presentation-slow': 'Slow interface update', 'anchor-slow': 'Slow anchor read', 'draw-slow': 'Slow draw',
    'diagnostics-dropped': 'Diagnostic records dropped', 'appearance-updated': 'Appearance updated',
    'operation-error': 'Operation failed',
}
ENGLISH_STATES = {
    'placement-gap': {'missing': 'Still missing', 'realigned': 'Realigned'},
    'permission': {'true': 'Granted', 'false': 'Not granted'},
    'overlay-instance': {'duplicate-blocked': 'Duplicate launch blocked', 'lock-unavailable': 'Instance lock unavailable'},
    'activity': {'true': 'Foreground', 'false': 'Background'},
    'quota-status': {'restored': 'Previous reading restored', 'available': 'Available', 'timeout': 'Timed out', 'auth-unavailable': 'Sign-in required',
                     'transient-rpc-error': 'Service temporarily unavailable', 'rate-limited': 'Rate limited',
                     'cli-missing': 'CLI missing', 'launch-failed': 'Could not start CLI',
                     'connection-failed': 'Connection failed', 'connection-closed': 'Connection closed',
                     'rpc-error': 'Service request failed', 'missing-windows': 'Quota periods missing',
                     'invalid-response': 'Invalid response'},
    'quota-backoff': {'timeout': 'Repeated timeouts', 'rate-limited': 'Rate limited'},
    'placement': {'aligned': 'Positioned', 'obstructed': 'Obstructed', 'indicatorUnavailable': 'Anchor unavailable',
                  'mainIndicatorUnavailable': 'Main composer anchor unavailable', 'windowUnavailable': 'Window unavailable',
                  'notRunning': 'Codex is closed', 'waitingForPermission': 'Waiting for permission',
                  'permissionRequired': 'Accessibility permission required'},
    'placement-reason': {'sidebar-covered': 'Side chat covers the main composer', 'menu-covered': 'Menu covers the quota bar', 'ax-interrupted': 'Accessibility read interrupted',
                         'editor-missing': 'Main composer unavailable', 'anchor-missing': 'Anchor unavailable',
                         'pair-mismatch': 'Anchor is outside the main composer', 'no-free-gap': 'No room beside the anchor',
                         'model-hit-unavailable': 'Model button hit test unavailable',
                         'model-hit-mismatch': 'Another control is at the model button position',
                         'model-hit-unconfirmed': 'Model button position unconfirmed'},
    'placement-recovery': {'scheduled': 'Scheduled', 'fired': 'Started', 'cancelled': 'Cancelled',
                           'skipped': 'Skipped', 'stopped': 'Stopped', 'result': 'Result'},
    'attachment': {'native-ring': 'Built-in ring', 'model-button': 'Model button', 'question-card': 'Question card',
                   'question-card-without-footer': 'Question card without a built-in anchor'},
    'question': {'controls-missing': 'Card actions missing', 'hit-missing': 'Action visibility unconfirmed',
                 'hit-mismatch': 'Action position hit another control', 'sidebar': 'Covered by side chat',
                 'clearance': 'Free space unconfirmed', 'confirmed-live': 'Current card revalidated',
                 'confirmed-discovered': 'Card discovered and verified', 'confirmed-system': 'System confirmed current card'},
    'trigger': {'anchor-watch': 'Missing anchor recheck'},
    'background': {
        'visible': 'Still visible', 'visible-screen-overlay-verified': 'Indicator area confirmed visible',
        'covered': 'Indicator area covered', 'screen-overlay-unconfirmed': 'Visibility unconfirmed',
        'fallback-layout-or-space-change': 'Hidden after layout or desktop change',
        'fallback-exposure-budget': 'Hidden after the visibility check exceeded its time limit',
        'fallback-query-budget': 'Hidden after the window query exceeded its time limit',
        'fallback-anchor-unconfirmed': 'Hidden because the original anchor could not be verified',
        'fallback-no-foreground-lease': 'No recent foreground placement',
        'fallback-stale-check': 'Visibility check expired', 'fallback-ordering-unconfirmed': 'Window order unconfirmed',
        'fallback-screen-overlay-occluded': 'macOS reported the indicator as hidden',
        'fallback-offscreen': 'Indicator area offscreen', 'fallback-windowMissing': 'Original window unavailable',
        'fallback-geometryChanged': 'Window position or size changed', 'fallback-unavailable': 'Could not check visibility',
        'fallback-app-unavailable': 'Codex app unavailable', 'fallback-state-changed': 'Window state changed during the check',
        'fallback-ambiguous': 'Obstruction could not be determined', 'fallback-ordering': 'Could not position above original window',
    },
}
ENGLISH_DETAILS = {
    'attempt': 'Attempt', 'episode': 'Recovery sequence', 'episode_ms': 'Elapsed', 'delay_ms': 'Scheduled delay',
    'late_ms': 'Delay beyond schedule', 'queue_ms': 'Queue time', 'read_ms': 'Read time', 'handoff_ms': 'Main thread handoff',
    'ordered': 'Window placed', 'on_screen': 'Visible', 'outcome': 'Result', 'reason': 'Reason', 'anchor': 'Anchor',
    'trigger': 'Trigger', 'sidebar': 'Covered by side chat', 'kind': 'Metric', 'count': 'Count', 'in_flight_max': 'Max in flight',
    'periodic': 'Includes scheduled fallback', 'question': 'Question card', 'menu_opened': 'Menu open notification',
    'menu_closed': 'Menu close notification', 'gap_points': 'Points checked', 'gap_hits': 'Point hits', 'menu_probe': 'Menu hit area',
    'menu_candidates': 'Notified menu elements', 'menu_bounds': 'Confirmed menu bounds',
    'gap_min_ms': 'Min interval', 'gap_max_ms': 'Max interval', 'duration_max_ms': 'Longest request', 'repeated': 'Coalesced count',
    'foreground_interval_s': 'Foreground interval', 'background_interval_s': 'Background interval',
    'request_timeout_s': 'Request timeout', 'first_read_timeout_s': 'First read timeout', 'backoff_ms': 'Retry interval',
}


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
    numbers = NUMBERS | RECOVERY_NUMBERS if event == 'placement-recovery' else NUMBERS
    if event == 'placement-gap':
        numbers = {'episode_ms', 'count', 'attempt', 'duration_max_ms'}
    for key in numbers:
        value = record.get(key)
        try:
            number = float(value) if isinstance(value, (str, float, int)) and not isinstance(value, bool) else None
        except (ValueError, OverflowError):
            number = None
        if number is not None and math.isfinite(number) and 0 <= number <= 1e12:
            result[key] = number
    flags = ('ordered', 'on_screen', 'server_running')
    if event == 'placement-gap':
        if isinstance(record.get('reason'), str) and record['reason'] in STATES['placement-reason']:
            result['reason'] = record['reason']
    if event == 'placement-recovery':
        flags += ('editor', 'fresh_anchor', 'interrupted', 'sidebar', 'searching', 'periodic', 'menu_opened', 'menu_closed')
        for key, allowed in RECOVERY_VALUES.items():
            value = record.get(key)
            if isinstance(value, str) and value in allowed:
                result[key] = value
    for key in flags:
        if record.get(key) in ('true', 'false'):
            result[key] = record[key] == 'true'
    if record.get('source_hint') in ('no-stdout-reply', 'stdout-without-reply', 'unmatched-reply'):
        result['source_hint'] = record['source_hint']
    if record.get('stage') in ('read', 'initialize', 'idle'):
        result['stage'] = record['stage']
    if record.get('kind') in ('quotaStart', 'quotaEnd', 'quotaUnchanged', 'placementAligned', 'placementWork', 'placementIdentity'):
        result['kind'] = record['kind']
    return result


def collect(lines, *, include_timing=False):
    recent = deque(maxlen=MAX_RECORDS)
    omitted = 0
    truncated = False
    for index, line in enumerate(lines):
        if index >= MAX_SCANNED:
            truncated = True
            break
        if len(line) > MAX_LINE:
            omitted += 1
            continue
        try:
            source = json.loads(line)
            event = sanitize(source)
        except (ValueError, TypeError, RecursionError):
            event = None
        if event is None:
            omitted += 1
            continue
        if len(recent) == recent.maxlen:
            truncated = True
        wrapped = 'eventMessage' in source
        recent.append((event, source.get('processID') if wrapped else None,
                       source.get('bootUUID') if wrapped else None,
                       source.get('timestamp') if wrapped and include_timing else None))

    # Normalize only retained events and keep the original identifiers private.
    events = []
    instances = {}
    time_origin = None
    for event, pid, boot, timestamp in recent:
        if type(pid) is int and pid > 0 and isinstance(boot, str):
            event['instance'] = instances.setdefault((boot, pid), len(instances) + 1)
        if isinstance(timestamp, str):
            try:
                logged_at = datetime.strptime(timestamp, '%Y-%m-%d %H:%M:%S.%f%z')
            except ValueError:
                pass
            else:
                if time_origin is None:
                    time_origin = logged_at
                if logged_at >= time_origin:
                    event['offset_seconds'] = (logged_at - time_origin).total_seconds()
        events.append(event)
    return events, omitted, truncated


def detail_text(key, value, state_labels, detail_labels, english):
    if key == 'outcome':
        value = state_labels['placement'].get(value, value)
    elif key == 'anchor':
        value = state_labels['attachment'].get(value, value)
    elif key == 'reason':
        value = state_labels['placement-reason'].get(value, value)
    elif key == 'question':
        value = state_labels['question'].get(value, value)
    elif key == 'trigger':
        value = state_labels['trigger'].get(value, value)
    if isinstance(value, bool):
        yes, no = ('Yes', 'No') if english else ('是', '否')
        value = yes if value else no
    elif isinstance(value, float) and value.is_integer():
        value = int(value)
    unit = ' ms' if key.endswith('_ms') else ' s' if key.endswith('_s') else ''
    return f'{detail_labels.get(key, key)} {value}{unit}'


def text_header(count, omitted, truncated, last, english):
    title = 'Codex Quota Overlay · Sanitized diagnostics' if english else 'Codex 额度圆环 · 脱敏诊断'
    summary = (f'Last {last}  |  Exported {count}  |  Skipped {omitted}' if english else
               f'采集范围 最近 {last}  ｜  已导出 {count} 条  ｜  已跳过 {omitted} 条')
    lines = [title, summary]
    if truncated:
        lines.append('The export reached its limit. Some records may be missing.' if english else '已达到导出上限，记录可能不完整。')
    lines.append('Times are relative to the first timestamped record. Instance numbers apply only to this export.' if english
                 else '时间为相对首条可计算记录的偏移。实例编号仅用于本次导出。')
    return '\n'.join(lines) + '\n\n'


def text_event_lines(events, english):
    event_labels, state_labels, detail_labels = ((ENGLISH_EVENTS, ENGLISH_STATES, ENGLISH_DETAILS) if english
                                                 else (EVENT_LABELS, STATE_LABELS, DETAIL_LABELS))
    for item in events:
        event, state = item['event'], item.get('state')
        offset = item.get('offset_seconds')
        timing = f'+{offset:.3f}s' if offset is not None else ('Time unknown' if english else '时间未知')
        instance = f'Instance {item.get("instance", "unknown")}' if english else (
            f'实例 {item["instance"]}' if 'instance' in item else '实例未知')
        label = event_labels[event]
        if state is not None:
            label += ' · ' + state_labels.get(event, {}).get(state, state)
        if event == 'presentation':
            if item.get('on_screen') is True:
                label += ' · Visible' if english else ' · 已显示'
            elif item.get('ordered') is False:
                label += ' · Hidden' if english else ' · 已隐藏'
            elif item.get('on_screen') is False:
                label += ' · Temporarily not visible' if english else ' · 暂不可见'
        labels = detail_labels
        if event == 'placement-gap':
            labels = dict(detail_labels, count='Misses' if english else '未命中次数',
                          attempt='Retry misses' if english else '其中补查未命中',
                          duration_max_ms='Longest lookup' if english else '最长定位耗时')
        details = [detail_text(key, value, state_labels, labels, english) for key, value in sorted(item.items())
                   if key not in ('event', 'state', 'instance', 'offset_seconds')]
        if details:
            label += '  |  ' + ', '.join(details) if english else '  ｜  ' + '，'.join(details)
        yield f'{timing}  {instance}  {label}\n'


def write_text(stream, events, omitted, truncated, last, language='zh-CN', *, max_bytes=None):
    english = language == 'en'
    if max_bytes is not None and events:
        # Reserve room for the limit notice and count, then keep the newest complete lines.
        remaining_bytes = max_bytes - len(text_header(len(events), omitted, True, last, english).encode('utf-8'))
        recent_lines = []
        for line in text_event_lines(reversed(events), english):
            remaining_bytes -= len(line.encode('utf-8'))
            if remaining_bytes < 0:
                truncated = True
                break
            recent_lines.append(line)
        stream.write(text_header(len(recent_lines), omitted, truncated, last, english))
        stream.writelines(reversed(recent_lines))
        return
    stream.write(text_header(len(events), omitted, truncated, last, english))
    if not events:
        print('No diagnostic events in this time range.' if english else '这段时间内没有可导出的诊断事件。', file=stream)
    stream.writelines(text_event_lines(events, english))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--last', choices=['15m', '1h', '6h', '24h'], default='1h')
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--format', choices=['text', 'json'],
                        help='Output format. Defaults to text, or JSON for a .json filename.')
    parser.add_argument('--language', choices=['zh-CN', 'en'], default='zh-CN', help='Language for the TXT report.')
    parser.add_argument('--max-text-bytes', type=int, help='Limit the TXT report to this many UTF-8 bytes (at least 1024).')
    args = parser.parse_args(argv)
    output_format = args.format or ('json' if args.output.suffix.lower() == '.json' else 'text')
    if args.max_text_bytes is not None and (output_format != 'text' or args.max_text_bytes < 1024):
        parser.error('--max-text-bytes requires text output and a limit of at least 1024 bytes.')
    if args.output.exists():
        parser.error('Output already exists; choose a new filename.')
    if sys.platform != 'darwin':
        parser.error('Live log export requires macOS.')
    def terminate(_signal, _frame):
        raise SystemExit(143)

    previous_handler = signal.signal(signal.SIGTERM, terminate)
    process = subprocess.Popen(['/usr/bin/log', 'show', '--last', args.last, '--style', 'ndjson',
                                '--info', '--predicate', 'subsystem == "com.wingsthy.codex.quotaoverlay"'],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        events, omitted, truncated = collect(process.stdout, include_timing=output_format == 'text')
    finally:
        process.stdout.close()
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        finally:
            signal.signal(signal.SIGTERM, previous_handler)
    if process.returncode not in (0, -15) and not truncated:
        parser.error('Unable to read local logs; no raw diagnostic data was exported.')
    payload = {'format': 'codex-quota-diagnostics-v1', 'events': events,
               'omitted_records': omitted, 'truncated': truncated,
               'note': 'Allowlisted status/timing events only. Instance numbers are local to this export. No quota values, reset times, paths, PIDs, window geometry, credentials or raw debug text.'}
    descriptor = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as stream:
        if output_format == 'text':
            write_text(stream, events, omitted, truncated, args.last, args.language, max_bytes=args.max_text_bytes)
        else:
            json.dump(payload, stream, ensure_ascii=False, indent=2, allow_nan=False)
            stream.write('\n')
    print('Sanitized diagnostics exported. Review the file before sharing.' if args.language == 'en'
          else '已导出脱敏诊断，请检查文件后再分享。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
