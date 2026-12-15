module("luci.controller.vpn", package.seeall)

require("luci.model.uci")

-- ---------------------------------------------------------------------------
-- Operation lock (UI-level mutex for write endpoints).
--
-- Single global busy flag at /tmp/freewrt-luci-busy (tmpfs — auto-clears on
-- reboot, deadlock-proof). Each write API (api_provider_save,
-- api_set_split_tunnel, ...) acquires before touching shared state and
-- releases at end. If a freshly-acquired flag is observed
-- (mtime < OP_LOCK_TIMEOUT seconds old) the second caller gets HTTP 423
-- with a structured "operation in progress" payload — frontend disables
-- buttons accordingly.
--
-- Stale recovery: mtime-based timeout is the primary backstop (LuCI Lua
-- crash mid-op would never get to release_op_lock, but the next call sees
-- mtime > timeout and proceeds). Defensive cleanup also runs in
-- /etc/init.d/freewrt-vpn start_service+stop_service so a manual
-- `freewrt-vpn restart` always resets the flag.
--
-- The freewrt-vpn-routing script has its own /tmp/freewrt-routing.lock with
-- equivalent stale-recovery; these two locks layer (LuCI mutex above
-- routing-script mutex) because LuCI may also restart the entire stack
-- which involves more than just routing.
-- ---------------------------------------------------------------------------
local OP_LOCK_FILE = "/tmp/freewrt-luci-busy"
-- 60 s is shorter than one restart actually takes (start_service waits up
-- to 60 s for DNS plus 30 s for tun0). A double click would make the second
-- click see the lock as "stale", let two restarts fight, and kill the tunnel
-- that just came up. 180 s covers the worst case with room to spare.
local OP_LOCK_TIMEOUT = 180  -- seconds

local function acquire_op_lock(op_name)
    local nixio = require("nixio")
    local sb = nixio.fs.stat(OP_LOCK_FILE)
    if sb and (os.time() - sb.mtime < OP_LOCK_TIMEOUT) then
        local cur = (nixio.fs.readfile(OP_LOCK_FILE) or ""):gsub("%s+$", "")
        return false, cur
    end
    nixio.fs.writefile(OP_LOCK_FILE, op_name)
    return true
end

local function release_op_lock()
    local nixio = require("nixio")
    nixio.fs.remove(OP_LOCK_FILE)
end

-- ---------------------------------------------------------------------------
-- The single test for "is the tunnel up": in mesh mode the status follows
-- the mesh heartbeat, not OpenVPN. Every place in the UI that needs this
-- test uses this one function; copies drift apart.
--
-- When the exit mode (/var/run/freewrt-rmesh/exit-mode) is mesh -- from
-- auto_region, OpenVPN failing over to the mesh, or a selected residential
-- exit -- read the two heartbeat files:
--   hb.req  this router's mesh state {"mesh_up":1,"peers":N}. mesh_up means
--           that many exit-directory peers answer over the mesh (the
--           easytier process merely running does not count).
--   hb.out  the provider reply {"status":"ok"|"expired"}. It is removed
--           before each round, so an unreachable provider leaves it absent,
--           not stale: a missing file is not an expired account.
-- Freshness: the heartbeat runs every 5 minutes; hb.req older than 15
-- minutes (3 rounds) means the freewrt-rmesh loop is not running, and a
-- frozen file must count as disconnected, not online.
local MESH_HB_MAX_AGE = 900

-- Must require("nixio.fs"), not just require("nixio"): readfile/writefile
-- live in the nixio.fs submodule (stat is in the C core, so with only nixio,
-- stat works but readfile is nil). The status path does not call
-- acquire_op_lock first, so nothing else has loaded nixio.fs for it.
local function exit_mode()
    local fs = require("nixio.fs")
    return ((fs.readfile("/var/run/freewrt-rmesh/exit-mode") or ""):gsub("%s+$", ""))
end

local function tunnel_connected()
    local fs = require("nixio.fs")
    local util = require("luci.util")
    if exit_mode() == "mesh" then
        local sb = fs.stat("/var/run/freewrt-rmesh/hb.req")
        if not sb or (os.time() - sb.mtime) > MESH_HB_MAX_AGE then return false end
        local mesh_up = ((fs.readfile("/var/run/freewrt-rmesh/hb.req") or "")
                         :match('"mesh_up"%s*:%s*1')) ~= nil
        local expired = ((fs.readfile("/var/run/freewrt-rmesh/hb.out") or "")
                         :match('"status"%s*:%s*"expired"')) ~= nil
        return mesh_up and not expired
    end
    -- OpenVPN mode: process running plus tun0 has an address. procd only
    -- reports instances it manages, so check the real state.
    return util.exec("pgrep openvpn 2>/dev/null") ~= "" and
        util.exec("ip -4 addr show tun0 2>/dev/null"):find("inet ", 1, true) ~= nil
