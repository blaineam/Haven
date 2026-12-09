// Loopback TCP forwards over plain ssh COMMANDS, for a host whose sshd refuses port forwarding (-L).
// Each accepted connection runs one `ssh host python3 -c <bridge>`, and the bridge on the far side connects to
// 127.0.0.1:<port> there and copies bytes both ways. Listeners bind loopback only.
import { createServer } from 'node:net';
import { spawn } from 'node:child_process';

const BRIDGE = `import socket,sys,threading
s=socket.create_connection(("127.0.0.1",int(sys.argv[1])))
def up():
    while True:
        d=sys.stdin.buffer.read1(65536)
        if not d: break
        s.sendall(d)
    try: s.shutdown(socket.SHUT_WR)
    except OSError: pass
threading.Thread(target=up,daemon=True).start()
while True:
    d=s.recv(65536)
    if not d: break
    sys.stdout.buffer.write(d); sys.stdout.buffer.flush()
`;

/** Forward 127.0.0.1:<port> here to 127.0.0.1:<port> on `host` for each port. Returns { close() }. */
export function forwardOverSsh(host, ports, { log = () => {} } = {}) {
  const servers = [];
  const conns = new Set();
  for (const port of ports) {
    const srv = createServer((sock) => {
      const ssh = spawn('ssh', ['-T', '-o', 'BatchMode=yes', '-o', 'ServerAliveInterval=15', host, `python3 -u -c '${BRIDGE}' ${port}`],
        { stdio: ['pipe', 'pipe', 'ignore'] });
      conns.add(ssh);
      sock.pipe(ssh.stdin);
      ssh.stdout.pipe(sock);
      const done = () => { sock.destroy(); ssh.kill(); conns.delete(ssh); };
      sock.on('error', done); sock.on('close', done);
      ssh.on('error', done); ssh.on('close', done); ssh.stdin.on('error', () => {});
    });
    srv.on('error', (e) => log(`forward :${port}: ${e.message}`));
    srv.listen(port, '127.0.0.1');
    servers.push(srv);
  }
  return { close() { for (const s of servers) s.close(); for (const c of conns) c.kill(); } };
}
