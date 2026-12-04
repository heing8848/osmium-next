using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;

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
            }

            if (mode is "all" or "tailscale")
            {
                VerifyTailscaleDetectionAndCandidates();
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

        Console.WriteLine("[PASS] C# NativeMethods.OsmiumHostConfig ABI matches C++ OsmiumNative.h (80 bytes, offsets 48/56/72)");
    }
}