end

local function reject_busy(http, json, current_op)
    http.status(423, "Locked")
    http.prepare_content("application/json")
    http.write(json.encode({
        success = false,
        busy = true,
        current_op = current_op,
        message = "Another operation in progress: " .. current_op
    }))
end

-- ---------------------------------------------------------------------------
-- Provider (docs/provider.md). The core does not know who runs the VPN
-- servers; LuCI shows the configured provider and, for the built-in
-- `manual` provider, the upload form. Everything provider-specific goes
-- through `freewrt-provider <function>`; that helper ships with the tunnel
-- core, so every call here must tolerate it being missing or failing —
-- the page then simply shows less, never an error.
-- ---------------------------------------------------------------------------
local MANUAL_OVPN = "/etc/freewrt/manual.ovpn"
local MANUAL_AUTH = "/etc/freewrt/manual.auth"

local function current_provider()
    local name = luci.model.uci:get("freewrt", "main", "provider") or ""
    name = name:gsub("%s+", "")
    if name == "" then name = "manual" end
    return name
end

local function file_present(path)
    local fs = require("nixio.fs")
    local sb = fs.stat(path)
    return sb ~= nil and (sb.size or 0) > 0
end

local function provider_ready(provider)
    -- Manual without the core helper yet: a saved .ovpn is enough to try.
    if provider == "manual" and file_present(MANUAL_OVPN) then
        return true
    end
    local rc = os.execute("freewrt-provider provider_ready >/dev/null 2>&1")
    return rc == 0 or rc == true
end

-- Optional provider_status JSON; only keys the page knows how to label are
-- passed through, everything else (and any failure) is dropped silently.
local PROVIDER_STATUS_KEYS = { "user", "expires", "plan" }
local function provider_status()
    local util = require("luci.util")
    local json = require("cjson")
    local out = util.exec("freewrt-provider provider_status 2>/dev/null")
    if not out or out == "" then return nil end
    local ok, data = pcall(json.decode, out)
    if not ok or type(data) ~= "table" then return nil end
    local status = {}
    for _, key in ipairs(PROVIDER_STATUS_KEYS) do
        if data[key] ~= nil and data[key] ~= "" then
            status[key] = tostring(data[key])
        end
    end
    if next(status) == nil then return nil end
    return status
end

local function manual_username()
    local f = io.open(MANUAL_AUTH, "r")
    if not f then return "" end
    local line = f:read("*l") or ""
    f:close()
    return line
end

-- The page pre-fills the username but never the password, so a blank
-- password field on save means "keep the saved one", not "clear it".
local function manual_password()
    local f = io.open(MANUAL_AUTH, "r")
    if not f then return "" end
    f:read("*l")
    local line = f:read("*l") or ""
    f:close()
    return line
end

local function mesh_settings()
    local uci = luci.model.uci
    local peers = uci:get("freewrt", "mesh", "peers")
    if type(peers) == "string" then peers = { peers } end
    return {
        enabled = (uci:get("freewrt", "mesh", "enabled") == "1"),
        network_name = uci:get("freewrt", "mesh", "network_name") or "",
        secret = uci:get("freewrt", "mesh", "secret") or "",
        peers = peers or {},
        ipv4 = uci:get("freewrt", "mesh", "ipv4") or "",
        exit = (uci:get("freewrt", "mesh", "exit") == "1")
    }
end

-- Stock OpenWrt ships with no root password; first boot no longer sets one
-- either, so the page prompts until the user sets their own.
local function root_password_set()
    local f = io.open("/etc/shadow", "r")
    if not f then return true end
    for line in f:lines() do
        local field = line:match("^root:([^:]*):")
        if field ~= nil then
            f:close()
            return field ~= "" and field ~= "!" and field ~= "*"
        end
    end
    f:close()
    return true
end

-- The first-boot Wi-Fi key is random per device; show it on this
-- admin-only page so the owner can read it after logging in over Ethernet.
local function wifi_key()
    local key = ""
    luci.model.uci:foreach("wireless", "wifi-iface", function(s)
        if key == "" and s.key then key = s.key end
    end)
    return key
end

-- Load i18n from external files (shared with settings.htm)
local i18n_dir = "/usr/lib/lua/luci/view/vpn/i18n/"
local function load_i18n(code)
    local ok, data = pcall(dofile, i18n_dir .. code .. ".lua")
    if ok and data then return data end
    return nil
