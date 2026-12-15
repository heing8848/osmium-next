using System.Net;
using System.Net.Sockets;
using Osmium.Core.Models;
using Osmium.Core.Network;

var window = new RelaySendWindow();
int initial = window.Available;
window.Sent(initial);
Check(window.Available == 0 && window.InFlight == initial);
Check(!window.Acknowledge(initial + 1, 100));
Check(window.Acknowledge(1024, 100));
Check(!window.Acknowledge(1024, 150));
Check(window.Available == 1024);
Check(window.Acknowledge(initial / 2, 1100));
Check(window.Available == 0);
Check(window.Acknowledge(initial, 1200));
Check(window.Available == 48 * 1024 && window.InFlight == 0);

using var listener = new TcpListener(IPAddress.Loopback, 0);
listener.Start();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
using var socket = await StaggeredTcpConnect.ConnectAsync(
    [IPAddress.Parse("127.0.0.2"), IPAddress.Loopback], ((IPEndPoint)listener.LocalEndpoint).Port,
    () => new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp), timeout.Token);
Check(((IPEndPoint)socket.RemoteEndPoint!).Address.Equals(IPAddress.Loopback));
Console.WriteLine("Relay send window and connection fallback passed.");

// next-2.21: Strict fullscreen top-edge bar reveal policy (no false pops on window tabs/buttons!)
Check(RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 1, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 2, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 6, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: true, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: true, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
    cursorScreenY: 4, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false));
Check(!RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
    cursorScreenY: 1, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false));

// next-2.21: Desktop (2D) & 3D mouse sensitivity clamping, scaling, and trap-free edge escape
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(double.NaN) - 1.0) < 1e-6);
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(0.01) - 0.2) < 1e-6);
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(9.9) - 3.0) < 1e-6);
Check(!RemoteSessionInputPolicy.IsDesktopScalingActive(1.0));
Check(RemoteSessionInputPolicy.IsDesktopScalingActive(1.5));
Check(RemoteSessionInputPolicy.IsDesktopScalingActive(0.5));

var (s3x, s3y) = RemoteSessionInputPolicy.ScaleRelative3DDelta(10.0, -4.0, 1.75);
Check(Math.Abs(s3x - 17.5) < 1e-6 && Math.Abs(s3y - (-7.0)) < 1e-6);

var mvIn = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.5f, 0.5f, 100.0, -50.0, 2.0, 2000.0, 1000.0);
Check(Math.Abs(mvIn.NormX - 0.6f) < 1e-5f && Math.Abs(mvIn.NormY - 0.4f) < 1e-5f && !mvIn.EscapedAnyEdge);

var mvTop = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.5f, 0.01f, 0.0, -40.0, 1.5, 2000.0, 1000.0);
Check(mvTop.NormY == 0f && mvTop.EscapedTop && mvTop.EscapedAnyEdge);

var mvRight = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.99f, 0.5f, 60.0, 0.0, 0.5, 2000.0, 1000.0);
Check(mvRight.NormX == 1f && mvRight.EscapedRight && mvRight.EscapedAnyEdge);

Console.WriteLine("Fullscreen top-edge reveal policy and 2D/3D mouse sensitivity scaling passed.");

