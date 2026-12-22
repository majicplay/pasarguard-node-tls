#!/usr/bin/env node
'use strict'

const { execFileSync } = require('child_process')
const { createHash, randomBytes } = require('crypto')
const { promises: dns } = require('dns')
const fs = require('fs')
const https = require('https')
const { isIP } = require('net')

class SetupError extends Error {}

function settings() {
  const file = '/etc/pasarguard-node-tls/panel.json'
  const fd = fs.openSync(file, 'r')
  let config
  try {
    const stat = fs.fstatSync(fd)
    if (!stat.isFile() || stat.uid !== 0 || (stat.mode & 0o077)) {
      throw new SetupError('panel.json must be a root-owned file with mode 0600.')
    }
    config = JSON.parse(fs.readFileSync(fd, 'utf8'))
  } finally {
    fs.closeSync(fd)
  }
  const url = new URL(config.url)
  if (url.protocol !== 'https:' || url.username || url.password || url.pathname !== '/' || url.search || url.hash) {
    throw new SetupError('Panel URL must be an HTTPS origin, without /dashboard or credentials.')
  }
  if (typeof config.api_key !== 'string' || !config.api_key || /\s/.test(config.api_key)) {
    throw new SetupError('Set the PasarGuard API key in panel.json.')
  }
  if (config.node_id !== undefined && (!Number.isSafeInteger(config.node_id) || config.node_id < 1)) {
    throw new SetupError('Optional node_id must be a positive integer.')
  }
  return { url, key: config.api_key, nodeId: config.node_id }
}

function makeApi({ url, key }) {
  return (method, route, data) => new Promise((resolve, reject) => {
    const body = data === undefined ? undefined : JSON.stringify(data)
    const headers = { 'X-Api-Key': key, Accept: 'application/json' }
    if (body !== undefined) {
      headers['Content-Type'] = 'application/json'
      headers['Content-Length'] = Buffer.byteLength(body)
    }
    const path = '/api/' + route
    const request = https.request(new URL(path, url), { method, headers, timeout: 15000 }, response => {
      if (response.statusCode < 200 || response.statusCode >= 300) {
        response.resume()
        reject(new SetupError(`Panel rejected ${method} ${path} (HTTP ${response.statusCode}).`))
        return
      }
      const chunks = []
      response.on('data', chunk => chunks.push(chunk))
      response.on('error', reject)
      response.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')))
        } catch (error) {
          reject(error)
        }
      })
    })
    request.on('timeout', () => request.destroy(new SetupError(`Panel request timed out: ${method} ${path}.`)))
    request.on('error', reject)
    request.end(body)
  })
}

function normalizeIp(address) {
  return isIP(address) === 6 ? new URL(`http://[${address}]`).hostname.slice(1, -1) : address
}

async function addresses(name) {
  try {
    return [...new Set((await dns.lookup(name, { all: true })).map(item => normalizeIp(item.address)))]
  } catch (error) {
    if (error.code === 'ENOTFOUND' || error.code === 'ENODATA') return []
    throw error
  }
}

async function matchNode(api, hostname, configuredId) {
  const interfaces = JSON.parse(execFileSync('ip', ['-j', 'address', 'show'], { encoding: 'utf8' }))
  const local = new Set(interfaces.flatMap(item => item.addr_info)
    .filter(item => item.scope === 'global').map(item => normalizeIp(item.local)))
  const ips = await addresses(hostname)
  if (ips.length === 0 || ips.some(ip => !local.has(ip))) {
    throw new SetupError('DNS must point directly to IP addresses assigned to this server.')
  }
  const { nodes } = await api('GET', 'nodes')
  const matches = []
  for (const node of nodes) {
    if (configuredId !== undefined && node.id !== configuredId) continue
    if ((await addresses(node.address)).some(ip => ips.includes(ip))) matches.push(node)
  }
  if (matches.length !== 1) {
    throw new SetupError('Expected one registered node matching the hostname. If multiple nodes share its IP, set node_id.')
  }
  const node = await api('GET', `node/${matches[0].id}`)
  if (node.status !== 'connected') throw new SetupError(`Node ${node.id} must be connected before setup.`)
  return { node, ips }
}

function pickPort(config) {
  const listeners = execFileSync('ss', ['-H', '-ltn'], { encoding: 'utf8' })
  const ports = new Set(listeners.trim().split('\n').filter(Boolean)
    .map(line => Number(line.trim().split(/\s+/)[3].split(':').pop())))
  for (const item of config.inbounds) {
    for (const part of String(item.port || '').split(',')) {
      const [start, end = start] = part.trim().split('-').map(Number)
      for (let port = Math.max(start, 8443); port <= Math.min(end, 8499); port++) ports.add(port)
    }
  }
  for (let port = 8443; port <= 8499; port++) {
    if (!ports.has(port)) return port
  }
  throw new SetupError('No free TCP port in the automatic listener range (8443–8499).')
}

function inbound(tag, domain, port, directory) {
  return {
    tag, port, protocol: 'vless',
    settings: { clients: [], decryption: 'none', encryption: 'none' },
    streamSettings: {
      network: 'ws', security: 'tls',
      wsSettings: { path: '/', host: domain },
      tlsSettings: { serverName: domain, certificates: [{
        certificateFile: directory + '/fullchain.pem',
        keyFile: directory + '/privkey.pem',
        serveOnNode: true,
      }] },
    },
  }
}

function matchInbound(item, domain, directory) {
  const { streamSettings: stream = {} } = item
  const { tlsSettings: tls = {}, wsSettings: ws = {} } = stream
  const cert = (tls.certificates || [])[0] || {}
  return item.protocol === 'vless' && Number.isInteger(item.port) && item.port >= 8443 && item.port <= 8499 &&
    stream.security === 'tls' && stream.network === 'ws' && ws.path === '/' && ws.host === domain &&
    tls.serverName === domain && cert.serveOnNode === true && cert.certificateFile === directory + '/fullchain.pem' &&
    cert.keyFile === directory + '/privkey.pem'
}

