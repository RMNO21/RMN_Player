param(
  [string]$BrokersCsv,
  [int]$Port,
  [string]$Topic,
  [string]$OutboxPath,
  [string]$InboxPath,
  [string]$ClientId
)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Enc-RemLen([int]$n) {
  $list = New-Object System.Collections.Generic.List[byte]
  do {
    $b = $n % 128
    $n = [math]::Floor($n / 128)
    if ($n -gt 0) { $b = $b -bor 0x80 }
    $list.Add([byte]$b)
  } while ($n -gt 0)
  return $list.ToArray()
}

function Enc-Str([string]$s) {
  $raw = $utf8.GetBytes($s)
  $len = [byte[]]@([byte](($raw.Length -shr 8) -band 0xFF), [byte]($raw.Length -band 0xFF))
  return $len + $raw
}

function Append-Inbox([string]$line) {
  [System.IO.File]::AppendAllText($InboxPath, $line + "`n", $utf8)
}

if (-not (Test-Path $OutboxPath)) { [System.IO.File]::WriteAllText($OutboxPath, "", $utf8) }
if (-not (Test-Path $InboxPath))  { [System.IO.File]::WriteAllText($InboxPath, "", $utf8) }

$brokers = $BrokersCsv.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
$bIdx = 0
$outOffset = 0L

while ($true) {
  $broker = $brokers[$bIdx % $brokers.Count]
  $tcp = $null
  $ssl = $null
  try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.Connect($broker, $Port)
    $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false)
    $ssl.AuthenticateAsClient($broker)

    # CONNECT
    $vh = (Enc-Str "MQTT") + [byte[]]@(0x04, 0x02, 0x00, 0x1E)
    $pl = Enc-Str $ClientId
    $body = $vh + $pl
    $pkt = [byte[]]@(0x10) + (Enc-RemLen $body.Length) + $body
    $ssl.Write($pkt, 0, $pkt.Length); $ssl.Flush()

    $ack = New-Object byte[] 4
    $got = 0
    while ($got -lt 4) { $r = $ssl.Read($ack, $got, 4 - $got); if ($r -le 0) { throw "EOF" }; $got += $r }
    if ($ack[0] -ne 0x20 -or $ack[3] -ne 0x00) { throw "Bad CONNACK" }

    # SUBSCRIBE to both state topic and non-retained /chat topic
    $chatTopic = $Topic + "/chat"
    $sBody = [byte[]]@(0x00, 0x01) + (Enc-Str $Topic) + [byte[]]@(0x00) + (Enc-Str $chatTopic) + [byte[]]@(0x00)
    $sPkt = [byte[]]@(0x82) + (Enc-RemLen $sBody.Length) + $sBody
    $ssl.Write($sPkt, 0, $sPkt.Length); $ssl.Flush()

    $nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
    Append-Inbox ('{"event":"open","broker":"' + $broker + '","time":' + $nowUnix + '}')

    $ssl.ReadTimeout = 50
    $rx = New-Object System.Collections.Generic.List[byte]
    $tmp = New-Object byte[] 8192
    $pingSentAt = [DateTime]::UtcNow
    $ping = [byte[]]@(0xC0, 0x00)
    $ssl.Write($ping, 0, 2); $ssl.Flush()
    $lastPing = $pingSentAt
    $rttEwma = $null

    while ($true) {
      if (-not (Test-Path $OutboxPath)) { break }
      $fs = New-Object System.IO.FileStream($OutboxPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
      if ($fs.Length -gt $outOffset) {
        $fs.Seek($outOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
        $rem = [int]($fs.Length - $outOffset)
        $buf = New-Object byte[] $rem
        $read = $fs.Read($buf, 0, $rem)
        $text = $utf8.GetString($buf, 0, $read)
        $nl = $text.LastIndexOf("`n")
        if ($nl -ge 0) {
          $complete = $text.Substring(0, $nl + 1)
          $outOffset += $utf8.GetByteCount($complete)
          foreach ($ln in ($complete -split "`n")) {
            $ln = $ln.Trim()
            if ($ln -ne '') {
              $isChat = $ln.Contains('"t":"chat"') -or $ln.Contains('"t": "chat"')
              if ($isChat) {
                $pBody = (Enc-Str $chatTopic) + $utf8.GetBytes($ln)
                $pPkt = [byte[]]@(0x30) + (Enc-RemLen $pBody.Length) + $pBody
              } else {
                $pBody = (Enc-Str $Topic) + $utf8.GetBytes($ln)
                $pPkt = [byte[]]@(0x31) + (Enc-RemLen $pBody.Length) + $pBody
              }
              $ssl.Write($pPkt, 0, $pPkt.Length); $ssl.Flush()
            }
          }
        }
      }
      $fs.Close()

      if ($null -eq $pingSentAt -and ([DateTime]::UtcNow - $lastPing).TotalSeconds -ge 15) {
        $ping = [byte[]]@(0xC0, 0x00)
        $ssl.Write($ping, 0, 2); $ssl.Flush()
        $pingSentAt = [DateTime]::UtcNow
        $lastPing = $pingSentAt
      }

      if ($tcp.Available -gt 0) {
        $n = $ssl.Read($tmp, 0, $tmp.Length)
        if ($n -le 0) { throw "EOF" }
        for ($i = 0; $i -lt $n; $i++) { $rx.Add($tmp[$i]) }
        while ($rx.Count -ge 2) {
          $ptype = $rx[0] -band 0xF0
          $mult = 1; $rlen = 0; $idx = 1; $ok = $false
          while ($idx -lt $rx.Count) {
            $b = $rx[$idx]; $idx++
            $rlen += ($b -band 0x7F) * $mult
            if (($b -band 0x80) -eq 0) { $ok = $true; break }
            $mult *= 128
          }
          if (-not $ok -or $rx.Count -lt ($idx + $rlen)) { break }
          if ($ptype -eq 0xD0) {
            if ($null -ne $pingSentAt) {
              $sample = ([DateTime]::UtcNow - $pingSentAt).TotalSeconds
              if ($sample -lt 0.005) { $sample = 0.005 }
              if ($sample -gt 3.0) { $sample = 3.0 }
              $pingSentAt = $null
              if ($null -eq $rttEwma) { $rttEwma = $sample } else { $rttEwma = $rttEwma * 0.65 + $sample * 0.35 }
              $tNow = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
              Append-Inbox ('{"event":"rtt","rtt":' + [math]::Round($rttEwma, 4) + ',"time":' + $tNow + '}')
            }
          } elseif ($ptype -eq 0x30 -and $rlen -ge 2) {
            $tlen = ($rx[$idx] -shl 8) + $rx[$idx + 1]
            $start = $idx + 2 + $tlen
            $mlen = $rlen - 2 - $tlen
            if ($mlen -gt 0) {
              $msgBytes = $rx.GetRange($start, $mlen).ToArray()
              $msgText = $utf8.GetString($msgBytes).Trim()
              if ($msgText -ne '') {
                $tNow = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
                $esc = $msgText.Replace('\', '\\').Replace('"', '\"')
                Append-Inbox ('{"event":"message","time":' + $tNow + ',"message":"' + $esc + '"}')
              }
            }
          }
          $rx.RemoveRange(0, $idx + $rlen)
        }
      } else {
        Start-Sleep -Milliseconds 50
      }
    }
  } catch {
    $bIdx++
    Start-Sleep -Milliseconds 1500
  } finally {
    if ($ssl) { try { $ssl.Dispose() } catch {} }
    if ($tcp) { try { $tcp.Close() } catch {} }
  }
}