// next-2.30: Desktop mouse click/long-press/drag state machine invariants (never synthesize double-click or drop drag)
{
    // 1) Fresh click when unheld emits strictly 1 DOWN, zero synthetic UP
    var fresh = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: false, isFreshPointerPressed: true, elapsedSinceLastDownMs: 0);
    Check(!fresh.EmitSyntheticUpFirst && fresh.EmitDown);

    // 2) Duplicate PointerMoved(LeftButtonPressed) while already held MUST NEVER emit UP + DOWN (double-click!)
    var dupMove = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: false, elapsedSinceLastDownMs: 12);
    Check(!dupMove.EmitSyntheticUpFirst && !dupMove.EmitDown);

    // 3) Duplicate PointerPressed inside Windows 500ms double-click window MUST NEVER emit UP + DOWN
    var dupFastPress = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: true, elapsedSinceLastDownMs: 120);
    Check(!dupFastPress.EmitSyntheticUpFirst && !dupFastPress.EmitDown);

    // 4) Genuine orphaned stale bit recovery ONLY allowed on fresh PointerPressed after >= 550ms
    var staleRecover = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: true, elapsedSinceLastDownMs: 600);
    Check(staleRecover.EmitSyntheticUpFirst && staleRecover.EmitDown);

    // 5) Touch/Pen dragging reports IsLeftButtonPressed=false while IsInContact=true -> MUST NOT drop drag!
    long[] downTicks = [0, 1000, 0, 0, 0, 0];
    int touchDragRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Touch,
        pointerId: 7, activePointerId: 7, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(touchDragRel == 0);

    int penDragRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Pen,
        pointerId: 8, activePointerId: 8, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(penDragRel == 0);

    int touchLiftRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Touch,
        pointerId: 7, activePointerId: 7, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(touchLiftRel == 1);

    // 6) Secondary/hover/palm pointer during active mouse drag MUST NOT drop drag!
    int secondaryPtrRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 99, activePointerId: 1, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(secondaryPtrRel == 0);

    // 7) Mouse drag with stale XAML IsLeftButtonPressed=false while physical Win32 LMB is still down -> MUST NOT drop!
    int staleXamlWhilePhysDown = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 1, nowMs: 1200, lastDownTickMs: downTicks);
    Check(staleXamlWhilePhysDown == 0);

    // 8) Mouse move within 40ms grace window after press -> MUST NOT prematurely release!
    int graceRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1020, lastDownTickMs: downTicks);
    Check(graceRel == 0);

    // 9) Mouse genuinely released (both XAML and Win32 physical up, past grace window) -> releases cleanly!
    int realMouseUpRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1060, lastDownTickMs: downTicks);
    Check(realMouseUpRel == 1);

    // 10) PointerCaptureLost during mouse drag while physical button still held -> MUST keep drag alive!
    int capLostStillDown = RemoteSessionInputPolicy.ComputeButtonsToReleaseOnCaptureLost(
        heldMask: 1, isCursorCaptured: false, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, win32PhysicalHeldMask: 1);
    Check(capLostStillDown == 0);

    // 11) PointerCaptureLost after physical release -> releases cleanly!
    int capLostPhysUp = RemoteSessionInputPolicy.ComputeButtonsToReleaseOnCaptureLost(
        heldMask: 1, isCursorCaptured: false, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, win32PhysicalHeldMask: 0);
    Check(capLostPhysUp == 1);

    // 12) Left-handed (SM_SWAPBUTTON) mapping
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(1, buttonsSwapped: true, isCursorCaptured: false) == 3);
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(3, buttonsSwapped: true, isCursorCaptured: false) == 1);
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(1, buttonsSwapped: true, isCursorCaptured: true) == 1);
    Check(RemoteSessionInputPolicy.MapLogicalButtonToVirtualKey(1, buttonsSwapped: true) == 0x02);
    Check(RemoteSessionInputPolicy.MapLogicalButtonToVirtualKey(3, buttonsSwapped: true) == 0x01);
}
Console.WriteLine("next-2.30 desktop click/drag/capture-loss state machine policy passed.");

