#!/usr/bin/env node
/**
 * Osmium Verification Runner (network-verify.mjs)
 *
 * Modes:
 *   node scripts/network-verify.mjs configuration
 *   node scripts/network-verify.mjs tailscale
 *   node scripts/network-verify.mjs diagnostics
 *   node scripts/network-verify.mjs signaling-relay
 *   node scripts/network-verify.mjs virtual-display
 *   node scripts/network-verify.mjs all
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { execFileSync, spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const repoRoot = path.resolve(__dirname, '..');
const buildCacheDir = path.join(repoRoot, 'native', 'bin', 'x64', 'Verify');

const CSC_PATH = 'C:\\Program Files (x86)\\Microsoft Visual Studio\\2022\\BuildTools\\MSBuild\\Current\\Bin\\Roslyn\\csc.exe';
const VCVARS64_PATH = 'C:\\Program Files (x86)\\Microsoft Visual Studio\\2022\\BuildTools\\VC\\Auxiliary\\Build\\vcvars64.bat';
const DOTNET_EXE = 'C:\\Program Files\\dotnet\\dotnet.exe';
const NET8_SHARED_ROOT = 'C:\\Program Files\\dotnet\\shared\\Microsoft.NETCore.App';

function findLatestNet8Dir() {
  const dirs = fs.readdirSync(NET8_SHARED_ROOT)
    .filter((d) => d.startsWith('8.'))
    .sort((a, b) => a.localeCompare(b, undefined, { numeric: true }));
  if (dirs.length === 0) {
    throw new Error(`No .NET 8 shared runtime found under ${NET8_SHARED_ROOT}`);
  }
  return path.join(NET8_SHARED_ROOT, dirs[dirs.length - 1]);
}

function newestMtimeMs(paths) {
  let max = 0;
  for (const p of paths) {
    if (fs.existsSync(p)) {
      const m = fs.statSync(p).mtimeMs;
      if (m > max) max = m;
    }
  }
  return max;
}

function runChecked(exe, args, opts = {}) {
  try {
    return execFileSync(exe, args, { stdio: 'pipe', encoding: 'utf8', ...opts });
  } catch (err) {
    const stdout = err?.stdout ? `\nSTDOUT:\n${err.stdout}` : '';
    const stderr = err?.stderr ? `\nSTDERR:\n${err.stderr}` : '';
    throw new Error(`Command failed: ${exe} ${args.join(' ')}${stdout}${stderr}`);
  }
}

function ensureManagedVerifyBinary() {
  fs.mkdirSync(buildCacheDir, { recursive: true });
  const dllOut = path.join(buildCacheDir, 'ManagedCoreVerify.dll');
  const runtimeCfg = path.join(buildCacheDir, 'ManagedCoreVerify.runtimeconfig.json');

  const coreDllSrc = path.join(
    repoRoot, 'src', 'Osmium.Core', 'bin', 'x64', 'Release', 'net8.0-windows10.0.26100.0', 'Osmium.Core.dll',
  );
  const useBuiltCore = fs.existsSync(coreDllSrc);
  const sources = useBuiltCore
    ? [path.join(repoRoot, 'scripts', 'VerifyManagedCore.cs')]
    : [
        path.join(repoRoot, 'scripts', 'VerifyManagedCore.cs'),
        path.join(repoRoot, 'src', 'Osmium.Core', 'Helpers', 'DpapiStorageHelper.cs'),
        path.join(repoRoot, 'src', 'Osmium.Core', 'Models', 'NetworkSettings.cs'),
        path.join(repoRoot, 'src', 'Osmium.Core', 'Network', 'ConnectionDiagnostics.cs'),
        path.join(repoRoot, 'src', 'Osmium.Core', 'Interop', 'NativeMethods.cs'),
      ];
  const mtimeInputs = useBuiltCore ? [...sources, coreDllSrc] : sources;

  const net8Dir = findLatestNet8Dir();
  const net8Version = path.basename(net8Dir);

  if (useBuiltCore) {
    fs.copyFileSync(coreDllSrc, path.join(buildCacheDir, 'Osmium.Core.dll'));
  }

  if (!fs.existsSync(dllOut) || fs.statSync(dllOut).mtimeMs < newestMtimeMs(mtimeInputs)) {
    // Reference all managed System.*/Microsoft.*/mscorlib/netstandard facades from .NET 8 shared framework
    const refs = fs.readdirSync(net8Dir)
      .filter((f) => f.endsWith('.dll') && !f.endsWith('.Native.dll') && (
        f.startsWith('System.') ||
        f.startsWith('Microsoft.Win32.') ||
        f === 'mscorlib.dll' ||
        f === 'netstandard.dll'
      ))
      .map((f) => `/r:${path.join(net8Dir, f)}`);
    if (useBuiltCore) {
      refs.push(`/r:${path.join(buildCacheDir, 'Osmium.Core.dll')}`);
    }

    const globalUsings = path.join(buildCacheDir, 'GlobalUsings.g.cs');
    fs.writeFileSync(
      globalUsings,
      'global using System;\nglobal using System.Collections.Generic;\nglobal using System.IO;\nglobal using System.Linq;\nglobal using System.Threading;\nglobal using System.Threading.Tasks;\n',
      'utf8',
    );

    const rspPath = path.join(buildCacheDir, 'csc.rsp');
    const rspLines = [
      '/nologo',
      '/nostdlib+',
      '/target:exe',
      '/langversion:latest',
      '/nullable:enable',
      '/unsafe+',
      `/out:"${dllOut}"`,
      ...refs.map((r) => `/r:"${r.slice(3)}"`),
      ...sources.map((s) => `"${s}"`),
      `"${globalUsings}"`,
    ];
    fs.writeFileSync(rspPath, rspLines.join('\r\n'), 'utf8');
    runChecked(CSC_PATH, ['/noconfig', `@${rspPath}`]);
  }

  fs.writeFileSync(
    runtimeCfg,
    JSON.stringify(
      {
        runtimeOptions: {
          tfm: 'net8.0',
          framework: {
            name: 'Microsoft.NETCore.App',
            version: net8Version,
          },
        },
      },
      null,
      2,
    ),
    'utf8',
  );

  return dllOut;
}

