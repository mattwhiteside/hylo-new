#!/usr/bin/env python3
"""Probe the legacy coercion filter or check ground equality in the tabled resolver."""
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
parser.add_argument('--closure',action='store_true',
                    help='test tabled resolution with congruence closure, without forced retries')
parser.add_argument('--no-copy', action='store_true')
args = parser.parse_args()
original = Path('Tests/CompilerTests/positive/coercion-derivability-cache.hylo')
if not original.exists():
    parser.error('Run from the hylo-new checkout root.')
env = {k:v for k,v in os.environ.items() if not k.startswith(
    ('HYLO_TABLED_', 'HYLO_TRACE_', 'HYLO_RESOLUTION_', 'HYLO_COERCION_PROBE', 'HYLO_CONGRUENCE_CLOSURE'))}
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
if not args.closure:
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

# The original two-mode probe is kept available. The closure probe never sets retry.
def check_closure(name, text, expected, imports=()):
    src = out/(name+'.hylo')
    src.write_text(text)
    ast = out/(name+'.ast')
    cmd = [str(hc),'--no-std','--module-name',name,'--module-search-path',str(out)]
    for m in imports:
        cmd += ['--import',m]
    cmd += ['--emit','typed-ast','-o',str(ast),str(src)]
    profile = out/(name+'.profile')
    profile.mkdir()
    options = dict(env,HYLO_TABLED_RESOLUTION='prefer',HYLO_TABLED_TRACE='*',
                   HYLO_CONGRUENCE_CLOSURE='1',HYLO_RESOLUTION_PROFILE=str(profile))
    try:
        proc = subprocess.run(cmd,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,
                              timeout=20,env=options)
        rc,raw = proc.returncode,proc.stdout
    except subprocess.TimeoutExpired as ex:
        rc,raw = -1,(ex.stdout or b'')+b'\nTIMEOUT'
    (out/(name+'.log')).write_bytes(raw)
    log = re.sub(r'\x1b\[[0-9;]*m','',raw.decode(errors='replace'))
    rows = [json.loads(line.split(' ',1)[1]) for line in log.splitlines()
            if line.startswith('HYLO-TABLED ')]
    rows = [r for r in rows if r['module']==name and r['mode']=='prefer']
    failures = [r['result'] for r in rows if r['result']!='resolved']
    errors = [s.partition('error:')[2].strip() for s in log.splitlines() if 'error:' in s]
    ok = rc==0 and ast.is_file() and ast.stat().st_size>0 and not errors
    denied = rc==1 and bool(errors) and all(
        e.startswith(('no coercion','no given instance','cannot pass value','multiple given'))
        for e in errors)
    issues = []
    if not (ok if expected else denied):
        issues.append('expected '+('acceptance' if expected else 'a resolution diagnostic'))
    if failures:
        issues.append('fallback '+','.join(sorted(set(failures))))
    records = [json.loads(p.read_text()) for p in profile.glob('*.json')]
    counts = [r['stats']['counts'] for r in records if r['phase']=='typing'
              and r['module']==name and r['mode']=='prefer' and r.get('stats')]
    if len(counts)!=1 or counts[0].get('attempts')!=len(rows):
        issues.append('missing profile or incomplete trace')
    elif counts[0].get('independent',0)!=len(rows) or counts[0].get('nested',0):
        issues.append('legacy work in typing')
    qs,proved,lifts = (sum(int(r.get(key,0)) for r in rows)
                        for key in ('ccQueries','ccProven','ccLifts'))
    if not qs:
        issues.append('no closure trace')
    if expected and not proved:
        issues.append('no proof')
    # Explicit generic calls are traced by the v10 filter patch under their base name.
    calls = [r for r in rows if r['callee']=='need']
    if 'need<' in text:
        if not calls:
            issues.append('missing need trace')
        elif not any(int(r.get('ccQueries',0)) and r.get('count')==str(int(expected))
                     for r in calls):
            issues.append('wrong evidence count for need')
    if name=='SeparateScopes' and not any(r.get('count')=='1' for r in calls):
        issues.append('missing successful call in first scope')
    if name=='MissingPremise' and not any(int(r.get('ccProven',0)) and
            int(r.get('ccProven',0))<int(r.get('ccQueries',0)) for r in calls):
        issues.append('expected both proven transport and unproven prerequisite')
    if name in ('PairDirect','PairConditional','Original','Reversed','Nested','Lift','Split') and not lifts:
        issues.append('missing congruence step')
    if name in ('Original','Reversed','PairDirect','PairConditional') and calls:
        steps = 4 if name=='PairConditional' else 3
        if not any(r.get('steps')==str(steps) and r.get('count')=='1' for r in calls):
            issues.append('wrong proof cost or tie')
    steps = ','.join(r.get('steps','-') for r in calls) or '-'
    say('%-7s %-20s %-6s %3d %3d %3d  %s'%(
        'REVIEW' if issues else 'OK',name,'accept' if ok else 'reject' if denied else 'error',
        qs,proved,lifts,steps))
    if issues:
        problems.append(name)
        say('  '+', '.join(issues))
        if errors or rc not in (0,1):
            say('  '+(errors or log.splitlines()[-1:] or ['exit '+str(rc)])[0][:200])

