param([int]$Port = 29441)
$ErrorActionPreference = 'Continue'
$Build = '2026-11-29r'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$PortFile = Join-Path $Root 'port.txt'
$LogFile = Join-Path $Root 'bridge.log'
$script:byeAt = $null
$script:restartAt = $null
$script:procs = @{}
$script:started = Get-Date
# Modal file dialogs must not block the single dispatch loop. Jobs are started in
# their own STA runspace; the web page polls /api/dialog/poll for the result.
$script:dialogJobs = [Hashtable]::Synchronized(@{})
# Vista 风格「选择文件夹」大对话框：系统自带 shell32 的 IFileDialog +
# FOS_PICKFOLDERS，带地址栏 / 搜索 / 大图标 / 新建文件夹，不依赖任何 exe 或
# 第三方 DLL。源码放在桥主体、由 dialog runspace 用 Add-Type 编译；编译或调用
# 失败会自动回退老式树形对话框，**绝不让桥启动失败**。
$script:vistaCs = @"
using System;
using System.Runtime.InteropServices;

[ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IShellItemVista
{
    void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
    void GetParent(out IShellItemVista ppsi);
    void GetDisplayName(uint sigdn, out IntPtr ppszName);
    void GetAttributes(uint mask, out uint attribs);
    void Compare(IShellItemVista psi, uint hint, out int order);
}

[ComImport, Guid("42F85136-DB7E-439C-85F1-E4075D135FC8A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface IFileDialogVista
{
    [PreserveSig] int Show(IntPtr hwndOwner);
    void SetFileTypes(uint c, IntPtr rg);
    void SetFileTypeIndex(uint i);
    void GetFileTypeIndex(out uint i);
    void Advise(IntPtr p, out uint cookie);
    void Unadvise(uint cookie);
    void SetOptions(uint fos);
    void GetOptions(out uint fos);
    void SetDefaultFolder(IShellItemVista psi);
    void SetFolder(IShellItemVista psi);
    void GetFolder(out IShellItemVista ppsi);
    void GetCurrentSelection(out IShellItemVista ppsi);
    void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string n);
    void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string n);
    void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string t);
    void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string t);
    void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string t);
    void GetResult(out IShellItemVista ppsi);
    void AddPlace(IShellItemVista psi, uint fdap);
    void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string e);
    void Close(int hr);
    void SetClientGuid(ref Guid g);
    void ClearClientData();
    void SetFilter(IntPtr p);
}

