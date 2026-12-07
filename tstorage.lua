local urlparse = require("socket.url")
local http = require("socket.http")
local https = require("ssl.https")
local cjson = require("cjson")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local item_map_raw = os.getenv("item_map") or "{}"
local ok_map, item_map = pcall(cjson.decode, item_map_raw)
if not ok_map or type(item_map) ~= "table" then
  item_map = {}
end

-- Bare "file:<code>"/"user:<username>" item names (no "<domain>|" prefix) are
-- assumed to mean this site, for backward compatibility with items already
-- queued before this pipeline covered more than tstorage.info.
local DEFAULT_SITE = "tstorage.info"

local item_type = nil
local item_value = nil
local item_name = nil
local current_domain = nil

local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local bad_items = {}
local blocked_items = {}
local retry_url = false
local tries = 0
local seen_users = {}
local posted_download = {}
local discovered_outlinks = {}

local function escape_pattern(s)
  return (string.gsub(s, "[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%1"))
end

local function host_pattern()
  return escape_pattern(current_domain or "")
end

local function is_internal_host(host)
  if not host or host == "" then
    return true
  end
  if not current_domain then
    return false
  end
  host = string.lower(host)
  local dom = string.lower(current_domain)
  return host == dom or string.match(host, escape_pattern("." .. dom) .. "$") ~= nil
end

