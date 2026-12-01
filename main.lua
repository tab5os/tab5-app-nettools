-- Network Tools (M8): what the radio sees and what it can do (tb.wifi).
--   S  scan: networks by signal, and the channel chart (APs per channel, the
--      strongest signal on each; with our C6 firmware, measured airtime too)
--   V  survey: airtime per channel (needs C6 firmware tab5os-c6-4)
--   C  capture 10 s of beacons on the station's channel to sd:/captures/*.pcap
--      (Ctrl+O shows the last capture in Files)
--   A  SoftAP on/off (AP+STA, WPA2/WPA3, a fresh password each time)
--   E  ESP-NOW on/off; type a line in the field to broadcast it
-- The field also takes http(s)://… (GET), dns <host>, tcp <host:port>, portal.
-- Wide window: networks on the left, the console on the right. Narrow (split
-- pane, overlay): one of them at a time, Ctrl+L switches.
local ui    = require "tb.ui"
local wifi  = require "tb.wifi"
local timer = require "tb.timer"
local fs    = require "tb.fs"
local apps  = require "tb.apps"

local ID = "com.tab5os.nettools"
local LOG_EMPTY = "Nothing yet — try S scan, C capture or a URL below"
local s = ui.state{ aps = {}, conn = "", info = "", modes = "", status = "", log = {} }
local aps, busy = {}, nil          -- last scan; last survey (by channel)
local now_h, ap_on, ap_pass = nil, false, nil
local chart
local working                      -- the long operation running now ("scan", "capture", ...)
local last_capture                 -- app path of the last pcap
local scanned = false
local station_ch = 0

-- Set a state value only when it changed (every set repaints the bound widgets).
local function set(k, v)
  if s[k] ~= v then s[k] = v end
end

-- The log, newest first (Enter on a line shows all of it).
local log_items = {}
local function log(text)
  table.insert(log_items, 1, text)
  if #log_items > 60 then table.remove(log_items) end
  s.log = log_items
end

local function status(text) set("status", text) end

-- ---- channel chart -----------------------------------------------------------------------------

-- n[ch]: APs on ch (an HT40 AP counts half on its secondary channel's
-- neighbourhood); prim[ch]: APs whose primary channel it is; best[ch]: strongest.
local function occupancy(list)
  local n, best, prim = {}, {}, {}
  for c = 1, 13 do n[c], best[c], prim[c] = 0, -100, 0 end
  for _, a in ipairs(list) do
    local c = a.channel
    if n[c] then
      n[c] = n[c] + 1
      prim[c] = prim[c] + 1
      if a.rssi > best[c] then best[c] = a.rssi end
      if a.bandwidth == 40 then
        local c2 = a.second == "above" and c + 4 or c - 4
        if n[c2] then n[c2] = n[c2] + 0.5 end
      end
    end
  end
  return n, best, prim
end

local function sig_col(rssi) return rssi > -60 and "err" or rssi > -75 and "warn" or "accent" end

