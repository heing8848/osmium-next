import { webSocket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import osmium, {
  NativeKeyPair,
  DerivedSessionMaterial,
  TransportCreationResult,
  P2PConnectResult,
  AuthResult,
  SessionStats,
  NativeEvent
} from 'libosmium_mobile_engine.so';

export interface ConnectConfig {
  signalingUrl: string;
  targetDeviceId: string;
  accessCode: string;
  width: number;
  height: number;
  fps: number;
  bitrateKbps: number;
  preferTailscale: boolean;
}

export interface SessionStatusCallbacks {
  onPhase: (phase: string, detail: string) => void;
  onConnected: (sessionHandle: number, routeLabel: string) => void;
  onStats: (stats: SessionStats) => void;
  onEnded: (reason: string) => void;
}

interface SignalingEnvelope {
  type?: string;
  sessionId?: string;
  sessionToken?: string;
  peerPublicKey?: string;
  hostPublicKey?: string;
  publicKey?: string;
  challengeNonce?: string;
  stunHost?: string;
  stunPort?: number;
  relayUrl?: string;
  relayToken?: string;
  candidates?: string;
  candidatesJson?: string;
  message?: string;
  error?: string;
}

function decodeBase64(b64: string): Uint8Array {
  const helper = new util.Base64Helper();
  return helper.decodeSync(b64);
}

function encodeBase64(bytes: Uint8Array): string {
  const helper = new util.Base64Helper();
  return helper.encodeToStringSync(bytes);
}

function generateRandomId9(): string {
  let out = '';
  for (let i = 0; i < 9; i++) {
    const digit = Math.floor(Math.random() * 10);
    out += digit.toString();
  }
  return out;
}

function routeLabelFromCode(route: number): string {
  switch (route) {
    case 5:
      return 'Tailscale';
    case 1:
      return 'LAN';
    case 2:
      return 'IPv6';
    case 3:
      return 'P2P';
    case 4:
      return 'Relay';
    default:
      return 'Connecting';
  }
}

export class OsmiumHarmonyClient {
  private ws: webSocket.WebSocket | null = null;
  private relayWs: webSocket.WebSocket | null = null;
  private keyPair: NativeKeyPair | null = null;
  private transportHandle: number = 0;
  private sessionHandle: number = 0;
  private surfaceHandleId: number = 0;
  private pollTimerId: number = -1;
  private relayPumpTimerId: number = -1;
  private activeConfig: ConnectConfig | null = null;
  private callbacks: SessionStatusCallbacks | null = null;
  private localDeviceId: string = generateRandomId9();
  private sessionToken: Uint8Array | null = null;
  private pendingSessionId: string = '';
  private derived: DerivedSessionMaterial | null = null;

  setSurfaceHandle(handleId: number): void {
    this.surfaceHandleId = handleId;
  }

  getSessionHandle(): number {
    return this.sessionHandle;
  }

  connect(config: ConnectConfig, callbacks: SessionStatusCallbacks): void {
    this.disconnect();
    this.activeConfig = config;
    this.callbacks = callbacks;

    const cleanId = config.targetDeviceId.replace(/[^0-9]/g, '');
    if (cleanId.length < 6) {
      callbacks.onEnded('请输入有效的 9 位设备码');
      return;
    }

    callbacks.onPhase('connecting', '正在生成 ECDH P-256 密钥...');
    this.keyPair = osmium.generateKeyPair();
    if (!this.keyPair) {
      callbacks.onEnded('原生加密引擎初始化失败');
      return;
    }

    const wsUrl = config.signalingUrl.trim().length > 0
      ? config.signalingUrl.trim()
      : 'wss://api.osmiumremote.org';

    callbacks.onPhase('signaling', `正在连接信令服务器 ${wsUrl}`);
    const socket = webSocket.createWebSocket();
    this.ws = socket;

    socket.on('open', () => {
      const registerPayload = JSON.stringify({
        type: 'register',
        deviceId: this.localDeviceId,
        deviceName: 'HarmonyOS Next',
        allowRemote: false,
        clientVersion: '1.3.0.0',
        osVersion: 'HarmonyOS'
      });
      socket.send(registerPayload);

      const reqPayload = JSON.stringify({
        type: 'connect_request',
        targetDeviceId: cleanId,
        clientPublicKey: encodeBase64(this.keyPair!.publicKey),
        clientVersion: '1.3.0.0',
        osVersion: 'HarmonyOS'
      });
      socket.send(reqPayload);
      callbacks.onPhase('waiting_host', `已向设备 ${cleanId} 发送连接请求...`);
    });

    socket.on('message', (err, value) => {
      if (err) {
        return;
      }
      if (typeof value === 'string') {
        this.handleSignalingMessage(value);
      }
    });

    socket.on('error', (err) => {
      hilog.error(0x4F53, 'OsmiumSig', 'Signaling error: %{public}s', JSON.stringify(err));
      if (this.sessionHandle === 0) {
        callbacks.onEnded('信令连接失败，请检查网络或服务器地址');
      }
    });

    socket.on('close', () => {
      if (this.sessionHandle === 0 && this.callbacks) {
        this.callbacks.onEnded('信令通道已关闭');
      }
    });

    socket.connect(wsUrl);
  }

  private handleSignalingMessage(raw: string): void {
    const cb = this.callbacks;
    const cfg = this.activeConfig;
    if (!cb || !cfg || !this.keyPair) {
      return;
    }
    let msg: SignalingEnvelope;
    try {
      msg = JSON.parse(raw) as SignalingEnvelope;
    } catch {
      return;
    }

    const type = msg.type ?? '';
    if (type === 'error' || type === 'connect_rejected') {
      cb.onEnded(msg.message ?? msg.error ?? '被控端拒绝连接');
      this.disconnect();
      return;
    }

    if (type === 'connect_accepted' || type === 'session_ready') {
      const peerKeyB64 = msg.hostPublicKey ?? msg.peerPublicKey ?? msg.publicKey ?? '';
      const tokenB64 = msg.sessionToken ?? '';
      if (peerKeyB64.length === 0 || tokenB64.length === 0) {
        cb.onEnded('握手缺少主机公钥或会话令牌');
        this.disconnect();
        return;
      }
      this.pendingSessionId = msg.sessionId ?? '';
      this.sessionToken = decodeBase64(tokenB64);
      const peerPub = decodeBase64(peerKeyB64);
      const nonce = msg.challengeNonce ? decodeBase64(msg.challengeNonce) : new Uint8Array(0);
      this.derived = osmium.deriveSessionMaterial(
        this.keyPair.handle,
        peerPub,
        this.sessionToken,
        nonce,
        cfg.accessCode
      );
      if (!this.derived) {
        cb.onEnded('ECDH 密钥派生失败');
        this.disconnect();
        return;
      }

      cb.onPhase('p2p', '正在探测 Tailscale / 局域网 / P2P 候选地址...');
      const tx: TransportCreationResult | null = osmium.createTransport(
        msg.stunHost ?? '',
        msg.stunPort ?? 0,
        cfg.preferTailscale ? 1 : 0
      );
      if (!tx) {
        cb.onEnded('UDP 传输初始化失败');
        this.disconnect();
        return;
      }
      this.transportHandle = tx.handle;

      if (this.ws) {
        this.ws.send(JSON.stringify({
          type: 'p2p_candidates',
          sessionId: this.pendingSessionId,
          candidates: tx.candidatesJson
        }));
      }

      const peerCands = msg.candidates ?? msg.candidatesJson ?? '';
      if (peerCands.length > 0) {
        this.completeP2PAndStart(peerCands, msg.relayUrl ?? '');
      }
      return;
    }

    if (type === 'p2p_candidates' && this.transportHandle !== 0 && this.sessionHandle === 0) {
      const peerCands = msg.candidates ?? msg.candidatesJson ?? '[]';
      this.completeP2PAndStart(peerCands, msg.relayUrl ?? '');
    }
  }

  private completeP2PAndStart(peerCandidatesJson: string, relayUrl: string): void {
    const cb = this.callbacks;
    const cfg = this.activeConfig;
    if (!cb || !cfg || !this.sessionToken || !this.derived || this.transportHandle === 0) {
      return;
    }

    cb.onPhase('punching', '正在建立端到端加密隧道...');
    const p2p: P2PConnectResult = osmium.connectPeerP2P(
      this.transportHandle,
      this.sessionToken,
      peerCandidatesJson,
      4500
    );

    let routeLabel = routeLabelFromCode(p2p.route);
    if (!p2p.success) {
      if (relayUrl.length > 0) {
        osmium.enableRelay(this.transportHandle, this.sessionToken, 'wss-relay');
        this.startRelayBridge(relayUrl);
        routeLabel = 'Relay';
      } else {
        cb.onEnded('P2P 直连超时，且未返回中继地址');
        this.disconnect();
        return;
      }
    }

    osmium.configureTransport(this.transportHandle, this.derived.aesKey, 1, 1);
    cb.onPhase('auth', '正在校验端到端安全凭据...');
    const auth: AuthResult = osmium.authenticateClient(
      this.transportHandle,
      this.derived.authTag,
      cfg.width,
      cfg.height,
      cfg.fps,
      cfg.bitrateKbps,
      6000
    );
    if (auth.status !== 1) {
      cb.onEnded(auth.error.length > 0 ? auth.error : '访问密码校验失败');
      this.disconnect();
      return;
    }

    const sess = osmium.startSession(
      this.transportHandle,
      this.surfaceHandleId,
      cfg.width,
      cfg.height,
      cfg.fps,
      cfg.bitrateKbps
    );
    if (sess === 0) {
      cb.onEnded('视频解码会话启动失败');
      this.disconnect();
      return;
    }
    this.sessionHandle = sess;
    cb.onConnected(sess, routeLabel);

    this.pollTimerId = setInterval(() => {
      if (this.sessionHandle === 0) {
        return;
      }
      const st: SessionStats = osmium.getStats(this.sessionHandle);
      cb.onStats(st);
      let ev: NativeEvent | null = osmium.pollEvent(this.sessionHandle);
      while (ev !== null) {
        if (ev.type === 4) {
          const reason = ev.text.length > 0 ? ev.text : '远端会话已结束';
          this.disconnect();
          cb.onEnded(reason);
          return;
        }
        ev = osmium.pollEvent(this.sessionHandle);
      }
    }, 250);
  }

  private startRelayBridge(relayUrl: string): void {
    const rws = webSocket.createWebSocket();
    this.relayWs = rws;
    rws.on('message', (err, value) => {
      if (err || this.transportHandle === 0) {
        return;
      }
      if (value instanceof ArrayBuffer) {
        osmium.pushRelayBatch(this.transportHandle, new Uint8Array(value));
      }
    });
    rws.connect(relayUrl);
    this.relayPumpTimerId = setInterval(() => {
      if (this.transportHandle === 0 || !this.relayWs) {
        return;
      }
      let pkt = osmium.pollRelayOutgoing(this.transportHandle);
      while (pkt !== null) {
        this.relayWs.send(pkt.buffer);
        pkt = osmium.pollRelayOutgoing(this.transportHandle);
      }
    }, 8);
  }

  disconnect(): void {
    if (this.pollTimerId !== -1) {
      clearInterval(this.pollTimerId);
      this.pollTimerId = -1;
    }
    if (this.relayPumpTimerId !== -1) {
      clearInterval(this.relayPumpTimerId);
      this.relayPumpTimerId = -1;
    }
    if (this.sessionHandle !== 0) {
      osmium.stopSession(this.sessionHandle);
      this.sessionHandle = 0;
    }
    if (this.transportHandle !== 0) {
      osmium.destroyTransport(this.transportHandle);
      this.transportHandle = 0;
    }
    if (this.keyPair) {
      osmium.destroyKeyPair(this.keyPair.handle);
      this.keyPair = null;
    }
    if (this.relayWs) {
      this.relayWs.close();
      this.relayWs = null;
    }
    if (this.ws) {
      this.ws.close();
      this.ws = null;
    }
  }
}
