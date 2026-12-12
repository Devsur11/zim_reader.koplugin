--[[
Relative URL resolution for ZIM article links.

ZIM HTML uses ordinary browser-relative paths, which differ depending on how
deep the current article lives:

  * an entry page at the root links plainly     "f/foo.html"
  * a page inside a sub-folder links back up    "../b/foo/index.html"
  * a same-page anchor is a fragment            "#section"
  * an external URL is unchanged                "https://…"

ZIM dirents store the flat path ("b/foo/index.html"), so a link found inside
a nested page must be resolved against that page's URL before it can be
looked up in the ZIM. Only stripping "./" leaves "../…" untouched, which is
why every link from a nested page used to fail with "article not found".
]]

local M = {}

-- Schemes that should never be looked up inside the ZIM.
local EXTERNAL_PREFIXES = {
    "http://", "https://", "ftp://", "ftps://", "//",
    "mailto:", "tel:", "data:", "javascript:",
}

function M.isExternal(href)
    if not href or href == "" then return false end
    local lower = href:lower()
    for _i, prefix in ipairs(EXTERNAL_PREFIXES) do
        if lower:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- Percent-decode a path ("Caf%C3%A9" -> "Café").
local function percent_decode(s)
    return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

-- Resolve "." and ".." segments. The result never has a leading slash.
function M.normalize(path)
    local out = {}
    for seg in path:gmatch("[^/]+") do
        if seg == ".." then
            if #out > 0 then table.remove(out) end
        elseif seg ~= "." and seg ~= "" then
            out[#out + 1] = seg
        end
    end
    return table.concat(out, "/")
end

-- Resolve `href` against the current dirent URL.
-- Returns a path ready for ZIM:findUrlIndex(), or nil for fragment-only,
-- empty, or external links.
function M.resolve(current_url, href)
    if not href or href == "" or href:sub(1, 1) == "#" then return nil end
    if M.isExternal(href) then return nil end

    -- Fragments and queries are not part of a ZIM dirent URL.
    local path = href:match("^[^?#]*") or ""
    if path == "" then return nil end

    local target
    if path:sub(1, 1) == "/" then
        target = path:sub(2)                  -- root-relative
    else
        -- Directory of the current article, e.g. "f/foo.html" -> "f".
        local dir = current_url and current_url:match("^(.*)/") or nil
        target = (dir and dir ~= "") and (dir .. "/" .. path) or path
    end

    return percent_decode(M.normalize(target))
end

-- All plausible ZIM paths for `href`, most-specific first.
-- 1) resolved against the current article (standard HTML semantics);
-- 2) resolved as if it were root-relative, which covers older ZIMs that
--    write links like "A/Apple" or paths that ignore their own folder.
function M.candidates(current_url, href)
    local list, seen = {}, {}
    local function add(t)
        if t and t ~= "" and not seen[t] then
            seen[t] = true
            list[#list + 1] = t
        end
    end
    add(M.resolve(current_url, href))
    add(M.resolve(nil, href))
    return list
end

return M
