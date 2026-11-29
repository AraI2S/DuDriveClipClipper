# Baidu Pan Clipboard Cleaner v1.0.2
# Windows PowerShell 5.1, .NET Framework 4.x, Windows 10/11
# Start using Start.vbs for a windowless background tray application.
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'

# Reuse the v1.0.0 mutex so old and new versions cannot run together.
$mutex = $null
$ownsMutex = $false
try {
    if (-not $SelfTest) {
        $mutex = [System.Threading.Mutex]::new($true, 'Local\BaiduPanClipboardCleaner_v1_0', [ref]$ownsMutex)
        if (-not $ownsMutex) { return }
    }

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $source = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Diagnostics;
using System.Threading.Tasks;
using System.Text;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;

namespace BaiduPanClipboardCleaner
{
    internal static class Win32
    {
        internal const int WM_CLIPBOARDUPDATE = 0x031D;

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool AddClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll")]
        internal static extern uint GetClipboardSequenceNumber();

        [DllImport("user32.dll", EntryPoint = "SetProcessDpiAwarenessContext", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("user32.dll", SetLastError = true)]
        internal static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);
    }

    // Native clipboard transaction: check the sequence while holding the clipboard lock.
    // Preallocate both strings before clearing the clipboard; restore original on write failure.
    internal static class NativeClipboard
    {
        private const uint UnicodeText = 13;
        private const uint Moveable = 2;
        [DllImport("user32.dll", SetLastError = true)] private static extern bool OpenClipboard(IntPtr hwnd);
        [DllImport("user32.dll", SetLastError = true)] private static extern bool CloseClipboard();
        [DllImport("user32.dll", SetLastError = true)] private static extern bool EmptyClipboard();
        [DllImport("user32.dll", SetLastError = true)] private static extern IntPtr SetClipboardData(uint format, IntPtr data);
        [DllImport("user32.dll")] private static extern IntPtr GetClipboardData(uint format);
        [DllImport("user32.dll")] private static extern bool IsClipboardFormatAvailable(uint format);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RegisterClipboardFormat(string name);
        [DllImport("user32.dll")] private static extern IntPtr GetClipboardOwner();
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr GlobalLock(IntPtr mem);
        [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(IntPtr mem);
        [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr mem);
        [DllImport("kernel32.dll")] private static extern UIntPtr GlobalSize(IntPtr mem);
        private static readonly uint History = RegisterClipboardFormat("CanIncludeInClipboardHistory");
        private static readonly uint Cloud = RegisterClipboardFormat("CanUploadToCloudClipboard");
        private static readonly uint Exclude = RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing");
        private static readonly uint Ignore = RegisterClipboardFormat("Clipboard Viewer Ignore");

        private static bool Denies(uint format)
        {
            if (format == 0 || !IsClipboardFormatAvailable(format)) return false;
            IntPtr h = GetClipboardData(format);
            if (h == IntPtr.Zero || GlobalSize(h).ToUInt64() < 4) return true;
            IntPtr ptr = GlobalLock(h);
            if (ptr == IntPtr.Zero) return true;
            try { return Marshal.ReadInt32(ptr) != 1; }
            finally { GlobalUnlock(h); }
        }
        private static bool Excluded()
        {
            return (Exclude != 0 && IsClipboardFormatAvailable(Exclude)) ||
                   (Ignore != 0 && IsClipboardFormatAvailable(Ignore)) || Denies(History);
        }
        internal static bool HistoryOwner()
        {
            IntPtr owner = GetClipboardOwner();
            if (owner == IntPtr.Zero) return false;
            uint pid;
            GetWindowThreadProcessId(owner, out pid);
            if (pid == 0) return false;
            try
            {
                using (Process p = Process.GetProcessById((int)pid))
                {
                    string name = p.ProcessName.ToLowerInvariant();
                    return name == "textinputhost" || name == "shellexperiencehost" ||
                           name == "clipboard" || name == "clipboardsvc" ||
                           name == "windowsinternal.composableshell.experiences.textinput.inputapp" ||
                           name == "svchost" || name == "explorer" || name == "inputapp";
                }
            }
            catch { return false; }
        }
        internal static bool Eligible(IntPtr hwnd, uint sequence)
        {
            if (!OpenClipboard(hwnd)) throw new ExternalException("Clipboard busy");
            try { return Win32.GetClipboardSequenceNumber() == sequence && !Excluded(); }
            finally { CloseClipboard(); }
        }
        private static IntPtr Allocate(byte[] bytes)
        {
            IntPtr mem = GlobalAlloc(Moveable, new UIntPtr((uint)bytes.Length));
            if (mem == IntPtr.Zero) throw new ExternalException("Clipboard allocation failed");
            IntPtr ptr = GlobalLock(mem);
            if (ptr == IntPtr.Zero) { GlobalFree(mem); throw new ExternalException("Clipboard lock failed"); }
            try { Marshal.Copy(bytes, 0, ptr, bytes.Length); }
            finally { GlobalUnlock(mem); }
            return mem;
        }
        private static bool Transfer(uint format, ref IntPtr h)
        {
            if (format == 0 || h == IntPtr.Zero || SetClipboardData(format, h) == IntPtr.Zero) return false;
            h = IntPtr.Zero; // ownership transferred to Windows
            return true;
        }
        private static void Free(IntPtr h) { if (h != IntPtr.Zero) GlobalFree(h); }
        internal static bool Replace(IntPtr hwnd, uint expected, string original, string text, bool restore, out uint writtenSequence)
        {
            writtenSequence = 0;
            IntPtr data = IntPtr.Zero, backup = IntPtr.Zero, history = IntPtr.Zero, cloud = IntPtr.Zero;
            try
            {
                data = Allocate(Encoding.Unicode.GetBytes(text + "\0"));
                backup = Allocate(Encoding.Unicode.GetBytes(original + "\0"));
                history = Allocate(BitConverter.GetBytes(restore ? 0 : 1));
                cloud = Allocate(BitConverter.GetBytes(0));
                if (!OpenClipboard(hwnd)) throw new ExternalException("Clipboard busy");
                try
                {
                    if (Win32.GetClipboardSequenceNumber() != expected || (!restore && Excluded())) return false;
                    bool noCloud = restore || Denies(Cloud);
                    // Reading delayed formats can change the sequence: check again under lock.
                    if (Win32.GetClipboardSequenceNumber() != expected) return false;
                    if (!EmptyClipboard()) throw new ExternalException("Clipboard clear failed");
                    if (!Transfer(UnicodeText, ref data))
                    {
                        Transfer(UnicodeText, ref backup);
                        if (noCloud) Transfer(Cloud, ref cloud);
                        throw new ExternalException("Clipboard write failed");
                    }
                    Transfer(History, ref history);
                    if (noCloud) Transfer(Cloud, ref cloud);
                    writtenSequence = Win32.GetClipboardSequenceNumber();
                    return true;
                }
                finally { CloseClipboard(); }
            }
            finally { Free(data); Free(backup); Free(history); Free(cloud); }
        }
    }

    public static class Cleaner
    {
        // Deliberately match only the Baidu Pan /s/ share URL form, never similar-looking domains.
        // A share ID begins with '1' and is at least eight URL-safe characters long.
        private static readonly Regex LinkPattern = new Regex(
            @"(?<![A-Za-z0-9_.@/-])(?:https?://)?(?:www\.)?pan\.baidu\.com/s/(?<id>1[A-Za-z0-9_-]{7,79})(?![A-Za-z0-9_-])(?:\?(?<query>[A-Za-z0-9._~%=&+\-]*))?",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static readonly Regex QueryCodePattern = new Regex(
            @"(?:^|&)pwd=(?<code>[A-Za-z0-9]{1,16})(?=$|[&.,;])",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static readonly Regex QueryCodeKeyPattern = new Regex(
            @"(?:^|&)pwd=", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

        private static readonly Regex DescriptionCodePattern = new Regex(
            @"(?:提取码|提取密码|访问码|访问密码)\s*[:：]\s*(?<code>[A-Za-z0-9]{4,8})(?![A-Za-z0-9])",
            RegexOptions.CultureInvariant | RegexOptions.Compiled);

        // Return null to mean "leave the clipboard untouched".
        public static string Normalize(string input)
        {
            if (String.IsNullOrEmpty(input) || input.Length > 65536) return null;

            MatchCollection links = LinkPattern.Matches(input);
            // Choosing one link out of several would silently lose data.
            if (links.Count != 1) return null;

            Match link = links[0];
            string id = link.Groups["id"].Value;
            string query = link.Groups["query"].Success ? link.Groups["query"].Value : String.Empty;

            MatchCollection queryCodes = QueryCodePattern.Matches(query);
            MatchCollection queryCodeKeys = QueryCodeKeyPattern.Matches(query);
            if (queryCodeKeys.Count > 1) return null;
            // Avoid removing an unrecognized or malformed existing password.
            if (queryCodeKeys.Count == 1 && queryCodes.Count != 1) return null;

            string urlCode = queryCodes.Count == 1 ? queryCodes[0].Groups["code"].Value : null;

            MatchCollection descriptionCodes = DescriptionCodePattern.Matches(input);
            string descriptionCode = null;
            foreach (Match item in descriptionCodes)
            {
                string code = item.Groups["code"].Value;
                if (descriptionCode != null && !String.Equals(descriptionCode, code, StringComparison.Ordinal))
                    return null;
                descriptionCode = code;
            }

            // If link and description disagree, do not guess which one is right.
            if (urlCode != null && descriptionCode != null &&
                !String.Equals(urlCode, descriptionCode, StringComparison.Ordinal)) return null;

            string password = urlCode ?? descriptionCode;
            string result = "https://pan.baidu.com/s/" + id;
            if (!String.IsNullOrEmpty(password)) result += "?pwd=" + password;

            return String.Equals(result, input, StringComparison.Ordinal) ? null : result;
        }
    }

    internal sealed class ClipboardWindow : NativeWindow, IDisposable
    {
        public event EventHandler Changed;
        private bool registered;

        public ClipboardWindow()
        {
            CreateParams cp = new CreateParams();
            cp.Caption = "BaiduPanClipboardCleaner Message Window";
            CreateHandle(cp);

            if (!Win32.AddClipboardFormatListener(Handle))
            {
                int code = Marshal.GetLastWin32Error();
                DestroyHandle();
                throw new Win32Exception(code, "Cannot register clipboard listener");
            }
            registered = true;
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == Win32.WM_CLIPBOARDUPDATE)
            {
                EventHandler handler = Changed;
                if (handler != null) handler(this, EventArgs.Empty);
                m.Result = IntPtr.Zero;
                return;
            }
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (registered)
            {
                Win32.RemoveClipboardFormatListener(Handle);
                registered = false;
            }
            if (Handle != IntPtr.Zero) DestroyHandle();
        }
    }

    // Standalone PNG tray icon support. All operations run on the WinForms STA thread.
    internal static class TrayPng
    {
        private const int MaxDimension = 4096;
        private const long MaxFileBytes = 32L * 1024 * 1024;
        private static readonly byte[] Header = { 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82 };

        // A missing file is different from an unreadable or broken file. The latter
        // must not silently discard the currently working icon or try a lower priority file.
        internal static Bitmap Load(string root)
        {
            foreach (string name in new string[] { "Icon.png", "Icon" })
            {
                FileStream stream;
                try { stream = new FileStream(Path.Combine(root, name), FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete); }
                catch (FileNotFoundException) { continue; }
                catch (DirectoryNotFoundException) { continue; }
                using (stream)
                {
                    if (stream.Length < 24 || stream.Length > MaxFileBytes) throw new InvalidDataException("PNG 文件大小超出限制或文件不完整");
                    byte[] head = new byte[24];
                    int read = 0;
                    while (read < head.Length)
                    {
                        int n = stream.Read(head, read, head.Length - read);
                        if (n == 0) throw new EndOfStreamException();
                        read += n;
                    }
                    for (int i = 0; i < Header.Length; i++)
                        if (head[i] != Header[i]) throw new InvalidDataException("文件不是有效的 PNG");
                    uint w = BigEndian(head, 16), h = BigEndian(head, 20);
                    if (w == 0 || h == 0 || w > MaxDimension || h > MaxDimension)
                        throw new InvalidDataException("PNG 尺寸超出 4096 × 4096 限制");
                    stream.Position = 0;
                    using (Image decoded = Image.FromStream(stream, false, true))
                    {
                        if (decoded.RawFormat.Guid != ImageFormat.Png.Guid || decoded.Width != (int)w || decoded.Height != (int)h)
                            throw new InvalidDataException("PNG 图像格式或尺寸无效");
                        // Draw into our own bitmap while the decoder stream is open.
                        // After returning, no decoder or file handle is retained.
                        Bitmap copy = new Bitmap((int)w, (int)h, PixelFormat.Format32bppPArgb);
                        try
                        {
                            using (Graphics g = Graphics.FromImage(copy))
                            {
                                g.CompositingMode = CompositingMode.SourceCopy;
                                g.DrawImage(decoded, new Rectangle(0, 0, copy.Width, copy.Height), 0, 0, decoded.Width, decoded.Height, GraphicsUnit.Pixel);
                            }
                            return copy;
                        }
                        catch { copy.Dispose(); throw; }
                    }
                }
            }
            return null;
        }
        private static uint BigEndian(byte[] bytes, int p)
        {
            return ((uint)bytes[p] << 24) | ((uint)bytes[p + 1] << 16) | ((uint)bytes[p + 2] << 8) | bytes[p + 3];
        }

        internal static Bitmap Render(Bitmap source, Size size)
        {
            Bitmap canvas = new Bitmap(size.Width, size.Height, PixelFormat.Format32bppPArgb);
            try
            {
                double scale = Math.Min((double)size.Width / source.Width, (double)size.Height / source.Height);
                int w = Math.Max(1, Math.Min(size.Width, (int)Math.Round(source.Width * scale)));
                int h = Math.Max(1, Math.Min(size.Height, (int)Math.Round(source.Height * scale)));
                Rectangle target = new Rectangle((size.Width - w) / 2, (size.Height - h) / 2, w, h);
                using (Graphics g = Graphics.FromImage(canvas))
                using (ImageAttributes attrs = new ImageAttributes())
                {
                    g.Clear(Color.Transparent);
                    g.CompositingMode = CompositingMode.SourceCopy;
                    g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                    g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                    attrs.SetWrapMode(WrapMode.TileFlipXY);
                    g.DrawImage(source, target, 0, 0, source.Width, source.Height, GraphicsUnit.Pixel, attrs);
                }
                return canvas;
            }
            catch { canvas.Dispose(); throw; }
        }
    }

    internal sealed class OwnedTrayIcon : IDisposable
    {
        [StructLayout(LayoutKind.Sequential)]
        internal struct BitmapInfo
        {
            public uint size;
            public int width, height;
            public ushort planes, bitCount;
            public uint compression, sizeImage;
            public int xPels, yPels;
            public uint clrUsed, clrImportant;
            public uint color0, color1;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct IconInfo
        {
            [MarshalAs(UnmanagedType.Bool)] public bool isIcon;
            public uint xHotspot, yHotspot;
            public IntPtr mask, color;
        }
        [DllImport("gdi32.dll", SetLastError = true)]
        internal static extern IntPtr CreateDIBSection(IntPtr dc, ref BitmapInfo info, uint usage, out IntPtr bits, IntPtr section, uint offset);
        [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool DeleteObject(IntPtr handle);
        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr CreateIconIndirect(ref IconInfo info);
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool DestroyIcon(IntPtr handle);

        private IntPtr handle;
        internal Icon Value { get; private set; }
        private OwnedTrayIcon(IntPtr h)
        {
            // FromHandle is non-owning; retain the native handle until NotifyIcon
            // has switched away from it. Dispose the wrapper and DestroyIcon once.
            Value = Icon.FromHandle(h);
            handle = h;
        }
        internal static OwnedTrayIcon Create(Bitmap bitmap)
        {
            int w = bitmap.Width, h = bitmap.Height;
            IntPtr color = IntPtr.Zero, mask = IntPtr.Zero, icon = IntPtr.Zero;
            try
            {
                BitmapInfo ci = new BitmapInfo { size = 40, width = w, height = -h, planes = 1, bitCount = 32 };
                IntPtr colorBits;
                color = CreateDIBSection(IntPtr.Zero, ref ci, 0, out colorBits, IntPtr.Zero, 0);
                if (color == IntPtr.Zero || colorBits == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                BitmapInfo mi = new BitmapInfo { size = 40, width = w, height = -h, planes = 1, bitCount = 1, clrUsed = 2, color1 = 0x00FFFFFF };
                IntPtr maskBits;
                mask = CreateDIBSection(IntPtr.Zero, ref mi, 0, out maskBits, IntPtr.Zero, 0);
                if (mask == IntPtr.Zero || maskBits == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                int maskStride = ((w + 31) / 32) * 4;
                byte[] maskData = new byte[maskStride * h];
                byte[] row = new byte[w * 4];
                BitmapData pixels = bitmap.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
                try
                {
                    for (int y = 0; y < h; y++)
                    {
                        Marshal.Copy(IntPtr.Add(pixels.Scan0, y * pixels.Stride), row, 0, row.Length);
                        // Win32 alpha icons use premultiplied BGRA; keep transparent pixels
                        // transparent even in the legacy AND-mask rendering path.
                        for (int x = 0; x < w; x++)
                            if (row[x * 4 + 3] == 0) maskData[y * maskStride + x / 8] |= (byte)(0x80 >> (x % 8));
                        Marshal.Copy(row, 0, IntPtr.Add(colorBits, y * row.Length), row.Length);
                    }
                }
                finally { bitmap.UnlockBits(pixels); }
                Marshal.Copy(maskData, 0, maskBits, maskData.Length);
                IconInfo ii = new IconInfo { isIcon = true, color = color, mask = mask };
                icon = CreateIconIndirect(ref ii);
                if (icon == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                OwnedTrayIcon result = new OwnedTrayIcon(icon);
                icon = IntPtr.Zero;
                return result;
            }
            finally
            {
                if (icon != IntPtr.Zero) DestroyIcon(icon);
                if (mask != IntPtr.Zero) DeleteObject(mask);
                if (color != IntPtr.Zero) DeleteObject(color);
            }
        }
        public void Dispose()
        {
            if (handle == IntPtr.Zero) return;
            IntPtr old = handle;
            handle = IntPtr.Zero;
            try { if (Value != null) Value.Dispose(); }
            finally { Value = null; DestroyIcon(old); }
        }
    }

    internal static class TrayDpi
    {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindow(string className, string windowName);
        [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern uint GetDpiForSystem();
        [DllImport("user32.dll")] private static extern int GetSystemMetricsForDpi(int index, uint dpi);
        [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
        internal static Size CurrentSize()
        {
            const int CX = 49, CY = 50; // SM_CXSMICON / SM_CYSMICON
            try
            {
                IntPtr tray = FindWindow("Shell_TrayWnd", null);
                uint dpi = tray == IntPtr.Zero ? 0 : GetDpiForWindow(tray);
                if (dpi == 0) dpi = GetDpiForSystem();
                int w = GetSystemMetricsForDpi(CX, dpi == 0 ? 96U : dpi);
                int h = GetSystemMetricsForDpi(CY, dpi == 0 ? 96U : dpi);
                if (w > 0 && h > 0) return new Size(Math.Min(256, w), Math.Min(256, h));
            }
            catch (EntryPointNotFoundException) { }
            catch (DllNotFoundException) { }
            int fallbackW = GetSystemMetrics(CX), fallbackH = GetSystemMetrics(CY);
            return new Size(fallbackW > 0 ? Math.Min(256, fallbackW) : 16, fallbackH > 0 ? Math.Min(256, fallbackH) : 16);
        }
    }

    internal enum IconReloadResult { Custom, Default, Failed }
    internal sealed class TrayIconController : IDisposable
    {
        private readonly NotifyIcon tray;
        private readonly string root;
        private readonly Timer dpiTimer;
        private Bitmap source;
        private OwnedTrayIcon current;
        private Size renderedSize;
        internal bool IsCustom { get { return current != null; } }
        internal string LastError { get; private set; }
        internal TrayIconController(NotifyIcon tray, string root)
        {
            this.tray = tray;
            this.root = root;
            dpiTimer = new Timer();
            dpiTimer.Interval = 2000;
            dpiTimer.Tick += OnDpiTick;
        }
        internal IconReloadResult Reload()
        {
            Bitmap candidate = null;
            OwnedTrayIcon next = null;
            try
            {
                candidate = TrayPng.Load(root);
                if (candidate == null)
                {
                    Assign(SystemIcons.Information);
                    ReleaseCurrent();
                    dpiTimer.Stop();
                    LastError = null;
                    return IconReloadResult.Default;
                }
                Size size = TrayDpi.CurrentSize();
                using (Bitmap render = TrayPng.Render(candidate, size)) next = OwnedTrayIcon.Create(render);
                // Transactional swap: leave the old source and handle intact until the new one is assigned.
                Assign(next.Value);
                ReleaseCurrent();
                current = next; next = null;
                source = candidate; candidate = null;
                renderedSize = size;
                dpiTimer.Start();
                LastError = null;
                return IconReloadResult.Custom;
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                return IconReloadResult.Failed;
            }
            finally
            {
                if (next != null) next.Dispose();
                if (candidate != null) candidate.Dispose();
            }
        }
        private void Assign(Icon next)
        {
            Icon previous = tray.Icon;
            try { tray.Icon = next; }
            catch
            {
                // NotifyIcon may already have assigned its managed field before the shell call fails.
                try { tray.Icon = previous; } catch { }
                throw;
            }
        }
        private void OnDpiTick(object sender, EventArgs e)
        {
            if (source == null) return;
            try { RefreshSize(TrayDpi.CurrentSize()); }
            catch { /* Keep the last valid icon; retry on a later tick. */ }
        }
        internal void RefreshSize(Size size)
        {
            if (source == null || size == renderedSize) return;
            OwnedTrayIcon next = null;
            try
            {
                using (Bitmap render = TrayPng.Render(source, size)) next = OwnedTrayIcon.Create(render);
                Assign(next.Value);
                OwnedTrayIcon old = current;
                current = next; next = null;
                renderedSize = size;
                if (old != null) old.Dispose();
            }
            finally { if (next != null) next.Dispose(); }
        }
        private void ReleaseCurrent()
        {
            if (current != null) { current.Dispose(); current = null; }
            if (source != null) { source.Dispose(); source = null; }
        }
        public void Dispose()
        {
            dpiTimer.Stop();
            dpiTimer.Dispose();
            // Caller hides/disposes NotifyIcon before disposing its custom resources.
            ReleaseCurrent();
        }
    }

    // Runs only from SelfTest.cmd. Test images are temporary and are never installed.
    public static class TrayIconSelfTest
    {
        [DllImport("user32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool DrawIconEx(IntPtr dc, int x, int y, IntPtr icon, int cx, int cy, uint step, IntPtr brush, uint flags);
        private static void Check(bool condition, string name)
        {
            if (!condition) throw new InvalidOperationException("Icon self-test failed: " + name);
            Console.WriteLine("[PASS] " + name);
        }
        private static void WritePng(string path, Color color, int w, int h)
        {
            using (Bitmap b = new Bitmap(w, h, PixelFormat.Format32bppArgb))
            {
                using (Graphics g = Graphics.FromImage(b)) g.Clear(color);
                b.Save(path, ImageFormat.Png);
            }
        }
        [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
        [DllImport("gdi32.dll", SetLastError = true)] private static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
        [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool DeleteDC(IntPtr dc);
        [DllImport("gdi32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GdiFlush();
        private static Bitmap PaintIcon(Icon icon, Color background)
        {
            int w = icon.Width, h = icon.Height;
            IntPtr dc = IntPtr.Zero, dib = IntPtr.Zero, old = IntPtr.Zero;
            try
            {
                dc = CreateCompatibleDC(IntPtr.Zero);
                if (dc == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                OwnedTrayIcon.BitmapInfo info = new OwnedTrayIcon.BitmapInfo { size = 40, width = w, height = -h, planes = 1, bitCount = 32 };
                IntPtr bits;
                dib = OwnedTrayIcon.CreateDIBSection(dc, ref info, 0, out bits, IntPtr.Zero, 0);
                if (dib == IntPtr.Zero || bits == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                old = SelectObject(dc, dib);
                if (old == IntPtr.Zero || old == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
                int[] data = new int[w * h];
                for (int i = 0; i < data.Length; i++) data[i] = background.ToArgb();
                Marshal.Copy(data, 0, bits, data.Length);
                if (!DrawIconEx(dc, 0, 0, icon.Handle, w, h, 0, IntPtr.Zero, 3))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                GdiFlush();
                Marshal.Copy(bits, data, 0, data.Length);
                Bitmap result = new Bitmap(w, h, PixelFormat.Format32bppRgb);
                try
                {
                    for (int y = 0; y < h; y++)
                        for (int x = 0; x < w; x++) result.SetPixel(x, y, Color.FromArgb(data[y * w + x] | unchecked((int)0xFF000000)));
                    return result;
                }
                catch { result.Dispose(); throw; }
            }
            finally
            {
                if (dc != IntPtr.Zero && old != IntPtr.Zero && old != new IntPtr(-1)) SelectObject(dc, old);
                if (dc != IntPtr.Zero) DeleteDC(dc);
                if (dib != IntPtr.Zero) OwnedTrayIcon.DeleteObject(dib);
            }
        }
        public static void Run()
        {
            string root = Path.Combine(Path.GetTempPath(), "DuDriveClipClipper-IconTest-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            string preferred = Path.Combine(root, "Icon.png"), alternate = Path.Combine(root, "Icon");
            NotifyIcon tray = null;
            TrayIconController controller = null;
            try
            {
                tray = new NotifyIcon();
                tray.Icon = SystemIcons.Information;
                controller = new TrayIconController(tray, root);
                Check(controller.Reload() == IconReloadResult.Default && !controller.IsCustom, "Missing files: default icon");
                WritePng(alternate, Color.FromArgb(128, 255, 0, 0), 64, 32);
                Check(controller.Reload() == IconReloadResult.Custom && controller.IsCustom, "Extensionless PNG loads");
                using (Bitmap src = TrayPng.Load(root))
                using (Bitmap render = TrayPng.Render(src, new Size(32, 32)))
                {
                    Color center = render.GetPixel(16, 16);
                    Check(render.Width == 32 && render.Height == 32 && render.GetPixel(16, 2).A == 0 &&
                        render.GetPixel(16, 29).A == 0 && render.GetPixel(3, 16).A > 100,
                        "Aspect ratio, centering and transparent padding");
                    Check(center.A >= 124 && center.A <= 132 && center.R >= 245, "Premultiplied alpha rendering");
                    using (OwnedTrayIcon native = OwnedTrayIcon.Create(render))
                    using (Bitmap dark = PaintIcon(native.Value, Color.Black))
                    using (Bitmap light = PaintIcon(native.Value, Color.White))
                    {
                        Color d = dark.GetPixel(16, 16), l = light.GetPixel(16, 16);
                        Check(native.Value.Size == new Size(32, 32) && dark.GetPixel(16, 2).ToArgb() == Color.Black.ToArgb() &&
                            light.GetPixel(16, 2).ToArgb() == Color.White.ToArgb() && d.R >= 112 && d.R <= 144 && d.G <= 10 &&
                            l.R >= 240 && l.G >= 112 && l.G <= 144,
                            "Native HICON: transparency and semi-transparent pixels on black/white");
                    }
                }
                using (FileStream exclusive = new FileStream(alternate, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                {
                    Icon previous = tray.Icon;
                    Check(controller.Reload() == IconReloadResult.Failed && Object.ReferenceEquals(tray.Icon, previous),
                        "File unlocked after loading; temporary write lock retains old icon");
                }
                WritePng(preferred, Color.Blue, 32, 64);
                using (Bitmap src = TrayPng.Load(root)) Check(src.GetPixel(16, 32).B >= 250, "Icon.png takes priority");
                Check(controller.Reload() == IconReloadResult.Custom, "Replace valid icon without restarting");
                Icon prior = tray.Icon;
                File.WriteAllText(preferred, "this is not a PNG");
                Check(controller.Reload() == IconReloadResult.Failed && controller.IsCustom && Object.ReferenceEquals(prior, tray.Icon),
                    "Corrupt preferred file keeps current icon; no silent fallback");
                // DPI rerender must use cached source even when files are corrupt or missing.
                controller.RefreshSize(new Size(24, 24));
                Check(tray.Icon.Size == new Size(24, 24) && controller.IsCustom, "DPI resize to 24 px from cached source");
                controller.RefreshSize(new Size(40, 40));
                Check(tray.Icon.Size == new Size(40, 40) && controller.IsCustom, "DPI resize to 40 px from cached source");
                File.Delete(preferred);
                Check(controller.Reload() == IconReloadResult.Custom, "Fallback to extensionless PNG when preferred file removed");
                bool repeated = true;
                for (int i = 0; i < 20; i++) if (controller.Reload() != IconReloadResult.Custom) repeated = false;
                Check(repeated && controller.IsCustom, "20 successive reloads");
                File.Delete(alternate);
                Check(controller.Reload() == IconReloadResult.Default && !controller.IsCustom, "Both files removed: return to default icon");
                File.WriteAllText(preferred, "bad PNG");
                prior = tray.Icon;
                Check(controller.Reload() == IconReloadResult.Failed && !controller.IsCustom && Object.ReferenceEquals(prior, tray.Icon),
                    "Bad PNG on default icon: default retained");
            }
            finally
            {
                try { if (tray != null) tray.Dispose(); }
                finally
                {
                    try { if (controller != null) controller.Dispose(); }
                    finally { Directory.Delete(root, true); }
                }
            }
        }
    }

    public sealed class TrayApp : ApplicationContext
    {
        private readonly ClipboardWindow listener;
        private readonly Timer timer;
        private readonly NotifyIcon icon;
        private readonly TrayIconController trayIcons;
        private readonly ToolStripMenuItem reloadIconItem;
        private readonly ContextMenuStrip menu;
        private readonly ToolStripMenuItem pauseItem;
        private bool paused;
        private bool manual;
        private int retries;
        private readonly Func<bool> historyEnabled;
        private readonly Func<Task> beginHistory;
        private readonly Func<Task, Task> beginTopText;
        private Task historyTask;
        private int phase;
        private uint sequence, handledSequence;
        private string pendingInput, pendingOutput, lastOriginal;
        private long deadline;
        private bool warned;
        private readonly ToolStripMenuItem restoreItem;
        private readonly ToolStripMenuItem statusItem;

        public TrayApp(Func<bool> enabled, Func<Task> history, Func<Task, Task> topText, string root)
        {
            historyEnabled = enabled; beginHistory = history; beginTopText = topText;
            timer = new Timer();
            timer.Interval = 35;
            timer.Tick += OnTimerTick;
            listener = new ClipboardWindow();
            listener.Changed += OnClipboardChanged;

            menu = new ContextMenuStrip();
            menu.ShowItemToolTips = true;
            statusItem = new ToolStripMenuItem("等待复制百度网盘分享文本");
            statusItem.Enabled = false;
            menu.Items.Add(statusItem);
            menu.Items.Add(new ToolStripSeparator());
            pauseItem = new ToolStripMenuItem("暂停自动清理");
            pauseItem.Click += OnTogglePause;
            menu.Items.Add(pauseItem);
            ToolStripMenuItem cleanNowItem = new ToolStripMenuItem("立即清理当前剪贴板");
            cleanNowItem.Click += OnCleanNow;
            menu.Items.Add(cleanNowItem);
            restoreItem = new ToolStripMenuItem("恢复上次清理前的原文");
            restoreItem.Enabled = false;
            restoreItem.Click += OnRestore;
            menu.Items.Add(restoreItem);
            menu.Items.Add(new ToolStripSeparator());
            reloadIconItem = new ToolStripMenuItem("重新加载图标");
            reloadIconItem.Click += OnReloadIcon;
            menu.Items.Add(reloadIconItem);
            menu.Items.Add(new ToolStripSeparator());
            ToolStripMenuItem exitItem = new ToolStripMenuItem("退出");
            exitItem.Click += OnExit;
            menu.Items.Add(exitItem);
            icon = new NotifyIcon();
            icon.Icon = SystemIcons.Information;
            icon.ContextMenuStrip = menu;
            icon.Text = "百度网盘剪贴板清理（运行中）";
            trayIcons = new TrayIconController(icon, root);
            UpdateIconFeedback(trayIcons.Reload(), false);
            icon.Visible = true;
            // Only react to new copies; do not destroy a restored history item at startup.
        }

        private void OnClipboardChanged(object sender, EventArgs e)
        {
            uint now = Win32.GetClipboardSequenceNumber();
            if (paused || now == handledSequence || (phase != 0 && now == sequence)) return;
            Schedule(false);
        }

        private void Schedule(bool force)
        {
            timer.Stop();
            historyTask = null;
            pendingInput = pendingOutput = null;
            sequence = Win32.GetClipboardSequenceNumber();
            phase = 1;
            manual = force;
            retries = 0;
            deadline = Stopwatch.GetTimestamp() + Stopwatch.Frequency * 3;
            Later(35);
        }
        private void Later(int ms) { timer.Stop(); timer.Interval = ms; timer.Start(); }
        private void Finish(string status)
        {
            timer.Stop();
            handledSequence = sequence;
            phase = 0;
            historyTask = null;
            pendingInput = pendingOutput = null;
            if (status != null) statusItem.Text = status;
        }
        private void Preserve(string status)
        {
            Finish(status);
            if (!warned)
            {
                warned = true;
                icon.ShowBalloonTip(3000, "原文已保留", status + "。请确认 Win+V 剪贴板历史已开启。", ToolTipIcon.Info);
            }
        }
        private bool Expired() { return Stopwatch.GetTimestamp() >= deadline; }
        private void StartHistoryQuery()
        {
            historyTask = beginHistory();
            phase = 2;
            Later(25);
        }
        private void OnTimerTick(object sender, EventArgs e)
        {
            timer.Stop();
            if (phase == 0 || (paused && !manual)) return;
            if (Win32.GetClipboardSequenceNumber() != sequence) { Schedule(manual && paused); return; }
            if (Expired()) { Preserve("未确认原文已进入历史，未清理"); return; }
            try
            {
                if (phase == 1)
                {
                    // Win+V selections commonly come from these Windows shell processes.
                    // Preserve them so selecting the original can actually paste the original.
                    if (!manual && NativeClipboard.HistoryOwner()) { Finish(null); return; }
                    string input = Clipboard.GetText();
                    if (Win32.GetClipboardSequenceNumber() != sequence) { Schedule(manual && paused); return; }
                    string output = Cleaner.Normalize(input);
                    if (output == null) { Finish(null); return; }
                    if (!NativeClipboard.Eligible(listener.Handle, sequence)) { Finish(null); return; }
                    pendingInput = input; pendingOutput = output;
                    if (!historyEnabled()) { Preserve("剪贴板历史未开启或不可用，未清理"); return; }
                    StartHistoryQuery();
                    return;
                }
                if (phase == 2 || phase == 3)
                {
                    if (historyTask == null) { Preserve("无法访问剪贴板历史，未清理"); return; }
                    if (!historyTask.IsCompleted) { Later(25); return; }
                    if (historyTask.IsFaulted || historyTask.IsCanceled)
                    {
                        // Observe the exception; never replace unconfirmed original data.
                        var ignored = historyTask.Exception;
                        Preserve("读取剪贴板历史失败，未清理"); return;
                    }
                    if (phase == 2)
                    {
                        historyTask = beginTopText(historyTask);
                        if (historyTask == null) { phase = 4; Later(75); return; }
                        phase = 3; Later(25); return;
                    }
                    string top = ((Task<string>)historyTask).Result;
                    if (!String.Equals(top, pendingInput, StringComparison.Ordinal))
                    { phase = 4; historyTask = null; Later(75); return; }
                    phase = 5;
                }
                if (phase == 4) { StartHistoryQuery(); return; }
                if (phase == 5)
                {
                    uint written;
                    if (NativeClipboard.Replace(listener.Handle, sequence, pendingInput, pendingOutput, false, out written))
                    {
                        lastOriginal = pendingInput;
                        restoreItem.Enabled = true;
                        warned = false;
                        sequence = written;
                        Finish("已清理；原文已确认进入历史");
                    }
                    else { Finish(null); }
                }
            }
            catch (ExternalException)
            {
                if (++retries < 12) Later(75);
                else Preserve("剪贴板暂时不可访问，未清理");
            }
            catch (Exception)
            {
                Preserve("历史访问或剪贴板处理失败，未清理");
            }
        }

        private void OnTogglePause(object sender, EventArgs e)
        {
            paused = !paused;
            pauseItem.Checked = paused;
            icon.Text = paused ? "百度网盘剪贴板清理（已暂停）" : "百度网盘剪贴板清理（运行中）";
            timer.Stop(); phase = 0; historyTask = null; pendingInput = pendingOutput = null;
        }
        private void OnCleanNow(object sender, EventArgs e) { Schedule(true); }
        private void OnRestore(object sender, EventArgs e)
        {
            if (lastOriginal == null) return;
            timer.Stop(); phase = 0; historyTask = null; pendingInput = pendingOutput = null;
            try
            {
                uint before = Win32.GetClipboardSequenceNumber();
                string current = Clipboard.GetText();
                uint written;
                if (NativeClipboard.Replace(listener.Handle, before, current, lastOriginal, true, out written))
                { handledSequence = written; statusItem.Text = "已恢复上次原文（不会自动重新清理）"; }
            }
            catch { statusItem.Text = "恢复失败，请从 Win+V 选择原文"; }
        }

        private void OnReloadIcon(object sender, EventArgs e)
        {
            UpdateIconFeedback(trayIcons.Reload(), true);
        }
        private void UpdateIconFeedback(IconReloadResult result, bool notify)
        {
            string message = result == IconReloadResult.Custom ? "已加载自定义 PNG 图标" :
                result == IconReloadResult.Default ? "未找到 Icon.png 或 Icon，已使用默认图标" :
                "加载失败，保留原有效图标：" + trayIcons.LastError;
            reloadIconItem.ToolTipText = message;
            if (notify)
            {
                try { icon.ShowBalloonTip(2500, "重新加载图标", message, result == IconReloadResult.Failed ? ToolTipIcon.Warning : ToolTipIcon.Info); }
                catch { /* Feedback must never interfere with clipboard monitoring. */ }
            }
        }

        private void OnExit(object sender, EventArgs e)
        {
            ExitThread();
        }

        protected override void ExitThreadCore()
        {
            timer.Stop();
            timer.Dispose();
            listener.Dispose();
            try
            {
                icon.Visible = false;
                icon.Dispose();
            }
            finally
            {
                trayIcons.Dispose();
                menu.Dispose();
            }
            base.ExitThreadCore();
        }
    }

    public static class Program
    {
        public static void Start(Func<bool> enabled, Func<Task> history, Func<Task, Task> topText, string root)
        {
            // Per-monitor V2; older Windows versions may not support this API.
            try
            {
                if (!Win32.SetProcessDpiAwarenessContext(new IntPtr(-4)))
                    Win32.SetThreadDpiAwarenessContext(new IntPtr(-4));
            }
            catch (EntryPointNotFoundException) { }
            catch (DllNotFoundException) { }

            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new TrayApp(enabled, history, topText, root));
        }
    }
}
'@

    Add-Type -TypeDefinition $source -ReferencedAssemblies @('System.dll', 'System.Core.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll') -ErrorAction Stop

    if ($SelfTest) {
        $tests = @(
            @{ Name='样例1：链接自带提取码'; Input="通过网盘分享的文件：【海报文件】`n链接: https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD 提取码: ABCD `n--来自百度网盘超级会员v10的分享"; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' },
            @{ Name='样例2：文字中的提取码'; Input="通过网盘分享的文件：【海报文件】`n链接: https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA 提取码: ABCD `n--来自百度网盘超级会员v10的分享"; Expected='https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA?pwd=ABCD' },
            @{ Name='完整 HTTPS 链接保持不变'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' },
            @{ Name='去除额外查询参数'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?from=share&pwd=ABCD&foo=bar'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' },
            @{ Name='全角冒号'; Input='链接：https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA 提取码：a1B2'; Expected='https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA?pwd=a1B2' },
            @{ Name='缺少提取码仍保留链接'; Input='链接: https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA'; Expected='https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA' },
            @{ Name='已规范化的链接不再改写'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' },
            @{ Name='普通文字完全保留'; Input='今天收到了海报设计稿'; Expected='今天收到了海报设计稿' },
            @{ Name='其它网站完全保留'; Input='https://example.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD'; Expected='https://example.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' },
            @{ Name='伪造的相似域名不处理'; Input='https://pan.baidu.com.evil.org/s/19xSckhDr5Fn4mZXUjHMqww'; Expected='https://pan.baidu.com.evil.org/s/19xSckhDr5Fn4mZXUjHMqww' },
            @{ Name='多个分享链接：避免丢数据'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww 和 https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww 和 https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA' },
            @{ Name='提取码冲突：避免猜测'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD 提取码: WXYZ'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD 提取码: WXYZ' },
            @{ Name='提取码不规范：不丢弃原密码'; Input='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=%2B%2B'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=%2B%2B' },
            @{ Name='完整中文标点'; Input='（https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA，提取码：ABCD。）'; Expected='https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA?pwd=ABCD' }
        )
        $tests += @{ Name='无协议链接补 HTTPS'; Input='pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD'; Expected='https://pan.baidu.com/s/19xSckhDr5Fn4mZXUjHMqww?pwd=ABCD' }
        $tests += @{ Name='HTTP 链接升级 HTTPS'; Input='http://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA'; Expected='https://pan.baidu.com/s/1SILi2vdp1fWqd1vQAMjZBA' }
        $passed = 0
        foreach ($case in $tests) {
            $normalized = [BaiduPanClipboardCleaner.Cleaner]::Normalize($case.Input)
            $actual = if ($null -eq $normalized) { $case.Input } else { $normalized }
            if ($actual -ceq $case.Expected -and ($case.Input -cne $case.Expected -or $null -eq $normalized)) {
                Write-Host ("[PASS] " + $case.Name)
                $passed++
            } else {
                Write-Host ("[FAIL] " + $case.Name) -ForegroundColor Red
                Write-Host ("  Actual: " + $actual)
                Write-Host ("  Expect: " + $case.Expected)
            }
        }
        Write-Host "`nTests: $passed / $($tests.Count) passed"
        if ($passed -ne $tests.Count) { exit 1 }
        Write-Host "`nTray icon self-tests:"
        [BaiduPanClipboardCleaner.TrayIconSelfTest]::Run()
        Write-Host "Tray icon self-tests passed."
        exit 0
    }

    # WinRT projections are supplied by Windows PowerShell 5.1 / .NET Framework.
    # The delegates run on the same STA message-loop thread; asynchronous Tasks are
    # polled by the WinForms timer, never synchronously waited on in that thread.
    $script:historyApiAvailable = $false
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $null = [Windows.ApplicationModel.DataTransfer.Clipboard, Windows.ApplicationModel.DataTransfer, ContentType=WindowsRuntime]
        $null = [Windows.ApplicationModel.DataTransfer.ClipboardHistoryItemsResult, Windows.ApplicationModel.DataTransfer, ContentType=WindowsRuntime]
        $script:asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and
            $_.GetGenericArguments().Length -eq 1 -and $_.GetParameters().Length -eq 1 -and
            $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
        if ($null -ne $script:asTask) { $script:historyApiAvailable = $true }
    } catch { }
    $enabled = [Func[bool]] {
        if (-not $script:historyApiAvailable) { return $false }
        return [Windows.ApplicationModel.DataTransfer.Clipboard]::IsHistoryEnabled()
    }
    $history = [Func[System.Threading.Tasks.Task]] {
        $op = [Windows.ApplicationModel.DataTransfer.Clipboard]::GetHistoryItemsAsync()
        $method = $script:asTask.MakeGenericMethod([Windows.ApplicationModel.DataTransfer.ClipboardHistoryItemsResult])
        return $method.Invoke($null, @($op))
    }
    $topText = [Func[System.Threading.Tasks.Task,System.Threading.Tasks.Task]] {
        param($task)
        $result = $task.Result
        if ($result.Status.ToString() -ne 'Success') { throw "History unavailable: $($result.Status)" }
        # Use newest timestamp rather than relying on undocumented collection order.
        $top = $result.Items | Sort-Object -Property Timestamp -Descending | Select-Object -First 1
        if ($null -eq $top -or -not $top.Content.Contains('Text')) { return $null }
        $op = $top.Content.GetTextAsync()
        $method = $script:asTask.MakeGenericMethod([string])
        return $method.Invoke($null, @($op))
    }
    [BaiduPanClipboardCleaner.Program]::Start($enabled, $history, $topText, $PSScriptRoot)
}
catch {
    $details = $_.Exception.ToString()
    if ($SelfTest) {
        Write-Host $details -ForegroundColor Red
        exit 1
    }
    try {
        [System.Windows.Forms.MessageBox]::Show(
            "百度网盘剪贴板清理启动失败：`r`n`r`n$details",
            '百度网盘剪贴板清理',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
    } catch { }
}
finally {
    if ($ownsMutex -and $null -ne $mutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
}