end

local i18n = setmetatable({}, {
    __index = function(t, lang)
        local data = load_i18n(lang)
        if data then rawset(t, lang, data) end
        return data
    end})
-- English is the fallback; it ships in the firmware next to the selected
-- language, so this table only covers a broken install.
i18n["en"] = load_i18n("en") or {
    vpn = "VPN",
    vpn_settings = "VPN Settings",
    provider = "Provider",
    provider_current = "Current provider",
    provider_manual = "Manual (your own .ovpn file)",
    provider_not_ready = "Not configured yet",
    root_password_warning = "No root password is set. Set one now.",
    root_password_set = "Set root password"
}

-- Country names/flags for the location-detection row only.
local countries = {
    {code = "cn", name = "China", flag = "🇨🇳"},
    {code = "jp", name = "Japan", flag = "🇯🇵"},
    {code = "us", name = "United States", flag = "🇺🇸"},
    {code = "kr", name = "South Korea", flag = "🇰🇷"},
    {code = "hk", name = "Hong Kong", flag = "🇭🇰"},
    {code = "tw", name = "Taiwan", flag = "🇹🇼"},
    {code = "sg", name = "Singapore", flag = "🇸🇬"},
    {code = "my", name = "Malaysia", flag = "🇲🇾"},
    {code = "th", name = "Thailand", flag = "🇹🇭"},
    {code = "vn", name = "Vietnam", flag = "🇻🇳"},
    {code = "id", name = "Indonesia", flag = "🇮🇩"},
    {code = "ph", name = "Philippines", flag = "🇵🇭"},
    {code = "in", name = "India", flag = "🇮🇳"},
    {code = "pk", name = "Pakistan", flag = "🇵🇰"},
    {code = "bd", name = "Bangladesh", flag = "🇧🇩"},
    {code = "ae", name = "UAE", flag = "🇦🇪"},
    {code = "sa", name = "Saudi Arabia", flag = "🇸🇦"},
    {code = "tr", name = "Turkey", flag = "🇹🇷"},
    {code = "ru", name = "Russia", flag = "🇷🇺"},
    {code = "de", name = "Germany", flag = "🇩🇪"},
    {code = "gb", name = "United Kingdom", flag = "🇬🇧"},
    {code = "fr", name = "France", flag = "🇫🇷"},
    {code = "nl", name = "Netherlands", flag = "🇳🇱"},
    {code = "au", name = "Australia", flag = "🇦🇺"},
    {code = "ca", name = "Canada", flag = "🇨🇦"},
    {code = "br", name = "Brazil", flag = "🇧🇷"}
}

function get_lang()
    local uci = require("luci.model.uci").cursor()
    local lang = uci:get("luci", "main", "lang") or "auto"
    lang = lang:gsub("%s+", "")

    if lang == "" or lang == "auto" then
        local accept = luci.http.getenv("HTTP_ACCEPT_LANGUAGE") or ""
        local primary = accept:match("^([^,;]+)")
        if primary then
            primary = primary:gsub("%s+", ""):lower()
            local browser_map = {
                zh = "zh-CN", ["zh-cn"] = "zh-CN", ["zh-hans"] = "zh-CN",
                ["zh-tw"] = "zh-TW", ["zh-hk"] = "zh-TW", ["zh-hant"] = "zh-TW",
                ja = "ja", ko = "ko", de = "de", fr = "fr", es = "es",
                pt = "pt", ru = "ru", ar = "ar", fa = "fa", hi = "hi",
                id = "id", th = "th", tr = "tr", vi = "vi"
            }
            local short = primary:match("^(%a+%-?%a*)")
            lang = browser_map[short] or browser_map[short:match("^(%a+)")] or "en"
        else
            lang = "en"
        end
    end

    local lang_map = {
        zh_Hans = "zh-CN", zh_Hant = "zh-TW",
        ["zh-cn"] = "zh-CN", ["zh-tw"] = "zh-TW",
        zh_cn = "zh-CN", zh_tw = "zh-TW",
        pt_br = "pt", pt_BR = "pt"
    }
    return lang_map[lang] or lang
end

function get_country_name(code)
    for _, c in ipairs(countries) do
        if c.code == code then
            return c.name
        end
    end
    return code
end

function get_country_flag(code)
    for _, c in ipairs(countries) do
        if c.code == code then
            return c.flag
        end
    end
    return ""
end