function runManagedVerify(mode) {
  const dll = ensureManagedVerifyBinary();
  const out = runChecked(DOTNET_EXE, [dll, mode]);
  process.stdout.write(out);
}

function ensureNativeVerifyBinary() {
  fs.mkdirSync(buildCacheDir, { recursive: true });
  const releaseBinDir = path.join(repoRoot, 'native', 'bin', 'x64', 'Release');
  const engineDll = path.join(releaseBinDir, 'OsmiumEngine.dll');
  const engineLib = path.join(repoRoot, 'native', 'lib', 'x64', 'Release', 'OsmiumEngine.lib');
  if (!fs.existsSync(engineDll) || !fs.existsSync(engineLib)) {
    throw new Error(`OsmiumEngine.dll / OsmiumEngine.lib not built yet at ${releaseBinDir}`);
  }

  const exeOut = path.join(releaseBinDir, 'NativeVerificationTests.exe');
  const sources = [
    path.join(repoRoot, 'native', 'osmium-engine', 'tests', 'NativeVerificationTests.cpp'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'VirtualDisplayManager.cpp'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'VirtualDisplayManager.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'DriverSetupHelper.cpp'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'DriverSetupHelper.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostPrivacyScreen.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostSystemAgent.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'include', 'OsmiumNative.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'include', 'OsmiumProtocol.h'),
    path.join(repoRoot, 'native', 'osmium-engine', 'include', 'OsmiumKcp.h'),
    engineDll,
  ];

  if (!fs.existsSync(exeOut) || fs.statSync(exeOut).mtimeMs < newestMtimeMs(sources)) {
    const testCpp = path.join(repoRoot, 'native', 'osmium-engine', 'tests', 'NativeVerificationTests.cpp');
    const vddCpp = path.join(repoRoot, 'native', 'osmium-engine', 'src', 'VirtualDisplayManager.cpp');
    const drvCpp = path.join(repoRoot, 'native', 'osmium-engine', 'src', 'DriverSetupHelper.cpp');
    const inc1 = path.join(repoRoot, 'native', 'osmium-engine', 'include');
    const inc2 = path.join(repoRoot, 'native', 'osmium-engine', 'src');
    const objDir = buildCacheDir + '\\';

    const batPath = path.join(buildCacheDir, 'build_native_verify.cmd');
    const batLines = [
      '@echo off',
      `cd /d "${buildCacheDir}"`,
      `call "${VCVARS64_PATH}" >nul`,
      'if errorlevel 1 exit /b %errorlevel%',
      `cl.exe /nologo /std:c++20 /EHsc /MT /O2 /utf-8 /I"${inc1}" /I"${inc2}" "${testCpp}" "${vddCpp}" "${drvCpp}" /Fe"${exeOut}" /link "${engineLib}" user32.lib gdi32.lib dxgi.lib setupapi.lib newdev.lib cfgmgr32.lib advapi32.lib shell32.lib shlwapi.lib`,
    ];
    fs.writeFileSync(batPath, batLines.join('\r\n') + '\r\n', 'utf8');
    runChecked('cmd.exe', ['/d', '/c', batPath], {
      env: {
        ...process.env,
        PATH: 'C:\\Windows\\System32;C:\\Windows;C:\\Windows\\System32\\Wbem',
      },
    });
  }

  return exeOut;
}

function runNativeVerify(mode) {
  const exe = ensureNativeVerifyBinary();
  const out = runChecked(exe, [mode], {
    cwd: path.dirname(exe),
  });
  process.stdout.write(out);
}

function verifyCrossPlatformSourceInvariants(mode) {
  const winTransport = fs.readFileSync(
    path.join(repoRoot, 'native', 'osmium-engine', 'src', 'OsmiumTransport.cpp'),
    'utf8',
  );
  const androidTransport = fs.readFileSync(
    path.join(repoRoot, 'mobile', 'android', 'app', 'src', 'main', 'cpp', 'MobileTransport.cpp'),
    'utf8',
  );
  const flutterSettings = fs.readFileSync(
    path.join(repoRoot, 'mobile', 'lib', 'core', 'models', 'osmium_settings.dart'),
    'utf8',
  );
  const flutterSecure = fs.readFileSync(
    path.join(repoRoot, 'mobile', 'lib', 'services', 'storage', 'secure_storage_service.dart'),
    'utf8',
  );

  if (mode === 'all' || mode === 'tailscale') {
    if (!winTransport.includes('"ts4"') || !androidTransport.includes('"ts4"')) {
      throw new Error('Missing ts4 candidate support in Windows or Android native transport');
    }
    if (!winTransport.includes('"ts6"') || !androidTransport.includes('"ts6"')) {
      throw new Error('Missing ts6 tier-0 candidate classification in Windows or Android native transport');
    }
    for (const cellularPrefix of ['rmnet', 'ccmni', 'clat']) {
      if (!androidTransport.includes(cellularPrefix)) {
        throw new Error(`Android MobileTransport missing cellular CGNAT exclusion for ${cellularPrefix}`);
      }
    }
    const setupIss = fs.readFileSync(path.join(repoRoot, 'Osmium.Installer', 'setup.iss'), 'utf8');
    const initSlice = setupIss.slice(setupIss.indexOf('function InitializeSetup'), setupIss.indexOf('function ShouldSkipPage'));
    if (initSlice.includes('ForceStopRunningOsmium();')) {
      throw new Error('setup.iss InitializeSetup must NOT hard-kill Osmium before interactive wizard finishes');
    }
    const trayCs = fs.readFileSync(path.join(repoRoot, 'src', 'Osmium.App', 'Helpers', 'TrayIconHelper.cs'), 'utf8');
    if (!trayCs.includes('EndSessionCloseApp')) {
      throw new Error('TrayIconHelper missing ENDSESSION_CLOSEAPP Restart Manager protection');
    }

    // next-2.8 transport & Tailscale smoothness invariants
    if (!winTransport.includes('m_PendingHotSwitchStreak') || !winTransport.includes('m_LastActivePathRxMs')) {
      throw new Error('OsmiumTransport.cpp missing peer-initiated-hot-switch hysteresis/cooldown guards');
    }
    if (!winTransport.includes('bool allowPacingSleep') || !androidTransport.includes('bool allowPacingSleep')) {
      throw new Error('Transport SendKcpSegments must gate pacing sleep behind allowPacingSleep (never stall ReceiveEncrypted)');
    }
    if (!winTransport.includes('m_RecvWindow[4]') && !winTransport.includes('kWindowBits = 256ULL')) {
      throw new Error('OsmiumTransport.cpp missing 256-bit reorder window');
    }
    if (!androidTransport.includes('kWindowBits = 256ULL')) {
      throw new Error('MobileTransport.cpp missing 256-bit reorder window');
    }
    const mobDropSlice = androidTransport.slice(
      androidTransport.indexOf('const bool droppable ='),
      androidTransport.indexOf('std::vector<uint8_t> wireVec'),
    );
    if (mobDropSlice.includes('InputMouseMove')) {
      throw new Error('MobileTransport.cpp must NOT route InputMouseMove into lowest-priority m_RelayDropSendQueue');
    }
    console.log('[PASS] Cross-platform Tailscale (ts4+ts6 tier-0, 256b reorder, hot-switch hysteresis, non-blocking KCP), cellular exclusion & installer invariants');
  }

  if (mode === 'all' || mode === 'configuration') {
    const toJsonSlice = flutterSettings.slice(
      flutterSettings.indexOf('Map<String, dynamic> toJson()'),
      flutterSettings.indexOf('factory OsmiumSettings.fromJson'),
    );
    if (toJsonSlice.includes("'turnPassword'")) {
      throw new Error('Flutter OsmiumSettings.toJson() must not persist plaintext turnPassword');
    }
    if (!flutterSecure.includes('osmium_turn_password_v1')) {
      throw new Error('Flutter SecureStorageService missing encrypted TURN password storage key');
    }
    if (!fs.existsSync(path.join(repoRoot, 'scripts', 'coturn.conf.example'))) {
      throw new Error('Missing scripts/coturn.conf.example deployment template');
    }
    console.log('[PASS] Flutter SecureStorage TURN credential isolation & coturn config template');
  }

  if (mode === 'all' || mode === 'virtual-display') {
    const iddInf = path.join(repoRoot, 'native', 'drivers', 'osmium_idd', 'osmium_idd.inf');
    const iddCpp = path.join(repoRoot, 'native', 'drivers', 'osmium_idd', 'Driver.cpp');
    if (!fs.existsSync(iddInf) || !fs.existsSync(iddCpp)) {
      throw new Error('Missing Osmium IDD virtual display driver sources');
    }

    // Virtual Display low-latency pipeline invariants (next-2.7)
    const engineCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'OsmiumEngine.cpp'),
      'utf8',
    );
    const vddCppSrc = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'VirtualDisplayManager.cpp'),
      'utf8',
    );
    const captureCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostCapture.cpp'),
      'utf8',
    );
    const agentCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostSystemAgent.cpp'),
      'utf8',
    );
    const winSessionCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.App', 'Views', 'RemoteSessionWindow.xaml.cs'),
      'utf8',
    );
    const mobileCtrlDart = fs.readFileSync(
      path.join(repoRoot, 'mobile', 'lib', 'services', 'session', 'remote_session_controller.dart'),
      'utf8',
    );

    if (!engineCpp.includes('HostVirtualDisplayLoop') || !engineCpp.includes('virtualDisplayThread')) {
      throw new Error('OsmiumEngine.cpp must execute ControlVirtualDisplay on dedicated virtualDisplayThread');
    }
    if (!engineCpp.includes('hostAutoVirtualDisplayPending')) {
      throw new Error('OsmiumEngine.cpp missing non-blocking hostAutoVirtualDisplayPending grace wait');
    }
    if (!vddCppSrc.includes('FindVirtualDisplayTargetCcd') || !vddCppSrc.includes('CreateDXGIFactory1')) {
      throw new Error('VirtualDisplayManager.cpp missing single-shot FindVirtualDisplayTargetCcd or DXGI adapter matching');
    }
    if (!vddCppSrc.includes('DriverSetupHelper::kDisplayClassGuid')) {
      throw new Error('VirtualDisplayManager.cpp must scope SetupDi lookups to kDisplayClassGuid');
    }
    if (captureCpp.includes('if (!m_SecureDesktopActive) RefreshMonitorBoundsForGdi();')) {
      throw new Error('HostCapture::CaptureSecureDesktop must NOT call RefreshMonitorBoundsForGdi() on every normal frame');
    }
    if (!agentCpp.includes('activePipeWorkers') || !agentCpp.includes('s_VddAclOnce')) {
      throw new Error('HostSystemAgent.cpp missing concurrent pipe worker dispatch or one-time VDD ACL guard');
    }
    const startEmbeddedSlice = winSessionCs.slice(
      winSessionCs.indexOf('private void StartEmbeddedNativeSession()'),
      winSessionCs.indexOf('private void ApplyHostStatusJson('),
    );
    const vddSendIdx = startEmbeddedSlice.indexOf('SendVirtualDisplayRequest(enabled: true');
    const audioSendIdx = startEmbeddedSlice.indexOf('Osmium_ClientSetVirtualAudio(');
    if (vddSendIdx < 0 || audioSendIdx < 0 || vddSendIdx > audioSendIdx) {
      throw new Error('RemoteSessionWindow.StartEmbeddedNativeSession must dispatch ControlVirtualDisplay BEFORE VirtualAudio');
    }
    const mobileConnectSlice = mobileCtrlDart.slice(
      mobileCtrlDart.indexOf('_sessionHandle = engine.startSession('),
      mobileCtrlDart.indexOf('_setupRuntimePipelines();'),
    );
    const mobVddIdx = mobileConnectSlice.indexOf('_maybeAutoEnableVirtualDisplay();');
    const mobAudioIdx = mobileConnectSlice.indexOf('engine.setVirtualAudio(');
    if (mobVddIdx < 0 || mobAudioIdx < 0 || mobVddIdx > mobAudioIdx) {
      throw new Error('Mobile RemoteSessionController must dispatch _maybeAutoEnableVirtualDisplay() BEFORE setVirtualAudio');
    }
    const surfEventSlice = mobileCtrlDart
      .slice(
        mobileCtrlDart.indexOf('case NativeSurfaceChangedEvent('),
        mobileCtrlDart.indexOf('case NativePointerDeltaEvent('),
      )
      .replace(/\/\/.*$/gm, '');
    if (surfEventSlice.includes('engine.requestIdr(')) {
      throw new Error('Mobile NativeSurfaceChangedEvent must NOT call redundant engine.requestIdr() after engine.updateSurface()');
    }

    // next-2.8 3D Mouse, 60Hz Decode Catch-up, Virtual Audio Stability & Hybrid Laptop VDD invariants
    const usbIpCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'UsbIpVirtualDevices.cpp'),
      'utf8',
    );
    const pushDeltaSlice = usbIpCpp
      .slice(
        usbIpCpp.indexOf('void UsbIpVirtualDevices::PushMouseDelta('),
        usbIpCpp.indexOf('void UsbIpVirtualDevices::PushMouseAbsolute('),
      )
      .replace(/\/\/.*$/gm, '');
    if (pushDeltaSlice.includes('kMaxStep = 64') || pushDeltaSlice.includes('kMaxChunks')) {
      throw new Error('UsbIpVirtualDevices::PushMouseDelta must emit 1 atomic 16-bit HID report (no 64px chunk splitter)');
    }
    if (!usbIpCpp.includes('uint8_t combined[sizeof(UsbipHeaderWire) + 64]')) {
      throw new Error('UsbIpVirtualDevices sendReply must coalesce USB/IP header + HID report into one SendExact()');
    }
    const pacerCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.App', 'Views', 'RemoteSessionWindow.Win32AndPacer.cs'),
      'utf8',
    );
    const recenterSlice = pacerCs
      .slice(
        pacerCs.indexOf('private void RecenterCapturedCursorIfNeeded()'),
        pacerCs.indexOf('private void ForwardRawButtonReleases('),
      )
      .replace(/\/\/.*$/gm, '');
    if (recenterSlice.includes('_hasPrevRawAbs = false')) {
      throw new Error('RecenterCapturedCursorIfNeeded must NOT clear _hasPrevRawAbs (drops Surface touchpad deltas)');
    }
    if (!pacerCs.includes('Math.Max(500, _targetMouseSamplingHz)')) {
      throw new Error('3D captured mouse pacer must allow >= 500Hz sampling');
    }
    const audioSyncSlice = winSessionCs
      .slice(
        winSessionCs.indexOf('if (Environment.TickCount64 - _lastVirtualAudioToggleMs > 10000)'),
        winSessionCs.indexOf('if (!_appliedInitialVirtualDisplaySync)'),
      )
      .replace(/\/\/.*$/gm, '');
    if (audioSyncSlice.includes('Osmium_ClientSetVirtualAudio')) {
      throw new Error('ApplyHostStatusJson must NOT echo Osmium_ClientSetVirtualAudio back to host (9s detach/attach storm)');
    }
    const clientDecCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'ClientVideoDecoder.cpp'),
      'utf8',
    );
    if (!clientDecCpp.includes('bool skipPresent') || !engineCpp.includes('consecutiveSkippedPresents')) {
      throw new Error('Missing decode-only catch-up (skipPresent) for 60Hz clients receiving 90-240fps streams');
    }
    if (!captureCpp.includes('SetGPUThreadPriority')) {
      throw new Error('HostCapture must elevate D3D11 GPU thread priority for smooth encoding during 3D games');
    }
    if (!engineCpp.includes('std::clamp<int>(static_cast<int>(frameIntervalUs / 1000ULL) + 1, 4, 34)')) {
      throw new Error('HostVideoLoop initialCaptureWaitMs clamp ceiling must be 34ms (not 16ms)');
    }
    if (!vddCppSrc.includes('primaryIsIntelIgpu && hasDiscreteGpu')) {
      throw new Error('VirtualDisplayManager must return "default" on hybrid Intel iGPU + discrete GPU laptops');
    }

    // next-2.9 Double-Cursor Elimination, Privacy Shield + Lock-on-Exit, NectarLink direct_notify,
    // Extended Second Display (LAN 3ms grace), and Mainland China Login-Free Direct Mode invariants
    const hostAgentCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostSystemAgent.cpp'),
      'utf8',
    );
    if (!hostAgentCpp.includes('const bool dwmBakedCursor') || !hostAgentCpp.includes('outSnap.useVideoCursor = true;')) {
      throw new Error('HostSystemAgent must detect DWM-baked MttVDD cursors and set useVideoCursor=true to eliminate double cursor');
    }
    const menuOsdCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.App', 'Views', 'RemoteSessionWindow.MenuAndOsd.cs'),
      'utf8',
    );
    if (!menuOsdCs.includes('_remoteCursorUseVideo || !_remoteCursorVisible || hasRemoteCursorBitmap')) {
      throw new Error('RemoteSessionWindow must hide local OS cursor when _remoteCursorUseVideo is true');
    }
    const privacyCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostPrivacyScreen.cpp'),
      'utf8',
    );
    if (!privacyCpp.includes('WDA_EXCLUDEFROMCAPTURE') || !privacyCpp.includes('LLMHF_INJECTED') || !privacyCpp.includes('脱离被控')) {
      throw new Error('HostPrivacyScreen must enforce WDA_EXCLUDEFROMCAPTURE + physical-only clickable 脱离被控 button');
    }
    const hostSessCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.Core', 'Network', 'P2PCoordinator.HostSession.cs'),
      'utf8',
    );
    const stopIdx = hostSessCs.indexOf('NativeMethods.Osmium_StopHostSession(handle);');
    const lockIdx = hostSessCs.indexOf('LockWorkStation();', stopIdx);
    if (stopIdx < 0 || lockIdx < 0 || lockIdx <= stopIdx) {
      throw new Error('P2PCoordinator.StopHostSession must call LockWorkStation() strictly AFTER Osmium_StopHostSession(handle)');
    }
    if (!engineCpp.includes('std::clamp<uint64_t>(rttMs / 2ULL + 3ULL, 3ULL, 25ULL)')) {
      throw new Error('OsmiumEngine must lower LAN reorderGraceMs floor to 3ms for near-zero-latency Second Display');
    }
    const winDirectPeer = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.Core', 'Network', 'SignalingClient.DirectPeer.cs'),
      'utf8',
    );
    const mobSigDart = fs.readFileSync(
      path.join(repoRoot, 'mobile', 'lib', 'services', 'signaling', 'signaling_client.dart'),
      'utf8',
    );
    if (!winDirectPeer.includes('"direct_notify"') || !winDirectPeer.includes('"direct_notify_ack"') ||
        !mobSigDart.includes("'direct_notify'") || !mobSigDart.includes("'direct_notify_ack'") ||
        !mobSigDart.includes('startDirectPeerListener')) {
      throw new Error('Both Windows and Android SignalingClient must implement NectarLink-style direct_notify + direct_notify_ack + TCP listener');
    }
    const winConnCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.Core', 'Network', 'P2PCoordinator.cs'),
      'utf8',
    );
    if (!winConnCs.includes('loginFreeDirectOnly')) {
      throw new Error('P2PCoordinator must allow Mainland China login-free Direct LAN / Tailscale connections');
    }

    // next-2.10 Touch Smart IME + Mouse Cursor Viewport + Icon-Only Mouse Pad + State Persistence + 4-Tab Hub + Transfer Tuning
    const hostTextFocusCpp = fs.readFileSync(
      path.join(repoRoot, 'native', 'osmium-engine', 'src', 'HostTextFocus.cpp'),
      'utf8',
    );
    if (!hostTextFocusCpp.includes('NotifyPointerClick') || !hostTextFocusCpp.includes('ClassifyUiaEditable') || !hostTextFocusCpp.includes('IDC_IBEAM')) {
      throw new Error('HostTextFocus.cpp must include NotifyPointerClick fast double-probe, ClassifyUiaEditable, and IDC_IBEAM fallback');
    }
    const auxBrowserCs = fs.readFileSync(
      path.join(repoRoot, 'src', 'Osmium.Core', 'Network', 'AuxTransferChannel.FileBrowser.cs'),
      'utf8',
    );
    if (!auxBrowserCs.includes('Math.Clamp(env.Threads, 1, MaxTransferThreads)')) {
      throw new Error('AuxTransferChannel.FileBrowser.cs must honor client-requested multi-thread count up to MaxTransferThreads');
    }
    const winNotifyPage = path.join(repoRoot, 'src', 'Osmium.App', 'Views', 'NotificationsPage.xaml');
    const mobNotifyTab = path.join(repoRoot, 'mobile', 'lib', 'ui', 'notifications', 'notifications_tab.dart');
    if (!fs.existsSync(winNotifyPage) || !fs.existsSync(mobNotifyTab)) {
      throw new Error('Missing dedicated NotificationsPage.xaml (Windows) or notifications_tab.dart (Android)');
    }
    const mobHomeShell = fs.readFileSync(
      path.join(repoRoot, 'mobile', 'lib', 'ui', 'shell', 'home_shell.dart'),
      'utf8',
    );
    if (!mobHomeShell.includes("'设备连接'") || !mobHomeShell.includes("'跨设备通知'") || !mobHomeShell.includes("'快速启动'") || !mobHomeShell.includes("'设置'")) {
      throw new Error('Android HomeShell must expose the 4 core tabs: 设备连接 / 跨设备通知 / 快速启动 / 设置');
    }

    // next-2.11 DirectPeer round-1 isolation, fast takeover & zero-server same-account discovery invariants
    if (!mobileCtrlDart.includes('if (!isDirectSignaling)') || !mobileCtrlDart.includes('directSessionClosedStream')) {
      throw new Error('Mobile RemoteSessionController must isolate DirectPeer sessions from cloud signaling stateStream drops');
    }
    if (!winConnCs.includes('IsCloudReadyForRequests') || !winConnCs.includes('bool reqSent = await _signaling.SendConnectRequestAsync')) {
      throw new Error('Windows P2PCoordinator must check IsCloudReadyForRequests and SendConnectRequestAsync boolean return');
    }
    if (!hostSessCs.includes('Osmium_StopHostSessionEx(handle, 1)') || !engineCpp.includes('Osmium_StopHostSessionEx')) {
      throw new Error('Windows Host takeover must use fast Osmium_StopHostSessionEx(handle, 1) to avoid 21s MttVDD teardown timeout');
    }
    if (!winDirectPeer.includes('DiscoverDirectSameAccountPeersAsync') || !mobSigDart.includes('discoverDirectSameAccountPeers')) {
      throw new Error('Both Windows and Android SignalingClient must support zero-server mutual HMAC DirectPeer same-account discovery');
    }

    console.log('[PASS] Osmium IDD, Virtual Display, next-2.8, next-2.9, next-2.10 & next-2.11 invariants verified');
  }
}

