import subprocess,sys,re
F=sys.argv[1]
for f in sys.argv[2:]:
    e=subprocess.run([F,'-hide_banner','-i',f,'-c','copy','-an','-bsf:v','trace_headers','-f','null','-'],capture_output=True,text=True).stderr
    init=26; q=[]; pps=[int(x) for x in re.findall(r'pic_init_qp_minus26\s+\S+\s*=\s*(-?\d+)',e)]
    if pps: init=26+pps[0]
    q=[init+int(x) for x in re.findall(r'slice_qp_delta\s+\S+\s*=\s*(-?\d+)',e)]
    if q: q.sort(); print(f'QP {f} mean {sum(q)/len(q):.1f} median {q[len(q)//2]} max {q[-1]}',flush=True)