public static class DlgVistaFolder
{
    /* return 0 = picked, 1 = cancelled, -1 = failed (message in err) */
    public static int Pick(IntPtr hwnd, string title, out string path, out string err)
    {
        path = ""; err = "";
        object raw = null;
        try
        {
            Type t = Type.GetTypeFromCLSID(new Guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7"));
            raw = Activator.CreateInstance(t);
            IFileDialogVista d = (IFileDialogVista)raw;
            uint o;
            d.GetOptions(out o);
            /* FOS_PICKFOLDERS 0x20 | FOS_FORCEFILESYSTEM 0x40 | FOS_NOCHANGEDIR 0x08 */
            d.SetOptions(o | (uint)0x20 | (uint)0x40 | (uint)0x08);
            d.SetTitle(title);
            d.SetOkButtonLabel("选择文件夹");
            int hr = d.Show(hwnd);
            if (hr == unchecked((int)0x800704C7)) return 1;
            if (hr != 0) { err = "0x" + hr.ToString("X8"); return -1; }
            IShellItemVista item;
            d.GetResult(out item);
            IntPtr namePtr;
            /* SIGDN_FILESYSPATH = 0x80058000 */
            item.GetDisplayName(0x80058000, out namePtr);
            if (namePtr == IntPtr.Zero) { err = "empty display name"; return -1; }
            path = Marshal.PtrToStringUni(namePtr);
            Marshal.FreeCoTaskMem(namePtr);
            return 0;
        }
        catch (Exception ex) { err = ex.Message; return -1; }
        finally { if (raw != null) { try { Marshal.ReleaseComObject(raw); } catch { } } }
    }
}
"@
try { Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue } catch { }

function W([string]$m) {
    $line = (Get-Date).ToString('HH:mm:ss') + ' ' + $m
    Write-Host $line
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
}
trap {
    W ('FATAL: ' + $_.Exception.Message)
    W ($_.ScriptStackTrace)
    break
}
W ('bridge starting, build ' + $Build + ', root ' + $Root)
# Old installs kept their data in <root>\<legacy>. New builds use <root>\Launcher.
# Copy once, only when the new folder is absent; the legacy folder is NEVER deleted.
try {
    $legacyName = [char]0x50 + [char]0x43 + [char]0x4C   # legacy third-party folder name
    $legacyData = Join-Path $Root $legacyName
    $newData = Join-Path $Root 'Launcher'
    if (-not (Test-Path -LiteralPath $newData) -and (Test-Path -LiteralPath $legacyData)) {
        Copy-Item -LiteralPath $legacyData -Destination $newData -Recurse -Force -ErrorAction Stop
        W 'legacy data folder copied to Launcher (original kept)'
    }
} catch { W ('legacy data copy skipped: ' + $_.Exception.Message) }

# 单实例：内核 Mutex，随进程释放，不写注册表、不落 exe
try {
    $mutex = [System.Threading.Mutex]::new($true, 'Global\LauncherWebBridge')
    if (-not $mutex.WaitOne(0)) {
        W 'bridge already running (mutex held)'
        W 'This is NOT a crash: another Nearfield bridge owns the global single-instance lock.'
        W 'It may belong to a different folder (e.g. a Release zip next to your repo).'
        W 'Rerun start.bat - it reuses a matching bridge or replaces a stale one automatically.'
        W 'To diagnose a fresh one, close the old bridge first (tray -> Exit local bridge).'
        exit 0
    }
} catch {
    W ('mutex failed: ' + $_.Exception.Message)
}

try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch { W ('WinForms load failed: ' + $_.Exception.Message) }
# Add-Type DLL cache: the C# here-string is compiled on every cold start. Key the
# cached DLL by this script's own SHA1, so any source edit invalidates it. Every
# branch is wrapped: if the cache is missing, stale, unloadable or -OutputAssembly
# is unavailable, the ORIGINAL Add-Type -TypeDefinition path still runs. This is
# deliberately isolated so a cache problem can never stop the bridge from starting.
$script:csText = ''
$script:cacheDll = ''
try {
    $selfHash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA1).Hash.Substring(0, 16)
    $cacheDir = Join-Path $Root 'Launcher\Cache'
    $script:cacheDll = Join-Path $cacheDir ('bridge-' + $selfHash + '.dll')
    $script:cacheDir = $cacheDir
    if (Test-Path -LiteralPath $script:cacheDll) {
        try {
            Add-Type -Path $script:cacheDll -ErrorAction Stop
            if ('BridgeServer' -as [type]) {
                $script:csCached = $true
                W ('in-process C# server loaded from DLL cache (' + $selfHash + ')')
            }
        } catch { W ('DLL cache load failed, recompiling: ' + $_.Exception.Message) }
    }
} catch { }
try {
Add-Type -ErrorAction Stop -TypeDefinition ($script:csText = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public static class RemoteHttp {
    // /api/http 从 PS 同步分发移到 C# 异步层：一个慢上游不再阻塞整条请求队列。
    // 上游 4xx/5xx 也返回真实 status + body（WebException.Response），网页据此显示并可回退镜像。
    private static string J(string s) {
        if (s == null) return "\"\"";
        var sb = new StringBuilder("\"");
        foreach (char c in s) {
            if (c == '\\') sb.Append("\\\\");
            else if (c == '"') sb.Append("\\\"");
            else if (c == '\r') sb.Append("\\r");
            else if (c == '\n') sb.Append("\\n");
            else if (c == '\t') sb.Append("\\t");
            else if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
            else sb.Append(c);
        }
        return sb.Append("\"").ToString();
    }
    private static string Field(string json, string key) {
        if (json == null) return "";
        string needle = "\"" + key + "\"";
        int i = json.IndexOf(needle, StringComparison.Ordinal);
        if (i < 0) return "";
        i = json.IndexOf(':', i + needle.Length);
        if (i < 0) return "";
        i++;
        while (i < json.Length && char.IsWhiteSpace(json[i])) i++;
        if (i >= json.Length || json[i] != '"') return "";
        i++;
        var sb = new StringBuilder();
        while (i < json.Length) {
            char c = json[i++];
            if (c == '"') break;
            if (c == '\\' && i < json.Length) {
                char e = json[i++];
                if (e == 'n') sb.Append('\n');
                else if (e == 'r') sb.Append('\r');
                else if (e == 't') sb.Append('\t');
                else if (e == 'b') sb.Append('\b');
                else if (e == 'f') sb.Append('\f');
                else if (e == 'u' && i + 4 <= json.Length) {
                    int v;
                    if (int.TryParse(json.Substring(i, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out v)) {
                        sb.Append((char)v); i += 4;
                    } else sb.Append(e);
                } else sb.Append(e);
            } else sb.Append(c);
        }
        return sb.ToString();
    }
    public static async Task<string> Handle(string json) {
        string url = Field(json, "url");
        string method = Field(json, "method");
        string post = Field(json, "body");
        string hdrs = Field(json, "hdrs");
        if (string.IsNullOrEmpty(url)) return "{\"status\":0,\"error\":\"url required\"}";
        if (method != "POST" && method != "PUT" && method != "DELETE") method = "GET";
        try {
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method;
            req.Timeout = 15000;
            req.ReadWriteTimeout = 15000;
            req.AllowAutoRedirect = true;
            req.UserAgent = "Nearfield/1.0 (+MCIM mirror client)";
            // Web 侧把自定义头编码成 "name=value\n..." 放在 POST body 里，
            // 不拼进 URL，也不会出现在 rawPath / 日志中。
            if (!string.IsNullOrEmpty(hdrs)) {
                foreach (string line in hdrs.Split('\n')) {
                    int eq = line.IndexOf('=');
                    if (eq <= 0) continue;
                    string hn = line.Substring(0, eq).Trim();
                    string hv = line.Substring(eq + 1).Trim();
                    if (hn.Length == 0 || hv.Length == 0) continue;
                    // 同样把受限标头改成属性赋值；其余自定义头仍走 Headers.Add。
                    try {
                        if (hn.Equals("Accept", StringComparison.OrdinalIgnoreCase)) req.Accept = hv;
                        else if (hn.Equals("Content-Type", StringComparison.OrdinalIgnoreCase)) req.ContentType = hv;
                        else if (hn.Equals("User-Agent", StringComparison.OrdinalIgnoreCase)) req.UserAgent = hv;
                        else req.Headers.Add(hn, hv);
                    } catch { }
                }
            }
            req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            if (method != "GET" && !string.IsNullOrEmpty(post)) {
                byte[] b = Encoding.UTF8.GetBytes(post);
                req.ContentType = "application/json";
                req.ContentLength = b.Length;
                using (var s = await req.GetRequestStreamAsync()) await s.WriteAsync(b, 0, b.Length);
            }
            HttpWebResponse resp;
            try {
                resp = (HttpWebResponse)(await req.GetResponseAsync());
            } catch (WebException we) {
                resp = we.Response as HttpWebResponse;
                if (resp == null) return "{\"status\":0,\"error\":" + J(we.Message) + "}";
            }
            using (resp) {
                string text = "";
                var stream = resp.GetResponseStream();
                if (stream != null) {
                    using (var sr = new StreamReader(stream, Encoding.UTF8, true)) text = await sr.ReadToEndAsync();
                }
                return "{\"status\":" + ((int)resp.StatusCode).ToString() + ",\"body\":" + J(text) + "}";
            }
        } catch (Exception ex) {
            return "{\"status\":0,\"error\":" + J(ex.Message) + "}";
        }
    }
}

public sealed class BridgeReq {
    public long Id;
    public string Path;
    public string Body;
}

public sealed class DlState {
    public string id, url, path, sha1, state, error, ua, key;
    // sha1 computed WHILE the bytes are written, so Finish() does not re-read
    // the whole file from disk. Null when the last attempt failed or was cancelled.
    public string streamHash;
    public long total, received;
    public WebClient wc;
    public int parts = 1;
    public ConcurrentBag<HttpWebRequest> reqs = new ConcurrentBag<HttpWebRequest>();
}

public static class DownloadManager {
    private static readonly ConcurrentDictionary<string, DlState> _all = new ConcurrentDictionary<string, DlState>();
    private static long _seq = 0;

    // 参考实现 Config.cs:75 / PageSetupGameManage.axaml:73-87
    // ToolDownloadThread default 63 (+1 shown) -> 64 total connections for ALL tasks, slider 0..255 (shown 1..256)
    // ToolDownloadFileConnection default 7 (+1 shown) -> 8 connections for ONE file, slider max 7 (shown 1..8)
    // NetFacade.cs:10 NetTaskSingleFileConnectionLimitMax = 8
    // AdaptiveRangeDownloader.cs:11 SmallFileThreshold = 4 MB, TargetSegmentSize = 8 MB, MaxSegmentCount = 1024
    private static int _maxConn = 64;
    private static int _fileConn = 8;
    // Set by the web-side source speed test; a matching mirror is tried first.
    private static string _prefer = "";
    // Old code rebuilt a SemaphoreSlim whenever the slider changed. Threads already
    // inside Wait() then released the OLD gate, so slots leaked forever and every
    // later download stalled -- which showed up as /api/dl/status timeouts.
    // A plain counter follows _maxConn live and can never leak a slot.
    private static int _useCount = 0;
    private static readonly object _cfgLock = new object();
    private const long SmallFileThreshold = 4L * 1024 * 1024;
    private const long TargetSegmentSize = 8L * 1024 * 1024;
    private const int MaxSegmentCount = 1024;

    // Turn WebException into a short machine-readable reason; the web layer renders Chinese.
    private static string Explain(Exception ex) {
        WebException we = ex as WebException;
        Exception cur = ex;
        while (cur != null) {
            if (cur is WebException) { we = (WebException)cur; break; }
            cur = cur.InnerException;
        }
        if (we == null) {
            string m = ex.InnerException != null ? ex.InnerException.Message : ex.Message;
            return "io:" + m;
        }
        HttpWebResponse hr = we.Response as HttpWebResponse;
        if (hr != null) {
            int code = (int)hr.StatusCode;
            try { hr.Close(); } catch { }
            return "http:" + code;
        }
        if (we.Status == WebExceptionStatus.Timeout) return "timeout";
        if (we.Status == WebExceptionStatus.NameResolutionFailure) return "dns";
        if (we.Status == WebExceptionStatus.ConnectFailure ||
            we.Status == WebExceptionStatus.ConnectionClosed ||
            we.Status == WebExceptionStatus.ReceiveFailure ||
            we.Status == WebExceptionStatus.SendFailure) return "connection";
        if (we.Status == WebExceptionStatus.TrustFailure ||
            we.Status == WebExceptionStatus.SecureChannelFailure) return "tls";
        string detail = we.InnerException != null ? we.InnerException.Message : we.Message;
        return "web:" + we.Status + ":" + detail;
    }

    // First the original URL, then a known mirror (if any), then the original once more.
    private static string[] AttemptUrls(string url) {
        // Old code was [url, mirror, url] (or [url, url]) -- the trailing url
        // was a wasted duplicate attempt. Now every entry is a real alternate
        // source, and different segments are spread across them by DownloadPart.
        var list = new List<string>();
        list.Add(url);
        const string cdn = "https://cdn.modrinth.com";
        if (url.StartsWith(cdn, StringComparison.OrdinalIgnoreCase))
            list.Add("https://mod.mcimirror.top" + url.Substring(cdn.Length));
        // BMCLAPI mirrors for Mojang libraries / assets / version metadata.
        // These are byte-identical mirrors, so sha1 in Finish() still guards us.
        const string lib = "https://libraries.minecraft.net/";
        if (url.StartsWith(lib, StringComparison.OrdinalIgnoreCase))
            list.Add("https://bmclapi2.bangbang93.com/maven/" + url.Substring(lib.Length));
        const string assets = "https://resources.download.minecraft.net/";
        if (url.StartsWith(assets, StringComparison.OrdinalIgnoreCase))
            list.Add("https://bmclapi2.bangbang93.com/assets/" + url.Substring(assets.Length));
        const string piston = "https://piston-meta.mojang.com/";
        if (url.StartsWith(piston, StringComparison.OrdinalIgnoreCase))
            list.Add("https://bmclapi2.bangbang93.com/" + url.Substring(piston.Length));
        if (list.Count == 1) list.Add(url); // single source: keep one retry
        if (!string.IsNullOrEmpty(_prefer)) {
            for (int i = 1; i < list.Count; i++) {
                if (list[i].IndexOf(_prefer, StringComparison.OrdinalIgnoreCase) >= 0) {
                    string hit = list[i]; list.RemoveAt(i); list.Insert(0, hit); break;
                }
            }
        }
        return list.ToArray();
    }

    // Live quota: no gate object is ever swapped, so a config change cannot strand
    // in-flight downloads. Bounded wait means one hung CDN cannot stall everything.
    private static bool Acquire(DlState st) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (true) {
            if (st.state == "cancelled") return false;
            int cur = Volatile.Read(ref _useCount);
            int max = Volatile.Read(ref _maxConn);
            if (cur < max && Interlocked.CompareExchange(ref _useCount, cur + 1, cur) == cur) return true;
            if (sw.ElapsedMilliseconds > 60000) return false;
            Thread.Sleep(15);
        }
    }
    private static void ReleaseSlot() { Interlocked.Decrement(ref _useCount); }

    // WebClient has no Timeout property; without this a single hung connection
    // holds a quota slot forever. Also lets us use synchronous DownloadFile so
    // downloads never depend on thread-pool continuations.
    private sealed class TimedWebClient : WebClient {
        protected override WebRequest GetWebRequest(Uri address) {
            var r = base.GetWebRequest(address);
            var h = r as HttpWebRequest;
            if (h != null) { h.Timeout = 30000; h.ReadWriteTimeout = 30000; h.KeepAlive = false; }
            return r;
        }
    }

    private static string Esc(string x) {
        if (x == null) return "";
        return x.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", " ").Replace("\n", " ");
    }

    private static string Sha1(string file) {
        using (var fs = File.OpenRead(file))
        using (var sha = SHA1.Create()) {
            byte[] h = sha.ComputeHash(fs);
            var sb = new StringBuilder();
            foreach (byte b in h) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }
    }
    private static string HashHex(byte[] h) {
        var sb = new StringBuilder();
        foreach (byte b in h) sb.Append(b.ToString("x2"));
        return sb.ToString();
    }
    // Merge ranged parts and hash the bytes exactly once, in order, as they are
    // written. Replaces the old "merge then Sha1(tmp) re-reads the whole file".
    private static string MergeWithHash(string tmp, int n) {
        using (var sha = SHA1.Create())
        using (var outFs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 81920)) {
            for (int i = 0; i < n; i++) {
                string pf = tmp + "." + i;
                if (!File.Exists(pf)) continue;
                using (var inFs = File.OpenRead(pf)) {
                    byte[] buf = new byte[81920];
                    int got;
                    while ((got = inFs.Read(buf, 0, buf.Length)) > 0) {
                        outFs.Write(buf, 0, got);
                        sha.TransformBlock(buf, 0, got, buf, 0);
                    }
                }
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            return HashHex(sha.Hash);
        }
    }

    private static Dictionary<string, string> Query(string raw) {
        var d = new Dictionary<string, string>();
        int q = raw.IndexOf('?');
        if (q < 0) return d;
        foreach (string kv in raw.Substring(q + 1).Split('&')) {
            int e = kv.IndexOf('=');
            if (e > 0) d[kv.Substring(0, e)] = Uri.UnescapeDataString(kv.Substring(e + 1).Replace("+", " "));
        }
        return d;
    }

    // PowerShell 主循环调用：还有多少个下载任务在跑。
    // 用独立入口而不复用 /api/dl/active，避免主循环每 500ms 走一次 HTTP 序列化。
    public static int ActiveCount() {
        int n = 0;
        foreach (var kv in _all) {
            DlState st = kv.Value;
            if (st != null && st.state == "running") n++;
        }
        return n;
    }

    public static string Handle(string raw, string body) {
        var p = Query(raw);
        // /api/dl/start 的敏感字段（x-api-key 的值）走 POST body，不进 query / 日志。
        if (!string.IsNullOrEmpty(body)) {
            var extra = Query("?" + body.Trim());
            foreach (var kv in extra) if (!p.ContainsKey(kv.Key)) p[kv.Key] = kv.Value;
        }
        string op = raw;
        int q = raw.IndexOf('?');
        if (q >= 0) op = raw.Substring(0, q);

        if (op == "/api/dl/config") {
            string ms, fs, pr;
            int max = _maxConn, file = _fileConn;
            if (p.TryGetValue("max", out ms)) int.TryParse(ms, out max);
            if (p.TryGetValue("file", out fs)) int.TryParse(fs, out file);
            if (p.TryGetValue("prefer", out pr)) _prefer = pr == null ? "" : pr;
            if (max < 1) max = 1;
            if (max > 256) max = 256;
            if (file < 1) file = 1;
            if (file > 8) file = 8;
            if (file > max) file = max;
            lock (_cfgLock) {
                _maxConn = max; _fileConn = file;
            }
            return "{\"ok\":true,\"max\":" + _maxConn + ",\"file\":" + _fileConn + "}";
        }

        if (op == "/api/dl/start") {
            string url, path;
            if (!p.TryGetValue("url", out url) || !p.TryGetValue("path", out path))
                return "{\"ok\":false,\"error\":\"url and path required\"}";
            string sha; p.TryGetValue("sha1", out sha);
            string ua; p.TryGetValue("ua", out ua);
            string key; p.TryGetValue("key", out key);
            if (ua == null) ua = "";
            if (key == null) key = "";
            int parts = _fileConn;
            string ps;
            if (p.TryGetValue("parts", out ps)) int.TryParse(ps, out parts);
            if (parts < 1) parts = 1;
            if (parts > 8) parts = 8;
            string id = "d" + Interlocked.Increment(ref _seq);
            var st = new DlState { id = id, url = url, path = path, sha1 = sha, ua = ua, key = key, state = "running", error = "", parts = parts };
            _all[id] = st;
            try {
                string dir = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
            } catch { }
            // 64+ simultaneous downloads may sit on the global semaphore; dedicated
            // threads keep the .NET thread pool free for HTTP listener replies.
            Task.Factory.StartNew(() => Run(st), TaskCreationOptions.LongRunning);
            return "{\"ok\":true,\"id\":\"" + id + "\"}";
        }

        if (op == "/api/dl/cancel") {
            string id;
            if (p.TryGetValue("id", out id) && _all.ContainsKey(id)) {
                var st = _all[id];
                st.state = "cancelled";
                try { if (st.wc != null) st.wc.CancelAsync(); } catch { }
                foreach (var rq in st.reqs) { try { rq.Abort(); } catch { } }
                return "{\"ok\":true}";
            }
            return "{\"ok\":false}";
        }

        if (op == "/api/dl/status") {
            string id;
            DlState st;
            if (!p.TryGetValue("id", out id) || !_all.TryGetValue(id, out st))
                return "{\"ok\":false,\"error\":\"unknown id\"}";
            int used = Volatile.Read(ref _useCount);
            return "{\"ok\":true,\"id\":\"" + Esc(st.id) + "\",\"state\":\"" + Esc(st.state) +
                "\",\"total\":" + st.total + ",\"received\":" + st.received +
                ",\"error\":\"" + Esc(st.error) + "\",\"path\":\"" + Esc(st.path) +
                "\",\"connections\":" + used + ",\"maxConnections\":" + _maxConn + "}";
        }

        // 后台下载：网页窗口关掉后，PowerShell 主循环据此延迟退出。
        // 只数 running，_all 里完成 / 失败的历史项不会被误算。
        if (op == "/api/dl/active") {
            int n = 0;
            foreach (var kv in _all) {
                DlState st = kv.Value;
                if (st != null && st.state == "running") n++;
            }
            return "{\"ok\":true,\"active\":" + n + "}";
        }

        // batch status
        if (op == "/api/dl/all") {
            var sb = new StringBuilder("[");
            bool first = true;
            foreach (var kv in _all) {
                if (!first) sb.Append(","); first = false;
                var st = kv.Value;
                sb.Append("{\"id\":\"").Append(Esc(st.id)).Append("\",\"state\":\"").Append(Esc(st.state))
                  .Append("\",\"total\":").Append(st.total).Append(",\"received\":").Append(st.received)
                  .Append(",\"error\":\"").Append(Esc(st.error)).Append("\"}");
            }
            sb.Append("]");
            return "{\"ok\":true,\"items\":" + sb.ToString() + "}";
        }
        return "{\"ok\":false,\"error\":\"unknown dl route\"}";
    }

    static DownloadManager() {
        // .NET defaults to 2 connections per host; CE allows up to 256 total connections.
        try { ServicePointManager.DefaultConnectionLimit = 256; } catch { }
        try { ServicePointManager.Expect100Continue = false; } catch { }
        // .NET Framework 4.x defaults to SSL3/TLS1.0; modern CDNs require TLS1.2.
        // (SecurityProtocolType)3072 is the numeric value, so this also compiles on 4.0
        // where the named Tls12 member does not exist. Without it WebClient throws the
        // opaque "An exception occurred during a WebClient request".
        try { ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; } catch { }
    }

    private static void Run(DlState st) {
        string tmp = st.path + ".part";
        // Fastest download is the one we do not have to do: re-installs, Java
        // runtime updates and "补全依赖" re-use every library whose sha1 already
        // matches. Only a verified match is skipped -- a damaged file is redone.
        if (!string.IsNullOrEmpty(st.sha1) && st.sha1.Length == 40 && File.Exists(st.path)) {
            try {
                if (string.Equals(Sha1(st.path), st.sha1, StringComparison.OrdinalIgnoreCase)) {
                    st.received = new FileInfo(st.path).Length;
                    st.total = st.received;
                    st.state = "done";
                    return;
                }
            } catch (Exception) { }
        }
        try {
            bool multi = false;
            if (st.parts > 1) {
                try { multi = TryMulti(st, tmp); }
                catch (Exception) {
                    if (st.state == "cancelled") {
                        CleanParts(st, tmp);
                        try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                        return;
                    }
                    multi = false; // range unsupported / part failed -> fall back to one connection
                }
            }
            if (!multi) {
                CleanParts(st, tmp);
                st.streamHash = null;
                RunSingle(st, tmp);
            }
            if (st.state == "cancelled") {
                CleanParts(st, tmp);
                try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                return;
            }
            Finish(st, tmp);
            CleanParts(st, tmp);
        } catch (Exception ex) {
            if (st.state != "cancelled") { st.state = "error"; st.error = ex.Message; }
            CleanParts(st, tmp);
            try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
        }
    }

    // One connection for the whole file (original behaviour, also the fallback).
    // Now retries across a mirror and surfaces the real reason instead of the opaque
    // "An exception occurred during a WebClient request" wrapper.
    private static void RunSingle(DlState st, string tmp) {
        if (!Acquire(st)) { if (st.state != "cancelled") throw new Exception("io:connection quota wait timed out"); return; }
        try {
            string[] urls = AttemptUrls(st.url);
            Exception last = null;
            for (int attempt = 0; attempt < urls.Length; attempt++) {
                if (st.state == "cancelled") return;
                try {
                    // Manual stream copy instead of WebClient.DownloadFile: every
                    // chunk is fed into SHA1 as it lands on disk, so Finish() no
                    // longer re-reads the complete file. Still fully synchronous
                    // (no thread-pool continuation) and still abortable via st.reqs.
                    var req = (HttpWebRequest)WebRequest.Create(urls[attempt]);
                    req.Method = "GET";
                    req.Timeout = 30000;
                    req.ReadWriteTimeout = 30000;
                    req.KeepAlive = false;
                    req.UserAgent = string.IsNullOrEmpty(st.ua) ? "Nearfield/1.0 (+MCIM mirror client)" : st.ua;
                    // Accept 是 .NET Framework 的受限标头：只能通过 HttpWebRequest.Accept
                    // 属性赋值。用 Headers.Add 会在构造请求时抛 ArgumentException
                    // （"必须使用适当的属性或方法修改 Accept 标头"），导致每个小文件
                    // 下载在发请求前就失败，并被 Explain() 误标成 io: 本地读写失败。
                    req.Accept = "*/*";
                    if (!string.IsNullOrEmpty(st.key)) { try { req.Headers.Add("x-api-key", st.key); } catch { } }
                    st.reqs.Add(req);
                    st.streamHash = null;
                    using (var resp = (HttpWebResponse)req.GetResponse())
                    using (var rs = resp.GetResponseStream())
                    using (var fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None, 81920))
                    using (var sha = SHA1.Create()) {
                        st.total = resp.ContentLength > 0 ? resp.ContentLength : 0;
                        long done = 0;
                        byte[] buf = new byte[81920];
                        int got;
                        while ((got = rs.Read(buf, 0, buf.Length)) > 0) {
                            if (st.state == "cancelled") throw new OperationCanceledException();
                            fs.Write(buf, 0, got);
                            sha.TransformBlock(buf, 0, got, buf, 0);
                            done += got;
                            st.received = done;
                        }
                        sha.TransformFinalBlock(new byte[0], 0, 0);
                        st.streamHash = HashHex(sha.Hash);
                    }
                    if (st.state == "cancelled") { try { File.Delete(tmp); } catch { } return; }
                    return;
                } catch (OperationCanceledException) { throw; }
                catch (Exception ex) {
                    last = ex;
                    st.streamHash = null;
                    if (st.state == "cancelled") return;
                    try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                    if (attempt < urls.Length - 1) Thread.Sleep(400);
                }
            }
            throw new Exception(Explain(last ?? new Exception("unknown")));
        } finally { ReleaseSlot(); }
    }

    // True multi-connection download: probe Range, split the file, fetch parts in parallel, then merge.
    private static bool TryMulti(DlState st, string tmp) {
        long total = 0;
        try {
            var probe = (HttpWebRequest)WebRequest.Create(st.url);
            probe.Method = "GET";
            probe.AddRange(0, 0);
            probe.UserAgent = string.IsNullOrEmpty(st.ua) ? "Nearfield/1.0 (+MCIM mirror client)" : st.ua;
            if (!string.IsNullOrEmpty(st.key)) { try { probe.Headers.Add("x-api-key", st.key); } catch { } }
            probe.Timeout = 15000;
            probe.ReadWriteTimeout = 15000;
            using (var resp = (HttpWebResponse)probe.GetResponse()) {
                string cr = resp.Headers["Content-Range"];
                if ((int)resp.StatusCode != 206 || string.IsNullOrEmpty(cr)) return false;
                int slash = cr.IndexOf('/');
                if (slash < 0) return false;
                string len = cr.Substring(slash + 1).Trim();
                if (!long.TryParse(len, out total) || total <= 0) return false;
            }
        } catch (Exception) { return false; }

        // AdaptiveRangeDownloader.cs: 4 MB threshold, 8 MB target segment, <=1024 segments.
        if (total < SmallFileThreshold) return false;
        long bySize = (total + TargetSegmentSize - 1) / TargetSegmentSize;
        if (bySize < 1) bySize = 1;
        if (bySize > MaxSegmentCount) bySize = MaxSegmentCount;
        int n = st.parts;
        if (n > bySize) n = (int)bySize;
        if (n > _maxConn) n = _maxConn;
        if (n < 2) return false;

        st.total = total;
        st.received = 0;
        long chunk = (total + n - 1) / n;
        var tasks = new Task[n];
        for (int i = 0; i < n; i++) {
            int idx = i;
            long start = (long)idx * chunk;
            if (start >= total) { tasks[idx] = Task.FromResult(0); continue; }
            long end = Math.Min(total - 1, start + chunk - 1);
            // LongRunning gives each segment its own thread. Task.Run would park
            // pool threads inside synchronous GetResponse()/Read(), starving the
            // async HTTP listener and making /api/dl/status appear to time out.
            tasks[idx] = Task.Factory.StartNew(() => DownloadPart(st, tmp, idx, start, end),
                TaskCreationOptions.LongRunning);
        }
        Task.WaitAll(tasks);
        if (st.state == "cancelled") throw new OperationCanceledException();

        for (int i = 0; i < n; i++) {
            long s = (long)i * chunk;
            if (s >= total) continue;
            long e = Math.Min(total - 1, s + chunk - 1);
            long want = e - s + 1;
            string pf = tmp + "." + i;
            if (!File.Exists(pf) || new FileInfo(pf).Length != want)
                throw new Exception("part " + i + " incomplete");
        }
        st.streamHash = MergeWithHash(tmp, n);
        CleanParts(st, tmp);
        return true;
    }

    private static void DownloadPart(DlState st, string tmp, int idx, long start, long end) {
        if (!Acquire(st)) throw new Exception("part quota wait timed out");
        try {
            string pf = tmp + "." + idx;
            string[] urls = AttemptUrls(st.url);
            Exception last = null;
            // Each segment starts on a different source (idx rotates the list), so
            // an 8-segment file uses several CDNs at once. A failed segment retries
            // on the other sources instead of throwing away ALL segments and going
            // back to one connection for the whole file.
            for (int attempt = 0; attempt < urls.Length; attempt++) {
                if (st.state == "cancelled") throw new OperationCanceledException();
                string u = urls[(idx + attempt) % urls.Length];
                long wrote = 0;
                try {
                    var req = (HttpWebRequest)WebRequest.Create(u);
                    req.Method = "GET";
                    req.AddRange(start, end);
                    req.UserAgent = string.IsNullOrEmpty(st.ua) ? "Nearfield/1.0 (+MCIM mirror client)" : st.ua;
                    req.Timeout = 30000;
                    req.ReadWriteTimeout = 30000;
                    if (!string.IsNullOrEmpty(st.key)) { try { req.Headers.Add("x-api-key", st.key); } catch { } }
                    st.reqs.Add(req);
                    using (var resp = (HttpWebResponse)req.GetResponse()) {
                        if ((int)resp.StatusCode != 206) throw new Exception("server ignored Range");
                        using (var rs = resp.GetResponseStream())
                        using (var fs = new FileStream(pf, FileMode.Create, FileAccess.Write, FileShare.None, 81920)) {
                            byte[] buf = new byte[81920];
                            int got;
                            while ((got = rs.Read(buf, 0, buf.Length)) > 0) {
                                if (st.state == "cancelled") throw new OperationCanceledException();
                                fs.Write(buf, 0, got);
                                wrote += got;
                                Interlocked.Add(ref st.received, (long)got);
                            }
                        }
                    }
                    return;
                } catch (OperationCanceledException) { throw; }
                catch (Exception ex) {
                    last = ex;
                    if (wrote > 0) Interlocked.Add(ref st.received, -wrote);
                    try { if (File.Exists(pf)) File.Delete(pf); } catch { }
                    if (attempt < urls.Length - 1) Thread.Sleep(250);
                }
            }
            throw new Exception("part " + idx + " failed: " +
                Explain(last ?? new Exception("unknown")));
        } finally { ReleaseSlot(); }
    }

    private static void CleanParts(DlState st, string tmp) {
        for (int i = 0; i < 64; i++) {
            try { string pf = tmp + "." + i; if (File.Exists(pf)) File.Delete(pf); } catch { }
        }
    }

    private static void Finish(DlState st, string tmp) {
        if (!File.Exists(tmp)) throw new Exception("download produced no file");
        if (!string.IsNullOrEmpty(st.sha1) && st.sha1.Length == 40) {
            string got = st.streamHash;
            if (string.IsNullOrEmpty(got)) got = Sha1(tmp);
            if (!string.Equals(got, st.sha1, StringComparison.OrdinalIgnoreCase))
                throw new Exception("sha1 mismatch");
        }
        if (File.Exists(st.path)) File.Delete(st.path);
        File.Move(tmp, st.path);
        st.received = new FileInfo(st.path).Length;
        st.total = st.received;
        st.state = "done";
    }
}

/* ---------- NBT: level.dat / servers.dat ----------
   GZip handling stays on the PowerShell side (Add-Type -AssemblyName), so this
   C# block does not need System.IO.Compression referenced at compile time.
   Read -> JSON of the root compound. Write -> only the fixed servers.dat shape. */
public static class NbtBridge {
    private sealed class Cur {
        public byte[] b; public int p;
        public int U1() { return b[p++] & 0xFF; }
        public int U2() { int hi = U1(); int lo = U1(); return (hi << 8) | lo; }
        public int I4() { int a = U1(); int b2 = U1(); int c = U1(); int d = U1();
            return (a << 24) | (b2 << 16) | (c << 8) | d; }
        public long I8() { ulong v = 0; for (int i = 0; i < 8; i++) v = (v << 8) | (ulong)(uint)U1(); return (long)v; }
        public double F4() { byte[] t = new byte[4]; for (int i = 3; i >= 0; i--) t[i] = (byte)U1();
            return (double)BitConverter.ToSingle(t, 0); }
        public double F8() { byte[] t = new byte[8]; for (int i = 7; i >= 0; i--) t[i] = (byte)U1();
            return BitConverter.ToDouble(t, 0); }
        public string Str() { int n = U2(); string x = Encoding.UTF8.GetString(b, p, n); p += n; return x; }
    }
    private static string Q(string x) {
        if (x == null) return "\"\"";
        var sb = new StringBuilder("\"");
        foreach (char c in x) {
            if (c == '\\') sb.Append("\\\\");
            else if (c == '"') sb.Append("\\\"");
            else if (c == '\r') sb.Append("\\r");
            else if (c == '\n') sb.Append("\\n");
            else if (c < 32) sb.Append("\\u").Append(((int)c).ToString("x4"));
            else sb.Append(c);
        }
        return sb.Append("\"").ToString();
    }
    private static string QVal(object o) {
        if (o == null) return "null";
        if (o is string) return Q((string)o);
        if (o is byte[]) return Q(Convert.ToBase64String((byte[])o));
        var d = o as Dictionary<string, object>;
        if (d != null) {
            var sb = new StringBuilder("{"); bool first = true;
            foreach (var kv in d) { if (!first) sb.Append(","); first = false;
                sb.Append(Q(kv.Key)).Append(":").Append(QVal(kv.Value)); }
            return sb.Append("}").ToString();
        }
        var l = o as List<object>;
        if (l != null) {
            var sb = new StringBuilder("["); bool first = true;
            foreach (object x in l) { if (!first) sb.Append(","); first = false; sb.Append(QVal(x)); }
            return sb.Append("]").ToString();
        }
        return Convert.ToString(o, CultureInfo.InvariantCulture);
    }
    private static object Val(byte t, Cur r) {
        switch (t) {
            case 1: return (long)(sbyte)r.U1();
            case 2: return (long)(short)r.U2();
            case 3: return (long)r.I4();
            case 4: return r.I8();
            case 5: return r.F4();
            case 6: return r.F8();
            case 7: { int n = r.I4(); byte[] a = new byte[n]; Array.Copy(r.b, r.p, a, 0, n); r.p += n; return a; }
            case 8: return r.Str();
            case 9: { byte it = (byte)r.U1(); int n = r.I4(); var l = new List<object>();
                      for (int i = 0; i < n; i++) l.Add(Val(it, r)); return l; }
            case 10: return Compound(r);
            case 11: { int n = r.I4(); var l = new List<object>();
                       for (int i = 0; i < n; i++) l.Add((long)r.I4()); return l; }
            case 12: { int n = r.I4(); var l = new List<object>();
                       for (int i = 0; i < n; i++) l.Add(r.I8()); return l; }
            default: throw new Exception("unsupported NBT tag " + t);
        }
    }
    private static Dictionary<string, object> Compound(Cur r) {
        var d = new Dictionary<string, object>();
        while (true) { byte t = (byte)r.U1(); if (t == 0) break; string n = r.Str(); d[n] = Val(t, r); }
        return d;
    }
    public static string Parse(string b64) {
        var c = new Cur { b = Convert.FromBase64String(b64), p = 0 };
        byte t = (byte)c.U1(); c.Str();
        return QVal(Val(t, c));
    }
    private static void WName(BinaryWriter w, string s) {
        byte[] b = Encoding.UTF8.GetBytes(s);
        w.Write((byte)((b.Length >> 8) & 0xFF)); w.Write((byte)(b.Length & 0xFF)); w.Write(b);
    }
    private static void WStr(BinaryWriter w, string s) {
        byte[] b = Encoding.UTF8.GetBytes(s == null ? "" : s);
        w.Write((byte)((b.Length >> 8) & 0xFF)); w.Write((byte)(b.Length & 0xFF)); w.Write(b);
    }
    private static void Big(BinaryWriter w, int v) {
        w.Write((byte)((v >> 24) & 0xFF)); w.Write((byte)((v >> 16) & 0xFF));
        w.Write((byte)((v >> 8) & 0xFF)); w.Write((byte)(v & 0xFF));
    }
    /* ---------- level.dat 白名单编辑 ----------
       Parse() 把 NBT 转成 JSON 时丢掉了 tag 类型（byte 1 和 int 1 都写成 1），
       所以「读 JSON -> 改 -> 写回」会毁掉存档。这里另起一套二进制节点树：
       每个节点保留 tag 类型 / 名字 / 原始值，只改白名单字段，再按原格式写回，
       未知的 mod 自定义 tag、Player 段、数组类型一律原样保留。 */
    private sealed class NNode {
        public byte T;
        public byte IT;
        public string Nm;
        public object V;
    }
    private static NNode ReadNode(byte t, string nm, Cur r) {
        NNode n = new NNode();
        n.T = t; n.Nm = nm; n.IT = 0;
        switch (t) {
            case 1: n.V = (long)(sbyte)r.U1(); break;
            case 2: n.V = (long)(short)r.U2(); break;
            case 3: n.V = (long)r.I4(); break;
            case 4: n.V = r.I8(); break;
            case 5: n.V = r.F4(); break;
            case 6: n.V = r.F8(); break;
            case 7: {
                int len = r.I4(); byte[] a = new byte[len];
                Array.Copy(r.b, r.p, a, 0, len); r.p += len; n.V = a; break;
            }
            case 8: n.V = r.Str(); break;
            case 9: {
                byte it = (byte)r.U1(); int len = r.I4();
                List<NNode> l = new List<NNode>();
                for (int i = 0; i < len; i++) l.Add(ReadNode(it, "", r));
                n.IT = it; n.V = l; break;
            }
            case 10: n.V = ReadCompoundNodes(r); break;
            case 11: {
                int len = r.I4(); List<long> l = new List<long>();
                for (int i = 0; i < len; i++) l.Add((long)r.I4()); n.V = l; break;
            }
            case 12: {
                int len = r.I4(); List<long> l = new List<long>();
                for (int i = 0; i < len; i++) l.Add(r.I8()); n.V = l; break;
            }
            default: throw new Exception("unsupported NBT tag " + t);
        }
        return n;
    }
    private static List<NNode> ReadCompoundNodes(Cur r) {
        List<NNode> l = new List<NNode>();
        while (true) {
            byte t = (byte)r.U1(); if (t == 0) break;
            string nm = r.Str(); l.Add(ReadNode(t, nm, r));
        }
        return l;
    }
    private static void WL8(BinaryWriter w, long x) {
        ulong u = (ulong)x;
        for (int i = 7; i >= 0; i--) w.Write((byte)((u >> (i * 8)) & 0xFFUL));
    }
    private static void WF(BinaryWriter w, double x, bool single) {
        byte[] t = single ? BitConverter.GetBytes((float)x) : BitConverter.GetBytes(x);
        if (BitConverter.IsLittleEndian) Array.Reverse(t);
        w.Write(t);
    }
    private static void WriteNode(BinaryWriter w, NNode n, bool named) {
        if (named) { w.Write(n.T); WName(w, n.Nm); }
        switch (n.T) {
            case 1: w.Write((byte)(long)n.V); break;
            case 2: {
                ushort us = (ushort)(short)(long)n.V;
                w.Write((byte)((us >> 8) & 0xFF)); w.Write((byte)(us & 0xFF)); break;
            }
            case 3: Big(w, (int)(long)n.V); break;
            case 4: WL8(w, (long)n.V); break;
            case 5: WF(w, (double)n.V, true); break;
            case 6: WF(w, (double)n.V, false); break;
            case 7: {
                byte[] a = (byte[])n.V; Big(w, a.Length); w.Write(a); break;
            }
            case 8: WStr(w, (string)n.V); break;
            case 9: {
                List<NNode> l = (List<NNode>)n.V;
                w.Write(n.IT); Big(w, l.Count);
                foreach (NNode x in l) WriteNode(w, x, false);
                break;
            }
            case 10: {
                List<NNode> l = (List<NNode>)n.V;
                foreach (NNode x in l) WriteNode(w, x, true);
                w.Write((byte)0); break;
            }
            case 11: {
                List<long> l = (List<long>)n.V; Big(w, l.Count);
                foreach (long x in l) Big(w, (int)x); break;
            }
            case 12: {
                List<long> l = (List<long>)n.V; Big(w, l.Count);
                foreach (long x in l) WL8(w, x); break;
            }
            default: throw new Exception("unsupported NBT tag " + n.T);
        }
    }
    /* packed rows: name|base64(utf8 value)。只在 C# 里认这 7 个白名单字段，
       其余一律忽略；类型不符的同名字段不覆盖，避免破坏结构。 */
    public static string Edit(string b64, string packed) {
        Cur c = new Cur();
        c.b = Convert.FromBase64String(b64); c.p = 0;
        byte rt = (byte)c.U1(); string rn = c.Str();
        NNode root = ReadNode(rt, rn, c);
        List<NNode> rc = root.V as List<NNode>;
        if (rc == null) throw new Exception("level.dat 根不是 compound");
        NNode data = null;
        foreach (NNode x in rc) { if (x.Nm == "Data" && x.T == 10) { data = x; break; } }
        if (data == null) throw new Exception("level.dat 里没有 Data 段");
        List<NNode> dl = data.V as List<NNode>;
        string[] rows = (packed == null ? "" : packed).Split(
            new char[] { '\n' }, StringSplitOptions.RemoveEmptyEntries);
        foreach (string row in rows) {
            string[] f = row.Split(new char[] { '|' }, 2);
            if (f.Length < 2) continue;
            string nm = f[0]; byte want = 0;
            if (nm == "LevelName") want = 8;
            else if (nm == "GameType") want = 3;
            else if (nm == "Difficulty" || nm == "DifficultyLocked" ||
                     nm == "allowCommands" || nm == "hardcore" || nm == "Hardcore") want = 1;
            else continue;
            string sv = Encoding.UTF8.GetString(Convert.FromBase64String(f[1]));
            object nv;
            if (want == 8) {
                if (sv.Length == 0) continue;
                nv = sv;
            } else {
                long iv;
                if (!long.TryParse(sv, NumberStyles.Integer,
                        CultureInfo.InvariantCulture, out iv)) continue;
                nv = iv;
            }
            bool found = false;
            foreach (NNode x in dl) {
                if (x.Nm != nm) continue;
                found = true;
                if (x.T == want) x.V = nv;
                break;
            }
            if (!found) {
                NNode nn = new NNode();
                nn.T = want; nn.Nm = nm; nn.V = nv;
                dl.Add(nn);
            }
        }
        using (MemoryStream ms = new MemoryStream())
        using (BinaryWriter w = new BinaryWriter(ms)) {
            WriteNode(w, root, true);
            w.Flush();
            return Convert.ToBase64String(ms.ToArray());
        }
    }
    // packed rows: name + U+0001 + ip, separated by \n. No JSON parsing in C#.
    public static string Servers(string packed) {
        using (var ms = new MemoryStream())
        using (var w = new BinaryWriter(ms)) {
            w.Write((byte)10); WName(w, "");
            string[] rows = (packed == null ? "" : packed).Split(new char[] { '\n' }, StringSplitOptions.RemoveEmptyEntries);
            int n = 0;
            foreach (string row in rows) if (row.Length > 0) n++;
            w.Write((byte)9); WName(w, "servers"); w.Write((byte)10); Big(w, n);
            foreach (string row in rows) {
                if (row.Length == 0) continue;
                int k = row.IndexOf('\u0001');
                string name = k < 0 ? row : row.Substring(0, k);
                string ip = k < 0 ? "" : row.Substring(k + 1);
                w.Write((byte)8); WName(w, "name"); WStr(w, name);
                w.Write((byte)8); WName(w, "ip"); WStr(w, ip);
                w.Write((byte)1); WName(w, "acceptTextures"); w.Write((byte)1);
                w.Write((byte)0);
            }
            w.Write((byte)0);
            w.Flush();
            return Convert.ToBase64String(ms.ToArray());
        }
    }
}

public sealed class BridgeServer {
    private readonly TcpListener _listener;
    private TcpListener _p2p = null;
    private readonly BlockingCollection<BridgeReq> _queue = new BlockingCollection<BridgeReq>();
    private readonly ConcurrentDictionary<long, string> _replies = new ConcurrentDictionary<long, string>();
    private long _id = 0;

    public int Port { get { return ((IPEndPoint)_listener.LocalEndpoint).Port; } }
    public int P2pPort {
        get {
            TcpListener l = _p2p;
            return l == null ? 0 : ((IPEndPoint)l.LocalEndpoint).Port;
        }
    }

    public BridgeServer(int port) {
        _listener = new TcpListener(IPAddress.Loopback, port);
    }

    public void Start() {
        _listener.Start();
        Task.Run(() => { var ignored = Loop(_listener, false); });
    }

    /* P2P 收件通道：默认不监听，只在用户在百宝箱里点「允许接收」时开启。
       它绑 Any（虚拟网 / 局域网可达），但只放行 4 个远端路由，且都要一次性口令；
       主 API（文件读写、进程、设置）从这条通道一律拒绝。 */
    public string EnableP2p(int port) {
        if (_p2p != null) return "already";
        try {
            TcpListener l = new TcpListener(IPAddress.Any, port);
            l.Start();
            _p2p = l;
            Task.Run(() => { var ignored = Loop(l, true); });
            return "ok";
        } catch (Exception e) {
            _p2p = null;
            return e.Message;
        }
    }
    public void DisableP2p() {
        TcpListener l = _p2p;
        _p2p = null;
        if (l != null) { try { l.Stop(); } catch { } }
    }

    public BridgeReq Poll(int ms) {
        BridgeReq req;
        if (_queue.TryTake(out req, ms)) return req;
        return null;
    }
    public void Reply(long id, string text) { _replies[id] = text; }

    private async Task Loop(TcpListener listener, bool p2p) {
        while (true) {
            TcpClient client;
            try { client = await listener.AcceptTcpClientAsync(); }
            catch { return; }
            var ignored = Handle(client, p2p);
        }
    }

    private async Task Handle(TcpClient client, bool p2p) {
        using (client) {
            try {
                client.ReceiveTimeout = 4000;
                client.SendTimeout = 5000;
                NetworkStream stream = client.GetStream();
                MemoryStream mem = new MemoryStream();
                byte[] buf = new byte[8192];
                string head = null;
                int bodyStart = 0;
                long need = 0;

                /* 分块传文件单请求可达数百 KB，guard 从 64 提到 4096；
                   只在头部还没解析时做一次 UTF8 解码，避免大 body 每轮整包转字符串。 */
                for (int guard = 0; guard < 4096; guard++) {
                    Task<int> read = stream.ReadAsync(buf, 0, buf.Length);
                    Task done = await Task.WhenAny(read, Task.Delay(4000));
                    if (done != read) return;
                    int n = await read;
                    if (n <= 0) return;
                    mem.Write(buf, 0, n);
                    if (head == null) {
                        string raw = Encoding.UTF8.GetString(mem.ToArray());
                        int hi = raw.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                        if (hi >= 0) {
                            head = raw.Substring(0, hi);
                            bodyStart = hi + 4;
                            need = 0;
                            string[] lines = head.Split(new string[] { "\r\n" }, StringSplitOptions.None);
                            foreach (string line in lines) {
                                if (line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase)) {
                                    long v;
                                    if (long.TryParse(line.Substring(15).Trim(), out v)) need = v;
                                }
                            }
                        }
                    }
                    if (head != null && mem.Length - bodyStart >= need) break;
                }
                if (head == null) return;

                string all = Encoding.UTF8.GetString(mem.ToArray());
                string body = all.Length >= bodyStart ? all.Substring(bodyStart) : "";
                if (need > 0 && body.Length > need) body = body.Substring(0, (int)need);

                string first = head.Split(new string[] { "\r\n" }, StringSplitOptions.None)[0];
                string[] parts = first.Split(' ');
                string method = parts.Length > 0 ? parts[0] : "GET";
                string path = parts.Length > 1 ? parts[1] : "/";
                string rawPath = path;
                int q = path.IndexOf('?');
                if (q >= 0) path = path.Substring(0, q);

                string reply;
                if (method == "OPTIONS") {
                    reply = "";
                } else if (p2p && !(
                    path == "/api/p2p/discover" ||
                    path == "/api/p2p/hello" || path == "/api/p2p/begin" ||
                    path == "/api/p2p/chunk" || path == "/api/p2p/end" ||
                    path == "/api/p2p/abort" ||
                    path == "/api/p2p/offer" || path == "/api/p2p/offer/status" ||
                    path == "/api/p2p/message" ||
                    path == "/api/p2p/link" || path == "/api/p2p/link/status")) {
                    /* 收件端口只接受这些动作；token 由 PowerShell 侧逐请求校验。
                       status / open / close / list / neighbors / offers /
                       offer/reply / history / messages / links /
                       link/reply 只能从本机主监听调用，
                       外部读不到已收到的聊天内容与待处理的连接请求。
                       abort 只删自己那个 .part，读不了文件也改不了设置。 */
                    reply = "{\"ok\":false,\"error\":\"p2p port: route not allowed\"}";
                } else if (path.StartsWith("/api/http", StringComparison.Ordinal)) {
                    reply = await RemoteHttp.Handle(body);
                } else if (rawPath.StartsWith("/api/dl/", StringComparison.Ordinal)) {
                    reply = DownloadManager.Handle(rawPath, body);
                } else {
                    long id = Interlocked.Increment(ref _id);
                    _queue.Add(new BridgeReq { Id = id, Path = rawPath, Body = body });
                    reply = null;
                    /* 40s default: a resumed transfer verifies the whole .part
                       on end; 20s was too tight on slow disks for large worlds.
                       /api/fs/sha1 hashes the whole file and /api/fs/size walks
                       whole trees, so allow 120s for those two. */
                    int spins = (rawPath.StartsWith("/api/fs/sha1") ||
                                 rawPath.StartsWith("/api/fs/size")) ? 4800 : 1600;
                    for (int i = 0; i < spins; i++) {
                        if (_replies.TryRemove(id, out reply)) break;
                        await Task.Delay(25);
                    }
                    if (reply == null) reply = "{\"error\":\"dispatch timeout\"}";
                }

                bool isHtml = path == "/" || path.StartsWith("/auth/", StringComparison.Ordinal) || path == "/callback" || path == "/complete" || path.EndsWith(".html") || path.EndsWith(".js") || path.EndsWith(".css");
                string ct = path.EndsWith(".js") ? "application/javascript; charset=utf-8"
                    : path.EndsWith(".css") ? "text/css; charset=utf-8"
                    : isHtml ? "text/html; charset=utf-8" : "application/json; charset=utf-8";
                byte[] data = Encoding.UTF8.GetBytes(reply);
                StringBuilder header = new StringBuilder();
                header.Append("HTTP/1.1 200 OK\r\n");
                header.Append("Content-Type: ").Append(ct).Append("\r\n");
                header.Append("Content-Length: ").Append(data.Length).Append("\r\n");
                header.Append("Cache-Control: no-store\r\n");
                header.Append("Access-Control-Allow-Origin: *\r\n");
                header.Append("Access-Control-Allow-Headers: *\r\n");
                header.Append("Access-Control-Allow-Methods: GET,POST,OPTIONS\r\n");
                header.Append("Connection: close\r\n\r\n");
                byte[] hb = Encoding.UTF8.GetBytes(header.ToString());
                Task w1 = stream.WriteAsync(hb, 0, hb.Length);
                if (await Task.WhenAny(w1, Task.Delay(5000)) != w1) return;
                await w1;
                Task w2 = stream.WriteAsync(data, 0, data.Length);
                if (await Task.WhenAny(w2, Task.Delay(5000)) != w2) return;
                await w2;
                await stream.FlushAsync();
            } catch (ObjectDisposedException) {
            } catch (IOException) {
            } catch (Exception) {
            }
        }
    }
}
'@
)
# First run compiles twice (one to load, one to emit); every later start skips
# compilation entirely. Emission is best-effort and must never break startup.
if (-not $script:csCached -and $script:csText -and $script:cacheDll) {
    try {
        if (-not (Test-Path -LiteralPath $script:cacheDir)) {
            New-Item -ItemType Directory -Path $script:cacheDir -Force | Out-Null
        }
        Add-Type -TypeDefinition $script:csText -OutputAssembly $script:cacheDll -ErrorAction Stop
        W ('C# DLL cache written: ' + $script:cacheDll)
    } catch { W ('C# DLL cache skipped: ' + $_.Exception.Message) }
}
} catch { W ('C# compile failed: ' + $_.Exception.Message); W ($_.ScriptStackTrace); exit 1 }
if (-not ('BridgeServer' -as [type])) {
    W 'C# compile failed: BridgeServer type missing (Add-Type returned no type)'
    exit 1
}
if (-not $script:csCached) { W 'in-process C# server compiled' }