// next-2.31: RemoteSessionInputPolicy PIN/Password selection across Lock Screen / Boot / CredUI / UAC
{
    var rLockPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "lock_screen", screenLocked: true, lockScreenPrefersPin: true);
    Check(rLockPin.Secret == "123456" && rLockPin.UsedPin);

    var rLockPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "lock_screen", screenLocked: true, lockScreenPrefersPin: false);
    Check(rLockPwd.Secret == "MyComplexPassword!" && !rLockPwd.UsedPin);

    var rCredUi = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "credential_ui", screenLocked: false, lockScreenPrefersPin: false);
    Check(rCredUi.Secret == "123456" && rCredUi.UsedPin);

    var rUacPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "uac", screenLocked: false, lockScreenPrefersPin: true);
    Check(rUacPin.Secret == "123456" && rUacPin.UsedPin);

    var rUacPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "uac", screenLocked: false, lockScreenPrefersPin: false);
    Check(rUacPwd.Secret == "MyComplexPassword!" && !rUacPwd.UsedPin);

    var rFallbackPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "OnlyPassword", null, "lock_screen", screenLocked: true, lockScreenPrefersPin: true);
    Check(rFallbackPwd.Secret == "OnlyPassword" && !rFallbackPwd.UsedPin);

    var rFallbackPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        null, "998877", "lock_screen", screenLocked: true, lockScreenPrefersPin: false);
    Check(rFallbackPin.Secret == "998877" && rFallbackPin.UsedPin);
}
Console.WriteLine("next-2.31 Hello Face/PIN credential selection policy tests passed.");

