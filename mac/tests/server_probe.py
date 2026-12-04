# Live regression probe for the host server (S3; review findings R3-001, R3-002, R4-002).
# Usage: TD_TOKEN=<t> TD_SYNTHETIC=1 TD_PORT=<port> .build/release/TabletHost &  then
#        python3 -I tests/server_probe.py <port> <t> <host pid>   (exit 0 = all checks pass)

import socket, struct, sys, time, os, random, subprocess
PORT=int(sys.argv[1]); TOK=sys.argv[2].encode(); PID=int(sys.argv[3])
fails=[]
def chk(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ")+name+(" "+str(detail) if detail else "")); 
    if not ok: fails.append(name)
def alive():
    try: os.kill(PID,0); return True
    except OSError: return False
def conn():
    s=socket.create_connection(("127.0.0.1",PORT),timeout=3); return s
def hello(tok=TOK, ver=3): return b"TDSP"+struct.pack(">HHHB",ver,1280,800,len(tok))+tok
def recvn(s,n,timeout=3):
    s.settimeout(timeout); b=b""
    while len(b)<n:
        c=s.recv(n-len(b))
        if not c: return b
        b+=c
    return b
def good():
    s=conn(); s.sendall(hello()); h=recvn(s,10)
    ok = len(h)==10 and h[:4]==b"TDSP" and struct.unpack(">HHH",h[4:10])==(3,1280,800)
    s.sendall(b"\x0b")
    return s, ok
order=[]   # packet types in arrival order of the last read_packets call
def read_packets(s, dur):
    end=time.time()+dur; n={1:0,2:0,3:0,4:0}; key=0; order.clear()
    while time.time()<end:
        tb=recvn(s,1,timeout=max(0.05,end-time.time()+1))
        if len(tb)<1: return n,key,"eof"
        t=tb[0]; order.append(t)
        if t in (1,2):
            hd=recvn(s,13)
            if len(hd)<13: return n,key,"eof"
            f,pts,ln=struct.unpack(">BQI",hd)
            if ln>8<<20: return n,key,"bad"
            p=recvn(s,ln)
            if len(p)<ln: return n,key,"eof"
            key+= (t==2 and f&1)
        elif t==3:
            p=recvn(s,5)
            if len(p)<5 or p[0]>1: return n,key,"bad"
        elif t==4:
            hd=recvn(s,12)
            if len(hd)<12: return n,key,"eof"
            w,h,hx,hy,ln=struct.unpack(">HHHHI",hd)
            if not (0<w<=256 and 0<h<=256 and hx<w and hy<h and ln==w*h*4): return n,key,"bad"
            p=recvn(s,ln)
            if len(p)<ln: return n,key,"eof"
        else: return n,key,"bad"
        n[t]+=1
    return n,key,"ok"
def expect_eof(s, timeout=3):
    s.settimeout(timeout)
    try:
        while True:
            c=s.recv(65536)
            if not c: return True
    except (ConnectionResetError,): return True
    except socket.timeout: return False
def no_hello(s, timeout=4):
    s.settimeout(timeout)
    try:
        d=s.recv(10); return d==b""
    except ConnectionResetError: return True
    except socket.timeout: return None
def rst_close(s):
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii",1,0)); s.close()

# Phase A
c,ok=good(); chk("A: auth host hello v3 1280x800", ok)
n,key,st=read_packets(c,1.5); chk("A: frames flow (config first, keyframe)", n[1]>=1 and n[2]>=30 and key>=1 and st=="ok", (n,key,st))
chk("A: cursor image then position right after the hello, before any video", order[:2]==[4,3], order[:6])
chk("A: cursor packets well formed (image + position seen)", n[3]>=1 and n[4]>=1, n)
cur=c
# Phase B: 50 replacements, 20 bad peers interleaved, some RST closes
bad_kinds=["silent","badtok","garbage","rst","halfhello","badver","longtok0","dripbad"]
bads=[]; bad_no_hello=0; old_eof=0; repl_ok=0; rst_clients=0
for i in range(50):
    if i%5==2 and len(bads)<20:
        for k in range(2 if len(bads)<19 else 1):
            kind=bad_kinds[len(bads)%len(bad_kinds)]; b=conn()
            if kind=="badtok": b.sendall(hello(b"x"*len(TOK)))
            elif kind=="garbage": b.sendall(os.urandom(40))
            elif kind=="rst": b.sendall(hello(b"y"*len(TOK))[:5]); rst_close(b); b=None
            elif kind=="halfhello": b.sendall(hello()[:12])
            elif kind=="badver": b.sendall(hello(ver=1))
            elif kind=="longtok0": b.sendall(b"TDSP"+struct.pack(">HHHB",2,1280,800,0))
            elif kind=="dripbad": b.sendall(hello(TOK[:-1]+b"!"))
            bads.append((kind,b))
    nc,ok=good()
    if ok: repl_ok+=1
    if expect_eof(cur,3): old_eof+=1
    # sometimes RST the old one after it's replaced and also RST-close an authenticated client mid-stream
    cur.close()
    if i%10==9:
        # authenticated client that resets while frames flow (SIGPIPE/EPIPE path)
        r,ok2=good(); time.sleep(0.05); rst_close(r); rst_clients+=1
        # the RST client replaced nc; nc must have been shut down
        expect_eof(nc,3); nc.close()
        nc,ok=good(); repl_ok+= 0
    cur=nc
    n,key,st=read_packets(cur,0.03)
chk("B: 50 good replacements got host hello", repl_ok==50, repl_ok)
chk("B: every replaced client got EOF (shutdown by host)", old_eof==50, old_eof)
chk("B: host alive after replacements + RST clients", alive(), rst_clients)
n,key,st=read_packets(cur,1.5); chk("B: current client still receives frames", n[2]>=30 and st=="ok", (n,key,st))
res=[]
for kind,b in bads:
    if b is None: res.append((kind,True)); continue
    r=no_hello(b,4.5); res.append((kind,r)); b.close()
chk("B: 20 bad peers never got a host hello (closed)", len(bads)==20 and all(r is True for _,r in res), res)
n,key,st=read_packets(cur,1.0); chk("B: current client undisturbed by bad peers", n[2]>=20 and st=="ok", (n,key,st))
# Phase E: nothing at all (no cursor, no video) before auth, while video and cursor packets are being produced
def nothing_before_auth(name, send, wait=1.5):
    b=conn()
    if send: b.sendall(send)
    b.settimeout(wait)
    try: d=b.recv(4096)
    except socket.timeout: d=None
    except ConnectionResetError: d=b""
    b.close()
    chk("E: no bytes before auth: "+name, d in (None,b""), d[:8] if d else d)
nothing_before_auth("silent peer", None)
nothing_before_auth("half hello", hello()[:15])
nothing_before_auth("wrong token", hello(b"z"*len(TOK)))
nothing_before_auth("v2 hello (old version)", hello(ver=2))
nothing_before_auth("v4 hello", hello(ver=4))
n,key,st=read_packets(cur,1.0); chk("E: current client undisturbed", n[2]>=20 and st=="ok", (n,key,st))
# Phase C: eviction: 12 silent peers then a good client must get in fast
sil=[conn() for _ in range(12)]; time.sleep(0.2)
t0=time.time(); nc,ok=good(); dt=time.time()-t0
chk("C: good client admitted past 12 silent peers", ok and dt<1.0, round(dt,3))
chk("C: previous client shut down", expect_eof(cur,3)); cur.close(); cur=nc
evicted=sum(1 for x in sil if no_hello(x,0.5) is True)
chk("C: oldest silent peers evicted (>=4 closed quickly)", evicted>=4, evicted)
for x in sil: x.close()
n,key,st=read_packets(cur,1.0); chk("C: frames flow", n[2]>=20 and st=="ok", (n,key,st))
# Phase D: RST storm of authenticated clients while frames flow
for i in range(20):
    r,ok=good(); read_packets(r,0.02); rst_close(r)
time.sleep(0.5)
chk("D: host alive after 20 authenticated RST closes mid-stream", alive())
f,ok=good(); n,key,st=read_packets(f,1.5); chk("D: final client streams", ok and n[2]>=30 and st=="ok", (n,key,st))
f.close(); time.sleep(0.5)
print("FAILS", len(fails), fails)
sys.exit(1 if fails else 0)