// Minimal zero-dependency RFC6455 WebSocket client for testing selfhost-signaling-server.mjs
class MiniWsClient {
  constructor(socket) {
    this.socket = socket;
    this.buffer = Buffer.alloc(0);
    this.messages = [];
    this.waiters = [];
    this.closed = false;

    socket.on('data', (chunk) => {
      this.buffer = Buffer.concat([this.buffer, chunk]);
      this._drainFrames();
    });
    socket.on('close', () => {
      this.closed = true;
      for (const w of this.waiters.splice(0)) {
        w.reject(new Error('WebSocket closed'));
      }
    });
  }

  static connect(urlStr) {
    const u = new URL(urlStr);
    const port = Number(u.port || 80);
    const host = u.hostname;
    const reqPath = (u.pathname || '/') + (u.search || '');
    const key = crypto.randomBytes(16).toString('base64');

    return new Promise((resolve, reject) => {
      const sock = net.createConnection({ host, port }, () => {
        sock.write(
          `GET ${reqPath} HTTP/1.1\r\n` +
          `Host: ${host}:${port}\r\n` +
          `Upgrade: websocket\r\n` +
          `Connection: Upgrade\r\n` +
          `Sec-WebSocket-Key: ${key}\r\n` +
          `Sec-WebSocket-Version: 13\r\n\r\n`,
        );
      });
      sock.once('error', reject);

      let headerBuf = Buffer.alloc(0);
      const onData = (chunk) => {
        headerBuf = Buffer.concat([headerBuf, chunk]);
        const idx = headerBuf.indexOf('\r\n\r\n');
        if (idx === -1) return;
        sock.removeListener('data', onData);
        const statusLine = headerBuf.subarray(0, idx).toString('utf8').split('\r\n')[0];
        if (!statusLine.includes('101')) {
          sock.destroy();
          reject(new Error(`Unexpected WS handshake response: ${statusLine}`));
          return;
        }
        const client = new MiniWsClient(sock);
        const leftover = headerBuf.subarray(idx + 4);
        if (leftover.length > 0) {
          client.buffer = Buffer.concat([client.buffer, leftover]);
          client._drainFrames();
        }
        resolve(client);
      };
      sock.on('data', onData);
    });
  }

