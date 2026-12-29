"""Compare material and foreground geometry observed in the same owned UI sample."""
import json, subprocess
from pathlib import Path
from glass_motion_analysis import classify_boundary_gaps

def foreground_rect(pane):
    """Observe body/header union after native card transforms, in root coordinates."""
    body=pane['actual'];header=pane['header'];assert header['visible']
    head=header['actual'];left=min(body['x'],head['x']);top=min(body['y'],head['y'])
    right=max(body['x']+body['width'],head['x']+head['width'])
    bottom=max(body['y']+body['height'],head['y']+head['height'])
    return {'x':left,'y':top,'width':right-left,'height':bottom-top}

def analyze(e, optical=True):
    result={'scope':'Surviving floating pane background/foreground geometry, stable shared hosts and optical blue boundary','limit':'Native geometry plus one optical cue column; this does not certify every fade, edge or the reference app curve','actions':[],'passed':True}
    host_ids=None
    for scene in e['scenes']:
        anchor=scene['anchor'];identity=None
        for action in scene['actions']:
            m=action['sample'];assert m['foregroundEligible']
            points=[]
            for f in m['frames']:
                w=f['state'];p=next(p for p in w['panes']if p['id']==anchor)
                if identity is None:identity=p['viewIdentity']
                assert p['viewIdentity']==identity
                expected=foreground_rect(p)
                materials=[v for v in w['materials']if v['role']=='floatingPane'and v.get('pane')==anchor and v['visible']]
                error=min((max(abs(v['rect'][k]-n)for k,n in expected.items())for v in materials),default=1e9)
                hosts={v['role']:v['viewIdentity']for v in w['materials']if v['role']in ['floatingBackdrop','floatingSheet']and v['visible']}
                if host_ids is None:host_ids=hosts
                same=hosts==host_ids and set(hosts)=={'floatingBackdrop','floatingSheet'}
                points.append({'elapsed':f['elapsed'],'error':error,'hostsStable':same,'foreground':expected,'material':[v['rect']for v in materials]})
            maximum=max(p['error']for p in points);ok=maximum<=1 and all(p['hostsStable']for p in points)
            result['actions'].append({'scene':scene['name'],'action':action['name'],'sampleStartedAt':m['startedAt'],'maxGeometryDelta':maximum,'hostIdentityStable':all(p['hostsStable']for p in points),'points':points,'geometryPassed':ok,'maxCallbackGap':m['maxCallbackGap']})
            result['passed'] &= ok
    result['geometryPassed']=result['passed']
    result['maxGeometryDelta']=max(a['maxGeometryDelta']for a in result['actions'])
    if optical:
        r=e['recordingReport'];assert r['foregroundQualified']and not r['captureError']
        video=r['video'];frames=json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v:0','-show_frames','-show_entries','frame=best_effort_timestamp_time','-of','json',video],text=True))['frames'];pts=[float(f['best_effort_timestamp_time'])for f in frames]
        raw=subprocess.check_output(['ffmpeg','-v','error','-i',video,'-vf','format=rgb24,crop=1:800:700:0','-fps_mode','passthrough','-enc_time_base','1:1000000','-f','rawvideo','-pix_fmt','rgb24','-']);assert len(raw)==len(pts)*800*3
        first=next(f['presentationUptime']for f in r['sourceFrames']if f['status']==0);poses=[]
        for i,pt in enumerate(pts):
            column=raw[i*2400:(i+1)*2400];cue={j for j in range(800)if column[j*3]<160 and column[j*3+1]<180 and column[j*3+2]-column[j*3]>14 and column[j*3+2]-column[j*3+1]>7 and column[j*3+1]-column[j*3]>5}
            if 300 not in cue:continue
            top=bottom=300
            while top-1 in cue:top-=1
            while bottom+1 in cue:bottom+=1
            poses.append({'time':first+pt-pts[0],'top':top,'bottom':bottom})
        for a in result['actions']:
            start=a['sampleStartedAt'];end=start+a['points'][-1]['elapsed'];p=[{'elapsed':v['time']-start,'right':v['bottom']}for v in poses if start<=v['time']<=end]
            assert p,'No optical cue during '+a['action']
            changes=[]
            for v in p:
                if not changes or v['right']!=changes[-1]['right']:changes.append(v)
            final=a['points'][-1]['foreground'];endpoint=final['y']+final['height']-1;low=min(v['right']for v in p);high=max(v['right']for v in p);tolerance=max(4,(high-low)*.01);active,tail=classify_boundary_gaps(changes,endpoint,tolerance)
            a['optical']={'changes':changes,'range':[low,high],'endpoint':endpoint,'spatialTolerance':tolerance,'movingMaxGap':max((g['gap']for g in active),default=0),'spatialTailGaps':tail,'endpointError':abs(p[-1]['right']-endpoint),'diagnosticWithinBudget':high-low>100 and len(changes)>=5 and max((g['gap']for g in active),default=0)<=.12 and abs(p[-1]['right']-endpoint)<=3}
        result['opticalScope']='Contiguous dark-blue cue containing y=300 at x=700; first encoded frame anchored to first complete SCK frame (one capture frame uncertainty). Native endpoints separate spatial-resolution tails. Fades/occlusion may change threshold visibility independently of bounds.'
        result['opticalDiagnosticWithinBudget']=all(a['optical']['diagnosticWithinBudget']for a in result['actions'])
        result['opticalCaptureQualified']=True
        result['passed'] &= result['opticalDiagnosticWithinBudget']
    return result
