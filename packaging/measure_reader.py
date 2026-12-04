#!/usr/bin/env python3
"""Developer-only cadence/resource measurement using a fake stdio Codex server."""
import json
import os
from pathlib import Path
import queue
import resource
import shlex
import subprocess
import sys
import tempfile
import threading
import time


def measure(python, reader, background=True):
    with tempfile.TemporaryDirectory(prefix='quota-cadence-') as temporary:
        root = Path(temporary)
        server = root/'server.py'
        server.write_text('''import json, sys
assert json.loads(sys.stdin.readline())['method'] == 'initialize'
print(json.dumps({'id':0,'result':{}}), flush=True)
assert json.loads(sys.stdin.readline())['method'] == 'initialized'
for line in sys.stdin:
 request=json.loads(line)
 assert request['params']['excludeResetCreditDetails'] is True
 print(json.dumps({'id':request['id'],'result':{'rateLimitsByLimitId':{'codex':{'primary':{'usedPercent':18,'windowDurationMins':300,'resetsAt':2000000000}}}}}),flush=True)
''')
        codex = root/'codex'
        codex.write_text('#!/bin/sh\nexec '+shlex.quote(str(python))+' -I -S -B '+shlex.quote(str(server))+' "$@"\n')
        codex.chmod(0o755)
        env={k:v for k,v in os.environ.items() if not k.startswith(('PYTHON','CONDA','DYLD_')) and k not in ('VIRTUAL_ENV','__PYVENV_LAUNCHER__')}
        env['CODEX_QUOTA_CODEX']=str(codex)
        records=[]; incoming=queue.Queue(); rss=[]
        before=resource.getrusage(resource.RUSAGE_CHILDREN)
        process=subprocess.Popen([str(python),'-I','-S','-B',str(reader),'--watch'],env=env,
                                 stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,bufsize=1)
        def read():
            for line in process.stdout:
                record=json.loads(line); records.append(record); incoming.put(record)
        worker=threading.Thread(target=read,daemon=True);worker.start()
        count=0
        try:
            deadline=time.monotonic()+95
            while time.monotonic()<deadline:
                item=incoming.get(timeout=10 if count<3 or not background else 65)
                if item.get('event')=='request-end':
                    if item['active']:
                        count+=1
                        if count==3:
                            if not background: break
                            process.stdin.write('{"active":false}\n');process.stdin.flush()
                    else: break
                if item.get('event')=='request-start':
                    usage=subprocess.check_output(['/bin/ps','-o','rss=,%cpu=','-p',str(process.pid)],text=True).split()
                    rss.append({'rss_kib':int(usage[0]),'cpu_percent_snapshot':float(usage[1])})
        finally:
            process.stdin.write('{"stop":true}\n');process.stdin.flush();process.stdin.close()
            process.wait(timeout=3);worker.join(timeout=2)
            errors=process.stderr.read();process.stdout.close();process.stderr.close()
        assert process.returncode==0, errors
        after=resource.getrusage(resource.RUSAGE_CHILDREN)
        starts=[r for r in records if r.get('event')=='request-start']
        ends=[r for r in records if r.get('event')=='request-end']
        front=[r for r in starts if r['active']]
        gaps=[round((b['at_ms']-a['at_ms'])/1000,3) for a,b in zip(front,front[1:])]
        assert len(gaps)==2 and all(4.8<g<5.5 for g in gaps), gaps
        bg=[r for r in starts if not r['active']]
        gap=round((bg[0]['at_ms']-front[-1]['at_ms'])/1000,3) if bg else None
        if background: assert gap is not None and 59.8<gap<60.8, gap
        assert max(r.get('in_flight',0) for r in records)<=1
        assert len(starts)==len(ends), (len(starts),len(ends))
        return {'python':str(python),'foreground_intervals_s':gaps,'background_interval_s':gap,
                'requests_started':len(starts),'requests_ended':len(ends),'max_in_flight':1,
                'reader_samples':rss,'child_user_cpu_s':round(after.ru_utime-before.ru_utime,4),
                'child_system_cpu_s':round(after.ru_stime-before.ru_stime,4)}


if __name__=='__main__':
    result=measure(Path(sys.argv[1]),Path(sys.argv[2]),background='--foreground-only' not in sys.argv)
    Path(sys.argv[3]).write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result))
