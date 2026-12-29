"""Export owned the reference app per-application audio captures without gain normalization.

Usage: python3 scripts/generate-activity-sounds.py <native-reference.json> <output-dir>
Only captures with leading/trailing silence are accepted; incomplete samples fail.
"""
import array,hashlib,json,math,struct,sys,wave
from pathlib import Path

NAMES=['attention','warning','error','success','ready','loading','tap']
def pcm(path):
 data=path.read_bytes();assert data[:4]==b'RIFF' and data[8:12]==b'WAVE','Expected WAV capture'
 position=12;chunks={}
 while position+8<=len(data):
  tag,size=struct.unpack_from('<4sI',data,position);chunks[tag]=data[position+8:position+8+size];position+=8+size+(size%2)
 code,channels,rate,_,stride,bits=struct.unpack_from('<HHIIHH',chunks[b'fmt '])
 assert (code,channels,rate,stride,bits)==(3,2,48000,8,32),'Expected stereo Float32/48kHz'
 values=array.array('f',chunks[b'data']);assert all(math.isfinite(v)and abs(v)<=1 for v in values),'Invalid audio samples'
 active=[i//channels for i,v in enumerate(values)if abs(v)>1e-6];assert active,'Silent capture'
 first,last=min(active),max(active);frames=len(values)//channels
 assert first>=int(rate*.05) and last<frames-int(rate*.08),'Capture has a prior sound or an incomplete tail'
 start=max(0,first-int(rate*.005));end=min(frames,last+1+int(rate*.03))
 return values[start*channels:end*channels],rate,channels,first,last,frames

def main():
 assert len(sys.argv)==3,__doc__
 source=Path(sys.argv[1]);report=json.loads(source.read_text());assert report['passed'],'Unqualified native report'
 sounds=report['sounds'];assert [s['name'].lower()for s in sounds]==NAMES,'Unexpected source sound menu'
 output=Path(sys.argv[2]);records=[];pending=[]
 for sound in sounds:
  path=Path(sound['file']);values,rate,channels,first,last,frames=pcm(path)
  samples=array.array('h',(max(-32768,min(32767,round(v*32767)))for v in values))
  pending.append((sound['name'].lower(),samples,rate,channels))
  records.append({'name':sound['name'].lower(),'file':sound['name'].lower()+'.wav','sourceSHA256':hashlib.sha256(path.read_bytes()).hexdigest(),'sourceFrames':frames,'firstActiveFrame':first,'lastActiveFrame':last,'frames':len(samples)//channels})
 output.mkdir(parents=True,exist_ok=True)
 for record,(name,samples,rate,channels)in zip(records,pending):
  path=output/(name+'.wav')
  with wave.open(str(path),'wb')as writer:writer.setnchannels(channels);writer.setsampwidth(2);writer.setframerate(rate);writer.writeframes(samples.tobytes())
  record['sha256']=hashlib.sha256(path.read_bytes()).hexdigest()
 manifest={'format':'fugue-activity-sounds-v1','referenceBuild':'1696','capture':'ScreenCaptureKit, owned reference application audio only','sampleRate':48000,'channels':2,'bitsPerSample':16,'gainNormalized':False,'trimThreshold':1e-6,'sounds':records}
 (output/'provenance.json').write_text(json.dumps(manifest,indent=2)+'\n')
 print(json.dumps({'exported':len(records),'frames':{r['name']:r['frames']for r in records}}))
if __name__=='__main__':main()
