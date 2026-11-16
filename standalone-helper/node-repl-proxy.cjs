'use strict';

const fs = require('node:fs');
const http = require('node:http');
const https = require('node:https');
const path = require('node:path');
const { SocksClient } = require('socks');
const { Agent, buildConnector, setGlobalDispatcher } = require('undici');

const proxyUrl = process.env.ALL_PROXY || process.env.all_proxy || process.env.HTTPS_PROXY || process.env.HTTP_PROXY;
if (!proxyUrl) {
  throw new Error('The isolated Node runtime requires a configured SOCKS proxy.');
}
const proxy = new URL(proxyUrl);
if (!['socks5:', 'socks5h:'].includes(proxy.protocol)) {
  throw new Error('The isolated Node runtime requires a SOCKS5 proxy.');
}
if (!process.env.TZ) {
  throw new Error('The isolated Node runtime requires an IANA timezone.');
}
new Intl.DateTimeFormat('en-US', { timeZone: process.env.TZ });

function findSocksProxyAgent() {
  const roots = String(process.env.NODE_REPL_NODE_MODULE_DIRS || '')
    .split(';')
    .map(value => value.trim())
    .filter(Boolean);
  for (const root of roots) {
    const bundle = path.join(root, 'playwright-core', 'lib', 'utilsBundle.js');
    if (!fs.existsSync(bundle)) continue;
    try {
      const loaded = require(bundle);
      if (typeof loaded.SocksProxyAgent === 'function') return loaded.SocksProxyAgent;
    } catch {
      // Try the next configured module directory.
    }
  }
  return null;
}

const SocksProxyAgent = findSocksProxyAgent();
if (!SocksProxyAgent) {
  throw new Error('The isolated Node runtime cannot load its SOCKS proxy agent.');
}

const agent = new SocksProxyAgent(proxyUrl);

const noProxy = String(process.env.NO_PROXY || process.env.no_proxy || '')
  .split(',')
  .map(value => value.trim().toLowerCase())
  .filter(Boolean);

function bypassesProxy(hostname) {
  const host = String(hostname || '').replace(/^\[|\]$/g, '').toLowerCase();
  return noProxy.some(pattern => {
    if (pattern === '*') return true;
    if (pattern.startsWith('.')) return host.endsWith(pattern) || host === pattern.slice(1);
    return host === pattern;
  });
}

function routedAgent(AgentClass, directAgent, secureEndpoint) {
  return new class extends AgentClass {
    constructor() {
      super(directAgent.options);
    }
    addRequest(request, options) {
      const selected = bypassesProxy(options.hostname || options.host) ? directAgent : agent;
      return selected.addRequest(request, { ...options, secureEndpoint });
    }
    destroy() {
      directAgent.destroy();
      agent.destroy();
      super.destroy();
    }
  }();
}

http.globalAgent = routedAgent(http.Agent, http.globalAgent, false);
https.globalAgent = routedAgent(https.Agent, https.globalAgent, true);

// Keep Node's fetch implementation, including redirects, decoding and streams.
const directConnect = buildConnector({});
const tlsConnect = buildConnector({});
setGlobalDispatcher(new Agent({
  connect(options, callback) {
    if (bypassesProxy(options.hostname)) return directConnect(options, callback);
    const port = Number(options.port || (options.protocol === 'https:' ? 443 : 80));
    SocksClient.createConnection({
      proxy: {
        host: proxy.hostname.replace(/^\[|\]$/g, ''),
        port: Number(proxy.port || 1080),
        type: 5,
        userId: decodeURIComponent(proxy.username),
        password: decodeURIComponent(proxy.password),
      },
      destination: {
        host: options.hostname.replace(/^\[|\]$/g, ''),
        port,
      },
      command: 'connect',
      timeout: 10000,
    }).then(({ socket }) => {
      if (options.protocol === 'https:') {
        tlsConnect({ ...options, httpSocket: socket }, callback);
      } else {
        socket.setNoDelay(true);
        callback(null, socket);
      }
    }).catch(callback);
  },
}));
