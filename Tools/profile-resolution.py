#!/usr/bin/env python3
"""Drive the real compiler tests and reduce their Swift resolution counters."""
import argparse
from collections import Counter, defaultdict
import csv
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

PHASES = ('typing', 'lowering', 'normalization', 'llvm')
CHANGES = ('changedCount', 'changedWitness', 'changedPenalty')
FLAGS = ('HYLO_TABLED_RESOLUTION', 'HYLO_TABLED_TRACE', 'HYLO_TABLED_STDLIB',
         'HYLO_RESOLUTION_PROFILE', 'HYLO_RESOLUTION_TIME_ONLY', 'HYLO_TRACE_COERCIONS',
         'HYLO_TRACE_WITNESSES', 'HYLO_TRACE_COHERENCE')
VEC = 'positive/VecMath.hylo'


def case_name(record):
    if record['standardLibrary']:
        return 'stdlib'
    for path in record['sources']:
        match = re.search(r'/CompilerTests/((?:negative|positive)/[^/]+)', path.replace('\\','/'))
        if match:
            return match[1]
    return None


def counts(rows):
    c = Counter()
    maxima = {}
    for row in rows:
        s = row['stats']
        c.update(s['counts'])
        for key, value in s['maxima'].items():
            maxima[key] = max(maxima.get(key, 0), value)
    return c, maxima


def validate(c, mode):
    a = c['attempts']
    if a != c['completed'] + c['unsupported'] or c['completed'] != c['independent'] + c['assisted']:
        raise ValueError('inconsistent attempt counts')
    if c['completed'] != c['unique'] + c['empty'] + c['tie']:
        raise ValueError('inconsistent answer counts')
    if c['unsupported'] != sum(v for k,v in c.items() if k.startswith('unsupported.')):
        raise ValueError('inconsistent reason counts')
    if mode == 'prefer' and c['unsupported'] != c['fallback']:
        raise ValueError('fallback count does not match unsupported attempts')
    if mode == 'compare':
        if c['reference'] != a or c['fallback']:
            raise ValueError('inconsistent comparison counts')
        keys = CHANGES + ('agree','cutoffUnique','cutoffTie','cutoffEmpty')
        if c['completed'] != sum(c[k] for k in keys):
            raise ValueError('inconsistent comparison outcomes')


def rate(n, total):
    return 'n/a' if not total else '%.2f%%' % (100*n/total)


def ratios(a, b):
    return 'n/a' if not a else '%.3fx' % (b/a)