function index()
    local lang = get_lang and get_lang() or "en"
    local i = i18n[lang] or i18n["en"]
    entry({"admin", "services", "vpn"}, alias("admin", "services", "vpn", "settings"), i.vpn or "VPN", 50)
    entry({"admin", "services", "vpn", "settings"}, template("vpn/settings"), i.vpn_settings or "VPN Settings", 10)
    entry({"admin", "services", "vpn", "api"}, call("api_get_vpn_status"), nil, 20)
    entry({"admin", "services", "vpn", "api_connect"}, call("api_connect"), nil, 21)
    entry({"admin", "services", "vpn", "api_set_split"}, call("api_set_split_tunnel"), nil, 22)
    entry({"admin", "services", "vpn", "api_detect"}, call("api_auto_detect"), nil, 23)
    entry({"admin", "services", "vpn", "api_update_ips"}, call("api_update_ips"), nil, 24)
    entry({"admin", "services", "vpn", "api_provider_save"}, call("api_provider_save"), nil, 25)
    entry({"admin", "services", "vpn", "api_provider_remove"}, call("api_provider_remove"), nil, 26)
    entry({"admin", "services", "vpn", "api_set_auto_region"}, call("api_set_auto_region"), nil, 36)
    entry({"admin", "services", "vpn", "api_video_status"},  call("api_video_status"),  nil, 31)
    entry({"admin", "services", "vpn", "api_video_refresh"}, call("api_video_refresh"), nil, 32)
    entry({"admin", "services", "vpn", "api_video_toggle"},  call("api_video_toggle"),  nil, 33)
    entry({"admin", "services", "vpn", "api_video_add"},     call("api_video_add"),     nil, 34)
    entry({"admin", "services", "vpn", "api_video_remove"},  call("api_video_remove"),  nil, 35)
    entry({"admin", "services", "vpn", "api_set_gfw_only"},  call("api_set_gfw_only"),  nil, 37)
end

function api_get_vpn_status()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local current_country = util.exec("/usr/sbin/freewrt-country-ips get-country 2>/dev/null"):gsub("%s+", "")
    local ip_count = util.exec("/usr/sbin/freewrt-country-ips count " .. current_country .. " 2>/dev/null"):gsub("%s+", "")
    local split_enabled = luci.model.uci:get("freewrt", "vpn", "split_tunnel") or "1"
    local split_mode = luci.model.uci:get("freewrt", "vpn", "split_mode") or "forward"
    -- Tunnel state comes only from tunnel_connected() (see the comment at
    -- the top of this file). Do not write a second copy here.
    local vpn_connected = tunnel_connected()
    local provider = current_provider()

    local detect_info = util.exec("/usr/sbin/freewrt-detect info 2>/dev/null")
    local detected = false
    local detected_ip = ""
    local detected_country = ""
    local detect_time = ""

    if detect_info and detect_info ~= "" then
        detected_ip = string.match(detect_info, '"ip":%s*"([^"]*)"') or ""
        detected_country = string.match(detect_info, '"country":%s*"([^"]*)"') or ""
        detect_time = string.match(detect_info, '"detect_time":%s*"([^"]*)"') or ""
        detected = string.match(detect_info, '"detected":%s*true') ~= nil
    end

    if detected_country == "" then
        detected_country = current_country
    end

    -- Current exit from freewrt-exitsel (nil when none; UI hides the row)
    local function readf(f) local h = io.open(f, "r"); if not h then return "" end; local v = (h:read("*l") or ""):gsub("%s+$", ""); h:close(); return v end
    local exit_current = nil
    local ex_mode = readf("/var/run/freewrt-rmesh/exit-mode")
    local ex_server = readf("/var/run/freewrt-rmesh/ovpn-server")
    local ex_first = (readf("/var/run/freewrt-rmesh/exit-nodes"):match("^(%S+)")) or ""
    if ex_mode == "mesh" and ex_first ~= "" then
        exit_current = { via = "mesh", target = ex_first, server = ex_server }
    elseif ex_server ~= "" then
        exit_current = { via = "openvpn", target = ex_server }
    end

    local status = {
        exit_current = exit_current,
        vpn_connected = vpn_connected,
        provider = provider,
        provider_ready = provider_ready(provider),
        provider_status = provider_status(),
        manual_config_present = file_present(MANUAL_OVPN),
        manual_username = manual_username(),
        mesh = mesh_settings(),
        root_password_set = root_password_set(),
        wifi_key = wifi_key(),
        split_tunnel = (split_enabled == "1"),
        split_mode = split_mode,
        gfw_only = ((luci.model.uci:get("freewrt", "vpn", "gfw_only") or "1") == "1"),
        current_country = current_country,
        current_country_name = get_country_name(current_country),
        current_country_flag = get_country_flag(current_country),
        ip_count = tonumber(ip_count) or 0,
        detected = detected,
        detected_ip = detected_ip,
        detected_country = detected_country,
        detected_country_name = get_country_name(detected_country),
        detected_country_flag = get_country_flag(detected_country),
        detect_time = detect_time,
        translations = i18n[get_lang()] or i18n["en"]
    }

    http.prepare_content("application/json")
    http.write(json.encode(status))
