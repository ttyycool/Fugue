import json,subprocess
from pathlib import Path

def classify_boundary_gaps(changes, endpoint, spatial_tolerance):
 active,tail=[],[]
 for a,b in zip(changes,changes[1:]):
  item={'from':a['elapsed'],'to':b['elapsed'],'gap':b['elapsed']-a['elapsed']}
  (tail if abs(a['right']-endpoint)<=spatial_tolerance else active).append(item)
 return active,tail

def analyze(x, budget=.12):
 r=x['recordingReport'];video=r['video'];w=1280
 original=x['scenes'][0]['actions'][0]['sample']['frames'][0]['state']['panes'][0]['id']
 frames=json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_frames','-show_entries','frame=best_effort_timestamp_time','-of','json',video],text=True))['frames'];pts=[float(f['best_effort_timestamp_time'])for f in frames]
 raw=subprocess.check_output(['ffmpeg','-v','error','-i',video,'-vf','format=rgb24,crop=1280:1:0:400','-fps_mode','passthrough','-enc_time_base','1:1000000','-f','rawvideo','-pix_fmt','rgb24','-']);assert len(raw)==len(pts)*w*3,(len(raw),len(pts))
 first=next(f['presentationUptime']for f in r['sourceFrames']if f['status']==0);poses=[]
 for i,pt in enumerate(pts):
  row=raw[i*w*3:(i+1)*w*3];columns=[j for j in range(w)if row[j*3]<160 and row[j*3+1]<180 and row[j*3+2]-row[j*3]>14 and row[j*3+2]-row[j*3+1]>7 and row[j*3+1]-row[j*3]>5]
  cue=set(columns);left=40;right=40
  if 40 not in cue:raise RuntimeError('Owned blue core cue absent')
  while left-1 in cue:left-=1
  while right+1 in cue:right+=1
  columns=list(range(left,right+1))
  poses.append({'time':first+pt-pts[0],'left':min(columns)if columns else None,'right':max(columns)if columns else None})
 report={'foregroundQualified':r['foregroundQualified'],'source':video,'anchorAssumption':'First complete SCK source frame maps to first encoded video frame; at most one capture frame uncertainty. Optical row at y=400 tracks the blue program background.','scenes':[]}
 for scene in x['scenes']:
  out={'name':scene['name'],'actions':[]}
  for action in scene['actions']:
   m=action['sample'];start=m['startedAt'];end=start+m['frames'][-1]['elapsed'];p=[{'elapsed':v['time']-start,'right':v['right']}for v in poses if start<=v['time']<=end and v['right']is not None]
   distinct=[]
   for v in p:
    if not distinct or v['right']!=distinct[-1]['right']:distinct.append(v)
   low=min(v['right']for v in p);high=max(v['right']for v in p)
   final=next(p for p in m['frames'][-1]['state']['panes']if p['id']==original)['actual'];endpoint=final['x']+final['width']-1
   tolerance=max(4,(high-low)*.01);gaps,tail=classify_boundary_gaps(distinct,endpoint,tolerance)
   item={'action':action['name'],'mainCallbackGap':m['maxCallbackGap'],'endpointRange':[low,high],'movingBoundaryUpdates':len(distinct),'maxMovingBoundaryGap':max([v['gap']for v in gaps],default=0),'endpoint':endpoint,'spatialTolerancePixels':tolerance,'spatialTailGaps':tail,'maxRawBoundaryGap':max([g['gap']for g in gaps+tail],default=0),'poses':p,'changes':distinct}
   out['actions'].append(item)
   item['opticalWithinBudget']=high-low>300 and len(distinct)>=5 and item['maxMovingBoundaryGap']<=budget
  report['scenes'].append(out)
 report['boundaryTracking']='Contiguous dark-blue core run containing x=40; bright Glass reflections excluded. Native final geometry defines the endpoint. Gaps within 1% of movement or 4 pixels of it are retained as spatial-resolution tails, not certified as frame cadence.'
 report['budgetSeconds']=budget
 report['opticalMotionWithinBudget']=report['foregroundQualified']and not r['captureError']and all(a['opticalWithinBudget']for s in report['scenes']for a in s['actions'])and [s['name']for s in report['scenes']]==['classic','glass-default','glass-panes']and all(len(s['actions'])==4 for s in report['scenes'])
 return report

if __name__ == "__main__":
 import argparse
 parser=argparse.ArgumentParser();parser.add_argument("input",type=Path);parser.add_argument("output",type=Path);args=parser.parse_args()
 report=analyze(json.loads(args.input.read_text()));args.output.write_text(json.dumps(report,indent=2)+"\n")
 print(json.dumps({"opticalMotionWithinBudget":report["opticalMotionWithinBudget"],"scenes":[{"name":s["name"],"gaps":[a["maxMovingBoundaryGap"]for a in s["actions"]]}for s in report["scenes"]]},indent=2))
 if not report["opticalMotionWithinBudget"]:raise SystemExit(1)
