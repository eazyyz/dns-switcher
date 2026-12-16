using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;

// Windows 11 WinHTTP negotiates HTTP/2 and preserves certificate/SNI validation
// while RESOLUTION_HOSTNAME pins the connection to the resolver being tested.
public sealed class DohProbeResult
{
    public bool Ok { get; set; }
    public int LatencyMs { get; set; }
    public byte[] Body { get; set; }
    public string Error { get; set; }
    public string Endpoint { get; set; }
    public string Address { get; set; }
}

public static class DohProbe
{
    [DllImport("winhttp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr WinHttpOpen(string agent, uint access, string proxy, string bypass, uint flags);
    [DllImport("winhttp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr WinHttpConnect(IntPtr session, string host, ushort port, uint reserved);
    [DllImport("winhttp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr WinHttpOpenRequest(IntPtr connection, string verb, string path, string version, string referer, IntPtr accepts, uint flags);
    [DllImport("winhttp.dll", SetLastError=true)] static extern bool WinHttpSetOption(IntPtr handle, uint option, byte[] value, uint length);
    [DllImport("winhttp.dll", SetLastError=true)] static extern bool WinHttpSetTimeouts(IntPtr handle, int resolve, int connect, int send, int receive);
    [DllImport("winhttp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool WinHttpSendRequest(IntPtr request, string headers, uint headerLength, byte[] data, uint dataLength, uint totalLength, IntPtr context);
    [DllImport("winhttp.dll", SetLastError=true)] static extern bool WinHttpReceiveResponse(IntPtr request, IntPtr reserved);
    [DllImport("winhttp.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool WinHttpQueryHeaders(IntPtr request, uint info, string name, byte[] buffer, ref uint size, IntPtr index);
    [DllImport("winhttp.dll", SetLastError=true)] static extern bool WinHttpReadData(IntPtr request, byte[] buffer, uint length, out uint read);
    [DllImport("winhttp.dll")] static extern bool WinHttpCloseHandle(IntPtr handle);
    private static void Check(bool success) { if (!success) throw new Win32Exception(Marshal.GetLastWin32Error()); }
    private static IntPtr CheckHandle(IntPtr handle) { if (handle == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error()); return handle; }

    private static string Classify(Exception error)
    {
        var win32 = error as Win32Exception;
        if (win32 != null && win32.NativeErrorCode == 12002) return "timeout";
        if (error is TimeoutException) return "timeout";
        if (error is ArgumentException || error is FormatException || error is UriFormatException) return "invalid";
        return "network";
    }

    private static DohProbeResult ProbeCore(string endpoint, string address, int resolveTimeout, int connectTimeout, int sendTimeout, int receiveTimeout, int totalTimeoutMs)
    {
        var result = new DohProbeResult { Endpoint = endpoint, Address = address };
        IntPtr session=IntPtr.Zero, connection=IntPtr.Zero, request=IntPtr.Zero;
        var watch = new Stopwatch();
        try {
            var uri = new Uri(endpoint);
            if (uri.Scheme != "https") throw new ArgumentException("HTTPS required");
            System.Net.IPAddress.Parse(address);
            session=CheckHandle(WinHttpOpen("DNS-Switcher/1.0", 1, null, null, 0));
            Check(WinHttpSetTimeouts(session, resolveTimeout, connectTimeout, sendTimeout, receiveTimeout));
            connection=CheckHandle(WinHttpConnect(session, uri.DnsSafeHost, (ushort)uri.Port, 0));
            request=CheckHandle(WinHttpOpenRequest(connection, "POST", uri.PathAndQuery, null, null, IntPtr.Zero, 0x00800000));
            Check(WinHttpSetOption(request, 133, BitConverter.GetBytes(1u), 4)); // HTTP/2
            Check(WinHttpSetOption(request, 63, BitConverter.GetBytes(2u), 4)); // no redirects
            byte[] target=Encoding.Unicode.GetBytes(address + "\0");
            Check(WinHttpSetOption(request, 165, target, (uint)target.Length));
            byte[] query={0x12,0x34,1,0,0,1,0,0,0,0,0,0,7,101,120,97,109,112,108,101,3,99,111,109,0,0,1,0,1};
            string headers="Content-Type: application/dns-message\r\nAccept: application/dns-message\r\n";

            watch.Start();
            Check(WinHttpSendRequest(request, headers, (uint)headers.Length, query, (uint)query.Length, (uint)query.Length, IntPtr.Zero));
            Check(WinHttpReceiveResponse(request, IntPtr.Zero));

            byte[] status=new byte[4]; uint size=4;
            Check(WinHttpQueryHeaders(request, 19 | 0x20000000, null, status, ref size, IntPtr.Zero));
            uint statusCode = BitConverter.ToUInt32(status,0);
            if (statusCode != 200) {
                watch.Stop();
                result.LatencyMs = (int)watch.ElapsedMilliseconds;
                result.Error = "HTTP " + statusCode;
                return result;
            }
            byte[] contentType=new byte[1024]; size=(uint)contentType.Length;
            if (!WinHttpQueryHeaders(request, 1, null, contentType, ref size, IntPtr.Zero)) {
                watch.Stop();
                result.LatencyMs = (int)watch.ElapsedMilliseconds;
                result.Error = "invalid";
                return result;
            }
            string mime=Encoding.Unicode.GetString(contentType,0,(int)size).TrimEnd('\0').Split(';')[0].Trim();
            if (!mime.Equals("application/dns-message",StringComparison.OrdinalIgnoreCase)) {
                watch.Stop();
                result.LatencyMs = (int)watch.ElapsedMilliseconds;
                result.Error = "invalid";
                return result;
            }
            using (var output=new MemoryStream()) {
                byte[] buffer=new byte[4096]; uint read;
                do {
                    Check(WinHttpReadData(request, buffer, (uint)buffer.Length, out read));
                    if (output.Length + read > 65535) throw new IOException("DoH response too large");
                    output.Write(buffer,0,(int)read);
                    if (totalTimeoutMs > 0 && watch.ElapsedMilliseconds > totalTimeoutMs) throw new TimeoutException();
                } while (read>0);
                watch.Stop();
                result.Ok = true;
                result.LatencyMs = (int)watch.ElapsedMilliseconds;
                result.Body = output.ToArray();
                return result;
            }
        } catch (Exception error) {
            if (watch.IsRunning) watch.Stop();
            result.Ok = false;
            result.LatencyMs = (int)watch.ElapsedMilliseconds;
            result.Error = Classify(error);
            return result;
        } finally {
            if(request!=IntPtr.Zero) WinHttpCloseHandle(request);
            if(connection!=IntPtr.Zero) WinHttpCloseHandle(connection);
            if(session!=IntPtr.Zero) WinHttpCloseHandle(session);
        }
    }

    public static DohProbeResult Probe(string endpoint, string address, int timeoutMs)
    {
        if (timeoutMs <= 0) timeoutMs = 4000;
        int phase = timeoutMs / 4;
        if (phase < 250) phase = 250;
        if (phase > 2000) phase = 2000;
        return ProbeCore(endpoint, address, phase, phase, phase, phase, timeoutMs);
    }

    public static DohProbeResult[] ProbeMany(string[] endpoints, string[] addresses, int timeoutMs, int maxConcurrency)
    {
        if (endpoints == null) throw new ArgumentNullException("endpoints");
        if (addresses == null) throw new ArgumentNullException("addresses");
        if (endpoints.Length != addresses.Length) throw new ArgumentException("Endpoint and address counts differ");
        var results = new DohProbeResult[endpoints.Length];
        if (results.Length == 0) return results;
        if (maxConcurrency < 1) maxConcurrency = 1;
        if (maxConcurrency > 64) maxConcurrency = 64;
        var options = new ParallelOptions();
        options.MaxDegreeOfParallelism = Math.Min(maxConcurrency, results.Length);
        Parallel.For(0, results.Length, options, delegate(int index) {
            results[index] = Probe(endpoints[index], addresses[index], timeoutMs);
        });
        return results;
    }

    public static byte[] Query(string endpoint, string address)
    {
        var result = ProbeCore(endpoint, address, 3000, 5000, 5000, 8000, 20000);
        if (result.Ok) return result.Body;
        if (!string.IsNullOrEmpty(result.Error) && result.Error.StartsWith("HTTP ", StringComparison.Ordinal))
            throw new IOException("DoH " + result.Error);
        if (result.Error == "timeout") throw new IOException("DoH timeout");
        if (result.Error == "invalid") throw new IOException("Invalid DoH response");
        throw new IOException("DoH network error");
    }
}