local function draw_chart(c, w, h)
  c:clear("bg")
  local n, best, prim = occupancy(aps)
  local maxn = 1
  for ch = 1, 13 do if n[ch] > maxn then maxn = n[ch] end end
  local left, right = 4, w - 4
  local top, bottom = 46, h - 20
  local bw = (right - left) / 13
  -- legend: the bar's colour is the strongest signal on that channel
  c:text(left, 2, "APs per channel", "dim", "small", "lt")
  if w >= 420 then
    c:text(14, 0, "strong", "err", "small", "+lb")
    c:text(14, 0, "medium", "warn", "small", "+lb")
    c:text(14, 0, "weak", "accent", "small", "+lb")
    if busy then c:text(14, 0, "— airtime", "text", "small", "+lb") end
  end
  c:line(left, bottom, right, bottom, "border", 1)
  if not scanned then
    c:text(w // 2, (top + bottom) // 2, "Scanning…", "dim", "small", "cm")
  end
  for ch = 1, 13 do
    local x = left + (ch - 1) * bw
    local cx = math.floor(x + bw / 2)
    local bh = (bottom - top) * n[ch] / maxn
    if n[ch] > 0 then
      local col = prim[ch] > 0 and sig_col(best[ch]) or "border"     -- only a 40 MHz neighbour's overlap
      c:fill_rect(math.floor(x + 3), math.floor(bottom - bh), math.max(2, math.floor(bw - 6)), math.floor(bh), col, 3)
      if prim[ch] > 0 then c:text(cx, math.floor(bottom - bh) - 2, tostring(prim[ch]), "text", "small", "cb") end
    end
    if busy and busy[ch] then
      local by = math.floor(bottom - (bottom - top) * busy[ch] / 100)
      c:line(math.floor(x + 2), by, math.floor(x + bw - 2), by, "text", 2)
    end
    -- every label when there is room, else 1, 6, 11 and 13
    local main = ch == 1 or ch == 6 or ch == 11
    if bw >= 30 or main or ch == 13 then
      c:text(cx, bottom + 3, tostring(ch), (ch == station_ch) and "accent" or main and "text" or "dim", "small", "ct")
    end
  end
end

-- ---- status ------------------------------------------------------------------------------------

local STATE = { off = "Wi-Fi is off — turn it on in Settings", idle = "Not connected",
                scanning = "Scanning…", connecting = "Connecting…" }

local function refresh_status()
  local st = wifi.status()
  local caps = wifi.caps()
  station_ch = st.channel or 0
  local line
  if st.state == "online" or st.state == "connected" then
    line = string.format("%s · ch %d · %d dBm · %s", st.ssid ~= "" and st.ssid or "?", st.channel, st.rssi,
                         st.state == "online" and st.ip or "no IP yet")
  elseif st.state == "connecting" and st.ssid ~= "" then
    line = "Connecting to " .. st.ssid .. "…"
  else
    line = STATE[st.state] or st.state
  end
  if st.paused then line = line .. " (paused for a capture)" end
  set("conn", line)
  set("info", caps.answered and "C6 firmware: survey · capture · ESP-NOW · CSI"
              or caps.known and ("Survey, capture, ESP-NOW: " .. (caps.need or "need newer C6 firmware"))
              or "Probing the C6 firmware…")
  local ap = ap_on and wifi.ap_status() or nil
  set("modes", string.format("SoftAP %s · ESP-NOW %s",
    ap and ap.on and string.format("on (%s) · %d client%s", ap_pass or "open", #ap.clients,
                                   #ap.clients == 1 and "" or "s") or "off",
    now_h and "on" or "off"))
end

-- ---- actions ---------------------------------------------------------------------------------------

local compact = false

local function describe(a)
  local name = a.hidden and "Hidden network" or a.ssid
  if compact then return string.format("%s\t%d dBm · ch %d", name, a.rssi, a.channel) end
  local auth = a.auth == "open" and "Open" or (a.auth or "?"):gsub("WPA2/WPA3", "WPA2/3")
  return string.format("%s\t%d dBm · ch %d%s · %s", name, a.rssi, a.channel, a.bandwidth == 40 and "+" or "", auth)
end

local function render_aps()
  local items = {}
  for _, a in ipairs(aps) do items[#items + 1] = describe(a) end
  if #items == 0 then
    items[1] = scanned and "No networks found — press S to scan again" or "No networks yet — scanning…"
  end
  s.aps = items
  if chart then chart:redraw() end
end

-- A C6 feature this firmware lacks: say so instead of asking for permissions first.
local function lacks(feature, what)
  local caps = wifi.caps()
  if caps.known and not caps[feature] then
    status(what .. " " .. (caps.need or "needs newer C6 firmware"))
    return true
  end
end

-- One long operation at a time (a scan, a survey, a capture each pause or busy the radio).
local function exclusive(name, fn)
  return function(...)
    if working then status("Busy: " .. working .. " is still running") return end
    working = name
    local ok, err = pcall(fn, ...)
    working = nil
    if not ok then
      local msg = (name:gsub("^%l", string.upper)) .. ": " .. (tostring(err):gsub("^.-:%d+: ", ""))
      log(msg)
      status(msg)
    end
  end
end

local scan = exclusive("scan", function()
  status("Scanning…")
  local r, err = wifi.scan{ hidden = true }
  scanned = true
  if not r then
    log("Scan failed: " .. tostring(err))
    status("Scan failed: " .. tostring(err))
    render_aps()
    refresh_status()
    return
  end
  aps = r
  render_aps()
  refresh_status()
  status(string.format("%d network%s · %s", #r, #r == 1 and "" or "s", os.date("%H:%M")))
end)

local survey = exclusive("survey", function()
  if lacks("survey", "Survey") then return end
  status("Surveying 13 channels (the station pauses)…")
  local r, err = wifi.survey{ dwell = 120 }
  if not r then
    log("Survey: " .. tostring(err))
    status("Survey: " .. tostring(err))
    return
  end
  busy = {}
  local hi, hich = -1, 0
  for _, c in ipairs(r) do
    busy[c.ch] = c.busy
    if c.busy > hi then hi, hich = c.busy, c.ch end
  end
  log(string.format("Survey: busiest channel %d (%d%% airtime)", hich, hi))
  status("Survey done · the line on each bar is airtime")
  if chart then chart:redraw() end
end)

local function base(p) return p:match("[^/]+$") end

local capture = exclusive("capture", function(secs)
  secs = secs or 10
  if lacks("monitor", "Capture") then return end
  local st = wifi.status()
  local ch = st.channel > 0 and st.channel or 6
  fs.mkdir("sd:/captures")
  local path = string.format("sd:/captures/beacons-ch%d-%s.pcap", ch, os.date("%Y%m%d-%H%M%S"))
  local h, err = wifi.monitor{ channel = ch, beacons = true, seconds = secs, file = path }
  if not h then
    log("Capture: " .. tostring(err))
    status("Capture: " .. tostring(err))
    return
  end
  log(string.format("Capturing beacons on channel %d for %d s (Wi-Fi paused)", ch, secs))
  local t = 0
  while h:status().on and t < secs * 1000 + 3000 do
    status(string.format("Capturing on ch %d… %d s left", ch, math.max(0, secs - t // 1000)))
    timer.sleep(250)
    t = t + 250
  end
  local r = h:stop()
  last_capture = path
  log(string.format("Saved %s (%d frames, %d beacons)", base(path), r.frames, r.beacons))
  status(string.format("Saved %d frames (Ctrl+O shows it)", r.frames))
  refresh_status()
end)

local function show_capture()
  if not last_capture then status("No capture yet — press C to capture") return end
  -- Files reveals and selects the file; a Files that only opens folders gets the folder.
  local ok, err = apps.open(last_capture, "com.tab5os.files")
  if not ok and err ~= "cancelled" then ok, err = apps.open(last_capture:match("^(.*)/[^/]*$"), "com.tab5os.files") end
  if not ok and err ~= "cancelled" then status("Files: " .. tostring(err)) end
end

local function toggle_ap()
  if ap_on then
    wifi.ap_stop()
    ap_on = false
    log("SoftAP off")
    status("SoftAP off")
    refresh_status()
    return
  end
  local pass = string.format("tab5-%06d", math.random(0, 999999))
  local r, err = wifi.ap{ ssid = "Tab5-NetTools", pass = pass, sta = true, nat = true }
  if not r then
    log("SoftAP: " .. tostring(err))
    status("SoftAP: " .. tostring(err))
    return
  end
  ap_on, ap_pass = true, pass
  log(string.format("SoftAP Tab5-NetTools on ch %d · password %s · NAT %s", r.channel, pass, r.nat and "on" or "off"))
  status("SoftAP on · password in the log")
  refresh_status()
end

local function toggle_now()
  if now_h then
    now_h:close()
    now_h = nil
    log("ESP-NOW off")
    status("ESP-NOW off")
    refresh_status()
    return
  end
  if lacks("espnow", "ESP-NOW") then return end
  local h, err = wifi.espnow{
    on_receive = function(mac, data, info) log(string.format("%s (%d dBm): %s", mac, info.rssi, data)) end,
    on_sent = function(_, id, ok) if not ok then log("Not delivered: #" .. id) end end,
  }
  if not h then
    log("ESP-NOW: " .. tostring(err))
    status("ESP-NOW: " .. tostring(err))
    return
  end
  now_h = h
  log("ESP-NOW on: type a line to broadcast it")
  status("ESP-NOW on")
  refresh_status()
end

local function say(text)
  if not now_h then
    status("ESP-NOW is off — press E, or type a URL / dns / tcp")
    return
  end
  local id, err = now_h:send("broadcast", text)
  log(id and ("Me: " .. text) or ("Send: " .. tostring(err)))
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
    lines[#lines + 1] = string.format("Country %s · TX %d dBm (max %d) · power save %s",
      st.country or "?", st.tx_dbm or 0, st.max_tx_dbm or 0, ({ [0] = "off", "min", "max" })[st.ps or 0] or "?")
    lines[#lines + 1] = string.format("PHY %s · %d MHz", st.protocols or "?", st.bandwidth or 20)
  end
  if ip then
    lines[#lines + 1] = string.format("IPv4 %s / %s · gateway %s%s", ip.ip or "-", ip.mask or "-", ip.gw or "-",
                                      ip.dhcp and " · DHCP" or " · static")
    local dns2 = (ip.dns2 and ip.dns2 ~= "0.0.0.0") and (", " .. ip.dns2) or ""
    lines[#lines + 1] = "DNS " .. (ip.dns1 or "-") .. dns2
    for _, a in ipairs(ip.ip6 or {}) do lines[#lines + 1] = "IPv6 " .. a end
  end
  if ap_on then
    local ap = wifi.ap_status()
    if ap and ap.on then
      lines[#lines + 1] = string.format("SoftAP %s · ch %d · %s · %d client%s", ap.ssid, ap.channel, ap.ip,
                                        #(ap.clients or {}), #(ap.clients or {}) == 1 and "" or "s")
    end
  end
  if #lines == 0 then lines[1] = "No link information (Wi-Fi is off?)" end
  ui.dialog("Link & IP", table.concat(lines, "\n"), { "OK" })
end

local function inspect_ap(_, i)
  local a = aps[i]
  if not a then return end
  local body = string.format("BSSID %s\nSignal %d dBm · channel %d%s · %d MHz\nSecurity %s · PHY %s · country %s%s",
    a.bssid or "?", a.rssi, a.channel, a.second == "above" and "+" or a.second == "below" and "−" or "",
    a.bandwidth or 20, a.auth == "open" and "Open" or (a.auth or "?"), a.phy or "?",
    (a.country and a.country ~= "") and a.country or "-", a.wps and " · WPS" or "")
  ui.dialog(a.hidden and "Hidden network" or a.ssid, body, { "OK" })
end

local function run_net_cmd(text)
  local net = require "tb.net"
  local http = require "tb.http"
  local t0 = timer.now()
  if text == "portal" then
    status("Checking for a captive portal…")
    local r, err = http.get("http://connectivitycheck.gstatic.com/generate_204",
                            { follow_redirects = false, timeout_ms = 5000 })
    if not r then log("Portal check failed: " .. tostring(err))
    elseif r.status == 204 then log(string.format("Online, no captive portal (204 in %d ms)", timer.now() - t0))
    else log(string.format("Captive portal? HTTP %d %s", r.status, r.headers["location"] or "")) end
    status("")
    return true
  elseif text:match("^https?://") then
    status("GET " .. text .. " …")
    local r, err = http.get(text, { timeout_ms = 8000 })
    if not r then log("GET " .. text .. ": " .. tostring(err))
    else log(string.format("GET %s: HTTP %d · %d B · %d ms", text, r.status, #r.body, timer.now() - t0)) end
    status("")
    return true
  elseif text:match("^dns%s+") then
    local host = text:match("^dns%s+(%S+)")
    local ip, err = net.resolve(host)
    log(ip and string.format("DNS %s → %s (%d ms)", host, ip, timer.now() - t0) or ("DNS " .. host .. ": " .. tostring(err)))
    return true
  elseif text:match("^tcp%s+") then
    local host, port = text:match("^tcp%s+([^:%s]+):(%d+)")
    if not host then status("Usage: tcp host:port") return true end
    local sock, err = net.tcp_connect(host, tonumber(port), { timeout_ms = 4000 })
    if sock then
      log(string.format("TCP %s:%s open (%d ms)", host, port, timer.now() - t0))
      sock:close()
    else
      log(string.format("TCP %s:%s: %s", host, port, tostring(err)))
    end
    return true
  end
  return false
end

local function portal() run_net_cmd("portal") end

-- Two views: the networks (chart + list) and the console (actions, field, log).
-- Wide: side by side. Compact: one at a time (Ctrl+L switches).
local view = "net"
local split, built = nil, {}
local layout

local function build_net(col)
  if compact then
    col:row{
      ui.button{ "Scan", hint = "S", on_press = function() scan() end },
      ui.button{ "Console", hint = "Ctrl+L", on_press = function() view = "console" layout() end },
    }
  end
  col:label{ s.bind.conn, wrap = true }
  col:label{ s.bind.info, style = "small", wrap = true }
  chart = col:canvas{ id = "chart", height = compact and 26 or 30, on_draw = draw_chart }
  return col:list{ id = "aps", grow = 1, items = s.bind.aps, on_activate = inspect_ap }
end

local function build_console(col)
  local row = col:row{}
  if compact then
    row:button{ "Networks", hint = "Ctrl+L", on_press = function() view = "net" layout() end }
  else
    row:button{ "Scan", hint = "S", on_press = function() scan() end }
  end
  row:button{ "Capture", hint = "C", on_press = function() capture(10) end }
  if not compact then row:button{ "Link & IP", hint = "I", on_press = show_link_ip } end
  col:label{ s.bind.modes, style = "small", wrap = true }
  local f = col:field{ id = "cmd", placeholder = compact and "Message, URL, dns or tcp…"
                         or "ESP-NOW message, or http://…, dns host, tcp host:port, portal",
    on_submit = function(w, text)
      if text ~= "" then
        w:set_text("")
        if not run_net_cmd(text) then say(text) end
      end
    end }
  col:list{ grow = 1, items = s.bind.log, empty = LOG_EMPTY, on_activate = function(_, _, item)
    if item and item ~= LOG_EMPTY then ui.dialog("Log", item, { "OK" }) end
  end }
  return f
end

function layout()
  for _, w in ipairs(built) do w:delete() end
  built = {}
  split.left:hide(compact)
  local focus
  if compact then
    local col = split.right:column{ grow = 1 }
    built[1] = col
    if view == "net" then focus = build_net(col) else chart = nil; focus = build_console(col) end
    col:label{ s.bind.status, style = "small" }
  else
    local l = split.left:column{ grow = 1 }
    local r = split.right:column{ grow = 1 }
    built[1], built[2] = l, r
    focus = build_net(l)
    build_console(r)
    r:label{ s.bind.status, style = "small" }
  end
  render_aps()
  focus:focus()
end

local win = ui.window{
  title = "Network Tools",
  on_resize = function(_, w)
    local c = w > 0 and w < 960            -- two views side by side need ~480 px each
    if c == compact then return end
    compact = c
    layout()
  end,
  ui.split{ id = "split", ratio = 0.5 },
}
split = win:find("split")

local function cmd(id, title, keys, fn) win:command{ id = id, title = title, keys = keys, fn = fn } end
cmd("scan", "Scan for networks", "S", function() scan() end)
cmd("survey", "Survey airtime per channel", "V", function() survey() end)
cmd("capture", "Capture 10 s of beacons", "C", function() capture(10) end)
cmd("linkip", "Link & IP details", "I", show_link_ip)
cmd("softap", "SoftAP on / off", "A", toggle_ap)
cmd("espnow", "ESP-NOW on / off", "E", toggle_now)
cmd("portal", "Check for a captive portal", "P", portal)
cmd("files", "Show capture in Files", "Ctrl+O", show_capture)
cmd("clear", "Clear log", "Ctrl+K", function() log_items = {} s.log = {} end)
cmd("view", "Switch networks / console", "Ctrl+L", function()
  if compact then
    view = view == "net" and "console" or "net"
    layout()
  else
    local f = win:find(view == "net" and "cmd" or "aps")
    view = view == "net" and "console" or "net"
    if f then f:focus() end
  end
end)

function on_command(id)
  if id == "selfcheck" then
    while working do timer.sleep(100) end      -- the start-up scan
    working = "the self-check"
    local ok, e = pcall(selfcheck)
    if not ok then print(string.format("SELFCHECK %s DONE FAIL %s", ID, tostring(e))) end
    working = nil
    refresh_status()
    render_aps()
  elseif id == "scan" then scan()
  elseif id == "capture" then capture(10) end
end

-- Status refresh: every 3 s while on screen, nothing while frozen.
local tick
local function start_tick()
  if not tick then tick = timer.every(3000, refresh_status) end
end
function on_suspend()
  if tick then timer.cancel(tick) tick = nil end
end
function on_resume()
  refresh_status()
  start_tick()
end

s.log = {}
layout()
refresh_status()
start_tick()
timer.after(0, function() scan() end)