class Run:
    def __init__(self, args):
        self.args = args
        self.out = Path(tempfile.mkdtemp(prefix='hylo-resolution-')).resolve()
        self.summary = self.out/'summary.txt'
        self.env = {k:v for k,v in os.environ.items() if k not in FLAGS}
        self.env.update(TERM='dumb', NO_COLOR='1')
        self.problems = 0
        self.failed = set()
        self.say('Results in '+str(self.out))

    def say(self, s):
        print(s, flush=True)
        with self.summary.open('a') as f:
            print(s, file=f)

    def problem(self, s):
        self.problems += 1
        self.say('REVIEW  '+s)

    def command(self, name, cmd, flags=None, required=False):
        cmd = list(map(str,cmd))
        extra = flags or {}
        log = self.out/(name+'.log')
        with (self.out/'commands.txt').open('a') as f:
            print(shlex.join(['env']+[k+'='+v for k,v in extra.items()]+cmd), file=f)
        start = time.monotonic()
        with log.open('wb') as f:
            rc = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT,
                                env=dict(self.env, **extra)).returncode
        text = log.read_text(errors='replace')
        if rc or 'HYLO-PROFILE-ERROR' in text:
            self.failed.add(name)
            cause = 'exit '+str(rc) if rc else 'profile write failed'
            issues = [x for x in text.splitlines() if re.search(
                'error:|Fatal error|failed after|HYLO-PROFILE-ERROR|Assertion failed', x)]
            self.problem(name+' '+cause+' (see '+log.name+')')
            for x in (issues or text.splitlines()[-3:])[:5]:
                self.say('  '+x[:300])
            if required:
                raise RuntimeError('prerequisite failed')
        if flags:
            self.say('  %s finished in %.1fs, exit %d' % (name,time.monotonic()-start,rc))
        return text

    def build(self):
        if not Path('Sources/hc/CommandLine.swift').exists():
            raise RuntimeError('Run from the hylo-new checkout root.')
        self.say('Building hc and running the Swift resolver tests...')
        self.command('build',['swift','build','-c','debug','--product','hc'],required=True)
        tests = self.command('tests',['swift','test','-c','debug','--filter',
                                    'TabledResolutionTests'],required=True)
        if 'testProfileCapturesRealSearch' not in tests:
            raise RuntimeError('New Swift profiling test did not run. Check tests.log and the patch.')
        folder = self.command('bin',['swift','build','-c','debug','--show-bin-path'],required=True)
        self.hc = Path(folder.strip().splitlines()[-1])/'hc'
        if not self.hc.is_file():
            raise RuntimeError('Cannot locate '+str(self.hc))
        self.say('Compiler '+str(self.hc))
        if self.args.scope != 'suite':
            log = self.command('root',[self.hc,'--print-stdlib-root'],required=True)
            roots = [Path(s.strip()) for s in log.splitlines() if s.strip().startswith('/')]
            self.generated = next((r/'Generated.hylo' for r in roots if (r/'Generated.hylo').is_file()),None)
            if not self.generated or not Path('StandardLibrary/Sources').is_dir():
                raise RuntimeError('Cannot find standard library sources and Generated.hylo.')

    def collect(self, target, mode, timing=0):
        label = target+'-'+mode+('-time%d'%timing if timing else '-counts')
        d = self.out/label
        d.mkdir()
        flags = dict(HYLO_TABLED_RESOLUTION=mode, HYLO_RESOLUTION_PROFILE=str(d),
                     HYLO_RESOLUTION_TIME_ONLY='1' if timing else '0')
        if target=='stdlib':
            # A fresh standalone compilation. Do not install an experimental archive in a cache.
            flags['HYLO_TABLED_STDLIB']='1'
            cmd = [self.hc,'--module-name','Hylo','--no-std','--no-caching','--verbose',
                   '--emit','ir','-o',d/'Hylo.ir',self.generated,'StandardLibrary/Sources/']
        else:
            # The generated suite observes its real manifests, negative tests and execution checks.
            pattern = r'CompilerTests\.CompilerTests/'
            if target=='vecmath':
                pattern += 'positive_VecMath'
            cmd = ['swift','test','-c','debug','--skip-build','--no-parallel','--filter',pattern]
        self.say('Running '+label+'...')
        self.command(label,cmd,flags)
        rows=[]
        for path in sorted(d.glob('*.json')):
            row = json.loads(path.read_text())
            case = case_name(row)
            if not case or (case=='stdlib') != (target=='stdlib'):
                continue
            if row['mode'] != mode or (row.get('stats') is None) != bool(timing):
                raise ValueError('wrong mode or counters in '+str(path))
            row['case'] = case
            rows.append(row)
        typed = {r['case'] for r in rows if r['phase']=='typing'}
        if not typed or (target!='stdlib' and VEC not in typed):
            self.problem(label+' missing typing records for '+('Hylo' if target=='stdlib' else 'VecMath'))
        if target=='suite' and not all(any(n.startswith(p) for n in typed) for p in ('positive/','negative/')):
            self.problem(label+' missing positive or negative suite coverage')
        if not timing:
            c,_ = counts(rows)
            validate(c,mode)
            if not c['attempts']:
                self.problem(label+' no tabled attempts')
        return rows

    def report(self, label, rows, mode):
        c,m = counts(rows)
        a = c['attempts']
        self.say('%s %s   %d typed inputs, %d attempts, max goals %d, steps %d, penalty %d'%
                 (label,mode,len({r['case'] for r in rows if r['phase']=='typing'}),
                  a,m.get('goals',0),m.get('steps',0),m.get('penalty',0)))
        if mode=='prefer':
            self.say('  Table only %d (%s), assisted %d, fallback %d (%s), nested legacy calls %d'%
                     (c['independent'],rate(c['independent'],a),c['assisted'],c['fallback'],
                      rate(c['fallback'],a),c['nested']))
            self.say('  Completed %d unique, %d ties, %d empty. Above legacy limit %d.'%
                     (c['unique'],c['tie'],c['empty'],c['overLimit']))
            for k in ('fallback','nested'):
                if c[k]:
                    self.say('  %s with pending continuations %d, resumed %d, longest stack %d'%
                             (k,c[k+'.withTail'],c[k+'.resumed'],m.get(k+'.tail',0)))
            self.say('  Legacy cutoffs on fallback %d, nested %d. Legacy threads examined %d.'%
                     (c['fallback.cutoff'],c['nested.cutoff'],c['fallback.threads']+c['nested.threads']))
        else:
            self.say('  Agreement %d, changed counts %d, witnesses %d, penalties %d, unsupported %d'%
                     (c['agree'],c['changedCount'],c['changedWitness'],c['changedPenalty'],c['unsupported']))
            self.say('  Legacy cutoffs %d. Tabled unique %d, ties %d, empty %d, unsupported %d.'%
                     (c['reference.cutoff'],c['cutoffUnique'],c['cutoffTie'],c['cutoffEmpty'],
                      c['reference.cutoff']-c['cutoffUnique']-c['cutoffTie']-c['cutoffEmpty']))
        reasons = [k.split('.')[1]+'='+str(v) for k,v in sorted(c.items()) if k.startswith('unsupported.')]
        if reasons:
            self.say('  Unsupported '+', '.join(reasons))
        if label=='suite' and mode=='prefer':
            for phase in PHASES:
                p,_ = counts(r for r in rows if r['phase']==phase)
                self.say('  %-14s %d attempts, %d fallbacks'%(phase,p['attempts'],p['fallback']))

    def details(self, target, batches):
        records = []
        with (self.out/(target+'-examples.txt')).open('w') as f:
            for mode,rows in batches.items():
                for r in sorted(rows,key=lambda x:(x['case'],x['phase'])):
                    stats = r['stats']
                    records.append(dict(mode=mode,case=r['case'],phase=r['phase'],**stats['counts'],
                                      **{'max.'+k:v for k,v in stats['maxima'].items()}))
                    for key,values in sorted(stats['examples'].items()):
                        for v in values:
                            print(mode,r['case'],r['phase'],key,v,file=f)
        if records:
            fields = ['mode','case','phase']+sorted(set().union(*(r.keys() for r in records))-{'mode','case','phase'})
            with (self.out/(target+'-counts.csv')).open('w',newline='') as f:
                writer = csv.DictWriter(f,fields,restval=0)
                writer.writeheader()
                writer.writerows(records)
        suspects = Counter()
        for r in records:
            if r['mode']=='prefer':
                suspects[r['case']]+=r.get('fallback',0)
        if sum(suspects.values()):
            self.say('  Most fallbacks '+', '.join('%s=%d'%kv for kv in suspects.most_common(5) if kv[1]))
        changes = [r for r in records if any(r.get(k) for k in CHANGES)]
        if changes:
            self.problem('%d phase records with non-cutoff disagreements. See %s-examples.txt.'%
                         (len(changes),target))
            for r in changes[:5]:
                self.say('  '+r['case']+' '+r['phase'])
        for k in ('fallback.cutoff','nested.cutoff'):
            if any(r.get(k) for r in records if r['mode']=='prefer'):
                self.problem(target+' still reached the legacy limit on '+k)

    def measure(self, target):
        if not self.args.rounds:
            return
        samples = defaultdict(list)
        fields = ['round','case','phase','off_seconds','prefer_seconds','ratio']
        with (self.out/(target+'-timing.csv')).open('w',newline='') as f:
            csvout = csv.writer(f)
            csvout.writerow(fields)
            for n in range(1,self.args.rounds+1):
                runs = {}
                for mode in (('off','prefer') if n%2 else ('prefer','off')):
                    rows = self.collect(target,mode,n)
                    runs[mode] = {(r['case'],r['phase']):r['seconds'] for r in rows}
                    if len(rows)!=len(runs[mode]):
                        self.problem(target+' duplicate timing records')
                a,b = runs['off'],runs['prefer']
                if any(target+'-'+mode+'-time'+str(n) in self.failed for mode in runs):
                    self.say('  Dropping failed timing pair '+str(n))
                    continue
                if not a or a.keys()!=b.keys():
                    self.problem(target+' unmatched phases, dropping round '+str(n)+' '+str(sorted(a.keys()^b.keys())[:5]))
                    continue
                for key in sorted(a):
                    csvout.writerow([n,*key,a[key],b[key],ratios(a[key],b[key])])
                for label in ([target,'VecMath'] if target=='suite' else [target]):
                    for part in ('typing','all phases'):
                        keys = [k for k in a if (label!='VecMath' or k[0]==VEC)
                                and (part!='typing' or k[1]=='typing')]
                        if keys:
                            samples[label,part].append((sum(a[k] for k in keys),sum(b[k] for k in keys)))
        if not samples:
            self.problem(target+' no usable timing pairs')
            return
        self.say('Counter-free medians in seconds, off -> prefer')
        for (label,part),pairs in samples.items():
            x,y = (statistics.median(v) for v in zip(*pairs))
            self.say('  %-8s %-10s %.5f -> %.5f   %s   n=%d'%(label,part,x,y,ratios(x,y),len(pairs)))

    def run(self):
        self.build()
        for target in {'smoke':['stdlib','vecmath'],'all':['stdlib','suite']}.get(
                self.args.scope,[self.args.scope]):
            batches = {}
            for mode in ('compare','prefer'):
                rows = self.collect(target,mode)
                batches[mode] = rows
                self.report(target,rows,mode)
                if target=='suite':
                    self.report('VecMath',[r for r in rows if r['case']==VEC],mode)
            keys = [Counter((r['case'],r['phase']) for r in rows) for rows in batches.values()]
            if keys[0]!=keys[1]:
                self.problem(target+' different phase coverage '+str(list((keys[0]-keys[1])+(keys[1]-keys[0]))[:5]))
            self.details(target,batches)
            self.measure(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--scope',choices=['all','smoke','suite','stdlib','vecmath'],default='all',
                        help='all = stdlib and generated suite, smoke = stdlib and VecMath')
    parser.add_argument('--rounds',type=int,default=1,
                        help='paired counter-free timing runs per target (0 skips timing)')
    parser.add_argument('--no-copy',action='store_true',help='leave clipboard unchanged')
    args = parser.parse_args()
    if args.rounds<0:
        parser.error('rounds must be nonnegative')
    run = Run(args)
    try:
        run.run()
    except (RuntimeError,OSError,ValueError,KeyError,IndexError) as error:
        run.problem(str(error))
    run.say('Outcomes requiring review = %d'%run.problems)
    if not args.no_copy and shutil.which('pbcopy'):
        if subprocess.run(['pbcopy'],input=run.summary.read_bytes()).returncode==0:
            print('Summary copied to clipboard.')
    return int(bool(run.problems))


if __name__ == '__main__':
    sys.exit(main())
