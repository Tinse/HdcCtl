param([string]$Ip = '192.168.5.6', [int]$From = 1, [int]$To = 65535, [int]$TimeoutMs = 400)
$src = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net.Sockets;
using System.Threading.Tasks;
public static class PortScan {
  public static int[] Scan(string ip, int from, int to, int timeoutMs) {
    var open = new ConcurrentBag<int>();
    var opts = new ParallelOptions { MaxDegreeOfParallelism = 512 };
    Parallel.For(from, to + 1, opts, p => {
      try {
        using (var c = new TcpClient()) {
          var ar = c.BeginConnect(ip, p, null, null);
          if (ar.AsyncWaitHandle.WaitOne(timeoutMs) && c.Connected) { open.Add(p); }
          c.Close();
        }
      } catch { }
    });
    return open.OrderBy(x => x).ToArray();
  }
}
"@
Add-Type -TypeDefinition $src -Language CSharp
$r = [PortScan]::Scan($Ip, $From, $To, $TimeoutMs)
"OPEN on ${Ip}: " + ($r -join ',')
