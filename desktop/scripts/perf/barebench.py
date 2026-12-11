#!/usr/bin/env python3
"""barebench.py <label> <runs> [ENV=VAL ...] -- <url>...   medians from the bare host (first run per URL discarded)"""
import sys, subprocess, json, re, statistics, os
here=os.path.dirname(os.path.abspath(__file__))
a=sys.argv[1:]; label,runs=a[0],int(a[1]); rest=a[2:]; env=dict(os.environ)
while rest and rest[0]!="--":
    k,v=rest[0].split("=",1); env[k]=v; rest=rest[1:]
urls=rest[1:]
out=subprocess.run([os.path.join(here,"bare"),"load",str(runs+1)]+urls,capture_output=True,text=True,env=env,timeout=600).stdout
res={}
for line in out.splitlines():
    m=re.match(r'load (\S+) run=(\d+) commit=(\d+) finish=(\d+) cpu=(-?\d+) page=(\{.*\})',line)
    if not m:
        if line.strip(): print("  ?",line[:150])
        continue
    if m.group(2)=="0": continue
    res.setdefault(m.group(1),[]).append((int(m.group(4)),json.loads(m.group(6)),int(m.group(5))))
def med(xs):
    xs=[x for x in xs if x is not None]
    return statistics.median(xs) if xs else float('nan')
for u in urls:
    name=u.rsplit('/',1)[-1]; rs=res.get(name,[])
    mn=lambda xs: min([x for x in xs if x is not None], default=float('nan'))
    print("%-34s %-11s n=%d | webproc CPU med=%4.0f min=%4.0f | wall min: finish=%4.0f dcl=%4.0f load=%4.0f fcp=%4.0f | med: finish=%4.0f load=%4.0f fcp=%4.0f" % (label,name,len(rs),med([r[2] for r in rs]),mn([r[2] for r in rs]),mn([r[0] for r in rs]),mn([r[1]['dcl'] for r in rs]),mn([r[1]['load'] for r in rs]),mn([r[1]['fcp'] for r in rs]),med([r[0] for r in rs]),med([r[1]['load'] for r in rs]),med([r[1]['fcp'] for r in rs])))
