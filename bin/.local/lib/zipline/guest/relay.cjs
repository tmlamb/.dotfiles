const net = require('node:net');
net.createServer(local => {
  const remote = net.connect(9000, 'broker.internal');
  remote.on('error', () => local.destroy());
  local.on('error', () => remote.destroy());
  remote.write(Buffer.from(process.argv[1], 'hex'));
  local.pipe(remote).pipe(local);
}).listen('/run/agent/pi-broker.sock', () => console.log('ready'));
