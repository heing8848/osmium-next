using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace Osmium.Core.Services;

public sealed record ScreenPreviewCaptureResult(
    byte[]? JpegBytes,
    bool ScreenLocked,
    string? Error = null);

public static class WindowsScreenPreviewHelper
{
    private const int SmCxScreen = 0;
    private const int SmCyScreen = 1;
    private const uint Srccopy = 0x00CC0020;
    private const uint CaptureBlt = 0x40000000;
    private const uint DibRgbColors = 0;
    private const uint BiRgb = 0;
    private const uint DesktopReadObjects = 0x0001;
    private const int UoiName = 2;

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        public uint biSize;
        public int biWidth;
        public int biHeight;
        public ushort biPlanes;
        public ushort biBitCount;
        public uint biCompression;
        public uint biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public uint biClrUsed;
        public uint biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfo
    {
        public BitmapInfoHeader bmiHeader;
        public uint bmiColors;
    }

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll")]
    private static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteDC(IntPtr hdc);

    [DllImport("gdi32.dll")]
    private static extern IntPtr SelectObject(IntPtr hdc, IntPtr h);

    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr ho);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateCompatibleBitmap(IntPtr hdc, int nWidth, int nHeight);

    [DllImport("gdi32.dll")]
    private static extern bool SetBrushOrgEx(IntPtr hdc, int x, int y, IntPtr lppt);

    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateDIBSection(
        IntPtr hdc,
        ref BitmapInfo pbmi,
        uint usage,
        out IntPtr ppvBits,
        IntPtr hSection,
        uint offset);

    [DllImport("gdi32.dll")]
    private static extern bool BitBlt(
        IntPtr hdcDest,
        int xDest,
        int yDest,
        int width,
        int height,
        IntPtr hdcSrc,
        int xSrc,
        int ySrc,
        uint rop);

    [DllImport("gdi32.dll")]
    private static extern int SetStretchBltMode(IntPtr hdc, int mode);

    [DllImport("gdi32.dll")]
    private static extern bool StretchBlt(
        IntPtr hdcDest,
        int xDest,
        int yDest,
        int wDest,
        int hDest,
        IntPtr hdcSrc,
        int xSrc,
        int ySrc,
        int wSrc,
        int hSrc,
        uint rop);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseDesktop(IntPtr hDesktop);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool GetUserObjectInformationW(
        IntPtr hObj,
        int nIndex,
        char[] pvInfo,
        int nLength,
        out int lpnLengthNeeded);

    public static bool IsDesktopLikelyLocked()
    {
        IntPtr hDesk = OpenInputDesktop(0, false, DesktopReadObjects);
        if (hDesk == IntPtr.Zero)
        {
            // When the secure Winlogon desktop is active, standard-privilege OpenInputDesktop fails.
            return true;
        }

        try
        {
            char[] buf = new char[128];
            if (GetUserObjectInformationW(hDesk, UoiName, buf, buf.Length * sizeof(char), out _))
            {
                string name = new string(buf).TrimEnd('\0');
                return !string.Equals(name, "Default", StringComparison.OrdinalIgnoreCase);
            }
        }
        finally
        {
            CloseDesktop(hDesk);
        }

        return false;
    }

    public static async Task<ScreenPreviewCaptureResult> TryCaptureCompressedScreenJpegAsync(
        int maxWidth = 640,
        int maxHeight = 360,
        int maxBytes = 56 * 1024,
        CancellationToken ct = default)
    {
        bool locked = IsDesktopLikelyLocked();
        if (locked)
        {
            return new ScreenPreviewCaptureResult(null, ScreenLocked: true);
        }

        try
        {
            int srcW = GetSystemMetrics(SmCxScreen);
            int srcH = GetSystemMetrics(SmCyScreen);
            if (srcW <= 0 || srcH <= 0)
            {
                return new ScreenPreviewCaptureResult(null, ScreenLocked: false, Error: $"METRICS:{srcW}x{srcH}");
            }

            (int dstW, int dstH) = ComputeFitSize(srcW, srcH, maxWidth, maxHeight);
            byte[]? bgra = CapturePrimaryScreenScaledBgra(srcW, srcH, dstW, dstH, out string? gdiErr);
            if (bgra == null)
            {
                return new ScreenPreviewCaptureResult(null, ScreenLocked: IsDesktopLikelyLocked(), Error: gdiErr);
            }

            byte[]? jpeg = await EncodeBgraToJpegAsync(bgra, dstW, dstH, 0.54, ct);
            if (jpeg != null && jpeg.Length <= maxBytes)
            {
                return new ScreenPreviewCaptureResult(jpeg, ScreenLocked: false);
            }

            jpeg = await EncodeBgraToJpegAsync(bgra, dstW, dstH, 0.36, ct);
            if (jpeg != null && jpeg.Length <= maxBytes)
            {
                return new ScreenPreviewCaptureResult(jpeg, ScreenLocked: false);
            }

            (int smallW, int smallH) = ComputeFitSize(srcW, srcH, Math.Min(480, maxWidth), Math.Min(270, maxHeight));
            byte[]? smallBgra = CapturePrimaryScreenScaledBgra(srcW, srcH, smallW, smallH, out _);
            if (smallBgra != null)
            {
                jpeg = await EncodeBgraToJpegAsync(smallBgra, smallW, smallH, 0.38, ct);
                if (jpeg != null && jpeg.Length <= maxBytes)
                {
                    return new ScreenPreviewCaptureResult(jpeg, ScreenLocked: false);
                }
            }

            return new ScreenPreviewCaptureResult(jpeg != null && jpeg.Length <= maxBytes ? jpeg : null, false,
                jpeg == null ? "ENCODE_NULL" : $"TOO_LARGE:{jpeg.Length}");
        }
        catch (Exception ex)
        {
            return new ScreenPreviewCaptureResult(null, ScreenLocked: false, Error: $"{ex.GetType().Name}:{ex.Message}");
        }
    }

    private static (int Width, int Height) ComputeFitSize(int srcW, int srcH, int maxW, int maxH)
    {
        double scale = Math.Min((double)maxW / srcW, (double)maxH / srcH);
        if (scale > 1.0) scale = 1.0;
        int w = Math.Max(64, (int)Math.Round(srcW * scale) & ~1);
        int h = Math.Max(36, (int)Math.Round(srcH * scale) & ~1);
        return (w, h);
    }

    private static byte[]? CapturePrimaryScreenScaledBgra(int srcW, int srcH, int dstW, int dstH, out string? error)
    {
        error = null;
        IntPtr screenDc = GetDC(IntPtr.Zero);
        if (screenDc == IntPtr.Zero) { error = "GETDC_NULL"; return null; }

        IntPtr fullDc = IntPtr.Zero;
        IntPtr fullBmp = IntPtr.Zero;
        IntPtr oldFullObj = IntPtr.Zero;
        IntPtr memDc = IntPtr.Zero;
        IntPtr hBmp = IntPtr.Zero;
        IntPtr oldObj = IntPtr.Zero;
        try
        {
            fullDc = CreateCompatibleDC(screenDc);
            if (fullDc == IntPtr.Zero) { error = "FULLDC_NULL"; return null; }
            fullBmp = CreateCompatibleBitmap(screenDc, srcW, srcH);
            if (fullBmp == IntPtr.Zero) { error = "FULLBMP_NULL"; return null; }
            oldFullObj = SelectObject(fullDc, fullBmp);

            bool capOk = BitBlt(fullDc, 0, 0, srcW, srcH, screenDc, 0, 0, Srccopy | CaptureBlt);
            if (!capOk)
            {
                capOk = BitBlt(fullDc, 0, 0, srcW, srcH, screenDc, 0, 0, Srccopy);
            }
            if (!capOk) { error = $"BITBLT_FAIL:{Marshal.GetLastWin32Error()}"; return null; }

            memDc = CreateCompatibleDC(screenDc);
            if (memDc == IntPtr.Zero) { error = "COMPATDC_NULL"; return null; }

            var bi = new BitmapInfo
            {
                bmiHeader = new BitmapInfoHeader
                {
                    biSize = (uint)Marshal.SizeOf<BitmapInfoHeader>(),
                    biWidth = dstW,
                    biHeight = -dstH, // top-down BGRA
                    biPlanes = 1,
                    biBitCount = 32,
                    biCompression = BiRgb
                }
            };

            hBmp = CreateDIBSection(memDc, ref bi, DibRgbColors, out IntPtr bitsPtr, IntPtr.Zero, 0);
            if (hBmp == IntPtr.Zero || bitsPtr == IntPtr.Zero) { error = $"DIB_FAIL:{Marshal.GetLastWin32Error()}"; return null; }

            oldObj = SelectObject(memDc, hBmp);
            SetStretchBltMode(memDc, 4); // HALFTONE
            SetBrushOrgEx(memDc, 0, 0, IntPtr.Zero);
            bool bltOk = (dstW == srcW && dstH == srcH)
                ? BitBlt(memDc, 0, 0, dstW, dstH, fullDc, 0, 0, Srccopy)
                : StretchBlt(memDc, 0, 0, dstW, dstH, fullDc, 0, 0, srcW, srcH, Srccopy);

            if (!bltOk) { error = $"STRETCHBLT_FAIL:{Marshal.GetLastWin32Error()}"; return null; }

            int byteCount = dstW * dstH * 4;
            byte[] pixels = new byte[byteCount];
            Marshal.Copy(bitsPtr, pixels, 0, byteCount);
            for (int i = 3; i < byteCount; i += 4)
            {
                pixels[i] = 255;
            }
            return pixels;
        }
        finally
        {
            if (memDc != IntPtr.Zero && oldObj != IntPtr.Zero) SelectObject(memDc, oldObj);
            if (hBmp != IntPtr.Zero) DeleteObject(hBmp);
            if (memDc != IntPtr.Zero) DeleteDC(memDc);
            if (fullDc != IntPtr.Zero && oldFullObj != IntPtr.Zero) SelectObject(fullDc, oldFullObj);
            if (fullBmp != IntPtr.Zero) DeleteObject(fullBmp);
            if (fullDc != IntPtr.Zero) DeleteDC(fullDc);
            ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    public static async Task<byte[]?> EncodeBgraToJpegAsync(
        byte[] bgraPixels,
        int width,
        int height,
        double quality,
        CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        using var outStream = new InMemoryRandomAccessStream();
        var props = new BitmapPropertySet
        {
            { "ImageQuality", new BitmapTypedValue((float)Math.Clamp(quality, 0.2, 0.9), Windows.Foundation.PropertyType.Single) }
        };

        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, outStream, props);
        encoder.SetPixelData(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Premultiplied,
            (uint)width,
            (uint)height,
            96.0,
            96.0,
            bgraPixels);
        await encoder.FlushAsync();

        outStream.Seek(0);
        uint size = (uint)outStream.Size;
        if (size == 0 || size > 4 * 1024 * 1024) return null;
        byte[] result = new byte[size];
        using (var reader = new DataReader(outStream.GetInputStreamAt(0)))
        {
            await reader.LoadAsync(size);
            reader.ReadBytes(result);
        }
        return result;
    }
}