function Json($o) { $o | ConvertTo-Json -Compress -Depth 8 }

$script:javaCache = $null
function Get-JavaList {
    if ($null -ne $script:javaCache) { return $script:javaCache }
    $found = @()
    $roots = @()
    if ($env:JAVA_HOME) { $roots += (Join-Path $env:JAVA_HOME 'bin') }
    $pf = $env:ProgramFiles
    $pf86 = ${env:ProgramFiles(x86)}
    $la = $env:LOCALAPPDATA
    $roots += @(
        (Join-Path $pf 'Java'), (Join-Path $pf86 'Java'),
        (Join-Path $pf 'Eclipse Adoptium'), (Join-Path $la 'Programs\Eclipse Adoptium'),
        (Join-Path $pf 'BellSoft'), (Join-Path $pf 'Zulu'),
        (Join-Path $pf 'Amazon Corretto'), (Join-Path $pf 'Microsoft'),
        (Join-Path $la 'Programs\Java'),
        (Join-Path $Root 'Launcher\Java')
    )
    # PATH 里已有的 java.exe 直接采信，不扫盘
    foreach ($part in ($env:PATH -split ';')) {
        if (-not $part) { continue }
        $cand = Join-Path $part 'java.exe'
        if (Test-Path -LiteralPath $cand) { $roots += $cand }
    }
    $seen = @{}
    foreach ($r in $roots) {
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        $exes = @()
        if ((Get-Item -LiteralPath $r).PSIsContainer) {
            # 限定 3 层，避免递归整个 Program Files / Microsoft 目录
            $exes = @(Get-ChildItem -LiteralPath $r -Recurse -Depth 3 -Filter 'java.exe' -File -ErrorAction SilentlyContinue)
        } else {
            $exes = @(Get-Item -LiteralPath $r)
        }
        foreach ($exe in $exes) {
            $full = $exe.FullName
            if ($seen.ContainsKey($full)) { continue }
            $seen[$full] = $true
            $v = 'unknown'
            try {
                $out = & $full -version 2>&1 | Select-Object -First 1
                if ($out -match '"(\d+)(?:\.(\d+))?') { $v = if ($Matches[1] -eq '1') { $Matches[2] } else { $Matches[1] } }
            } catch { }
            $found += @{ path = $full; version = [string]$v }
        }
    }
    $script:javaCache = @($found)
    return $script:javaCache
}