  _drainFrames() {
    while (this.buffer.length >= 2) {
      const b0 = this.buffer[0];
      const b1 = this.buffer[1];
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let len = b1 & 0x7f;
      let offset = 2;
      if (len === 126) {
        if (this.buffer.length < 4) return;
        len = this.buffer.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (this.buffer.length < 10) return;
        len = Number(this.buffer.readBigUInt64BE(2));
        offset = 10;
      }
      const maskLen = masked ? 4 : 0;
      if (this.buffer.length < offset + maskLen + len) return;
      let payload = Buffer.from(this.buffer.subarray(offset + maskLen, offset + maskLen + len));
      if (masked) {
        const mask = this.buffer.subarray(offset, offset + 4);
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
      }
      this.buffer = this.buffer.subarray(offset + maskLen + len);

      if (opcode === 0x8) {
        this.socket.end();
        return;
      }
      if (opcode === 0x9) {
        this._sendFrame(0x0a, payload);
        continue;
      }
      const item = opcode === 0x1
        ? { isBinary: false, json: JSON.parse(payload.toString('utf8')) }
        : { isBinary: true, bytes: payload };
      const idx = this.waiters.findIndex((w) => w.predicate(item));
      if (idx >= 0) {
        const [w] = this.waiters.splice(idx, 1);
        clearTimeout(w.timer);
        w.resolve(item);
      } else {
        this.messages.push(item);
      }
    }
  }

