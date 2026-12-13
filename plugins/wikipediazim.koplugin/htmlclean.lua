--[[
HTML cleaner for Wikipedia ZIM articles.

Wikipedia HTML carries a heavy preamble (Vector skin chrome, embedded CSS,
hatnotes, infoboxes, navboxes) before the actual article. MuPDF on a Kindle
parses every byte of that, so cutting it down is the single biggest perf
win we can do.

What this function does:
  1. Crops to the first <div class="mw-parser-output"> — the actual article
     body. Header chrome, page titlebars, footers all get dropped.
  2. Removes elements that don't nest in real HTML via regex:
        <style>, <script>, <noscript>, <svg>, <img>, <picture>, <figure>,
        <audio>, <video>, <link>, <meta>
  3. Removes elements that DO nest via balanced tag matching:
        <table> (infoboxes, navboxes — drop ALL tables; on a 6" screen
                 they always render as walls of text)
        <div class="hatnote …"> (the "For the cat family, see Felidae"
                                 disambig blurbs)
  4. Removes empty <p class="mw-empty-elt"> placeholders.

Returns the cleaned HTML body (you wrap it with whatever <html>/<body>
shell your renderer wants).

`opts.full` switches to the "Full" render style: nothing is cropped or
stripped, so tables, infoboxes, figures and the page chrome reach MuPDF
exactly as the ZIM stores them. Only things MuPDF cannot use are removed
(scripts, <meta>) plus images when they are not being extracted.

Full mode also returns a second value: the page's stylesheets, read through
`opts.load_css(href)` and normalised for MuPDF (variables resolved, base
typography dropped, grid/flex lists de-bulleted). MuPDF only reads CSS from
<head>, so the caller must pass this text back as the viewer's CSS.
]]

local M = {}

