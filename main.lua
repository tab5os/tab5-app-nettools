-- Network Tools (M8): what the radio sees and what it can do (tb.wifi).
--   S  scan: networks by signal, and the channel chart (APs per channel, the
--      strongest signal on each; with our C6 firmware, measured airtime too)
--   V  survey: airtime per channel (needs C6 firmware tab5os-c6-4)
--   C  capture 10 s of beacons on the station's channel to sd:/captures/*.pcap
--   A  SoftAP on/off (AP+STA, WPA2/WPA3, a fresh password each time)
--   E  ESP-NOW on/off; type a line in the field to broadcast it
local ui    = require "tb.ui"
local wifi  = require "tb.wifi"
local timer = require "tb.timer"
local fs    = require "tb.fs"

local ID = "com.tab5os.nettools"
local s = ui.state{ aps = {}, status = "", log = {}, info = "" }
local aps, busy = {}, nil          -- last scan; last survey (by channel)
local now_h, ap_on = nil, false
local chart

local function log(text)
  local l = s.log
  table.insert(l, 1, text)
  if #l > 60 then table.remove(l) end
  s.log = l
end

-- ---- channel chart -----------------------------------------------------------------------------

local function occupancy(list)
  local n, best = {}, {}
  for c = 1, 13 do n[c], best[c] = 0, -100 end
  for _, a in ipairs(list) do
    local c = a.channel
    if n[c] then
      n[c] = n[c] + 1
      if a.rssi > best[c] then best[c] = a.rssi end
      -- HT40 also occupies the secondary channel's neighbourhood
      if a.bandwidth == 40 then
        local c2 = a.second == "above" and c + 4 or c - 4
        if n[c2] then n[c2] = n[c2] + 0.5 end
      end
    end
  end
  return n, best
end

local function draw_chart(c, w, h)
  c:clear("bg")
  local n, best = occupancy(aps)
  local maxn = 1
  for ch = 1, 13 do if n[ch] > maxn then maxn = n[ch] end end
  local left, bottom, top = 34, h - 22, 20
  local bw = (w - left - 10) / 13
  c:text(left, 2, busy and "APs per channel · airtime %" or "APs per channel", "dim", "small", "lt")
  for ch = 1, 13 do
    local x = left + (ch - 1) * bw
    local bh = (bottom - top) * n[ch] / maxn
    local col = best[ch] > -60 and "err" or best[ch] > -75 and "warn" or "accent"
    if n[ch] > 0 then c:fill_rect(math.floor(x + 4), math.floor(bottom - bh), math.floor(bw - 8), math.floor(bh), col, 3) end
    if busy and busy[ch] then
      local by = bottom - (bottom - top) * busy[ch] / 100
      c:line(math.floor(x + 2), math.floor(by), math.floor(x + bw - 2), math.floor(by), "text", 2)
    end
    c:text(math.floor(x + bw / 2), bottom + 4, tostring(ch), (ch == 1 or ch == 6 or ch == 11) and "text" or "dim", "small", "ct")
    if n[ch] > 0 then c:text(math.floor(x + bw / 2), math.floor(bottom - bh) - 2, tostring(math.floor(n[ch])), "text", "small", "cb") end
  end
  c:line(left, bottom, w - 10, bottom, "border", 1)
end

-- ---- actions ---------------------------------------------------------------------------------------

local function describe(a)
  local sec = a.auth == "open" and "open" or a.auth
  return string.format("%s\t%d dBm  ch %d%s  %s  %s", a.hidden and "(hidden)" or a.ssid, a.rssi, a.channel,
                       a.bandwidth == 40 and "+" or "", sec, a.phy)
end