  _sendFrame(opcode, payloadBuf) {
    const mask = crypto.randomBytes(4);
    const len = payloadBuf.length;
    let hdr;
    if (len < 126) {
      hdr = Buffer.alloc(6);
      hdr[0] = 0x80 | opcode;
      hdr[1] = 0x80 | len;
      mask.copy(hdr, 2);
    } else {
      hdr = Buffer.alloc(8);
      hdr[0] = 0x80 | opcode;
      hdr[1] = 0x80 | 126;
      hdr.writeUInt16BE(len, 2);
      mask.copy(hdr, 4);
    }
    const maskedPayload = Buffer.alloc(len);
    for (let i = 0; i < len; i++) maskedPayload[i] = payloadBuf[i] ^ mask[i & 3];
    this.socket.write(Buffer.concat([hdr, maskedPayload]));
  }

  sendJson(obj) {
    this._sendFrame(0x01, Buffer.from(JSON.stringify(obj), 'utf8'));
  }

  sendBinary(buf) {
    this._sendFrame(0x02, buf);
  }

  nextMatch(predicate, timeoutMs = 4000) {
    const existingIdx = this.messages.findIndex(predicate);
    if (existingIdx >= 0) {
      return Promise.resolve(this.messages.splice(existingIdx, 1)[0]);
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const i = this.waiters.findIndex((w) => w.resolve === resolve);
        if (i >= 0) this.waiters.splice(i, 1);
        reject(new Error('Timed out waiting for WebSocket frame'));
      }, timeoutMs);
      this.waiters.push({ predicate, resolve, reject, timer });
    });
  }

  close() {
    try {
      this.socket.destroy();
    } catch {}
  }
}