end

-- Save the manual provider's settings: an uploaded .ovpn (optional when one
-- is already saved), an optional username/password pair, and the mesh
-- settings from freewrt.mesh.*. Secrets land in /etc/freewrt/ mode 600 and
-- are never logged. Afterwards the tunnel restarts so the new config is
-- what actually runs.
function api_provider_save()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")
    local fs = require("nixio.fs")

    local upload = { data = "", filename = "" }
    http.setfilehandler(function(meta, chunk, eof)
        if meta and meta.name == "ovpn_file" then
            if meta.file then upload.filename = meta.file end
            if chunk then upload.data = upload.data .. chunk end
        end
    end)

    local ok_lock, cur_op = acquire_op_lock("provider_save")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local function fail(message)
        release_op_lock()
        http.prepare_content("application/json")
        http.write(json.encode({ success = false, message = message }))
    end

    if current_provider() ~= "manual" then
        fail("not the manual provider")
        return
    end

    -- Reading any form value runs the file handler for the upload part.
    local username = http.formvalue("manual_username") or ""
    local password = http.formvalue("manual_password") or ""
    local mesh_enabled = http.formvalue("mesh_enabled") == "1"
    local mesh_exit = http.formvalue("mesh_exit") == "1"

    fs.mkdir("/etc/freewrt")

    if upload.data ~= "" then
        -- A real .ovpn is a text config with a remote line; refuse anything
        -- else so a wrong file does not silently replace a working config.
        if not upload.data:match("\n%s*remote%s") and not upload.data:match("^%s*remote%s") then
            fail("not an OpenVPN config")
            return
        end
        if not fs.writefile(MANUAL_OVPN, upload.data) then
            fail("could not write config")
            return
        end
        os.execute("chmod 600 " .. MANUAL_OVPN)
    end

    if password == "" and http.formvalue("manual_auth_clear") ~= "1" then
        password = manual_password()
    end
    if username ~= "" or password ~= "" then
        if not fs.writefile(MANUAL_AUTH, username .. "\n" .. password .. "\n") then
            fail("could not write credentials")
            return
        end
        os.execute("chmod 600 " .. MANUAL_AUTH)
    elseif http.formvalue("manual_auth_clear") == "1" then
        fs.remove(MANUAL_AUTH)
    end

    local uci = luci.model.uci
    if not uci:get("freewrt", "mesh") then
        uci:set("freewrt", "mesh", "mesh")
    end
    uci:set("freewrt", "mesh", "enabled", mesh_enabled and "1" or "0")
    uci:set("freewrt", "mesh", "network_name", http.formvalue("mesh_network_name") or "")
    uci:set("freewrt", "mesh", "secret", http.formvalue("mesh_secret") or "")
    local peers = {}
    for line in (http.formvalue("mesh_peers") or ""):gmatch("[^\r\n]+") do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" then peers[#peers + 1] = line end
    end
    if #peers > 0 then
        uci:set("freewrt", "mesh", "peers", peers)
    else
        uci:delete("freewrt", "mesh", "peers")
    end
    uci:set("freewrt", "mesh", "ipv4", http.formvalue("mesh_ipv4") or "")
    uci:set("freewrt", "mesh", "exit", mesh_exit and "1" or "0")
    uci:save("freewrt")
    uci:commit("freewrt")

    -- Restart in the background: a full stack restart can outlast uhttpd's
    -- network_timeout, and the op lock must cover the real operation, so
    -- the background command deletes it when done (same pattern as
    -- api_set_auto_region). Only restart when there is something to run.
    local driven = false
    if file_present(MANUAL_OVPN) then
        -- A new config must not inherit the previous exit selection:
        -- clear exitsel's state so the restart connects with what the
        -- user just saved (same rule the old region switch followed).
        os.remove("/var/run/freewrt-rmesh/ovpn-server")
        os.remove("/var/run/freewrt-rmesh/region")
        util.exec("(/etc/init.d/freewrt-vpn restart; rm -f " .. OP_LOCK_FILE .. ") >/dev/null 2>&1 &")
        driven = true
    end
    if not driven then release_op_lock() end

    http.prepare_content("application/json")
    http.write(json.encode({
        success = true,
        provider_ready = provider_ready("manual"),
        manual_config_present = file_present(MANUAL_OVPN)
    }))
