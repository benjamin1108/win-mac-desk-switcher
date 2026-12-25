param(
    [switch]$Library,
    [switch]$Discover,
    [switch]$Status,
    [switch]$Pair,
    [string]$SwitchInput = '',
    [string[]]$SendKeys = @(),
    [string]$HostIp = '',
    [int]$Port = 8002,
    [string]$AppName = 'WinMacSwitcher',
    [string]$ConfigPath = (Join-Path $env:LOCALAPPDATA 'WinMacSwitcher\samsung-tizen.json'),
    [int]$TimeoutMs = 6000
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Web.Extensions

$tizenSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

public class SamsungTizenConfig
{
    public string host = "";
    public int port = 8002;
    public int restPort = 8001;
    public string appName = "WinMacSwitcher";
    public string token = "";
    public string deviceId = "";
    public string wifiMac = "";
    public string modelName = "";
    public string targetInput = "HDMI2";
    public string fallbackKeys = "KEY_HDMI";
}

public class SamsungExtSource
{
    public string SourceId;
    public string Port;
    public string Title;
    public string PowerState;
    public bool CurrentSource;

    public override string ToString()
    {
        return string.Format("{0} ({1}) active={2} power={3} id={4}",
            Port, Title, CurrentSource, PowerState, SourceId);
    }
}

public class SamsungSwitchResult
{
    public bool Success;
    public bool Verified;
    public string Host;
    public string Method;
    public string ActivePort;
    public string Message;
}

public static class SamsungTizenRemote
{
    const string CHANNEL_INPUTS = "com.samsung.tv.mobilebff";
    const string CHANNEL_REMOTE = "samsung.remote.control";
    const string EVENT_INPUTS = "/sec/tv/appdata/mobilebff";

    static JavaScriptSerializer Json()
    {
        return new JavaScriptSerializer { MaxJsonLength = 4 * 1024 * 1024 };
    }

    public static SamsungTizenConfig LoadConfig(string path)
    {
        if (!string.IsNullOrEmpty(path) && File.Exists(path))
        {
            try
            {
                string raw = File.ReadAllText(path, Encoding.UTF8);
                var cfg = Json().Deserialize<SamsungTizenConfig>(raw);
                if (cfg != null) return cfg;
            }
            catch {}
        }
        return new SamsungTizenConfig();
    }

    public static void SaveConfig(string path, SamsungTizenConfig cfg)
    {
        if (string.IsNullOrEmpty(path) || cfg == null) return;
        string dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
        {
            Directory.CreateDirectory(dir);
        }
        var sb = new StringBuilder();
        sb.AppendLine("{");
        sb.AppendLine("  \"host\": " + Quote(cfg.host) + ",");
        sb.AppendLine("  \"port\": " + cfg.port + ",");
        sb.AppendLine("  \"restPort\": " + cfg.restPort + ",");
        sb.AppendLine("  \"appName\": " + Quote(cfg.appName) + ",");
        sb.AppendLine("  \"token\": " + Quote(cfg.token) + ",");
        sb.AppendLine("  \"deviceId\": " + Quote(cfg.deviceId) + ",");
        sb.AppendLine("  \"wifiMac\": " + Quote(cfg.wifiMac) + ",");
        sb.AppendLine("  \"modelName\": " + Quote(cfg.modelName) + ",");
        sb.AppendLine("  \"targetInput\": " + Quote(cfg.targetInput) + ",");
        sb.AppendLine("  \"fallbackKeys\": " + Quote(cfg.fallbackKeys));
        sb.AppendLine("}");

        string tmp = path + ".tmp";
        File.WriteAllText(tmp, sb.ToString(), new UTF8Encoding(false));
        if (File.Exists(path)) File.Delete(path);
        File.Move(tmp, path);
    }

    static string Quote(string s)
    {
        return Json().Serialize(s ?? "");
    }

    public static Dictionary<string, object> QueryDeviceInfo(string ip, int restPort, int timeoutMs)
    {
        if (string.IsNullOrWhiteSpace(ip)) return null;
        try
        {
            var req = (HttpWebRequest)WebRequest.Create("http://" + ip + ":" + restPort + "/api/v2/");
            req.Method = "GET";
            req.Timeout = timeoutMs;
            req.ReadWriteTimeout = timeoutMs;
            req.KeepAlive = false;
            using (var resp = (HttpWebResponse)req.GetResponse())
            using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                string body = sr.ReadToEnd();
                return Json().Deserialize<Dictionary<string, object>>(body);
            }
        }
        catch
        {
            return null;
        }
    }

    static string GetDictStr(Dictionary<string, object> d, string key)
    {
        if (d == null || !d.ContainsKey(key) || d[key] == null) return "";
        return Convert.ToString(d[key]);
    }

    static bool MatchesTargetMonitor(Dictionary<string, object> info, SamsungTizenConfig cfg)
    {
        if (info == null) return false;
        var dev = info.ContainsKey("device") ? info["device"] as Dictionary<string, object> : null;
        string id = GetDictStr(dev, "duid");
        if (string.IsNullOrEmpty(id)) id = GetDictStr(info, "id");
        string mac = GetDictStr(dev, "wifiMac");
        string model = GetDictStr(dev, "modelName");
        string name = GetDictStr(dev, "name");

        if (!string.IsNullOrEmpty(cfg.deviceId) && string.Equals(id, cfg.deviceId, StringComparison.OrdinalIgnoreCase))
            return true;
        if (!string.IsNullOrEmpty(cfg.wifiMac) && string.Equals(mac, cfg.wifiMac, StringComparison.OrdinalIgnoreCase))
            return true;
        if (!string.IsNullOrEmpty(cfg.modelName) && string.Equals(model, cfg.modelName, StringComparison.OrdinalIgnoreCase))
            return true;

        // If no specific identity configured yet, match Odyssey / G80SD / Samsung monitor
        if (string.IsNullOrEmpty(cfg.deviceId) && string.IsNullOrEmpty(cfg.wifiMac))
        {
            if (name.IndexOf("Odyssey", StringComparison.OrdinalIgnoreCase) >= 0 ||
                model.IndexOf("G80", StringComparison.OrdinalIgnoreCase) >= 0 ||
                model.StartsWith("LS", StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    static void PopulateIdentityFromInfo(Dictionary<string, object> info, SamsungTizenConfig cfg, string ip)
    {
        cfg.host = ip;
        var dev = info != null && info.ContainsKey("device") ? info["device"] as Dictionary<string, object> : null;
        if (dev != null)
        {
            string duid = GetDictStr(dev, "duid");
            string mac = GetDictStr(dev, "wifiMac");
            string model = GetDictStr(dev, "modelName");
            if (!string.IsNullOrEmpty(duid)) cfg.deviceId = duid;
            if (!string.IsNullOrEmpty(mac)) cfg.wifiMac = mac;
            if (!string.IsNullOrEmpty(model)) cfg.modelName = model;
        }
    }

    public static string DiscoverMonitor(SamsungTizenConfig cfg, int restPort, int connectTimeoutMs, out Dictionary<string, object> matchedInfo)
    {
        matchedInfo = null;
        var prefixes = new List<string>();
        foreach (NetworkInterface nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            foreach (UnicastIPAddressInformation uni in nic.GetIPProperties().UnicastAddresses)
            {
                if (uni.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                byte[] b = uni.Address.GetAddressBytes();
                if (b[0] == 127 || (b[0] == 169 && b[1] == 254)) continue;
                string prefix = b[0] + "." + b[1] + "." + b[2] + ".";
                if (!prefixes.Contains(prefix)) prefixes.Add(prefix);
            }
        }

        string foundIp = null;
        Dictionary<string, object> foundInfo = null;
        object sync = new object();

        foreach (string prefix in prefixes)
        {
            Parallel.For(1, 255, new ParallelOptions { MaxDegreeOfParallelism = 64 }, (i, loopState) =>
            {
                if (foundIp != null) { loopState.Stop(); return; }
                string candidate = prefix + i;
                if (!TcpProbe(candidate, restPort, connectTimeoutMs)) return;
                var info = QueryDeviceInfo(candidate, restPort, 1200);
                if (MatchesTargetMonitor(info, cfg))
                {
                    lock (sync)
                    {
                        if (foundIp == null)
                        {
                            foundIp = candidate;
                            foundInfo = info;
                            loopState.Stop();
                        }
                    }
                }
            });
            if (foundIp != null) break;
        }

        matchedInfo = foundInfo;
        return foundIp;
    }

    static bool TcpProbe(string ip, int port, int timeoutMs)
    {
        try
        {
            using (var tcp = new TcpClient())
            {
                var ar = tcp.BeginConnect(ip, port, null, null);
                if (!ar.AsyncWaitHandle.WaitOne(timeoutMs)) return false;
                tcp.EndConnect(ar);
                return true;
            }
        }
        catch
        {
            return false;
        }
    }

    public static void SendWakeOnLan(string mac)
    {
        if (string.IsNullOrWhiteSpace(mac)) return;
        string clean = mac.Replace(":", "").Replace("-", "").Trim();
        if (clean.Length != 12) return;
        byte[] macBytes = new byte[6];
        for (int i = 0; i < 6; i++)
            macBytes[i] = byte.Parse(clean.Substring(i * 2, 2), NumberStyles.HexNumber);

        byte[] packet = new byte[6 + 16 * 6];
        for (int i = 0; i < 6; i++) packet[i] = 0xFF;
        for (int i = 0; i < 16; i++) Buffer.BlockCopy(macBytes, 0, packet, 6 + i * 6, 6);

        using (var udp = new UdpClient())
        {
            udp.EnableBroadcast = true;
            for (int i = 0; i < 3; i++)
            {
                udp.Send(packet, packet.Length, new IPEndPoint(IPAddress.Broadcast, 9));
            }
        }
    }

    public static string EnsureReachableHost(SamsungTizenConfig cfg, string configPath, out Dictionary<string, object> deviceInfo)
    {
        deviceInfo = null;
        int restPort = cfg.restPort > 0 ? cfg.restPort : 8001;
        if (!string.IsNullOrWhiteSpace(cfg.host))
        {
            if (TcpProbe(cfg.host, restPort, 900))
            {
                var info = QueryDeviceInfo(cfg.host, restPort, 1500);
                if (info != null && (string.IsNullOrEmpty(cfg.deviceId) || MatchesTargetMonitor(info, cfg)))
                {
                    deviceInfo = info;
                    bool changed = string.IsNullOrEmpty(cfg.deviceId) || string.IsNullOrEmpty(cfg.wifiMac);
                    PopulateIdentityFromInfo(info, cfg, cfg.host);
                    if (changed && !string.IsNullOrEmpty(configPath)) SaveConfig(configPath, cfg);
                    return cfg.host;
                }
            }
        }

        Dictionary<string, object> discoveredInfo;
        string found = DiscoverMonitor(cfg, restPort, 250, out discoveredInfo);
        if (!string.IsNullOrEmpty(found))
        {
            deviceInfo = discoveredInfo;
            PopulateIdentityFromInfo(discoveredInfo, cfg, found);
            if (!string.IsNullOrEmpty(configPath)) SaveConfig(configPath, cfg);
            return found;
        }
        return null;
    }

    sealed class WsSession : IDisposable
    {
        public TcpClient Tcp;
        public Stream Stream;
        public string NewToken;

        public void Dispose()
        {
            try { if (Stream != null) Stream.Dispose(); } catch {}
            try { if (Tcp != null) Tcp.Close(); } catch {}
        }
    }

    static WsSession OpenChannel(string ip, int port, string channel, string appName, ref string token, int timeoutMs)
    {
        bool authRejected;
        WsSession session = TryOpenChannelOnce(ip, port, channel, appName, token, timeoutMs, out authRejected);
        if (session == null && authRejected && !string.IsNullOrEmpty(token))
        {
            // Token was invalidated on the monitor; retry without token to re-pair.
            token = "";
            session = TryOpenChannelOnce(ip, port, channel, appName, token, Math.Max(timeoutMs, 15000), out authRejected);
        }
        if (session != null && !string.IsNullOrEmpty(session.NewToken))
        {
            token = session.NewToken;
        }
        return session;
    }

    static WsSession TryOpenChannelOnce(string ip, int port, string channel, string appName, string token, int timeoutMs, out bool authRejected)
    {
        authRejected = false;
        string b64Name = Uri.EscapeDataString(Convert.ToBase64String(Encoding.UTF8.GetBytes(string.IsNullOrEmpty(appName) ? "WinMacSwitcher" : appName)));
        string path = "/api/v2/channels/" + channel + "?name=" + b64Name;
        if (!string.IsNullOrEmpty(token)) path += "&token=" + Uri.EscapeDataString(token);

        var tcp = new TcpClient();
        try
        {
            var ar = tcp.BeginConnect(ip, port, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(Math.Min(timeoutMs, 2500)))
            {
                tcp.Close();
                throw new TimeoutException("连接三星显示器 " + ip + ":" + port + " 超时");
            }
            tcp.EndConnect(ar);
            tcp.SendTimeout = 4000;
            tcp.ReceiveTimeout = timeoutMs;

            Stream stream = tcp.GetStream();
            if (port == 8002)
            {
                var ssl = new SslStream(stream, false, (s, cert, chain, err) => true);
                ssl.AuthenticateAsClient(ip, null, SslProtocols.Tls12, false);
                stream = ssl;
            }

            byte[] keyBytes = new byte[16];
            using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(keyBytes);
            string wsKey = Convert.ToBase64String(keyBytes);

            string req = "GET " + path + " HTTP/1.1\r\n" +
                         "Host: " + ip + ":" + port + "\r\n" +
                         "Upgrade: websocket\r\n" +
                         "Connection: Upgrade\r\n" +
                         "Sec-WebSocket-Key: " + wsKey + "\r\n" +
                         "Sec-WebSocket-Version: 13\r\n\r\n";
            byte[] reqBytes = Encoding.ASCII.GetBytes(req);
            stream.Write(reqBytes, 0, reqBytes.Length);
            stream.Flush();

            var hsb = new StringBuilder();
            int b;
            while ((b = stream.ReadByte()) != -1)
            {
                hsb.Append((char)b);
                if (hsb.Length >= 4 && hsb.ToString(hsb.Length - 4, 4) == "\r\n\r\n") break;
            }
            if (!hsb.ToString().StartsWith("HTTP/1.1 101"))
            {
                throw new IOException("WebSocket 握手失败: " + hsb.ToString());
            }

            bool connected = false;
            string issuedToken = null;
            int waitConnectMs = string.IsNullOrEmpty(token) ? Math.Max(timeoutMs, 15000) : timeoutMs;
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(waitConnectMs);

            while (DateTime.UtcNow < deadline)
            {
                stream.ReadTimeout = connected ? 800 : Math.Max(500, (int)(deadline - DateTime.UtcNow).TotalMilliseconds);
                string frame;
                try
                {
                    frame = ReadWsTextFrame(stream);
                }
                catch (IOException)
                {
                    if (connected) break; // READY_GRACE elapsed after ms.channel.connect
                    throw;
                }
                if (frame == null)
                {
                    if (connected) break;
                    throw new IOException("三星显示器关闭了 WebSocket 连接");
                }

                var msg = Json().Deserialize<Dictionary<string, object>>(frame);
                string ev = GetDictStr(msg, "event");
                if (ev == "ms.channel.connect")
                {
                    connected = true;
                    var data = msg.ContainsKey("data") ? msg["data"] as Dictionary<string, object> : null;
                    string tok = FindToken(data);
                    if (!string.IsNullOrEmpty(tok)) issuedToken = tok;
                    if (channel == CHANNEL_REMOTE) break;
                }
                else if (ev == "ms.channel.ready" && connected)
                {
                    break;
                }
                else if (ev == "ms.channel.unauthorized" || ev == "ms.channel.timeOut" || ev == "ms.channel.clientDisconnect")
                {
                    authRejected = true;
                    stream.Dispose();
                    tcp.Close();
                    return null;
                }
            }

            if (!connected)
            {
                stream.Dispose();
                tcp.Close();
                throw new TimeoutException("未收到三星显示器 ms.channel.connect 授权确认");
            }

            stream.ReadTimeout = timeoutMs;
            return new WsSession { Tcp = tcp, Stream = stream, NewToken = issuedToken };
        }
        catch
        {
            try { tcp.Close(); } catch {}
            throw;
        }
    }

    static string FindToken(object node)
    {
        var dict = node as Dictionary<string, object>;
        if (dict != null)
        {
            if (dict.ContainsKey("token") && dict["token"] != null)
            {
                string t = Convert.ToString(dict["token"]);
                if (!string.IsNullOrEmpty(t)) return t;
            }
            foreach (var kv in dict)
            {
                string nested = FindToken(kv.Value);
                if (!string.IsNullOrEmpty(nested)) return nested;
            }
        }
        var list = node as IEnumerable;
        if (list != null && !(node is string))
        {
            foreach (object item in list)
            {
                string nested = FindToken(item);
                if (!string.IsNullOrEmpty(nested)) return nested;
            }
        }
        return null;
    }

    static Dictionary<string, object> MobileBffCall(WsSession ws, string command, Dictionary<string, object> parameters, int timeoutMs)
    {
        string seqId = Guid.NewGuid().ToString("N");
        var innerObj = new Dictionary<string, object>
        {
            { "version", "0.2" },
            { "id", command },
            { "seqId", seqId },
            { "lastUpdated", "" },
            { "params", parameters ?? new Dictionary<string, object>() },
            { "timeout", timeoutMs }
        };
        string innerJson = Json().Serialize(innerObj);
        var outerObj = new Dictionary<string, object>
        {
            { "method", "ms.channel.emit" },
            { "params", new Dictionary<string, object>
                {
                    { "event", EVENT_INPUTS },
                    { "to", "host" },
                    { "data", innerJson }
                }
            }
        };
        SendWsFrame(ws.Stream, 0x01, Encoding.UTF8.GetBytes(Json().Serialize(outerObj)));

        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            ws.Stream.ReadTimeout = Math.Max(400, (int)(deadline - DateTime.UtcNow).TotalMilliseconds);
            string frame = ReadWsTextFrame(ws.Stream);
            if (frame == null) throw new IOException("连接在等待 " + command + " 回复时关闭");
            var outer = Json().Deserialize<Dictionary<string, object>>(frame);
            if (GetDictStr(outer, "event") != EVENT_INPUTS) continue;

            object rawData = outer.ContainsKey("data") ? outer["data"] : null;
            Dictionary<string, object> inner = rawData as Dictionary<string, object>;
            if (inner == null && rawData is string)
            {
                inner = Json().Deserialize<Dictionary<string, object>>((string)rawData);
            }
            if (inner != null && GetDictStr(inner, "seqId") == seqId)
            {
                return inner;
            }
        }
        throw new TimeoutException("三星显示器未在超时前响应 " + command);
    }

    public static List<SamsungExtSource> GetExtSources(SamsungTizenConfig cfg, string configPath, int timeoutMs)
    {
        Dictionary<string, object> info;
        string ip = EnsureReachableHost(cfg, configPath, out info);
        if (string.IsNullOrEmpty(ip)) throw new IOException("局域网内未找到三星 Odyssey G80SD 显示器");

        string tok = cfg.token;
        using (WsSession ws = OpenChannel(ip, cfg.port, CHANNEL_INPUTS, cfg.appName, ref tok, timeoutMs))
        {
            if (ws == null) throw new UnauthorizedAccessException("三星显示器拒绝了 WebSocket 授权，请在显示器上允许连接");
            if (tok != cfg.token)
            {
                cfg.token = tok;
                if (!string.IsNullOrEmpty(configPath)) SaveConfig(configPath, cfg);
            }
            return FetchSourcesOnSession(ws, timeoutMs);
        }
    }

    static List<SamsungExtSource> FetchSourcesOnSession(WsSession ws, int timeoutMs)
    {
        var reply = MobileBffCall(ws, "get.extsources", null, timeoutMs);
        string status = GetDictStr(reply, "statusCode");
        if (status != "100")
            throw new InvalidOperationException("get.extsources 返回状态码 " + status);

        var list = new List<SamsungExtSource>();
        var items = reply.ContainsKey("response") ? reply["response"] as IEnumerable : null;
        if (items == null) return list;

        foreach (object itemObj in items)
        {
            var item = itemObj as Dictionary<string, object>;
            if (item == null) continue;
            string sourceId = GetDictStr(item, "sourceId");
            if (!sourceId.StartsWith("s/source.layer.", StringComparison.OrdinalIgnoreCase)) continue;
            int at = sourceId.IndexOf('@');
            if (at < 0 || at + 1 >= sourceId.Length) continue;
            string layer = sourceId.Substring("s/source.layer.".Length, at - "s/source.layer.".Length);
            if (string.Equals(layer, "dlna", StringComparison.OrdinalIgnoreCase)) continue;
            string port = sourceId.Substring(at + 1);
            list.Add(new SamsungExtSource
            {
                SourceId = sourceId,
                Port = port,
                Title = GetDictStr(item, "title"),
                PowerState = GetDictStr(item, "powerState"),
                CurrentSource = string.Equals(GetDictStr(item, "currentSource"), "true", StringComparison.OrdinalIgnoreCase)
            });
        }
        return list;
    }

    static SamsungExtSource MatchTargetSource(List<SamsungExtSource> sources, string target)
    {
        if (sources == null || sources.Count == 0) return null;
        string norm = (target ?? "HDMI2").Trim().Replace(" ", "").Replace("-", "").ToUpperInvariant();
        if (norm == "DP") norm = "DISPLAYPORT";

        foreach (var s in sources)
        {
            string p = (s.Port ?? "").Replace(" ", "").ToUpperInvariant();
            string t = (s.Title ?? "").Replace(" ", "").ToUpperInvariant();
            if (p == norm || t == norm || string.Equals(s.SourceId, target, StringComparison.OrdinalIgnoreCase))
                return s;
        }
        return null;
    }

    public static void SendRemoteSequence(SamsungTizenConfig cfg, string configPath, string sequence, int timeoutMs)
    {
        Dictionary<string, object> info;
        string ip = EnsureReachableHost(cfg, configPath, out info);
        if (string.IsNullOrEmpty(ip)) throw new IOException("局域网内未找到三星 Odyssey G80SD 显示器");

        string tok = cfg.token;
        using (WsSession ws = OpenChannel(ip, cfg.port, CHANNEL_REMOTE, cfg.appName, ref tok, timeoutMs))
        {
            if (ws == null) throw new UnauthorizedAccessException("三星显示器拒绝了遥控通道授权");
            if (tok != cfg.token)
            {
                cfg.token = tok;
                if (!string.IsNullOrEmpty(configPath)) SaveConfig(configPath, cfg);
            }

            string[] tokens = (sequence ?? "KEY_HDMI").Split(new char[] { ',', ';', '+' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < tokens.Length; i++)
            {
                string item = tokens[i].Trim();
                if (item.Length == 0) continue;
                int delayMs;
                if (int.TryParse(item, out delayMs))
                {
                    Thread.Sleep(Math.Min(Math.Max(delayMs, 0), 10000));
                    continue;
                }

                var payload = new Dictionary<string, object>
                {
                    { "method", "ms.remote.control" },
                    { "params", new Dictionary<string, object>
                        {
                            { "Cmd", "Click" },
                            { "DataOfCmd", item },
                            { "Option", "false" },
                            { "TypeOfRemote", "SendRemoteKey" }
                        }
                    }
                };
                SendWsFrame(ws.Stream, 0x01, Encoding.UTF8.GetBytes(Json().Serialize(payload)));
                if (i + 1 < tokens.Length)
                {
                    int nextDelay;
                    if (!int.TryParse(tokens[i + 1].Trim(), out nextDelay))
                    {
                        Thread.Sleep(350);
                    }
                }
            }
            // Keep channel open briefly so Tizen processes queued remote keys before socket close
            Thread.Sleep(550);
        }
    }

    public static SamsungSwitchResult SwitchToInput(SamsungTizenConfig cfg, string configPath, string targetInput, int timeoutMs)
    {
        string desired = string.IsNullOrWhiteSpace(targetInput) ? (string.IsNullOrWhiteSpace(cfg.targetInput) ? "HDMI2" : cfg.targetInput) : targetInput;
        Dictionary<string, object> info;
        string ip = EnsureReachableHost(cfg, configPath, out info);
        if (string.IsNullOrEmpty(ip))
        {
            return new SamsungSwitchResult
            {
                Success = false,
                Message = "局域网内未能连接到三星显示器 (已尝试缓存 IP 与子网扫描)"
            };
        }

        // Check if monitor is in standby and wake it first
        var dev = info != null && info.ContainsKey("device") ? info["device"] as Dictionary<string, object> : null;
        string powerState = GetDictStr(dev, "PowerState");
        if (!string.IsNullOrEmpty(powerState) && !string.Equals(powerState, "on", StringComparison.OrdinalIgnoreCase))
        {
            SendWakeOnLan(cfg.wifiMac);
            try { SendRemoteSequence(cfg, configPath, "KEY_POWER", timeoutMs); } catch {}
            Thread.Sleep(1500);
        }

        string tok = cfg.token;
        Exception directError = null;
        try
        {
            using (WsSession ws = OpenChannel(ip, cfg.port, CHANNEL_INPUTS, cfg.appName, ref tok, timeoutMs))
            {
                if (ws == null) throw new UnauthorizedAccessException("mobilebff 通道未获授权");
                if (tok != cfg.token)
                {
                    cfg.token = tok;
                    if (!string.IsNullOrEmpty(configPath)) SaveConfig(configPath, cfg);
                }

                var sources = FetchSourcesOnSession(ws, timeoutMs);
                var target = MatchTargetSource(sources, desired);
                if (target == null)
                {
                    throw new InvalidOperationException("未在显示器信号源列表中找到 " + desired);
                }

                if (target.CurrentSource)
                {
                    return new SamsungSwitchResult
                    {
                        Success = true,
                        Verified = true,
                        Host = ip,
                        Method = "mobilebff-noop",
                        ActivePort = target.Port,
                        Message = string.Format("显示器当前已在 {0} ({1})，无需重复切换", target.Port, ip)
                    };
                }

                var launchReply = MobileBffCall(ws, "launch.extsource", new Dictionary<string, object> { { "requestId", target.SourceId } }, timeoutMs);
                string statusCode = GetDictStr(launchReply, "statusCode");
                if (statusCode != "100")
                {
                    throw new InvalidOperationException("launch.extsource 状态码=" + statusCode);
                }

                // Poll readback up to 3 times (~1.8s max) to positively confirm currentSource == true
                string latestActive = "";
                for (int attempt = 0; attempt < 3; attempt++)
                {
                    Thread.Sleep(600);
                    var after = FetchSourcesOnSession(ws, timeoutMs);
                    foreach (var s in after)
                    {
                        if (s.CurrentSource) latestActive = s.Port;
                    }
                    var matchedAfter = MatchTargetSource(after, desired);
                    if (matchedAfter != null && matchedAfter.CurrentSource)
                    {
                        return new SamsungSwitchResult
                        {
                            Success = true,
                            Verified = true,
                            Host = ip,
                            Method = "mobilebff-direct",
                            ActivePort = matchedAfter.Port,
                            Message = string.Format("已通过 Tizen WebSocket 直切到 {0} 并回读确认生效 (host={1})", matchedAfter.Port, ip)
                        };
                    }
                }

                directError = new InvalidOperationException("launch.extsource 已返回 100，但回读活动源仍为 " + (string.IsNullOrEmpty(latestActive) ? "未知" : latestActive));
            }
        }
        catch (Exception ex)
        {
            directError = ex;
        }

        // Fallback: simulated remote control over samsung.remote.control
        string fallbackSeq = string.IsNullOrWhiteSpace(cfg.fallbackKeys) ? "KEY_HDMI" : cfg.fallbackKeys;
        try
        {
            SendRemoteSequence(cfg, configPath, fallbackSeq, timeoutMs);
            // Try readback verification if mobilebff is readable
            try
            {
                Thread.Sleep(700);
                var verifyList = GetExtSources(cfg, configPath, 3000);
                var matched = MatchTargetSource(verifyList, desired);
                if (matched != null && matched.CurrentSource)
                {
                    return new SamsungSwitchResult
                    {
                        Success = true,
                        Verified = true,
                        Host = ip,
                        Method = "remote-key-verified",
                        ActivePort = matched.Port,
                        Message = string.Format("直切回退后已通过模拟遥控 ({0}) 切到 {1} 并回读确认 (原原因: {2})", fallbackSeq, matched.Port, directError != null ? directError.Message : "none")
                    };
                }
                // If KEY_HDMI landed on HDMI1 while targeting HDMI2, step once more with KEY_HDMI
                if (string.Equals(fallbackSeq.Trim(), "KEY_HDMI", StringComparison.OrdinalIgnoreCase))
                {
                    SamsungExtSource activeNow = null;
                    foreach (var s in verifyList) { if (s.CurrentSource) activeNow = s; }
                    if (activeNow != null && activeNow.Port.StartsWith("HDMI", StringComparison.OrdinalIgnoreCase) &&
                        matched != null && !string.Equals(activeNow.Port, matched.Port, StringComparison.OrdinalIgnoreCase))
                    {
                        SendRemoteSequence(cfg, configPath, "KEY_HDMI", timeoutMs);
                        Thread.Sleep(700);
                        verifyList = GetExtSources(cfg, configPath, 3000);
                        matched = MatchTargetSource(verifyList, desired);
                        if (matched != null && matched.CurrentSource)
                        {
                            return new SamsungSwitchResult
                            {
                                Success = true,
                                Verified = true,
                                Host = ip,
                                Method = "remote-key-stepped",
                                ActivePort = matched.Port,
                                Message = string.Format("已通过模拟遥控二次步进 KEY_HDMI 切到 {0} 并回读确认", matched.Port)
                            };
                        }
                    }
                }
            }
            catch {}

            return new SamsungSwitchResult
            {
                Success = true,
                Verified = false,
                Host = ip,
                Method = "remote-key",
                ActivePort = desired,
                Message = string.Format("已通过模拟遥控发送 {0} 到 {1} (直切跳过原因: {2})", fallbackSeq, ip, directError != null ? directError.Message : "none")
            };
        }
        catch (Exception remoteEx)
        {
            return new SamsungSwitchResult
            {
                Success = false,
                Verified = false,
                Host = ip,
                Method = "failed",
                Message = string.Format("Tizen 直切与模拟遥控均失败: 直切={0}; 遥控={1}",
                    directError != null ? directError.Message : "none", remoteEx.Message)
            };
        }
    }

    static void SendWsFrame(Stream s, byte opcode, byte[] payload)
    {
        if (payload == null) payload = new byte[0];
        byte[] mask = new byte[4];
        using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(mask);
        using (var ms = new MemoryStream())
        {
            ms.WriteByte((byte)(0x80 | (opcode & 0x0F)));
            if (payload.Length < 126)
            {
                ms.WriteByte((byte)(0x80 | payload.Length));
            }
            else if (payload.Length <= 65535)
            {
                ms.WriteByte(0x80 | 126);
                ms.WriteByte((byte)((payload.Length >> 8) & 0xFF));
                ms.WriteByte((byte)(payload.Length & 0xFF));
            }
            else
            {
                ms.WriteByte(0x80 | 127);
                long len = payload.Length;
                for (int i = 7; i >= 0; i--) ms.WriteByte((byte)((len >> (i * 8)) & 0xFF));
            }
            ms.Write(mask, 0, 4);
            for (int i = 0; i < payload.Length; i++)
                ms.WriteByte((byte)(payload[i] ^ mask[i % 4]));
            byte[] raw = ms.ToArray();
            s.Write(raw, 0, raw.Length);
            s.Flush();
        }
    }

    static string ReadWsTextFrame(Stream s)
    {
        while (true)
        {
            int b0 = s.ReadByte();
            if (b0 == -1) return null;
            int b1 = s.ReadByte();
            if (b1 == -1) return null;
            bool masked = (b1 & 0x80) != 0;
            long len = b1 & 0x7F;
            if (len == 126)
            {
                int hi = s.ReadByte(), lo = s.ReadByte();
                if (hi == -1 || lo == -1) return null;
                len = (hi << 8) | lo;
            }
            else if (len == 127)
            {
                len = 0;
                for (int i = 0; i < 8; i++)
                {
                    int nb = s.ReadByte();
                    if (nb == -1) return null;
                    len = (len << 8) | (uint)nb;
                }
            }
            byte[] mask = new byte[4];
            if (masked) ReadExact(s, mask, 4);
            byte[] payload = new byte[len];
            if (len > 0) ReadExact(s, payload, (int)len);
            if (masked)
            {
                for (int i = 0; i < payload.Length; i++) payload[i] ^= mask[i % 4];
            }

            int opcode = b0 & 0x0F;
            if (opcode == 8) return null; // Close
            if (opcode == 9)
            {
                // Reply Pong to keep Tizen socket alive
                try { SendWsFrame(s, 0x0A, payload); } catch {}
                continue;
            }
            if (opcode == 1)
            {
                return Encoding.UTF8.GetString(payload);
            }
        }
    }

    static void ReadExact(Stream s, byte[] buf, int count)
    {
        int off = 0;
        while (off < count)
        {
            int n = s.Read(buf, off, count - off);
            if (n <= 0) throw new EndOfStreamException();
            off += n;
        }
    }
}
'@

if (-not ('SamsungTizenRemote' -as [type])) {
    Add-Type -TypeDefinition $tizenSource -ReferencedAssemblies 'System.Web.Extensions.dll', 'System.dll' -Language CSharp
}

if ($Library) {
    return
}

$cfg = [SamsungTizenRemote]::LoadConfig($ConfigPath)
if ($HostIp) { $cfg.host = $HostIp }
if ($Port -gt 0) { $cfg.port = $Port }
if ($AppName) { $cfg.appName = $AppName }

if ($Discover) {
    $info = $null
    $ip = [SamsungTizenRemote]::EnsureReachableHost($cfg, $ConfigPath, [ref]$info)
    if (-not $ip) {
        Write-Error '未在局域网内发现三星 Odyssey G80SD 显示器。'
        exit 1
    }
    Write-Host "发现三星显示器: ip=$ip model=$($cfg.modelName) mac=$($cfg.wifiMac) id=$($cfg.deviceId)"
}

if ($Pair -or $Status -or (-not $Discover -and -not $SwitchInput -and $SendKeys.Count -eq 0)) {
    $sources = [SamsungTizenRemote]::GetExtSources($cfg, $ConfigPath, $TimeoutMs)
    Write-Host "已连接三星显示器 $($cfg.host):$($cfg.port) (token已保存=$([bool]$cfg.token))"
    foreach ($s in $sources) {
        Write-Host ("  信号源: " + $s.ToString())
    }
}

if ($SendKeys.Count -gt 0) {
    $seq = $SendKeys -join ','
    [SamsungTizenRemote]::SendRemoteSequence($cfg, $ConfigPath, $seq, $TimeoutMs)
    Write-Host "已发送遥控按键序列: $seq"
}

if ($SwitchInput) {
    $res = [SamsungTizenRemote]::SwitchToInput($cfg, $ConfigPath, $SwitchInput, $TimeoutMs)
    Write-Host "[$($res.Method)] $($res.Message)"
    if (-not $res.Success) { exit 1 }
}
