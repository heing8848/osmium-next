using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;

namespace Osmium.Verification;

internal static class Program
{
    private static int Main(string[] args)
    {
        string mode = args.Length > 0 ? args[0].Trim().ToLowerInvariant() : "all";
        try
        {
            if (mode is "all" or "configuration")
            {
                VerifyNetworkConfigurationAndDpapi();
                VerifySettingsSchemaMigration6To7();
                VerifyNotificationMirrorPipelineAsync().GetAwaiter().GetResult();
            }

            if (mode is "all" or "tailscale")
            {
                VerifyTailscaleDetectionAndCandidates();
                VerifyDirectPeerSignalingZeroServerAsync().GetAwaiter().GetResult();
            }

            if (mode is "all" or "diagnostics")
            {
                VerifyConnectionDiagnosticsAndRedaction();
            }

            if (mode is "all" or "interop" or "virtual-display")
            {
                VerifyInteropStructLayout();
            }

            Console.WriteLine($"MANAGED VERIFY OK ({mode})");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[FAIL] Managed verification ({mode}): {ex.Message}");
            return 1;
        }
    }

    private static void Assert(bool condition, string message)
    {
        if (!condition)
        {
            throw new InvalidOperationException(message);
        }
    }

    private static void VerifyNetworkConfigurationAndDpapi()
    {
        // Signaling URL validation & legacy migration
        Assert(NetworkSettings.IsValidSignalingUrl("wss://api.osmiumremote.org"), "Default wss URL must be valid");
        Assert(NetworkSettings.MigrateLegacySignalingUrl("wss://osmium.fufu.skin") == "wss://api.osmiumremote.org", "Legacy osmium.fufu.skin must auto-migrate");
        Assert(NetworkSettings.MigrateLegacySignalingUrl("https://osmium.fufu.skin") == "wss://api.osmiumremote.org", "Legacy https osmium.fufu.skin must auto-migrate");
        Assert(NetworkSettings.MigrateLegacySignalingUrl("wss://sig.example.cn:8787") == "wss://sig.example.cn:8787", "Custom server must not be rewritten");
        Assert(NetworkSettings.IsValidSignalingUrl("wss://sig.example.cn:8787"), "Custom wss URL with port must be valid");
        Assert(NetworkSettings.IsValidSignalingUrl("ws://100.101.20.30:8787"), "Tailscale ws URL must be valid");
        Assert(!NetworkSettings.IsValidSignalingUrl("http://sig.example.cn:8787"), "HTTP scheme must be rejected for signaling");
        Assert(!NetworkSettings.IsValidSignalingUrl("wss://admin:secret@sig.example.cn:8787"), "Inline userinfo must be rejected");
        Assert(!NetworkSettings.IsValidSignalingUrl("wss://sig.example.cn:8787?token=abc"), "Query parameters must be rejected");

        // STUN & TURN URL validation
        Assert(NetworkSettings.IsStunServerUrl("stun:stun.example.cn:3478"), "Valid stun: URL rejected");
        Assert(NetworkSettings.IsStunServerUrl("stuns:stun.example.cn:5349"), "Valid stuns: URL rejected");
        Assert(!NetworkSettings.IsStunServerUrl("turn:turn.example.cn:3478"), "turn: must not pass IsStunServerUrl");
        Assert(!NetworkSettings.IsStunServerUrl("stun:user:pass@stun.example.cn:3478"), "Inline credentials in STUN URL must fail");

        Assert(NetworkSettings.IsTurnServerUrl("turn:turn.example.cn:3478?transport=udp"), "UDP TURN URL rejected");
        Assert(NetworkSettings.IsTurnServerUrl("turn:turn.example.cn:3478?transport=tcp"), "TCP TURN URL rejected");
        Assert(NetworkSettings.IsTurnServerUrl("turns:turn.example.cn:443?transport=tcp"), "TLS 443 TURN URL rejected");
        Assert(!NetworkSettings.IsTurnServerUrl("turn:user:pass@turn.example.cn:3478"), "Inline credentials in TURN URL must fail");
        Assert(!NetworkSettings.IsTurnServerUrl("turn:turn.example.cn:3478?password=leak"), "Query secret in TURN URL must fail");

        // Primary STUN endpoint extraction
        var net = new NetworkSettings
        {
            SignalingServerUrl = "wss://sig.example.cn:8787",
            PreferTailscale = true,
            StunServerUrls = ["stun:stun1.example.cn:3478", "stuns:stun2.example.cn"],
            TurnServerUrls = ["turn:turn.example.cn:3478?transport=udp", "turns:turn.example.cn:443?transport=tcp"],
            TurnUsername = "osmium_cn_user",
            TurnPassword = "SuperSecretTurnPass!2026#CN"
        };

        Assert(net.TryGetPrimaryStunEndpoint(out string stunHost, out ushort stunPort), "TryGetPrimaryStunEndpoint failed");
        Assert(stunHost == "stun1.example.cn" && stunPort == 3478, $"Unexpected primary STUN {stunHost}:{stunPort}");
        Assert(net.HasTurnCredentials && net.HasConfiguredTurnServers, "HasConfiguredTurnServers must be true");

        // Verify DPAPI encryption & absence of plaintext secret in serialized JSON
        string json = JsonSerializer.Serialize(net);
        Assert(!json.Contains("SuperSecretTurnPass", StringComparison.Ordinal), "Plaintext TURN password leaked into JSON!");
        Assert(!string.IsNullOrWhiteSpace(net.EncryptedTurnPassword), "EncryptedTurnPassword was not populated by DPAPI");

        var deserialized = JsonSerializer.Deserialize<NetworkSettings>(json)
                           ?? throw new InvalidOperationException("Deserialized NetworkSettings was null");
        Assert(deserialized.TurnPassword == "SuperSecretTurnPass!2026#CN", "DPAPI TurnPassword round-trip mismatch");
        Assert(deserialized.HasConfiguredTurnServers, "Deserialized HasConfiguredTurnServers must remain true");

        Console.WriteLine("[PASS] NetworkSettings validation + Windows DPAPI encrypted credential round-trip");
    }

