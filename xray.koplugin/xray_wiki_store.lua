--[[
    xray_wiki_store.lua
    Karpathy LLM-Wiki sidecar storage layer (.sdr/xray_wiki/).

    Two-stage Wiki-First physical layout per book:
      <sidecar>/xray_wiki/
        raw/chunks_manifest.json       -- Lightweight chunk pointers & resume state (no duplicate book text)
        wiki_state.json                -- Structured mirror with strictly separated:
                                          * wiki (Stage 1 raw knowledge notes, chunk summaries, raw events)
                                          * analyzed (Stage 2 Wiki-analyzed X-Ray outputs)
        index.md                       -- Karpathy-style content catalog (Obsidian-ready)
        log.md                         -- Append-only chronological ledger (build_chunk / analyze_wiki)
        wiki/
          characters/<slug>.md
          historical_figures/<slug>.md
          locations/<slug>.md
          terms/<slug>.md
          plot/arcs.md
          timeline.md
          chunks/chunk_NNN.md
--]]

local ok_json, json = pcall(require, "json")
if not ok_json then ok_json, json = pcall(require, "rapidjson") end

local function hasWorkingJson(lib)
    if type(lib) ~= "table" or type(lib.encode) ~= "function" or type(lib.decode) ~= "function" then
        return false
    end
    local ok_e, enc = pcall(lib.encode, { _probe = 1 })
    if not ok_e or type(enc) ~= "string" or not enc:find("_probe", 1, true) then
        return false
    end
    local ok_d, dec = pcall(lib.decode, enc)
    return ok_d and type(dec) == "table" and dec._probe == 1
end

