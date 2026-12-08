# Checks every worked example in the target architecture (v3 through v3.2.1)
# with exact decimals: allocation cells, revisions, the invoice, ROI and the
# Phase 1 sample report. Source of truth: docs/architecture/validate_examples.py
# on claude/peek-architecture-v3 (PR #21); this copy differs only in that it
# exits non-zero when a check fails, so CI can run it (Phase 1 plan, W6).
# The engine reproduces the allocation numbers in
# src/test/allocation/engine.test.ts, and the invoice in
# supabase/tests/database/financial_adjustments.test.sql.
#
#   python3 scripts/validate_examples.py
import sys
_failed = []
def _ok(c, m):
    print(('PASS ' if c else 'FAIL ') + m)
    if not c: _failed.append(m)
from decimal import Decimal as D, ROUND_HALF_UP
import math
ok=_ok
c2=lambda x: D(str(x)).quantize(D('0.01'),ROUND_HALF_UP)
def lr(total, parts):  # largest remainder, deterministic order
    total=D(str(total)); fl=[(D(str(p))*100).to_integral_value(rounding='ROUND_FLOOR')/100 for p in parts]
    rem=int(((total-sum(fl))*100).to_integral_value())
    order=sorted(range(len(parts)),key=lambda i:(-(D(str(parts[i]))-fl[i]),i))
    for i in order[:rem]: fl[i]+=D('0.01')
    return fl
# v3 cell A
p=dict(i=3,o=15,cr=.3,cw=3.75); w=lambda q:sum(q[k]*p[k] for k in q)
plat=dict(i=40,o=6,cr=100,cw=8); sup=dict(i=20,o=2,cr=80,cw=4); cod=dict(i=10,o=3,cr=10,cw=3)
E=w(plat); f=243/E; a=lr(243,[f*w(sup),f*w(cod),f*(E-w(sup)-w(cod))])
ok(E==270 and a==[D('116.10'),D('80.33'),D('46.57')] and sum(a)==243,'v3 cell A pricing-aware %s'%a)
t=lr(243,[243*106/154,243*26/154,243*22/154]); ok(t==[D('167.26'),D('41.03'),D('34.71')],'v3 cell A token-share %s'%t)
ok(abs(f*w(sup)*0+0.9*0.4*15-5.40)<1e-9,'retry waste 5.40')
# cell B,C,D, day total
ok(1.2*5+.3*25==13.5 and .8*5+.2*25==9,'cell B')
ok(c2(8*5.30/8.48)==D('5.00') and c2(8*3.18/8.48)==D('3.00'),'cell D')
ok(D('116.10')+D('89.33')+D('13.50')+D('10')+D('8')+D('46.57')==D('283.50'),'day total 283.50')
# run (v3 8.5) and v3.2 revision
sonnet_in=0.12; sonnet_out=0.002+0.030  # M tokens: attempt1 2k out; attempt2 120k in 30k out
ok(abs(0.002*15-0.03)<1e-12 and abs(0.12*3+0.03*15-0.81)<1e-12,'run span estimates')
ok(abs(0.03*5+0.006*25-0.30)<1e-12,'opus span 0.30')
r41=sonnet_in*2.70+sonnet_out*13.50+0.30+0.02; r57=sonnet_in*2.64+sonnet_out*13.20+0.30+0.02
ok(abs(r41-1.076)<1e-9 and abs(r57-1.0592)<1e-9,'run epoch41 %.4f epoch57 %.4f'%(r41,r57))
f2=237.60/270; a2=lr(237.60,[f2*129,f2*89.25,f2*51.75]); ok(abs(f2-0.88)<1e-12 and a2==[D('113.52'),D('78.54'),D('45.54')],'cell A revised %s'%a2)
# v3.1 within tolerance + coarse
ok(c2(50*30.45/50.75)==D('30.00') and c2(50*20.30/50.75)==D('20.00'),'within tolerance')
pbar=180/148; wc=23*pbar+45; a3=lr(243,[.9*129,.9*wc,.9*(270-129-wc)])
ok(a3==[D('116.10'),D('65.68'),D('61.22')] and sum(a3)==243,'coarse %s, understatement %s'%(a3,D('80.33')-a3[1]))
# invoice
inv=10000-500-300-50+1656+D('17.40'); ok(inv==D('10823.40'),'invoice total')
ok(D('0.18')*(10000-500-300)==1656,'GST')
ok(3800+2850+1425+1425-300-50+D('17.40')==D('9167.40'),'AI spend excl tax')
# support
z=1.6448536; se=math.sqrt(.4*.6/10000+.05*.95/1111); lb=.35-z*se; tick=math.floor(lb*10000)
ok(tick==3365 and round(tick*12/60)==673,'support lb tickets %d hours %d'%(tick,round(tick*12/60)))
ok(15000-300==14700 and abs((14700-3600)/3600-3.083)<1e-3,'support verified ROI 3.08')
ok((673-500)*30==5190 and abs((14700+5190-3600)/3600-4.525)<1e-3,'support potential 4.5x')
ok(c2(3600/3365)==D('1.07'),'cost per ticket 1.07')
# coding
ok(40*11.8==472 and c2(6000/472)==D('12.71') and abs(.13*40*12000-62400)<1e-6 and (24000-6000)/6000==3,'coding')
# sales
n1,n0=48000,12000; se=math.sqrt(.015*.985/n1+.012*.988/n0); lo=.003-z*se; hi=.003+z*se
deals=lo*8000; rev=deals*10; contr=rev*.6; net=contr-8
print('sales CI %.4f%%..%.4f%% deals %.3f rev %.2fL contr %.2fL net %.2fL roi %.3f'%(lo*100,hi*100,deals,rev,contr,net,net/8))
se1=math.sqrt(.015*.985/8000+.012*.988/2000); print('1-month CI %.3f..%.3f pp'%((.003-z*se1)*100,(.003+z*se1)*100))
zb=0.8416212; n0r=(z+zb)**2*(.015*.985/4+.012*.988)/.003**2; print('required holdout %.0f AI %.0f total %.0f'%(n0r,4*n0r,5*n0r))
# phase-1 sample report
ok(6200+2500+1300==10000 and 8400+1600==10000 and 6500+1600+1900==10000,'phase-1 report sums')
ok(c2((10000/8900-1)*100)==D('12.36'),'MoM +12.4%')

