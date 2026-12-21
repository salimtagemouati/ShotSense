"""Timestamped activation/poll evidence; all selection uses Unix wall time."""
from collections import deque
from datetime import datetime,timezone
import json,math,os,statistics,subprocess
from .naming import app_name

class AppHistory:
    def __init__(self,seconds=300):
        self.seconds=seconds;self.samples=deque();self.process=None;self.buffer=b'';self.clock_resets=0;self.poll_ticks=deque()
    def add(self,timestamp,app,**extra):
        if not isinstance(timestamp,(int,float)) or not math.isfinite(timestamp) or not isinstance(app,str):return
        if self.poll_ticks and timestamp<self.poll_ticks[-1]['timestamp']:
            self.poll_ticks.clear()
        if extra.get('kind','poll')=='poll':
            self.poll_ticks.append(dict(extra,timestamp=timestamp))
            while self.poll_ticks and self.poll_ticks[0]['timestamp']<timestamp-300:self.poll_ticks.popleft()
            while len(self.poll_ticks)>self.seconds*8+64:self.poll_ticks.popleft()
        if self.samples and timestamp<self.samples[-1]['timestamp']:
            self.samples.clear();self.clock_resets+=1
        while self.samples and self.samples[0]['timestamp']<timestamp-self.seconds:self.samples.popleft()
        if extra.get('activation_policy','regular')!='regular':return
        self.samples.append(dict(extra,timestamp=timestamp,raw_app=app,app=app_name(app) if app else '',kind=extra.get('kind','poll')))
        while self.samples and self.samples[0]['timestamp']<timestamp-self.seconds:self.samples.popleft()
        while len(self.samples)>self.seconds*8+64:self.samples.popleft()
    def trace(self,timestamp):
        records=list(self.samples)
        def show(s):return dict(s,iso_timestamp=datetime.fromtimestamp(s['timestamp'],timezone.utc).isoformat(),age_seconds=timestamp-s['timestamp'])
        before=[s for s in records if s['timestamp']<=timestamp];after=[s for s in records if s['timestamp']>timestamp]
        app_polls=[s for s in before if s['kind']=='poll' and s['timestamp']>=timestamp-300]
        polls=[s for s in self.poll_ticks if timestamp-300<=s['timestamp']<=timestamp]
        gaps=[b['timestamp']-a['timestamp'] for a,b in zip(polls,polls[1:])]
        drifts=[(b['timestamp']-a['timestamp'])-(b['monotonic']-a['monotonic']) for a,b in zip(polls,polls[1:]) if 'monotonic' in a and 'monotonic' in b]
        return {'capture_unix':timestamp,'capture_timestamp':datetime.fromtimestamp(timestamp).astimezone().isoformat(),'clock':'unix-wall','filename_precision_seconds':1,'filename_timezone_assumption':'system local timezone at observation','nearest_before':[show(s) for s in before[-5:]],'nearest_after':[show(s) for s in after[:5]],'sampling_gaps_previous_5m':{'count':len(gaps),'observed_span_seconds':timestamp-polls[0]['timestamp'] if polls else 0,'min':min(gaps) if gaps else None,'median':statistics.median(gaps) if gaps else None,'max':max(gaps) if gaps else None},'max_wall_monotonic_delta':max(map(abs,drifts),default=None),'clock_resets':self.clock_resets,'pre_capture_app':app_polls[-1]['app'] if app_polls else None,'pre_capture_app_source':'preceding-history-poll; not an independent capture hook'}
    def decide(self,timestamp,creation_app=''):
        trace=self.trace(timestamp)
        prior=[s for s in self.samples if s['timestamp']<=timestamp]
        activations=[s for s in prior if s['kind']=='activation']
        latest=prior[-1] if prior else None
        event=activations[-1] if activations else None
        # A fresher contradictory poll invalidates an event we may have missed.
        candidate=event
        if latest and (not event or latest['app']!=event['app']):candidate=latest
        history=candidate['app'] if candidate else ''
        age=timestamp-candidate['timestamp'] if candidate else None
        ambiguous=any(s['kind']=='activation' and timestamp<s['timestamp']<timestamp+1 and s['app']!=history for s in self.samples)
        cadence=candidate.get('cadence',1) if candidate else 1
        freshness=min(30,cadence*1.25) if isinstance(cadence,(int,float)) and cadence>1 else 1
        trustworthy=bool(candidate and candidate['app'] and age<=self.seconds
                         and (candidate['kind']=='activation' or age<=freshness) and not ambiguous)
        if trustworthy:chosen=history;source='capture-history';reason='last-activation-at-or-before-capture' if candidate['kind']=='activation' else 'poll-within-one-second' if freshness==1 else 'recent-observer-sample'
        elif creation_app:chosen=creation_app;source='creation-event';reason='ambiguous-regular-app-filename-second' if ambiguous else 'history-missing-or-stale'
        else:chosen='';source='ocr';reason='history-unusable-and-creation-unavailable'
        trace.update(history_app=history,creation_app=creation_app,chosen_app=chosen,chosen_source=source,reason=reason,history_age_seconds=age,history_kind=candidate['kind'] if candidate else None,filename_second_ambiguous=ambiguous)
        return trace
    def resolve(self,timestamp):return self.decide(timestamp)['chosen_app']
    def start(self,helper):
        self.process=subprocess.Popen([helper,'apps'],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL);os.set_blocking(self.process.stdout.fileno(),False);return self.process.stdout.fileno()
    def drain(self):
        if not self.process:return False
        woke=False
        while True:
            try:chunk=os.read(self.process.stdout.fileno(),65536)
            except BlockingIOError:break
            if not chunk:break
            self.buffer+=chunk
            while b'\n' in self.buffer:
                line,self.buffer=self.buffer.split(b'\n',1)
                try:
                    value=json.loads(line);timestamp=value.pop('timestamp',None);app=value.pop('app',None);value.setdefault('activation_policy','excluded')
                    if value.get('kind')=='wake':
                        self.samples.clear()
                        self.poll_ticks.clear()
                        value['kind']='poll'
                        woke=True
                    self.add(timestamp,app,**value)
                except (ValueError,AttributeError,TypeError):pass
            if len(self.buffer)>65536:self.buffer=b''
        return woke
    def latest(self):return self.samples[-1]['app'] if self.samples else ''
    def close(self):
        if not self.process:return
        self.process.terminate()
        try:self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:self.process.kill();self.process.wait()
        self.process.stdout.close();self.process=None