local function makeFallbackJson()
    local escape_map = {
        ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b',
        ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
    }
    local function encStr(s)
        return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
            return escape_map[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    end
    local function isArray(t)
        local n = 0
        for k in pairs(t) do
            if type(k) ~= "number" or k <= 0 or math.floor(k) ~= k then return false end
            if k > n then n = k end
        end
        return n > 0 and n == #t
    end
    local function encVal(v)
        local tv = type(v)
        if v == nil then return "null"
        elseif tv == "boolean" then return v and "true" or "false"
        elseif tv == "number" then
            if v ~= v or v == math.huge or v == -math.huge then return "null" end
            return tostring(v)
        elseif tv == "string" then return encStr(v)
        elseif tv == "table" then
            if isArray(v) then
                local parts = {}
                for i = 1, #v do parts[i] = encVal(v[i]) end
                return "[" .. table.concat(parts, ",") .. "]"
            else
                local parts = {}
                for k, val in pairs(v) do
                    if type(k) == "string" or type(k) == "number" then
                        table.insert(parts, encStr(tostring(k)) .. ":" .. encVal(val))
                    end
                end
                return "{" .. table.concat(parts, ",") .. "}"
            end
        end
        return "null"
    end

    local function decode(str)
        if type(str) ~= "string" then return nil end
        local pos, len = 1, #str
        local function skipWs()
            while pos <= len do
                local c = str:sub(pos, pos)
                if c == " " or c == "\t" or c == "\n" or c == "\r" then pos = pos + 1 else break end
            end
        end
        local parseVal
        local function parseStr()
            pos = pos + 1
            local out = {}
            while pos <= len do
                local c = str:sub(pos, pos)
                if c == '"' then pos = pos + 1; return table.concat(out) end
                if c == "\\" then
                    pos = pos + 1
                    local esc = str:sub(pos, pos)
                    if esc == '"' or esc == "\\" or esc == "/" then table.insert(out, esc)
                    elseif esc == "b" then table.insert(out, "\b")
                    elseif esc == "f" then table.insert(out, "\f")
                    elseif esc == "n" then table.insert(out, "\n")
                    elseif esc == "r" then table.insert(out, "\r")
                    elseif esc == "t" then table.insert(out, "\t")
                    elseif esc == "u" then
                        local hex = str:sub(pos + 1, pos + 4)
                        local code = tonumber(hex, 16)
                        if code and code < 128 then table.insert(out, string.char(code)) end
                        pos = pos + 4
                    end
                    pos = pos + 1
                else
                    table.insert(out, c)
                    pos = pos + 1
                end
            end
            return table.concat(out)
        end
        local function parseArr()
            pos = pos + 1
            local arr = {}
            skipWs()
            if str:sub(pos, pos) == "]" then pos = pos + 1; return arr end
            while pos <= len do
                skipWs()
                table.insert(arr, parseVal())
                skipWs()
                local c = str:sub(pos, pos)
                if c == "," then pos = pos + 1
                elseif c == "]" then pos = pos + 1; break
                else break end
            end
            return arr
        end
        local function parseObj()
            pos = pos + 1
            local obj = {}
            skipWs()
            if str:sub(pos, pos) == "}" then pos = pos + 1; return obj end
            while pos <= len do
                skipWs()
                if str:sub(pos, pos) ~= '"' then break end
                local k = parseStr()
                skipWs()
                if str:sub(pos, pos) == ":" then pos = pos + 1 end
                skipWs()
                obj[k] = parseVal()
                skipWs()
                local c = str:sub(pos, pos)
                if c == "," then pos = pos + 1
                elseif c == "}" then pos = pos + 1; break
                else break end
            end
            return obj
        end
        parseVal = function()
            skipWs()
            local c = str:sub(pos, pos)
            if c == '"' then return parseStr()
            elseif c == "{" then return parseObj()
            elseif c == "[" then return parseArr()
            elseif str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
            elseif str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
            elseif str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
            else
                local num_str = str:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
                if num_str and #num_str > 0 then
                    pos = pos + #num_str
                    return tonumber(num_str)
                end
            end
            return nil
        end
        return parseVal()
    end

    return { encode = encVal, decode = decode }
end

if not hasWorkingJson(json) then
    json = makeFallbackJson()
end

local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs or type(lfs) ~= "table" then
    ok_lfs, lfs = pcall(require, "lfs")
end
if not ok_lfs or type(lfs) ~= "table" then lfs = nil end

local M = {}

M.WIKI_SCHEMA_VERSION = 2

M.CATEGORIES = {
    characters = "characters",
    historical_figures = "historical_figures",
    locations = "locations",
    terms = "terms",
}

local function ensureDir(path)
    if not path or path == "" then return false end
    if not lfs then return true end
    local attr = lfs.attributes(path)
    if attr and attr.mode == "directory" then return true end
    local parent = path:match("(.+)/[^/]+$")
    if parent and parent ~= path then
        ensureDir(parent)
    end
    local ok = lfs.mkdir(path)
    if ok then return true end
    local attr2 = lfs.attributes(path)
    return attr2 ~= nil and attr2.mode == "directory"
end

local function atomicWriteFile(path, content)
    if not path then return false, "missing path" end
    local parent = path:match("(.+)/[^/]+$")
    if parent then ensureDir(parent) end

    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then
        f, err = io.open(path, "wb")
        if not f then return false, err end
        f:write(content or "")
        f:close()
        return true
    end
    f:write(content or "")
    f:close()
    os.remove(path)
    local ok_ren, ren_err = os.rename(tmp, path)
    if not ok_ren then
        local f2, err2 = io.open(path, "wb")
        if not f2 then
            os.remove(tmp)
            return false, ren_err or err2
        end
        f2:write(content or "")
        f2:close()
        os.remove(tmp)
    end
    return true
end

local function readFile(path)
    if not path then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end

local function yamlEscape(s)
    if s == nil then return '""' end
    local str = tostring(s):gsub("\r", " "):gsub("\n", " "):gsub('"', '\\"')
    return '"' .. str .. '"'
end

function M.slugify(name, story_id)
    local raw = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local ascii = raw:lower():gsub("%s+", "_"):gsub("[^%w_%-]", "")
    local slug
    if #ascii >= 2 then
        slug = ascii:sub(1, 64)
    else
        local h1, h2 = 5381, 0
        for i = 1, #raw do
            local b = raw:byte(i)
            h1 = ((h1 * 33) + b) % 4294967296
            h2 = ((h2 * 131) + b) % 4294967296
        end
        slug = string.format("e_%08x%04x", h1, h2 % 65536)
    end
    if story_id and story_id ~= "" then
        local st_prefix = tostring(story_id):lower():gsub("[^%w_]", "_"):sub(1, 20)
        if st_prefix ~= "" then
            slug = st_prefix .. "__" .. slug
        end
    end
    return slug
end

function M.getWikiDir(book_path)
    if not book_path or book_path == "" then return nil end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if ok_ds and DocSettings and DocSettings.getSidecarDir then
        local sidecar = DocSettings:getSidecarDir(book_path)
        if sidecar and sidecar ~= "" then
            return sidecar .. "/xray_wiki"
        end
    end
    return book_path .. ".sdr/xray_wiki"
end

function M.ensureWikiScaffold(wiki_dir)
    if not wiki_dir or wiki_dir == "" then return false end
    local dirs = {
        wiki_dir,
        wiki_dir .. "/raw",
        wiki_dir .. "/wiki",
        wiki_dir .. "/wiki/characters",
        wiki_dir .. "/wiki/historical_figures",
        wiki_dir .. "/wiki/locations",
        wiki_dir .. "/wiki/terms",
        wiki_dir .. "/wiki/plot",
        wiki_dir .. "/wiki/chunks",
    }
    for _, d in ipairs(dirs) do
        if not ensureDir(d) then return false end
    end
    return true
end

function M.newEmptyState(book_meta)
    book_meta = book_meta or {}
    return {
        schema_version = M.WIKI_SCHEMA_VERSION,
        title = book_meta.title or "Unknown",
        author = book_meta.author or "Unknown",
        book_type = book_meta.book_type,
        updated_at = os.time(),
        last_analyzed_at = nil,
        chunks_since_analysis = 0,
        -- Stage 1: Raw Wiki knowledge base notes built from chunks
        notes = {
            characters = {},
            historical_figures = {},
            locations = {},
            terms = {},
        },
        chunk_summaries = {},
        raw_events = {},
        -- Stage 2: X-Ray entities, plot arcs & timeline analyzed purely from the Wiki
        analyzed = {
            characters = {},
            historical_figures = {},
            locations = {},
            terms = {},
            timeline = {},
            plot_arcs = {},
        },
    }
end

local function ensureStateShape(st)
    st.notes = st.notes or st.entities or {}
    st.notes.characters = st.notes.characters or {}
    st.notes.historical_figures = st.notes.historical_figures or {}
    st.notes.locations = st.notes.locations or {}
    st.notes.terms = st.notes.terms or {}
    st.chunk_summaries = st.chunk_summaries or {}
    st.raw_events = st.raw_events or st.timeline or {}

    st.analyzed = st.analyzed or {}
    st.analyzed.characters = st.analyzed.characters or {}
    st.analyzed.historical_figures = st.analyzed.historical_figures or {}
    st.analyzed.locations = st.analyzed.locations or {}
    st.analyzed.terms = st.analyzed.terms or {}
    st.analyzed.timeline = st.analyzed.timeline or {}
    st.analyzed.plot_arcs = st.analyzed.plot_arcs or st.plot_arcs or {}
    st.chunks_since_analysis = st.chunks_since_analysis or st.chunks_since_synthesis or 0
    st.last_analyzed_at = st.last_analyzed_at or st.last_synthesis_at
    return st
end

function M.loadManifest(wiki_dir)
    local content = readFile(wiki_dir .. "/raw/chunks_manifest.json")
    if content and #content > 0 and json and json.decode then
        local ok, decoded = pcall(json.decode, content)
        if ok and type(decoded) == "table" then
            decoded.chunks = decoded.chunks or {}
            decoded.ingested = decoded.ingested or {}
            return decoded
        end
    end
    return {
        schema_version = M.WIKI_SCHEMA_VERSION,
        chunks = {},
        ingested = {},
        updated_at = 0,
    }
end

function M.saveManifest(wiki_dir, manifest)
    if not wiki_dir or not manifest then return false end
    M.ensureWikiScaffold(wiki_dir)
    manifest.schema_version = M.WIKI_SCHEMA_VERSION
    manifest.updated_at = os.time()
    local ok, encoded = pcall(json.encode, manifest)
    if ok and encoded then
        return atomicWriteFile(wiki_dir .. "/raw/chunks_manifest.json", encoded)
    end
    return false
end

function M.loadState(wiki_dir, book_meta)
    local content = readFile(wiki_dir .. "/wiki_state.json")
    if content and #content > 0 and json and json.decode then
        local ok, decoded = pcall(json.decode, content)
        if ok and type(decoded) == "table" then
            return ensureStateShape(decoded)
        end
    end
    return M.newEmptyState(book_meta)
end

function M.saveState(wiki_dir, state)
    if not wiki_dir or not state then return false end
    M.ensureWikiScaffold(wiki_dir)
    ensureStateShape(state)
    state.schema_version = M.WIKI_SCHEMA_VERSION
    state.updated_at = os.time()
    local ok, encoded = pcall(json.encode, state)
    if ok and encoded then
        return atomicWriteFile(wiki_dir .. "/wiki_state.json", encoded)
    end
    return false
end

function M.getEntityPagePath(wiki_dir, category, slug)
    local folder = M.CATEGORIES[category] or "characters"
    return string.format("%s/wiki/%s/%s.md", wiki_dir, folder, slug)
end

function M.renderNoteMarkdown(category, rec)
    local lines = {}
    table.insert(lines, "---")
    table.insert(lines, "id: " .. yamlEscape(rec.slug or rec.id or ""))
    table.insert(lines, "type: " .. yamlEscape(category))
    table.insert(lines, "name: " .. yamlEscape(rec.name or ""))
    if rec.role and rec.role ~= "" then
        table.insert(lines, "role: " .. yamlEscape(rec.role))
    end
    if rec.status and rec.status ~= "" then
        table.insert(lines, "status: " .. yamlEscape(rec.status))
    end
    if rec.story_id and rec.story_id ~= "" then
        table.insert(lines, "story_id: " .. yamlEscape(rec.story_id))
    end
    if type(rec.aliases) == "table" and #rec.aliases > 0 then
        local escaped = {}
        for _, a in ipairs(rec.aliases) do
            table.insert(escaped, yamlEscape(a))
        end
        table.insert(lines, "aliases: [" .. table.concat(escaped, ", ") .. "]")
    end
    if type(rec.visible_from) == "table" then
        table.insert(lines, "visible_from_chapter: " .. tostring(rec.visible_from.chapter_index or 1))
        table.insert(lines, "visible_from_page: " .. tostring(rec.visible_from.page_hint or 1))
    end
    if rec.updated_chunk then
        table.insert(lines, "updated_chunk: " .. yamlEscape(rec.updated_chunk))
    end
    table.insert(lines, "---")
    table.insert(lines, "")
    table.insert(lines, "# " .. tostring(rec.name or "Unknown"))
    table.insert(lines, "")

    if type(rec.aliases) == "table" and #rec.aliases > 0 then
        table.insert(lines, "**Aliases:** " .. table.concat(rec.aliases, ", "))
        table.insert(lines, "")
    end

    if rec.summary and rec.summary ~= "" then
        table.insert(lines, "## Summary")
        table.insert(lines, tostring(rec.summary))
        table.insert(lines, "")
    end

    if type(rec.facts) == "table" and #rec.facts > 0 then
        table.insert(lines, "## Chronological Facts & Evolution")
        for _, ft in ipairs(rec.facts) do
            local ch = ft.chapter_title or ("Ch." .. tostring(ft.chapter_index or "?"))
            local pg = ft.page_hint and ("p." .. tostring(ft.page_hint)) or ""
            local meta = {}
            if ft.role and ft.role ~= "" then table.insert(meta, "Role: " .. ft.role) end
            if ft.status and ft.status ~= "" then table.insert(meta, "Status: " .. ft.status) end
            local m_str = (#meta > 0) and (" (" .. table.concat(meta, ", ") .. ")") or ""
            table.insert(lines, string.format("- **[%s %s]**%s %s", ch, pg, m_str, tostring(ft.fact or ft.description or "")))
        end
        table.insert(lines, "")
    end

    if type(rec.links) == "table" and #rec.links > 0 then
        table.insert(lines, "## Related")
        for _, lk in ipairs(rec.links) do
            if type(lk) == "string" then
                table.insert(lines, "- [[" .. lk .. "]]")
            elseif type(lk) == "table" and lk.name then
                local rel = (lk.relation and lk.relation ~= "") and (" — " .. lk.relation) or ""
                local pg = (lk.visible_from and lk.visible_from.page_hint) and (" (p." .. tostring(lk.visible_from.page_hint) .. ")") or ""
                table.insert(lines, "- [[" .. lk.name .. "]]" .. rel .. pg)
            end
        end
        table.insert(lines, "")
    end

    if type(rec.evidence) == "table" and #rec.evidence > 0 then
        table.insert(lines, "## Sources")
        for _, ev in ipairs(rec.evidence) do
            table.insert(lines, "- " .. tostring(ev))
        end
        table.insert(lines, "")
    end

    return table.concat(lines, "\n")
end

M.renderEntityMarkdown = M.renderNoteMarkdown

function M.writeEntityPage(wiki_dir, category, rec)
    if not wiki_dir or not rec or not rec.slug then return false end
    return atomicWriteFile(M.getEntityPagePath(wiki_dir, category, rec.slug), M.renderNoteMarkdown(category, rec))
end

function M.readEntityPage(wiki_dir, category, slug)
    if not wiki_dir or not slug then return nil end
    return readFile(M.getEntityPagePath(wiki_dir, category, slug))
end

function M.deleteEntityPage(wiki_dir, category, slug)
    if not wiki_dir or not slug then return end
    pcall(os.remove, M.getEntityPagePath(wiki_dir, category, slug))
end

function M.writeChunkSummaryPage(wiki_dir, chunk_rec)
    if not wiki_dir or not chunk_rec or not chunk_rec.chunk_id then return false end
    local lines = {
        "---",
        "chunk_id: " .. yamlEscape(chunk_rec.chunk_id),
        "title: " .. yamlEscape(chunk_rec.title or chunk_rec.chunk_id),
        "start_page: " .. tostring(chunk_rec.start_page or 1),
        "end_page: " .. tostring(chunk_rec.end_page or chunk_rec.start_page or 1),
        "---",
        "",
        "# " .. tostring(chunk_rec.title or chunk_rec.chunk_id),
        "",
        "## Plot Notes",
        tostring(chunk_rec.summary or ""),
        "",
    }
    if type(chunk_rec.key_entities) == "table" and #chunk_rec.key_entities > 0 then
        table.insert(lines, "## Mentioned Entities")
        for _, name in ipairs(chunk_rec.key_entities) do
            table.insert(lines, "- [[" .. tostring(name) .. "]]")
        end
        table.insert(lines, "")
    end
    return atomicWriteFile(string.format("%s/wiki/chunks/%s.md", wiki_dir, chunk_rec.chunk_id), table.concat(lines, "\n"))
end

function M.writeTimelinePage(wiki_dir, timeline_records)
    if not wiki_dir then return false end
    local lines = { "# Timeline", "" }
    for _, ev in ipairs(timeline_records or {}) do
        local ch = ev.chapter or ("Ch." .. tostring(ev.chapter_index or "?"))
        local pg = ev.page and (" (p." .. tostring(ev.page) .. ")") or ""
        local story = (ev.story_title and ev.story_title ~= "") and (" [" .. ev.story_title .. "]") or ""
        table.insert(lines, string.format("- **%s%s**%s: %s", ch, pg, story, tostring(ev.event or "")))
    end
    table.insert(lines, "")
    return atomicWriteFile(wiki_dir .. "/wiki/timeline.md", table.concat(lines, "\n"))
end

function M.writePlotArcsPage(wiki_dir, plot_arcs)
    if not wiki_dir then return false end
    local lines = { "# Plot & Story Arcs", "" }
    for _, arc in ipairs(plot_arcs or {}) do
        table.insert(lines, "## " .. tostring(arc.title or arc.name or "Untitled Arc"))
        if arc.status and arc.status ~= "" then
            table.insert(lines, "**Status:** " .. tostring(arc.status))
        end
        if arc.start_page or arc.end_page then
            table.insert(lines, string.format("**Span:** p.%s–%s", tostring(arc.start_page or "?"), tostring(arc.end_page or "?")))
        end
        table.insert(lines, "")
        table.insert(lines, tostring(arc.summary or arc.description or ""))
        if type(arc.key_entities) == "table" and #arc.key_entities > 0 then
            local links = {}
            for _, e in ipairs(arc.key_entities) do
                table.insert(links, "[[" .. tostring(e) .. "]]")
            end
            table.insert(lines, "")
            table.insert(lines, "**Entities:** " .. table.concat(links, ", "))
        end
        table.insert(lines, "")
    end
    return atomicWriteFile(wiki_dir .. "/wiki/plot/arcs.md", table.concat(lines, "\n"))
end

function M.renderIndexMarkdown(state, opts)
    ensureStateShape(state)
    opts = opts or {}
    local story_filter = opts.story_id
    local max_page = opts.max_page
    local max_desc = opts.max_desc or 120

    local lines = {
        "# Wiki Index: " .. tostring(state.title or "Unknown"),
        "",
        string.format("- Author: %s", tostring(state.author or "Unknown")),
        string.format("- Book Type: %s", tostring(state.book_type or "auto")),
        "",
    }

    local function snippet(s)
        s = tostring(s or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if #s > max_desc then
            return s:sub(1, max_desc) .. "..."
        end
        return s
    end

    local function noteAllowed(rec)
        if story_filter and rec.story_id and rec.story_id ~= "" and rec.story_id ~= story_filter then
            return false
        end
        if max_page and type(rec.visible_from) == "table" and rec.visible_from.page_hint then
            if tonumber(rec.visible_from.page_hint) > max_page then
                return false
            end
        end
        return true
    end

    local sections = {
        { key = "characters", title = "Characters", folder = "characters" },
        { key = "historical_figures", title = "Historical Figures", folder = "historical_figures" },
        { key = "locations", title = "Locations", folder = "locations" },
        { key = "terms", title = "Terms & Glossary", folder = "terms" },
    }

    for _, sec in ipairs(sections) do
        local bucket = state.notes[sec.key] or {}
        local sorted = {}
        for _, rec in pairs(bucket) do
            if noteAllowed(rec) then
                table.insert(sorted, rec)
            end
        end
        table.sort(sorted, function(a, b)
            local ap = (a.visible_from and a.visible_from.page_hint) or 999999
            local bp = (b.visible_from and b.visible_from.page_hint) or 999999
            if ap ~= bp then return ap < bp end
            return tostring(a.name or "") < tostring(b.name or "")
        end)

        if #sorted > 0 then
            table.insert(lines, "## " .. sec.title)
            for _, rec in ipairs(sorted) do
                local alias_str = (type(rec.aliases) == "table" and #rec.aliases > 0)
                    and (" (aliases: " .. table.concat(rec.aliases, ", ") .. ")") or ""
                local role_str = (rec.role and rec.role ~= "") and (" | " .. rec.role) or ""
                local pg = (rec.visible_from and rec.visible_from.page_hint) and (" | p." .. tostring(rec.visible_from.page_hint)) or ""
                local sum = rec.summary
                if (not sum or sum == "") and type(rec.facts) == "table" and #rec.facts > 0 then
                    sum = rec.facts[#rec.facts].fact or rec.facts[#rec.facts].description
                end
                table.insert(lines, string.format("- [[wiki/%s/%s|%s]]%s%s%s — %s",
                    sec.folder, rec.slug or "", rec.name or "?", alias_str, role_str, pg, snippet(sum)))
            end
            table.insert(lines, "")
        end
    end

    local arcs = (state.analyzed and state.analyzed.plot_arcs) or {}
    if #arcs > 0 then
        table.insert(lines, "## Plot Arcs")
        for _, arc in ipairs(arcs) do
            if not story_filter or not arc.story_id or arc.story_id == story_filter then
                table.insert(lines, string.format("- **%s** (%s) — %s",
                    tostring(arc.title or arc.name or "Arc"),
                    tostring(arc.status or "ongoing"),
                    snippet(arc.summary or arc.description)))
            end
        end
        table.insert(lines, "")
    end

    if #(state.chunk_summaries or {}) > 0 then
        table.insert(lines, "## Wiki Chunks")
        for _, cs in ipairs(state.chunk_summaries) do
            if (not story_filter or not cs.story_id or cs.story_id == story_filter)
                and (not max_page or not cs.start_page or cs.start_page <= max_page) then
                table.insert(lines, string.format("- [[wiki/chunks/%s|%s]] (p.%s–%s) — %s",
                    tostring(cs.chunk_id or ""),
                    tostring(cs.title or cs.chunk_id or ""),
                    tostring(cs.start_page or "?"),
                    tostring(cs.end_page or "?"),
                    snippet(cs.summary)))
            end
        end
        table.insert(lines, "")
    end

    return table.concat(lines, "\n")
end

function M.writeIndex(wiki_dir, state)
    if not wiki_dir or not state then return false end
    return atomicWriteFile(wiki_dir .. "/index.md", M.renderIndexMarkdown(state))
end

function M.readIndex(wiki_dir)
    return readFile(wiki_dir .. "/index.md")
end

function M.readLog(wiki_dir)
    return readFile(wiki_dir .. "/log.md")
end

function M.appendLog(wiki_dir, action, title, details)
    if not wiki_dir then return false end
    M.ensureWikiScaffold(wiki_dir)
    local ts = os.date("%Y-%m-%d %H:%M:%S")
    local entry = string.format("## [%s] %s | %s\n%s\n\n",
        ts, tostring(action or "event"), tostring(title or ""), tostring(details or ""))
    local f = io.open(wiki_dir .. "/log.md", "ab")
    if not f then return false end
    f:write(entry)
    f:close()
    return true
end

function M.getWikiStats(wiki_dir)
    local stats = {
        exists = false,
        wiki_dir = wiki_dir,
        total_chunks = 0,
        ingested_chunks = 0,
        note_pages = 0,
        characters = 0,
        historical_figures = 0,
        locations = 0,
        terms = 0,
        timeline = 0,
        plot_arcs = 0,
        last_analyzed_at = nil,
        chunks_since_analysis = 0,
    }
    if not wiki_dir then return stats end

    local state_raw = readFile(wiki_dir .. "/wiki_state.json")
    if not state_raw then return stats end
    stats.exists = true

    local state = M.loadState(wiki_dir)
    local manifest = M.loadManifest(wiki_dir)

    stats.total_chunks = #(manifest.chunks or {})
    local ing_count = 0
    for _, v in pairs(manifest.ingested or {}) do
        if v then ing_count = ing_count + 1 end
    end
    stats.ingested_chunks = ing_count

    local function countMap(t)
        local n = 0
        for _ in pairs(t or {}) do n = n + 1 end
        return n
    end

    local note_c = countMap(state.notes.characters)
    local note_h = countMap(state.notes.historical_figures)
    local note_l = countMap(state.notes.locations)
    local note_t = countMap(state.notes.terms)
    stats.note_pages = note_c + note_h + note_l + note_t

    -- Report analyzed counts once Stage 2 has run, otherwise note counts
    local has_analyzed = state.last_analyzed_at ~= nil
    stats.characters = has_analyzed and #(state.analyzed.characters or {}) or note_c
    stats.historical_figures = has_analyzed and #(state.analyzed.historical_figures or {}) or note_h
    stats.locations = has_analyzed and #(state.analyzed.locations or {}) or note_l
    stats.terms = has_analyzed and #(state.analyzed.terms or {}) or note_t
    stats.timeline = has_analyzed and #(state.analyzed.timeline or {}) or #(state.raw_events or {})
    stats.plot_arcs = #(state.analyzed.plot_arcs or {})
    stats.last_analyzed_at = state.last_analyzed_at
    stats.chunks_since_analysis = state.chunks_since_analysis or 0
    return stats
end

local function removeDirRecursive(dir)
    if not dir or dir == "" then return end
    if not lfs then return end
    local attr = lfs.attributes(dir)
    if not attr or attr.mode ~= "directory" then return end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full = dir .. "/" .. entry
            local e_attr = lfs.attributes(full)
            if e_attr and e_attr.mode == "directory" then
                removeDirRecursive(full)
            else
                pcall(os.remove, full)
            end
        end
    end
    pcall(lfs.rmdir, dir)
end

function M.clearWiki(book_path_or_dir, is_direct_dir)
    local wiki_dir = is_direct_dir and book_path_or_dir or M.getWikiDir(book_path_or_dir)
    if not wiki_dir then return false end
    removeDirRecursive(wiki_dir)
    return true
end

return M