local function refresh_status()
  local st = wifi.status()
  local caps = wifi.caps()
  local ap = ap_on and wifi.ap_status() or nil
  s.status = string.format("%s %s ch %d %d dBm %s%s", st.state, st.ssid, st.channel, st.rssi, st.ip,
                           ap and string.format(" · AP %s (%d)", ap.ssid, #ap.clients) or "")
  s.info = caps.answered and "C6 firmware: monitor, ESP-NOW, CSI available"
           or ("C6: " .. (caps.need or "probing"))
end

local function scan()
  s.status = "scanning..."
  local r, err = wifi.scan{ hidden = true }
  if not r then
    log("scan failed: " .. tostring(err))
    refresh_status()
    return
  end
  aps = r
  local items = {}
  for _, a in ipairs(r) do items[#items + 1] = describe(a) end
  s.aps = items
  log(string.format("scan: %d networks", #r))
  refresh_status()
  if chart then chart:redraw() end
end

local function survey()
  local r, err = wifi.survey{ dwell = 120 }
  if not r then
    log("survey: " .. tostring(err))
    return
  end
  busy = {}
  for _, c in ipairs(r) do busy[c.ch] = c.busy end
  log(string.format("survey: %d channels", #r))
  if chart then chart:redraw() end
end

local function capture(secs)
  local st = wifi.status()
  local ch = st.channel > 0 and st.channel or 6
  fs.mkdir("sd:/captures")
  local path = string.format("sd:/captures/beacons-ch%d-%d.pcap", ch, timer.now() // 1000)
  local h, err = wifi.monitor{ channel = ch, beacons = true, seconds = secs or 10, file = path }
  if not h then
    log("capture: " .. tostring(err))
    return
  end
  log(string.format("capturing beacons on channel %d for %d s (Wi-Fi paused)...", ch, secs or 10))
  local t = 0
  while h:status().on and t < (secs or 10) * 1000 + 3000 do
    timer.sleep(250)
    t = t + 250
  end
  local r = h:stop()
  log(string.format("capture: %d frames (%d beacons) -> %s", r.frames, r.beacons, r.file))
  refresh_status()
end

local function toggle_ap()
  if ap_on then
    wifi.ap_stop()
    ap_on = false
    log("AP off")
    refresh_status()
    return
  end
  local pass = string.format("tab5-%06d", math.random(0, 999999))
  local r, err = wifi.ap{ ssid = "Tab5-NetTools", pass = pass, sta = true, nat = true }
  if not r then
    log("AP: " .. tostring(err))
    return
  end
  ap_on = true
  log(string.format("AP 'Tab5-NetTools' on channel %d, password %s, NAT %s", r.channel, pass, r.nat and "on" or "off"))
  refresh_status()
end

local function toggle_now()
  if now_h then
    now_h:close()
    now_h = nil
    log("ESP-NOW off")
    return
  end
  local h, err = wifi.espnow{
    on_receive = function(mac, data, info) log(string.format("%s (%d dBm): %s", mac, info.rssi, data)) end,
    on_sent = function(mac, id, ok) if not ok then log("not delivered: #" .. id) end end,
  }
  if not h then
    log("ESP-NOW: " .. tostring(err))
    return
  end
  now_h = h
  log("ESP-NOW on: type a line to broadcast it")
end

local function say(text)
  if not now_h then
    log("ESP-NOW is off (E)")
    return
  end
  local id, err = now_h:send("broadcast", text)
  log(id and ("me: " .. text) or ("send: " .. tostring(err)))
end

-- ---- self-check -----------------------------------------------------------------------------------

local fails = 0
local function report(step, ok, detail)
  local res = ok == "skip" and "SKIP" or ok and "PASS" or "FAIL"
  if res == "FAIL" then fails = fails + 1 end
  print(string.format("SELFCHECK %s %s %s %s", ID, step, res, detail or ""))
end

local function wait_online(ms)
  local t = 0
  while t < ms do
    if wifi.status().state == "online" then return true end
    timer.sleep(200)
    t = t + 200
  end
  return wifi.status().state == "online"
end

local function selfcheck()
  fails = 0
  local caps = wifi.caps()
  local t = 0
  while not caps.known and t < 3000 do timer.sleep(100); t = t + 100; caps = wifi.caps() end
  report("caps", caps.known, caps.answered and string.format("our C6 firmware answers (protocol %d)", caps.proto)
                             or ("C6 without the M8 protocol: " .. tostring(caps.need)))

  local st0 = wifi.status()
  local t0 = timer.now()
  local r, err = wifi.scan{}
  local ms = timer.now() - t0
  local fields = r and r[1] and r[1].bssid and r[1].auth and r[1].phy and r[1].channel and r[1].country ~= nil
  local n, _ = occupancy(r or {})
  local occ = {}
  for c = 1, 13 do occ[#occ + 1] = tostring(math.floor(n[c])) end
  report("scan", r and #r > 0 and fields, r and string.format("%d APs in %d ms, occupancy ch1-13 %s; strongest %s %d dBm %s %s",
         #r, ms, table.concat(occ, ","), r[1].ssid, r[1].rssi, r[1].auth, r[1].phy) or tostring(err))
  aps = r or {}

  local ch = st0.channel > 0 and st0.channel or 1
  local p = wifi.scan{ passive = true, channel = ch, dwell = 300 }
  report("scan_passive", p and #p > 0, p and string.format("%d APs on channel %d (passive, 300 ms)", #p, ch) or "failed")
  local hd = wifi.scan{ hidden = true }
  local nh = 0
  for _, a in ipairs(hd or {}) do if a.hidden then nh = nh + 1 end end
  report("scan_hidden", hd ~= nil, hd and string.format("%d APs, %d hidden", #hd, nh) or "failed")

  local link, state = wifi.link()
  report("link", link and state and state.country ~= "", state and string.format(
         "ps=%d country=%s tx=%d dBm (max %d) protocols=%s bw=%d", state.ps, state.country, state.tx_dbm,
         state.max_tx_dbm, state.protocols, state.bandwidth) or "no state")

  local ip = wifi.ipinfo()
  report("ipinfo", ip.ip ~= "0.0.0.0", string.format("%s gw %s dns %s dhcp=%s ipv6 %d (%s)", ip.ip, ip.gw, ip.dns1,
         tostring(ip.dhcp), #ip.ip6, ip.ip6[#ip.ip6] or "-"))

  -- SoftAP + station for a few seconds, then back.
  local a, aerr = wifi.ap{ ssid = "Tab5-selfcheck", pass = "tab5-check-" .. math.random(1000, 9999), sta = true, max = 2 }
  if a then
    timer.sleep(2500)
    local as = wifi.ap_status()
    local online = wifi.status().state == "online"
    report("ap_sta", as.on and online and as.channel == wifi.status().channel,
           string.format("AP '%s' on ch %d at %s with the station online=%s, %d client(s)", as.ssid, as.channel, as.ip,
                         tostring(online), #as.clients))
    wifi.ap_stop()
    timer.sleep(500)
    report("ap_stop", not wifi.ap_status().on and wait_online(8000), "AP off, station " .. wifi.status().state)
  else
    report("ap_sta", false, tostring(aerr))
  end

  if caps.survey then
    local sv, serr = wifi.survey{ dwell = 80 }
    report("survey", sv and #sv == 13, sv and string.format("13 channels, busiest ch %d", (function()
      local b, bc = -1, 0
      for _, c in ipairs(sv) do if c.busy > b then b, bc = c.busy, c.ch end end
      return bc end)()) or tostring(serr))
    wait_online(8000)
  else
    report("survey", "skip", caps.need or "needs C6 firmware")
  end
  if caps.monitor then
    -- wifi.monitor needs developer mode and a yes in this run (tests answer the prompt).
    local okp, h, merr = pcall(wifi.monitor, { channel = ch, beacons = true, seconds = 3, file = "sd:/captures/selfcheck.pcap" })
    if not okp then
      report("monitor", "skip", tostring(h):gsub("^.-:%d+: ", ""))
    elseif h then
      timer.sleep(3500)
      local ms2 = h:stop()
      report("monitor", ms2.beacons > 0, string.format("%d beacons in %d ms on ch %d, C6 dropped %d", ms2.beacons, ms2.ms, ch, ms2.c6_dropped))
    else
      report("monitor", false, tostring(merr))
    end
    report("station_back", wait_online(10000), "station " .. wifi.status().state .. " after the capture")
  else
    report("monitor", "skip", caps.need or "needs C6 firmware")
  end
  if caps.espnow then
    local h, nerr = wifi.espnow{}
    local id = h and h:send("broadcast", "tab5 selfcheck")
    report("espnow", h ~= nil and id ~= nil, h and "broadcast sent (round trips: tools/hil/m8_wifi_check.py bench)" or tostring(nerr))
    if h then h:close() end
  else
    report("espnow", "skip", caps.need or "needs C6 firmware")
  end
  report("csi", "skip", caps.csi and "needs a peer sending frames (bench board)" or (caps.need or "needs C6 firmware"))

  report("restored", wait_online(8000) and not wifi.ap_status().on, "station online, AP off")
  print(string.format("SELFCHECK %s DONE %s", ID, fails == 0 and "PASS" or "FAIL"))
end

-- ---- UI ----------------------------------------------------------------------------------------

local function show_link_ip()
  local _, st = wifi.link()
  local ip = wifi.ipinfo()
  local lines = {}
  if st then
    lines[#lines + 1] = string.format("Link: country=%s  tx=%d dBm (max %d)  ps=%d  bw=%d MHz  phy=%s",
      st.country or "?", st.tx_dbm or 0, st.max_tx_dbm or 0, st.ps or 0, st.bandwidth or 20, st.protocols or "?")
  end
  if ip then
    lines[#lines + 1] = string.format("IP: %s  mask %s  gw %s  dhcp=%s", ip.ip or "-", ip.mask or "-", ip.gw or "-", tostring(ip.dhcp))
    lines[#lines + 1] = string.format("DNS: %s / %s   IPv6: %d addr(s)", ip.dns1 or "-", ip.dns2 or "-", #(ip.ip6 or {}))
  end
  if ap_on then
    local ap = wifi.ap_status()
    if ap and ap.on then
      lines[#lines + 1] = string.format("SoftAP: %s ch %d  IP %s  clients=%d", ap.ssid, ap.channel, ap.ip, #(ap.clients or {}))
    end
  end
  for _, ln in ipairs(lines) do log(ln) end
  ui.dialog("Wi-Fi Link & IP", table.concat(lines, "\n"), { "OK" })
end

local function inspect_ap(_, i)
  local a = aps[i]
  if not a then return end
  local body = string.format("SSID: %s\nBSSID: %s\nSignal: %d dBm · Channel: %d (%d MHz)\nAuth: %s · PHY: %s · Country: %s",
    a.hidden and "(hidden)" or a.ssid, a.bssid or "?", a.rssi, a.channel, a.bandwidth or 20,
    a.auth or "?", a.phy or "?", a.country ~= "" and a.country or "-")
  ui.dialog(a.hidden and "Hidden AP" or a.ssid, body, { "OK" })
end

local function run_net_cmd(text)
  local net = require "tb.net"
  local http = require "tb.http"
  local t0 = timer.now()
  if text == "portal" then
    log("Probing captive portal...")
    local r, err = http.get("http://connectivitycheck.gstatic.com/generate_204",
                            { follow_redirects = false, timeout_ms = 5000 })
    if not r then log("Portal probe failed: " .. tostring(err))
    elseif r.status == 204 then log(string.format("Online (HTTP 204 in %d ms)", timer.now() - t0))
    else log(string.format("Captive portal? HTTP %d %s", r.status, r.headers["location"] or "")) end
    return true
  elseif text:match("^https?://") then
    log("GET " .. text .. " ...")
    local r, err = http.get(text, { timeout_ms = 8000 })
    if not r then log("HTTP err: " .. tostring(err))
    else log(string.format("HTTP %d · %d B · %d ms", r.status, #r.body, timer.now() - t0)) end
    return true
  elseif text:match("^dns%s+") then
    local host = text:match("^dns%s+(%S+)")
    local ip, err = net.resolve(host)
    log(ip and string.format("DNS %s -> %s (%d ms)", host, ip, timer.now() - t0) or ("DNS err: " .. tostring(err)))
    return true
  elseif text:match("^tcp%s+") then
    local host, port = text:match("^tcp%s+([^:%s]+):(%d+)")
    if not host then log("Usage: tcp host:port"); return true end
    local sock, err = net.tcp_connect(host, tonumber(port), { timeout_ms = 4000 })
    if sock then
      log(string.format("TCP %s:%s open (%d ms)", host, port, timer.now() - t0))
      sock:close()
    else
      log(string.format("TCP %s:%s failed: %s", host, port, tostring(err)))
    end
    return true
  end
  return false
end

local win = ui.window{
  title = "Network Tools",
  ui.split{ ratio = 0.5,
    ui.column{
      ui.text{ s.bind.status, wrap = true },
      ui.text{ s.bind.info, style = "dim", wrap = true },
      ui.canvas{ id = "chart", height = 40, on_draw = draw_chart },
      ui.list{ items = s.bind.aps, on_activate = inspect_ap },
    },
    ui.column{
      ui.row{
        ui.button{ "Scan", key = "s", on_press = function() scan() end },
        ui.button{ "Survey", key = "v", on_press = function() survey() end },
        ui.button{ "Link/IP", key = "i", on_press = show_link_ip },
        ui.button{ "Capture", key = "c", on_press = function() capture(10) end },
      },
      ui.row{
        ui.button{ "AP", key = "a", on_press = function() toggle_ap() end },
        ui.button{ "ESP-NOW", key = "e", on_press = function() toggle_now() end },
        ui.button{ "Portal", key = "p", on_press = function() run_net_cmd("portal") end },
        ui.button{ "Clear", key = "Ctrl+K", on_press = function() s.log = {} end },
      },
      ui.field{ placeholder = "ESP-NOW, or: http://... / dns <host> / tcp <host:port> / portal", on_submit = function(w, text)
        if text ~= "" then
          if not run_net_cmd(text) then say(text) end
        end
        w:set_text("")
      end },
      ui.list{ items = s.bind.log },
    },
  },
}
chart = win:find("chart")

function on_command(id)
  if id == "selfcheck" then selfcheck()
  elseif id == "scan" then scan()
  elseif id == "capture" then capture(10) end
end

refresh_status()
timer.every(3000, refresh_status)
scan()
