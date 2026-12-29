"""Bounded recorded initial Light color-plane comparison, independent of live UI."""
import argparse,hashlib,json,statistics
from pathlib import Path
from PIL import Image

ROOT=Path(__file__).resolve().parents[2]
POINTS=[(0,-.85),(.85,0),(-.85,0),(0,.85),(.45,-.45),(-.45,-.45),(.45,.45),(-.45,.45),
        (.1,.1),(-.1,-.1),(.25,0),(-.25,0),(0,.25),(0,-.25),(.3,.3),(-.3,-.3)]

def circle(image,plane,window):
    assert image.size==(round(window['width']*2),round(window['height']*2))
    x=round((plane['x']-window['x'])*2);y=round((plane['y']-window['y'])*2)
    box=(x-8,y-8,x+376,y+376);region=image.crop(box).convert('RGB');mask=Image.new('1',region.size)
    colors=region.load();bits=mask.load()
    for v in range(region.height):
        for u in range(region.width):
            rgb=colors[u,v];bits[u,v]=max(rgb)-min(rgb)>12
    b=mask.getbbox();assert b,'No colored plane in scoped native rectangle'
    result=(box[0]+b[0],box[1]+b[1],b[2]-b[0],b[3]-b[1])
    assert abs(result[2]-368)<=2 and abs(result[3]-368)<=2,result
    return result

def sample(image,rect,point):
    x=round(rect[0]+rect[2]*(point[0]+1)/2);y=round(rect[1]+rect[3]*(point[1]+1)/2)
    pixels=[image.getpixel((x+dx,y+dy))for dx in [-1,0,1]for dy in [-1,0,1]]
    return [int(statistics.median(pixel[k]for pixel in pixels))for k in range(3)]

def check(reference_report,candidate):
    fixture=json.loads((ROOT/'Tests/FugueTests/Fixtures/reference-theme-chroma-picker-1696.json').read_text())
    path=Path(reference_report);digest=hashlib.sha256(path.read_bytes()).hexdigest();source=json.loads(path.read_text())
    settled=digest==fixture.get('settledPlaneReference',{}).get('sourceReportSHA256')
    if settled:
        rule=fixture['settledPlaneReference'];window=next(w for w in source['timedPlaneCaptures']if hashlib.sha256(Path(w['path']).read_bytes()).hexdigest()==rule['snapshotSHA256'])
        assert window['observedDelay']>=rule['minimumSettlingSeconds']
    else:
        assert digest==fixture['sourceReportSHA256']
        window=next(w for w in source['pickerScreenshots']if w['frame']['width']<300 and w['frame']['height']>300)
        assert hashlib.sha256(Path(window['path']).read_bytes()).hexdigest()==fixture['initialScreenshotSHA256']
    plane=next(r['frame']for r in source['pickerRows']if r.get('description')=='Cursor color'and r.get('frame',{}).get('height')==184)
    e=json.loads(Path(candidate).read_text());assert e['passed']and e['appearance']=='light'and e['exitCode']==0 and e['socketRemoved']and not e['remainingChildren']
    native=e['nativeReport'];s=Image.open(window['path']).convert('RGB');t=Image.open(native['screenshot']).convert('RGB')
    if settled:assert native.get('pickerCaptureSettlingSeconds',0)>=rule['minimumSettlingSeconds'],'Candidate is not qualified for the settled reference'
    a=circle(s,plane,window['frame']);b=circle(t,native['planeFrame'],native['popoverFrame'])
    result=dict(scope='Light Cursor plane, sixteen non-font 3x3-median points; independent colored-circle bounds',
                referenceState='settled-at-least-1.5s'if settled else'historical-unqualified-snapshot',
                limit='Not complete picker pixels, typography, P3, window shadow or continuous interaction certification',
                budgetPerChannel=3,referenceCircle=a,candidateCircle=b,binarySHA256=e['binarySHA256'],samples=[])
    for point in POINTS:
        reference=sample(s,a,point);actual=sample(t,b,point)
        result['samples'].append(dict(point=point,reference=reference,candidate=actual,maxChannelDelta=max(abs(x-y)for x,y in zip(reference,actual))))
    result['maxDelta']=max(v['maxChannelDelta']for v in result['samples']);result['passed']=result['maxDelta']<=result['budgetPerChannel']
    return result

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('reference_report');parser.add_argument('candidate');parser.add_argument('--output',type=Path,required=True);args=parser.parse_args()
    result=check(args.reference_report,args.candidate);args.output.write_text(json.dumps(result,indent=2)+'\n')
    print({k:v for k,v in result.items()if k!='samples'});raise SystemExit(0 if result['passed']else 1)