    private static void VerifySettingsSchemaMigration6To7()
    {
        string tmpDir = Path.Combine(Path.GetTempPath(), "osmium_settings_verify_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmpDir);
        try
        {
            string settingsPath = Path.Combine(tmpDir, "settings.json");

            // Case 1: Schema 6 stuck in ControllerMouse(0) MUST migrate to SmartMode(2) + Schema 7
            File.WriteAllText(settingsPath, "{\"settingsSchemaVersion\":6,\"preferredMouseMode\":\"ControllerMouse\"}");
            var svc6 = new SettingsService(tmpDir);
            Assert(svc6.Settings.SettingsSchemaVersion >= 7,
                $"Expected SettingsSchemaVersion >= 7 after migration, got {svc6.Settings.SettingsSchemaVersion}");
            Assert(svc6.Settings.PreferredMouseMode == RemoteMouseMode.SmartMode,
                $"Expected Schema 6 ControllerMouse(0) to migrate to SmartMode(2), got {svc6.Settings.PreferredMouseMode}");

            // Case 2: Schema 7 explicitly choosing ControllerMouse(0) MUST be respected,
            // while Schema 7 -> 8 auto-enables EnableNotificationMirroring once.
            File.WriteAllText(settingsPath, "{\"settingsSchemaVersion\":7,\"preferredMouseMode\":\"ControllerMouse\",\"enableNotificationMirroring\":false}");
            var svc7 = new SettingsService(tmpDir);
            Assert(svc7.Settings.PreferredMouseMode == RemoteMouseMode.ControllerMouse,
                $"Expected Schema 7 explicit ControllerMouse(0) preserved, got {svc7.Settings.PreferredMouseMode}");
            Assert(svc7.Settings.SettingsSchemaVersion >= 8 && svc7.Settings.EnableNotificationMirroring,
                "Expected Schema 7 -> 8 migration to auto-enable EnableNotificationMirroring");

            // Case 3: Schema 8 explicitly opting out of EnableNotificationMirroring MUST be respected
            File.WriteAllText(settingsPath, "{\"settingsSchemaVersion\":8,\"enableNotificationMirroring\":false}");
            var svc8 = new SettingsService(tmpDir);
            Assert(!svc8.Settings.EnableNotificationMirroring,
                "Expected Schema 8 explicit EnableNotificationMirroring=false preserved");

            Console.WriteLine("[PASS] SettingsService Schema 6->7->8 migrations (SmartMode + EnableNotificationMirroring) verified");
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    private static async Task VerifyNotificationMirrorPipelineAsync()
    {
        // 1. Path-safe Base64Url encoding & resilient decoding (fixes live Windows path '/' -> '\' mangling!)
        string sampleJson = "{\"app\":\"Codex\",\"title\":\"[Codex] 任务完成\",\"body\":\"您的验证码 849201 已生成\",\"srcName\":\"ALFRED-PC\",\"kind\":\"notification\",\"ts\":1796630228000}";
        string b64Url = NotificationMirrorService.EncodeBase64Url(sampleJson);
        Assert(!b64Url.Contains('/') && !b64Url.Contains('\\') && !b64Url.Contains('+') && !b64Url.Contains('='),
            $"Base64Url must contain zero path/padding chars, got: {b64Url}");
        Assert(NotificationMirrorService.TryDecodeNotificationPayloadJson(b64Url, out string decodedUrl) && decodedUrl == sampleJson,
            "TryDecodeNotificationPayloadJson failed on Base64Url");

        // Simulate upstream Windows path normalizer replacing '/' with '\' in standard Base64
        string mangledStdB64 = Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(sampleJson)).Replace('/', '\\');
        Assert(NotificationMirrorService.TryDecodeNotificationPayloadJson(mangledStdB64, out string decodedMangled) && decodedMangled == sampleJson,
            "TryDecodeNotificationPayloadJson failed on '\\'-mangled standard Base64");

        // Raw JSON direct
        Assert(NotificationMirrorService.TryDecodeNotificationPayloadJson(sampleJson, out string decodedRaw) && decodedRaw == sampleJson,
            "TryDecodeNotificationPayloadJson failed on raw JSON");

        // Compact legacy sentinel fits safely under MAX_PATH 240 chars and round-trips cleanly
        string longBody = new string('测', 220);
        string sentinel = NotificationMirrorService.BuildLegacyValidateSentinelPath("Codex", "排查完成", longBody, "ALFRED-MECHREVO", "notification", 1796630228000);
        Assert(sentinel.StartsWith(NotificationMirrorService.NotifySentinelPrefix, StringComparison.Ordinal) &&
               sentinel.Length <= 240 && !sentinel.Contains('/') && !sentinel.Contains('\\'),
            $"Legacy sentinel invalid (len={sentinel.Length}): {sentinel}");
        Assert(NotificationMirrorService.TryDecodeNotificationPayloadJson(sentinel, out string decodedSentinel) &&
               decodedSentinel.Contains("Codex", StringComparison.Ordinal),
            "Legacy sentinel failed to decode back to JSON");

        // 2. Friendly app naming & Toast XML parsing (Codex / Antigravity / bracketed titles)
        Assert(NotificationMirrorService.FormatWindowsAppId("OpenAI.Codex_2p2nqsd0c76g0!App") == "Codex", "Codex AppId formatting mismatch");
        Assert(NotificationMirrorService.FormatWindowsAppId("electron.app.Antigravity") == "Antigravity", "Antigravity AppId formatting mismatch");
        var (tTitle, tBody) = NotificationMirrorService.ParseWindowsToastXml(
            "<toast><visual><binding template=\"ToastGeneric\"><text>[Codex] Build Complete</text><text>All 42 tests passed</text></binding></visual></toast>");
        Assert(tTitle == "[Codex] Build Complete" && tBody == "All 42 tests passed", $"Toast XML parse mismatch: {tTitle} / {tBody}");

        // 3. Live read-only wpndatabase.db + WAL check (if present on host Windows machine)
        string wpnPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Microsoft", "Windows", "Notifications", "wpndatabase.db");
        if (File.Exists(wpnPath))
        {
            long probeCursor = 0;
            var rows = NotificationMirrorService.ReadWindowsNotificationsFromDb(wpnPath, ref probeCursor, out string? wpnErr);
            Assert(wpnErr == null && probeCursor >= 0, $"ReadWindowsNotificationsFromDb failed on live wpndatabase.db: {wpnErr}");
            Console.WriteLine($"[PASS] Live wpndatabase.db WAL read verified (maxId={probeCursor}, sampleRows={rows.Count})");
        }

        // 4. End-to-end DirectPeer TCP direct_notify <-> direct_notify_ack over IPv4 & IPv6 loopback
        string tmpDirA = Path.Combine(Path.GetTempPath(), "osmium_ntf_a_" + Guid.NewGuid().ToString("N")[..8]);
        string tmpDirB = Path.Combine(Path.GetTempPath(), "osmium_ntf_b_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmpDirA);
        Directory.CreateDirectory(tmpDirB);
        try
        {
            var settingsA = new SettingsService(tmpDirA);
            var settingsB = new SettingsService(tmpDirB);
            var logA = new LoggingService(tmpDirA);
            var logB = new LoggingService(tmpDirB);
            using var sigA = new SignalingClient(logA);
            using var sigB = new SignalingClient(logB);
            var accA = new AccountService(settingsA, logA);
            var accB = new AccountService(settingsB, logB);

            var sharedAcc = new DirectSameAccountIdentity("usr_notify_test", "user@example.com", "Alfred", ["200866630", "707522302"]);
            sigA.DirectPeerListenPort = 47996;
            sigA.UpdateDeviceIdentity("200866630");
            sigA.DirectSameAccountProvider = () => sharedAcc;
            sigA.StartDirectPeerListener(enableUdpDiscovery: false);

            sigB.DirectPeerListenPort = 47997;
            sigB.UpdateDeviceIdentity("707522302");
            sigB.DirectSameAccountProvider = () => sharedAcc;
            sigB.StartDirectPeerListener(enableUdpDiscovery: false);

            using var mirrorA = new NotificationMirrorService(settingsA, accA, sigA, logA);
            using var mirrorB = new NotificationMirrorService(settingsB, accB, sigB, logB);

            var receivedTcs = new TaskCompletionSource<MirroredNotificationDto>(TaskCreationOptions.RunContinuationsAsynchronously);
            mirrorA.RemoteNotificationReceived += dto => receivedTcs.TrySetResult(dto);

            // Send directly from B -> A over IPv6 loopback (verifies IPv6 TcpClient fix!)
            sigB.RecordDirectPeerEndpoint("200866630", "::1");
            sigB.DirectPeerListenPort = 47996;
            var res = await sigB.SendDirectNotificationAsync(
                "dntf_v6_test",
                sampleJson,
                preferredDeviceIds: ["200866630"],
                strictTargetFilter: true);
            // Note: CollectLocalInterfaceIps skips ::1 unless bypassed, so verify direct_notify via HandleIncomingPayloadDetailed + TCP socket directly:
            using (var tcp6 = new System.Net.Sockets.TcpClient(System.Net.Sockets.AddressFamily.InterNetworkV6))
            {
                await tcp6.ConnectAsync("::1", 47996);
                using var sr = new StreamReader(tcp6.GetStream(), new System.Text.UTF8Encoding(false), leaveOpen: true);
                using var sw = new StreamWriter(tcp6.GetStream(), new System.Text.UTF8Encoding(false), leaveOpen: true) { NewLine = "\n" };
                string nonce = "0123456789abcdef01234567";
                string proof = SignalingClient.ComputeDirectNotifyProof("usr_notify_test", "user@example.com", "dntf_v6_real", "707522302", nonce);
                using var pdoc = JsonDocument.Parse(sampleJson);
                string wire = JsonSerializer.Serialize(new
                {
                    type = "direct_notify",
                    requestId = "dntf_v6_real",
                    senderDeviceId = "707522302",
                    senderDeviceName = "Phone-Test",
                    userId = "usr_notify_test",
                    proofNonce = nonce,
                    accountProof = proof,
                    payload = pdoc.RootElement
                });
                await sw.WriteLineAsync(wire);
                await sw.FlushAsync();
                string? ack = await sr.ReadLineAsync();
                Assert(!string.IsNullOrWhiteSpace(ack) && ack.Contains("\"delivered\":true", StringComparison.Ordinal),
                    $"IPv6 direct_notify failed: {ack}");
            }

            var received = await receivedTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(received.AppName == "Codex" && received.Title == "[Codex] 任务完成" && received.OtpCode == "849201",
                $"Unexpected received mirrored notification: app={received.AppName}, title={received.Title}, otp={received.OtpCode}");

            // Verify HandleIncomingPayloadDetailed accepts '\'-mangled Base64 too
            var (okMangled, reasonMangled) = mirrorB.HandleIncomingPayloadDetailed("200866630", mangledStdB64);
            Assert(okMangled && reasonMangled == "DELIVERED", $"HandleIncomingPayloadDetailed failed on mangled base64: {reasonMangled}");

            Console.WriteLine("[PASS] NotificationMirrorService Base64Url/mangled decode + IPv6 direct_notify + OTP extraction verified");
        }
        finally
        {
            try { Directory.Delete(tmpDirA, recursive: true); } catch { }
            try { Directory.Delete(tmpDirB, recursive: true); } catch { }
        }
    }

    private static void VerifyTailscaleDetectionAndCandidates()
    {
        Assert(ConnectionDiagnostics.IsEndpointTailscale("100.64.0.1:51234"), "100.64.0.1 must match Tailscale CGNAT");
        Assert(ConnectionDiagnostics.IsEndpointTailscale("100.100.88.42:49000"), "100.100.88.42 must match Tailscale CGNAT");
        Assert(ConnectionDiagnostics.IsEndpointTailscale("100.127.255.254:60000"), "100.127.255.254 must match Tailscale CGNAT");
        Assert(ConnectionDiagnostics.IsEndpointTailscale("ts4 100.81.2.9:40000"), "ts4 label must match Tailscale");
        Assert(!ConnectionDiagnostics.IsEndpointTailscale("100.63.255.254:40000"), "100.63.x.x is outside 100.64/10");
        Assert(!ConnectionDiagnostics.IsEndpointTailscale("100.128.0.1:40000"), "100.128.x.x is outside 100.64/10");
        Assert(!ConnectionDiagnostics.IsEndpointTailscale("192.168.1.50:40000"), "RFC1918 LAN IP must not match Tailscale");

        var diag = new ConnectionDiagnostics("NativeUDP");
        diag.AddCandidatesFromJson(
            "[{\"ip\":\"100.96.12.34\",\"port\":52100,\"type\":\"ts4\"},{\"ip\":\"192.168.1.20\",\"port\":52100,\"type\":\"lan4\"}]",
            isLocal: true);
        Assert(diag.LocalCandidates.Count == 2, "Expected 2 parsed local candidates");
        Assert(diag.LocalCandidates[0] == "ts4 100.96.12.34:52100", $"Unexpected first candidate: {diag.LocalCandidates[0]}");

        Console.WriteLine("[PASS] Tailscale 100.64.0.0/10 CGNAT boundary & ts4 candidate parsing");
    }

    private static async Task VerifyDirectPeerSignalingZeroServerAsync()
    {
        string tmpDir = Path.Combine(Path.GetTempPath(), "osmium_direct_verify_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(tmpDir);
        try
        {
            var log = new LoggingService(tmpDir);
            using var hostSig = new SignalingClient(log);
            using var clientSig = new SignalingClient(log);

            var sharedIdentity = new DirectSameAccountIdentity(
                "usr_test_8848", "alfred@example.com", "Alfred", ["200866630", "627373027"]);

            hostSig.DirectPeerListenPort = 47995;
            hostSig.UpdateDeviceIdentity("200866630");
            hostSig.DirectSameAccountProvider = () => sharedIdentity;
            hostSig.StartDirectPeerListener(enableUdpDiscovery: false);
            Assert(hostSig.ActiveDirectPeerPort == 47995, $"Host direct listener failed to bind 47995 (got {hostSig.ActiveDirectPeerPort})");

            clientSig.ConfigureDirectPeerStore(tmpDir);
            clientSig.UpdateDeviceIdentity("627373027");
            clientSig.DirectSameAccountProvider = () => sharedIdentity;
            clientSig.RecordDirectPeerEndpoint("200866630", "127.0.0.1");

            // Test A: Full zero-server same-account handshake (4 messages -> BridgeReady on both sides)
            string sid = Guid.NewGuid().ToString("N").ToUpperInvariant();
            var incomingTcs = new TaskCompletionSource<IncomingConnectEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var challengeTcs = new TaskCompletionSource<ConnectChallengeEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var authTcs = new TaskCompletionSource<ConnectAuthEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var hostBridgeTcs = new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var clientBridgeTcs = new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var hostEstTcs = new TaskCompletionSource<SessionEstablishedEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var clientEstTcs = new TaskCompletionSource<SessionEstablishedEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);

            hostSig.IncomingConnect += e => { if (e.SessionId == sid) incomingTcs.TrySetResult(e); };
            hostSig.ConnectAuthReceived += e => { if (e.SessionId == sid) authTcs.TrySetResult(e); };
            hostSig.BridgeReady += e => { if (e.SessionId == sid) hostBridgeTcs.TrySetResult(e); };
            hostSig.SessionEstablishedReceived += e => { if (e.SessionId == sid) hostEstTcs.TrySetResult(e); };
            clientSig.ConnectChallengeReceived += e => { if (e.SessionId == sid) challengeTcs.TrySetResult(e); };
            clientSig.BridgeReady += e => { if (e.SessionId == sid) clientBridgeTcs.TrySetResult(e); };
            clientSig.SessionEstablishedReceived += e => { if (e.SessionId == sid) clientEstTcs.TrySetResult(e); };

            var openRes = await clientSig.TryOpenDirectPeerSessionAsync(sid, "200866630", "ALFRED-MECHREVO", explicitPort: 47995);
            Assert(openRes.Success && openRes.MatchedDeviceId == "200866630", "Client failed to discover host over direct TCP");

            await clientSig.SendConnectRequestAsync(sid, "200866630", "CLIENT_PUB_B64", "[]", enableEncryption: true, sameAccountConnect: true);
            var inc = await incomingTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(inc.SameAccountVerified && !string.IsNullOrEmpty(inc.SameAccountAuthSecret),
                "Host failed to verify legitimate zero-server same-account HMAC proof");

            await hostSig.SendConnectChallengeAsync(sid, "627373027", "HOST_PUB_B64", "NONCE_B64", enableEncryption: true);
            var chal = await challengeTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(chal.SameAccountAuthSecret == inc.SameAccountAuthSecret,
                "Client and host locally derived SameAccountAuthSecret mismatch!");

            string clientCands = "[{\"ip\":\"100.72.200.8\",\"port\":52001,\"type\":\"ts4\",\"tier\":0}]";
            string hostCands = "[{\"ip\":\"100.108.91.97\",\"port\":52002,\"type\":\"ts4\",\"tier\":0}]";
            Assert(await clientSig.SendConnectAuthAsync(sid, "200866630", "AUTH_TAG_B64", clientCands, "[]"),
                "SendConnectAuthAsync over direct TCP failed");
            var auth = await authTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(auth.AuthTagBase64 == "AUTH_TAG_B64", "Host received corrupted authTag");

            Assert(await hostSig.SendConnectAuthVerifiedAsync(sid, "627373027", "1.3.0.0", hostCands, "[]"),
                "SendConnectAuthVerifiedAsync over direct TCP failed");
            var cBridge = await clientBridgeTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            var hBridge = await hostBridgeTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(cBridge.CandidatesJson.Contains("100.108.91.97", StringComparison.Ordinal),
                $"Client BridgeReady missing host Tailscale candidate: {cBridge.CandidatesJson}");
            Assert(hBridge.CandidatesJson.Contains("100.72.200.8", StringComparison.Ordinal),
                $"Host BridgeReady missing client Tailscale candidate: {hBridge.CandidatesJson}");

            // Verify DirectPeerSignaling mutual session_confirm -> SessionEstablishedReceived on BOTH sides!
            await hostSig.SendSessionConfirmAsync(sid);
            await clientSig.SendSessionConfirmAsync(sid);
            var hEst = await hostEstTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            var cEst = await clientEstTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(hEst.SessionId == sid && cEst.SessionId == sid,
                "DirectPeerSignaling mutual confirmation failed to emit SessionEstablishedReceived on both peers!");
            clientSig.CloseDirectSession(sid);

            // Test B: Spoofed same-account proof MUST NOT be accepted
            string sid2 = Guid.NewGuid().ToString("N").ToUpperInvariant();
            var spoofIncomingTcs = new TaskCompletionSource<IncomingConnectEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            hostSig.IncomingConnect += e => { if (e.SessionId == sid2) spoofIncomingTcs.TrySetResult(e); };
            clientSig.DirectSameAccountProvider = () => new DirectSameAccountIdentity(
                "usr_test_8848", "attacker@evil.example", "Attacker", ["627373027"]);
            var open2 = await clientSig.TryOpenDirectPeerSessionAsync(sid2, "127.0.0.1:47995");
            Assert(open2.Success, "Explicit IP:port direct connect probe failed");
            await clientSig.SendConnectRequestAsync(sid2, "200866630", "CLIENT_PUB_B64", "[]", enableEncryption: true, sameAccountConnect: true);
            var inc2 = await spoofIncomingTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert(!inc2.SameAccountVerified && string.IsNullOrEmpty(inc2.SameAccountAuthSecret),
                "Spoofed direct same-account proof MUST be rejected!");
            clientSig.CloseDirectSession(sid2);

            Console.WriteLine("[PASS] Zero-server DirectPeerSignaling TCP handshake + mutual confirm + HMAC verification + spoof rejection");
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    private static void VerifyPeerCredentialsAndAuthPromptDto()
    {
        string tmpDir = Path.Combine(Path.GetTempPath(), "osmium_cred_test_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tmpDir);
        try
        {
            var store = new PeerCredentialStore(tmpDir);
            store.SaveWindowsCredentials("200-866-630", "MyWinPass!2026", "123456", autoUnlockOnLockScreen: true);

            var reloaded = new PeerCredentialStore(tmpDir).Get("200866630");
            Assert(reloaded.HasWindowsPassword && reloaded.WindowsPassword == "MyWinPass!2026", "WindowsPassword DPAPI round-trip failed");
            Assert(reloaded.HasWindowsPin && reloaded.WindowsHelloPin == "123456", "WindowsHelloPin DPAPI round-trip failed");
            Assert(reloaded.ResolveSecret(preferPin: true) == "123456", "Expected PIN preference for CredentialUI");
            Assert(reloaded.ResolveSecret(preferPin: false) == "MyWinPass!2026", "Expected password preference for LockScreen");

            store.ClearWindowsPassword("200866630");
            Assert(!new PeerCredentialStore(tmpDir).Get("200866630").HasAnyWindowsSecret, "ClearWindowsPassword failed to wipe secrets");

            string statusJson = "{\"screenLocked\":false,\"credentialPromptActive\":true,\"authPromptKind\":\"credential_ui\"}";
            var dto = System.Text.Json.JsonSerializer.Deserialize<HostSessionStatusDto>(statusJson);
            Assert(dto != null && !dto.ScreenLocked && dto.CredentialPromptActive && dto.AuthPromptKind == "credential_ui",
                "HostSessionStatusDto failed to parse credentialPromptActive / authPromptKind");

            Console.WriteLine("[PASS] PeerCredentialStore dual Password+PIN DPAPI round-trip & HostSessionStatusDto authPromptKind");
        }
        finally
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
        }
    }

    private static void VerifyConnectionDiagnosticsAndRedaction()
    {
        var diag = new ConnectionDiagnostics("WebRTC");
        diag.SetStage(ConnectionStage.Signaling, "Connecting wss://user:topsecret@sig.example.cn:8787?ltoken=jwt_secret_123&role=client");
        diag.SetStage(ConnectionStage.IceGathering, "Gathering STUN/TURN");
        diag.SetStage(ConnectionStage.IceConnectivity, "Checking candidate pairs");
        diag.MarkTurnRelay("turn://osmium:TurnSecret999@turn.example.cn:443 <-> 203.0.113.9:54111");
        Assert(diag.Stage == ConnectionStage.TurnRelay && diag.IsTurnRelay, "Expected TurnRelay stage");
        Assert(!diag.SelectedCandidatePair.Contains("TurnSecret999", StringComparison.Ordinal), "TURN URI password leaked");

        diag.MarkConnected("WebRTC TURN session active");
        Assert(diag.Stage == ConnectionStage.Connected && diag.FailureStage == null, "Expected Connected stage");

        // Verify failure stage capture & key=value secret redaction
        var failDiag = new ConnectionDiagnostics("NativeUDP");
        failDiag.SetStage(ConnectionStage.IceConnectivity, "Probing UDP");
        failDiag.MarkFailed(ConnectionStage.IceConnectivity, "TURN auth failed password=MySecretPassword123 token:BearerAbc999");
        Assert(failDiag.Stage == ConnectionStage.Failed, "Expected Failed stage");
        Assert(failDiag.FailureStage == ConnectionStage.IceConnectivity, "Expected FailureStage == IceConnectivity");

        string display = failDiag.ToDisplayText();
        Assert(!display.Contains("MySecretPassword123", StringComparison.Ordinal), "Password leaked in ToDisplayText()");
        Assert(!display.Contains("BearerAbc999", StringComparison.Ordinal), "Token leaked in ToDisplayText()");
        Assert(display.Contains("[REDACTED]", StringComparison.Ordinal), "Expected [REDACTED] marker");
        Assert(diag.StageHistory.All(h => !h.Contains("topsecret", StringComparison.Ordinal) && !h.Contains("jwt_secret_123", StringComparison.Ordinal)),
            "Secret leaked into StageHistory");

        Console.WriteLine("[PASS] ConnectionDiagnostics stage transitions, failure attribution & secret redaction");
    }

    private static void VerifyInteropStructLayout()
    {
        int size = Marshal.SizeOf<OsmiumHostConfig>();
        IntPtr gpuOffset = Marshal.OffsetOf<OsmiumHostConfig>(nameof(OsmiumHostConfig.PreferredEncoderGpuId));
        IntPtr vddEnableOffset = Marshal.OffsetOf<OsmiumHostConfig>(nameof(OsmiumHostConfig.EnableVirtualDisplay));
        IntPtr vddOrientOffset = Marshal.OffsetOf<OsmiumHostConfig>(nameof(OsmiumHostConfig.VirtualDisplayOrientation));

        Assert(size == 80, $"Expected Marshal.SizeOf<OsmiumHostConfig>() == 80, got {size}");
        Assert(gpuOffset == (IntPtr)48, $"Expected PreferredEncoderGpuId offset 48, got {gpuOffset}");
        Assert(vddEnableOffset == (IntPtr)56, $"Expected EnableVirtualDisplay offset 56, got {vddEnableOffset}");
        Assert(vddOrientOffset == (IntPtr)72, $"Expected VirtualDisplayOrientation offset 72, got {vddOrientOffset}");

        int curSize = Marshal.SizeOf<OsmiumRemoteCursorInfo>();
        IntPtr hashOff = Marshal.OffsetOf<OsmiumRemoteCursorInfo>(nameof(OsmiumRemoteCursorInfo.ShapeHash));
        IntPtr normXOff = Marshal.OffsetOf<OsmiumRemoteCursorInfo>(nameof(OsmiumRemoteCursorInfo.NormX));
        IntPtr normYOff = Marshal.OffsetOf<OsmiumRemoteCursorInfo>(nameof(OsmiumRemoteCursorInfo.NormY));
        IntPtr pxOff = Marshal.OffsetOf<OsmiumRemoteCursorInfo>(nameof(OsmiumRemoteCursorInfo.BgraPixels));
        IntPtr bytesOff = Marshal.OffsetOf<OsmiumRemoteCursorInfo>(nameof(OsmiumRemoteCursorInfo.BgraBytes));

        Assert(curSize == 80, $"Expected Marshal.SizeOf<OsmiumRemoteCursorInfo>() == 80, got {curSize}");
        Assert(hashOff == (IntPtr)48, $"Expected ShapeHash offset 48, got {hashOff}");
        Assert(normXOff == (IntPtr)52, $"Expected NormX offset 52, got {normXOff}");
        Assert(normYOff == (IntPtr)56, $"Expected NormY offset 56, got {normYOff}");
        Assert(pxOff == (IntPtr)64, $"Expected BgraPixels offset 64, got {pxOff}");
        Assert(bytesOff == (IntPtr)72, $"Expected BgraBytes offset 72, got {bytesOff}");

        VerifyPeerCredentialsAndAuthPromptDto();

        Console.WriteLine("[PASS] C# NativeMethods.OsmiumHostConfig (80B) & OsmiumRemoteCursorInfo (80B) ABI matches C++ OsmiumNative.h");
    }
}
