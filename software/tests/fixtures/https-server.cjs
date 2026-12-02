const fs = require('node:fs');
const https = require('node:https');
const path = require('node:path');

const directory = process.argv[2];
const server = https.createServer({ pfx: fs.readFileSync(path.join(directory, 'fixture.pfx')) }, (request, response) => {
  const route = request.url.slice(1);
  if (route === 'partial-redirect') {
    response.writeHead(302, { Location: '/ok', 'Content-Range': 'bytes 0-1/10' });
    response.end();
    return;
  }
  const slowHeaders = route === 'slow-headers';
  const slowBody = route === 'slow-body';
  const sharedDeadline = route === 'shared-deadline';
  let timer;

  response.on('close', () => {
    clearTimeout(timer);
    if (!response.writableEnded && (slowHeaders || slowBody || sharedDeadline)) {
      fs.writeFileSync(path.join(directory, `closed-${route}`), 'closed');
    }
  });

  function sendHeaders() {
    response.writeHead(route === 'partial-status' ? 206 : 200, {
      'Content-Length': 2,
      ...(route === 'partial-header' ? { 'Content-Range': 'bytes 0-1/10' } : {}),
    });
    response.flushHeaders();
    if (slowBody || sharedDeadline) {
      response.write('o');
      timer = setTimeout(() => response.end('k'), slowBody ? 4500 : 700);
    } else {
      response.end('ok');
    }
  }

  if (slowHeaders || sharedDeadline) {
    timer = setTimeout(sendHeaders, slowHeaders ? 4500 : 700);
  } else {
    sendHeaders();
  }
});

server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(path.join(directory, 'port.txt'), String(server.address().port));
});
