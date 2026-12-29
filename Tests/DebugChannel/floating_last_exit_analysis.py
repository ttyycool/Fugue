"""Track a real PTY purple stripe through a final floating-layer exit."""
import json,subprocess
from pathlib import Path

def analyze(video,source_frames,close_uptime):
 frames=json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_frames','-show_entries','frame=best_effort_timestamp_time','-of','json',video],text=True))['frames'];times=[float(f['best_effort_timestamp_time'])for f in frames]
 first=next(f['presentationUptime']for f in source_frames if f['status']==0)
 reference=json.loads((Path(__file__).resolve().parents[1]/'FugueTests/Fixtures/reference-final-floating-exit-1696.json').read_text());assert reference['expected']=='stable-until-removal'
 width,height=reference['roi'][2:];size=width*height*3
 raw=subprocess.check_output(['ffmpeg','-v','error','-i',video,'-vf','format=rgb24,crop='+':'.join(map(str,[width,height,*reference['roi'][:2]])),'-fps_mode','passthrough','-enc_time_base','1:1000000','-f','rawvideo','-pix_fmt','rgb24','-']);assert len(raw)==size*len(times)
 points=[]
 for i,t in enumerate(times):
  elapsed=first+t-times[0]-close_uptime
  if not(-.08<elapsed<.7):continue
  data=raw[i*size:(i+1)*size];cue=[(data[j+1],j//3%width,j//3//width)for j in range(0,len(data),3)if data[j]-data[j+1]>25 and data[j+2]-data[j]>15 and data[j+1]<200]
  points.append({'elapsed':elapsed,'count':len(cue),'minGreen':min((p[0]for p in cue),default=None),'bounds':[min((p[1]for p in cue),default=0),min((p[2]for p in cue),default=0),max((p[1]for p in cue),default=0),max((p[2]for p in cue),default=0)]})
 baseline=next(p for p in points if p['count']>100)
 live=[p for p in points if p['elapsed']>=0 and p['count']>100]
 changed=[p for p in live if abs(p['minGreen']-baseline['minGreen'])>reference['colorTolerance'] or max(abs(a-b)for a,b in zip(p['bounds'],baseline['bounds']))>reference['extentTolerancePixels']]
 absent=[p for p in points if p['elapsed']>=0 and p['count']<10]
 result={'scope':'Purple PTY stripe in last floating layer, one recorded 1280x800 window','limit':'Fixed ROI and recorded platform; disappearance delay includes capture latency and is not an exact timing claim','baseline':baseline,'samples':points,'intermediateFadeOrScale':changed,'disappeared':bool(absent),'stableUntilRemoval':bool(live)and not changed,'lastVisibleAt':live[-1]['elapsed']if live else None,'firstAbsentAt':absent[0]['elapsed']if absent else None}
 result['passed']=result['stableUntilRemoval']and result['disappeared'];return result
