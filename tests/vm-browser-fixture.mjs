// Offline dev-server fixture: the browser acknowledges each WebSocket update
// over HTTP so the test doesn't need a driver or a host browser profile.
import { createServer } from 'node:http';
import { createHash } from 'node:crypto';
import { readFileSync, watch, writeFileSync } from 'node:fs';

const server = createServer((req, res) => {
  if (req.url === '/') {
    res.setHeader('Content-Type', 'text/html');
    res.end(`<main>starting</main><script>
      const ws = new WebSocket('ws://' + location.host + '/reload');
      ws.onmessage = e => {
        const page = document.querySelector('main');
        page.textContent = e.data;
        fetch('/ack/' + page.textContent);
      };
    </script>`);
  } else if (req.url === '/ack/ready' || req.url === '/ack/from-pi') {
    writeFileSync('browser-ack', req.url.slice(5));
    res.end('ok');
  } else {
    res.writeHead(404).end();
  }
});
server.on('upgrade', (req, socket) => {
  const accept = createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  socket.write('HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n');
  function send(text) {
    socket.write(Buffer.concat([Buffer.from([0x81, text.length]), Buffer.from(text)]));
  }
  const watcher = watch('.', (_, file) => {
    if (file === 'pi-tool-result' && readFileSync(file, 'utf8').trim() === 'from-pi') send('from-pi');
  });
  socket.on('error', () => socket.destroy());
  socket.on('end', () => socket.destroy());
  socket.on('close', () => { watcher.close(); writeFileSync('browser-closed', 'closed'); });
  send('ready');
});
server.listen(Number(process.argv[2]), '127.0.0.1', () => console.log('dev-server-ready'));
