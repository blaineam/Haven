import socket,threading,sys,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',8765)); s.listen(50)
seen={}; dropped=set(); L=threading.Lock()
def rd(c,n):
    b=b''
    while len(b)<n:
        d=c.recv(min(65536,n-len(b)))
        if not d: return None
        b+=d
    return b
def conn(c,i):
    n=0
    try:
        while True:
            h=b''
            while b'\r\n\r\n' not in h:
                d=c.recv(1)
                if not d: return
                h+=d
            t=h.decode(); line=t.split('\r\n')[0]; hd={l.split(':',1)[0].lower():l.split(':',1)[1].strip() for l in t.split('\r\n')[1:] if ':' in l}
            n+=1; path=line.split()[1]; ln=int(hd.get('content-length','0')); a=hd.get('authorization','')
            with L:
                used=a in seen; seen[a]=1; drop=path.startswith('/drop') and path not in dropped
                if drop: dropped.add(path)
            print(f'conn {i} req {n} {line} len={ln} auth={a} replay={used} drop={drop}',flush=True)
            if drop:
                mode=path.split('-')[1]
                if mode=='body': rd(c,min(ln,200000))
                if mode=='whole': rd(c,ln)
                c.close(); return
            rd(c,ln)
            c.sendall((('HTTP/1.1 401 unauthorized' if used else 'HTTP/1.1 200 OK')+'\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n').encode())
    except Exception as e: print('err',i,e,flush=True)
i=0
while True:
    c,_=s.accept(); i+=1; threading.Thread(target=conn,args=(c,i),daemon=True).start()