async function runSignalingAndRelayEndToEndTest() {
  const serverScript = path.join(repoRoot, 'scripts', 'selfhost-signaling-server.mjs');
  const child = spawn(
    process.execPath,
    [
      serverScript,
      '--host', '127.0.0.1',
      '--port', '0',
      '--stun-host', 'stun.cn.example.com',
      '--stun-port', '3478',
    ],
    {
      stdio: ['ignore', 'pipe', 'pipe'],
    },
  );

  let port = 0;
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Signaling server startup timeout')), 5000);
    let output = '';
    child.stdout.on('data', (chunk) => {
      output += chunk.toString('utf8');
      const m = output.match(/127\.0\.0\.1:(\d+)/);
      if (m) {
        port = Number(m[1]);
        clearTimeout(timer);
        resolve();
      }
    });
    child.once('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`Signaling server exited early (${code}): ${output}`));
    });
  });

  let hostWs;
  let clientWs;
  let hostRelayWs;
  let clientRelayWs;
  try {
    const baseUrl = `ws://127.0.0.1:${port}`;
    hostWs = await MiniWsClient.connect(baseUrl);
    clientWs = await MiniWsClient.connect(baseUrl);

    // 1. Unauthenticated Mainland self-hosted registration (no cloud ltoken required)
    hostWs.sendJson({
      type: 'register',
      deviceId: '123456789',
      deviceSecret: 'host_secret_1234567890abcdef',
      deviceName: 'Windows-4Screen-Host',
      allowRemote: true,
      clientVersion: '1.3.0',
      osVersion: 'Windows 11',
      ltoken: '',
    });
    clientWs.sendJson({
      type: 'register',
      deviceId: '987654321',
      deviceSecret: 'client_secret_1234567890abcdef',
      deviceName: 'Android-Controller',
      allowRemote: false,
      clientVersion: '1.3.0',
      osVersion: 'Android',
      ltoken: '',
    });

    const hostReg = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'registered')).json;
    const clientReg = (await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'registered')).json;
    if (hostReg.stunHost !== 'stun.cn.example.com' || clientReg.stunPort !== 3478) {
      throw new Error('Custom STUN host/port not advertised by self-hosted signaling server');
    }

    // 2. Connect request -> challenge -> auth -> version -> bridge_candidates -> bridge_ready
    const sid = 'A1B2C3D4E5F60718293A4B5C6D7E8F90';
    clientWs.sendJson({
      type: 'connect_request',
      sessionId: sid,
      targetDeviceId: '123456789',
      clientPublicKey: 'PUBKEY_CLIENT_BASE64',
      enableEncryption: true,
      ltoken: '',
      sameAccountConnect: false,
      viewOnly: false,
    });

    const hostIncoming = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'connect_request')).json;
    if (hostIncoming.sessionId !== sid) throw new Error('Host did not receive connect_request');

    hostWs.sendJson({
      type: 'connect_challenge',
      sessionId: sid,
      targetDeviceId: '987654321',
      hostName: 'Windows-4Screen-Host',
      hostPublicKey: 'PUBKEY_HOST_BASE64',
      hostChallengeNonce: 'NONCE_BASE64',
      enableEncryption: true,
    });
    await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'connect_challenge');

    clientWs.sendJson({
      type: 'connect_auth',
      sessionId: sid,
      targetDeviceId: '123456789',
      authTag: 'HMAC_AUTH_TAG_BASE64',
    });
    await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'connect_auth');

    hostWs.sendJson({
      type: 'connect_auth_verified',
      sessionId: sid,
      targetDeviceId: '987654321',
    });
    await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'connect_auth_verified');

    // Version negotiation (exact wire type sent by Windows & Android clients)
    hostWs.sendJson({ type: 'session_version_report', sessionId: sid, version: '1.3.0' });
    clientWs.sendJson({ type: 'session_version_report', sessionId: sid, version: '1.3.0' });
    const verHost = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'version_check_result')).json;
    const verClient = (await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'version_check_result')).json;
    if (!verHost.compatible || !verClient.compatible) {
      throw new Error('Version negotiation failed on self-hosted signaling server');
    }

    // Candidate exchange (with Tailscale ts4 + WebRTC SDP offer/answer passthrough check)
    hostWs.sendJson({
      type: 'bridge_candidates',
      sessionId: sid,
      transportCaps: ['kcp-v1', 'audio-sep-v2'],
      candidates: [{ ip: '100.88.10.1', port: 51000, type: 'ts4' }],
      audioCandidates: [],
    });
    clientWs.sendJson({
      type: 'bridge_candidates',
      sessionId: sid,
      transportCaps: ['kcp-v1', 'audio-sep-v2'],
      candidates: [{ ip: '100.88.10.2', port: 52000, type: 'ts4' }],
      audioCandidates: [],
    });

    const hostBridge = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'bridge_ready')).json;
    const clientBridge = (await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'bridge_ready')).json;
    if (!hostBridge.relayToken || hostBridge.relayToken !== clientBridge.relayToken) {
      throw new Error('Relay token mismatch in bridge_ready');
    }

    // WebRTC TURN SDP signaling passthrough check
    clientWs.sendJson({
      type: 'webrtc_offer',
      sessionId: sid,
      targetDeviceId: '123456789',
      sdp: 'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n',
    });
    const offerAtHost = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'webrtc_offer')).json;
    if (!offerAtHost.sdp.startsWith('v=0')) {
      throw new Error('webrtc_offer SDP was not forwarded to host');
    }

    // 3. Connect both peers to /relay and verify binary frame forwarding
    const token = encodeURIComponent(clientBridge.relayToken);
    hostRelayWs = await MiniWsClient.connect(
      `${baseUrl}/relay?sessionId=${sid}&role=host&token=${token}&flow=1`,
    );
    clientRelayWs = await MiniWsClient.connect(
      `${baseUrl}/relay?sessionId=${sid}&role=client&token=${token}&flow=1`,
    );

    await hostRelayWs.nextMatch((m) => !m.isBinary && m.json.type === 'relay_peer_ready');
    await clientRelayWs.nextMatch((m) => !m.isBinary && m.json.type === 'relay_peer_ready');

    const samplePayload = Buffer.from([0x04, 0x00, 0xde, 0xad, 0xbe, 0xef, 0x42, 0x99]);
    hostRelayWs.sendBinary(samplePayload);
    const relayedToClient = await clientRelayWs.nextMatch((m) => m.isBinary);
    if (!relayedToClient.bytes.equals(samplePayload)) {
      throw new Error('Binary media batch corrupted across /relay');
    }
    clientRelayWs.sendJson({ type: 'relay_ack', bytes: relayedToClient.bytes.length });

    // 3b. Dedicated notify_push -> notify_ack E2E verification over self-hosted signaling
    clientWs.sendJson({
      type: 'notify_push',
      requestId: 'ntf_e2e_1',
      targetDeviceId: '123456789',
      senderDeviceId: '987654321',
      senderDeviceName: 'Android-Controller',
      payloadJson: JSON.stringify({
        app: '微信',
        title: '验证码',
        body: '您的验证码是 849201',
        srcName: 'Android-Controller',
        kind: 'notification',
      }),
    });
    const pushedAtHost = (await hostWs.nextMatch((m) => !m.isBinary && m.json.type === 'notify_push')).json;
    if (pushedAtHost.requestId !== 'ntf_e2e_1' || !String(pushedAtHost.payloadJson || '').includes('849201')) {
      throw new Error('notify_push was not forwarded cleanly to host');
    }
    hostWs.sendJson({
      type: 'notify_ack',
      requestId: 'ntf_e2e_1',
      requesterDeviceId: '987654321',
      delivered: true,
      reason: 'DELIVERED',
    });
    const ackAtClient = (await clientWs.nextMatch((m) => !m.isBinary && m.json.type === 'notify_ack')).json;
    if (ackAtClient.requestId !== 'ntf_e2e_1' || ackAtClient.delivered !== true) {
      throw new Error('notify_ack was not routed back to sender');
    }

    console.log('[PASS] Self-hosted Signaling + WebRTC SDP passthrough + notify_push/ack + /relay binary forwarding E2E');
  } finally {
    hostRelayWs?.close();
    clientRelayWs?.close();
    hostWs?.close();
    clientWs?.close();
    child.kill();
  }
}