def closure_suite():
    say('Prefer + congruence closure. Columns: case, result, queries, proven, lifts, need steps.')
    say('Any fallback or absent closure trace is flagged, including for a rejected input.')
    for name,text in cases.items():
        check_closure(name,text,name!='NoLink')
    for name,order in [('BoundsForward',bounds),('BoundsReverse','Box<U> == V, T == U')]:
        check_closure(name,fixture('D',True,order),True)
    def eq(where, goal, params='T, U, V'):
        return ('struct Box<X> {}\nfun need<A, B where A == B>() {}\n'
                'fun f<'+params+' where '+where+'>() { need<'+goal+'>() }\n')
    check_closure('Lift',eq(bounds,'Box<T>, Box<U>'),True)
    check_closure('Symmetry',eq(bounds,'V, Box<T>'),True)
    check_closure('Nested',eq(bounds,'Box<Box<T>>, Box<V>'),True)
    check_closure('NoInverse',eq('Box<T> == Box<U>','T, U','T, U'),False)
    check_closure('Disconnected',eq('T == U','Box<T>, V'),False)
    check_closure('PartialPair',fixture('D',True).replace(
        'Pair<Box<T>, Box<T>>','Pair<Box<T>, Other>').replace('trait P {}',
        'trait P {}\nstruct Other {}'),False)
    # The head can be transported, but its independent prerequisite is missing.
    check_closure('MissingPremise',fixture('C',True).replace(
        '<where Box<T> == V>', '<where T == V>'),False)
    # Two functions in the same module have different visible equations.
    check_closure('SeparateScopes',fixture('D')+
        'fun other<T, U, V where T == U>() { given Box<T> is P {}\n  need<V>()\n}\n',False)
    ts = ['T'+str(i) for i in range(25)]
    chain = [a+' == '+b for a,b in zip(ts,ts[1:])]
    for label,cs in [('Chain24',chain),('ChainReverse',chain[::-1])]:
        check_closure(label,eq(', '.join(cs),'Box<T0>, Box<T24>',', '.join(ts)),True)
    check_closure('ChainBroken',eq(', '.join(chain[:11]+chain[12:]),
                                   'Box<T0>, Box<T24>',', '.join(ts)),False)
    # Exercise the actual repository tests, including two independent P witnesses.
    for name,side,file in [('Associated','positive','associated-type-equality'),
                           ('DistinctWitnesses','negative','associated-type-inequality'),
                           ('Transfer','positive','conformance-via-equivalence'),
                           ('EqualityLaws','positive','equality')]:
        path = original.parent.parent/side/(file+'.hylo')
        check_closure(name,path.read_text(),side=='positive')
    # Build just the provider through normalized IR. Clients stop after typing.
    provider = out/'ProofKit.hylo'
    provider.write_text('public trait P {}\npublic struct Box<X> {}\npublic fun need<W is P>() {}\n')
    archive = out/'ProofKit.hylomodule'
    cmd = [str(hc),'--no-std','--module-name','ProofKit','--emit','ir',
           '--emit-module-to',str(archive),'-o',str(out/'ProofKit.ir'),str(provider)]
    try:
        proc = subprocess.run(cmd,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,env=env,timeout=20)
        (out/'ProofKit.log').write_bytes(proc.stdout)
        if proc.returncode or not archive.is_file() or not archive.stat().st_size:
            problems.append('ProofKit')
            say('REVIEW  Archive unavailable, see ProofKit.log')
            return
    except subprocess.TimeoutExpired:
        problems.append('ProofKit timeout')
        return
    for name,where,wanted in [('Split',bounds,True),('SplitMissing','T == U',False)]:
        code = ('import ProofKit\nfun client<T, U, V where '+where+'>() {\n'
                '  given Box<T> is P {}\n  need<V>()\n}\n')
        check_closure(name,code,wanted,['ProofKit'])

if args.closure:
    closure_suite()
else:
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
