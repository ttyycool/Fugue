"""Owned raw PTY program: emits notifications/status and waits without a shell prompt."""
import os,select,time,tty
tty.setraw(0)
os.write(1,b'\x1b]777;notify;Fugue Notification Probe;Owned local notification\x07')
os.write(1,b'\x1b]7501;state=idle:id=idle:app=probe:msg=SWRsZQ\x07')
os.write(1,b'\x1b]7501;state=blocked:id=blocked:app=probe:msg=TG9jYWwgdGFzaw\x07')
os.write(1,b'\r\nNOTIFICATION_FIXTURE_READY\r\n')
end=time.monotonic()+45
while time.monotonic()<end:
 if select.select([0],[],[],.1)[0]:
  data=os.read(0,4096)
  if not data:break
  if b'n'in data:os.write(1,b'\x1b]9;Disabled probe\x07')
  if b'w'in data:os.write(1,b'\x1b]7501;state=working:id=blocked:app=probe:msg=V29ya2luZw\x07')
  if b'b'in data:os.write(1,b'\x1b]7501;state=blocked:id=blocked:app=probe:msg=TG9jYWwgdGFzaw\x07')
