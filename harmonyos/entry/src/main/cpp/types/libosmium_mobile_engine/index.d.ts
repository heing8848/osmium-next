export interface NativeKeyPair {
  handle: number;
  publicKey: Uint8Array;
}

export interface DerivedSessionMaterial {
  aesKey: Uint8Array;
  authTag: Uint8Array;
}

export interface TransportCreationResult {
  handle: number;
  candidatesJson: string;
}

export interface P2PConnectResult {
  success: boolean;
  route: number;
  endpoint: string;
}

export interface AuthResult {
  status: number;
  error: string;
}

export interface SessionStats {
  fps: number;
  rttMs: number;
  bitrateKbps: number;
  videoWidth: number;
  videoHeight: number;
  transportRoute: number;
  firstFrameRendered: boolean;
  sessionActive: boolean;
}

export interface NativeEvent {
  type: number;
  flags: number;
  text: string;
}

export const generateKeyPair: () => NativeKeyPair | null;
export const deriveSessionMaterial: (
  keyHandle: number,
  peerPub: Uint8Array,
  sessionToken: Uint8Array,
  nonce: Uint8Array,
  accessCode: string
) => DerivedSessionMaterial | null;
export const destroyKeyPair: (keyHandle: number) => boolean;
export const createTransport: (
  stunHost: string,
  stunPort: number,
  preferTailscale: number
) => TransportCreationResult | null;
export const connectPeerP2P: (
  transport: number,
  sessionToken: Uint8Array,
  peerCandidatesJson: string,
  timeoutMs: number
) => P2PConnectResult;
export const enableRelay: (
  transport: number,
  sessionToken: Uint8Array,
  label: string
) => boolean;
export const pushRelayBatch: (transport: number, batch: Uint8Array) => boolean;
export const pollRelayOutgoing: (transport: number) => Uint8Array | null;
export const configureTransport: (
  transport: number,
  aesKey: Uint8Array,
  encryptionEnabled: number,
  kcpEnabled: number
) => boolean;
export const authenticateClient: (
  transport: number,
  authTag: Uint8Array,
  width: number,
  height: number,
  fps: number,
  bitrateKbps: number,
  timeoutMs: number
) => AuthResult;
export const destroyTransport: (transport: number) => boolean;
export const registerSurfaceId: (surfaceId: string) => number;
export const unregisterSurface: (handleId: number) => boolean;
export const startSession: (
  transport: number,
  surfaceHandleId: number,
  width: number,
  height: number,
  fps: number,
  bitrateKbps: number
) => number;
export const stopSession: (session: number) => boolean;
export const getStats: (session: number) => SessionStats;
export const pollEvent: (session: number) => NativeEvent | null;
export const sendMouseMove: (
  session: number,
  isAbsolute: number,
  x: number,
  y: number
) => boolean;
export const sendMouseButton: (
  session: number,
  button: number,
  isDown: number
) => boolean;
export const sendMouseWheel: (
  session: number,
  dx: number,
  dy: number
) => boolean;
export const sendKey: (
  session: number,
  vk: number,
  scan: number,
  isDown: number,
  isExtended: number
) => boolean;
export const sendUnicodeText: (session: number, text: string) => boolean;
export const configureVirtualDisplay: (
  session: number,
  enabled: number,
  makePrimary: number,
  width: number,
  height: number,
  fps: number,
  dpiPercent: number
) => boolean;
export const setAudioMute: (session: number, muted: number) => boolean;
export const requestIdr: (session: number) => boolean;
