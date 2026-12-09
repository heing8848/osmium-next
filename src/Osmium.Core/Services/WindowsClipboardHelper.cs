using System.Buffers.Binary;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Osmium.Core.Services;

public static class WindowsClipboardHelper
{
    private const uint CfDib = 8;
    private const uint CfUnicodeText = 13;
    private const uint CfHDrop = 15;
    private const uint CfDibV5 = 17;
    private const uint GmemMoveable = 0x0002;
    private const uint GmemZeroInit = 0x0040;
    private const uint DropEffectCopy = 1;
    private const uint DropEffectMove = 2;

    private static readonly uint CfPreferredDropEffect = RegisterClipboardFormatW("Preferred DropEffect");
    private static readonly uint CfPng = RegisterClipboardFormatW("PNG");

    public static string StagingRootDir
    {
        get;
    } = Path.Combine(Path.GetTempPath(), "OsmiumFileTransfer");

    public static uint GetSequenceNumber() => GetClipboardSequenceNumber();

    public static bool HasDropFiles() => IsClipboardFormatAvailable(CfHDrop);

    public static bool IsMoveDropEffect()
    {
        if (CfPreferredDropEffect == 0 || !IsClipboardFormatAvailable(CfPreferredDropEffect))
            return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hData = GetClipboardData(CfPreferredDropEffect);
            if (hData == IntPtr.Zero) return false;
            IntPtr ptr = GlobalLock(hData);
            if (ptr == IntPtr.Zero) return false;
            try
            {
                uint effect = (uint)Marshal.ReadInt32(ptr);
                return (effect & DropEffectMove) != 0 && (effect & DropEffectCopy) == 0;
            }
            finally
            {
                GlobalUnlock(hData);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TryComputeFileSelectionSizeWithinCap(
        IReadOnlyList<string> paths,
        long maxBytes,
        out long totalBytes)
    {
        totalBytes = 0;
        if (paths == null || paths.Count == 0 || maxBytes <= 0) return false;
        var stack = new Stack<string>();
        foreach (string p in paths)
        {
            if (string.IsNullOrWhiteSpace(p)) continue;
            if (File.Exists(p))
            {
                try
                {
                    long len = new FileInfo(p).Length;
                    totalBytes += len;
                    if (totalBytes > maxBytes) return false;
                }
                catch
                {
                    return false;
                }
            }
            else if (Directory.Exists(p))
            {
                stack.Push(p);
            }
        }

        int visitedDirs = 0;
        while (stack.Count > 0)
        {
            if (++visitedDirs > 256) return false;
            string dir = stack.Pop();
            try
            {
                foreach (string file in Directory.EnumerateFiles(dir))
                {
                    long len = new FileInfo(file).Length;
                    totalBytes += len;
                    if (totalBytes > maxBytes) return false;
                }
                foreach (string sub in Directory.EnumerateDirectories(dir))
                {
                    stack.Push(sub);
                }
            }
            catch
            {
                return false;
            }
        }

        return totalBytes > 0 && totalBytes <= maxBytes;
    }

    public static bool HasUnicodeText() => IsClipboardFormatAvailable(CfUnicodeText);

    public static bool HasDibImage() => IsClipboardFormatAvailable(CfDib) || IsClipboardFormatAvailable(CfDibV5);

    public static bool HasImage() =>
        (CfPng != 0 && IsClipboardFormatAvailable(CfPng)) ||
        IsClipboardFormatAvailable(CfDib) ||
        IsClipboardFormatAvailable(CfDibV5);

    public static bool IsPngBytes(ReadOnlySpan<byte> bytes) =>
        bytes.Length >= 8 &&
        bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 &&
        bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A;

    public static bool IsEncodedImageBytes(ReadOnlySpan<byte> bytes)
    {
        if (IsPngBytes(bytes)) return true;
        if (bytes.Length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true; // JPEG
        if (bytes.Length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) return true; // BMP
        if (bytes.Length >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) return true; // GIF
        if (bytes.Length >= 12 &&
            bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
            bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) return true; // WEBP
        return false;
    }

    public static bool ShouldPreferImageOverText(string? text)
    {
        if (!HasImage()) return false;
        if (string.IsNullOrWhiteSpace(text)) return true;
        string trimmed = text.Trim();
        // Browsers, WeChat, QQ, Telegram, and image editors often put both an image and its URL/filename/alt-text on clipboard.
        if (trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ||
            trimmed.StartsWith("data:image/", StringComparison.OrdinalIgnoreCase) ||
            trimmed.StartsWith("file://", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (!trimmed.Contains('\n') && !trimmed.Contains('\r') && trimmed.Length <= 220)
        {
            // Apps like QQ/WeChat ("[图片]"), browsers (alt text / filename), and Office
            // often put a short single-line caption/filename alongside CF_DIB/PNG when copying images.
            return true;
        }

        return false;
    }

    public static bool IsInsideStagingDir(string path)
    {
        if (string.IsNullOrWhiteSpace(path)) return false;
        try
        {
            string fullRoot = Path.GetFullPath(StagingRootDir)
                .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            string fullPath = Path.GetFullPath(path);
            return fullPath.StartsWith(fullRoot, StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    public static void CleanupOldStagingDirs(TimeSpan maxAge)
    {
        try
        {
            if (!Directory.Exists(StagingRootDir)) return;
            DateTime cutoff = DateTime.UtcNow - maxAge;
            foreach (string roleDir in Directory.EnumerateDirectories(StagingRootDir))
            {
                foreach (string batchDir in Directory.EnumerateDirectories(roleDir))
                {
                    try
                    {
                        var info = new DirectoryInfo(batchDir);
                        if (info.LastWriteTimeUtc < cutoff)
                        {
                            info.Delete(recursive: true);
                        }
                    }
                    catch
                    {
                    }
                }
            }
        }
        catch
        {
        }
    }

    public static long ClearAllStagingCache()
    {
        long freedBytes = 0;
        try
        {
            if (!Directory.Exists(StagingRootDir)) return 0;
            foreach (string file in Directory.EnumerateFiles(StagingRootDir, "*", SearchOption.AllDirectories))
            {
                try
                {
                    freedBytes += new FileInfo(file).Length;
                }
                catch
                {
                }
            }

            foreach (string entry in Directory.EnumerateFileSystemEntries(StagingRootDir))
            {
                try
                {
                    if (Directory.Exists(entry))
                        Directory.Delete(entry, recursive: true);
                    else if (File.Exists(entry))
                        File.Delete(entry);
                }
                catch
                {
                }
            }
        }
        catch
        {
        }

        return freedBytes;
    }

    public static bool TryReadText(out string text)
    {
        text = string.Empty;
        if (!IsClipboardFormatAvailable(CfUnicodeText)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hData = GetClipboardData(CfUnicodeText);
            if (hData == IntPtr.Zero) return false;
            IntPtr ptr = GlobalLock(hData);
            if (ptr == IntPtr.Zero) return false;
            try
            {
                text = Marshal.PtrToStringUni(ptr) ?? string.Empty;
                return true;
            }
            finally
            {
                GlobalUnlock(hData);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TrySetText(string text, Action<uint>? onBeforeClose = null)
    {
        text ??= string.Empty;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;

            byte[] bytes = Encoding.Unicode.GetBytes(text + "\0");
            IntPtr hGlobal = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)bytes.Length);
            if (hGlobal == IntPtr.Zero) return false;

            IntPtr ptr = GlobalLock(hGlobal);
            if (ptr == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            try
            {
                Marshal.Copy(bytes, 0, ptr, bytes.Length);
            }
            finally
            {
                GlobalUnlock(hGlobal);
            }

            if (SetClipboardData(CfUnicodeText, hGlobal) == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TryReadImagePngOrDib(int maxBytes, out byte[] payload)
    {
        payload = [];
        int safeMax = Math.Max(64 * 1024, maxBytes);

        // 1. Prefer native PNG format on clipboard if present (lossless, compact, preserves alpha)
        if (CfPng != 0 && IsClipboardFormatAvailable(CfPng))
        {
            if (TryReadClipboardFormatBytes(CfPng, safeMax, out byte[] pngBytes) && IsPngBytes(pngBytes))
            {
                payload = pngBytes;
                return true;
            }
        }

        // 2. Fall back to CF_DIB / CF_DIBV5 and encode to compact PNG via WinRT WIC
        byte[] rawDib = [];
        bool gotDib = TryReadClipboardFormatBytes(CfDib, 64 * 1024 * 1024, out rawDib);
        if (!gotDib)
        {
            gotDib = TryReadClipboardFormatBytes(CfDibV5, 64 * 1024 * 1024, out rawDib);
        }

        if (!gotDib || rawDib.Length < 40) return false;

        byte[]? encodedPng = TryEncodeDibToPng(rawDib, safeMax);
        if (encodedPng != null && encodedPng.Length > 0 && encodedPng.Length <= safeMax)
        {
            payload = encodedPng;
            return true;
        }

        // 3. Fallback: return raw DIB so legacy Deflate path can still transmit it
        payload = rawDib;
        return true;
    }

    public static bool TrySetImage(byte[] imageOrDibBytes, Action<uint>? onBeforeClose = null)
    {
        if (imageOrDibBytes == null || imageOrDibBytes.Length < 16) return false;
        if (!IsEncodedImageBytes(imageOrDibBytes))
        {
            return TrySetDib(imageOrDibBytes, onBeforeClose);
        }

        byte[]? pngBytes = IsPngBytes(imageOrDibBytes) ? imageOrDibBytes : null;
        byte[]? dibBytes = TryDecodeEncodedImageToDibAndPng(imageOrDibBytes, ref pngBytes);

        if ((pngBytes == null || pngBytes.Length == 0) && (dibBytes == null || dibBytes.Length < 40))
        {
            return false;
        }

        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;

            bool anyWritten = false;
            if (dibBytes != null && dibBytes.Length >= 40)
            {
                anyWritten |= TrySetClipboardFormatBytesLocked(CfDib, dibBytes);
            }

            if (CfPng != 0 && pngBytes != null && pngBytes.Length > 0)
            {
                anyWritten |= TrySetClipboardFormatBytesLocked(CfPng, pngBytes);
            }

            if (!anyWritten) return false;
            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    private static bool TryReadClipboardFormatBytes(uint format, int maxRawBytes, out byte[] bytes)
    {
        bytes = [];
        if (format == 0 || !IsClipboardFormatAvailable(format)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hData = GetClipboardData(format);
            if (hData == IntPtr.Zero) return false;

            nuint size = GlobalSize(hData);
            if (size == 0 || size > (nuint)Math.Max(1024, maxRawBytes)) return false;

            IntPtr ptr = GlobalLock(hData);
            if (ptr == IntPtr.Zero) return false;
            try
            {
                bytes = new byte[(int)size];
                Marshal.Copy(ptr, bytes, 0, bytes.Length);
                return true;
            }
            finally
            {
                GlobalUnlock(hData);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    private static bool TrySetClipboardFormatBytesLocked(uint format, byte[] data)
    {
        if (format == 0 || data.Length == 0) return false;
        IntPtr hGlobal = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)data.Length);
        if (hGlobal == IntPtr.Zero) return false;

        IntPtr ptr = GlobalLock(hGlobal);
        if (ptr == IntPtr.Zero)
        {
            GlobalFree(hGlobal);
            return false;
        }

        try
        {
            Marshal.Copy(data, 0, ptr, data.Length);
        }
        finally
        {
            GlobalUnlock(hGlobal);
        }

        if (SetClipboardData(format, hGlobal) == IntPtr.Zero)
        {
            GlobalFree(hGlobal);
            return false;
        }

        return true;
    }

    private static byte[]? TryEncodeDibToPng(byte[] dibBytes, int maxPngBytes)
    {
        if (dibBytes.Length < 40) return null;
        try
        {
            uint headerSize = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(0, 4));
            if (headerSize < 40 || headerSize > (uint)dibBytes.Length) return null;

            ushort bitCount = BinaryPrimitives.ReadUInt16LittleEndian(dibBytes.AsSpan(14, 2));
            uint compression = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(16, 4));
            uint clrUsed = BinaryPrimitives.ReadUInt32LittleEndian(dibBytes.AsSpan(32, 4));

            uint colorTableBytes;
            if (bitCount <= 8)
            {
                uint entries = clrUsed > 0 ? clrUsed : (1u << bitCount);
                colorTableBytes = entries * 4u;
            }
            else if (compression == 3u && headerSize == 40u) // BI_BITFIELDS
            {
                colorTableBytes = 12u;
            }
            else
            {
                colorTableBytes = clrUsed * 4u;
            }

            uint offBits = 14u + headerSize + colorTableBytes;
            uint fileSize = (uint)(14 + dibBytes.Length);
            byte[] bmp = new byte[fileSize];
            bmp[0] = (byte)'B';
            bmp[1] = (byte)'M';
            BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(2, 4), fileSize);
            BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(10, 4), offBits);
            System.Buffer.BlockCopy(dibBytes, 0, bmp, 14, dibBytes.Length);

            using var inStream = new InMemoryRandomAccessStream();
            inStream.WriteAsync(bmp.AsBuffer()).AsTask().GetAwaiter().GetResult();
            inStream.Seek(0);

            var decoder = BitmapDecoder.CreateAsync(inStream).AsTask().GetAwaiter().GetResult();
            using var sb = decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied)
                .AsTask().GetAwaiter().GetResult();

            byte[]? png = EncodeSoftwareBitmapToPng(sb, 0, 0);
            if (png != null && png.Length <= maxPngBytes) return png;

            // If a massive screenshot exceeds maxPngBytes, smoothly downscale until it fits
            uint w = (uint)sb.PixelWidth;
            uint h = (uint)sb.PixelHeight;
            for (int step = 0; step < 3 && (png == null || png.Length > maxPngBytes); step++)
            {
                w = Math.Max(320u, (uint)(w * 0.72));
                h = Math.Max(180u, (uint)(h * 0.72));
                png = EncodeSoftwareBitmapToPng(sb, w, h);
            }

            return png;
        }
        catch
        {
            return null;
        }
    }

    private static byte[]? EncodeSoftwareBitmapToPng(SoftwareBitmap sb, uint scaledW, uint scaledH)
    {
        using var outStream = new InMemoryRandomAccessStream();
        var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, outStream)
            .AsTask().GetAwaiter().GetResult();
        encoder.SetSoftwareBitmap(sb);
        if (scaledW > 0 && scaledH > 0)
        {
            encoder.BitmapTransform.ScaledWidth = scaledW;
            encoder.BitmapTransform.ScaledHeight = scaledH;
            encoder.BitmapTransform.InterpolationMode = BitmapInterpolationMode.Fant;
        }

        encoder.FlushAsync().AsTask().GetAwaiter().GetResult();
        outStream.Seek(0);
        ulong len = outStream.Size;
        if (len == 0 || len > 64UL * 1024 * 1024) return null;
        byte[] result = new byte[(int)len];
        outStream.ReadAsync(result.AsBuffer(), (uint)len, InputStreamOptions.None)
            .AsTask().GetAwaiter().GetResult();
        return result;
    }

    private static byte[]? TryDecodeEncodedImageToDibAndPng(byte[] encodedBytes, ref byte[]? pngBytes)
    {
        try
        {
            using var inStream = new InMemoryRandomAccessStream();
            inStream.WriteAsync(encodedBytes.AsBuffer()).AsTask().GetAwaiter().GetResult();
            inStream.Seek(0);

            var decoder = BitmapDecoder.CreateAsync(inStream).AsTask().GetAwaiter().GetResult();
            using var sb = decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight)
                .AsTask().GetAwaiter().GetResult();

            int w = sb.PixelWidth;
            int h = sb.PixelHeight;
            if (w <= 0 || h <= 0 || (long)w * h > 40_000_000L) return null;

            if (pngBytes == null)
            {
                using var sbPremul = SoftwareBitmap.Convert(sb, BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
                pngBytes = EncodeSoftwareBitmapToPng(sbPremul, 0, 0);
            }

            int stride = w * 4;
            byte[] topDownPixels = new byte[stride * h];
            sb.CopyToBuffer(topDownPixels.AsBuffer());

            // Build standard 32bpp BI_RGB bottom-up BITMAPINFOHEADER + pixel buffer
            byte[] dib = new byte[40 + topDownPixels.Length];
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(0, 4), 40u); // biSize
            BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(4, 4), w); // biWidth
            BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(8, 4), h); // biHeight (positive = bottom-up)
            BinaryPrimitives.WriteUInt16LittleEndian(dib.AsSpan(12, 2), 1); // biPlanes
            BinaryPrimitives.WriteUInt16LittleEndian(dib.AsSpan(14, 2), 32); // biBitCount
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(16, 4), 0u); // BI_RGB
            BinaryPrimitives.WriteUInt32LittleEndian(dib.AsSpan(20, 4), (uint)topDownPixels.Length); // biSizeImage

            for (int y = 0; y < h; y++)
            {
                int srcOff = (h - 1 - y) * stride;
                int dstOff = 40 + y * stride;
                System.Buffer.BlockCopy(topDownPixels, srcOff, dib, dstOff, stride);
            }

            return dib;
        }
        catch
        {
            return null;
        }
    }

    public static bool TryReadDib(int maxRawBytes, out byte[] dibBytes)
    {
        dibBytes = [];
        if (!IsClipboardFormatAvailable(CfDib)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hData = GetClipboardData(CfDib);
            if (hData == IntPtr.Zero) return false;

            nuint size = GlobalSize(hData);
            if (size == 0 || size > (nuint)Math.Max(1024, maxRawBytes)) return false;

            IntPtr ptr = GlobalLock(hData);
            if (ptr == IntPtr.Zero) return false;
            try
            {
                dibBytes = new byte[(int)size];
                Marshal.Copy(ptr, dibBytes, 0, dibBytes.Length);
                return true;
            }
            finally
            {
                GlobalUnlock(hData);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TrySetDib(byte[] dibBytes, Action<uint>? onBeforeClose = null)
    {
        if (dibBytes == null || dibBytes.Length < 40) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;

            IntPtr hGlobal = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)dibBytes.Length);
            if (hGlobal == IntPtr.Zero) return false;

            IntPtr ptr = GlobalLock(hGlobal);
            if (ptr == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            try
            {
                Marshal.Copy(dibBytes, 0, ptr, dibBytes.Length);
            }
            finally
            {
                GlobalUnlock(hGlobal);
            }

            if (SetClipboardData(CfDib, hGlobal) == IntPtr.Zero)
            {
                GlobalFree(hGlobal);
                return false;
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TryReadDropFiles(out List<string> paths)
    {
        paths = [];
        if (!IsClipboardFormatAvailable(CfHDrop)) return false;
        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            IntPtr hDrop = GetClipboardData(CfHDrop);
            if (hDrop == IntPtr.Zero) return false;

            uint count = DragQueryFileW(hDrop, 0xFFFFFFFF, null, 0);
            if (count == 0 || count > 4096) return false;

            var result = new List<string>((int)count);
            for (uint i = 0; i < count; i++)
            {
                uint charLen = DragQueryFileW(hDrop, i, null, 0);
                if (charLen == 0 || charLen > 32767) continue;
                var sb = new StringBuilder((int)charLen + 2);
                if (DragQueryFileW(hDrop, i, sb, (uint)sb.Capacity) > 0)
                {
                    string p = sb.ToString();
                    if (File.Exists(p) || Directory.Exists(p))
                    {
                        result.Add(p);
                    }
                }
            }

            if (result.Count == 0) return false;
            paths = result;
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static bool TrySetDropFiles(IReadOnlyList<string> paths, Action<uint>? onBeforeClose = null)
    {
        if (paths == null || paths.Count == 0) return false;

        var valid = new List<string>(paths.Count);
        foreach (string p in paths)
        {
            if (!string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p)))
            {
                valid.Add(Path.GetFullPath(p));
            }
        }

        if (valid.Count == 0) return false;

        var sb = new StringBuilder();
        foreach (string p in valid)
        {
            sb.Append(p);
            sb.Append('\0');
        }

        sb.Append('\0');

        byte[] pathBytes = Encoding.Unicode.GetBytes(sb.ToString());
        int dropFilesSize = Marshal.SizeOf<DropFilesStruct>();
        int totalBytes = dropFilesSize + pathBytes.Length;

        if (!TryOpenClipboardWithRetry()) return false;
        try
        {
            if (!EmptyClipboard()) return false;

            IntPtr hDrop = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)totalBytes);
            if (hDrop == IntPtr.Zero) return false;

            IntPtr dropPtr = GlobalLock(hDrop);
            if (dropPtr == IntPtr.Zero)
            {
                GlobalFree(hDrop);
                return false;
            }

            try
            {
                var df = new DropFilesStruct
                {
                    PFiles = (uint)dropFilesSize,
                    PtX = 0,
                    PtY = 0,
                    FNc = 0,
                    FWide = 1
                };
                Marshal.StructureToPtr(df, dropPtr, fDeleteOld: false);
                Marshal.Copy(pathBytes, 0, IntPtr.Add(dropPtr, dropFilesSize), pathBytes.Length);
            }
            finally
            {
                GlobalUnlock(hDrop);
            }

            if (SetClipboardData(CfHDrop, hDrop) == IntPtr.Zero)
            {
                GlobalFree(hDrop);
                return false;
            }

            if (CfPreferredDropEffect != 0)
            {
                IntPtr hEffect = GlobalAlloc(GmemMoveable | GmemZeroInit, (UIntPtr)4);
                if (hEffect != IntPtr.Zero)
                {
                    IntPtr effPtr = GlobalLock(hEffect);
                    if (effPtr != IntPtr.Zero)
                    {
                        try
                        {
                            Marshal.WriteInt32(effPtr, unchecked((int)DropEffectCopy));
                        }
                        finally
                        {
                            GlobalUnlock(hEffect);
                        }

                        if (SetClipboardData(CfPreferredDropEffect, hEffect) == IntPtr.Zero)
                        {
                            GlobalFree(hEffect);
                        }
                    }
                    else
                    {
                        GlobalFree(hEffect);
                    }
                }
            }

            onBeforeClose?.Invoke(GetClipboardSequenceNumber());
            return true;
        }
        catch
        {
            return false;
        }
        finally
        {
            CloseClipboard();
        }
    }

    public static byte[] CompressDib(byte[] dibBytes)
    {
        using var ms = new MemoryStream(Math.Max(1024, dibBytes.Length / 4));
        using (var ds = new DeflateStream(ms, CompressionLevel.Fastest, leaveOpen: true))
        {
            ds.Write(dibBytes, 0, dibBytes.Length);
        }

        return ms.ToArray();
    }

    public static byte[]? DecompressDib(byte[] compressed, int maxOutputBytes)
    {
        if (compressed == null || compressed.Length == 0) return null;
        try
        {
            using var input = new MemoryStream(compressed);
            using var ds = new DeflateStream(input, CompressionMode.Decompress);
            using var output = new MemoryStream();
            byte[] buffer = new byte[16384];
            int total = 0;
            int read;
            while ((read = ds.Read(buffer, 0, buffer.Length)) > 0)
            {
                total += read;
                if (total > maxOutputBytes) return null;
                output.Write(buffer, 0, read);
            }

            return output.ToArray();
        }
        catch
        {
            return null;
        }
    }

    private static bool TryOpenClipboardWithRetry()
    {
        for (int attempt = 0; attempt < 10; attempt++)
        {
            if (OpenClipboard(IntPtr.Zero)) return true;
            Thread.Sleep(15);
        }

        return false;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DropFilesStruct
    {
        public uint PFiles;
        public int PtX;
        public int PtY;
        public int FNc;
        public int FWide;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool OpenClipboard(IntPtr hWndNewOwner);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EmptyClipboard();

    [DllImport("user32.dll")]
    private static extern IntPtr GetClipboardData(uint uFormat);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);

    [DllImport("user32.dll")]
    private static extern bool IsClipboardFormatAvailable(uint format);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint RegisterClipboardFormatW(string lpszFormat);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern uint DragQueryFileW(IntPtr hDrop, uint iFile, StringBuilder? lpszFile, uint cch);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalLock(IntPtr hMem);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalUnlock(IntPtr hMem);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalFree(IntPtr hMem);

    [DllImport("kernel32.dll")]
    private static extern nuint GlobalSize(IntPtr hMem);
}