local function extract_outlinks(text)
  if not text or text == "" then
    return
  end
  for u in string.gmatch(text, [=[https?://[^%s<>'")%]]+]=]) do
    u = string.gsub(u, [=[[%)%.,;:!%?'" ]+$]=], "")
    local host = string.match(u, "^https?://([^/:]+)")
    if host and not is_internal_host(host) then
      discovered_outlinks[u] = true
    end
  end
end

-- Parses "[<domain>|]type:value" (type is "file" or "user") into its parts.
-- "|" is a literal character in Lua patterns, not an alternation operator,
-- so this is a plain split, not a real regex alternation.
local function parse_item_raw(raw)
  local domain, rest = string.match(raw, "^([A-Za-z0-9%.%-]+)|(.+)$")
  if not domain then
    domain, rest = DEFAULT_SITE, raw
  end
  local itype, val = string.match(rest, "^([a-zA-Z]+):([A-Za-z0-9_.%-]+)$")
  if (itype == "file" or itype == "user") and val then
    return domain, itype, val
  end
  return nil
end

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if item and not bad_items[item] then
    io.stdout:write("Aborting item " .. tostring(item) .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

-- Distinct from abort_item: this item isn't known to be gone, it's just
-- unreachable past an anti-bot challenge page right now. It still has to
-- stop this attempt (retrying locally won't solve a JS/CAPTCHA challenge --
-- this project does not attempt that, see README), but it's recorded
-- separately in _blocked-items.txt so a reviewer can tell "genuinely
-- deleted" apart from "worth re-queuing from a different worker/IP later"
-- instead of the two being indistinguishable in _bad-items.txt.
local function block_item(context_url)
  abortgrab = true
  if item_name and not bad_items[item_name] then
    io.stdout:write("Anti-bot challenge detected for item " .. tostring(item_name)
      .. " at " .. tostring(context_url) .. "; aborting this attempt.\n")
    io.stdout:flush()
    bad_items[item_name] = true
    blocked_items[item_name] = true
  end
end

-- Content-based, not domain-based: this runs regardless of which site's
-- registry entry says it uses Cloudflare/DDoS-Guard, since a mislabeled or
-- newly-protected site should still be caught. Signatures cover the two
-- vendors actually observed across the registered sites (Cloudflare,
-- DDoS-Guard) plus generic CAPTCHA markup.
local function is_antibot_challenge(html)
  local low = string.lower(html or "")
  return string.find(low, "cf-turnstile", 1, true) ~= nil
      or string.find(low, "checking your browser", 1, true) ~= nil
      or string.find(low, "just a moment", 1, true) ~= nil
      or string.find(low, "attention required! | cloudflare", 1, true) ~= nil
      or string.find(low, "ddos-guard", 1, true) ~= nil
      or string.find(low, "enable javascript and cookies to continue", 1, true) ~= nil
      or string.find(low, "g-recaptcha", 1, true) ~= nil
      or string.find(low, "h-captcha", 1, true) ~= nil
      or string.find(low, "captcha", 1, true) ~= nil
end

read_file = function(file)
  if file then
    local f = io.open(file, "rb")
    if not f then
      return nil
    end
    local data = f:read("*all")
    f:close()
    return data
  end
  return nil
end

local function read_head(file, max_bytes)
  if file then
    local f = io.open(file, "rb")
    if not f then
      return nil
    end
    local data = f:read(max_bytes or 65536)
    f:close()
    return data
  end
  return nil
end

processed = function(url)
  return downloaded[url] or addedtolist[url] or false
end

find_item = function(url)
  local raw = item_map[url]
  if not raw and string.sub(url, 1, 12) == "item-name://" then
    raw = string.sub(url, 13)
  end
  if raw then
    local domain, itype, val = parse_item_raw(raw)
    if domain then
      return {["type"] = itype, ["value"] = val, ["domain"] = domain, ["raw"] = raw}
    end
  end
  -- Only infer from URL when no item is active yet (prevents sub-fetches like
  -- /users/<uploader> during a file:<code> item from overwriting item_name).
  -- Unlike the item_map/item-name:// case above, there's no declared item
  -- here, so the domain is read off the URL itself rather than defaulted.
  if not item_name then
    local domain, path = string.match(url, "^https?://([^/]+)(/.*)$")
    if domain then
      local uname = string.match(path, "^/users/([A-Za-z0-9_.%-]+)$")
      if uname then
        return {["type"] = "user", ["value"] = uname, ["domain"] = domain,
                ["raw"] = domain .. "|user:" .. uname}
      end
      local code = string.match(path, "^/([A-Za-z0-9]+)$")
      if code and code ~= "download" and code ~= "catalogue" then
        return {["type"] = "file", ["value"] = code, ["domain"] = domain,
                ["raw"] = domain .. "|file:" .. code}
      end
    end
  end
  return nil
end

set_item = function(url)
  local found = find_item(url)
  if found then
    item_type = found["type"]
    item_value = found["value"]
    current_domain = found["domain"]
    if found["raw"] ~= item_name then
      abortgrab = false
      retry_url = false
      tries = 0
      item_name = found["raw"]
      print("Archiving item " .. item_name)
    end
  end
end

allowed = function(url, parenturl)
  if not url or string.match(url, "^mailto:") or string.match(url, "^javascript:") then
    return false
  end
  local host = string.match(url, "^https?://([^/:]+)")
  if not host or not current_domain then
    return false
  end
  host = string.lower(host)
  local dom = string.lower(current_domain)
  return host == dom or string.match(host, escape_pattern("." .. dom) .. "$") ~= nil
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

local function is_not_found_html(html)
  local low = string.lower(html or "")
  return string.find(low, "not found", 1, true) ~= nil
      or string.find(low, "file was deleted", 1, true) ~= nil
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}
  downloaded[url] = true
  if abortgrab then
    return urls
  end

  if current_domain and string.match(url, "^https?://" .. host_pattern() .. "/download$") then
    if item_value and posted_download[item_value] then
      return urls
    end
    local html = read_head(file, 65536)
    if not html or #html == 0 then
      return urls
    end
    local dfilename = string.match(html, '<span class="dfilename">([^<]*)</span>')
    if dfilename then
      extract_outlinks(dfilename)
    end
    if is_not_found_html(html) then
      return urls
    end
    if is_antibot_challenge(html) then
      return urls
    end

    local code = string.match(html, '<input[^>]*name="id"[^>]*value="([A-Za-z0-9]+)"')
                 or item_value
    local uploader = string.match(html, '<a href="https?://' .. host_pattern() .. '/users/([^"]+)"')
    if uploader and not seen_users[uploader] then
      seen_users[uploader] = true
      local u_url = "https://" .. current_domain .. "/users/" .. string.gsub(uploader, " ", "%%20")
      if not processed(u_url) then
        addedtolist[u_url] = true
        table.insert(urls, {url = u_url})
      end
    end

    if code and code ~= "" and not posted_download[code] then
      posted_download[code] = true
      if item_value then
        posted_download[item_value] = true
      end
      local body_data = "op=download2&id=" .. code .. "&rand=&referer=&method_free=&method_premium="
      table.insert(urls, {
        url = "https://" .. current_domain .. "/download",
        method = "POST",
        body_data = body_data,
        headers = {
          ["Referer"] = "https://" .. current_domain .. "/download",
          ["Content-Type"] = "application/x-www-form-urlencoded",
          ["Cookie"] = "file_code=" .. code,
        }
      })
    end
    return urls
  end

  if not current_domain or not string.match(url, "^https?://" .. host_pattern() .. "/") then
    return urls
  end
  local html = read_head(file, 262144)
  if not html or #html == 0 then
    return urls
  end

  local dfilename = string.match(html, '<span class="dfilename">([^<]*)</span>')
  if dfilename then
    extract_outlinks(dfilename)
  end
  if string.match(url, "^https?://" .. host_pattern() .. "/users/") then
    for title in string.gmatch(html, '<a href="https?://' .. host_pattern() .. '/[A-Za-z0-9]+">([^<]*)</a>') do
      extract_outlinks(title)
    end
  end

  -- Some XFS installs (confirmed: katfile.com) have no separate /download
  -- page at all -- the download form posts back to the file's own page
  -- (action=''), with a hidden "id" field instead of tstorage.info's
  -- redirect-to-/download flow. Confirmed live: op=download2 with the same
  -- field names tstorage.info uses, POSTed to the file's own URL, gets a
  -- real response from katfile.com's backend (a Cloudflare Turnstile
  -- challenge in that case -- this project does not attempt to solve it,
  -- but the attempt must still happen so write_to_warc's anti-bot detection
  -- has something real to classify, instead of this pipeline silently never
  -- trying the download step at all for such sites).
  if item_type == "file" and item_value and not is_antibot_challenge(html)
     and url == "https://" .. current_domain .. "/" .. item_value
     and not posted_download[item_value] then
    local code = string.match(html, '<input[^>]*name="id"[^>]*value="([A-Za-z0-9]+)"')
    if code == item_value then
      posted_download[code] = true
      local body_data = "op=download2&id=" .. code .. "&rand=&referer=&method_free=1&method_premium="
      table.insert(urls, {
        url = url,
        method = "POST",
        body_data = body_data,
        headers = {
          ["Referer"] = url,
          ["Content-Type"] = "application/x-www-form-urlencoded",
          ["Cookie"] = "file_code=" .. code,
        }
      })
    end
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local status_code = http_stat["statcode"]
  local url_str = url["url"]
  set_item(url_str)
  if not item_name then
    abort_item()
    return false
  end

  if status_code == 404 or status_code == 410 then
    retry_url = false
    return false
  end
  if status_code == 429 or status_code >= 500 or status_code == 0 then
    retry_url = true
    return false
  end
  if status_code ~= 200 then
    return false
  end

  local dom_pat = host_pattern()
  local is_download = string.match(url_str, "^https?://" .. dom_pat .. "/download$") ~= nil
  local is_users = string.match(url_str, "^https?://" .. dom_pat .. "/users/") ~= nil
  -- Covers both the pre-POST GET of a katfile.com-style file page (no
  -- separate /download page -- see get_urls) and, since the form posts back
  -- to that exact same URL, the POST's response too. A genuine file page
  -- never contains any of is_antibot_challenge's signatures (confirmed live
  -- against a real katfile.com page), so scanning it unconditionally here
  -- doesn't risk false positives on the ordinary pre-POST fetch.
  local is_own_file_page = item_type == "file" and item_value
      and url_str == "https://" .. (current_domain or "") .. "/" .. item_value

  if is_download or is_users or is_own_file_page then
    local html = read_head(http_stat["local_file"], 65536) or ""
    if is_antibot_challenge(html) then
      block_item(url_str)
      return false
    end
    if is_users or (is_download and not (item_value and posted_download[item_value])) then
      if is_not_found_html(html) then
        retry_url = false
        return false
      end
    end
  end

  retry_url = false
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  local status_code = http_stat["statcode"]
  local url_str = url["url"]
  if killgrab then
    return wget.actions.ABORT
  end
  if string.sub(url_str, 1, 12) == "item-name://" then
    set_item(url_str)
    return wget.actions.EXIT
  end
  set_item(url_str)
  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end
  if retry_url or status_code == 0 or status_code == 429 or status_code >= 500 then
    retry_url = false
    -- A failed optional uploader profile sub-fetch during a file item must not abort the file
    if item_type == "file" and current_domain
       and string.match(url_str, "^https?://" .. host_pattern() .. "/users/") then
      tries = 0
      return wget.actions.EXIT
    end
    tries = tries + 1
    if tries > 5 then
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.max(2, math.random(
      math.floor(math.pow(2, tries - 0.5)),
      math.floor(math.pow(2, tries))
    ))
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  end
  downloaded[url_str] = true
  tries = 0
  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_multi_items)
  local bad_items_file = item_dir .. "/" .. warc_file_base .. "_bad-items.txt"
  local f = io.open(bad_items_file, "w")
  if f then
    for k, _ in pairs(bad_items) do
      f:write(k .. "\n")
    end
    f:close()
  end

  local blocked_items_file = item_dir .. "/" .. warc_file_base .. "_blocked-items.txt"
  local bf = io.open(blocked_items_file, "w")
  if bf then
    for k, _ in pairs(blocked_items) do
      bf:write(k .. "\n")
    end
    bf:close()
  end

  local urls_key = os.getenv("TS_URLS_BACKFEED_KEY")
  if urls_key and urls_key ~= "" then
    local payload = nil
    local count = 0
    for item, _ in pairs(discovered_outlinks) do
      payload = payload and (payload .. "\0" .. item) or item
      count = count + 1
      if count == 1000 then
        https.request("https://legacy-api.arpa.li/backfeed/legacy/" .. urls_key, payload .. "\0")
        payload = nil
        count = 0
      end
    end
    if payload then
      https.request("https://legacy-api.arpa.li/backfeed/legacy/" .. urls_key, payload .. "\0")
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  return exit_status
end
