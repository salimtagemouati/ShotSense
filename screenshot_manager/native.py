"""Bounded native subprocess calls. No HTTP or cloud provider integration."""
import json
import logging
import os
import struct
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from .naming import CATEGORIES, redact, evidence, slugify, grounded_slug, layout_title, ERROR

class Retryable(Exception):
    pass

class Native:
    def __init__(self, config):
        self.config=config;self.log=logging.getLogger(f"screenshot-manager.{config.get('state_dir','native')}")
        self._worker_lock = threading.Lock()
        self._cancelled = False
        self._process = None

    def cancel_analysis(self):
        with self._worker_lock:
            self._cancelled = True
            if self._process is not None:
                self._process.kill()

    def _worker_call(self, args, value, timeout, options):
        # Serialize launch with shutdown so a subsequent optional model call cannot
        # start after its watcher exits. communicate() drains and reaps the helper.
        with self._worker_lock:
            if self._cancelled:
                raise Retryable('analysis-cancelled')
            process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE, text=True, **options)
            self._process = process
        try:
            try:
                stdout, stderr = process.communicate(value, timeout=timeout)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            return subprocess.CompletedProcess(args, process.returncode, stdout, stderr)
        finally:
            with self._worker_lock:
                self._process = None

    def call(self, mode, path=None, data=None, timeout=None, *, descriptor=None):
        args=[self.config['helper'],mode]+([str(path)] if path else [])
        if mode=='ocr':args.extend([str(self.config.get('ocr_long_side',0)),self.config.get('ocr_profile','pinned'),','.join(self.config.get('ocr_languages',['en-US','fr-FR']))])
        if mode=='tags' and data is not None:args.append('--update')
        value=data if isinstance(data,str) else json.dumps(data) if data is not None else ''
        started=time.monotonic();status='failed';output={};dimensions=(None,None)
        if mode=='ocr':
            try:
                if descriptor is not None:
                    header=os.pread(descriptor,24,0)
                else:
                    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
                    with os.fdopen(fd,'rb') as stream:
                        header=stream.read(24)
                if header[:8]==b'\x89PNG\r\n\x1a\n':dimensions=struct.unpack('>II',header[16:24])
            except (OSError,struct.error):pass
        try:
            options = {}
            if descriptor is not None:
                os.lseek(descriptor,0,os.SEEK_SET)
                options['pass_fds'] = (descriptor,)
            limit = timeout or self.config['ocr_timeout']
            if mode in ('ocr', 'image', 'text'):
                result = self._worker_call(args, value, limit, options)
            else:
                result = subprocess.run(args,input=value,text=True,capture_output=True,timeout=limit,**options)
            if result.returncode: raise Retryable(f'{mode}-failed')
            try: decoded=json.loads(result.stdout)
            except ValueError as exc: raise Retryable(f'{mode}-invalid-output') from exc
            if not isinstance(decoded,dict):raise Retryable(f'{mode}-invalid-output')
            output=decoded
            if output.get('error') == 'image-too-large':
                raise Retryable(f'{mode}-image-too-large')
            if 'error' in output: raise Retryable(f'{mode}-failed')
            status='completed';return output
        except OSError as exc:
            raise Retryable(f'{mode}-unavailable') from exc
        except subprocess.TimeoutExpired as exc:
            status='timeout';raise Retryable(f'{mode}-timeout') from exc
        finally:
            elapsed=time.monotonic()-started
            if mode=='ocr' and elapsed>10:
                side=self.config.get('ocr_long_side',0);processed=(side,side) if side else dimensions
                self.log.warning('OCR slow seconds=%.3f input=%sx%s ocr=%sx%s status=%s',elapsed,*dimensions,output.get('ocr_width',processed[0]),output.get('ocr_height',processed[1]),status)
    def frontmost(self):
        try: return self.call('frontmost',timeout=3).get('app','')
        except Retryable: return ''
    def analyze_file(self, descriptor, event_app=''):
        return self.analyze(Path(f'/dev/fd/{descriptor}'),event_app,descriptor=descriptor)

    def analyze(self,path,event_app='',*,descriptor=None):
        file_options = {'descriptor':descriptor} if descriptor is not None else {}
        ocr=self.call('ocr',path,timeout=self.config['ocr_timeout'],**file_options)
        if not isinstance(ocr.get('text'),str): raise Retryable('ocr-invalid-output')
        text=redact(ocr['text']); result=evidence(text,event_app)
        title=layout_title(ocr.get('blocks'),result['app'])
        if title and not ERROR.search(text):result.update(slug=title,method='rules-layout',ambiguous=False)
        if not text.strip() and ocr.get('uniform') is True:
            result.update(slug='blank-capture',category='Other',ambiguous=False)
        if result['ambiguous']:
            if self.config['foundation_models']:
                mode = 'image' if self.config.get('foundation_model_pixels', False) and len(''.join(text.split())) < 20 else 'text'
                if mode == 'text' and not text.strip():
                    result['method'] = 'ocr-fallback'
                else:
                    try:
                        label=self.call(mode,path if mode=='image' else None,data=text[:6000],
                                        timeout=self.config['model_timeout'],**(file_options if mode=='image' else {}))
                        if not all(isinstance(label.get(k),str) for k in ('app','slug','category')): raise Retryable('model-invalid-label')
                        if mode=='text' and not grounded_slug(label['slug'],text):raise Retryable('model-ungrounded-label')
                        # App attribution remains independent of model output.
                        result.update(slug=slugify(label['slug']),category=label['category'] if label['category'] in CATEGORIES else 'Other',method=f'foundation-{mode}')
                    except Retryable:
                        self.log.info('Optional model unavailable; using successful OCR evidence')
                        result['method']='ocr-fallback'
            else:
                # Explicitly disabled model: only successful OCR may use conservative labels.
                result['method']='ocr-conservative'
        result.update(ocr=text,slug=slugify(result['slug']))
        result.pop('ambiguous',None)
        return result

def warmup(native,timeout=180):
    """Use one explicit, non-private real-content fixture; never synthetic coverage claims."""
    source=Path(native.config.get('warmup_fixture',str(Path(native.config['helper']).parents[2]/'fixtures/screenshot-warmup.png')))
    if source.is_symlink() or not source.is_file():raise ValueError('Provide warmup_fixture: a non-private real-content PNG')
    payload=source.read_bytes()
    if not payload.startswith(b'\x89PNG\r\n\x1a\n'):raise ValueError('Warm-up fixture must be PNG')
    with tempfile.TemporaryDirectory(prefix='warmup-',dir=native.config.get('state_dir')) as temporary:
        path=Path(temporary)/'fixture.png';path.write_bytes(payload);path.chmod(0o400)
        start=time.monotonic();value=native.call('ocr',path,timeout=timeout)
        if not value.get('text','').strip():raise Retryable('warmup-text-not-recognized')
        result={'warmup_seconds':time.monotonic()-start,'ocr_seconds':value['seconds'],'width':value['width'],'height':value['height'],'ocr_width':value.get('ocr_width',value['width']),'ocr_height':value.get('ocr_height',value['height'])}
        print(json.dumps(result),flush=True)
        return [result]
