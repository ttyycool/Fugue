"""Check actual retiring foreground/material presence; capture success is not acceptance."""
import argparse,json
from pathlib import Path

def check(e):
 assert e['capturePassed']and e['exitCode']==0 and e['socketRemoved']and not e['remainingChildren']
 result={'scope':'Active Glass floating upper/lower close in both densities and pane-glass settings','limit':'Native render lifetime and background fade/scale; not exact all-pixel foreground opacity certification','cases':[],'passed':True}
 assert len(e['cases'])==8
 for case in e['cases']:
  m=case['sample'];assert m['foregroundEligible'];points=[]
  for f in m['frames']:
   w=f['state'];survivor=next(p for p in w['panes']if p['id']==case['survivor']);assert survivor['viewIdentity']==case['survivorIdentity']
   fore=[p for p in w['renderedTerminals']if p['pane']==case['closing']and p['visible']];paints=[p for p in w['materials']if p.get('pane')==case['closing']and p['visible']]
   active=[i for i,p in enumerate(w['materials'])if p.get('pane')==case['survivor']];exiting=[i for i,p in enumerate(w['materials'])if p.get('pane')==case['closing']]
   closed=any(p['closed']for p in fore)
   points.append({'elapsed':f['elapsed'],'foregroundPresent':bool(fore),'closed':closed,'backgroundPresent':bool(paints),'opacity':[p['presentationOpacity']for p in paints],'scale':[p['presentationScale']for p in paints],'aboveLive':not active or not exiting or min(exiting)>max(active)})
  retained=[p for p in points if p['closed']and p['foregroundPresent']]
  lifetime=bool(retained)and all(p['backgroundPresent']for p in retained)
  fade=any(any(.02<a<.98 for a in p['opacity'])for p in retained)
  scale=any(any(.85<a<.995 for a in p['scale'])for p in retained)
  above=all(p['aboveLive']for p in retained)
  cleaned=not points[-1]['foregroundPresent']and not points[-1]['backgroundPresent']
  ok=lifetime and fade and scale and above and cleaned
  result['cases'].append({'name':case['name'],'passed':ok,'lifetimeMatches':lifetime,'fadeObserved':fade,'scaleObserved':scale,'aboveLive':above,'cleaned':cleaned,'points':points});result['passed'] &= ok
 return result
if __name__=='__main__':
 parser=argparse.ArgumentParser();parser.add_argument('input',type=Path);parser.add_argument('output',type=Path);args=parser.parse_args();result=check(json.loads(args.input.read_text()));args.output.write_text(json.dumps(result,indent=2)+'\n');print(result['passed']);raise SystemExit(0 if result['passed']else 1)