function QueryMap([string]$q) {
    $m = @{}
    foreach ($p in ($q -split '&')) {
        if (-not $p) { continue }
        $e = $p.IndexOf('=')
        if ($e -gt 0) {
            $k = [Uri]::UnescapeDataString($p.Substring(0, $e).Replace('+', ' '))
            $v = [Uri]::UnescapeDataString($p.Substring($e + 1).Replace('+', ' '))
            $m[$k] = $v
        }
    }
    return $m
}
function Dispatch([string]$rawPath, [string]$body) {
    $qpos = $rawPath.IndexOf('?')
    $path = if ($qpos -ge 0) { $rawPath.Substring(0, $qpos) } else { $rawPath }
    $query = if ($qpos -ge 0) { $rawPath.Substring($qpos + 1) } else { '' }
    $o = $null
    if ($body) { try { $o = $body | ConvertFrom-Json } catch { } }

    # 授权服务重定向回本地：路径与参考实现一致（/callback），兼容旧 /auth/callback
    if ($path -eq '/auth/callback' -or $path -eq '/callback') {
        $kv = QueryMap $query
        if ($body -and $body -notmatch '^\s*\{') { foreach ($e in (QueryMap $body).GetEnumerator()) { $kv[$e.Key] = $e.Value } }
        $st = [string]$kv['state']
        if ($st) { $script:authCb[$st] = $kv }
        return '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><title>授权完成</title></head><body style="font-family:Microsoft YaHei UI,sans-serif;padding:40px;color:#1a202c"><h2>授权已完成</h2><p>可以关闭此页，回到启动器继续操作。</p></body></html>'
    }
    if ($path -eq '/api/auth/poll') {
        $kv = QueryMap $query
        $st = [string]$kv['state']
        if ($st -and $script:authCb.ContainsKey($st)) {
            $v = $script:authCb[$st]
            $script:authCb.Remove($st)
            return (Json @{ ok = $true; data = $v })
        }
        return (Json @{ ok = $false })
    }

    if ($path -eq '/' -or $path -eq '/index.html') {
        $f = Join-Path $Root 'index.html'
        if (Test-Path $f) { return [IO.File]::ReadAllText($f, [Text.Encoding]::UTF8) }
        return '<h1>index.html missing</h1>'
    }

    switch -Regex ($path) {
        '^/api/ping' {
            # Heartbeat: idle timeout is 90s, so the page must poke the bridge
            # while it is open. Any request also refreshes the loop's $last.
            return (Json @{ ok = $true; build = $Build; port = $script:port;
                uptime = [int]((Get-Date) - $script:started).TotalSeconds;
                dialogs = $script:dialogJobs.Count; time = (Get-Date).ToString('o') })
        }
        '^/api/p2p/status' {
            $notes = Get-P2pNoteMap
            $items = @()
            try {
                if (Test-Path -LiteralPath $script:p2pInbox) {
                    $items = @(Get-ChildItem -LiteralPath $script:p2pInbox -File -Force -ErrorAction Stop |
                        Where-Object { $_.Extension -ne '.part' } |
                        ForEach-Object {
                            $n = $notes[($_.Name + '|' + $_.Length)]
                            $nt = ''; $fr = ''; $tm = ''
                            if ($n) { $nt = [string]$n.note; $fr = [string]$n.from; $tm = [string]$n.time }
                            @{ name = $_.Name; size = $_.Length;
                                mtime = $_.LastWriteTimeUtc.ToString('o');
                                note = $nt; from = $fr; noteTime = $tm }
                        })
                }
            } catch { }
            return (Json @{ ok = $true; enabled = ($server.P2pPort -gt 0);
                port = $server.P2pPort; token = $script:p2pToken; selfId = $script:p2pSelfId;
                inbox = $script:p2pInbox; ips = @(Get-P2pIps); items = @($items) })
        }
        '^/api/p2p/open' {
            try {
                # 空 inbox = 恢复默认；不沿用上次的自定义目录。
                $dir = if ($o.inbox) { [string]$o.inbox } else { Join-Path $Root 'Launcher\Inbox' }
                if (-not (Test-Path -LiteralPath $dir)) {
                    New-Item -ItemType Directory -Path $dir -Force | Out-Null
                }
                $script:p2pInbox = $dir
                $script:p2pToken = [Guid]::NewGuid().ToString('N').Substring(0, 16)
                $script:p2pSelfId = [Guid]::NewGuid().ToString('N').Substring(0, 16)
                $script:p2pSessions = @{}
                # 断点续传：近期 .part 要留着，发送方重发时能从已收字节接着走。
                # 只清超过 24 小时的孤儿 .part，避免收件箱里堆垃圾。
                Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                    Where-Object { ($_.Extension -eq '.part' -or $_.Name.EndsWith('.part.blocks')) -and
                        $_.LastWriteTime -lt (Get-Date).AddHours(-24) } |
                    Remove-Item -Force -ErrorAction SilentlyContinue
                $base = $script:port + 1
                $res = ''
                for ($t = 0; $t -lt 20; $t++) {
                    $res = $server.EnableP2p($base + $t)
                    if ($res -eq 'ok' -or $res -eq 'already') { break }
                }
                if ($res -ne 'ok' -and $res -ne 'already') {
                    return (Json @{ ok = $false; error = ('无法开启收件端口：' + $res) })
                }
                return (Json @{ ok = $true; port = $server.P2pPort;
                    token = $script:p2pToken; selfId = $script:p2pSelfId;
                    inbox = $script:p2pInbox; ips = @(Get-P2pIps) })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/close' {
            $server.DisableP2p()
            $script:p2pSessions = @{}
            $script:p2pToken = ''
            $script:p2pSelfId = ''
            return (Json @{ ok = $true; enabled = $false })
        }
        '^/api/p2p/discover' {
            # 自动发现：无需口令，只在用户点了「允许接收」之后才可能答。
            # 响应里带上一次性口令，是为了让发送方不必手动抄；同网段内可见，
            # 界面会写明「不希望被看到就别开接收」。该通道仍只能往固定收件箱写文件。
            if (-not $script:p2pToken -or $server.P2pPort -le 0) {
                return (Json @{ ok = $false; error = '对方未开启接收' })
            }
            return (Json @{ ok = $true; name = [Net.Dns]::GetHostName(); build = $Build;
                port = $server.P2pPort; token = $script:p2pToken; selfId = $script:p2pSelfId;
                inbox = $script:p2pInbox })
        }
        '^/api/p2p/neighbors' {
            # 本机主监听专用：用系统 ARP 邻居表缩小探测范围，不用盲扫整个 /24。
            $ips = @()
            try {
                $lines = @(& arp.exe -a 2>$null)
                foreach ($l in $lines) {
                    $m = [regex]::Match([string]$l, '^\s*(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\s')
                    if (-not $m.Success) { continue }
                    $ip = $m.Groups[1].Value
                    $b = $ip.Split('.')
                    $a = [int]$b[0]
                    if ($ip -eq '127.0.0.1' -or $ip.StartsWith('169.254.')) { continue }
                    if ($a -ge 224 -and $a -le 239) { continue }
                    if ([int]$b[3] -eq 255) { continue }
                    $ips += $ip
                }
            } catch { }
            $ips = @($ips | Sort-Object -Unique)
            return (Json @{ ok = $true; ips = @($ips); own = @(Get-P2pIps) })
        }
        # 接收方确认：发送方先把整批文件清单递过来，收方网页弹框，
        # 同意之后发送方才开始 begin。这两个动作能被收件端口访问，
        # offers / offer/reply / history 只能从本机主监听调用。
        '^/api/p2p/offer$' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $fs = @()
                foreach ($f in @($o.files)) {
                    if ($null -eq $f) { continue }
                    $nm = Get-P2pName ([string]$f.name)
                    $sz = [long]$f.size
                    if ($sz -lt 0 -or $sz -gt 4294967296) { continue }
                    $fs += ,([pscustomobject]@{ name = $nm; size = $sz })
                    if ($fs.Count -ge 50) { break }
                }
                if ($fs.Count -eq 0) { return (Json @{ ok = $false; error = '文件清单为空' }) }
                $msg = ''
                if ($o.note) { $msg = [string]$o.note; if ($msg.Length -gt 500) { $msg = $msg.Substring(0, 500) } }
                $from = ''
                if ($o.from) { $from = [string]$o.from; if ($from.Length -gt 80) { $from = $from.Substring(0, 80) } }
                $oid = [Guid]::NewGuid().ToString('N').Substring(0, 16)
                $script:p2pOffers[$oid] = @{ files = @($fs); total = [long]$o.total;
                    note = $msg; from = $from; state = 'pending';
                    exp = (Get-Date).AddSeconds(120); time = (Get-Date).ToString('o') }
                return (Json @{ ok = $true; oid = $oid })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/offer/status$' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            return (Json @{ ok = $true; state = (Get-P2pOfferState ([string]$o.oid)) })
        }
        '^/api/p2p/offers$' {
            $now = Get-Date
            foreach ($k in @($script:p2pOffers.Keys)) {
                if ($script:p2pOffers[$k].exp -lt $now) { $script:p2pOffers.Remove($k) }
            }
            $list = @()
            foreach ($k in @($script:p2pOffers.Keys)) {
                $x = $script:p2pOffers[$k]
                if ($x.state -ne 'pending') { continue }
                $list += ,([pscustomobject]@{ oid = $k; files = @($x.files); total = $x.total;
                    note = $x.note; from = $x.from; time = $x.time })
            }
            return (Json @{ ok = $true; offers = @($list) })
        }
        '^/api/p2p/offer/reply$' {
            $oid = [string]$o.oid
            if (-not $script:p2pOffers.ContainsKey($oid)) {
                return (Json @{ ok = $false; error = '这条请求已过期' })
            }
            $st = if ([string]$o.action -eq 'accept') { 'accepted' } else { 'rejected' }
            $script:p2pOffers[$oid].state = $st
            return (Json @{ ok = $true; state = $st })
        }
        '^/api/p2p/history$' {
            return (Json @{ ok = $true; items = @(Get-P2pHistory) })
        }
        '^/api/p2p/history/add$' {
            try {
                $nm = Get-P2pName ([string]$o.name)
                Add-P2pHistory ([pscustomobject]@{ dir = [string]$o.dir; name = $nm;
                    size = [long]$o.size; peer = [string]$o.peer; note = [string]$o.note;
                    time = (Get-Date).ToString('o') })
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        # ---------- 连接请求（联机页「连接记忆」用）----------
        # A 点「一键连接」→ 本地生成大厅编号 → 这里递给 B → B 网页弹确认窗。
        # 编号只在请求里临时传递，记忆文件只写名字和头像，绝不写地址。
        '^/api/p2p/link$' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $lid = [string]$o.id
                if (-not $lid -or $lid.Length -gt 80) { return (Json @{ ok = $false; error = '请求标识无效' }) }
                if ($script:p2pLinks.ContainsKey($lid)) { return (Json @{ ok = $true; dup = $true }) }
                $who = [string]$o.from; if ($who.Length -gt 80) { $who = $who.Substring(0, 80) }
                $av  = [string]$o.avatar
                if ($av.Length -gt 24000) { $av = '' }   # 只收很小的头像 data URL，超了就留空
                if ($av -and -not $av.StartsWith('data:image/')) { $av = '' }
                $cd  = [string]$o.code
                if ($cd.Length -gt 64) { return (Json @{ ok = $false; error = '大厅编号无效' }) }
                $rp  = [string]$o.replyTo; if ($rp.Length -gt 120) { $rp = '' }
                $script:p2pLinks[$lid] = @{ id = $lid; from = $who; avatar = $av; code = $cd;
                    replyTo = $rp; state = 'pending'; exp = (Get-Date).AddSeconds(120);
                    time = (Get-Date).ToString('o') }
                return (Json @{ ok = $true; id = $lid })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        # 本机主监听专用：列出还没处理完的连接请求（含已同意/已拒绝，供清理）
        '^/api/p2p/links$' {
            $now = Get-Date
            foreach ($k in @($script:p2pLinks.Keys)) {
                if ($script:p2pLinks[$k].exp -lt $now) { $script:p2pLinks.Remove($k) }
            }
            $list = @()
            foreach ($k in @($script:p2pLinks.Keys)) {
                $x = $script:p2pLinks[$k]
                if ($x.state -ne 'pending') { continue }
                $list += ,([pscustomobject]@{ id = $x.id; from = $x.from; avatar = $x.avatar;
                    code = $x.code; replyTo = $x.replyTo; time = $x.time })
            }
            return (Json @{ ok = $true; items = $list })
        }
        '^/api/p2p/link/reply$' {
            $lid = [string]$o.id
            if (-not $script:p2pLinks.ContainsKey($lid)) {
                return (Json @{ ok = $false; error = '这条连接请求已过期' })
            }
            $st = if ([string]$o.action -eq 'accept') { 'accepted' } else { 'rejected' }
            $x = $script:p2pLinks[$lid]
            $x.state = $st
            # 同意时把「我方」名字与头像回给发起方，供它写进连接记忆。
            # 只回名字和头像，不回任何 IP / 端口 / 口令。
            if ($st -eq 'accepted') {
                $pn = [string]$o.name; if ($pn.Length -gt 80) { $pn = $pn.Substring(0, 80) }
                $pa = [string]$o.avatar
                if ($pa.Length -gt 24000 -or ($pa -and -not $pa.StartsWith('data:image/'))) { $pa = '' }
                $x.peerName = $pn; $x.peerAvatar = $pa
            }
            return (Json @{ ok = $true; state = $st })
        }
        # 外部可查：发起方轮询看对方有没有点「同意连接」
        '^/api/p2p/link/status$' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对' }) }
            $lid = [string]$o.id
            if (-not $script:p2pLinks.ContainsKey($lid)) {
                return (Json @{ ok = $true; state = 'expired' })
            }
            $x = $script:p2pLinks[$lid]
            if ($x.exp -lt (Get-Date)) { $script:p2pLinks.Remove($lid); return (Json @{ ok = $true; state = 'expired' }) }
            return (Json @{ ok = $true; state = [string]$x.state;
                name = [string]$x.peerName; avatar = [string]$x.peerAvatar })
        }
        # ---------- 好友聊天 ----------
        # 一条文字一次 POST，不分块、不落文件、不进收件箱。
        # 仍然走 Test-P2pToken：对方没开接收 / 口令变了就拒，不静默丢。
        '^/api/p2p/message$' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $mid = [string]$o.id
                if (-not $mid -or $mid.Length -gt 80) { return (Json @{ ok = $false; error = '消息标识无效' }) }
                if ($script:p2pChatSeen.ContainsKey($mid)) { return (Json @{ ok = $true; dup = $true }) }
                $txt = [string]$o.text
                if ($txt.Length -gt 2000) { $txt = $txt.Substring(0, 2000) }
                if (-not $txt.Trim()) { return (Json @{ ok = $false; error = '消息为空' }) }
                $frm = [string]$o.from
                if ($frm.Length -gt 80) { $frm = $frm.Substring(0, 80) }
                $sid = [string]$o.selfId
                if ($sid.Length -gt 80) { $sid = $sid.Substring(0, 80) }
                # 群聊：group=短 gid、gn=群名、gm=成员名 JSON 数组、replyTo=回连地址。
                # 四个字段都是纯字符串，只在本机内存队列里过一遍，不落盘、不进收件箱。
                # 旧版网页不读这几个字段，行为完全不变；旧版桥不认 group 字段时
                # 网页会退回按发送者名字归档，不丢消息。
                $grp = [string]$o.group
                if ($grp.Length -gt 40) { $grp = $grp.Substring(0, 40) }
                $gnm = [string]$o.gn
                if ($gnm.Length -gt 40) { $gnm = $gnm.Substring(0, 40) }
                $gmm = [string]$o.gm
                if ($gmm.Length -gt 600) { $gmm = $gmm.Substring(0, 600) }
                $rto = [string]$o.replyTo
                if ($rto.Length -gt 80) { $rto = $rto.Substring(0, 80) }
                $script:p2pChatSeen[$mid] = (Get-Date).AddMinutes(10)
                $script:p2pChat += ,([pscustomobject]@{ id = $mid; text = $txt; from = $frm;
                    selfId = $sid; group = $grp; gn = $gnm; gm = $gmm;
                    replyTo = $rto; time = (Get-Date).ToString('o') })
                if ($script:p2pChat.Count -gt 200) {
                    $script:p2pChat = @($script:p2pChat | Select-Object -Last 200)
                }
                return (Json @{ ok = $true; id = $mid })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        # 本机主监听专用：取走即清空。外部从收件端口访问会被 C# 白名单挡掉。
        '^/api/p2p/messages$' {
            $now = Get-Date
            foreach ($k in @($script:p2pChatSeen.Keys)) {
                if ($script:p2pChatSeen[$k] -lt $now) { $script:p2pChatSeen.Remove($k) }
            }
            $list = @($script:p2pChat)
            $script:p2pChat = @()
            return (Json @{ ok = $true; items = $list })
        }
        '^/api/p2p/hello' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            return (Json @{ ok = $true; name = [Net.Dns]::GetHostName(); inbox = $script:p2pInbox })
        }
        '^/api/p2p/begin' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $nm = Get-P2pName ([string]$o.name)
                $sz = [long]$o.size
                if ($sz -lt 0 -or $sz -gt 4294967296) { return (Json @{ ok = $false; error = '文件大小不合法' }) }
                # 轻量内容指纹：发送方只取文件头 / 中 / 尾三段算的非加密哈希。
                # 用来防「同名同大小、内容却换了」时接着旧 .part 拼出坏文件。
                # 不是 SHA1，也不写进收到的文件；旧版网页不带 fp 时保持旧 key。
                $fp = ''
                if ($o.fp) {
                    $fp = [string]$o.fp
                    if ($fp.Length -gt 64) { $fp = $fp.Substring(0, 64) }
                    $fp = $fp -replace '[^0-9a-fA-F]', ''
                }
                # .part 文件名由「文件名 + 大小 + 内容指纹」派生，不再用随机 GUID：
                # 断线后重新 begin 能找到同一份半成品，从 got 接着发；内容变了就
                # 自然落到另一份 .part，从头收，不会把两个版本拼在一起。
                $keySrc = $nm + '|' + $sz
                if ($fp) { $keySrc = $keySrc + '|' + $fp }
                $keyBytes = [Text.Encoding]::UTF8.GetBytes($keySrc)
                $khash = [Security.Cryptography.SHA1]::Create()
                try { $keyHash = [BitConverter]::ToString($khash.ComputeHash($keyBytes)).Replace('-', '').ToLower().Substring(0, 16) }
                finally { $khash.Dispose() }
                $tmp = Join-Path $script:p2pInbox ($keyHash + '.part')
                $blocksFile = $tmp + '.blocks'
                # 并行分块：块固定 1 MiB，用位图记已完成块，允许任意顺序到达。
                # 位图落盘才能跨会话续传：断线重发时只补没打勾的块。
                $blk = 1048576
                $nb = [int][Math]::Ceiling($sz / [double]$blk)
                $par = ($o.par -eq 1 -or $o.par -eq '1' -or $o.par -eq $true)
                $bits = New-Object 'bool[]' ([Math]::Max(1, $nb))
                $got = [long]0
                if ($par -and (Test-Path -LiteralPath $tmp) -and (Test-Path -LiteralPath $blocksFile)) {
                    $bt = [IO.File]::ReadAllText($blocksFile)
                    for ($i = 0; $i -lt $nb -and $i -lt $bt.Length; $i++) {
                        if ($bt[$i] -eq '1') { $bits[$i] = $true }
                    }
                    for ($i = 0; $i -lt $nb; $i++) {
                        if ($bits[$i]) { $got += [Math]::Min([long]$blk, $sz - ([long]$i * $blk)) }
                    }
                    if ((Get-Item -LiteralPath $tmp).Length -lt $sz) {
                        $pfs = [IO.File]::Open($tmp, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
                        try { $pfs.SetLength($sz) } finally { $pfs.Dispose() }
                    }
                } elseif ($par -and (Test-Path -LiteralPath $tmp)) {
                    # 旧顺序模式留下的 .part 没有位图，退回顺序续传，别丢已收字节。
                    $par = $false
                    $got = (Get-Item -LiteralPath $tmp).Length
                    if ($got -gt $sz) {
                        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                        $got = 0
                    }
                } elseif (Test-Path -LiteralPath $tmp) {
                    $got = (Get-Item -LiteralPath $tmp).Length
                    if ($got -gt $sz) {
                        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                        $got = 0
                    }
                }
                if ($got -eq 0) {
                    if ($par) {
                        # 预分配：乱序 Seek 写要求 .part 一开始就有完整长度。
                        $pfs = [IO.File]::Open($tmp, [IO.FileMode]::OpenOrCreate,
                            [IO.FileAccess]::Write, [IO.FileShare]::Read)
                        try { $pfs.SetLength($sz) } finally { $pfs.Dispose() }
                    } else {
                        [IO.File]::WriteAllBytes($tmp, @())
                    }
                }
                $bitsText = ''
                for ($i = 0; $i -lt $nb; $i++) { if ($bits[$i]) { $bitsText += '1' } else { $bitsText += '0' } }

                # 边写边算 SHA1：正常路径（无断点）完全不重读文件，
                # end 只做 TransformFinalBlock。续传时 hasher 缺前段状态，
                # 由 end 退回整文件 Get-FileHash 一次；begin 这里绝不做重活，
                # 否则大世界续传会读几 GB、卡爆 20s 分发等待。
                $h = [Security.Cryptography.SHA1]::Create()
                $partial = ($got -gt 0)
                # 附言是独立元数据：不写进 .part、不改文件一个字节。
                # 旧版发送方不带 note；旧版接收桥会直接忽略这个字段。
                $msg = ''
                if ($o.note) { $msg = [string]$o.note; if ($msg.Length -gt 500) { $msg = $msg.Substring(0, 500) } }
                $id = [Guid]::NewGuid().ToString('N').Substring(0, 12)
                $from = ''
                if ($o.from) { $from = [string]$o.from; if ($from.Length -gt 80) { $from = $from.Substring(0, 80) } }
                $script:p2pSessions[$id] = @{ name = $nm; size = $sz; got = $got; tmp = $tmp;
                    hash = $h; partial = $partial; note = $msg; from = $from; par = $par;
                    bits = $bits; nb = $nb; blk = $blk; blocksFile = $blocksFile }
                return (Json @{ ok = $true; id = $id; name = $nm; got = $got;
                    par = $par; bits = $bitsText; resumed = ($got -gt 0) })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/chunk' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $sid = [string]$o.id
                if (-not $script:p2pSessions.ContainsKey($sid)) {
                    return (Json @{ ok = $false; error = '传输会话不存在或已结束' })
                }
                $s = $script:p2pSessions[$sid]
                $off = [long]$o.off
                $bytes = [Convert]::FromBase64String([string]$o.b64)
                if ($s.par) {
                    # 乱序写：按 offset Seek，位图去重（重试同一块是幂等的）。
                    $blk = [long]$s.blk
                    if ($off -lt 0 -or ($off % $blk) -ne 0) {
                        return (Json @{ ok = $false; error = '分块偏移不合法' })
                    }
                    $idx = [int]($off / $blk)
                    if ($idx -lt 0 -or $idx -ge [int]$s.nb) {
                        return (Json @{ ok = $false; error = '分块序号越界' })
                    }
                    $want = [Math]::Min($blk, [long]$s.size - $off)
                    if ($bytes.Length -ne $want) {
                        return (Json @{ ok = $false; error = '分块长度不合法' })
                    }
                    if (-not $s.bits[$idx]) {
                        $fs = [IO.File]::Open([string]$s.tmp, [IO.FileMode]::Open,
                            [IO.FileAccess]::Write, [IO.FileShare]::Read)
                        try {
                            $null = $fs.Seek($off, [IO.SeekOrigin]::Begin)
                            $fs.Write($bytes, 0, $bytes.Length)
                        } finally { $fs.Dispose() }
                        $s.bits[$idx] = $true
                        $s.got = [long]$s.got + $bytes.Length
                        $bt = ''
                        for ($i = 0; $i -lt [int]$s.nb; $i++) { if ($s.bits[$i]) { $bt += '1' } else { $bt += '0' } }
                        [IO.File]::WriteAllText([string]$s.blocksFile, $bt, [Text.Encoding]::ASCII)
                    }
                    return (Json @{ ok = $true; got = $s.got })
                }
                if ($off -ne [long]$s.got) {
                    return (Json @{ ok = $false; error = '分块顺序错乱'; got = $s.got })
                }
                $fs = [IO.File]::Open([string]$s.tmp, [IO.FileMode]::Append,
                    [IO.FileAccess]::Write, [IO.FileShare]::Read)
                try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
                if (-not $s.partial) {
                    $null = $s.hash.TransformBlock($bytes, 0, $bytes.Length, $bytes, 0)
                }
                $s.got = [long]$s.got + $bytes.Length
                return (Json @{ ok = $true; got = $s.got })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/end' {
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $sid = [string]$o.id
                if (-not $script:p2pSessions.ContainsKey($sid)) {
                    return (Json @{ ok = $false; error = '传输会话不存在或已结束' })
                }
                $s = $script:p2pSessions[$sid]
                if ([long]$s.got -ne [long]$s.size) {
                    # 不删 .part：下次 begin 会按 got 续传，丢掉就白传了。
                    $script:p2pSessions.Remove($sid)
                    return (Json @{ ok = $false; error = '收到的字节数与声明大小不一致，已保留断点' })
                }
                $dest = Join-Path $script:p2pInbox ([string]$s.name)
                if (Test-Path -LiteralPath $dest) {
                    $stem = [IO.Path]::GetFileNameWithoutExtension($dest)
                    $ext = [IO.Path]::GetExtension($dest)
                    $i = 2
                    while (Test-Path -LiteralPath $dest) {
                        $dest = Join-Path $script:p2pInbox ($stem + ' (' + $i + ')' + $ext)
                        $i++
                    }
                }
                $got = [long]$s.got
                [IO.File]::Move([string]$s.tmp, $dest)
                if ($s.note) {
                    # 键用「最终文件名|字节数」，与 status/list 里的匹配规则一致。
                    $key = [IO.Path]::GetFileName($dest) + '|' + [string]$got
                    Add-P2pNote $key $s.note ([Net.Dns]::GetHostName())
                }
                $sha = ''
                try {
                    if ($s.par -or $s.partial) {
                        # 并行乱序写没有可用的增量 hasher；续传也缺前段状态。
                        # 这两种情况都整文件校验一次，是并行化换吞吐的代价。
                        $sha = (Get-FileHash -LiteralPath $dest -Algorithm SHA1).Hash.ToLower()
                    } else {
                        # 正常路径：边写边算，完全不重读文件（4 GiB 慢盘不再吃掉 30s）。
                        $null = $s.hash.TransformFinalBlock(@(), 0, 0)
                        $sha = [BitConverter]::ToString($s.hash.Hash).Replace('-', '').ToLower()
                    }
                } catch {
                    # hasher / 校验异常时不让已经落好的文件判失败，再退回整文件校验。
                    try { $sha = (Get-FileHash -LiteralPath $dest -Algorithm SHA1).Hash.ToLower() } catch { }
                }
                try { $s.hash.Dispose() } catch { }
                if ($s.par) { Remove-Item -LiteralPath ([string]$s.blocksFile) -Force -ErrorAction SilentlyContinue }
                Add-P2pHistory ([pscustomobject]@{ dir = 'in'; name = [IO.Path]::GetFileName($dest);
                    size = $got; peer = $s.from; note = $s.note; time = (Get-Date).ToString('o') })
                $script:p2pSessions.Remove($sid)
                return (Json @{ ok = $true; path = $dest; size = $got; sha1 = $sha })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/abort' {
            # 发送方重新选了文件：主动放弃旧断点，清掉 .part，不堆垃圾。
            # key 必须与 begin 完全一致（含内容指纹），不接受任意路径。
            if (-not (Test-P2pToken $o)) { return (Json @{ ok = $false; error = '口令不对或对方未开启接收' }) }
            try {
                $nm = Get-P2pName ([string]$o.name)
                $sz = [long]$o.size
                $fp = ''
                if ($o.fp) {
                    $fp = [string]$o.fp
                    if ($fp.Length -gt 64) { $fp = $fp.Substring(0, 64) }
                    $fp = $fp -replace '[^0-9a-fA-F]', ''
                }
                $keySrc = $nm + '|' + $sz
                if ($fp) { $keySrc = $keySrc + '|' + $fp }
                $keyBytes = [Text.Encoding]::UTF8.GetBytes($keySrc)
                $khash = [Security.Cryptography.SHA1]::Create()
                try { $keyHash = [BitConverter]::ToString($khash.ComputeHash($keyBytes)).Replace('-', '').ToLower().Substring(0, 16) }
                finally { $khash.Dispose() }
                $tmp = Join-Path $script:p2pInbox ($keyHash + '.part')
                if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                if (Test-Path -LiteralPath ($tmp + '.blocks')) {
                    Remove-Item -LiteralPath ($tmp + '.blocks') -Force -ErrorAction SilentlyContinue
                }
                foreach ($k in @($script:p2pSessions.Keys)) {
                    if ($script:p2pSessions[$k].tmp -eq $tmp) {
                        try { $script:p2pSessions[$k].hash.Dispose() } catch { }
                        $script:p2pSessions.Remove($k)
                    }
                }
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/p2p/list' {
            $notes = Get-P2pNoteMap
            $items = @()
            try {
                if (Test-Path -LiteralPath $script:p2pInbox) {
                    $items = @(Get-ChildItem -LiteralPath $script:p2pInbox -File -Force -ErrorAction Stop |
                        Where-Object { $_.Extension -ne '.part' } |
                        ForEach-Object {
                            $n = $notes[($_.Name + '|' + $_.Length)]
                            $nt = ''; $fr = ''; $tm = ''
                            if ($n) { $nt = [string]$n.note; $fr = [string]$n.from; $tm = [string]$n.time }
                            @{ name = $_.Name; size = $_.Length;
                                mtime = $_.LastWriteTimeUtc.ToString('o');
                                note = $nt; from = $fr; noteTime = $tm }
                        })
                }
            } catch { }
            return (Json @{ ok = $true; inbox = $script:p2pInbox; items = @($items) })
        }
        '^/api/selftest' {
            # 默认游戏目录 = 解压根下的 .minecraft，与 start.bat 同级。
            # 不再自动指向 %APPDATA%\.minecraft；想沿用官方启动器存档，在设置里手动改。
            $mcDefault = Join-Path (Split-Path -Parent $Root) '.minecraft'
            $memMB = 0
            try { $memMB = [int]((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1MB) } catch { }
            return (Json @{ ok = $true; build = $Build; port = $script:port; platform = 'windows';
                bridge = 'powershell.exe'; root = $Root; java = @(Get-JavaList);
                defaultGameDir = $mcDefault; totalMemMB = $memMB;
                os64 = [Environment]::Is64BitOperatingSystem;
                uptime = [int]((Get-Date) - $script:started).TotalSeconds;
                dialogs = $script:dialogJobs.Count; time = (Get-Date).ToString('o') })
        }
        '^/api/link/discover' {
            # 参考实现 injects NAID_CLIENT_ID / NAID_CLIENT_SECRET at build time (Secrets.cs,
            # reusable-build.yml). The public repo and public-build-config.json contain no
            # plaintext. This only imports credentials the user already has locally; it never
            # invents one. Local EasyTier lobby codes do not need an account at all.
            try {
                $cid = ''; $sec = ''; $auth = ''; $src = ''
                foreach ($n in @('NAID_CLIENT_ID', 'LAUNCHER_NAID_CLIENT_ID')) {
                    foreach ($scope in @('Process', 'User', 'Machine')) {
                        $v = [Environment]::GetEnvironmentVariable($n, $scope)
                        if ($v) { $cid = $v; $src = 'env:' + $n; break }
                    }
                    if ($cid) { break }
                }
                foreach ($n in @('NAID_CLIENT_SECRET', 'LAUNCHER_NAID_CLIENT_SECRET')) {
                    foreach ($scope in @('Process', 'User', 'Machine')) {
                        $v = [Environment]::GetEnvironmentVariable($n, $scope)
                        if ($v) { $sec = $v; break }
                    }
                    if ($sec) { break }
                }
                $files = @()
                foreach ($base in @($Root, [Environment]::GetFolderPath('ApplicationData'),
                                    [Environment]::GetFolderPath('LocalApplicationData'),
                                    [Environment]::GetFolderPath('UserProfile'))) {
                    if (-not $base) { continue }
                    foreach ($name in @('public-build-config.json', 'public-build-config.local.json', '.env',
                                        'Launcher\public-build-config.json', 'Launcher\.env')) {
                        $files += (Join-Path $base $name)
                    }
                }
                foreach ($f in ($files | Select-Object -Unique)) {
                    if (-not (Test-Path -LiteralPath $f)) { continue }
                    try { $t = [IO.File]::ReadAllText($f) } catch { continue }
                    if (-not $cid) {
                        $m = [regex]::Match($t, 'NAID_CLIENT_ID\s*[=:]\s*"?([^"\r\n,}\s]+)')
                        if ($m.Success) { $cid = $m.Groups[1].Value; $src = $f }
                    }
                    if (-not $sec) {
                        $m = [regex]::Match($t, 'NAID_CLIENT_SECRET\s*[=:]\s*"?([^"\r\n,}\s]+)')
                        if ($m.Success) { $sec = $m.Groups[1].Value }
                    }
                    if (-not $auth) {
                        $m = [regex]::Match($t, '(?:NAID_AUTHORIZE|LinkNaidAuthorizeUrl)\s*[=:]\s*"?([^"\r\n,}\s]+)')
                        if ($m.Success) { $auth = $m.Groups[1].Value }
                    }
                }
                return (Json @{ ok = $true; clientId = $cid; clientSecret = $sec;
                    authorize = $auth; source = $src })
            } catch {
                return (Json @{ ok = $false; error = $_.Exception.Message })
            }
        }
        '^/api/java/rescan' {
            # 下载完 Java 后清缓存重新扫描，让 <root>\Launcher\Java 下的 java.exe 立即出现
            $script:javaCache = $null
            return (Json @{ ok = $true; java = @(Get-JavaList);
                os64 = [Environment]::Is64BitOperatingSystem })
        }
        # /api/http 由 C# RemoteHttp 异步处理（见 HandleConnection），这里不再同步代理上游。
        # 同步 Invoke-WebRequest -TimeoutSec 20 会卡住整条 PS 分发队列，导致后续 /api/*
        # 在网页 8s 超时里被 abort，出现 "signal is aborted without reason"。
        '^/api/http' {
            return (Json @{ status = 0; error = 'C# RemoteHttp did not handle this request' })
        }
        '^/api/fs/read' {
            try { return (Json @{ ok = $true; content = [IO.File]::ReadAllText([string]$o.path, [Text.Encoding]::UTF8) }) }
            catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/write' {
            try {
                $dir = Split-Path -Parent ([string]$o.path)
                if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                # 可选 b64：写二进制（内置默认皮肤 PNG、皮肤缓存）。不传则仍是纯文本写入。
                if ($o.b64) {
                    [IO.File]::WriteAllBytes([string]$o.path, [Convert]::FromBase64String([string]$o.b64))
                } else {
                    [IO.File]::WriteAllText([string]$o.path, [string]$o.content, [Text.UTF8Encoding]::new($false))
                }
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/list' {
            try {
                $items = @(Get-ChildItem -LiteralPath ([string]$o.path) -Force -ErrorAction Stop |
                    ForEach-Object { @{ name = $_.Name; dir = $_.PSIsContainer; size = $_.Length;
                        mtime = $_.LastWriteTimeUtc.ToString('o') } })
                return (Json @{ ok = $true; items = $items })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/proc/start' {
            try {
                $psi = [Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = [string]$o.file
                $psi.Arguments = [string]$o.args
                if ($o.cwd) { $psi.WorkingDirectory = [string]$o.cwd }
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.CreateNoWindow = $true
                if ($o.env) {
                    foreach ($e in $o.env.PSObject.Properties) {
                        $psi.EnvironmentVariables[[string]$e.Name] = [string]$e.Value
                    }
                }
                $p = [Diagnostics.Process]::new()
                $p.StartInfo = $psi
                $sb = [Text.StringBuilder]::new()
                Register-ObjectEvent -InputObject $p -EventName OutputDataReceived -MessageData $sb -Action {
                    if ($EventArgs.Data) { [void]$Event.MessageData.AppendLine($EventArgs.Data) }
                } | Out-Null
                Register-ObjectEvent -InputObject $p -EventName ErrorDataReceived -MessageData $sb -Action {
                    if ($EventArgs.Data) { [void]$Event.MessageData.AppendLine($EventArgs.Data) }
                } | Out-Null
                [void]$p.Start()
                $p.BeginOutputReadLine(); $p.BeginErrorReadLine()
                $script:procs[[string]$p.Id] = @{ proc = $p; log = $sb }
                return (Json @{ ok = $true; pid = $p.Id })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/proc/output' {
            $k = [string]$o.pid
            if (-not $script:procs.ContainsKey($k)) { return (Json @{ ok = $false; error = 'unknown pid' }) }
            $x = $script:procs[$k]
            return (Json @{ ok = $true; output = $x.log.ToString(); exited = $x.proc.HasExited;
                code = $(if ($x.proc.HasExited) { $x.proc.ExitCode } else { $null }) })
        }
        '^/api/proc/stop' {
            # CE 的 Watcher 是 Kill -> taskkill.exe -> 等待超时；这里补齐同样的兜底，
            # 并在最前面加一次 CloseMainWindow，给游戏一次自己保存的机会。
            # 返回 exited / steps，界面据此如实显示「有没有真的退干净」。
            $k = [string]$o.pid
            if (-not $script:procs.ContainsKey($k)) { return (Json @{ ok = $false }) }
            $proc = $script:procs[$k].proc
            $steps = @()
            try {
                try { if ((-not $proc.HasExited) -and $proc.CloseMainWindow()) { $steps += 'graceful' } } catch { }
                if (-not $proc.HasExited) { [void]$proc.WaitForExit(1200) }
                if (-not $proc.HasExited) {
                    try { $proc.Kill(); $steps += 'kill' } catch { }
                    if (-not $proc.HasExited) { [void]$proc.WaitForExit(800) }
                }
                if (-not $proc.HasExited) {
                    try {
                        & taskkill.exe /PID ([int]$proc.Id) /F /T 2>$null | Out-Null
                        $steps += 'taskkill'
                        [void]$proc.WaitForExit(800)
                    } catch { }
                }
                return (Json @{ ok = $true; exited = [bool]$proc.HasExited; steps = @($steps) })
            } catch {
                return (Json @{ ok = $false; error = $_.Exception.Message })
            }
        }
        '^/api/dialog/poll' {
            $kv = QueryMap $query
            $id = [string]$kv['id']
            if ($id -and $script:dialogJobs.ContainsKey($id)) {
                $slot = $script:dialogJobs[$id]
                $job = $slot.job
                if ($job['done']) {
                    $script:dialogJobs.Remove($id)
                    try { $slot.ps.Dispose() } catch { }
                    try { $slot.rs.Close(); $slot.rs.Dispose() } catch { }
                    return (Json @{ ok = $true; done = $true; cancelled = [bool]$job['cancelled'];
                        path = [string]$job['path']; error = [string]$job['error'] })
                }
                return (Json @{ ok = $true; done = $false })
            }
            return (Json @{ ok = $false; error = 'unknown dialog id' })
        }
        '^/api/dialog' {
            # A modal ShowDialog() used to freeze the dispatch loop: every other
            # /api/* request queued behind it and the C# side hit its 20s timeout.
            # Run the dialog in an STA runspace and let the page poll instead.
            $mode = if ($o -and $o.mode) { [string]$o.mode } else { 'file' }
            $filter = if ($o -and $o.filter) { [string]$o.filter } else { '所有文件|*.*' }
            $id = 'd' + (Get-Date).Ticks.ToString()
            try {
                $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
                $rs.ApartmentState = [System.Threading.ApartmentState]::STA
                $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
                $rs.Open()
                $ps = [PowerShell]::Create()
                $ps.Runspace = $rs
                $job = [Hashtable]::Synchronized(@{ done = $false; ok = $false; cancelled = $false; path = ''; error = '' })
                $script:dialogJobs[$id] = @{ job = $job; ps = $ps; rs = $rs }
                $code = @'
param($job, $mode, $filter, $vistaCs)
try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue

    # 置顶 owner：对话框永远压在启动器窗口之上，不会沉到最底层。
    # 1x1、移到屏幕外、TopMost=true、不进任务栏；只作 Z 序锚点，用户看不到。
    $owner = [System.Windows.Forms.Form]::new()
    $owner.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $owner.ShowInTaskbar = $false
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $owner.Location = [System.Drawing.Point]::new(-32000, -32000)
    $owner.Size = [System.Drawing.Size]::new(1, 1)
    $owner.TopMost = $true
    $owner.Show()
    try {
        if (-not ('DlgWin32Top' -as [type])) {
            Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class DlgWin32Top { [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); }' -ErrorAction SilentlyContinue
        }
        [DlgWin32Top]::SetForegroundWindow($owner.Handle) | Out-Null
    } catch { }

    if ($mode -eq 'folder') {
        $picked = ''
        try {
            # Vista 风格大对话框（带地址栏 / 搜索 / 大图标 / 新建文件夹）。
            # 同进程内只编译一次；编译或 COM 调用失败就回退老式树形对话框。
            if (-not ('DlgVistaFolder' -as [type])) {
                # 另一个 runspace 可能已经编译过同名类型；报「已存在」也不算失败，
                # 后面直接尝试调用即可，真不可用才由外层 catch 回退。
                try { Add-Type -TypeDefinition $vistaCs -ErrorAction Stop } catch { }
            }
            $p = ''
            $err = ''
            $r = [DlgVistaFolder]::Pick($owner.Handle, '选择文件夹', [ref]$p, [ref]$err)
            if ($r -eq 0) { $picked = $p }
            elseif ($r -eq 1) { $job['cancelled'] = $true }
            else { throw ('Vista 文件夹对话框失败：' + $err) }
        } catch {
            $job['cancelled'] = $false
            $fb = [System.Windows.Forms.FolderBrowserDialog]::new()
            $fb.Description = '选择文件夹（可新建；也可在网页里直接输入路径）'
            $fb.ShowNewFolderButton = $true
            if ($fb.ShowDialog($owner) -eq 'OK') { $picked = $fb.SelectedPath }
            else { $job['cancelled'] = $true }
        }
        if ($picked) { $job['ok'] = $true; $job['path'] = $picked }
    } else {
        $d = [System.Windows.Forms.OpenFileDialog]::new()
        $d.Title = '选择文件'
        $d.Filter = $filter
        $d.AutoUpgradeEnabled = $true
        if ($d.ShowDialog($owner) -eq 'OK') { $job['ok'] = $true; $job['path'] = $d.FileName }
        else { $job['cancelled'] = $true }
    }
    try { $owner.Close(); $owner.Dispose() } catch { }
} catch { $job['error'] = $_.Exception.Message }
finally { $job['done'] = $true }
'@
                $null = $ps.AddScript($code).AddParameter('job', $job).AddParameter('mode', $mode).AddParameter('filter', $filter).AddParameter('vistaCs', $script:vistaCs)
                $null = $ps.BeginInvoke()
                return (Json @{ ok = $true; pending = $true; id = $id })
            } catch {
                # Fallback: synchronous dialog, at least the button still works.
                try { $script:dialogJobs.Remove($id) } catch { }
                try {
                    $owner = [System.Windows.Forms.Form]::new()
                    $owner.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
                    $owner.ShowInTaskbar = $false
                    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                    $owner.Location = [System.Drawing.Point]::new(-32000, -32000)
                    $owner.Size = [System.Drawing.Size]::new(1, 1)
                    $owner.TopMost = $true
                    $owner.Show()
                    try {
                        if ($mode -eq 'folder') {
                            $d = [System.Windows.Forms.FolderBrowserDialog]::new()
                            $d.Description = '选择文件夹'
                            $d.ShowNewFolderButton = $true
                            if ($d.ShowDialog($owner) -eq 'OK') { return (Json @{ ok = $true; path = $d.SelectedPath }) }
                            return (Json @{ ok = $false; cancelled = $true })
                        }
                        $d = [System.Windows.Forms.OpenFileDialog]::new()
                        $d.Title = '选择文件'
                        $d.Filter = $filter
                        if ($d.ShowDialog($owner) -eq 'OK') { return (Json @{ ok = $true; path = $d.FileName }) }
                        return (Json @{ ok = $false; cancelled = $true })
                    } finally { try { $owner.Close(); $owner.Dispose() } catch { } }
                } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
            }
        }
        '^/api/fs/exists' {
            return (Json @{ ok = $true; exists = (Test-Path -LiteralPath ([string]$o.path)) })
        }
        '^/api/fs/mkdir' {
            try { New-Item -ItemType Directory -Path ([string]$o.path) -Force | Out-Null; return (Json @{ ok = $true }) }
            catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/sha1' {
            try { return (Json @{ ok = $true; sha1 = (Get-FileHash -LiteralPath ([string]$o.path) -Algorithm SHA1).Hash.ToLower() }) }
            catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/image' {
            try {
                $p = [string]$o.path
                $fi = [System.IO.FileInfo]::new($p)
                if (-not $fi.Exists) { return (Json @{ ok = $false; error = '文件不存在' }) }
                if ($fi.Length -gt 1048576) { return (Json @{ ok = $false; error = '图片过大（>1MB），请选皮肤 PNG' }) }
                $mimes = @{ '.png'='image/png'; '.jpg'='image/jpeg'; '.jpeg'='image/jpeg';
                            '.gif'='image/gif'; '.webp'='image/webp'; '.bmp'='image/bmp' }
                $mime = $mimes[$fi.Extension.ToLowerInvariant()]
                if (-not $mime) { return (Json @{ ok = $false; error = '不支持的图片格式（仅 PNG/JPG/GIF/WEBP/BMP）' }) }
                $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($fi.FullName))
                return (Json @{ ok = $true; data = ('data:' + $mime + ';base64,' + $b64) })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        # 实例磁盘占用：只读递归求和，绝不在这里删任何东西。
        '^/api/fs/size' {
            try {
                $p = [string]$o.path
                if (-not (Test-Path -LiteralPath $p)) {
                    return (Json @{ ok = $true; bytes = [long]0; files = 0; dirs = 0; missing = $true })
                }
                $all = @(Get-ChildItem -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue)
                $fl = @($all | Where-Object { -not $_.PSIsContainer })
                $dirs = @($all | Where-Object { $_.PSIsContainer }).Count
                $sum = [long]0
                if ($fl.Count -gt 0) {
                    $m = $fl | Measure-Object -Property Length -Sum
                    if ($m -and $m.Sum) { $sum = [long]$m.Sum }
                }
                return (Json @{ ok = $true; bytes = $sum; files = $fl.Count; dirs = $dirs })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/delete' {
            try { Remove-Item -LiteralPath ([string]$o.path) -Recurse -Force -ErrorAction Stop; return (Json @{ ok = $true }) }
            catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/unzip' {
            try {
                Expand-Archive -LiteralPath ([string]$o.path) -DestinationPath ([string]$o.dest) -Force -ErrorAction Stop
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/port' {
            try {
                $n = if ($o -and $o.n) { [int]$o.n } else { 1 }
                if ($n -lt 1) { $n = 1 }
                if ($n -gt 8) { $n = 8 }
                $ls = @(); $ports = @()
                for ($i = 0; $i -lt $n; $i++) {
                    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
                    $l.Start()
                    $ls += $l
                    $ports += ([Net.IPEndPoint]$l.LocalEndpoint).Port
                }
                foreach ($l in $ls) { $l.Stop() }
                return (Json @{ ok = $true; ports = $ports })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/proc/run' {
            try {
                $psi = [Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = [string]$o.file
                $psi.Arguments = [string]$o.args
                if ($o.cwd) { $psi.WorkingDirectory = [string]$o.cwd }
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.CreateNoWindow = $true
                $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
                $p = [Diagnostics.Process]::new()
                $p.StartInfo = $psi
                [void]$p.Start()
                $outTask = $p.StandardOutput.ReadToEndAsync()
                $errTask = $p.StandardError.ReadToEndAsync()
                $ms = if ($o.timeout) { [int]$o.timeout } else { 20000 }
                if (-not $p.WaitForExit($ms)) {
                    try { $p.Kill() } catch { }
                    return (Json @{ ok = $false; error = 'timeout' })
                }
                $out = [string]$outTask.GetAwaiter().GetResult() + [string]$errTask.GetAwaiter().GetResult()
                return (Json @{ ok = $true; output = $out; code = $p.ExitCode })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/lan/broadcast' {
            try {
                $u = [Net.Sockets.UdpClient]::new()
                $b = [Text.Encoding]::UTF8.GetBytes('[MOTD]' + [string]$o.motd + '[/MOTD][AD]' + [string]$o.port + '[/AD]')
                [void]$u.Send($b, $b.Length, '127.0.0.1', 4445)
                $u.Close()
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/browser' {
            try { Start-Process ([string]$o.url); return (Json @{ ok = $true }) }
            catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/copy' {
            try {
                $cs = [string]$o.src; $cd = [string]$o.dest
                $ex = @()
                if ($o.exclude) { $ex = @($o.exclude | ForEach-Object { [string]$_ }) }
                if ($ex.Count -eq 0) {
                    Copy-Item -LiteralPath $cs -Destination $cd -Recurse -Force -ErrorAction Stop
                } else {
                    # Snapshot must skip session.lock: copying it makes the game
                    # think the world is still open. Copy children individually.
                    if (-not (Test-Path -LiteralPath $cd)) { New-Item -ItemType Directory -Path $cd -Force | Out-Null }
                    foreach ($it in (Get-ChildItem -LiteralPath $cs -Force -ErrorAction Stop)) {
                        if ($ex -contains $it.Name) { continue }
                        Copy-Item -LiteralPath $it.FullName -Destination (Join-Path $cd $it.Name) -Recurse -Force -ErrorAction Stop
                    }
                }
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/fs/rename' {
            try {
                [IO.File]::Move([string]$o.src, [string]$o.dest)
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/icon/state' {
            $b64 = ''
            try {
                if ($script:iconFile -and (Test-Path -LiteralPath $script:iconFile)) {
                    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($script:iconFile))
                }
            } catch { }
            return (Json @{ ok = $true; custom = [bool]($b64 -ne '');
                b64 = $b64; tray = [bool]$script:trayOn; shortcut = [string]$script:iconShortcut })
        }
        '^/api/icon/apply' {
            try {
                $ip = [string]$o.path
                if (-not $ip -or -not (Test-Path -LiteralPath $ip)) {
                    return (Json @{ ok = $false; error = '未找到图标文件' })
                }
                $script:iconFile = $ip
                if ($script:tray -and $script:trayOn) {
                    try { $script:tray.Icon = [System.Drawing.Icon]::new($ip) } catch { }
                }
                $sh = New-Object -ComObject WScript.Shell
                $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) '启动器.lnk'
                $sc = $sh.CreateShortcut($lnk)
                # start.bat 在仓库根外面一层；不硬编码层数，逐级往上找。
                $exeRoot = Split-Path -Parent $Root
                while ($exeRoot -and -not (Test-Path -LiteralPath (Join-Path $exeRoot 'start.bat'))) {
                    $exeRoot = Split-Path -Parent $exeRoot
                }
                if (-not $exeRoot) { $exeRoot = Split-Path -Parent $Root }
                $sc.TargetPath = Join-Path $exeRoot 'start.bat'
                $sc.WorkingDirectory = $exeRoot
                $sc.IconLocation = "$ip,0"
                $sc.Save()
                $script:iconShortcut = $lnk
                return (Json @{ ok = $true; shortcut = $lnk })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/icon/reset' {
            try {
                if ($script:iconFile -and (Test-Path -LiteralPath $script:iconFile)) {
                    Remove-Item -LiteralPath $script:iconFile -Force -ErrorAction SilentlyContinue
                }
                $script:iconFile = $null
                if ($script:tray -and $script:trayOn) {
                    try { $script:tray.Icon = [System.Drawing.SystemIcons]::Application } catch { }
                }
                try {
                    $sh = New-Object -ComObject WScript.Shell
                    $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) '启动器.lnk'
                    if (Test-Path -LiteralPath $lnk) {
                        $sc = $sh.CreateShortcut($lnk); $sc.IconLocation = ''; $sc.Save()
                    }
                } catch { }
                return (Json @{ ok = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/update/state' {
            $ap = $null
            try {
                $apf = Join-Path $Root 'Launcher\Update\applied.json'
                if (Test-Path -LiteralPath $apf) { $ap = [IO.File]::ReadAllText($apf) | ConvertFrom-Json }
            } catch { }
            $mode = 'ask'
            try {
                $ini = Join-Path $Root 'Launcher\Setup.ini'
                if (Test-Path -LiteralPath $ini) {
                    $t = [IO.File]::ReadAllText($ini)
                    if ($t -match '(?m)^\s*UpdateMode\s*=\s*(\S+)') { $mode = $Matches[1] }
                }
            } catch { }
            return (Json @{ ok = $true; build = $Build; mode = $mode; applied = $ap;
                pending = [bool](Test-Path -LiteralPath (Join-Path $Root 'Launcher\Update\apply.bat')) })
        }
        '^/api/update/apply' {
            try {
                # 严格白名单：运行时文件只允许这 4 个；start.bat 执行中不能换自己，
                # Setup.ini / Launcher 状态 / Inbox 永远不在可写清单里。
                $allow = '^nearfield/(index\.html|bridge\.ps1|README\.md|debug\.bat)$'
                $upd = Join-Path $Root 'Launcher\Update'
                $stage = Join-Path $upd 'stage'
                $bak = Join-Path $upd ('backup\' + [string]$o.build)
                $lines = @('@echo off')
                $changed = @()
                foreach ($f in @($o.files)) {
                    $rel = [string]$f.path
                    if ($rel -notmatch $allow) {
                        return (Json @{ ok = $false; error = ('不允许的路径: ' + $rel) })
                    }
                    $src = Join-Path $stage ([string]$f.stage)
                    if (-not (Test-Path -LiteralPath $src)) {
                        return (Json @{ ok = $false; error = ('暂存文件缺失: ' + $rel) })
                    }
                    $hash = (Get-FileHash -LiteralPath $src -Algorithm SHA1).Hash.ToLower()
                    if ([string]$f.sha1 -and $hash -ne ([string]$f.sha1).ToLower()) {
                        return (Json @{ ok = $false; error = ('sha1 不符，已拒绝: ' + $rel) })
                    }
                    $dst = Join-Path (Split-Path -Parent $Root) ($rel -replace '/', '\')
                    $old = ''
                    if (Test-Path -LiteralPath $dst) {
                        $old = (Get-FileHash -LiteralPath $dst -Algorithm SHA1).Hash.ToLower()
                    }
                    if ($old -eq $hash) { continue }   # 没变就跳过，绝不整包覆盖
                    if ($old -ne '') {
                        $bd = Split-Path -Parent (Join-Path $bak ($rel -replace '/', '\'))
                        New-Item -ItemType Directory -Path $bd -Force | Out-Null
                        Copy-Item -LiteralPath $dst -Destination (Join-Path $bak ($rel -replace '/', '\')) -Force
                    }
                    # 生成 move 行，start.bat 下次启动才执行；运行中的桥零替换
                    $lines += ('move /y "' + $src + '" "' + $dst + '" >nul')
                    $changed += $rel
                }
                if ($changed.Count -eq 0) {
                    return (Json @{ ok = $true; changed = @(); backup = $bak })
                }
                [IO.File]::WriteAllText((Join-Path $upd 'apply.bat'),
                    (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
                [IO.File]::WriteAllText((Join-Path $upd 'applied.json'),
                    (Json @{ build = [string]$o.build; changed = @($changed);
                        at = (Get-Date).ToString('o') }), [Text.UTF8Encoding]::new($false))
                return (Json @{ ok = $true; changed = @($changed); backup = $bak;
                    pending = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/update/rollback' {
            try {
                $upd = Join-Path $Root 'Launcher\Update'
                $rootBak = Join-Path $upd 'backup'
                if (-not (Test-Path -LiteralPath $rootBak)) {
                    return (Json @{ ok = $false; error = '没有备份' })
                }
                $dir = Get-ChildItem -LiteralPath $rootBak -Directory |
                    Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
                if (-not $dir) { return (Json @{ ok = $false; error = '没有备份' }) }
                $lines = @('@echo off')
                Get-ChildItem -LiteralPath $dir.FullName -Recurse -File | ForEach-Object {
                    $rel = $_.FullName.Substring($dir.FullName.Length + 1)
                    $dst = Join-Path (Split-Path -Parent $Root) $rel
                    $lines += ('move /y "' + $_.FullName + '" "' + $dst + '" >nul')
                }
                [IO.File]::WriteAllText((Join-Path $upd 'apply.bat'),
                    (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
                return (Json @{ ok = $true; from = $dir.Name })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/update/restart' {
            try {
                $upd = Join-Path $Root 'Launcher\Update'
                if (-not (Test-Path -LiteralPath (Join-Path $upd 'apply.bat'))) {
                    return (Json @{ ok = $false; error = '没有待应用的更新' })
                }
                $act = 0
                try { $act = [int][DownloadManager]::ActiveCount() } catch { }
                if ($act -gt 0) {
                    return (Json @{ ok = $false; error = ('还有 ' + $act + ' 个下载任务在跑，等下完再重启') })
                }
                # detached helper：等旧桥端口释放 -> 关掉旧 --app 窗口 ->
                # 重跑 start.bat（它会在起桥前 call apply.bat 完成替换）。
                # 纯 ASCII，路径不硬编码，从自身位置逐级往上找 start.bat。
                $rp = Join-Path $upd 'restart.ps1'
                $ps = @(
                    '$here = Split-Path -Parent $MyInvocation.MyCommand.Path',
                    '$root = $here',
                    'for ($i = 0; $i -lt 6; $i++) {',
                    '  $root = Split-Path -Parent $root',
                    '  if (Test-Path -LiteralPath (Join-Path $root "start.bat")) { break }',
                    '}',
                    'for ($i = 0; $i -lt 40; $i++) {',
                    '  $busy = $false',
                    '  try {',
                    '    $c = New-Object Net.Sockets.TcpClient',
                    '    $c.Connect("127.0.0.1", ' + $Port + ')',
                    '    $c.Close(); $busy = $true',
                    '  } catch { }',
                    '  if (-not $busy) { break }',
                    '  Start-Sleep -Milliseconds 500',
                    '}',
                    'try {',
                    '  Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |',
                    '    Where-Object { $_.CommandLine -like "*--app=*/nearfield/index.html*" } |',
                    '    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }',
                    '} catch { }',
                    'Start-Process -FilePath (Join-Path $root "start.bat") -WorkingDirectory $root -WindowStyle Minimized',
                    'Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue'
                ) -join "`r`n"
                [IO.File]::WriteAllText($rp, $ps + "`r`n", [Text.Encoding]::ASCII)
                Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden',
                    '-File', ('"' + $rp + '"'))
                # 独立标志，不会被网页关闭时的 /api/bye（12 秒）覆盖
                $script:restartAt = (Get-Date).AddSeconds(1)
                return (Json @{ ok = $true; restarting = $true })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/shortcut' {
            try {
                $desk = [Environment]::GetFolderPath('Desktop')
                $f = Join-Path $desk 'Nearfield.url'
                $u = 'file:///' + (([string]$o.url) -replace '\\', '/')
                [IO.File]::WriteAllText($f, "[InternetShortcut]`r`nURL=$u`r`n", [Text.Encoding]::ASCII)
                return (Json @{ ok = $true; path = $f })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/bye' {
            $script:byeAt = (Get-Date).AddSeconds(12)
            return (Json @{ ok = $true })
        }
        '^/api/fs/zip' {
            try {
                Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
                $zs = [string]$o.src; $zd = [string]$o.dest
                $zdir = Split-Path -Parent $zd
                if ($zdir -and -not (Test-Path $zdir)) { New-Item -ItemType Directory -Path $zdir -Force | Out-Null }
                if (Test-Path -LiteralPath $zd) { Remove-Item -LiteralPath $zd -Force }
                if ('System.IO.Compression.ZipFile' -as [type]) {
                    [IO.Compression.ZipFile]::CreateFromDirectory($zs, $zd,
                        [IO.Compression.CompressionLevel]::Optimal, $false)
                } else {
                    Compress-Archive -Path (Join-Path $zs '*') -DestinationPath $zd -Force -ErrorAction Stop
                }
                return (Json @{ ok = $true; path = $zd })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/nbt/read' {
            try {
                $np = [string]$o.path
                if (-not (Test-Path -LiteralPath $np)) { return (Json @{ ok = $false; error = '文件不存在' }) }
                Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
                $nb = [IO.File]::ReadAllBytes($np)
                if ($nb.Length -gt 2 -and $nb[0] -eq 31 -and $nb[1] -eq 139) {
                    $nms = [IO.MemoryStream]::new($nb)
                    $ngz = [IO.Compression.GZipStream]::new($nms, [IO.Compression.CompressionMode]::Decompress)
                    $nout = [IO.MemoryStream]::new()
                    $ngz.CopyTo($nout); $ngz.Dispose(); $nms.Dispose()
                    $nb = $nout.ToArray(); $nout.Dispose()
                }
                return (Json @{ ok = $true; json = [NbtBridge]::Parse([Convert]::ToBase64String($nb)) })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        # level.dat 白名单编辑：只改世界名 / 难度 / 模式 / 作弊 / 锁定。
        # 原文件先备份到 Launcher\WorldBackups，再临时文件 + File.Replace 原子替换；
        # 网页侧在调用前还会用已有 takeSnap 留一份整目录快照。
        '^/api/nbt/edit' {
            $np = ''; $tmp = ''
            try {
                $np = [string]$o.path
                if (-not (Test-Path -LiteralPath $np)) {
                    return (Json @{ ok = $false; error = '文件不存在' })
                }
                Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
                $nb = [IO.File]::ReadAllBytes($np)
                $gz = ($nb.Length -gt 2 -and $nb[0] -eq 31 -and $nb[1] -eq 139)
                if ($gz) {
                    $nms = [IO.MemoryStream]::new($nb)
                    $ngz = [IO.Compression.GZipStream]::new($nms, [IO.Compression.CompressionMode]::Decompress)
                    $nout = [IO.MemoryStream]::new()
                    $ngz.CopyTo($nout); $ngz.Dispose(); $nms.Dispose()
                    $nb = $nout.ToArray(); $nout.Dispose()
                }
                $allowed = @('LevelName','Difficulty','DifficultyLocked','GameType',
                             'allowCommands','hardcore','Hardcore')
                $lines = @()
                foreach ($kv in @($o.patch)) {
                    if ($null -eq $kv) { continue }
                    $nm = [string]$kv.n
                    if ($allowed -notcontains $nm) { continue }
                    $val = [string]$kv.v
                    $lines += ($nm + '|' +
                        [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($val)))
                }
                $outB64 = [NbtBridge]::Edit(
                    [Convert]::ToBase64String($nb), ($lines -join "`n"))
                $outBytes = [Convert]::FromBase64String($outB64)
                if ($gz) {
                    $nout2 = [IO.MemoryStream]::new()
                    $ngz2 = [IO.Compression.GZipStream]::new(
                        $nout2, [IO.Compression.CompressionMode]::Compress)
                    $ngz2.Write($outBytes, 0, $outBytes.Length); $ngz2.Dispose()
                    $outBytes = $nout2.ToArray(); $nout2.Dispose()
                }
                $bak = [string]$o.backup
                if ($bak) {
                    $bd = Split-Path -Parent $bak
                    if ($bd -and -not (Test-Path -LiteralPath $bd)) {
                        New-Item -ItemType Directory -Path $bd -Force | Out-Null
                    }
                    [IO.File]::Copy($np, $bak, $true)
                }
                $tmp = $np + '.nf-tmp'
                [IO.File]::WriteAllBytes($tmp, $outBytes)
                $old = $np + '.nf-old'
                [IO.File]::Replace($tmp, $np, $old)
                Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
                $tmp = ''
                return (Json @{ ok = $true; bytes = $outBytes.Length; backup = $bak })
            } catch {
                if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                if ($np) {
                    Remove-Item -LiteralPath ($np + '.nf-old') -Force -ErrorAction SilentlyContinue
                }
                return (Json @{ ok = $false; error = $_.Exception.Message })
            }
        }
        '^/api/nbt/servers' {
            try {
                Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
                $rows = @()
                foreach ($sv in @($o.servers)) {
                    if ($null -eq $sv) { continue }
                    $rows += ([string]$sv.name + [char]1 + [string]$sv.ip)
                }
                $nb = [Convert]::FromBase64String([NbtBridge]::Servers($rows -join "`n"))
                $nout = [IO.MemoryStream]::new()
                $ngz = [IO.Compression.GZipStream]::new($nout, [IO.Compression.CompressionMode]::Compress)
                $ngz.Write($nb, 0, $nb.Length); $ngz.Dispose()
                $nfinal = $nout.ToArray(); $nout.Dispose()
                $np = [string]$o.path
                $nd = Split-Path -Parent $np
                if ($nd -and -not (Test-Path $nd)) { New-Item -ItemType Directory -Path $nd -Force | Out-Null }
                [IO.File]::WriteAllBytes($np, $nfinal)
                return (Json @{ ok = $true; count = $rows.Count; path = $np })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        '^/api/skin/upscale' {
            # Legacy 64x32 skin -> 64x64: mirror the four limb blocks into the
            # lower half (Minecraft's standard legacy conversion). Pure PowerShell
            # + System.Drawing, no extra C# compile and no external exe.
            try {
                Add-Type -AssemblyName System.Drawing -ErrorAction Stop
                $us = [string]$o.src; $ud = [string]$o.dest
                $img = [Drawing.Bitmap]::FromFile($us)
                if ($img.Width -ne 64) { $img.Dispose(); return (Json @{ ok = $false; error = '只支持 64 像素宽的皮肤' }) }
                $bmp = [Drawing.Bitmap]::new(64, 64)
                $g = [Drawing.Graphics]::FromImage($bmp)
                $g.DrawImage($img, 0, 0, 64, [Math]::Min(32, $img.Height))
                if ($img.Height -eq 32) {
                    $blocks = @(@(0,16,16,16), @(16,16,16,16), @(40,16,8,4), @(48,16,8,4))
                    foreach ($b in $blocks) {
                        $part = $img.Clone([Drawing.Rectangle]::new($b[0], $b[1], $b[2], $b[3]), $img.PixelFormat)
                        $g.DrawImage($part, [Drawing.Rectangle]::new($b[0] + 16, 48, $b[2], $b[3]),
                            [Drawing.Rectangle]::new(0, 0, $b[2], $b[3]), [Drawing.GraphicsUnit]::Pixel)
                        $part.Dispose()
                    }
                }
                $g.Dispose(); $img.Dispose()
                $udir = Split-Path -Parent $ud
                if ($udir -and -not (Test-Path $udir)) { New-Item -ItemType Directory -Path $udir -Force | Out-Null }
                $bmp.Save($ud, [Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                return (Json @{ ok = $true; path = $ud })
            } catch { return (Json @{ ok = $false; error = $_.Exception.Message }) }
        }
        default { return (Json @{ error = 'unknown route'; path = $path }) }
    }
}

# 端口：优先指定端口，被占用则向后找
$server = $null
for ($try = 0; $try -lt 20; $try++) {
    try {
        $s = [BridgeServer]::new($Port + $try)
        $s.Start()
        $server = $s
        break
    } catch { }
}
if (-not $server) { W 'no available port'; exit 1 }
$script:port = $server.Port
[IO.File]::WriteAllText($PortFile, [string]$server.Port, [Text.UTF8Encoding]::new($false))
W ("Nearfield Bridge {0}  http://127.0.0.1:{1}" -f $Build, $server.Port)
W "root $Root"
W "exit idle 90s / bye 12s"

function Get-P2pName([string]$n) {
    $n = [IO.Path]::GetFileName([string]$n)
    $n = $n -replace '[\\/:*?"<>|]', '_'
    if (-not $n -or $n -eq '.' -or $n -eq '..') { $n = 'received.bin' }
    return $n
}
# 附言单独存 Launcher\P2PNotes.json：绝不写进收到的文件里，也不放收件箱
#（放收件箱会被「收到的文件」列出来）。键 = 最终文件名|字节数，保留最近 50 条。
function Get-P2pNoteMap {
    $map = @{}
    try {
        if (Test-Path -LiteralPath $script:p2pNotesFile) {
            $txt = [IO.File]::ReadAllText($script:p2pNotesFile, [Text.Encoding]::UTF8)
            $arr = @($txt | ConvertFrom-Json)
            foreach ($x in $arr) { if ($x -and $x.key) { $map[[string]$x.key] = $x } }
        }
    } catch { }
    return $map
}
function Add-P2pNote($key, $note, $from) {
    try {
        $dir = Split-Path -Parent $script:p2pNotesFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $arr = @()
        if (Test-Path -LiteralPath $script:p2pNotesFile) {
            try {
                $txt = [IO.File]::ReadAllText($script:p2pNotesFile, [Text.Encoding]::UTF8)
                $arr = @($txt | ConvertFrom-Json)
            } catch { $arr = @() }
        }
        $arr = @($arr | Where-Object { $_ -and $_.key -and $_.key -ne $key })
        $entry = [pscustomobject]@{ key = [string]$key; note = [string]$note;
            from = [string]$from; time = (Get-Date).ToString('o') }
        $arr = @($entry) + $arr
        if ($arr.Count -gt 50) { $arr = @($arr[0..49]) }
        $json = $arr | ConvertTo-Json -Depth 4 -Compress
        [IO.File]::WriteAllText($script:p2pNotesFile, $json, [Text.UTF8Encoding]::new($false))
    } catch { }
}
# 传输记录：Launcher\P2PHistory.json，收发各留一条，最近 50 条。
function Get-P2pHistory {
    try {
        if (Test-Path -LiteralPath $script:p2pHistoryFile) {
            $txt = [IO.File]::ReadAllText($script:p2pHistoryFile, [Text.Encoding]::UTF8)
            return @($txt | ConvertFrom-Json)
        }
    } catch { }
    return @()
}
function Add-P2pHistory($entry) {
    try {
        $dir = Split-Path -Parent $script:p2pHistoryFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $arr = @($entry) + @(Get-P2pHistory)
        if ($arr.Count -gt 50) { $arr = @($arr[0..49]) }
        $json = $arr | ConvertTo-Json -Depth 4 -Compress
        [IO.File]::WriteAllText($script:p2pHistoryFile, $json, [Text.UTF8Encoding]::new($false))
    } catch { }
}
function Get-P2pOfferState($oid) {
    if (-not $script:p2pOffers.ContainsKey($oid)) { return 'expired' }
    $x = $script:p2pOffers[$oid]
    if ([datetime]$x.exp -lt (Get-Date)) {
        $script:p2pOffers.Remove($oid)
        return 'expired'
    }
    return [string]$x.state
}
function Get-P2pLinkState($id) {
    if (-not $script:p2pLinks.ContainsKey($id)) { return 'expired' }
    $x = $script:p2pLinks[$id]
    if ($x.exp -lt (Get-Date)) { $script:p2pLinks.Remove($id); return 'expired' }
    return [string]$x.state
}

function Test-P2pToken($o) {
    if (-not $script:p2pToken -or -not $o) { return $false }
    return ([string]$o.token -ceq [string]$script:p2pToken)
}
function Get-P2pIps() {
    $ips = @()
    try {
        $ips = @([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
            ForEach-Object { $_.IPAddressToString })
    } catch { }
    return @($ips)
}
$script:p2pToken = ''
$script:p2pInbox = Join-Path $Root 'Launcher\Inbox'
$script:p2pSessions = @{}
# 每次「允许接收」生成一个本机标识：discover/status 都回它，发送方用它排除自己。
# 比「比较收件目录」可靠 —— 两台机器用了同一个自定义目录也不会误排。
$script:p2pSelfId = ''
$script:p2pNotesFile = Join-Path $Root 'Launcher\P2PNotes.json'
$script:p2pHistoryFile = Join-Path $Root 'Launcher\P2PHistory.json'
# 收到传输请求后先存这里，等本机网页弹确认框；120 秒没人理就过期。
$script:p2pOffers = @{}
# 好友聊天：外部 POST /api/p2p/message 只往这个内存队列追加，
# 本机网页 GET /api/p2p/messages 取走后清空。不落盘、不写日志、不进收件箱。
# 重启桥 = 未取走的消息丢失，界面会如实写明「只在本机留历史」。
$script:p2pChat = @()
$script:p2pChatSeen = @{}
# 连接请求：外部 POST /api/p2p/link 只往这里追加，本机网页读取 / 回复。
# 不落盘、不写日志；大厅编号随请求临时传递，不存进任何记忆文件。
$script:p2pLinks = @{}
$script:authCb = @{}
# ---------- 任务栏托盘图标（纯 WinForms 对象，不新增 C# 编译类型） ----------
# 默认开；UiIconTray=0 可关。UiIconPath 记相对路径，重启桥后自动恢复自定义图标。
$script:trayOn = $true
$script:trayQuit = $false
$script:iconFile = $null
$script:iconShortcut = ''
$script:tray = $null
try {
    $iniPath = Join-Path $Root 'Launcher\Setup.ini'
    if (Test-Path -LiteralPath $iniPath) {
        $iniTxt = [IO.File]::ReadAllText($iniPath)
        if ($iniTxt -match '(?m)^\s*UiIconTray\s*=\s*(\S+)') { $script:trayOn = ($Matches[1] -ne '0') }
        if ($iniTxt -match '(?m)^\s*UiIconPath\s*=\s*(.+)$') {
            $rp = $Matches[1].Trim()
            if ($rp) {
                $cand = if ([IO.Path]::IsPathRooted($rp)) { $rp } else { Join-Path $Root $rp }
                if (Test-Path -LiteralPath $cand) { $script:iconFile = $cand }
            }
        }
    }
} catch { }
if ($script:trayOn) {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $script:tray = [System.Windows.Forms.NotifyIcon]::new()
        $script:tray.Text = '启动器 · 本地桥'
        try {
            if ($script:iconFile) { $script:tray.Icon = [System.Drawing.Icon]::new($script:iconFile) }
            else { $script:tray.Icon = [System.Drawing.SystemIcons]::Application }
        } catch { $script:tray.Icon = [System.Drawing.SystemIcons]::Application }
        $cm = [System.Windows.Forms.ContextMenuStrip]::new()
        $miOpen = $cm.Items.Add('打开启动器')
        $miQuit = $cm.Items.Add('退出本地桥')
        $script:tray.ContextMenuStrip = $cm
        $script:trayOpenTarget = Join-Path $Root 'index.html'
        $miOpen.add_Click({ try { Start-Process $script:trayOpenTarget } catch { } })
        $miQuit.add_Click({ $script:trayQuit = $true })
        $script:tray.add_DoubleClick({ try { Start-Process $script:trayOpenTarget } catch { } })
        $script:tray.Visible = $true
    } catch {
        W ('tray icon failed: ' + $_.Exception.Message)
        $script:tray = $null
    }
}
$last = Get-Date
while ($true) {
    # 后台下载开关打开时，网页关闭不再发 /api/bye；这里再加一道保险：
    # 只要 C# 下载器里还有 running 的任务，byes / idle 都不许杀掉桥。
    $active = 0
    try { $active = [int][DownloadManager]::ActiveCount() } catch { }
    if ($script:byeAt -and (Get-Date) -ge $script:byeAt -and $active -eq 0) { break }
    # 主动「立即重启」：1 秒后退出，让 detached helper 重开 start.bat。
    if ($script:restartAt -and (Get-Date) -ge $script:restartAt -and $active -eq 0) { break }
    try { [System.Windows.Forms.Application]::DoEvents() } catch { }
    if ($script:trayQuit) { break }
    $req = $server.Poll(500)
    if ($null -ne $req) {
        try {
            $reply = Dispatch $req.Path $req.Body
            $server.Reply($req.Id, $reply)
        } catch {
            $server.Reply($req.Id, (Json @{ error = $_.Exception.Message }))
        }
        $last = Get-Date
    }
    # 有活跃下载就持续刷新「最后活动时间」；下载一结束，仍留 90 秒空闲宽限。
    if ($active -gt 0) { $last = Get-Date }
    if (((Get-Date) - $last).TotalSeconds -ge 90 -and $active -eq 0) { break }
}
if ($script:tray) { try { $script:tray.Visible = $false; $script:tray.Dispose() } catch { } }
try { $server.DisableP2p() } catch { }
W 'bridge exiting'
