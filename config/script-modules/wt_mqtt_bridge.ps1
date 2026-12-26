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
$tls12 = [System.Security.Authentication.SslProtocols]::Tls12

function Write-RemLen([System.IO.MemoryStream]$ms, [int]$n) {
  do {
    $b = $n % 128
    $n = [math]::Floor($n / 128)
    if ($n -gt 0) { $b = $b -bor 0x80 }
    $ms.WriteByte([byte]$b)
  } while ($n -gt 0)
}

function Write-MqttStr([System.IO.MemoryStream]$ms, [string]$s) {
  $raw = $utf8.GetBytes($s)
  $ms.WriteByte([byte](($raw.Length -shr 8) -band 0xFF))
  $ms.WriteByte([byte]($raw.Length -band 0xFF))
  $ms.Write($raw, 0, $raw.Length)
}

function Build-Packet([byte]$header, [byte[]]$body) {
  $ms = New-Object System.IO.MemoryStream
  $ms.WriteByte($header)
  Write-RemLen $ms $body.Length
  if ($body.Length -gt 0) { $ms.Write($body, 0, $body.Length) }
  return ,$ms.ToArray()
}

function Build-Connect([string]$cid, [int]$keepalive) {
  $ms = New-Object System.IO.MemoryStream
  Write-MqttStr $ms "MQTT"
  $ms.WriteByte(0x04) # MQTT 3.1.1
  $ms.WriteByte(0x02) # Clean session
  $ms.WriteByte([byte](($keepalive -shr 8) -band 0xFF))
  $ms.WriteByte([byte]($keepalive -band 0xFF))
  Write-MqttStr $ms $cid
  return ,(Build-Packet 0x10 $ms.ToArray())
}

function Build-Subscribe([string[]]$topics, [int]$pktId) {
  $ms = New-Object System.IO.MemoryStream
  $ms.WriteByte([byte](($pktId -shr 8) -band 0xFF))
  $ms.WriteByte([byte]($pktId -band 0xFF))
  foreach ($t in $topics) {
    Write-MqttStr $ms $t
    $ms.WriteByte(0x00) # QoS 0
  }
  return ,(Build-Packet 0x82 $ms.ToArray())
}

function Build-Publish([string]$t, [string]$payload, [bool]$retain) {
  $ms = New-Object System.IO.MemoryStream
  Write-MqttStr $ms $t
  $raw = $utf8.GetBytes($payload)
  $ms.Write($raw, 0, $raw.Length)
  [byte]$hdr = if ($retain) { 0x31 } else { 0x30 }
  return ,(Build-Packet $hdr $ms.ToArray())
}

function Append-Inbox([string]$line) {
  try {
    [System.IO.File]::AppendAllText($InboxPath, $line + "`n", $utf8)
  } catch {}
}

function Json-Esc([string]$s) {
  if ($null -eq $s) { return "" }
  return $s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '').Replace("`n", ' ')
}

if (-not (Test-Path $OutboxPath)) { [System.IO.File]::WriteAllText($OutboxPath, "", $utf8) }
if (-not (Test-Path $InboxPath))  { [System.IO.File]::WriteAllText($InboxPath, "", $utf8) }

$brokers = $BrokersCsv.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
$bIdx = 0
$outOffset = 0L
$rttEwma = $null

