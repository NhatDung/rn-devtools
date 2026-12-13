'use strict';
// Intercepts Metro's /open-debugger (sent by the in-app dev menu "Open DevTools" and the `j` key)
// and opens the RN DevTools macOS app through its rndevtools:// URL scheme. If the app can't be
// launched the request falls through, so React Native DevTools still opens.
const {execFile} = require('child_process');

const APP_NAME = process.env.RNDT_APP_NAME || 'RN DevTools';

function openApp(url, cb) {
  execFile('open', ['-a', APP_NAME, url], {timeout: 5000}, err => cb(!err));
}

function createMiddleware(next, metroUrl) {
  return function rndtOpenDebugger(req, res, nextFn) {
    const [pathname, search = ''] = (req.url || '').split('?');
    if (pathname !== '/open-debugger' || process.platform !== 'darwin' || process.env.RNDT_LAUNCHER === '0') {
      return next(req, res, nextFn);
    }
    const params = new URLSearchParams({metro: metroUrl()});
    const device = new URLSearchParams(search).get('device');
    if (device) params.set('device', device);
    openApp('rndevtools://open?' + params.toString(), ok => {
      if (ok) {
        res.statusCode = 200;
        res.end();
      } else {
        next(req, res, nextFn);
      }
    });
  };
}

/** `module.exports = withRNDevTools(mergeConfig(getDefaultConfig(__dirname), config));` */
function withRNDevTools(config) {
  const prev = config.server && config.server.enhanceMiddleware;
  return {
    ...config,
    server: {
      ...config.server,
      enhanceMiddleware: (middleware, server) => {
        const base = prev ? prev(middleware, server) : middleware;
        const port = (config.server && config.server.port) || process.env.RCT_METRO_PORT || 8081;
        return createMiddleware(base, () => `http://localhost:${port}`);
      },
    },
  };
}

module.exports = {withRNDevTools, createMiddleware};
