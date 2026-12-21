"""Control only the LaunchAgent whose plist explicitly names this configuration."""
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import subprocess
import time

class Service:
    def __init__(self,config_path,config):
        self.config_path=Path(config_path).expanduser().absolute()
        self.label=config.get('launchagent_label','local.screenshot-manager')
        if not re.fullmatch(r'local\.screenshot-manager(?:[.-][A-Za-z0-9.-]+)?',self.label):raise ValueError('Invalid service label')
        self.plist=Path(config.get('launchagent_plist',str(Path.home()/f'Library/LaunchAgents/{self.label}.plist')))
        self.domain=f'gui/{os.getuid()}';self.target=f'{self.domain}/{self.label}'
    def owned(self):
        if self.plist.is_symlink():return False
        try:
            job=plistlib.loads(self.plist.read_bytes());args=job.get('ProgramArguments',[])
            index=args.index('--config')
            return job.get('Label')==self.label and Path(args[index+1]).expanduser().absolute()==self.config_path and args[-1]=='watch'
        except (OSError,ValueError,IndexError,TypeError,plistlib.InvalidFileException):return False
    def status(self):
        owned=self.owned()
        if not owned:return {'managed':False,'loaded':False,'running':False,'pid':None}
        result=subprocess.run(['/bin/launchctl','print',self.target],capture_output=True,text=True,timeout=5)
        if result.returncode==113:return {'managed':True,'loaded':False,'running':False,'pid':None}
        if result.returncode:raise RuntimeError('Unable to inspect LaunchAgent')
        pid=re.search(r'\bpid = (\d+)',result.stdout)
        running=bool(re.search(r'\bstate = running\b',result.stdout))
        return {'managed':True,'loaded':True,'running':running,'pid':int(pid.group(1)) if pid else None}
    def wait_unloaded(self,timeout=15):
        deadline=time.monotonic()+timeout
        while True:
            result=subprocess.run(['/bin/launchctl','print',self.target],capture_output=True,text=True,timeout=5)
            if result.returncode==113:return
            if result.returncode!=0:raise RuntimeError('Unable to verify LaunchAgent unload')
            if time.monotonic()>=deadline:raise RuntimeError('LaunchAgent did not unload')
            time.sleep(.1)
    @contextmanager
    def stopped_for_operation(self, *, restart_after=True):
        status=self.status();restart=status['loaded']
        if restart:subprocess.run(['/bin/launchctl','bootout',self.target],check=True,capture_output=True,timeout=10)
        try:
            if restart:
                self.wait_unloaded()
                deadline=time.monotonic()+15
                while status['pid']:
                    try:os.kill(status['pid'],0)
                    except ProcessLookupError:break
                    if time.monotonic()>=deadline:raise RuntimeError('Service did not stop; operation cancelled')
                    time.sleep(.05)
            yield
        finally:
            if restart and restart_after:subprocess.run(['/bin/launchctl','bootstrap',self.domain,str(self.plist)],check=True,capture_output=True,timeout=10)

    def start(self):
        """Resume also restarts an owned job that exited successfully or was unloaded."""
        status=self.status()
        if not status['managed'] or status['running']:return
        args=['/bin/launchctl','kickstart',self.target] if status['loaded'] else ['/bin/launchctl','bootstrap',self.domain,str(self.plist)]
        subprocess.run(args,check=True,capture_output=True,timeout=10)