end

-- Forget the manual provider's saved config and credentials, and stop the
-- tunnel that was using them.
function api_provider_remove()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")
    local fs = require("nixio.fs")

    local ok_lock, cur_op = acquire_op_lock("provider_save")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    if current_provider() == "manual" then
        fs.remove(MANUAL_OVPN)
        fs.remove(MANUAL_AUTH)
        util.exec("/etc/init.d/freewrt-vpn stop >/dev/null 2>&1")
    else
        -- Optional provider function; missing helper/function is fine.
        util.exec("freewrt-provider provider_logout >/dev/null 2>&1")
    end

    release_op_lock()
    http.prepare_content("application/json")
    http.write(json.encode({ success = true, manual_config_present = false }))
end

function api_connect()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local action = luci.http.formvalue("action") or "connect"
    local result = {success = false, message = ""}

    if action == "connect" then
        util.exec("/etc/init.d/freewrt-vpn start 2>&1")
        result.success = util.exec("ip link show tun0 2>/dev/null"):find("tun0") ~= nil
    elseif action == "disconnect" then
        util.exec("/etc/init.d/freewrt-vpn stop 2>&1")
        result.success = true
    end

    http.prepare_content("application/json")
    http.write(json.encode(result))
end

-- "Auto-select fastest exit" switch (uci freewrt.vpn.auto_region, off by
-- default). freewrt-exitsel reads it every 60 s and re-selects at once when
-- it flips; no tunnel restart needed. Providers without provider_regions
-- (manual) make exitsel a no-op, so the switch is inert there.
function api_set_auto_region()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local ok_lock, cur_op = acquire_op_lock("set_auto_region")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local on = (luci.http.formvalue("on") == "1") and "1" or "0"
    luci.model.uci:set("freewrt", "vpn", "auto_region", on)
    luci.model.uci:save("freewrt")
    luci.model.uci:commit("freewrt")

    -- Run this round's exitsel tick here instead of returning after the uci
    -- write: otherwise the change takes up to a minute to show, the busy
    -- overlay vanishes at once, and double clicks get through.
    --
    -- Same entry point the freewrt-rmesh loop calls (`freewrt-exitsel tick`),
    -- no new mechanism. The op lock is held throughout, so the overlay stays
    -- until the switch finishes and extra clicks get 423 busy.
    --
    -- Run it in the background and never cut it off with `timeout`: the
    -- auto=1 round stops OpenVPN, sleeps, restarts easytier, then installs
    -- mesh egress and routing; killing it midway leaves the LAN on plain WAN.
    --
    -- The lock is not released here; the background job removes it when done.
    -- One round takes ~35 s, longer than uhttpd's network_timeout (30 s), so
    -- one request cannot cover it. If the background job dies, the 180 s
    -- stale-lock check (OP_LOCK_TIMEOUT) is the backstop. The foreground
    -- only waits until the result is visible (20 s cap, inside
    -- network_timeout); the tick finishes on its own either way and the
    -- next loadStatus() shows the real state.
    util.exec("(/usr/sbin/freewrt-exitsel tick; rm -f " .. OP_LOCK_FILE .. ") >/dev/null 2>&1 &")
    local nixio = require("nixio")
    local fs = require("nixio.fs")
    local want = (on == "1") and "mesh" or "ovpn"
    local applied = false
    for _ = 1, 40 do   -- 40 x 500ms = 20 s
        if ((fs.readfile("/var/run/freewrt-rmesh/exit-mode") or ""):gsub("%s+$", "")) == want then
            applied = true
            break
        end
        nixio.nanosleep(0, 500000000)
    end

    http.prepare_content("application/json")
    -- applied=false is not a failure: with the mesh not running, the tick
    -- falls back to the chosen region and never switches; or it may simply
    -- not have finished yet (it continues in the background).
    http.write(json.encode({success = true, on = on, applied = applied}))
end

