#!/usr/bin/env python3
"""Compare v10 pruning with submitting the same obligations to the ordinary resolver."""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--hc', type=Path, help='reuse an already patched compiler')
parser.add_argument('--no-copy', action='store_true')
args = parser.parse_args()
original = Path('Tests/CompilerTests/positive/coercion-derivability-cache.hylo')
if not original.exists():
    parser.error('Run from the hylo-new checkout root.')
env = {k:v for k,v in os.environ.items() if not k.startswith(
    ('HYLO_TABLED_', 'HYLO_TRACE_', 'HYLO_RESOLUTION_', 'HYLO_COERCION_PROBE'))}
env.update(TERM='dumb', NO_COLOR='1')
hc = args.hc
if hc is None:
    subprocess.run(['swift','build','-c','debug','--product','hc'],env=env,check=True)
    folder = subprocess.check_output(['swift','build','-c','debug','--show-bin-path'],
                                     env=env,text=True).strip().splitlines()[-1]
    hc = Path(folder)/'hc'
hc = hc.resolve()
if not hc.is_file():
    parser.error('Compiler missing at '+str(hc))
out = Path(tempfile.mkdtemp(prefix='hylo-filter-')).resolve()
summary = []
def say(s):
    summary.append(s)
    print(s, flush=True)

bounds = 'T == U, Box<U> == V'
def fixture(rules, pair=False, where=bounds):
    # D is direct, C conditional. Both have identical heads.
    head = 'Pair<Box<T>, Box<T>>' if pair else 'Box<T>'
    goal = 'Pair<V, V>' if pair else 'V'
    lines = ['trait P {}','struct Box<X> {}','struct Pair<X, Y> {}',
             'fun need<W is P>() {}','fun f<T, U, V where '+where+'>() {']
    for kind in rules:
        context = '<where Box<T> == V> => ' if kind=='C' else ''
        lines.append('  given '+context+head+' is P {}')
    return '\n'.join(lines+['  need<'+goal+'>()', '}', ''])

cases = {
    'Equality': 'struct Box<X> {}\nfun need<A, B where A == B>() {}\n'
                'fun f<T, U, V where '+bounds+'>() { need<Box<T>, V>() }\n',
    'Explicit': fixture('C',True,bounds+', Box<T> == V'),
    'NoLink': fixture('C',False,'T == U'),
    'SingleDirect': fixture('D'),
    'SingleConditional': fixture('C'),
    'PairDirect': fixture('D',True),
    'PairConditional': fixture('C',True),
    'Original': original.read_text(),
    'Reversed': fixture('CD',True),
}
say('Results in '+str(out))
say('Compiler '+str(hc))
say('Compare mode. Legacy decides typing. A accepted, R rejected, I inference error, ! failure.')
say('Each trace gives callee, legacy answer count @ rounds, table count or fallback reason. * cutoff.')
say('Filter decisions are from legacy. p is pending requirements, n is mismatched components.')
problems = []
def run(name,src,mode):
    prefix = name+'.'+mode
    ast = out/(prefix+'.ast')
    cmd = [str(hc),'--no-std','--module-name',name,'--emit','typed-ast','-o',str(ast),str(src)]
    options = dict(env,HYLO_TABLED_RESOLUTION='compare',HYLO_TABLED_TRACE='*',
                   HYLO_COERCION_PROBE=mode)
    try:
        proc = subprocess.run(cmd,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,
                              timeout=20,env=options)
        rc,raw = proc.returncode,proc.stdout
    except subprocess.TimeoutExpired as ex:
        rc,raw = -1,(ex.stdout or b'')+b'\nTIMEOUT'
    (out/(prefix+'.log')).write_bytes(raw)
    log = re.sub(r'\x1b\[[0-9;]*m','',raw.decode(errors='replace'))
    errors = [s.partition('error:')[2].strip() for s in log.splitlines() if 'error:' in s]
    if rc==0 and ast.is_file() and ast.stat().st_size and not errors:
        verdict = 'A'
    elif rc==1 and errors and all(e.startswith(('no coercion','no given instance',
          'multiple given','not enough context')) for e in errors):
        verdict = 'I' if any(e.startswith('not enough context') for e in errors) else 'R'
    else:
        verdict = '!'
        problems.append(prefix+' exit '+str(rc))
    rows,events = [],Counter()
    for line in log.splitlines():
        if not line.startswith(('HYLO-TABLED ','HYLO-FILTER ')):
            continue
        key,data = line.split(' ',1)
        r = json.loads(data)
        if key=='HYLO-FILTER':
            if r['path']=='legacy':
                events[(r['lhs'],r['rhs'],r['pending'],r['components'],r['decision'])]+=1
        elif r['module']==name and r['mode']=='compare':
            cutoff = r['cutoff']=='yes'
            if not cutoff and r.get('comparison')=='different':
                problems.append(prefix+' differing witnesses')
            rows.append('%s %s@%s%s/%s'%(r['callee'],r['legacy'],r['rounds'],
                        '*' if cutoff else '',r.get('count',r['result'])))
    if not rows:
        problems.append(prefix+' missing search trace')
    if name in ('Explicit','Equality','NoLink') and verdict!=('R' if name=='NoLink' else 'A'):
        problems.append(prefix+' unexpected control')
    if name in ('SingleDirect','PairDirect','Original') and not events:
        problems.append(prefix+' no legacy filter events')
    say('%-18s %-7s %s  %s'%(name,mode,verdict,', '.join(rows)))
    for (x,y,p,n,d),k in events.most_common(5):
        say('  %s ~ %s  p=%s n=%s  %s x%d'%(x,y,p,n,d,k))
    if errors or verdict=='!':
        say('  '+(errors or log.splitlines() or ['no output'])[0][:170])

for name,text in cases.items():
    src = out/(name+'.hylo')
    src.write_text(text)
    for mode in ('observe','retry'):
        run(name,src,mode)
say('Harness and control checks: '+(', '.join(problems) if problems else 'OK'))
report = '\n'.join(summary)+'\n'
(out/'summary.txt').write_text(report)
if not args.no_copy and shutil.which('pbcopy'):
    if subprocess.run(['pbcopy'],input=report.encode()).returncode==0:
        print('Copied summary to clipboard.')
raise SystemExit(int(bool(problems)))