# ---- v3.2.1 additions ----
roi=lambda v,c:(v-c)/c
ok(abs(roi(14700,3600)-3.083)<1e-3 and roi(24000,6000)==3.0 and roi(54,8)==5.75,'ROI formula (V-C)/C, monthly, all examples')
ok(roi(54*6,8*6)==roi(54,8),'sales: 6-month cumulative ROI equals monthly ROI when both sides use the same period')
# Phase 1 coverage: dimensions are reported separately, never summed across dimensions
total=10000; app=6500; person=1600; unattr=1900
ok(app+person+unattr==total and (app+person)/total==0.81 and app/total==0.65,'P1 before: overall 81%, application 65%')
ok((app+1900)/total==0.84 and (app+person+1900)/total==1.0,'P1 after binding $1,900: application 84%, overall 100%')
# duplicate uncertainty (C4): f=0.9, Support possible-duplicate weight $2.40 against an allocation of 116.10
du=0.9*2.40; ok(c2(du)==D('2.16') and du/116.10>0.01,'dup uncertainty $2.16 = 1.86% > 1% -> provisional')
# effective suppression state (C4): append-only actions resolved as of a watermark
acts=[('E2','suppress',100),('E2','unmerge',300)]
def suppressed(ev,wm):
    a=[x for x in acts if x[0]==ev and x[2]<=wm]
    return bool(a) and max(a,key=lambda x:x[2])[1]=='suppress'
ok(suppressed('E2',200) and not suppressed('E2',400),'E2 suppressed at epoch-41 watermark, restored at epoch-57 watermark')

if _failed:
    print('%d check(s) failed' % len(_failed))
    sys.exit(1)
print('all checks passed')