function api_set_split_tunnel()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local ok_lock, cur_op = acquire_op_lock("set_split_tunnel")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local mode = luci.http.formvalue("mode") or "off"
    local result = {success = false}

    if mode == "off" then
        luci.model.uci:set("freewrt", "vpn", "split_tunnel", "0")
    else
        luci.model.uci:set("freewrt", "vpn", "split_tunnel", "1")
        luci.model.uci:set("freewrt", "vpn", "split_mode", mode)
    end
    luci.model.uci:save("freewrt")
    luci.model.uci:commit("freewrt")

    -- Only apply routing changes if VPN is connected (tun0 is ground truth)
    -- Mesh egress (freewrt-egress mesh) has no tun0; the fallback route is
    -- on et-mesh. That still counts as running, or turning split off in mesh
    -- mode would do nothing.
    local vpn_running = util.exec("ip link show tun0 2>/dev/null"):find("tun0") and "1" or "0"
    if vpn_running == "0" and (util.exec("cat /var/run/freewrt-rmesh/exit-mode 2>/dev/null") or ""):match("^mesh") then
        vpn_running = "1"
    end
    if vpn_running == "1" then
        if mode == "off" then
            util.exec("/usr/sbin/freewrt-vpn-routing disable 2>&1")
        else
            util.exec("/usr/sbin/freewrt-vpn-routing reload 2>&1")
        end
    end

    result.success = true
    result.mode = mode

    release_op_lock()
    http.prepare_content("application/json")
    http.write(json.encode(result))
end

-- Blocked-sites-only switch (freewrt.vpn.gfw_only): on = only blocked sites
-- go through the VPN outbound; off = domestic direct, the rest via VPN.
-- Reload the routing rules first, then let freewrt-vpn dnsfix rewrite the
-- DNS config: the nftset= lines must point at sets that already exist in
-- the live rules, or dnsmasq will not start.
function api_set_gfw_only()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local ok_lock, cur_op = acquire_op_lock("set_gfw_only")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local on = (luci.http.formvalue("on") == "1") and "1" or "0"
    luci.model.uci:set("freewrt", "vpn", "gfw_only", on)
    luci.model.uci:save("freewrt")
    luci.model.uci:commit("freewrt")

    local vpn_running = util.exec("ip link show tun0 2>/dev/null"):find("tun0") and "1" or "0"
    if vpn_running == "0" and (util.exec("cat /var/run/freewrt-rmesh/exit-mode 2>/dev/null") or ""):match("^mesh") then
        vpn_running = "1"
    end
    if vpn_running == "1" and (luci.model.uci:get("freewrt", "vpn", "split_tunnel") or "1") == "1" then
        util.exec("/usr/sbin/freewrt-vpn-routing reload 2>&1")
        util.exec("/etc/init.d/freewrt-vpn dnsfix 2>&1")
    end

    release_op_lock()
    http.prepare_content("application/json")
    http.write(json.encode({success = true, gfw_only = (on == "1")}))
end

function api_auto_detect()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local output = util.exec("/usr/sbin/freewrt-detect auto 2>&1")

    local success = string.match(output, '"success":%s*true') ~= nil
    local detected_ip = string.match(output, '"ip":%s*"([^"]*)"') or ""
    local country_code = string.match(output, '"country_code":%s*"([^"]*)"') or ""
    local country = string.match(output, '"country":%s*"([^"]*)"') or ""
    local ip_count = tonumber(string.match(output, '"ip_count":%s*([0-9]+)')) or 0

    local result = {
        success = success,
        detected_ip = detected_ip,
        country_code = country_code,
        country = country,
        country_name = get_country_name(country),
        country_flag = get_country_flag(country),
        ip_count = ip_count,
        message = success and "Detection successful" or "Detection failed"
    }

    if success then
        util.exec("/usr/sbin/freewrt-vpn-routing reload 2>&1")
    end

    http.prepare_content("application/json")
    http.write(json.encode(result))
end

function api_update_ips()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local country = util.exec("/usr/sbin/freewrt-country-ips get-country 2>/dev/null"):gsub("%s+", "")
    local output = util.exec("/usr/sbin/freewrt-country-ips update " .. country .. " 2>&1")
    local ip_count = util.exec("/usr/sbin/freewrt-country-ips count " .. country .. " 2>/dev/null"):gsub("%s+", "")

    local result = {
        success = true,
        country = country,
        country_name = get_country_name(country),
        country_flag = get_country_flag(country),
        ip_count = tonumber(ip_count) or 0,
        message = output
    }

    http.prepare_content("application/json")
    http.write(json.encode(result))
end

-- =========================================================================
-- video_direct RPC actions (Phase 4)
-- =========================================================================

