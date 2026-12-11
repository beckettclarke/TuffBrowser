#!/usr/bin/env python3
"""loadstat.py <app> <profile> <label> <runs> [ENV=VAL ...] -- <url>... : in-app page loads via `loadstat`; medians and minimums."""
import sys, subprocess, json, re, statistics, os
here=os.path.dirname(os.path.abspath(__file__))
a=sys.argv[1:]; app,profile,label,runs=a[0],a[1],a[2],int(a[3]); rest=a[4:]; env=[]
pre=[]
while rest and rest[0]!="--":
    if rest[0]=="--pre": pre=rest[1].split(";"); rest=rest[2:]
    else: env.append(rest[0]); rest=rest[1:]
urls=rest[1:]
lines=["wait 2.5"]+pre+["wait 0.5"]
for u in urls:
    for r in range(runs+1): lines.append("loadstat "+u)
lines.append("quit")
out=subprocess.run([sys.executable, os.path.join(here,"tuff.py"), app, profile, "300", "-"]+env, input="\n".join(lines), capture_output=True, text=True).stdout
res={}; seen={}
for line in out.splitlines():
    m=re.search(r'loadstat (\S+) finish=(\d+) cpu=(-?\d+) page=(\{.*\})', line)
    if not m: continue
    name=m.group(1); seen[name]=seen.get(name,0)+1
    if seen[name]==1: continue   # warm-up
    res.setdefault(name,[]).append((int(m.group(2)),int(m.group(3)),json.loads(m.group(4))))
med=lambda xs: statistics.median(xs) if xs else float('nan')
for u in urls:
    name=u.rsplit('/',1)[-1]; rs=res.get(name,[])
    print("%-30s %-11s n=%d | webproc CPU med=%4.0f min=%4.0f | finish med=%4.0f min=%4.0f | dcl=%4.0f load=%4.0f fcp=%4.0f (medians)" % (label,name,len(rs),med([r[1] for r in rs]),min([r[1] for r in rs],default=0),med([r[0] for r in rs]),min([r[0] for r in rs],default=0),med([r[2]['dcl'] for r in rs]),med([r[2]['load'] for r in rs]),med([r[2]['fcp'] for r in rs if r[2]['fcp'] is not None])))