function checkWebSocket(domain, address, port) {
  return new Promise(resolve => {
    const request = https.request({
      hostname: address, servername: domain, port, path: '/', timeout: 3000, agent: false,
      headers: {
        Host: domain, Connection: 'Upgrade', Upgrade: 'websocket',
        'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': randomBytes(16).toString('base64'),
      },
    })
    request.on('upgrade', (response, socket) => {
      socket.destroy()
      resolve(response.statusCode === 101 && String(response.headers.upgrade).toLowerCase() === 'websocket')
    })
    request.on('response', response => { response.resume(); resolve(false) })
    request.on('timeout', () => request.destroy())
    request.on('error', () => resolve(false))
    request.end()
  })
}

async function provision(api, { node, ips }, domain, directory, probe = checkWebSocket, selectPort = pickPort) {
  const activeCore = node.core_config_id || 1
  const suffix = createHash('sha256').update(domain).digest('hex').slice(0, 16)
  const coreName = `PG WS TLS ${node.id} ${domain.slice(0, 180)} ${suffix}`
  const tag = `pg-ws-${node.id}-${suffix}`
  const coreRows = (await api('GET', 'cores')).cores.filter(core => core.name === coreName)
  const hosts = (await api('GET', 'hosts')).filter(host => host.inbound_tag === tag)
  if (coreRows.length > 1 || hosts.length > 1) throw new SetupError('Found duplicate managed cores or Hosts.')
  let dedicated = coreRows[0]
  let port
  if (dedicated) {
    if (dedicated.id === 1 || dedicated.type !== 'xray') throw new SetupError('Managed core name is already in use.')
    const items = dedicated.config.inbounds.filter(item => item.tag === tag)
    if (items.length !== 1 || !matchInbound(items[0], domain, directory)) {
      throw new SetupError('Existing dedicated listener settings differ. Review the conflict in PasarGuard.')
    }
    port = items[0].port
  } else {
    const source = await api('GET', `core/${activeCore}`)
    if (source.type !== 'xray' && source.type !== null) throw new SetupError('The existing core must be Xray.')
    const config = JSON.parse(JSON.stringify(source.config))
    if (hosts.length || config.inbounds.some(item => item.tag === tag)) throw new SetupError('Conflicting Host or inbound tag.')
    port = selectPort(config)
    config.inbounds.push(inbound(tag, domain, port, directory))
    dedicated = await api('POST', 'core', {
      name: coreName, type: 'xray', config,
      exclude_inbound_tags: source.exclude_inbound_tags,
      fallbacks_inbound_tags: source.fallbacks_inbound_tags,
    })
  }

  const host = hosts[0]
  if (host) {
    if (host.port !== port || host.path !== '/' || host.security !== 'tls' || host.allowinsecure !== false ||
        host.is_disabled || ['address', 'sni', 'host'].some(key => JSON.stringify(host[key]) !== JSON.stringify([domain]))) {
      throw new SetupError('The existing Host differs from the dedicated listener. Review it in PasarGuard.')
    }
  } else {
    await api('POST', 'host/', {
      remark: `${domain} WS TLS`, inbound_tag: tag, address: [domain], port, sni: [domain],
      host: [domain], path: '/', security: 'tls', allowinsecure: false, priority: 0,
    })
  }

  const path = `node/${node.id}`
  const current = await api('GET', path)
  if ((current.core_config_id || 1) !== activeCore || current.status !== 'connected') {
    throw new SetupError('The node changed during setup. Rerun to inspect its current state.')
  }

  const changed = activeCore !== dedicated.id
  try {
    // The API defaults api_port when omitted. Preserve the node's current value.
    if (changed) await api('PUT', path, { core_config_id: dedicated.id, api_port: current.api_port })
    const deadline = Date.now() + 45000
    do {
      const state = await api('GET', path)
      if (state.status === 'connected' && (await Promise.all(ips.map(ip => probe(domain, ip, port)))).every(Boolean)) {
        return { port, tag }
      }
      if (state.status === 'error') break
      await new Promise(resolve => setTimeout(resolve, 2000))
    } while (Date.now() < deadline)
    throw new SetupError('The node did not pass the direct TLS WebSocket test.')
  } catch (error) {
    if (changed) {
      try {
        const latest = await api('GET', path)
        if (latest.core_config_id === dedicated.id) {
          await api('PUT', path, { core_config_id: activeCore, api_port: latest.api_port })
          console.error('Requested restoration of the node’s previous core.')
        }
      } catch (_) {
        console.error('Could not restore the previous core. Check the node’s core assignment in PasarGuard.')
      }
    }
    throw error
  }
}

async function main() {
  const [phase, hostname, directory] = process.argv.slice(2)
  const config = settings()
  const api = makeApi(config)
  const match = await matchNode(api, hostname, config.nodeId)
  if (phase === 'check') {
    await api('GET', `core/${match.node.core_config_id || 1}`)
    await api('GET', 'hosts')
    console.log(`Matched PasarGuard node ${match.node.id} for ${hostname}.`)
    return
  }
  const result = await provision(api, match, hostname, directory)
  console.log(`Verified direct TLS WebSocket at ${hostname}:${result.port}/.`)
  console.log(`PasarGuard inbound tag: ${result.tag}`)
}

module.exports = { provision }
if (require.main === module) {
  main().catch(error => {
    console.error(error instanceof SetupError ? error.message
      : `Panel setup failed (${error.code || error.name}). Check the panel configuration and API access.`)
    process.exitCode = 1
  })
}