function api_video_status()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local enabled = luci.model.uci:get("freewrt", "vpn", "video_direct") or "1"
    local mode = luci.model.uci:get("freewrt", "vpn", "split_mode") or "forward"
    local last = luci.model.uci:get("freewrt", "vpn", "video_last_refresh") or ""

    -- NOTE: wrap gsub in parens to discard its 2nd return value (replacement
    -- count) which Lua would otherwise pass to tonumber as a base argument.
    -- Use the script's own parse-list subcommand for accurate comment/blank filtering
    -- (busybox grep's BRE does not handle \| reliably).
    local remote_count = tonumber(
        (util.exec("/usr/sbin/freewrt-video-domains parse-list /etc/freewrt/video-domains.remote 2>/dev/null | wc -l"):gsub("%s+", ""))
    ) or 0

    local local_list = {}
    local f = io.open("/etc/freewrt/video-domains.local", "r")
    if f then
        for line in f:lines() do
            local t = line:gsub("^%s+", ""):gsub("%s+$", "")
            if t ~= "" and not t:match("^#") then
                table.insert(local_list, t)
                if #local_list >= 200 then break end
            end
        end
        f:close()
    end

    -- nft list set prints "elements = { ip1, ip2, ... }" and the block may span
    -- multiple lines. Old awk only read the first line — drastically undercounted
    -- or returned 0 whenever the IPs wrapped. Now: extract the whole elements
    -- block with sed, split on commas, count lines that look like an IP.
    local set_count = tonumber(
        (util.exec("nft list set inet fw4 freewrt_video 2>/dev/null | sed -n '/elements = {/,/}/p' | tr ',' '\\n' | grep -cE '[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+'"):gsub("%s+", ""))
    ) or 0

    http.prepare_content("application/json")
    http.write(json.encode({
        enabled = (enabled == "1"),
        split_mode = mode,
        remote_count = remote_count,
        local_count = #local_list,
        local_list = local_list,
        set_count = set_count,
        last_refresh = last
    }))
end

function api_video_refresh()
    local http = require("luci.http")
    local json = require("cjson")
    local util = require("luci.util")

    local ok_lock, cur_op = acquire_op_lock("video_refresh")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local rc = os.execute("/usr/sbin/freewrt-video-domains refresh >/tmp/freewrt-video-refresh.log 2>&1")
    release_op_lock()
    http.prepare_content("application/json")
    if rc == 0 or rc == true then
        http.write(json.encode({ success = true }))
    else
        local msg = util.exec("tail -3 /tmp/freewrt-video-refresh.log 2>/dev/null")
        http.write(json.encode({ success = false, message = msg or "refresh failed" }))
    end
end

function api_video_toggle()
    local http = require("luci.http")
    local json = require("cjson")

    local ok_lock, cur_op = acquire_op_lock("video_toggle")
    if not ok_lock then
        reject_busy(http, json, cur_op)
        return
    end

    local enabled = http.formvalue("enabled")
    local target = (enabled == "1" or enabled == "true") and "1" or "0"
    luci.model.uci:set("freewrt", "vpn", "video_direct", target)
    luci.model.uci:commit("freewrt")
    if target == "1" then
        os.execute("/usr/sbin/freewrt-video-domains enable >/dev/null 2>&1")
    else
        os.execute("/usr/sbin/freewrt-video-domains disable >/dev/null 2>&1")
    end
    release_op_lock()
    http.prepare_content("application/json")
    http.write(json.encode({ success = true, enabled = (target == "1") }))
end

local function _video_domain_valid(d)
    if not d or d == "" then return false end
    if not d:match("^[a-z0-9%.%-]+$") then return false end
    if d:match("%.%.") or d:match("^%.") or d:match("%.$") then return false end
    if d:match("^%-") or d:match("%-$") then return false end
    if not d:match("%.") then return false end
    return true
end

function api_video_add()
    local http = require("luci.http")
    local json = require("cjson")
    local d = http.formvalue("domain") or ""
    d = string.lower(d):gsub("^%s+", ""):gsub("%s+$", "")
    http.prepare_content("application/json")
    if not _video_domain_valid(d) then
        http.write(json.encode({ success = false, message = "invalid domain format" }))
        return
    end
    local rc = os.execute("/usr/sbin/freewrt-video-domains add " .. string.format("%q", d) .. " >/dev/null 2>&1")
    http.write(json.encode({ success = (rc == 0 or rc == true) }))
end

function api_video_remove()
    local http = require("luci.http")
    local json = require("cjson")
    local d = http.formvalue("domain") or ""
    d = string.lower(d):gsub("^%s+", ""):gsub("%s+$", "")
    http.prepare_content("application/json")
    if not _video_domain_valid(d) then
        http.write(json.encode({ success = false, message = "invalid domain format" }))
        return
    end
    local rc = os.execute("/usr/sbin/freewrt-video-domains remove " .. string.format("%q", d) .. " >/dev/null 2>&1")
    http.write(json.encode({ success = (rc == 0 or rc == true) }))
end
