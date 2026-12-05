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

local item_type = nil
local item_value = nil
local item_name = nil

local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local bad_items = {}
local retry_url = false
local tries = 0
local seen_users = {}
local posted_download = {}
local discovered_outlinks = {}

local function is_internal_host(host)
  if not host or host == "" then
    return true
  end
  host = string.lower(host)
  return host == "tstorage.info" or string.match(host, "%.tstorage%.info$") ~= nil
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
    local itype, val = string.match(raw, "^([^:]+):([A-Za-z0-9_.%-]+)$")
    if (itype == "file" or itype == "user") and val then
      return {["type"] = itype, ["value"] = val, ["raw"] = raw}
    end
  end
  -- Only infer from URL when no item is active yet (prevents sub-fetches like /users/<uploader>
  -- during a file:<code> item from overwriting item_name).
  if not item_name then
    local uname = string.match(url, "^https?://tstorage%.info/users/([A-Za-z0-9_.%-]+)")
    if uname then
      return {["type"] = "user", ["value"] = uname, ["raw"] = "user:" .. uname}
    end
    local code = string.match(url, "^https?://tstorage%.info/([A-Za-z0-9]+)$")
    if code and code ~= "download" and code ~= "catalogue" then
      return {["type"] = "file", ["value"] = code, ["raw"] = "file:" .. code}
    end
  end
  return nil
end

set_item = function(url)
  local found = find_item(url)
  if found then
    item_type = found["type"]
    item_value = found["value"]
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
  if not host then
    return false
  end
  host = string.lower(host)
  return host == "tstorage.info" or string.match(host, "%.tstorage%.info$") ~= nil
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

  if string.match(url, "^https?://tstorage%.info/download$") then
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
    local low = string.lower(html)
    if string.find(low, "captcha", 1, true) then
      return urls
    end

    local code = string.match(html, '<input[^>]*name="id"[^>]*value="([A-Za-z0-9]+)"')
                 or item_value
    local uploader = string.match(html, '<a href="https://tstorage%.info/users/([^"]+)"')
    if uploader and not seen_users[uploader] then
      seen_users[uploader] = true
      local u_url = "https://tstorage.info/users/" .. string.gsub(uploader, " ", "%%20")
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
        url = "https://tstorage.info/download",
        method = "POST",
        body_data = body_data,
        headers = {
          ["Referer"] = "https://tstorage.info/download",
          ["Content-Type"] = "application/x-www-form-urlencoded",
          ["Cookie"] = "file_code=" .. code,
        }
      })
    end
    return urls
  end

  if not string.match(url, "^https?://tstorage%.info/") then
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
  if string.match(url, "^https?://tstorage%.info/users/") then
    for title in string.gmatch(html, '<a href="https?://tstorage%.info/[A-Za-z0-9]+">([^<]*)</a>') do
      extract_outlinks(title)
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

  if string.match(url_str, "^https?://tstorage%.info/download$") then
    if not (item_value and posted_download[item_value]) then
      local html = read_head(http_stat["local_file"], 65536) or ""
      if is_not_found_html(html) then
        retry_url = false
        return false
      end
    end
  elseif string.match(url_str, "^https?://tstorage%.info/users/") then
    local html = read_head(http_stat["local_file"], 65536) or ""
    if is_not_found_html(html) then
      retry_url = false
      return false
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
    if item_type == "file" and string.match(url_str, "^https?://tstorage%.info/users/") then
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