async function main() {
  const mode = (process.argv[2] || 'all').trim().toLowerCase();
  const validModes = new Set([
    'all',
    'configuration',
    'tailscale',
    'diagnostics',
    'signaling-relay',
    'virtual-display',
  ]);
  if (!validModes.has(mode)) {
    console.error(`Unknown mode '${mode}'. Expected one of: ${[...validModes].join(', ')}`);
    process.exit(2);
  }

  if (mode === 'all' || mode === 'configuration') {
    runManagedVerify('configuration');
    verifyCrossPlatformSourceInvariants('configuration');
    console.log('configuration verification passed');
  }
  if (mode === 'all' || mode === 'tailscale') {
    runManagedVerify('tailscale');
    verifyCrossPlatformSourceInvariants('tailscale');
    runNativeVerify('tailscale');
    console.log('tailscale verification passed');
  }
  if (mode === 'all' || mode === 'diagnostics') {
    runManagedVerify('diagnostics');
    console.log('diagnostics verification passed');
  }
  if (mode === 'all' || mode === 'virtual-display') {
    runManagedVerify('virtual-display');
    runNativeVerify('virtual-display');
    verifyCrossPlatformSourceInvariants('virtual-display');
    console.log('virtual-display verification passed');
  }
  if (mode === 'all' || mode === 'signaling-relay') {
    await runSignalingAndRelayEndToEndTest();
    console.log('signaling-relay verification passed');
  }

  console.log(`NETWORK VERIFY OK (${mode})`);
}

main().catch((err) => {
  console.error('[FAIL]', err?.stack || err?.message || err);
  process.exit(1);
});