while ($true) {
  $broker = $brokers[$bIdx % $brokers.Count]
  $tcp = $null
  $ssl = $null
  try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.NoDelay = $true
    $ar = $tcp.BeginConnect($broker, $Port, $null, $null)
    if (-not $ar.AsyncWaitHandle.WaitOne(7000, $false)) { throw "Connect timeout" }
    $tcp.EndConnect($ar)

    $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false)
    $ssl.AuthenticateAsClient($broker, $null, $tls12, $false)

    $connPkt = Build-Connect $ClientId 30
    $ssl.Write($connPkt, 0, $connPkt.Length); $ssl.Flush()

    $ssl.ReadTimeout = 7000
    $ack = New-Object byte[] 4
    $got = 0
    while ($got -lt 4) {
      $r = $ssl.Read($ack, $got, 4 - $got)
      if ($r -le 0) { throw "EOF waiting for CONNACK" }
      $got += $r
    }
    if ($ack[0] -ne 0x20 -or $ack[3] -ne 0x00) {
      throw ("Bad CONNACK: " + [BitConverter]::ToString($ack))
    }

    $chatTopic = $Topic + "/chat"
    $subPkt = Build-Subscribe @($Topic, $chatTopic) 1
    $ssl.Write($subPkt, 0, $subPkt.Length); $ssl.Flush()

    $nowUnix = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0), 3)
    Append-Inbox ('{"event":"open","broker":"' + (Json-Esc $broker) + '","time":' + $nowUnix + '}')

    $ssl.ReadTimeout = 60
    $rx = New-Object System.Collections.Generic.List[byte]
    $tmp = New-Object byte[] 8192
    $pingBytes = [byte[]]@(0xC0, 0x00)
    $pingSentAt = [DateTime]::UtcNow
    $ssl.Write($pingBytes, 0, 2); $ssl.Flush()
    $lastPing = $pingSentAt

    while ($true) {
      if (-not (Test-Path $OutboxPath)) { break }
      $fs = New-Object System.IO.FileStream($OutboxPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
      try {
        if ($fs.Length -gt $outOffset) {
          $fs.Seek($outOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
          $rem = [int]($fs.Length - $outOffset)
          $buf = New-Object byte[] $rem
          $read = $fs.Read($buf, 0, $rem)
          if ($read -gt 0) {
            $text = $utf8.GetString($buf, 0, $read)
            $nl = $text.LastIndexOf("`n")
            if ($nl -ge 0) {
              $complete = $text.Substring(0, $nl + 1)
              $outOffset += $utf8.GetByteCount($complete)
              foreach ($ln in ($complete -split "`n")) {
                $ln = $ln.Trim()
                if ($ln -ne '') {
                  $isClear = $ln.Contains('"__rmn_clear":true') -or $ln.Contains('"__rmn_clear": true')
                  $isChat = $ln.Contains('"ch":"chat"') -or $ln.Contains('"ch": "chat"') -or $ln.Contains('"t":"chat"') -or $ln.Contains('"t": "chat"') -or $ln.Contains('"t":"presence"') -or $ln.Contains('"t": "presence"')
                  if ($isClear) {
                    $pPkt = Build-Publish $Topic "" $true
                  } elseif ($isChat) {
                    $pPkt = Build-Publish $chatTopic $ln $false
                  } else {
                    $pPkt = Build-Publish $Topic $ln $true
                  }
                  $ssl.Write($pPkt, 0, $pPkt.Length); $ssl.Flush()
                }
              }
            }
          }
        }
      } finally {
        $fs.Close()
      }

      if ($null -eq $pingSentAt -and ([DateTime]::UtcNow - $lastPing).TotalSeconds -ge 15) {
        $ssl.Write($pingBytes, 0, 2); $ssl.Flush()
        $pingSentAt = [DateTime]::UtcNow
        $lastPing = $pingSentAt
      }

      $readNow = 0
      try {
        $readNow = $ssl.Read($tmp, 0, $tmp.Length)
      } catch [System.IO.IOException] {
        # Normal ReadTimeout when idle
        $readNow = -1
      }

      if ($readNow -eq 0) { throw "Broker closed connection" }
      if ($readNow -gt 0) {
        for ($i = 0; $i -lt $readNow; $i++) { $rx.Add($tmp[$i]) }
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
              $tNow = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0), 3)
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
                $tNow = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0), 3)
                Append-Inbox ('{"event":"message","time":' + $tNow + ',"message":"' + (Json-Esc $msgText) + '"}')
              }
            }
          }
          $rx.RemoveRange(0, $idx + $rlen)
        }
      }
    }
  } catch {
    $tNow = [Math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0), 3)
    $errMsg = Json-Esc ($_.Exception.Message)
    Append-Inbox ('{"event":"error","broker":"' + (Json-Esc $broker) + '","error":"' + $errMsg + '","time":' + $tNow + '}')
    $bIdx++
    Start-Sleep -Milliseconds 1500
  } finally {
    if ($ssl) { try { $ssl.Dispose() } catch {} }
    if ($tcp) { try { $tcp.Close() } catch {} }
  }
}
