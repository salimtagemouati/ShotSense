"""Sample the named staging PID and its own process tree. Phase labels come from a file."""
import ctypes as C
import json
from pathlib import Path
import sys
import time

proc=C.CDLL('/usr/lib/libproc.dylib')
system=C.CDLL('/usr/lib/libSystem.B.dylib')
pid=int(sys.argv[1]); label=Path(sys.argv[2])
ratio=(C.c_uint32*2)()
system.mach_timebase_info(ratio)
def usage(pid):
    raw=(C.c_uint64*12)()
    if proc.proc_pid_rusage(pid,0,C.byref(raw))!=0:return None
    return [round((raw[2]+raw[3])*ratio[0]/ratio[1]/1e6,2),round(raw[9]/1048576,2)]
def children(pid):
    ids=(C.c_int*64)()
    n=proc.proc_listchildpids(pid,ids,C.sizeof(ids))
    return [child for child in ids[:max(0,n)] if child > 0]
with open(sys.argv[3],'w',buffering=1) as out:
    while (main:=usage(pid)) is not None:
        group={}
        stack=children(pid)
        while stack:
            child=stack.pop()
            if child in group:continue
            if (v:=usage(child)) is not None:
                group[child]=v
                stack.extend(children(child))
        phase=label.read_text().strip()
        if phase=='stop':break
        print(json.dumps([round(time.monotonic(),3),phase,main,group]),file=out)
        time.sleep(.05)
