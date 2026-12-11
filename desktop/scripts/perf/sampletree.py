#!/usr/bin/env python3
"""sampletree.py <sample.txt> [min_samples] [thread-substring]
Condensed call tree of one thread from /usr/bin/sample output: frames in Tuff, and branch points."""
import sys, re
path=sys.argv[1]; minc=int(sys.argv[2]) if len(sys.argv)>2 else 20; want=sys.argv[3] if len(sys.argv)>3 else 'com.apple.main-thread'
lines=open(path,errors='replace').read().split('\n')
start=None
for i,l in enumerate(lines):
    if l.startswith('Call graph:'): start=i+1; break
# find thread block
blocks=[]; cur=None
for i in range(start,len(lines)):
    l=lines[i]
    if l.startswith('Total number in stack') or l.startswith('Sort by top of stack'): break
    m=re.match(r'^    (\d+) Thread_\w+(.*)$', l)
    if m:
        cur={'name':m.group(2).strip(),'total':int(m.group(1)),'lines':[]}; blocks.append(cur); continue
    if cur is not None: cur['lines'].append(l)
blk=next((b for b in blocks if want in b['name']), None)
if not blk: print('threads:',[(b['name'],b['total']) for b in blocks][:20]); sys.exit(1)
print('thread:',blk['name'],'samples:',blk['total'])
node_re=re.compile(r'^([ +!:|]*?)(\d+) (.+?)(?:  \(in ([^)]+)\))?(?: \+ \d+)?(?:  \[0x[0-9a-f,]+\])?(?:  \S+:\d+)?$')
stack=[]  # (depth, count, name, lib, printed)
out=[]
for l in blk['lines']:
    m=node_re.match(l)
    if not m: continue
    depth=len(m.group(1)); count=int(m.group(2)); name=m.group(3); lib=m.group(4) or ''
    while stack and stack[-1][0]>=depth: stack.pop()
    parent=stack[-1] if stack else None
    show = count>=minc and (lib=='Tuff' or parent is None or count < parent[1]*0.85)
    stack.append((depth,count,name,lib))
    if show:
        ind=sum(1 for s in stack[:-1] if s[1]>=minc and (s[3]=='Tuff'))  # indent by number of Tuff ancestors
        out.append('%s%5d  %s%s' % ('  '*min(ind,30), count, name[:150], '' if lib in ('Tuff','') else '  ['+lib+']'))
print('\n'.join(out[:int(sys.argv[4]) if len(sys.argv)>4 else 400]))
