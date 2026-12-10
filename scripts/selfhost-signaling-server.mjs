#!/usr/bin/env node
/**
 * Osmium Self-Hosted Signaling + Binary Relay Server (Zero External Dependencies)
 *
 * Implements the full Osmium WebSocket signaling handshake and binary /relay + /relay-audio
 * framing using only Node.js built-in `http`, `https`, `crypto`, and `url` modules.
 *
 * Usage:
 *   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import { URL } from 'node:url';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

function parseArgs(argv) {
  const opts = {
    host: process.env.OSMIUM_BIND_HOST || '0.0.0.0',
    port: Number(process.env.OSMIUM_PORT || 8787),
    stunHost: process.env.OSMIUM_STUN_HOST || '',
    stunPort: Number(process.env.OSMIUM_STUN_PORT || 3478),
    tlsCert: process.env.OSMIUM_TLS_CERT || '',
    tlsKey: process.env.OSMIUM_TLS_KEY || '',
  };
  for (let i = 2; i < argv.length; i += 1) {
    const arg = argv[i];
    const next = argv[i + 1];
    if (arg === '--host' && next) { opts.host = next; i += 1; }
    else if (arg === '--port' && next) { opts.port = Number(next); i += 1; }
    else if (arg === '--stun-host' && next) { opts.stunHost = next; i += 1; }
    else if (arg === '--stun-port' && next) { opts.stunPort = Number(next); i += 1; }
    else if (arg === '--tls-cert' && next) { opts.tlsCert = next; i += 1; }
    else if (arg === '--tls-key' && next) { opts.tlsKey = next; i += 1; }
  }
  return opts;
}

function normalizeDeviceId(raw) {
  return String(raw || '').replace(/[^0-9A-Za-z]/g, '').toUpperCase();
}

function encodeWsFrame(opcode, payloadBuf) {
  const len = payloadBuf.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payloadBuf]);
}

class MinimalWsConn {
  constructor(socket, remoteIp) {
    this.socket = socket;
    this.remoteIp = remoteIp;
    this.closed = false;
    this.buf = Buffer.alloc(0);
    this.fragOpcode = 0;
    this.fragChunks = [];
    this.onText = null;
    this.onBinary = null;
    this.onClose = null;
    this.lastActivityMs = Date.now();

    socket.setNoDelay(true);
    socket.on('data', (chunk) => {
      this.lastActivityMs = Date.now();
      this._consume(chunk);
    });
    socket.on('error', () => this.close());
    socket.on('close', () => {
      this._stopHeartbeat();
      if (!this.closed) {
        this.closed = true;
        if (this.onClose) this.onClose();
      }
    });

    // Server-side WS ping every 15s; close silently dropped mobile sockets after 35s silence
    this._heartbeatTimer = setInterval(() => {
      if (this.closed) {
        this._stopHeartbeat();
        return;
      }
      if (Date.now() - this.lastActivityMs > 35_000) {
        this.close();
        return;
      }
      try {
        this.socket.write(encodeWsFrame(0x9, Buffer.alloc(0)));
      } catch {
        this.close();
      }
    }, 15_000);
    this._heartbeatTimer.unref?.();
  }

  _stopHeartbeat() {
    if (this._heartbeatTimer) {
      clearInterval(this._heartbeatTimer);
      this._heartbeatTimer = null;
    }
  }

  sendJson(obj) {
    if (this.closed) return false;
    const data = Buffer.from(JSON.stringify(obj), 'utf8');
    return this.socket.write(encodeWsFrame(0x1, data));
  }

  sendText(text) {
    if (this.closed) return false;
    return this.socket.write(encodeWsFrame(0x1, Buffer.from(text, 'utf8')));
  }

  sendBinary(buf) {
    if (this.closed) return false;
    return this.socket.write(encodeWsFrame(0x2, buf));
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    this._stopHeartbeat();
    try {
      this.socket.end(encodeWsFrame(0x8, Buffer.alloc(0)));
    } catch {
      // ignore
    }
    try {
      this.socket.destroy();
    } catch {
      // ignore
    }
    if (this.onClose) this.onClose();
  }

  _consume(chunk) {
    this.buf = this.buf.length === 0 ? chunk : Buffer.concat([this.buf, chunk]);
    while (this.buf.length >= 2 && !this.closed) {
      const b0 = this.buf[0];
      const b1 = this.buf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this.buf.length < 4) return;
        payloadLen = this.buf.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this.buf.length < 10) return;
        const big = this.buf.readBigUInt64BE(2);
        if (big > 2_097_152n) {
          this.close();
          return;
        }
        payloadLen = Number(big);
        offset = 10;
      }

      const maskBytes = masked ? 4 : 0;
      if (this.buf.length < offset + maskBytes + payloadLen) return;

      const payload = Buffer.from(
        this.buf.subarray(offset + maskBytes, offset + maskBytes + payloadLen),
      );
      if (masked) {
        const mask = this.buf.subarray(offset, offset + 4);
        for (let i = 0; i < payload.length; i += 1) {
          payload[i] ^= mask[i & 3];
        }
      }
      this.buf = this.buf.subarray(offset + maskBytes + payloadLen);

      if (opcode === 0x8) {
        this.close();
        return;
      }
      if (opcode === 0x9) {
        this.socket.write(encodeWsFrame(0xA, payload));
        continue;
      }
      if (opcode === 0xA) {
        continue;
      }

      if (opcode === 0x0) {
        this.fragChunks.push(payload);
        if (fin) {
          const full = Buffer.concat(this.fragChunks);
          const doneOp = this.fragOpcode;
          this.fragChunks = [];
          this.fragOpcode = 0;
          this._dispatch(doneOp, full);
        }
      } else if (!fin) {
        this.fragOpcode = opcode;
        this.fragChunks = [payload];
      } else {
        this._dispatch(opcode, payload);
      }
    }
  }

  _dispatch(opcode, payload) {
    if (opcode === 0x1 && this.onText) {
      this.onText(payload.toString('utf8'));
    } else if (opcode === 0x2 && this.onBinary) {
      this.onBinary(payload);
    }
  }
}

export function createOsmiumSignalingServer(options = {}) {
  const stunHost = options.stunHost || '';
  const stunPort = Number(options.stunPort || 3478);

  // deviceId -> { conn, deviceId, deviceName, allowRemote, clientVersion, ltoken, observedIp }
  const devices = new Map();
  // sessionId -> session record
  const sessions = new Map();
  // `${sessionId}:${channel}` -> { token, clientConn, hostConn, flowControl }
  const relayRooms = new Map();

  function handleHttp(req, res) {
    if (req.url === '/healthz') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        ok: true,
        onlineDevices: devices.size,
        activeSessions: sessions.size,
      }));
      return;
    }
    res.writeHead(426, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Osmium Signaling/Relay Server - WebSocket Upgrade Required');
  }

  const server = options.tlsCert && options.tlsKey
    ? https.createServer({
        cert: fs.readFileSync(options.tlsCert),
        key: fs.readFileSync(options.tlsKey),
      }, handleHttp)
    : http.createServer(handleHttp);

  function getOrCreateRelayRoom(session, channel) {
    const key = `${session.sessionId}:${channel}`;
    let room = relayRooms.get(key);
    if (!room) {
      room = {
        key,
        sessionId: session.sessionId,
        channel,
        token: channel === 'audio' ? session.audioRelayToken : session.relayToken,
        clientConn: null,
        hostConn: null,
        flowControl: true,
      };
      relayRooms.set(key, room);
    }
    return room;
  }

  function maybeDispatchVersionCheck(session) {
    if (!session.clientVersion || !session.hostVersion || session.versionChecked) return;
    session.versionChecked = true;
    const payload = {
      type: 'version_check_result',
      sessionId: session.sessionId,
      compatible: true,
      code: 0,
      clientVersion: session.clientVersion,
      hostVersion: session.hostVersion,
      webrtc: Boolean(session.webrtcRequested),
      stunHost: stunHost || session.defaultStunHost || '',
      stunPort,
    };
    devices.get(session.clientDeviceId)?.conn.sendJson(payload);
    devices.get(session.hostDeviceId)?.conn.sendJson(payload);
  }

  function maybeDispatchBridgeReady(session) {
    if (!session.clientCandidates || !session.hostCandidates) return;
    const kcpEnabled =
      session.clientCaps.includes('kcp-v1') && session.hostCaps.includes('kcp-v1');
    const clientPeer = devices.get(session.clientDeviceId)?.conn;
    const hostPeer = devices.get(session.hostDeviceId)?.conn;

    clientPeer?.sendJson({
      type: 'bridge_ready',
      sessionId: session.sessionId,
      peerDeviceId: session.hostDeviceId,
      candidates: session.hostCandidates,
      audioCandidates: session.hostAudioCandidates || [],
      stunHost: stunHost || session.defaultStunHost || '',
      stunPort,
      relayToken: session.relayToken,
      relayPath: '/relay',
      audioRelayToken: session.audioRelayToken,
      audioRelayPath: '/relay-audio',
      kcpEnabled,
    });

    hostPeer?.sendJson({
      type: 'bridge_ready',
      sessionId: session.sessionId,
      peerDeviceId: session.clientDeviceId,
      candidates: session.clientCandidates,
      audioCandidates: session.clientAudioCandidates || [],
      stunHost: stunHost || session.defaultStunHost || '',
      stunPort,
      relayToken: session.relayToken,
      relayPath: '/relay',
      audioRelayToken: session.audioRelayToken,
      audioRelayPath: '/relay-audio',
      kcpEnabled,
    });
  }

  function handleSignalingSocket(conn, hostHeader) {
    let boundDeviceId = '';
    const hostOnly = String(hostHeader || '').split(':')[0] || '127.0.0.1';

    conn.onText = (raw) => {
      let msg;
      try {
        msg = JSON.parse(raw);
      } catch {
        return;
      }
      const type = String(msg.type || '');
      switch (type) {
        case 'ping':
          conn.sendJson({ type: 'pong', ts: Date.now() });
          break;

        case 'register': {
          let devId = normalizeDeviceId(msg.deviceId);
          let reassigned = false;
          if (devId.length < 6 || devId.length > 12) {
            devId = String(crypto.randomInt(100_000_000, 999_999_999));
            reassigned = true;
          }
          boundDeviceId = devId;
          const record = {
            conn,
            deviceId: devId,
            deviceName: String(msg.deviceName || 'Osmium Device'),
            allowRemote: msg.allowRemote !== false,
            clientVersion: String(msg.clientVersion || '1.1.2'),
            ltoken: String(msg.ltoken || ''),
            observedIp: conn.remoteIp,
          };
          devices.set(devId, record);
          conn.sendJson({
            type: 'registered',
            deviceId: devId,
            deviceIdReassigned: reassigned,
            accountAuthenticated: Boolean(record.ltoken),
            stunHost: stunHost || hostOnly,
            stunPort,
            observedIp: conn.remoteIp,
            cooldownRemainingMs: 0,
          });
          break;
        }

        case 'update_status':
        case 'status_update': {
          const rec = devices.get(boundDeviceId);
          if (rec) {
            if (typeof msg.allowRemote === 'boolean') rec.allowRemote = msg.allowRemote;
            if (typeof msg.deviceName === 'string' && msg.deviceName.trim()) {
              rec.deviceName = msg.deviceName.trim();
            }
          }
          break;
        }

        case 'auth_update': {
          const rec = devices.get(boundDeviceId);
          if (rec) {
            rec.ltoken = String(msg.ltoken || '');
            conn.sendJson({
              type: 'auth_updated',
              accountAuthenticated: Boolean(rec.ltoken),
            });
          }
          break;
        }

        case 'connect_request': {
          const sessionId = String(msg.sessionId || '');
          const targetId = normalizeDeviceId(msg.targetDeviceId);
          if (!sessionId || !boundDeviceId) return;
          if (targetId === boundDeviceId) {
            conn.sendJson({
              type: 'connect_reject',
              sessionId,
              code: 3003,
              reason: 'Cannot connect to self',
            });
            return;
          }
          const hostRec = devices.get(targetId);
          if (!hostRec || hostRec.conn.closed) {
            conn.sendJson({
              type: 'connect_reject',
              sessionId,
              code: 3001,
              reason: 'Target device offline',
            });
            return;
          }
          if (!hostRec.allowRemote) {
            conn.sendJson({
              type: 'connect_reject',
              sessionId,
              code: 'REMOTE_DISABLED',
              reason: 'Target device has disabled remote control',
            });
            return;
          }

          const fileTransferOnly =
            Boolean(msg.fileTransferOnly) ||
            String(msg.sessionType || '').toLowerCase() === 'file_transfer';
          const session = {
            sessionId,
            clientDeviceId: boundDeviceId,
            hostDeviceId: targetId,
            defaultStunHost: stunHost || hostOnly,
            webrtcRequested: Boolean(msg.webrtcRequested || msg.webrtc),
            fileTransferOnly,
            clientVersion: devices.get(boundDeviceId)?.clientVersion || '1.1.2',
            hostVersion: '',
            versionChecked: false,
            clientCandidates: null,
            clientAudioCandidates: null,
            clientCaps: [],
            hostCandidates: null,
            hostAudioCandidates: null,
            hostCaps: [],
            relayToken: crypto.randomBytes(16).toString('hex'),
            audioRelayToken: crypto.randomBytes(16).toString('hex'),
            clientConfirmed: false,
            hostConfirmed: false,
          };
          sessions.set(sessionId, session);
          getOrCreateRelayRoom(session, 'video');
          if (!fileTransferOnly) {
            getOrCreateRelayRoom(session, 'audio');
          }

          hostRec.conn.sendJson({
            type: 'connect_request',
            sessionId,
            clientDeviceId: boundDeviceId,
            clientName: String(msg.clientName || devices.get(boundDeviceId)?.deviceName || 'Controller'),
            clientPublicKey: String(msg.clientPublicKey || ''),
            enableEncryption: msg.enableEncryption !== false,
            viewOnlyRequested: Boolean(msg.viewOnly),
            webrtcRequested: session.webrtcRequested,
            fileTransferOnly,
            sessionType: fileTransferOnly ? 'file_transfer' : 'desktop',
            candidates: Array.isArray(msg.candidates) ? msg.candidates : [],
            observedClientIp: conn.remoteIp,
          });
          break;
        }

        case 'connect_challenge': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session || session.hostDeviceId !== boundDeviceId) return;
          const hostRec = devices.get(boundDeviceId);
          devices.get(session.clientDeviceId)?.conn.sendJson({
            type: 'connect_challenge',
            sessionId: session.sessionId,
            hostDeviceId: boundDeviceId,
            hostName: hostRec?.deviceName || 'Osmium Host',
            hostPublicKey: String(msg.hostPublicKey || ''),
            hostChallengeNonce: String(msg.hostChallengeNonce || ''),
            enableEncryption: msg.enableEncryption !== false,
            stunHost: stunHost || session.defaultStunHost,
            stunPort,
          });
          break;
        }

        case 'connect_auth': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session || session.clientDeviceId !== boundDeviceId) return;
          if (Array.isArray(msg.candidates)) {
            session.clientCandidates = msg.candidates;
            session.clientAudioCandidates = Array.isArray(msg.audioCandidates) ? msg.audioCandidates : [];
            session.clientCaps = Array.isArray(msg.transportCaps) ? msg.transportCaps.map(String) : [];
          }
          devices.get(session.hostDeviceId)?.conn.sendJson({
            type: 'connect_auth',
            sessionId: session.sessionId,
            clientDeviceId: boundDeviceId,
            authTag: String(msg.authTag || ''),
          });
          maybeDispatchBridgeReady(session);
          break;
        }

        case 'connect_auth_verified': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session || session.hostDeviceId !== boundDeviceId) return;
          if (msg.hostVersion) session.hostVersion = String(msg.hostVersion);
          if (Array.isArray(msg.candidates)) {
            session.hostCandidates = msg.candidates;
            session.hostAudioCandidates = Array.isArray(msg.audioCandidates) ? msg.audioCandidates : [];
            session.hostCaps = Array.isArray(msg.transportCaps) ? msg.transportCaps.map(String) : [];
          }
          devices.get(session.clientDeviceId)?.conn.sendJson({
            type: 'connect_auth_verified',
            sessionId: session.sessionId,
            hostDeviceId: boundDeviceId,
          });
          maybeDispatchVersionCheck(session);
          maybeDispatchBridgeReady(session);
          break;
        }

        case 'version_report':
        case 'session_version_report': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const ver = String(msg.version || msg.clientVersion || '1.1.2');
          if (boundDeviceId === session.clientDeviceId) session.clientVersion = ver;
          if (boundDeviceId === session.hostDeviceId) session.hostVersion = ver;
          if (!session.hostVersion) {
            session.hostVersion = devices.get(session.hostDeviceId)?.clientVersion || ver;
          }
          maybeDispatchVersionCheck(session);
          break;
        }

        case 'bridge_candidates': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const cands = Array.isArray(msg.candidates) ? msg.candidates : [];
          const audioCands = Array.isArray(msg.audioCandidates) ? msg.audioCandidates : [];
          const caps = Array.isArray(msg.transportCaps) ? msg.transportCaps.map(String) : [];
          if (boundDeviceId === session.clientDeviceId) {
            session.clientCandidates = cands;
            session.clientAudioCandidates = audioCands;
            session.clientCaps = caps;
          } else if (boundDeviceId === session.hostDeviceId) {
            session.hostCandidates = cands;
            session.hostAudioCandidates = audioCands;
            session.hostCaps = caps;
          }
          maybeDispatchBridgeReady(session);
          break;
        }

        case 'webrtc_offer':
        case 'webrtc_answer':
        case 'webrtc_ice': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const peerId = boundDeviceId === session.clientDeviceId
            ? session.hostDeviceId
            : session.clientDeviceId;
          devices.get(peerId)?.conn.sendJson({
            ...msg,
            fromDeviceId: boundDeviceId,
          });
          break;
        }

        case 'relay_fallback': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const channel = String(msg.channel || 'video');
          getOrCreateRelayRoom(session, channel === 'audio' ? 'audio' : 'video');
          const fb = {
            type: 'relay_fallback',
            sessionId: session.sessionId,
            channel,
            relayToken: session.relayToken,
            relayPath: '/relay',
            audioRelayToken: session.audioRelayToken,
            audioRelayPath: '/relay-audio',
            fromDeviceId: boundDeviceId,
          };
          devices.get(session.clientDeviceId)?.conn.sendJson(fb);
          devices.get(session.hostDeviceId)?.conn.sendJson(fb);
          break;
        }

        case 'session_confirm': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          if (boundDeviceId === session.clientDeviceId) session.clientConfirmed = true;
          if (boundDeviceId === session.hostDeviceId) session.hostConfirmed = true;
          if (session.clientConfirmed && session.hostConfirmed) {
            const est = {
              type: 'session_established',
              sessionId: session.sessionId,
              startedAt: Date.now(),
              clientDeviceId: session.clientDeviceId,
              hostDeviceId: session.hostDeviceId,
            };
            devices.get(session.clientDeviceId)?.conn.sendJson(est);
            devices.get(session.hostDeviceId)?.conn.sendJson(est);
          }
          break;
        }

        case 'connect_reject': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const peerId = boundDeviceId === session.clientDeviceId
            ? session.hostDeviceId
            : session.clientDeviceId;
          devices.get(peerId)?.conn.sendJson({
            type: 'connect_reject',
            sessionId: session.sessionId,
            code: msg.code ?? 'REJECTED',
            reason: String(msg.reason || ''),
          });
          sessions.delete(session.sessionId);
          break;
        }

        case 'session_end': {
          const session = sessions.get(String(msg.sessionId || ''));
          if (!session) return;
          const peerId = boundDeviceId === session.clientDeviceId
            ? session.hostDeviceId
            : session.clientDeviceId;
          devices.get(peerId)?.conn.sendJson({
            type: 'session_end',
            sessionId: session.sessionId,
            fromDeviceId: boundDeviceId,
            reason: String(msg.reason || 'Peer ended session'),
          });
          sessions.delete(session.sessionId);
          for (const ch of ['video', 'audio']) {
            const key = `${session.sessionId}:${ch}`;
            const room = relayRooms.get(key);
            if (room) {
              relayRooms.delete(key);
              try { room.clientConn?.close(); } catch {}
              try { room.hostConn?.close(); } catch {}
            }
          }
          break;
        }

        case 'notify_push': {
          const targetId = normalizeDeviceId(msg.targetDeviceId);
          const senderRec = devices.get(boundDeviceId);
          const forwardMsg = {
            type: 'notify_push',
            requestId: String(msg.requestId || ''),
            senderDeviceId: boundDeviceId,
            senderDeviceName: String(msg.senderDeviceName || senderRec?.deviceName || boundDeviceId),
            payloadJson: String(msg.payloadJson || ''),
            payload: msg.payload ?? undefined,
          };
          if (targetId) {
            const targetRec = devices.get(targetId);
            if (targetRec && !targetRec.conn.closed) {
              targetRec.conn.sendJson(forwardMsg);
            }
          } else {
            // Broadcast to all other connected devices on this self-hosted signaling instance
            for (const [devId, rec] of devices.entries()) {
              if (devId !== boundDeviceId && !rec.conn.closed) {
                rec.conn.sendJson(forwardMsg);
              }
            }
          }
          break;
        }

        case 'notify_ack': {
          const requesterId = normalizeDeviceId(msg.requesterDeviceId);
          const reqRec = devices.get(requesterId);
          if (reqRec && !reqRec.conn.closed) {
            reqRec.conn.sendJson({
              type: 'notify_ack',
              requestId: String(msg.requestId || ''),
              ok: Boolean(msg.ok || msg.delivered),
              delivered: Boolean(msg.delivered || msg.ok),
              responderDeviceId: boundDeviceId,
              reason: String(msg.reason || ''),
            });
          }
          break;
        }

        case 'quick_launch_browse_req':
        case 'quick_launch_validate_req':
        case 'quick_launch_start_req':
        case 'quick_launch_cancel': {
          const targetId = normalizeDeviceId(msg.targetDeviceId);
          const targetRec = devices.get(targetId);
          if (targetRec && !targetRec.conn.closed) {
            const senderRec = devices.get(boundDeviceId);
            targetRec.conn.sendJson({
              ...msg,
              requesterDeviceId: boundDeviceId,
              requesterUserId: String(msg.requesterUserId || senderRec?.userId || 'selfhost'),
            });
          }
          break;
        }

        case 'quick_launch_browse_res':
        case 'quick_launch_validate_res':
        case 'quick_launch_start_res': {
          const requesterId = normalizeDeviceId(msg.requesterDeviceId);
          const reqRec = devices.get(requesterId);
          if (reqRec && !reqRec.conn.closed) {
            reqRec.conn.sendJson({
              ...msg,
              responderDeviceId: boundDeviceId,
            });
          }
          break;
        }

        default:
          break;
      }
    };

    conn.onClose = () => {
      if (boundDeviceId && devices.get(boundDeviceId)?.conn === conn) {
        devices.delete(boundDeviceId);
      }
      const endedSessions = [];
      for (const session of sessions.values()) {
        if (session.clientDeviceId === boundDeviceId || session.hostDeviceId === boundDeviceId) {
          endedSessions.push(session);
        }
      }
      for (const session of endedSessions) {
        const peerId = session.clientDeviceId === boundDeviceId
          ? session.hostDeviceId
          : session.clientDeviceId;
        devices.get(peerId)?.conn.sendJson({
          type: 'session_end',
          sessionId: session.sessionId,
          fromDeviceId: boundDeviceId,
          peerOffline: true,
          reason: 'PEER_SIGNALING_OFFLINE',
        });
        sessions.delete(session.sessionId);
        for (const ch of ['video', 'audio']) {
          const key = `${session.sessionId}:${ch}`;
          const room = relayRooms.get(key);
          if (room) {
            relayRooms.delete(key);
            try { room.clientConn?.close(); } catch {}
            try { room.hostConn?.close(); } catch {}
          }
        }
      }
    };
  }

  function handleRelaySocket(conn, pathname, searchParams) {
    const sessionId = String(searchParams.get('sessionId') || '');
    const role = String(searchParams.get('role') || '').toLowerCase();
    const token = String(searchParams.get('token') || '');
    const flow = searchParams.get('flow') === '1';
    const channel = pathname === '/relay-audio' ? 'audio' : 'video';

    const session = sessions.get(sessionId);
    const expectedToken = session
      ? (channel === 'audio' ? session.audioRelayToken : session.relayToken)
      : '';
    if (!session || !token || token !== expectedToken || (role !== 'client' && role !== 'host')) {
      conn.close();
      return;
    }

    const room = getOrCreateRelayRoom(session, channel);
    room.flowControl = room.flowControl && flow;
    if (role === 'client') {
      room.clientConn?.close();
      room.clientConn = conn;
    } else {
      room.hostConn?.close();
      room.hostConn = conn;
    }

    const getPeer = () => (role === 'client' ? room.hostConn : room.clientConn);

    conn.onBinary = (payload) => {
      const peer = getPeer();
      if (peer && !peer.closed) {
        peer.sendBinary(payload);
      }
    };

    conn.onText = (text) => {
      const peer = getPeer();
      if (peer && !peer.closed) {
        peer.sendText(text);
      }
    };

    conn.onClose = () => {
      if (role === 'client' && room.clientConn === conn) room.clientConn = null;
      if (role === 'host' && room.hostConn === conn) room.hostConn = null;
      const peer = getPeer();
      if (peer && !peer.closed) peer.close();
    };

    if (room.clientConn && !room.clientConn.closed && room.hostConn && !room.hostConn.closed) {
      const readyMsg = { type: 'relay_peer_ready', flowControl: room.flowControl };
      room.clientConn.sendJson(readyMsg);
      room.hostConn.sendJson(readyMsg);
    }
  }

  server.on('upgrade', (req, socket) => {
    const key = req.headers['sec-websocket-key'];
    if (!key || typeof key !== 'string') {
      socket.destroy();
      return;
    }
    const accept = crypto
      .createHash('sha1')
      .update(key + WS_GUID)
      .digest('base64');

    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\n' +
      'Upgrade: websocket\r\n' +
      'Connection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );

    const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
    const remoteIp = forwarded || socket.remoteAddress || '127.0.0.1';
    const conn = new MinimalWsConn(socket, remoteIp);
    const parsedUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);

    if (parsedUrl.pathname === '/relay' || parsedUrl.pathname === '/relay-audio') {
      handleRelaySocket(conn, parsedUrl.pathname, parsedUrl.searchParams);
    } else {
      handleSignalingSocket(conn, req.headers.host);
    }
  });

  return server;
}

if (import.meta.url === `file:///${process.argv[1]?.replace(/\\/g, '/')}` ||
    process.argv[1]?.endsWith('selfhost-signaling-server.mjs')) {
  const opts = parseArgs(process.argv);
  const srv = createOsmiumSignalingServer(opts);
  srv.listen(opts.port, opts.host, () => {
    const scheme = opts.tlsCert && opts.tlsKey ? 'wss' : 'ws';
    const addr = srv.address();
    const actualPort = typeof addr === 'object' && addr ? addr.port : opts.port;
    console.log(`Osmium self-hosted signaling/relay server listening on ${scheme}://${opts.host}:${actualPort}`);
  });
}