// next-2.32: PCP (RFC 6887) + NAT-PMP (RFC 6886) wire codec & FastP2P Direct Bulk TCP E2EE loopback transfer
{
    // 1) PCP RFC 6887 request + simulated gateway reply round-trip
    byte[] pcpNonce = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC];
    byte[] pcpReq = PcpNatPmpCodec.BuildPcpMapRequest(
        System.Net.IPAddress.Parse("192.168.1.42"), 52000, 52000, isTcp: true, lifetimeSeconds: 3600, pcpNonce);
    Check(pcpReq.Length == 60 && pcpReq[0] == 2 && pcpReq[1] == 1 && pcpReq[36] == 6);

    byte[] pcpResp = (byte[])pcpReq.Clone();
    pcpResp[1] = 0x81; // MAP response
    pcpResp[3] = 0;    // SUCCESS
    pcpResp[42] = 0xCB; pcpResp[43] = 0x21; // external port 52001
    pcpResp[54] = 0xFF; pcpResp[55] = 0xFF;
    pcpResp[56] = 203; pcpResp[57] = 0; pcpResp[58] = 113; pcpResp[59] = 45; // 203.0.113.45
    Check(PcpNatPmpCodec.TryParsePcpMapResponse(
        pcpResp, pcpNonce, isTcp: true, 52000, out var extIp, out int extPort, out uint life));
    Check(extIp.ToString() == "203.0.113.45" && extPort == 52001 && life == 3600);

    // Reject tampered nonce or wrong protocol
    byte[] badNonce = (byte[])pcpNonce.Clone();
    badNonce[0] ^= 0xFF;
    Check(!PcpNatPmpCodec.TryParsePcpMapResponse(pcpResp, badNonce, isTcp: true, 52000, out _, out _, out _));
    Check(!PcpNatPmpCodec.TryParsePcpMapResponse(pcpResp, pcpNonce, isTcp: false, 52000, out _, out _, out _));

    // 2) NAT-PMP RFC 6886 external address + UDP/TCP mapping round-trip
    byte[] pmpAddrReq = PcpNatPmpCodec.BuildNatPmpPublicAddressRequest();
    Check(pmpAddrReq.Length == 2 && pmpAddrReq[0] == 0 && pmpAddrReq[1] == 0);
    byte[] pmpAddrResp = [0, 0x80, 0, 0, 0, 0, 0, 10, 198, 51, 100, 77];
    Check(PcpNatPmpCodec.TryParseNatPmpPublicAddressResponse(pmpAddrResp, out var pmpIp) &&
          pmpIp.ToString() == "198.51.100.77");

    byte[] pmpMapReq = PcpNatPmpCodec.BuildNatPmpMapRequest(52000, 52000, isTcp: false, lifetimeSeconds: 1800);
    Check(pmpMapReq.Length == 12 && pmpMapReq[1] == 1);
    byte[] pmpMapResp = [0, 0x81, 0, 0, 0, 0, 0, 10, 0xCB, 0x20, 0xCB, 0x22, 0, 0, 0x07, 0x08];
    Check(PcpNatPmpCodec.TryParseNatPmpMapResponse(pmpMapResp, isTcp: false, 52000, out int pmpPort, out uint pmpLife) &&
          pmpPort == 52002 && pmpLife == 1800);

    // 3) RFC 8439 ChaCha20 deterministic self-check + cross-platform vector pin
    byte[] fixedKey = Enumerable.Range(0, 32).Select(i => (byte)i).ToArray();
    byte[] fixedNonce = [0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x4A, 0x00, 0x00, 0x00, 0x00];
    byte[] zeros64 = new byte[64];
    byte[] ks64 = new byte[64];
    AuxBulkTcpCrypto.ChaCha20Xor(fixedKey, fixedNonce, 1u, zeros64, ks64);
    // RFC 8439 Section 2.3.2 block keystream first 8 bytes: 10 f1 e7 e4 d1 3b 59 15
    Check(ks64[0] == 0x10 && ks64[1] == 0xF1 && ks64[2] == 0xE7 && ks64[3] == 0xE4 &&
          ks64[4] == 0xD1 && ks64[5] == 0x3B && ks64[6] == 0x59 && ks64[7] == 0x15);
    byte[] roundtrip = new byte[64];
    AuxBulkTcpCrypto.ChaCha20Xor(fixedKey, fixedNonce, 1u, ks64, roundtrip);
    Check(roundtrip.All(b => b == 0));

    // 4) Mutual authenticated OSM-BTCP1 Hello check + tamper rejection
    byte[] helloO = AuxBulkTcpCrypto.BuildHello(fixedKey, AuxBulkTcpCrypto.RoleOfferer, "0123456789abcdef");
    Check(AuxBulkTcpCrypto.VerifyHello(helloO, fixedKey, AuxBulkTcpCrypto.RoleOfferer, "0123456789abcdef"));
    Check(!AuxBulkTcpCrypto.VerifyHello(helloO, fixedKey, AuxBulkTcpCrypto.RoleAccepter, "0123456789abcdef"));
    byte[] tamperedHello = (byte[])helloO.Clone();
    tamperedHello[40] ^= 0x01;
    Check(!AuxBulkTcpCrypto.VerifyHello(tamperedHello, fixedKey, AuxBulkTcpCrypto.RoleOfferer, "0123456789abcdef"));

    // 5) Real loopback TcpListener <-> TcpClient 1.5MB FastP2P Bulk TCP E2EE transfer + tamper rejection
    var bulkListener = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
    bulkListener.Start();
    int listenPort = ((System.Net.IPEndPoint)bulkListener.LocalEndpoint).Port;
    byte[] payload15Mb = new byte[1536 * 1024];
    new Random(20260232).NextBytes(payload15Mb);
    byte[] expectedSha = System.Security.Cryptography.SHA256.HashData(payload15Mb);
    uint expectedCrc = AuxBulkTcpCrypto.FinalizeCrc32(AuxBulkTcpCrypto.UpdateCrc32(0xFFFFFFFFu, payload15Mb));

    var serverTask = Task.Run(async () =>
    {
        using var srvClient = await bulkListener.AcceptTcpClientAsync();
        using var ns = srvClient.GetStream();
        byte[] rxHello = new byte[AuxBulkTcpCrypto.HelloPacketSize];
        Check(await AuxBulkTcpCrypto.SecureFrameStream.ReadExactOrEofAsync(ns, rxHello, CancellationToken.None));
        Check(AuxBulkTcpCrypto.VerifyHello(rxHello, fixedKey, AuxBulkTcpCrypto.RoleOfferer, "feedface00112233"));
        await ns.WriteAsync(AuxBulkTcpCrypto.BuildHello(fixedKey, AuxBulkTcpCrypto.RoleAccepter, "feedface00112233"));

        using var sec = new AuxBulkTcpCrypto.SecureFrameStream(ns, fixedKey, isOfferer: false);
        using var ms = new MemoryStream(payload15Mb.Length);
        uint crc = 0xFFFFFFFFu;
        while (true)
        {
            var frame = await sec.ReadFrameAsync(CancellationToken.None);
            Check(frame.HasValue);
            if (frame!.Value.Kind == AuxBulkTcpCrypto.FrameSegData)
            {
                ms.Write(frame.Value.Body);
                crc = AuxBulkTcpCrypto.UpdateCrc32(crc, frame.Value.Body);
            }
            else if (frame.Value.Kind == AuxBulkTcpCrypto.FrameSegEnd)
            {
                uint wireCrc = System.Buffers.Binary.BinaryPrimitives.ReadUInt32LittleEndian(frame.Value.Body);
                Check(wireCrc == expectedCrc && AuxBulkTcpCrypto.FinalizeCrc32(crc) == expectedCrc);
                await sec.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegAck, new byte[] { 1 }, CancellationToken.None);
                break;
            }
        }
        byte[] gotSha = System.Security.Cryptography.SHA256.HashData(ms.ToArray());
        Check(gotSha.SequenceEqual(expectedSha));
    });

    using (var cli = new System.Net.Sockets.TcpClient())
    {
        await cli.ConnectAsync(System.Net.IPAddress.Loopback, listenPort);
        using var ns = cli.GetStream();
        await ns.WriteAsync(AuxBulkTcpCrypto.BuildHello(fixedKey, AuxBulkTcpCrypto.RoleOfferer, "feedface00112233"));
        byte[] srvHello = new byte[AuxBulkTcpCrypto.HelloPacketSize];
        Check(await AuxBulkTcpCrypto.SecureFrameStream.ReadExactOrEofAsync(ns, srvHello, CancellationToken.None));
        Check(AuxBulkTcpCrypto.VerifyHello(srvHello, fixedKey, AuxBulkTcpCrypto.RoleAccepter, "feedface00112233"));

        using var sec = new AuxBulkTcpCrypto.SecureFrameStream(ns, fixedKey, isOfferer: true);
        int off = 0;
        while (off < payload15Mb.Length)
        {
            int take = Math.Min(AuxBulkTcpCrypto.BulkFramePayloadSize, payload15Mb.Length - off);
            await sec.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegData, payload15Mb.AsMemory(off, take), CancellationToken.None);
            off += take;
        }
        byte[] endBuf = new byte[4];
        System.Buffers.Binary.BinaryPrimitives.WriteUInt32LittleEndian(endBuf, expectedCrc);
        await sec.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegEnd, endBuf, CancellationToken.None);
        var ack = await sec.ReadFrameAsync(CancellationToken.None);
        Check(ack.HasValue && ack.Value.Kind == AuxBulkTcpCrypto.FrameSegAck && ack.Value.Body[0] == 1);
    }
    await serverTask;
    bulkListener.Stop();

    // 6) Verify 1-bit ciphertext tamper throws CryptographicException
    using var tamperBuf = new MemoryStream();
    using (var enc = new AuxBulkTcpCrypto.SecureFrameStream(tamperBuf, fixedKey, isOfferer: true))
    {
        await enc.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegData, new byte[] { 1, 2, 3, 4, 5, 6, 7, 8 }, CancellationToken.None);
    }
    byte[] tamperedWire = tamperBuf.ToArray();
    tamperedWire[14] ^= 0x80; // flip 1 bit in ciphertext
    using var readMs = new MemoryStream(tamperedWire);
    using var dec = new AuxBulkTcpCrypto.SecureFrameStream(readMs, fixedKey, isOfferer: false);
    bool threw = false;
    try { await dec.ReadFrameAsync(CancellationToken.None); }
    catch (System.Security.Cryptography.CryptographicException) { threw = true; }
    Check(threw);
}
Console.WriteLine("next-2.32 PCP/NAT-PMP codec & FastP2P Bulk TCP E2EE loopback transfer tests passed.");

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