-- Strip every <openTag …>…</closeTag> block including nested ones.
-- `start_pat` is the Lua-pattern that anchors the *opening* tag (so we
-- can target by attribute), but nesting is tracked using the literal
-- `nest_open` prefix (e.g. "<table") so any nested same-tag children
-- bump the depth counter.
local function strip_balanced(html, start_pat, nest_open, close_str)
    local out, pos = {}, 1
    local close_len = #close_str
    local nest_len = #nest_open
    while true do
        local s, e = html:find(start_pat, pos)
        if not s then
            out[#out + 1] = html:sub(pos)
            return table.concat(out)
        end
        out[#out + 1] = html:sub(pos, s - 1)
        local depth, i = 1, e + 1
        while depth > 0 do
            local oo = html:find(nest_open, i, true)
            local cc = html:find(close_str, i, true)
            if not cc then
                -- Malformed input — bail out and keep what we already have.
                out[#out + 1] = html:sub(s)
                return table.concat(out)
            end
            if oo and oo < cc then
                depth = depth + 1
                i = oo + nest_len
            else
                depth = depth - 1
                i = cc + close_len
            end
        end
        pos = i
    end
end

-- Rewrite <img src> to the extracted resource files, or drop the tag when
-- images are disabled / no extractor is available.
local function rewrite_images(html, opts, keep_images)
    return (html:gsub("<img[^>]*>", function(tag)
        if not keep_images then return "" end
        local src = tag:match('src%s*=%s*"([^"]*)"') or tag:match("src%s*=%s*'([^']*)'")
        if not src then return "" end
        local new_src = opts.image_src and opts.image_src(src) or src
        if not new_src then return "" end
        tag = tag:gsub('src%s*=%s*"[^"]*"', function()
            return 'src="' .. new_src .. '"'
        end)
        tag = tag:gsub("src%s*=%s*'[^']*'", function()
            return 'src="' .. new_src .. '"'
        end)
        -- MuPDF only needs a single source; avoid srcset surprises.
        tag = tag:gsub('srcset%s*=%s*"[^"]*"', "")
        return tag
    end))
end

-- Resolve simple CSS custom properties (--name: value in :root blocks) so that
-- declarations like `background: var(--card)` reach MuPDF as plain colours.
-- Later definitions win, which is what we want for the light-theme override
-- block that follows the default dark palette.
local function resolve_css_variables(css)
    local vars, found = {}, false
    for decls in css:gmatch(":root%s*{([^{}]*)}") do
        for name, value in decls:gmatch("(%-%-[%w_%-]+)%s*:%s*([^;{}]+)") do
            vars[name] = value:gsub("^%s+", ""):gsub("%s+$", "")
            found = true
        end
    end
    if not found then return css end
    -- Two passes cover a value that itself references another variable.
    for _i = 1, 2 do
        css = css:gsub("var%(%s*(%-%-[%w_%-]+)%s*([^)]*)%)", function(name, rest)
            local v = vars[name]
            if v then return v end
            local fallback = rest:match("^,%s*(.-)%s*$")
            return fallback or ""
        end)
    end
    return css
end

-- Absolute font sizes (e.g. the `font:14px/1.4` nav bar pandoc writes into
-- these books) would pin text to a fixed pixel size and ignore the font-size
-- setting. Convert px/pt to em, using the usual 16px/12pt = 1em baseline.
local function relativize_font_units(value)
    value = value:gsub("(%d*%.?%d+)%s*px", function(n)
        return string.format("%.3gem", tonumber(n) / 16)
    end)
    value = value:gsub("(%d*%.?%d+)%s*pt", function(n)
        return string.format("%.3gem", tonumber(n) / 12)
    end)
    return value
end

-- Declarations the reader settings own. Keeping the page's colours, borders
-- and spacing is desirable; letting it dictate the base font/size/alignment
-- would silently override the font size slider.
local BODY_TYPO = {
    ["font"] = true,
    ["font-family"] = true,
    ["font-size"] = true,
    ["line-height"] = true,
    ["text-align"] = true,
}

-- Rewrite a declaration list. Custom properties are dropped, absolute font
-- sizes are made relative, and (for style="" attributes only) grid/flex
-- containers are forced to block.
local function rewrite_declarations(decls, drop_typography, fix_display)
    local kept = {}
    for decl in decls:gmatch("[^;]+") do
        local prop, value = decl:match("^%s*([%-%w]+)%s*:%s*(.-)%s*$")
        if prop then
            local p = prop:lower()
            if p:sub(1, 2) ~= "--" and not (drop_typography and BODY_TYPO[p]) then
                if p == "font" or p == "font-size" then
                    value = relativize_font_units(value)
                elseif fix_display and p == "display" then
                    local d = value:lower()
                    if d == "grid" or d == "flex"
                        or d == "inline-grid" or d == "inline-flex" then
                        value = "block"
                    end
                end
                kept[#kept + 1] = p .. ":" .. value
            end
        end
    end
    return table.concat(kept, ";")
end

-- Normalise inline style="" attributes (MuPDF honours them at inline
-- specificity, ahead of every stylesheet).
local function normalize_inline_styles(html)
    html = html:gsub('style%s*=%s*"([^"]*)"', function(decls)
        return 'style="' .. rewrite_declarations(decls, false, true) .. '"'
    end)
    html = html:gsub("style%s*=%s*'([^']*)'", function(decls)
        return 'style="' .. rewrite_declarations(decls, false, true) .. '"'
    end)
    return html
end

-- Rewrite the page CSS into something MuPDF can use: substitute variables,
-- drop custom properties, relativise absolute font sizes, and keep browser
-- typography off html/body.
local function prepare_css(css)
    css = resolve_css_variables(css)
    -- Normalise the common color-only `background` shorthand to the explicit
    -- property, which is what MuPDF's engine handles best.
    css = css:gsub("(background)%s*:%s*([^;}]+)", function(prop, value)
        if value:find("url%(", 1, true) then
            return prop .. ":" .. value
        end
        return "background-color:" .. value
    end)
    return (css:gsub("([^{}]+){([^{}]*)}", function(selector, body)
        local only_root = true
        for part in selector:gmatch("[^,]+") do
            local sel = part:gsub("^%s+", ""):gsub("%s+$", "")
            if sel ~= "body" and sel ~= "html" and sel ~= ":root" then
                only_root = false
                break
            end
        end
        return selector .. "{" .. rewrite_declarations(body, only_root, false) .. "}"
    end))
end

-- Inline <link rel=stylesheet> files through the caller's ZIM loader and
-- normalise both them and any inline <style> blocks. MuPDF only reads
-- stylesheets from <head>, so the caller receives the CSS separately and must
-- pass it back through the viewer's CSS slot. The tags themselves are
-- removed from the HTML.
local function inline_stylesheets(html, load_css)
    local sheets = {}
    html = html:gsub("<link[^>]*>", function(tag)
        if not tag:lower():find("stylesheet", 1, true) then return "" end
        local href = tag:match('href%s*=%s*"([^"]*)"')
            or tag:match("href%s*=%s*'([^']*)'")
        local css = href and load_css and load_css(href)
        if css and css ~= "" then sheets[#sheets + 1] = css end
        return ""
    end)
    html = html:gsub("<style([^>]*)>(.-)</style>", function(_attrs, css)
        if css ~= "" then sheets[#sheets + 1] = css end
        return ""
    end)
    -- Prepare the concatenation, so variables declared in one stylesheet are
    -- available to rules defined in another.
    return html, prepare_css(table.concat(sheets, "\n"))
end

-- Classes whose CSS asks for `display: grid|flex`. MuPDF has no grid/flex
-- layout, so it lays those lists out as plain blocks; without this the items
-- keep the browser's default bullets.
local function grid_classes(css)
    local classes = {}
    for selector, body in css:gmatch("([^{}]+){([^{}]*)}") do
        local display = body:match("display%s*:%s*([%w%-]+)")
        if display == "grid" or display == "flex" then
            for cls in selector:gmatch("%.([%w_%-]+)") do
                classes[cls] = true
            end
        end
    end
    return classes
end

local function delist_rules(css)
    local rules = {}
    for cls in pairs(grid_classes(css)) do
        -- MuPDF turns unknown `display` values into inline boxes, so force a
        -- block container before the items are stacked.
        -- `gap` is grid-only; steal it back as a bottom margin so the cards
        -- stay visually separated once they are stacked.
        rules[#rules + 1] = "." .. cls
            .. "{display:block;list-style-type:none;padding-left:0;margin-left:0}\n"
            .. "." .. cls .. " li{margin-bottom:0.6em}"
    end
    table.sort(rules)
    return table.concat(rules, "\n")
end

-- KOReader's HtmlBoxWidget already wraps html_body in <html><head><body>, so
-- passing a complete document would nest two of each. Keep the contents
-- (styles included) and drop the document shell.
local function unwrap_document(html)
    html = html:gsub("<%!DOCTYPE[^>]*>", "")
    html = html:gsub("<title[^>]*>.-</title>", "")
    html = html:gsub("<head[^>]*>", ""):gsub("</head>", "")
    html = html:gsub("<body[^>]*>", ""):gsub("</body>", "")
    html = html:gsub("<html[^>]*>", ""):gsub("</html>", "")
    return html
end

-- This ZIM generator wraps a truncated copy of the title in
-- <span class="desig">…</span> and repeats the full title right after it, so
-- links and headings render the text twice. Drop the span when it merely
-- previews the text that follows; keep it when it is a real designation.
local function dedupe_designators(html)
    return (html:gsub('<span%s+class="([^"]*)"%s*>(.-)</span>(%s*[^<]*)', function(cls, text, following)
        local keep = ('<span class="' .. cls .. '">' .. text .. "</span>" .. following)
        if not cls:find("desig", 1, true) then return keep end
        local preview = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        local body = following:gsub("^%s+", "")
        local head = body:sub(1, #preview)
        head = head:gsub("%s+$", "")
        if #preview >= 8 and head == preview then
            return body
        end
        return keep
    end))
end

function M.clean(html, opts)
    if not html or html == "" then return html end
    opts = opts or {}
    local keep_images = opts.keep_images

    -- Full render style: hand MuPDF the document essentially untouched. The
    -- article's own CSS, classes, tables, infoboxes, figures and math all
    -- stay; MuPDF simply ignores whatever it cannot render.
    if opts.full then
        -- Inert even if kept, and the Wikipedia preamble carries large inline
        -- script blobs; dropping them only saves parse time.
        html = html:gsub("<script[^>]*>.-</script>", "")
        -- The ZIM's stylesheets live in the archive, which MuPDF cannot
        -- reach, so read them through the caller's loader. They are returned
        -- separately because MuPDF only reads CSS from <head>.
        local css
        html, css = inline_stylesheets(html, opts.load_css)
        if css ~= "" then
            local extra = delist_rules(css)
            if extra ~= "" then css = css .. "\n" .. extra end
        end
        -- Remaining <meta> tags are invisible to the renderer.
        html = html:gsub("<meta[^>]*>", "")
        html = rewrite_images(html, opts, keep_images)
        return normalize_inline_styles(dedupe_designators(unwrap_document(html))), css
    end

    -- (1) Crop to the article-body div if present.
    local body_start = html:find('<div%s+class="[^"]-mw[%-_]parser[%-_]output')
    if body_start then
        html = html:sub(body_start)
    else
        -- Fall back to <body>… so we at least drop <head>.
        local b = html:find("<body[^>]*>")
        if b then
            local _, e = html:find("<body[^>]*>", b)
            if e then html = html:sub(e + 1) end
        end
    end

    -- (2) Non-nesting noise — single-pass gsub each.
    html = html:gsub("<script[^>]*>.-</script>", "")
    html = html:gsub("<style[^>]*>.-</style>", "")
    html = html:gsub("<noscript[^>]*>.-</noscript>", "")
    if not keep_images then
        html = html:gsub("<svg[^>]*>.-</svg>", "")
        html = html:gsub("<picture[^>]*>.-</picture>", "")
        html = html:gsub("<figure[^>]*>.-</figure>", "")
        html = rewrite_images(html, opts, false)
    else
        -- Rewrite image sources to extracted resource files (or drop them).
        html = rewrite_images(html, opts, true)
    end
    html = html:gsub("<audio[^>]*>.-</audio>", "")
    html = html:gsub("<video[^>]*>.-</video>", "")
    html = html:gsub("<link[^>]*>", "")
    html = html:gsub("<meta[^>]*>", "")

    -- (3) Nesting blocks — balanced removal.
    html = strip_balanced(html, "<table[%s>]", "<table", "</table>")
    html = strip_balanced(html,
        '<div%s+[^>]-class="[^"]-hatnote[^"]-"',
        "<div", "</div>")
    -- Editor notices & ambox-style banners.
    html = strip_balanced(html,
        '<div%s+[^>]-class="[^"]-ambox[^"]-"',
        "<div", "</div>")
    -- MediaWiki template/parser warnings baked into ZIM HTML.
    -- These appear as <div class="preview-warning"> or mw-message-box variants.
    html = strip_balanced(html,
        '<div%s+[^>]-class="[^"]-preview%-warning[^"]-"',
        "<div", "</div>")
    html = strip_balanced(html,
        '<div%s+[^>]-class="[^"]-mw%-message%-box[^"]-"',
        "<div", "</div>")
    -- "References" / footer crud often inside <ol class="references">
    html = strip_balanced(html,
        '<ol%s+[^>]-class="[^"]-references[^"]-"',
        "<ol", "</ol>")

    -- (4) Empty placeholders.
    html = html:gsub('<p[^>]-class="[^"]-mw%-empty[^"]-"[^>]*>.-</p>', "")
    -- Compress runs of blank lines (cheap; helps MuPDF's whitespace handling).
    html = html:gsub("\n%s*\n", "\n")

    return normalize_inline_styles(dedupe_designators(html))
end

return M
